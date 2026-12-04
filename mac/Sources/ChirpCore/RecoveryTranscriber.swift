import Foundation

public enum RecoveryTranscriptionError: Error, Equatable {
    case recordingUnavailable, unavailable, emptyResult, server(String), timeout
}

public struct RecoveryAudioSource: Sendable {
    /// Original app and style, with the recording key removed.
    public let entry: DictationEntry
    public let segmentCount: Int
    let read: @Sendable (Int) async throws -> Data

    public func segment(at index: Int) async throws -> Data { try await read(index) }
}

public struct RecoveryTranscript: Sendable {
    var text: String
    var raw: String? = nil
    var mode: CleanupMode? = nil
    var style: String? = nil
}

public enum RecoveryRetryResult: Equatable, Sendable {
    case copied, copiedHistoryUpdateFailed, recordingUnavailable, interrupted, clipboardFailed
}

/// The store can revoke this lease while the main actor is waiting to publish. Validation and the synchronous
/// clipboard write share a critical section; attempting deletion after a successful write cannot undo that write.
final class RecoveryPublication: @unchecked Sendable {
    private let lock = NSLock()
    private let expiresAt: Date
    private let now: @Sendable () -> Date
    private var valid = true

    init(expiresAt: Date, now: @escaping @Sendable () -> Date) {
        self.expiresAt = expiresAt
        self.now = now
    }

    func invalidate() { lock.withLock { valid = false } }

    @MainActor func copy(_ text: String, canPublish: @MainActor @Sendable () -> Bool, write: @MainActor @Sendable (String) -> Bool) -> RecoveryRetryResult {
        guard canPublish() else { return .interrupted }
        return lock.withLock {
            guard valid, now() < expiresAt else { return .recordingUnavailable }
            valid = false
            return write(text) ? .copied : .clipboardFailed
        }
    }
}

public enum RecoveryRetry {
    /// A single attempt, tied to the audio identity seen by the user. Inference and clipboard I/O are injectable.
    @MainActor public static func run(_ entry: DictationEntry, store: DictationHistoryStore,
                                     transcribe: (RecoveryAudioSource) async throws -> RecoveryTranscript,
                                     canPublish: @escaping @MainActor @Sendable () -> Bool,
                                     copy: @escaping @MainActor @Sendable (String) -> Bool) async throws -> RecoveryRetryResult {
        guard let audioID = entry.recoveryAudioID,
              let source = try await store.recoverySource(entry.id, audioID: audioID) else { return .recordingUnavailable }
        var transcript: RecoveryTranscript
        do {
            transcript = try await transcribe(source)
        } catch RecoveryTranscriptionError.recordingUnavailable {
            return .recordingUnavailable
        }
        transcript.text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.text.isEmpty else { throw RecoveryTranscriptionError.emptyResult }
        try Task.checkCancellation()
        return try await store.publishRecovery(entry.id, audioID: audioID, transcript: transcript, canPublish: canPublish, copy: copy)
    }
}

