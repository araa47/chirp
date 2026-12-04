import AppKit
import AVFoundation
import Foundation
import Testing
@testable import ChirpCore
@testable import ChirpUI

@Suite struct DictationParityTests {
    @Test func segmentBoundariesMatchPhones() {
        var s = RollingDictationSegmenter()
        let cut1 = s.feed(rms: 0.5, duration: 44)
        #expect(!cut1)
        let cut2 = s.feed(rms: 0, duration: 0.6)
        #expect(!cut2)
        let cut3 = s.feed(rms: 0, duration: 0.4)
        #expect(cut3)
        s = RollingDictationSegmenter()
        let cut4 = s.feed(rms: 0.5, duration: 70)
        #expect(!cut4)
        let cut5 = s.feed(rms: 0, duration: 0.3)
        #expect(cut5)
        s = RollingDictationSegmenter()
        let cut6 = s.feed(rms: 0.5, duration: 89.9)
        #expect(!cut6)
        let cut7 = s.feed(rms: 0.5, duration: 0.1)
        #expect(cut7)
        #expect(RollingDictationSegmenter.maxTotal == 600)
    }

    /// Segment joining keeps a line break the speaker's text already has and otherwise adds one space.
    @Test func segmentJoinKeepsBreaksAndSpaces() {
        #expect(RollingDictationSession.join(["one\n", "two", "", "three"]) == "one\ntwo three")
    }

    @Test @MainActor func privateSessionEndsOnTimerLockOrProcessEnd() {
        var clock: TimeInterval = 100
        let privacy = PrivateSession(now: { clock })
        #expect(!privacy.isActive)
        privacy.setEnabled(true)
        clock += 3599
        #expect(privacy.isActive)
        clock += 1
        privacy.expireIfNeeded()
        #expect(!privacy.isActive)
        privacy.setEnabled(true)
        privacy.screenLocked()
        #expect(!privacy.isActive)
        privacy.setEnabled(true)
        #expect(!PrivateSession().isActive)
        privacy.setEnabled(false)
        #expect(!privacy.isActive)
    }

    @Test @MainActor func privateMenuAndHUDState() {
        var inputs = MenuInputs()
        inputs.health = Health(ready: true)
        #expect(!MenuContent.header(inputs).status.contains("Private session"))
        inputs.privateSession = true
        #expect(MenuContent.header(inputs).status.contains("Private session"))
        let row = MenuContent.entries(inputs).first { $0.action == .togglePrivateSession }
        #expect(row?.mark == .on && row?.title == "Private session")
        let model = HUDModel()
        model.privateSession = true
        model.duration = "2:01 / 10:00"
        model.reset()
        #expect(!model.privateSession && model.duration == nil)
        var state = SettingsState()
        state.privateSession = true
        let form = SettingsForm(state)
        form.apply(state, full: true)
        #expect(form.privateSession.state == .on)
        state.privateSession = false
        form.apply(state)
        #expect(form.privateSession.state == .off)
    }
}

