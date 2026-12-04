import Foundation

/// Same pause boundaries and ten-minute ceiling as iOS/App/RollingDictation.swift.
public struct RollingDictationSegmenter: Sendable {
    public static let maxTotal: TimeInterval = 600
    public static let maxSegment: TimeInterval = 90
    private var elapsed: TimeInterval = 0
    private var quiet: TimeInterval = 0
    public init() {}
    public mutating func feed(rms: Float, duration: TimeInterval) -> Bool {
        elapsed += duration
        quiet = rms < 0.015 ? quiet + duration : 0
        if elapsed + 1e-6 >= Self.maxSegment { return true }
        guard elapsed + 1e-6 >= 45 else { return false }
        return quiet + 1e-6 >= (elapsed + 1e-6 >= 70 ? 0.3 : 0.6)
    }
}

/// What a recording's Rewrite (`cleanup_mode: "organize"`) may do, decided once at its start (#417): Rewrite is only
/// ever the user's explicit choice for this one recording, never a stored preference.
public struct RewritePermit: Sendable, Equatable {
    /// `start` went out with clean-up off, and the clean-up destination is this computer: an explicit Rewrite sends
    /// `correction: true` on `stop`, for this recording only.
    public var promotesCorrection: Bool
    /// The client's deadline for the rewrite (the server's `dictation_organize` budget plus the usual margin).
    public var timeout: TimeInterval
    public init(promotesCorrection: Bool = false, timeout: TimeInterval = RewritePermit.fallbackTimeout) {
        self.promotesCorrection = promotesCorrection
        self.timeout = timeout
    }
    /// A server that does not advertise its `dictation_organize` budget.
    public static let fallbackTimeout: TimeInterval = 50
}

/// One insertion transaction across ordered sockets. The microphone never closes at a segment boundary.
/// All mutable state is protected by `lock`, including the audio-thread handover. A cancelled transaction
/// cannot publish a final, even when an old socket delivers late. Each StreamSession bounds its audio queue.
public final class RollingDictationSession: @unchecked Sendable {
    public let events: AsyncStream<StreamEvent>
    private let output: AsyncStream<StreamEvent>.Continuation
    private let lock = NSLock()
    /// Makes one segment's stream; the argument is true for every segment after the first (`StartOptions.continuation`).
    private let makeStream: @Sendable (_ continuation: Bool) -> StreamSession
    private let correctionTimeout: TimeInterval
    /// Set when this recording may be rewritten (`RewritePermit`); nil keeps every segment a plain Transcribe.
    private let rewrite: RewritePermit?
    /// Rewrites the whole recording's joined raw text (`POST /v1/dictation/organize`) when it took several segments.
    private let organize: (@Sendable (String) async throws -> DictationOrganizeResponse)?
    /// The first segment's `start` asked for this mode; a cut must then say `literal`, so only the whole is rewritten.
    private let startMode: CleanupMode?
    /// Transcribe (nil) or Rewrite (`.organize`) for the whole recording: the user may change it until `stop`.
    private var mode: CleanupMode?
    /// The whole dictation's ceiling in seconds of audio; nil ("Keep listening until I stop") rolls segments forever.
    private let maxTotal: TimeInterval?
    private var segments: [Segment] = []
    private var segmenter = RollingDictationSegmenter()
    private var totalBytes = 0
    private var stopped = false
    private var closed = false
    private var announcedPolishing = false
    /// The joined transcript is being rewritten through `organize`: the final waits for it (or its deadline).
    private var organizing = false
    private var organizeTask: Task<Void, Never>?
    private var organizeDeadline: Task<Void, Never>?
    private var incomplete = false

    private final class Segment: @unchecked Sendable {
        let stream: StreamSession
        let offset: TimeInterval
        let opening: Task<Void, Never>
        var finalizer: Task<Void, Never>?
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var partial = ""
        var raw: String?
        var words: [WordTiming]?
        var final: FinalResult?
        var finishing = false
        /// Its `stop` asked for Rewrite: the clean-up deadline is the Rewrite budget.
        var rewriting = false
        init(_ stream: StreamSession, offset: TimeInterval) {
            self.offset = offset
            self.stream = stream
            opening = Task { await stream.open() }
        }
    }