/// Retry talks to the built-in loopback address even when healthy dictation uses another configured server.
public enum RecoveryTranscriber {
    public static func transcribe(_ source: RecoveryAudioSource, preferences: Preferences) async throws -> RecoveryTranscript {
        let local = ServerConfig(token: ServerConfig.readToken())
        let session = URLSession(configuration: .ephemeral, delegate: LoopbackOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let health = try? await local.fetchHealth(session: session)
        let options = self.options(for: source.entry, preferences: preferences, health: health)
        let literalTimeout = health?.operationTimeout(.dictation, fallback: 35) ?? 35
        let rewriteTimeout = health?.operationTimeout(.dictationOrganize, fallback: RewritePermit.fallbackTimeout)
            ?? RewritePermit.fallbackTimeout
        let singleRewrite = options.cleanupMode == .organize && source.segmentCount == 1
        return try await transcribe(source, options: options, timeout: .seconds(singleRewrite ? rewriteTimeout : literalTimeout),
                                    organize: { raw in
            try await local.organizeDictation(raw: raw, session: session, timeout: rewriteTimeout)
        }) {
            StreamSession(config: local, options: $0, urlSession: session)
        }
    }

    static func options(for entry: DictationEntry, preferences: Preferences, health: Health?) -> StartOptions {
        // Prefer the style used when the audio was recorded. Older or unstyled failures use the original app's rule.
        let style = if let saved = entry.style {
            CleanupStyle.resolve(bundleID: nil, rules: [], defaultProfile: saved, prompts: preferences.correctionPrompts,
                                 available: health?.correctionProfiles)
        } else {
            preferences.cleanupStyle(frontmostBundleID: entry.bundleID, available: health?.correctionProfiles)
        }
        let permit = entry.mode == .organize ? preferences.rewritePermit(health: health) : nil
        let mode: CleanupMode? = if permit != nil { .organize } else if health?.dictationOrganize == true { .literal } else { nil }
        return StartOptions(correction: preferences.permitsCorrection(health: health),
                            correctionProfile: style.profile, correctionInstructions: style.instructions,
                            correctionPrompt: style.prompt, cleanupMode: mode)
    }

    static func transcribe(_ source: RecoveryAudioSource, options: StartOptions, timeout: Duration = .seconds(35),
                           organize: (@Sendable (String) async throws -> DictationOrganizeResponse)? = nil,
                           makeStream: @Sendable (StartOptions) -> StreamSession) async throws -> RecoveryTranscript {
        var results: [FinalResult] = []
        let rewriteWholeRecording = options.cleanupMode == .organize && source.segmentCount > 1
        for index in 0..<source.segmentCount {
            let pcm = try await source.segment(at: index)
            var segmentOptions = options
            segmentOptions.continuation = options.continuation || index > 0
            if rewriteWholeRecording { segmentOptions.cleanupMode = .literal }
            let stream = makeStream(segmentOptions)
            do {
                await stream.open()
                let frames = stride(from: 0, to: pcm.count, by: 1_600).map { start in
                    pcm.subdata(in: start..<min(start + 1_600, pcm.count))
                }
                guard await stream.sendBuffered(frames) else { throw RecoveryTranscriptionError.unavailable }
                let rewrite = segmentOptions.cleanupMode == .organize
                await stream.stop(cleanupMode: rewrite ? .organize : nil, correction: rewrite && !segmentOptions.correction ? true : nil)
                results.append(try await final(from: stream, timeout: timeout))
                await stream.close()
            } catch {
                await stream.cancel()
                throw error
            }
        }
        let raw = RollingDictationSession.join(results.map { $0.raw.trimmingCharacters(in: .whitespacesAndNewlines) })
        let literal = RollingDictationSession.join(results.map { result in
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? result.raw.trimmingCharacters(in: .whitespacesAndNewlines) : text
        })
        guard !literal.isEmpty else { throw RecoveryTranscriptionError.emptyResult }
        // Match live dictation: rewrite the entire recording once, so headings and lists can span segment boundaries.
        if rewriteWholeRecording, !raw.isEmpty, let organize,
           let rewritten = try? await organize(raw), rewritten.corrected, rewritten.correctionError == nil {
            let text = rewritten.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return RecoveryTranscript(text: text, raw: raw, mode: .organize) }
        }
        let corrected = results.contains(where: \.corrected)
        let mode: CleanupMode? = corrected ? (results.count == 1 && results[0].cleanupMode == .organize ? .organize : .literal) : nil
        return RecoveryTranscript(text: literal, raw: raw.isEmpty ? nil : raw, mode: mode,
                                  style: mode == .literal ? options.correctionProfile : nil)
    }

    private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func final(from stream: StreamSession, timeout: Duration) async throws -> FinalResult {
        try await withThrowingTaskGroup(of: FinalResult.self) { group in
            group.addTask {
                for await event in stream.events {
                    switch event {
                    case .message(.final(let result)): return result
                    case .message(.error(let code, _)): throw RecoveryTranscriptionError.server(code)
                    case .closed: throw RecoveryTranscriptionError.unavailable
                    default: continue
                    }
                }
                throw RecoveryTranscriptionError.unavailable
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw RecoveryTranscriptionError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw RecoveryTranscriptionError.unavailable }
            return result
        }
    }
}
