import Foundation

/// The system's Now Playing app (Music, Spotify, a browser tab…) and whether it is playing.
public struct NowPlaying: Equatable, Sendable {
    public var isPlaying: Bool
    public var bundleID: String?
    /// The player's process; 0 when unknown.
    public var pid: Int32

    public init(isPlaying: Bool, bundleID: String? = nil, pid: Int32 = 0) {
        self.isPlaying = isPlaying
        self.bundleID = bundleID
        self.pid = pid
    }

    /// The same player as `other`: the process when both know it, else the app.
    public func isSamePlayer(as other: NowPlaying) -> Bool {
        if pid != 0, other.pid != 0 { return pid == other.pid }
        return bundleID == other.bundleID
    }
}

/// The system media player as `MediaPauseCoordinator` drives it: explicit pause and play, never a toggle, so a command
/// can never start something that was not playing.
public protocol MediaPlayerControl: Sendable {
    /// What is playing now; nil when it cannot be read.
    func nowPlaying() async -> NowPlaying?
    func pause() async
    func play() async
}

/// Pauses what is playing while a dictation has the microphone open, and plays it again afterwards — only when Chirp
/// was the one that paused it.
///
/// - Starts: `captureStarted` reads the Now Playing state (after `pauseDelay`, so a hold-to-talk press too short to be
///   a dictation never touches it) and pauses only a player that is playing. A dictation that already ended by then
///   pauses nothing.
/// - Ends: `captureEnded` plays it again after `resumeDelay`, so back-to-back dictations keep one pause instead of
///   blipping the music between them. It plays only the same player, and only if it is still paused.
/// - The user takes over: while it holds a pause it checks every `pollInterval`; once it has seen the player paused,
///   seeing it play again (the user pressed play) or another player means the user took over, and Chirp lets go.
/// - Crash or quit: `guardHold` is armed while a pause is held (a helper process that plays it again if Chirp dies
///   holding it) and disarmed when the pause is released.
@MainActor
public final class MediaPauseCoordinator {
    public struct Timing: Sendable {
        public var resumeDelay: TimeInterval
        public var pollInterval: TimeInterval
        public init(resumeDelay: TimeInterval = 0.4, pollInterval: TimeInterval = 2) {
            self.resumeDelay = resumeDelay
            self.pollInterval = pollInterval
        }
    }

    /// The crash guard: `arm` while a pause is held, `disarm` once released.
    public struct Guard {
        public var arm: @MainActor (NowPlaying) -> Void
        public var disarm: @MainActor () -> Void
        public init(arm: @escaping @MainActor (NowPlaying) -> Void = { _ in }, disarm: @escaping @MainActor () -> Void = {}) {
            self.arm = arm
            self.disarm = disarm
        }
    }

    /// Read on each `captureStarted` (the setting can change between dictations).
    public var isEnabled: () -> Bool
    /// What Chirp paused and still holds paused.
    public private(set) var held: NowPlaying?
    public private(set) var isCapturing = false
    /// Events for the log: "paused", "resumed", "released" (user took over, or nothing to resume), "skipped".
    public var onEvent: (String, NowPlaying?) -> Void = { _, _ in }

    private let player: MediaPlayerControl
    private let timing: Timing
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let guardHold: Guard
    private var generation = 0
    private var pauseTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?

    public init(player: MediaPlayerControl, timing: Timing = Timing(), guardHold: Guard = Guard(),
                isEnabled: @escaping () -> Bool = { true },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.player = player
        self.timing = timing
        self.guardHold = guardHold
        self.isEnabled = isEnabled
        self.sleep = sleep
    }

    /// The dictation states with the microphone open: entering one starts a capture, leaving it ends it.
    public nonisolated static func capturesAudio(_ state: DictationState) -> Bool {
        state == .connecting || state == .listening
    }

    /// A press shorter than this is dropped in hold to talk (`DictationMachine.tapThreshold`): wait that long before
    /// pausing, so a stray tap never touches the music.
    public nonisolated static func pauseDelay(for mode: ActivationMode) -> TimeInterval {
        mode == .holdToTalk ? DictationMachine.tapThreshold : 0
    }