    /// `makeSegment(continuation)` makes each segment's stream; `continuation` is true after the first segment, so its
    /// `start` can say so and the server keeps a short tail's full stop. `startMode` is what the first segment's `start`
    /// carries (`.organize` for a recording begun in Rewrite); later segments' starts carry none.
    public init(correctionTimeout: TimeInterval,
                maxTotal: TimeInterval? = RollingDictationSegmenter.maxTotal,
                rewrite: RewritePermit? = nil, startMode: CleanupMode? = nil,
                organize: (@Sendable (String) async throws -> DictationOrganizeResponse)? = nil,
                makeSegment: @escaping @Sendable (_ continuation: Bool) -> StreamSession) {
        self.correctionTimeout = correctionTimeout
        self.maxTotal = maxTotal
        self.rewrite = rewrite
        self.organize = organize
        // Without a permit nothing about Rewrite goes on the wire (the owner never puts a mode on `start` then either).
        self.startMode = rewrite != nil ? startMode : nil
        mode = self.startMode == .organize ? .organize : nil
        self.makeStream = makeSegment
        (events, output) = AsyncStream.makeStream(of: StreamEvent.self)
    }

    /// Every segment from the same factory, with no continuation marker.
    public convenience init(correctionTimeout: TimeInterval,
                            maxTotal: TimeInterval? = RollingDictationSegmenter.maxTotal,
                            rewrite: RewritePermit? = nil, startMode: CleanupMode? = nil,
                            organize: (@Sendable (String) async throws -> DictationOrganizeResponse)? = nil,
                            makeStream: @escaping @Sendable () -> StreamSession) {
        self.init(correctionTimeout: correctionTimeout, maxTotal: maxTotal, rewrite: rewrite, startMode: startMode,
                  organize: organize, makeSegment: { _ in makeStream() })
    }

    /// Turns Rewrite on or off for the whole recording, including segments already finalized. Accepted only until
    /// `stop` and only when the recording has a `RewritePermit`; returns whether the mode now matches `on`.
    @discardableResult
    public func setRewrite(_ on: Bool) -> Bool {
        lock.withLock {
            guard rewrite != nil, !stopped, !closed else { return (mode == .organize) == on }
            mode = on ? .organize : nil
            return true
        }
    }

    /// Whether the recording is in Rewrite now.
    public var isRewrite: Bool { lock.withLock { mode == .organize } }

    public func open() async {
        lock.withLock {
            guard !closed, segments.isEmpty else { return }
            appendSegment()
        }
    }

    /// Called synchronously from capture. Split even an oversized input frame at the hard boundary.
    public func sendAudio(_ data: Data) {
        lock.withLock {
            guard !closed, !stopped else { return }
            if segments.isEmpty { appendSegment() }
            let ceiling = maxTotal.map { Int($0 * PCMConverter.sampleRate) * 2 } ?? .max
            // Normal capture frames are 50 ms. Limit chunks here too so a delayed callback cannot overshoot a cap.
            var offset = 0
            while offset + 1 < data.count, totalBytes < ceiling {
                let count = min(1_600, data.count - offset, ceiling - totalBytes) / 2 * 2
                // PCMConverter prefixes can retain nonzero Data indices after pending.removeFirst().
                let start = data.index(data.startIndex, offsetBy: offset)
                let frame = data.subdata(in: start..<data.index(start, offsetBy: count))
                segments.last!.stream.sendAudio(frame)
                totalBytes += count
                offset += count
                let cut = segmenter.feed(rms: Level(pcm16: frame).rms, duration: Double(count / 2) / PCMConverter.sampleRate)
                if cut, totalBytes < ceiling {
                    finish(segments.count - 1)
                    segmenter = RollingDictationSegmenter()
                    appendSegment()
                }
            }
            if totalBytes >= ceiling {
                stopped = true
                finish(segments.count - 1)
                publish()
            }
        }
    }

    public func stop() async {
        lock.withLock {
            guard !closed, !stopped else { return }
            if segments.isEmpty { appendSegment() }
            stopped = true
            finish(segments.count - 1)
            publish()
        }
    }

    public func cancel() async { await end(cancel: true) }
    public func close() async { await end(cancel: false) }

