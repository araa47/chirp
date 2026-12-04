import Foundation
import ChirpCore

/// One keyboard-owned dictation. WebKit supplies 16 kHz mono floats; only the native, authenticated
/// StreamSession talks to the paired Mac. No audio is persisted, including on failure.
@MainActor
public final class KeyboardDictationStream {
    public var onChange: (() -> Void)?
    public var onResult: ((BridgeResult) -> Void)?
    public var startCapture: (() -> Void)?
    public var releaseCapture: (() -> Void)?
    public private(set) var state: BridgeState
    public private(set) var active = true
    private let config: ServerConfig
    private let options: StartOptions
    private let http: URLSession
    private let makeStream: (ServerConfig, StartOptions, URLSession) -> StreamSession
    private var segments: [Segment] = []
    private var stopping = false
    private var captureStarted = false
    private var pcm = Data()
    private var sequence = 0
    private var totalSamples = 0
    private var silence: AutoStopDetector?
    private let continuous: Bool
    private var finalRaw = ""
    private var rewrittenText: String?
    private var rewriteTask: Task<Void, Never>?
    private let rewriteAllowed: Bool
    private let supportsRewrite: Bool
    private let rewriteTimeout: TimeInterval
    private var cleanupMode: DictationMode = .literal
    public var transcript: String { rewrittenText ?? joined(raw: false) }
    public var rawTranscript: String { joined(raw: true) }
    public var lastSegmentIndex: Int { 0 }
    private var kept = false

    private final class Segment {
        let stream: StreamSession
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var ready = false, stopped = false, done = false
        var samples = 0, pending = Data()
        var text = "", raw = ""
        var lastSequence = -1
        var stopMode: CleanupMode = .literal
        var stopCorrection = false
        init(_ stream: StreamSession) { self.stream = stream }
    }

    public init(config: ServerConfig, options: StartOptions, preferences: IOSPreferences,
                generation: UUID = UUID(), utteranceID: UUID = UUID(),
                http: URLSession = SafeHTTPSession.make(), rewriteAllowed: Bool = false, supportsRewrite: Bool = false, rewriteTimeout: TimeInterval = 50,
                makeStream: @escaping (ServerConfig, StartOptions, URLSession) -> StreamSession = {
                    StreamSession(config: $0, options: $1, urlSession: $2)
                }) {
        self.config = config; self.options = options; self.http = http; self.makeStream = makeStream
        self.rewriteAllowed = rewriteAllowed && supportsRewrite; self.supportsRewrite = supportsRewrite; self.rewriteTimeout = rewriteTimeout
        continuous = preferences.continuousListening
        if let pause = preferences.autoStopSilence { silence = AutoStopDetector(silence: pause) }
        state = BridgeState(generation: generation, phase: .connecting, utteranceID: utteranceID,
                            leaseUntil: .distantFuture, privacyMode: preferences.privacyMode,
                            styleID: preferences.styleID, availableStyleIDs: [],
                            spokenCommands: nil, autoEnter: preferences.autoEnter, cleanupMode: .literal)
    }

    public func open() { guard active, segments.isEmpty else { return }; appendSegment() }

    @discardableResult
    public func selectCleanupMode(_ mode: DictationMode) -> Bool {
        guard active, !stopping, mode != .organize || rewriteAllowed else { return false }
        cleanupMode = mode; state.cleanupMode = mode; onChange?(); return true
    }
    private var stopCorrection: Bool { cleanupMode == .organize ? rewriteAllowed : options.correction }

    private func appendSegment() {
        var next = options
        next.cleanupMode = segments.isEmpty ? cleanupMode.wire : .literal
        next.correction = segments.isEmpty ? stopCorrection : options.correction
        next.continuation = !segments.isEmpty
        let segment = Segment(makeStream(config, next, http))
        segments.append(segment)
        segment.task = Task { [weak self, weak segment] in
            guard let segment else { return }
            await segment.stream.open()
            for await event in segment.stream.events {
                guard !Task.isCancelled, let self, self.active else { return }
                self.receive(event, segment: segment)
            }
        }
    }

    public func startedCapture() {
        guard active, !stopping else { releaseCapture?(); return }
        captureStarted = true; state.phase = .listening; onChange?()
    }

    /// Bounded chunks from the local page only. Invalid PCM and slow sockets stop the mic immediately.
    public func samples(_ samples: [Float]) {
        guard active, !stopping, captureStarted, let segment = segments.last else { return }
        guard samples.count <= 8192, samples.allSatisfy({ $0.isFinite }) else { fail(); return }
        var power: Double = 0
        for value in samples {
            let clamped = max(-1, min(1, value))
            var sample = Int16(clamped * 32767).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            power += Double(value * value)
        }
        totalSamples += samples.count; segment.samples += samples.count
        while pcm.count >= 640 {
            let frame = Data(pcm.prefix(640)); pcm.removeFirst(640)
            guard send(frame, to: segment) else { fail(); return }
        }
        let rms = Float((power / Double(max(1, samples.count))).squareRoot())
        if silence?.feed(Level(peak: rms, rms: rms), at: Double(totalSamples) / 16000) == true ||
            (!continuous && totalSamples >= 599 * 16000) { stop(); return }
        // Roll under the Mac protocol's 120-second cap; never accumulate unlimited finishing sockets.
        if segment.samples >= 90 * 16000 {
            guard segments.filter({ !$0.done }).count < 3 else { stop(); return }
            flush(to: segment); finish(segment); appendSegment()
        }
    }