/// Real StreamSessions with controllable transports: test rolling orchestration, not a duplicate state model.
private final class RollingSocket: StreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let messages: AsyncStream<URLSessionWebSocketTask.Message>
    private let input: AsyncStream<URLSessionWebSocketTask.Message>.Continuation
    let starts: AsyncStream<Void>
    private let started: AsyncStream<Void>.Continuation
    let stops: AsyncStream<Void>
    private let stopped: AsyncStream<Void>.Continuation
    private var bytes = 0
    private var frames: [Data] = []
    private var texts: [String] = []
    private var cancelled = false
    var audioBytes: Int { lock.withLock { bytes } }
    /// Every text frame sent (`start`, `stop`, `cancel`), as JSON objects.
    var controlFrames: [[String: Any]] {
        lock.withLock { texts }.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    var startFrame: [String: Any]? { controlFrames.first { $0["type"] as? String == "start" } }
    var stopFrame: [String: Any]? { controlFrames.first { $0["type"] as? String == "stop" } }
    var audioFrames: [Data] { lock.withLock { frames } }
    var audio: Data { lock.withLock { frames.reduce(into: Data()) { $0.append($1) } } }
    var didClose: Bool { lock.withLock { cancelled } }
    init() {
        (messages, input) = AsyncStream.makeStream()
        (starts, started) = AsyncStream.makeStream()
        (stops, stopped) = AsyncStream.makeStream()
    }
    func resume() {}
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        switch message {
        case .data(let data): lock.withLock { bytes += data.count; frames.append(data) }
        case .string(let text):
            lock.withLock { texts.append(text) }
            if text.contains("\"type\":\"start\"") {
                input.yield(.string(#"{"type":"ready","session":"test","debug_retention":false}"#))
                started.yield()
            }
            if text.contains("\"type\":\"stop\"") { stopped.yield() }
        @unknown default: break
        }
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = messages.makeAsyncIterator()
        guard let message = await iterator.next() else { throw URLError(.cancelled) }
        return message
    }
    func cancel(with code: URLSessionWebSocketTask.CloseCode) {
        lock.withLock { cancelled = true }
        input.finish()
    }
    func emit(_ json: String) { input.yield(.string(json)) }
    func final(_ text: String, raw: String? = nil, corrected: Bool = true) {
        let data = try! JSONSerialization.data(withJSONObject: ["type": "final", "text": text, "raw": raw ?? text, "corrected": corrected])
        input.yield(.string(String(decoding: data, as: UTF8.self)))
    }
    func waitForStart() async { for await _ in starts { break } }
    func waitForStop() async { for await _ in stops { break } }
}

private final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    var all: [Bool] { lock.withLock { values } }
    func append(_ value: Bool) { lock.withLock { values.append(value) } }
}

private final class RollingSockets: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [RollingSocket] = []
    var all: [RollingSocket] { lock.withLock { sockets } }
    func make(options: StartOptions = StartOptions()) -> StreamSession {
        let socket = RollingSocket()
        lock.withLock { sockets.append(socket) }
        var limits = StreamLimits()
        // Fast-forward the audio clock without the real-time producer's socket backpressure.
        limits.maxQueuedBytes = 20_000_000
        return StreamSession(transport: socket, options: options, limits: limits)
    }
}