    private func end(cancel: Bool) async {
        let old: [Segment] = lock.withLock {
            closed = true
            let old = segments
            for segment in old { segment.deadline?.cancel(); segment.task?.cancel(); segment.finalizer?.cancel() }
            organizeTask?.cancel(); organizeDeadline?.cancel()
            segments.removeAll()
            output.finish()
            return old
        }
        await withTaskGroup(of: Void.self) { group in
            for segment in old {
                group.addTask {
                    await segment.opening.value
                    cancel ? await segment.stream.cancel() : await segment.stream.close()
                }
            }
        }
    }

    // All helpers below run under lock. No lock spans an await.
    private func appendSegment() {
        let index = segments.count
        let segment = Segment(makeStream(index > 0), offset: Double(totalBytes / 2) / PCMConverter.sampleRate)
        segments.append(segment)
        segment.task = Task { [weak self, stream = segment.stream, opening = segment.opening] in
            await opening.value
            for await event in stream.events {
                guard !Task.isCancelled else { return }
                self?.receive(event, at: index)
            }
        }
    }

    private func finish(_ index: Int) {
        let segment = segments[index]
        guard !segment.finishing else { return }
        segment.finishing = true
        let (cleanupMode, correction) = stopMode(index)
        segment.rewriting = cleanupMode == .organize
        segment.finalizer = Task { [stream = segment.stream, opening = segment.opening] in
            await opening.value
            guard !Task.isCancelled else { return }
            await stream.stop(cleanupMode: cleanupMode, correction: correction)
        }
        deadline(index, seconds: 25)
    }

    /// What segment `index`'s `stop` says. A one-segment recording in Rewrite asks for it on `stop` (which wins over
    /// `start`), with `correction: true` when the permit promotes it. Every segment of a longer recording finalizes as
    /// Transcribe, so the rewrite covers the whole joined text (`publish`); a first segment whose `start` said
    /// `organize` says `literal` to undo it. A recording that never involved Rewrite sends the plain `stop`.
    private func stopMode(_ index: Int) -> (CleanupMode?, Bool?) {
        let last = stopped && index == segments.count - 1
        if last, segments.count == 1, mode == .organize, let rewrite {
            return (.organize, rewrite.promotesCorrection ? true : nil)
        }
        return (index == 0 && startMode == .organize ? .literal : nil, nil)
    }

