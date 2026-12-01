import ChirpCore
import Foundation
import Testing

/// A clock the test advances by hand: `sleep` returns once the clock has passed its deadline.
private final class MediaTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var waiters: [(deadline: TimeInterval, continuation: CheckedContinuation<Void, Never>)] = []

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            lock.withLock { waiters.append((now + seconds, continuation)) }
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due: [CheckedContinuation<Void, Never>] = lock.withLock {
            now += seconds
            let ready = waiters.filter { $0.deadline <= now }
            waiters.removeAll { $0.deadline <= now }
            return ready.map(\.continuation)
        }
        due.forEach { $0.resume() }
    }
}

/// A Now Playing player: explicit pause/play, reads counted; a read or a pause can take `delay` on the test clock.
private actor FakePlayer: MediaPlayerControl {
    var state: NowPlaying?
    private(set) var commands: [String] = []
    private(set) var reads = 0
    var readDelay: TimeInterval = 0
    var pauseDelay: TimeInterval = 0
    let clock: MediaTestClock

    init(_ state: NowPlaying?, clock: MediaTestClock) {
        self.state = state
        self.clock = clock
    }

    func set(_ state: NowPlaying?) { self.state = state }
    func setReadDelay(_ d: TimeInterval) { readDelay = d }
    func setPauseDelay(_ d: TimeInterval) { pauseDelay = d }

    func nowPlaying() async -> NowPlaying? {
        reads += 1
        if readDelay > 0 { await clock.sleep(readDelay) }
        return state
    }
    func pause() async {
        commands.append("pause")
        if pauseDelay > 0 { await clock.sleep(pauseDelay) }
        state?.isPlaying = false
    }
    func play() async {
        commands.append("play")
        state?.isPlaying = true
    }
}

@MainActor
private final class Rig {
    let clock = MediaTestClock()
    let player: FakePlayer
    let coordinator: MediaPauseCoordinator
    var armed: [NowPlaying] = []
    var disarms = 0
    var enabled = true
    var events: [String] = []

    static let spotify = NowPlaying(isPlaying: true, bundleID: "com.spotify.client", pid: 42)

    init(_ state: NowPlaying? = Rig.spotify) {
        player = FakePlayer(state, clock: clock)
        let clock = self.clock
        var armHook: (NowPlaying) -> Void = { _ in }
        var disarmHook: () -> Void = {}
        var enabledHook: () -> Bool = { true }
        coordinator = MediaPauseCoordinator(
            player: player,
            guardHold: .init(arm: { armHook($0) }, disarm: { disarmHook() }),
            isEnabled: { enabledHook() },
            sleep: { await clock.sleep($0) })
        armHook = { [unowned self] in self.armed.append($0) }
        disarmHook = { [unowned self] in self.disarms += 1 }
        enabledHook = { [unowned self] in self.enabled }
        coordinator.isEnabled = { [unowned self] in self.enabled }
        coordinator.onEvent = { [unowned self] event, _ in self.events.append(event) }
    }

    /// Lets every ready task run.
    func settle() async {
        for _ in 0..<40 { await Task.yield() }
    }

    func advance(_ seconds: TimeInterval) async {
        await settle()
        clock.advance(seconds)
        await settle()
    }

    var commands: [String] { get async { await player.commands } }
}

@MainActor
@Suite struct MediaPauseTests {
    @Test func pausesWhatIsPlayingAndPlaysItAgainAfter() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        #expect(await rig.commands == ["pause"])
        #expect(rig.coordinator.held == Rig.spotify)
        #expect(rig.armed == [Rig.spotify])