@Suite(.timeLimit(.minutes(1))) struct RollingDictationTests {
    private func audio(_ seconds: Double) -> Data {
        let count = Int(seconds * PCMConverter.sampleRate)
        return [Int16](repeating: 10_000, count: count).withUnsafeBytes { Data($0) }
    }
    private func result(_ session: RollingDictationSession) async -> FinalResult? {
        for await event in session.events {
            if case .message(.final(let final)) = event { return final }
        }
        return nil
    }

    @Test(arguments: [1, 1_600, 3_200])
    func slicedFramesPreserveBytesAndCompleteSampleTails(prefix: Int) async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        var expected = Data()
        // Include empty/one-byte slices, partial frames and an odd trailing byte (not a complete PCM16 sample).
        for count in [0, 1, 42, 642, 1_600, 3_243] {
            let payload = Data((0..<count).map { UInt8($0 % 251) })
            var storage = Data(repeating: 0xEE, count: prefix)
            storage.append(payload)
            let sliced = storage.dropFirst(prefix)
            #expect(sliced.startIndex == prefix)
            session.sendAudio(sliced)
            expected.append(payload.prefix(count / 2 * 2))
        }
        await session.stop()
        let socket = try #require(sockets.all.first)
        await socket.waitForStop()
        #expect(sockets.all.count == 1)
        #expect(socket.audio == expected)
        #expect(socket.audioFrames.map(\.count) == [42, 642, 1_600, 1_600, 1_600, 42])
        await session.close()
    }

    @Test(arguments: [16_000.0, 48_000.0])
    func repeatedConverterFramesAndFlushPreserveBytes(rate: Double) async throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                               channels: 2, interleaved: false))
        let converter = try #require(PCMConverter(from: format))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 0.064)))
        buffer.frameLength = buffer.frameCapacity
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        var expected = Data()
        var sawSlicedFrame = false
        for callback in 0..<7 {
            for channel in 0..<2 {
                for i in 0..<Int(buffer.frameLength) {
                    buffer.floatChannelData![channel][i] = Float((callback * 13 + i) % 101) / 200
                }
            }
            for frame in converter.frames(from: buffer) {
                sawSlicedFrame = sawSlicedFrame || frame.startIndex > 0
                expected.append(frame)
                session.sendAudio(frame)
            }
        }
        #expect(sawSlicedFrame)
        let tail = try #require(converter.flush())
        #expect(tail.count > 0 && tail.count < PCMConverter.frameBytes)
        expected.append(tail)
        session.sendAudio(tail)
        await session.stop()
        let socket = try #require(sockets.all.first)
        await socket.waitForStop()
        #expect(sockets.all.count == 1)
        #expect(socket.audio == expected)
        #expect(socket.audioFrames.last?.count == tail.count)
        await session.close()
    }

    @Test func oversizedSlicedInputPreservesBytesAcrossRollingBoundaries() async throws {
        // Vary every sample, staying above the silence threshold so the cuts are at 90 s.
        // Typed closure: the untyped form took ~2 s to type-check on Swift 6.4.
        let samples = (0..<181 * 16_000 + 321).map { (i: Int) -> Int16 in Int16(10_000 + i % 20_000).littleEndian }
        let expected = samples.withUnsafeBytes { Data($0) }
        var storage = Data(repeating: 0xEE, count: 3_200)
        storage.append(expected)
        storage.append(0xFF) // Incomplete final PCM16 sample is ignored, as for ordinary frames.
        let sliced = storage.dropFirst(3_200)
        #expect(sliced.startIndex == 3_200)
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(sliced)
        await session.stop()
        #expect(sockets.all.count == 3)
        for socket in sockets.all { await socket.waitForStop() }
        #expect(sockets.all.map(\.audioBytes) == [90 * 32_000, 90 * 32_000, 32_642])
        let received = sockets.all.reduce(into: Data()) { $0.append($1.audio) }
        #expect(received == expected)
        #expect(sockets.all.flatMap(\.audioFrames).allSatisfy { $0.count <= 1_600 && $0.count.isMultiple(of: 2) })
        #expect(sockets.all.last?.audioFrames.last?.count == 642)
        await session.close()
    }

    @Test @MainActor func past119SecondsFinalsCommitInCaptureOrderWithWholeRawReplacement() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(35))
        await session.stop()
        #expect(sockets.all.count == 2)
        for socket in sockets.all { await socket.waitForStop() }
        sockets.all[1].final("Second.", raw: "second")
        sockets.all[0].final("First.", raw: "first")
        let final = try #require(await result(session))
        #expect(final.text == "First. Second." && final.raw == "first second" && final.canUseRaw)
        #expect(sockets.all.map(\.audioBytes) == [90 * 32_000, 35 * 32_000])
        let system = FakeSystem(), board = FakePasteboard()
        system.ax = .verified(NSRange(location: 0, length: final.raw.utf16.count))
        let inserter = system.inserter(board: board)
        #expect(await inserter.insert(final.raw, undoRaw: final.raw, undoWindow: TextInserter.swapWindow) == .inserted(.ax))
        #expect(await inserter.replaceInserted(with: final.text))
        #expect(await inserter.useRaw() == .inserted(.ax))
        #expect(system.calls == ["ax", "axReplace:0,12:first second→First. Second.",
                                 "axReplace:0,14:First. Second.→first second"])
        inserter.forgetUndo()
        await session.close()
    }

    @Test func cancelAllSocketsDiscardsLateFinals() async {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(31))
        for socket in sockets.all { await socket.waitForStart() }
        await session.cancel()
        for socket in sockets.all { socket.final("Late.") }
        #expect(await result(session) == nil)
        #expect(sockets.all.allSatisfy { $0.didClose })
    }

    @Test func tenMinuteLimitNeverSendsOversizedUtterance() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(601))
        #expect(sockets.all.count == 7)
        for (index, socket) in sockets.all.enumerated() {
            await socket.waitForStop()
            socket.final("\(index)")
        }
        let final = try #require(await result(session))
        #expect(final.text == "0 1 2 3 4 5 6")
        #expect(sockets.all.map(\.audioBytes).reduce(0, +) == 600 * 32_000)
        #expect(sockets.all.allSatisfy { $0.audioBytes <= 90 * 32_000 })
        await session.close()
    }

    /// "Keep listening until I stop": no ceiling. Segments keep rolling under the 120 s cap until the user stops.
    @Test func keepListeningRollsPastTenMinutesUntilStopped() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, maxTotal: nil, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(700))
        #expect(sockets.all.count == 8)
        session.sendAudio(audio(1))
        await session.stop()
        for (index, socket) in sockets.all.enumerated() {
            await socket.waitForStop()
            socket.final(index == 3 ? "" : "\(index)")   // a silent middle segment is no error
        }
        // Counted once every segment has its stop: a socket's audio arrives ahead of its stop, not at `sendAudio`.
        #expect(sockets.all.map(\.audioBytes).reduce(0, +) == 701 * 32_000)
        #expect(sockets.all.allSatisfy { $0.audioBytes <= 90 * 32_000 })
        let final = try #require(await result(session))
        #expect(final.text == "0 1 2 4 5 6 7")
        await session.close()
    }

    /// #417 case 17a: dictation has no spoken commands. A `spokenCommands = true` stored by an earlier version is never
    /// read: a dictation ending in "new paragraph" is inserted verbatim, and Settings has no Spoken commands toggle.
    @Test @MainActor func legacySpokenCommandsPreferenceIsIgnoredAndTextStaysVerbatim() async throws {
        let suite = "chirp-legacy-commands-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "spokenCommands")
        let prefs = Preferences(defaults: defaults)
        #expect(!Mirror(reflecting: prefs).children.contains { $0.label == "spokenCommands" })
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, makeStream: { sockets.make() })
        await session.open()
        await session.stop()
        await sockets.all[0].waitForStop()
        sockets.all[0].final("Thanks for coming, new paragraph.", corrected: false)
        let final = try #require(await result(session))
        #expect(final.text == "Thanks for coming, new paragraph.")
        #expect(final.raw == final.text && !final.canUseRaw)
        let form = SettingsForm(SettingsState())
        #expect(!Self.titles(in: form.view(for: .dictation)).contains { $0.localizedCaseInsensitiveContains("spoken command") })
        // The stored value is left alone (nothing writes it back) and changes nothing.
        #expect(defaults.bool(forKey: "spokenCommands"))
        await session.close()
    }

    @MainActor private static func titles(in view: NSView) -> [String] {
        var out: [String] = []
        if let field = view as? NSTextField { out.append(field.stringValue) }
        if let button = view as? NSButton { out.append(button.title) }
        if let label = view.accessibilityLabel() { out.append(label) }
        return out + view.subviews.flatMap { titles(in: $0) }
    }

    /// A 2–3 minute dictation, with and without "Keep listening until I stop", whose clean-up model is cold: each
    /// segment's server gives up on clean-up at its own budget and sends the raw text. The client's deadline leaves a
    /// margin over that budget, so the server's raw final wins and the whole dictation is inserted, not a stall.
    @Test(arguments: [(150.0, false), (170.0, true)])
    func aLongDictationWithAColdCleanupEndsInTheServersRawText(seconds: Double, keepListening: Bool) async throws {
        let sockets = RollingSockets()
        // The server's budget stands for 0.15 s here; the client waits that plus the transport margin.
        let budget = 0.15
        let session = RollingDictationSession(correctionTimeout: budget + 0.6, maxTotal: keepListening ? nil : RollingDictationSegmenter.maxTotal,
                                              makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(seconds))
        await session.stop()
        #expect(sockets.all.count == 2)
        #expect(sockets.all.allSatisfy { $0.audioBytes <= 90 * 32_000 })
        for (index, socket) in sockets.all.enumerated() {
            await socket.waitForStop()
            socket.emit(#"{"type":"correcting","seq":1,"raw":"part \#(index)","profile":"default"}"#)
        }
        try await Task.sleep(for: .seconds(budget))
        for (index, socket) in sockets.all.enumerated() {
            socket.emit(#"{"type":"final","text":"part \#(index)","raw":"part \#(index)","corrected":false,"correction_error":"timeout"}"#)
        }
        let final = try #require(await result(session))
        #expect(final.text == "part 0 part 1")
        #expect(final.correctionError == "timeout")       // the server's own fallback, not the client's "segment"
        await session.close()
    }

    /// Every segment after the first says it continues a dictation (`start.continuation`), so the server keeps the full
    /// stop of a short tail ("Thanks everyone.") that ends a long dictation. The first segment's start is unchanged.
    @Test func laterSegmentsAreMarkedAsContinuations() async throws {
        let sockets = RollingSockets()
        let flags = Flags()
        let session = RollingDictationSession(correctionTimeout: 5, makeSegment: { continuation in
            flags.append(continuation)
            return sockets.make()
        })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(91))
        await session.stop()
        #expect(flags.all == [false, true, true])
        var options = StartOptions()
        #expect(!ClientMessage.start(options).contains("continuation"))
        options.continuation = true
        let start = try JSONSerialization.jsonObject(with: Data(ClientMessage.start(options).utf8)) as? [String: Any]
        #expect(start?["continuation"] as? Bool == true)
        for (index, socket) in sockets.all.enumerated() { await socket.waitForStop(); socket.final("\(index)") }
        #expect(try #require(await result(session)).text == "0 1 2")
        await session.close()
    }

    /// The client's clean-up deadline is the server's advertised budget plus a transport margin, never the budget itself.
    @Test func theClientCleanupDeadlineHasAMarginOverTheServerBudget() throws {
        let health = try JSONDecoder().decode(OperationDeadlines.self, from: Data(#"{"dictation": 8}"#.utf8))
        #expect(health.timeout(for: .dictation, fallback: 12) >= 8 + 2)
    }

    @Test(arguments: [false, true])
    func aLaterLostSegmentIsNotMaskedByAnEarlierCleanupError(rewrite: Bool) async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, rewrite: rewrite ? RewritePermit() : nil,
                                              startMode: rewrite ? .organize : nil, organize: { _ in
            Issue.record("Tried to rewrite an incomplete recording")
            throw CocoaError(.fileReadUnknown)
        }, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(91))
        await session.stop()
        for socket in sockets.all { await socket.waitForStop() }
        sockets.all[0].emit(#"{"type":"final","text":"first words","raw":"first words","correction_error":"timeout"}"#)
        sockets.all[1].emit(#"{"type":"partial","seq":1,"text":"second partial","stable":"second"}"#)
        sockets.all[1].emit(#"{"type":"error","code":"engine","message":"scripted"}"#)
        let final = try #require(await result(session))
        #expect(final.text == "first words second partial")
        #expect(final.correctionError == "segment")
        await session.close()
    }

    /// A segment whose clean-up times out keeps its raw words; spoken "new paragraph" stays words (#417).
    @Test func segmentCleanupFailureKeepsRawAndSpokenWordsStayWords() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 0.02, makeStream: { sockets.make() })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(1))
        await session.stop()
        for socket in sockets.all { await socket.waitForStop() }
        sockets.all[0].final("First new paragraph.", raw: "first new paragraph")
        sockets.all[1].emit(#"{"type":"correcting","seq":1,"raw":"second new line","profile":"default"}"#)
        let final = try #require(await result(session))
        #expect(final.text == "First new paragraph. second new line")
        #expect(final.raw == "first new paragraph second new line")
        #expect(final.correctionError == "timeout")
        await session.close()
    }
}

// MARK: Rewrite per recording (#417)

/// What the organize endpoint was asked, and what it answers.
private final class OrganizeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var raws: [String] = []
    var calls: [String] { lock.withLock { raws } }
    func record(_ raw: String) { lock.withLock { raws.append(raw) } }
}