    private func deadline(_ index: Int, seconds: TimeInterval) {
        let segment = segments[index]
        segment.deadline?.cancel()
        segment.deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.receive(.closed(reason: "Timed out waiting for the transcript"), at: index)
        }
    }

    private func receive(_ event: StreamEvent, at index: Int) {
        lock.withLock {
            guard !closed, segments.indices.contains(index) else { return }
            let segment = segments[index]
            guard segment.final == nil else { return }
            switch event {
            case .message(.ready):
                if index == 0 { output.yield(event) }
            case .message(.partial(_, let text, _, let words)):
                segment.words = words
                segment.partial = text
                if !announcedPolishing {
                    let parts = segments.map { $0.final?.raw ?? $0.raw ?? $0.partial }
                    if segments.count == 1 { output.yield(event) }
                    else {
                        let timed = segments.allSatisfy { ($0.final?.raw ?? $0.raw ?? $0.partial).isEmpty || ($0.final?.words ?? $0.words) != nil }
                        let words = timed ? segments.flatMap { segment in
                            (segment.final?.words ?? segment.words ?? []).map {
                                WordTiming(text: $0.text, start: $0.start + segment.offset,
                                           end: $0.end + segment.offset, stable: $0.stable)
                            }
                        } : nil
                        output.yield(.message(.partial(seq: 0, text: Self.join(parts), stable: "", words: words)))
                    }
                }
            case .message(.correcting(_, let raw, _, let words)):
                segment.words = words
                segment.raw = raw
                deadline(index, seconds: segment.rewriting ? rewrite?.timeout ?? correctionTimeout : correctionTimeout)
                publish()
            case .message(.final(let final)):
                segment.final = final
                segment.deadline?.cancel()
                Task { await segment.stream.close() }
                publish()
            case .message(.error), .closed:
                if segment.finishing {
                    // A raw transcript from correcting covers the whole segment. A partial does not.
                    let error = segment.raw == nil ? "segment" : "timeout"
                    incomplete = incomplete || segment.raw == nil
                    segment.final = FinalResult(text: segment.raw ?? segment.partial, correctionError: error)
                    segment.deadline?.cancel()
                    Task { await segment.stream.close() }
                    publish()
                } else { output.yield(event) }
            case .message(.unknown): break
            }
        }
    }

    private func publish() {
        guard stopped, !closed, !organizing else { return }
        if segments.allSatisfy({ $0.final != nil }) {
            let finals = segments.compactMap(\.final)
            let text = Self.join(finals.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
            let raw = Self.join(finals.map { $0.raw.trimmingCharacters(in: .whitespacesAndNewlines) })
            let single = finals.count == 1
            let result = FinalResult(text: text, raw: raw, corrected: finals.contains(where: \.corrected),
                                     correctionError: incomplete ? "segment" : finals.compactMap(\.correctionError).first,
                                     timings: single ? finals.first?.timings : nil,
                                     words: single ? finals.first?.words : nil,
                                     cleanupMode: single ? finals.first?.cleanupMode : nil)
            if !incomplete, !single, mode == .organize, let organize, let rewrite,
               !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rewriteWhole(raw: raw, transcribed: result, organize: organize, timeout: rewrite.timeout)
                return
            }
            deliver(result)
        } else if !incomplete, !announcedPolishing, segments.allSatisfy({ $0.raw != nil || $0.final != nil }) {
            announcedPolishing = true
            output.yield(.message(.correcting(seq: 0, raw: Self.join(segments.map { $0.final?.raw ?? $0.raw ?? "" }),
                                              profile: segments.count == 1 && segments[0].rewriting ? CorrectionProfile.rewriteID : "",
                                              words: segments.count == 1 ? segments.first?.words : nil)))
        }
    }

    private func deliver(_ result: FinalResult) {
        output.yield(.message(.final(result)))
        closed = true
        output.finish()
    }

    /// A Rewrite recording of several segments: every segment came back as Transcribe, and now the joined raw text of the
    /// whole recording goes through the organize endpoint, within the Rewrite budget. A failure or a timeout keeps the
    /// Transcribe result, so the user always gets every word they said.
    private func rewriteWhole(raw: String, transcribed: FinalResult,
                              organize: @escaping @Sendable (String) async throws -> DictationOrganizeResponse,
                              timeout: TimeInterval) {
        organizing = true
        // Also when the segments' own clean-up already announced polishing: the HUD's style chip turns to Rewrite.
        announcedPolishing = true
        output.yield(.message(.correcting(seq: 0, raw: raw, profile: CorrectionProfile.rewriteID, words: nil)))
        var kept = transcribed
        kept.cleanupMode = .literal
        let fallback = kept
        organizeTask = Task { [weak self] in
            let outcome: FinalResult
            do {
                let response = try await organize(raw)
                let rewritten = response.corrected && response.correctionError == nil
                outcome = FinalResult(text: response.text.trimmingCharacters(in: .whitespacesAndNewlines), raw: raw,
                                      corrected: response.corrected || transcribed.corrected,
                                      correctionError: response.correctionError,
                                      cleanupMode: rewritten ? .organize : .literal)
            } catch {
                var kept = fallback
                kept.correctionError = (error as? DictationOrganizeError) == .tooLong ? "too_long" : "rewrite"
                outcome = kept
            }
            guard !Task.isCancelled else { return }
            self?.finishRewrite(outcome)
        }
        organizeDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            var kept = fallback
            kept.correctionError = "timeout"
            self?.finishRewrite(kept)
        }
    }

    private func finishRewrite(_ result: FinalResult) {
        lock.withLock {
            guard organizing, !closed else { return }
            organizing = false
            organizeTask?.cancel(); organizeDeadline?.cancel()
            // An empty answer never replaces what was said.
            if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !result.raw.isEmpty {
                deliver(FinalResult(text: result.raw, raw: result.raw, correctionError: result.correctionError ?? "rewrite",
                                    cleanupMode: .literal))
            } else {
                deliver(result)
            }
        }
    }

    /// Preserve spoken line breaks at a boundary; otherwise separate adjacent nonempty segments with one space.
    public static func join(_ parts: [String]) -> String {
        parts.reduce("") { previous, next in
            let space = previous.last.map { !$0.isWhitespace } == true && next.first.map { !$0.isWhitespace } == true
            return previous + (space ? " " : "") + next
        }
    }
}
