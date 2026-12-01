import ChirpCore
import Foundation

/// The system's Now Playing player, for pausing music while dictating (`MediaPauseCoordinator`).
///
/// Commands go through MediaRemote's `MRMediaRemoteSendCommand` (explicit pause and play, never the play/pause
/// toggle a media key sends), which reaches whatever app owns Now Playing: Music, Spotify, a browser tab, Podcasts…
/// Since macOS 15.4 MediaRemote no longer answers a third-party app's reads (is it playing, which app), so the state
/// is read through `osascript`, an Apple binary it still answers, in about 60 ms. No permission prompt is involved.
struct SystemMediaPlayer: MediaPlayerControl {
    private static let commandPlay: UInt32 = 0
    private static let commandPause: UInt32 = 1

    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
    nonisolated(unsafe) private static let sendCommand: SendCommand? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommand.self)
    }()

    /// Reads MediaRemote's Now Playing request API; prints `{"playing":…,"bundle":…,"pid":…}`.
    static let readScript = """
        ObjC.import('Foundation');
        $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
        const R = $.NSClassFromString('MRNowPlayingRequest');
        let out = {playing: false, bundle: null, pid: 0};
        if (R && !R.isNil()) {
          out.playing = !!R.localIsPlaying;
          const path = R.localNowPlayingPlayerPath;
          const client = path && !path.isNil() ? path.client : null;
          if (client && !client.isNil()) {
            out.bundle = ObjC.unwrap(client.bundleIdentifier) || null;
            out.pid = Number(client.processIdentifier) || 0;
          }
        }
        JSON.stringify(out);
        """

    func nowPlaying() async -> NowPlaying? {
        guard let data = await Self.run("/usr/bin/osascript", ["-l", "JavaScript", "-e", Self.readScript], timeout: 2) else { return nil }
        return Self.parse(data)
    }

    static func parse(_ data: Data) -> NowPlaying? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let playing = object["playing"] as? Bool else { return nil }
        return NowPlaying(isPlaying: playing, bundleID: object["bundle"] as? String,
                          pid: Int32(truncatingIfNeeded: (object["pid"] as? Int) ?? 0))
    }

    func pause() async { _ = Self.sendCommand?(Self.commandPause, nil) }
    func play() async { _ = Self.sendCommand?(Self.commandPlay, nil) }

    /// Synchronous play, for the crash guard (a command-line run with no run loop to spare).
    static func playNow() { _ = sendCommand?(commandPlay, nil) }

    /// Runs a tool and returns its standard output, or nil on failure or after `timeout` seconds.
    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync(tool, arguments, timeout: timeout))
            }
        }
    }

    static func runSync(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        return process.terminationStatus == 0 ? data : nil
    }
}

extension SystemMediaPlayer {
    /// One synchronous read, for the crash guard.
    static func nowPlayingNow() -> NowPlaying? {
        runSync("/usr/bin/osascript", ["-l", "JavaScript", "-e", readScript], timeout: 2).flatMap(parse)
    }
}

/// The crash guard (`ChirpMac --media-guard`): a child process that holds a pipe from Chirp while a pause is held.
/// `disarm` writes `release`; if Chirp dies first, the pipe closes without it and the guard plays the player again.
@MainActor
final class MediaPauseGuard {
    private var process: Process?
    private var input: Pipe?

    func arm(_ paused: NowPlaying) {
        disarm()
        guard let executable = Bundle.main.executableURL else { return }
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["--media-guard", String(paused.pid)] + (paused.bundleID.map { [$0] } ?? [])
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            chirpLog.error("media guard failed to start")
            return
        }
        self.process = process
        input = pipe
    }

    func disarm() {
        guard let pipe = input else { return }
        try? pipe.fileHandleForWriting.write(contentsOf: Data((MediaGuardProtocol.release + "\n").utf8))
        try? pipe.fileHandleForWriting.close()
        input = nil
        process = nil
    }

    /// The guard's own run: wait for Chirp to release, or to go away.
    nonisolated static func run(pid: Int32, bundleID: String?) -> Int32 {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        if MediaGuardProtocol.released(String(decoding: input, as: UTF8.self)) { return 0 }
        let paused = NowPlaying(isPlaying: false, bundleID: bundleID, pid: pid)
        let now = SystemMediaPlayer.nowPlayingNow()
        guard MediaPauseCoordinator.shouldPlay(paused: paused, now: now) else { return 0 }
        SystemMediaPlayer.playNow()
        // The command is delivered asynchronously: give it a moment before this process exits.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        chirpLog.info("media guard resumed after chirp exited app=\(bundleID ?? "-", privacy: .public)")
        return 0
    }
}