        rig.coordinator.captureEnded()
        await rig.settle()
        #expect(await rig.commands == ["pause"], "waits resumeDelay before playing")
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause", "play"])
        #expect(rig.coordinator.held == nil)
        #expect(rig.disarms == 1)
        #expect(rig.events == ["paused", "resumed"])
    }

    @Test func nothingPlayingIsNeverTouched() async {
        for state in [NowPlaying(isPlaying: false, bundleID: "com.apple.Music", pid: 7), nil] {
            let rig = Rig(state)
            rig.coordinator.captureStarted()
            await rig.settle()
            rig.coordinator.captureEnded()
            await rig.advance(5)
            #expect(await rig.commands == [], "never starts music that was not playing")
            #expect(rig.armed.isEmpty)
        }
    }

    @Test func turnedOffDoesNotEvenRead() async {
        let rig = Rig()
        rig.enabled = false
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.coordinator.captureEnded()
        await rig.advance(5)
        #expect(await rig.player.reads == 0)
        #expect(await rig.commands == [])
    }

    @Test func aHoldToTalkTapNeverTouchesTheMusic() async {
        let rig = Rig()
        rig.coordinator.captureStarted(pauseDelay: MediaPauseCoordinator.pauseDelay(for: .holdToTalk))
        await rig.advance(0.1)
        rig.coordinator.captureEnded()   // let go before the tap threshold
        await rig.advance(5)
        #expect(await rig.player.reads == 0)
        #expect(await rig.commands == [])
    }

    @Test func aHoldPausesOnceItOutlastsTheTapThreshold() async {
        let rig = Rig()
        rig.coordinator.captureStarted(pauseDelay: MediaPauseCoordinator.pauseDelay(for: .holdToTalk))
        await rig.settle()
        #expect(await rig.commands == [])
        await rig.advance(0.3)
        #expect(await rig.commands == ["pause"])
    }

    @Test func aDictationThatEndsWhileTheStateIsReadPausesNothing() async {
        let rig = Rig()
        await rig.player.setReadDelay(0.2)
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.coordinator.captureEnded()
        await rig.advance(0.2)   // the read answers "playing", but the dictation is over
        await rig.advance(5)
        #expect(await rig.commands == [])
        #expect(rig.events == ["skipped"])
    }

    @Test func aDictationThatEndsWhileThePauseIsSentPlaysItAgain() async {
        let rig = Rig()
        await rig.player.setPauseDelay(0.2)
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.coordinator.captureEnded()
        await rig.advance(0.2)
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause", "play"])
        #expect(rig.coordinator.held == nil)
        #expect(rig.armed.count == 1 && rig.disarms == 1)
    }

    @Test func backToBackDictationsKeepOnePause() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.coordinator.captureEnded()
        await rig.advance(0.2)          // within resumeDelay
        rig.coordinator.captureStarted()
        await rig.advance(1)
        #expect(await rig.commands == ["pause"], "no play between them")
        rig.coordinator.captureEnded()
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause", "play"])
        #expect(rig.armed.count == 1 && rig.disarms == 1)
    }

    @Test func repeatedStartsAndEndsAreIgnored() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.coordinator.captureEnded()
        rig.coordinator.captureEnded()
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause", "play"])
        #expect(await rig.player.reads == 2, "one read to pause, one to check before playing")
    }

    @Test func theUserPressingPlayDuringTheDictationTakesOver() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        await rig.advance(2)            // a poll sees it paused
        await rig.player.set(Rig.spotify)   // the user presses play
        await rig.advance(2)
        #expect(rig.coordinator.held == nil)
        #expect(rig.disarms == 1)
        await rig.player.set(NowPlaying(isPlaying: false, bundleID: "com.spotify.client", pid: 42))   // …and pause again
        rig.coordinator.captureEnded()
        await rig.advance(1)
        #expect(await rig.commands == ["pause"], "the user's own pause is left alone")
        #expect(rig.events == ["paused", "released"])
    }

    @Test func playingAgainAtTheEndIsLeftAlone() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        await rig.player.set(Rig.spotify)   // the user pressed play before any poll
        rig.coordinator.captureEnded()
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause"])
        #expect(rig.coordinator.held == nil && rig.disarms == 1)
    }

    @Test func anotherPlayerAtTheEndIsNotStarted() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        await rig.player.set(NowPlaying(isPlaying: false, bundleID: "com.apple.Music", pid: 99))
        rig.coordinator.captureEnded()
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause"])
    }

    @Test func switchingPlayerDuringTheDictationLetsGo() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        await rig.player.set(NowPlaying(isPlaying: false, bundleID: "com.apple.Music", pid: 99))
        await rig.advance(2)
        #expect(rig.coordinator.held == nil)
        await rig.player.set(NowPlaying(isPlaying: false, bundleID: "com.spotify.client", pid: 42))
        rig.coordinator.captureEnded()
        await rig.advance(1)
        #expect(await rig.commands == ["pause"])
    }

    @Test func releaseNowPlaysItAgainAtOnce() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        await rig.coordinator.releaseNow()
        #expect(await rig.commands == ["pause", "play"])
        #expect(rig.coordinator.held == nil && !rig.coordinator.isCapturing)
    }

    @Test func turningItOffMidDictationStillPlaysWhatItPaused() async {
        let rig = Rig()
        rig.coordinator.captureStarted()
        await rig.settle()
        rig.enabled = false
        rig.coordinator.captureEnded()
        await rig.advance(0.4)
        #expect(await rig.commands == ["pause", "play"])
    }

    @Test func dictationStatesMapToCapture() async {
        let rig = Rig()
        let c = rig.coordinator
        c.dictationChanged(from: .idle, to: .connecting, mode: .autoStop)
        #expect(c.isCapturing)
        c.dictationChanged(from: .connecting, to: .listening, mode: .autoStop)
        #expect(c.isCapturing)
        c.dictationChanged(from: .listening, to: .finalizing, mode: .autoStop)
        #expect(!c.isCapturing, "the microphone closes when finishing starts")
        c.dictationChanged(from: .finalizing, to: .correcting, mode: .autoStop)
        #expect(!c.isCapturing)
        c.dictationChanged(from: .error("x"), to: .connecting, mode: .autoStop)
        c.dictationChanged(from: .connecting, to: .error("No microphone signal"), mode: .autoStop)
        #expect(!c.isCapturing, "an error ends it")
        c.dictationChanged(from: .idle, to: .connecting, mode: .autoStop)
        c.dictationChanged(from: .listening, to: .idle, mode: .autoStop)
        #expect(!c.isCapturing, "Esc ends it")
        #expect(MediaPauseCoordinator.pauseDelay(for: .holdToTalk) == DictationMachine.tapThreshold)
        #expect(MediaPauseCoordinator.pauseDelay(for: .autoStop) == 0)
    }

    @Test func shouldPlayOnlyTheSamePausedPlayer() {
        let paused = NowPlaying(isPlaying: true, bundleID: "com.spotify.client", pid: 42)
        #expect(MediaPauseCoordinator.shouldPlay(paused: paused, now: NowPlaying(isPlaying: false, bundleID: "com.spotify.client", pid: 42)))
        #expect(!MediaPauseCoordinator.shouldPlay(paused: paused, now: NowPlaying(isPlaying: true, bundleID: "com.spotify.client", pid: 42)))
        #expect(!MediaPauseCoordinator.shouldPlay(paused: paused, now: NowPlaying(isPlaying: false, bundleID: "com.spotify.client", pid: 43)),
                "relaunched player: not the one Chirp paused")
        #expect(!MediaPauseCoordinator.shouldPlay(paused: paused, now: NowPlaying(isPlaying: false)), "no player now")
        #expect(MediaPauseCoordinator.shouldPlay(paused: paused, now: nil), "unreadable: Chirp did pause it")
        #expect(NowPlaying(isPlaying: false, bundleID: "a").isSamePlayer(as: NowPlaying(isPlaying: true, bundleID: "a")))
    }

    @Test func theGuardPlaysOnlyWhenChirpWentAwayHoldingThePause() {
        #expect(MediaGuardProtocol.released("release\n"))
        #expect(MediaGuardProtocol.released("release"))
        #expect(!MediaGuardProtocol.released(""), "end of input alone: Chirp died")
        #expect(!MediaGuardProtocol.released("rel"))
        #expect(LaunchMode.parse(["--media-guard", "42", "com.spotify.client"]) == .mediaGuard(pid: 42, bundleID: "com.spotify.client"))
        #expect(LaunchMode.parse(["--media-guard", "42"]) == .mediaGuard(pid: 42, bundleID: nil))
        #expect(LaunchMode.parse(["--media-guard"]) == .usage(exitCode: 64))
        #expect(LaunchMode.parse(["--media-guard", "x"]) == .usage(exitCode: 64))
    }

    @Test func theSettingIsOnByDefaultAndPersists() {
        let defaults = UserDefaults(suiteName: "media-pause-\(UUID().uuidString)")!
        #expect(Preferences(defaults: defaults).pauseMediaWhileDictating)
        Preferences(defaults: defaults).pauseMediaWhileDictating = false
        #expect(!Preferences(defaults: defaults).pauseMediaWhileDictating)
        Preferences(defaults: defaults).pauseMediaWhileDictating = true
        #expect(Preferences(defaults: defaults).pauseMediaWhileDictating)
    }
}