    /// Play what Chirp paused again? Only the same player, and only while it is still paused: one already playing
    /// again (the user pressed play) or another player is left alone. Unreadable state plays it (Chirp did pause it).
    public nonisolated static func shouldPlay(paused: NowPlaying, now: NowPlaying?) -> Bool {
        guard let now else { return true }
        return !now.isPlaying && now.isSamePlayer(as: paused)
    }

    /// Called on every dictation state change: starts or ends the capture.
    public func dictationChanged(from before: DictationState, to after: DictationState, mode: ActivationMode) {
        let was = Self.capturesAudio(before), now = Self.capturesAudio(after)
        guard was != now else { return }
        if now { captureStarted(pauseDelay: Self.pauseDelay(for: mode)) } else { captureEnded() }
    }

    public func captureStarted(pauseDelay: TimeInterval = 0) {
        guard !isCapturing else { return }
        isCapturing = true
        generation += 1
        let gen = generation
        // Back to back: the last dictation's pause is still held, so keep it instead of playing it again.
        resumeTask?.cancel()
        resumeTask = nil
        if held != nil { watch(); return }
        guard isEnabled() else { return }
        pauseTask = Task { [weak self] in
            if pauseDelay > 0 { try? await self?.sleep(pauseDelay) }
            guard let self, self.generation == gen, self.isCapturing else { return }
            guard let now = await self.player.nowPlaying(), now.isPlaying else { return }
            // A short dictation that already ended (or a new one) pauses nothing.
            guard self.generation == gen, self.isCapturing, self.held == nil else { self.onEvent("skipped", now); return }
            await self.player.pause()
            self.held = now
            self.guardHold.arm(now)
            self.onEvent("paused", now)
            if self.isCapturing { self.watch() } else { self.scheduleResume() }
        }
    }

    public func captureEnded() {
        guard isCapturing else { return }
        isCapturing = false
        watchTask?.cancel()
        watchTask = nil
        if held != nil { scheduleResume() }
        // A pause still being decided sees `isCapturing` false and pauses nothing (or resumes what it just paused).
    }

    /// Plays the held pause again now (Chirp quits normally). The guard covers a crash.
    public func releaseNow() async {
        pauseTask?.cancel()
        resumeTask?.cancel()
        watchTask?.cancel()
        isCapturing = false
        await resume()
    }

    private func scheduleResume() {
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            guard let delay = self?.timing.resumeDelay else { return }
            do { try await self?.sleep(delay) } catch { return }
            guard let self, !Task.isCancelled, !self.isCapturing else { return }
            await self.resume()
        }
    }

    private func resume() async {
        guard let paused = held else { return }
        let now = await player.nowPlaying()
        // A new dictation started while this read: keep holding.
        guard !isCapturing, held == paused else { return }
        held = nil
        guardHold.disarm()
        guard Self.shouldPlay(paused: paused, now: now) else {
            onEvent("released", now)
            return
        }
        await player.play()
        onEvent("resumed", paused)
    }

    /// While a pause is held during a capture: the user pressing play (after Chirp saw it paused) or switching
    /// player means they took over.
    private func watch() {
        watchTask?.cancel()
        let interval = timing.pollInterval
        watchTask = Task { [weak self] in
            var sawPaused = false
            while true {
                do { try await self?.sleep(interval) } catch { return }
                guard let self, !Task.isCancelled, self.isCapturing, let paused = self.held else { return }
                guard let now = await self.player.nowPlaying() else { continue }
                guard !Task.isCancelled, self.isCapturing, self.held == paused else { return }
                if !now.isSamePlayer(as: paused) || (now.isPlaying && sawPaused) {
                    self.held = nil
                    self.guardHold.disarm()
                    self.onEvent("released", now)
                    return
                }
                if !now.isPlaying { sawPaused = true }
            }
        }
    }
}

/// The crash guard's protocol (`ChirpMac --media-guard <pid> [bundle]`): Chirp holds its standard input open while a
/// pause is held and writes `release` when it lets go. End of input without `release` means Chirp went away holding
/// the pause (it crashed, or quit), so the guard plays that player again (`MediaPauseCoordinator.shouldPlay`).
public enum MediaGuardProtocol {
    public static let release = "release"

    public static func released(_ input: String) -> Bool {
        input.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == release }
    }
}