extension RollingDictationTests {
    private func modes(_ socket: RollingSocket) -> (start: String?, stop: String?, correction: Bool?) {
        (socket.startFrame?["cleanup_mode"] as? String, socket.stopFrame?["cleanup_mode"] as? String,
         socket.stopFrame?["correction"] as? Bool)
    }

    private func startOptions(_ mode: CleanupMode?) -> StartOptions { StartOptions(cleanupMode: mode) }

    /// One-segment recordings: begun in Rewrite (case 4), toggled on mid-recording (case 5), begun in Rewrite and toggled
    /// off (case 6), toggled on then off (case 17), and no Rewrite at all (the plain `stop` of today).
    @Test(arguments: [
        (CleanupMode?.some(.organize), [Bool](), "organize"),
        (nil, [true], "organize"),
        (CleanupMode?.some(.organize), [false], "literal"),
        (nil, [true, false], nil),
        (nil, [], nil),
    ] as [(CleanupMode?, [Bool], String?)])
    func oneSegmentStopCarriesTheRecordingsMode(startMode: CleanupMode?, toggles: [Bool], stopMode: String?) async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, rewrite: RewritePermit(timeout: 5), startMode: startMode,
                                              makeSegment: { _ in sockets.make(options: StartOptions(cleanupMode: startMode)) })
        await session.open()
        session.sendAudio(audio(2))
        for on in toggles { #expect(session.setRewrite(on)) }
        await session.stop()
        let socket = try #require(sockets.all.first)
        await socket.waitForStop()
        #expect(modes(socket).start == startMode?.rawValue)
        #expect(modes(socket).stop == stopMode)
        #expect(modes(socket).correction == nil)   // clean-up was already on: nothing to promote
        // Too late after stop: the mode is settled.
        #expect(!session.setRewrite(stopMode != "organize"))
        await session.close()
    }

    /// Case 10c: clean-up off in Settings with the clean-up model on this computer. The explicit Rewrite sends
    /// `correction: true` on `stop`, for this recording only (`start` still said `correction: false`).
    @Test func localRewriteWithCleanupOffPromotesCorrectionOnStopOnly() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, rewrite: RewritePermit(promotesCorrection: true, timeout: 5),
                                              makeSegment: { _ in sockets.make(options: StartOptions(correction: false)) })
        await session.open()
        session.sendAudio(audio(1))
        #expect(session.setRewrite(true))
        await session.stop()
        let socket = try #require(sockets.all.first)
        await socket.waitForStop()
        #expect(socket.startFrame?["correction"] as? Bool == false)
        #expect(modes(socket).stop == "organize" && modes(socket).correction == true)
        await session.close()
    }

    /// Case 10d: no permit (an external clean-up destination without consent, or an old server). Rewrite cannot be
    /// turned on, and neither `cleanup_mode` nor `correction` goes out on `stop`.
    @Test func withoutAPermitRewriteIsNeverSent() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(correctionTimeout: 5, startMode: .organize, makeStream: { sockets.make() })
        await session.open()
        #expect(!session.setRewrite(true))
        #expect(!session.isRewrite)
        await session.stop()
        let socket = try #require(sockets.all.first)
        await socket.waitForStop()
        #expect(socket.stopFrame?.keys.sorted() == ["type"])
        await session.close()
    }

    /// Case 16: Rewrite turned on after the first rolling segment finalized. Every segment finalizes as Transcribe, then
    /// the whole joined raw text, the first segment's too, goes through the organize endpoint once.
    @Test func chipAfterTheFirstSegmentRewritesTheWholeJoinedRecording() async throws {
        let sockets = RollingSockets()
        let organized = OrganizeRecorder()
        let session = RollingDictationSession(
            correctionTimeout: 5, rewrite: RewritePermit(promotesCorrection: true, timeout: 5),
            organize: { raw in
                organized.record(raw)
                return DictationOrganizeResponse(raw: raw, text: "We agreed to ship on Friday.", corrected: true)
            },
            makeSegment: { _ in sockets.make() })
        await session.open()
        session.sendAudio(audio(90))
        let first = try #require(sockets.all.first)
        await first.waitForStop()
        first.final("Um, so we talked about it.", raw: "um so we talked about it")
        session.sendAudio(audio(20))
        #expect(session.setRewrite(true))
        await session.stop()
        #expect(sockets.all.count == 2)
        await sockets.all[1].waitForStop()
        sockets.all[1].final("And we agreed on Friday.", raw: "and we agreed on friday")
        let final = try #require(await result(session))
        #expect(organized.calls == ["um so we talked about it and we agreed on friday"])
        #expect(final.text == "We agreed to ship on Friday.")
        #expect(final.raw == "um so we talked about it and we agreed on friday")
        #expect(final.cleanupMode == .organize && final.corrected && final.correctionError == nil)
        // Both segments finalized as Transcribe: neither stop asked for Rewrite or promoted correction.
        for socket in sockets.all { #expect(modes(socket).stop == nil && modes(socket).correction == nil) }
        await session.close()
    }

    /// A long recording begun in Rewrite: its first `start` said `organize`, so its cut says `literal`, and the
    /// rewrite is still the whole joined text.
    @Test func beganInRewriteTheCutSaysLiteral() async throws {
        let sockets = RollingSockets()
        let organized = OrganizeRecorder()
        let session = RollingDictationSession(
            correctionTimeout: 5, rewrite: RewritePermit(timeout: 5), startMode: .organize,
            organize: { raw in organized.record(raw); return DictationOrganizeResponse(raw: raw, text: "Whole.", corrected: true) },
            makeSegment: { continuation in sockets.make(options: StartOptions(cleanupMode: continuation ? nil : .organize)) })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(10))
        await session.stop()
        for socket in sockets.all { await socket.waitForStop() }
        sockets.all[0].final("One.", raw: "one")
        sockets.all[1].final("Two.", raw: "two")
        let final = try #require(await result(session))
        #expect(final.text == "Whole." && organized.calls == ["one two"])
        #expect(modes(sockets.all[0]).start == "organize" && modes(sockets.all[0]).stop == "literal")
        #expect(modes(sockets.all[1]).start == nil && modes(sockets.all[1]).stop == nil)
        await session.close()
    }

    /// The endpoint fails, or answers with only the faithful text: the Transcribe result is inserted, every word kept.
    @Test func aFailedWholeRewriteKeepsTheTranscribedText() async throws {
        for failing in [true, false] {
            let sockets = RollingSockets()
            let session = RollingDictationSession(
                correctionTimeout: 5, rewrite: RewritePermit(timeout: 5),
                organize: { raw in
                    if failing { throw DictationOrganizeError.tooLong }
                    return DictationOrganizeResponse(raw: raw, text: "One. Two.", corrected: true, correctionError: "guard")
                },
                makeSegment: { _ in sockets.make() })
            await session.open()
            session.sendAudio(audio(90))
            session.sendAudio(audio(10))
            #expect(session.setRewrite(true))
            await session.stop()
            for socket in sockets.all { await socket.waitForStop() }
            sockets.all[0].final("One.", raw: "one")
            sockets.all[1].final("Two.", raw: "two")
            let final = try #require(await result(session))
            #expect(final.text == "One. Two." && final.raw == "one two")
            #expect(final.cleanupMode == .literal)
            #expect(final.correctionError == (failing ? "too_long" : "guard"))
            await session.close()
        }
    }

    /// Case 9 on the client: a whole-recording rewrite that never answers ends at the Rewrite deadline with the
    /// Transcribe result, not a hang.
    @Test func aStalledWholeRewriteEndsAtItsDeadline() async throws {
        let sockets = RollingSockets()
        let session = RollingDictationSession(
            correctionTimeout: 5, rewrite: RewritePermit(timeout: 0.3),
            organize: { raw in
                try await Task.sleep(for: .seconds(30))
                return DictationOrganizeResponse(raw: raw, text: "late", corrected: true)
            },
            makeSegment: { _ in sockets.make() })
        await session.open()
        session.sendAudio(audio(90))
        session.sendAudio(audio(10))
        #expect(session.setRewrite(true))
        await session.stop()
        for socket in sockets.all { await socket.waitForStop() }
        sockets.all[0].final("One.", raw: "one")
        sockets.all[1].final("Two.", raw: "two")
        let started = ContinuousClock.now
        let final = try #require(await result(session))
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(final.text == "One. Two." && final.correctionError == "timeout")
        await session.close()
    }
}