    private func send(_ data: Data, to segment: Segment) -> Bool {
        if segment.ready { return segment.stream.sendAudio(data) }
        guard segment.pending.count + data.count <= 320_000 else { return false }
        segment.pending.append(data); return true
    }
    private func flush(to segment: Segment) {
        guard !pcm.isEmpty else { return }
        pcm.append(Data(count: 640 - pcm.count))
        if !send(pcm, to: segment) { kept = true }
        pcm.removeAll()
    }

    /// Release capture synchronously BEFORE awaiting the server, including Stop before ready.
    public func stop() {
        guard active, !stopping else { return }
        stopping = true
        releaseCapture?()
        state.phase = .correcting; onChange?()
        if let segment = segments.last { flush(to: segment); finish(segment, final: true) }
        completeIfReady()
    }

    private func finish(_ segment: Segment, final: Bool = false) {
        guard !segment.stopped else { return }
        segment.stopped = true
        segment.stopMode = final ? cleanupMode.wire : .literal
        segment.stopCorrection = final ? stopCorrection : options.correction
        let mode = segment.stopMode, correction = segment.stopCorrection
        if segment.ready { Task { await segment.stream.stop(cleanupMode: mode, correction: correction) } }
        let timeout = final && segment.stopMode == .organize ? rewriteTimeout : 20
        segment.deadline = Task { [weak self, weak segment] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, let segment, !segment.done, self.active else { return }
            self.fail()
        }
    }

    public func cancel() {
        rewriteTask?.cancel(); rewriteTask = nil
        guard active else { return }
        active = false; releaseCapture?(); pcm.removeAll()
        for segment in segments {
            segment.task?.cancel(); segment.deadline?.cancel(); segment.pending.removeAll()
            Task { await segment.stream.cancel() }
        }
    }

    /// On interruption preserve only text already received, never restart capture or bounce to the app mid-speech.
    public func fail() {
        guard active else { return }
        stopping = true; kept = true; releaseCapture?(); pcm.removeAll()
        state.errorCode = .interrupted
        for segment in segments where !segment.done {
            segment.done = true; segment.pending.removeAll(); segment.deadline?.cancel()
            segment.task?.cancel(); Task { await segment.stream.cancel() }
        }
        completeIfReady()
    }

    private func receive(_ event: StreamEvent, segment: Segment) {
        guard !segment.done else { return }
        switch event {
        case .closed: fail()
        case .message(let message):
            switch message {
            case .ready(_, _, let retention):
                guard !segment.ready else { return }
                segment.ready = true; state.debugRetention = state.debugRetention || retention
                if !segment.pending.isEmpty {
                    while !segment.pending.isEmpty {
                        let frame = Data(segment.pending.prefix(640)); segment.pending.removeFirst(640)
                        guard segment.stream.sendAudio(frame) else { fail(); return }
                    }
                }
                if segment.stopped {
                    let mode = segment.stopMode, correction = segment.stopCorrection
                    Task { await segment.stream.stop(cleanupMode: mode, correction: correction) }
                }
                else if segments.count == 1 { startCapture?() }
                onChange?()
            case .partial(let seq, let text, _, _):
                guard !segment.stopped, seq > segment.lastSequence else { return }
                segment.lastSequence = seq; segment.text = text; segment.raw = text
                publish()
            case .correcting(let seq, let raw, _, _):
                guard segment.stopped, seq > segment.lastSequence else { return }
                segment.lastSequence = seq; segment.text = raw; segment.raw = raw
                publish()
            case .final(let result):
                guard segment.stopped else { return }
                segment.text = options.learned?.apply(to: result.text) ?? result.text
                if segment.stopMode == .organize, result.correctionError != nil { state.errorCode = .unknown }
                segment.raw = result.raw; segment.done = true; segment.deadline?.cancel()
                Task { await segment.stream.close() }
                if stopping { completeIfReady() } else { publish() }
            case .error: fail()
            case .unknown: break
            }
        }
    }

    private func joined(raw: Bool) -> String {
        segments.map { raw ? $0.raw : $0.text }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    private func emit(_ kind: BridgeResultKind, text: String, raw: String, index: Int) {
        sequence += 1
        onResult?(BridgeResult(generation: state.generation, utteranceID: state.utteranceID!, kind: kind,
                               text: text, raw: raw, sequence: sequence,
                               expiresAt: Date().addingTimeInterval(120), kept: kept, segment: index))
    }
    /// Rolling segments remain one owned insertion until Stop. A later Rewrite can replace the whole recording.
    private func publish() {
        emit(.partial, text: joined(raw: false), raw: joined(raw: true), index: 0)
    }
    private func completeIfReady() {
        guard stopping, active, segments.allSatisfy(\.done), rewriteTask == nil else { return }
        if cleanupMode == .organize, segments.count > 1, !kept {
            let raw = joined(raw: true)
            rewriteTask = Task { [weak self] in
                guard let self else { return }
                var value = raw
                if supportsRewrite {
                    do {
                        let response = try await OrganizeDictation.run(config: config, raw: raw, timeout: rewriteTimeout, session: http)
                        value = options.learned?.apply(to: response.text) ?? response.text
                        state.errorCode = nil
                    }
                    catch { state.errorCode = .unreachable }
                } else { state.errorCode = .unknown }
                guard !Task.isCancelled, active else { return }
                rewrittenText = value; complete()
            }
        } else { complete() }
    }
    private func complete() {
        active = false; releaseCapture?(); finalRaw = joined(raw: true)
        state.phase = .finished; onChange?()
        emit(.final, text: transcript, raw: finalRaw, index: 0)
    }
    public func useRaw() {
        guard !active, !finalRaw.isEmpty else { return }
        rewrittenText = finalRaw
        emit(.raw, text: finalRaw, raw: finalRaw, index: 0)
    }
}
