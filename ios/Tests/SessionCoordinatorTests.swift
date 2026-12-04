import AVFoundation
import ChirpCore
import ChirpIOSCore
import Foundation
import Testing
@testable import ChirpIOS

@Suite("App session lifecycle", .serialized)
@MainActor
struct SessionCoordinatorTests {
    final class Values {
        var copied: [String] = []
        var date = Date()
        var activity = true
        var active = true
        var transports: [SyntheticTransport] = []
        /// The session-length timer's waits so far; `timeUp` ends the current one.
        var expiryWaits: [TimeInterval] = []
        var timeUp = false
    }
    @MainActor struct Fixture {
        let model: SessionCoordinator
        let transport: SyntheticTransport
        let audio: SyntheticAudio
        let values: Values
        let stores: AppServices
        let secrets: MemorySecretStore
        let root: URL
        func clean() { model.endSession(); try? FileManager.default.removeItem(at: root) }
    }
    func fixture(permission: Bool = true) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chirp-unit-" + UUID().uuidString)
        let secrets = MemorySecretStore()
        let stores = try AppServices(root: root, secrets: secrets)
        let credentials = try PairingLink.parse("chirp://pair?url=https%3A%2F%2Fsynthetic.test.ts.net%2Fchirp&token=synthetic-only")
        try await stores.pairing.verifyAndSave(credentials, health: { _ in Health(engine: "synthetic", ready: true) })
        FlakyHTTP.failure = nil
        let http = URLSessionConfiguration.ephemeral; http.protocolClasses = [FlakyHTTP.self]
        let transport = SyntheticTransport(), audio = SyntheticAudio(), values = Values()
        let model = SessionCoordinator(services: stores, audio: audio, http: URLSession(configuration: http),
            makeStream: { _, options, _ in
                let next = values.transports.isEmpty ? transport : SyntheticTransport()
                values.transports.append(next)
                return StreamSession(transport: next, options: options)
            },
            requestPermission: { permission }, permissionGranted: { permission }, activityBegin: { _ in }, activityActive: { values.activity },
            activityUpdate: { _, _ in }, activityEnd: {}, copyText: { values.copied.append($0) },
            appActive: { values.active }, now: { values.date },
            waitForExpiry: { seconds in
                values.expiryWaits.append(seconds)
                while !values.timeUp, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                values.timeUp = false
            }, production: false)
        return Fixture(model: model, transport: transport, audio: audio, values: values, stores: stores, secrets: secrets, root: root)
    }
    func eventually(_ check: () -> Bool) async throws {
        for _ in 0..<600 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(check(), "Expected synthetic event to complete within three seconds")
    }
    func ready(_ f: Fixture, index: Int = 0) async throws {
        f.values.transports[index].push(#"{"type":"ready","session":"synthetic","debug_retention":false}"#)
        try await eventually { f.model.phase == .listening }
    }

    func keyboardView(_ f: Fixture) throws -> SharedBridge { try SharedBridge(root: f.root, secrets: f.secrets, role: .keyboard) }

    @Test func aFailedSingleRewriteKeepsReturnedTextAndExplainsFailure() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(); try await ready(f)
        f.model.selectCleanupMode(.organize); f.model.stopDictation()
        f.transport.push(#"{"type":"final","text":"Kept these words.","raw":"kept these words","corrected":false,"correction_error":"timeout"}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.text == "Kept these words." && f.model.raw == "kept these words")
        #expect(f.model.notice == "Rewrite unavailable. Kept original.")
    }
    @Test func wholeRecordingRewriteKeepsLearnedTermsAndOriginalHistory() async throws {
        let f = try await fixture(); defer { f.clean() }
        try f.stores.history.setEnabled(true)
        try f.stores.learned.learn(inserted: "open get hub", edited: "open GitHub", said: nil, explicit: true)
        try await rolled(f)
        f.model.selectCleanupMode(.organize)
        push(f, 0, #"{"type":"final","text":"open GitHub","raw":"open get hub","corrected":false}"#)
        try await eventually { f.model.earlierText == "open GitHub" }
        f.model.stopDictation()
        push(f, 1, #"{"type":"final","text":"later","raw":"later","corrected":false}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.text == "open GitHub later" && f.model.raw == "open get hub later")
        let entries = try f.stores.history.entries()
        #expect(entries.count == 1 && entries.first?.text == "open GitHub later" && entries.first?.raw == "open get hub later")
    }

    @Test func rewriteAtStartAndMidRecordingSendsFinalChoiceAndResets() async throws {
        let f = try await fixture(); defer { f.clean() }
        await f.model.checkConnection()
        f.model.preferences.correction = false
        f.model.selectCleanupMode(.organize)
        try await f.model.begin(); try await ready(f)
        let start = try #require(f.transport.sent.compactMap { if case .string(let value) = $0, value.contains(#""type":"start""#) { value } else { nil } }.first)
        #expect(start.contains(#""cleanup_mode":"organize""#) && start.contains(#""correction":true"#))
        f.model.selectCleanupMode(.literal)
        f.model.stopDictation()
        try await eventually { f.transport.sent.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: false) } else { false } } }
        f.transport.push(#"{"type":"final","text":"rewrite this new paragraph","raw":"rewrite this new paragraph","corrected":false}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.text == "rewrite this new paragraph" && f.model.cleanupMode == .literal)
        #expect(!f.model.preferences.correction, "A recording override never changes the stored clean-up choice")

        let next = try await fixture(); defer { next.clean() }
        next.model.preferences.correction = false
        try await next.model.begin(); try await ready(next)
        #expect(next.model.cleanupMode == .literal)
        next.model.selectCleanupMode(.organize)
        #expect(next.model.cleanupMode == .organize)
        next.model.stopDictation()
        try await eventually { next.transport.sent.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .organize, correction: true) } else { false } } }
    }

    @Test func droppedConnectionKeepsWhatWasHeardAndLeavesTheSessionArmed() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .keyboard)
        try await ready(f)
        f.transport.push(#"{"type":"partial","seq":1,"text":"heard so far","stable":""}"#)
        try await eventually { f.model.text == "heard so far" }
        let id = try #require(try keyboardView(f).state()?.utteranceID)
        f.transport.drop()
        try await eventually { f.model.phase == .finished }
        #expect(f.model.armed && f.model.text == "heard so far" && !f.model.canUseRaw)
        #expect(f.model.notice == "Connection lost. Kept what was heard.")
        let keyboard = try keyboardView(f)
        let state = try #require(try keyboard.state())
        #expect(state.errorCode == .unreachable && state.phase == .finished)
        let final = try #require(try keyboard.takeResults(generation: state.generation, utteranceID: id).last)
        #expect(final.kind == .final && final.text == "heard so far" && final.kept == true)
        #expect(f.values.copied.isEmpty)
    }

    @Test func droppedConnectionWithNothingHeardOnlyExplains() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .keyboard)
        f.transport.drop()
        try await eventually { f.model.phase == .armed }
        #expect(f.model.armed && f.model.text.isEmpty && f.model.notice == "Connection lost.")
        #expect(try keyboardView(f).state()?.errorCode == .unreachable)
    }

    @Test func serverErrorKeepsWhatWasHeardAndNamesTheError() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin()
        try await ready(f)
        f.transport.push(#"{"type":"partial","seq":1,"text":"almost done","stable":""}"#)
        try await eventually { f.model.text == "almost done" }
        f.transport.push(#"{"type":"error","code":"busy","message":"synthetic"}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.notice == "Chirp server is busy. Try again in a moment. Kept what was heard.")
        #expect(f.model.armed && f.model.diagnostics.last?.code == .busy)
    }

    @Test func unreachableMacKeepsAnArmedSessionAndNamesTheCause() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        FlakyHTTP.failure = .cannotFindHost
        await #expect(throws: SessionFailure.mac(.notFound)) { try await f.model.begin(source: .keyboard) }
        #expect(f.model.armed && f.model.connectionIssue == .notFound)
        #expect(f.model.notice == ConnectionIssue.notFound.message)
        #expect(try keyboardView(f).state()?.errorCode == .notFound)
        FlakyHTTP.failure = nil
        await f.model.checkConnection()
        #expect(f.model.connectionIssue == nil && f.model.notice == "Computer connection verified.")
        #expect(try keyboardView(f).state()?.errorCode == nil)
    }

    @Test func normalFinalNeverCopiesAndHistoryStartsOff() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin()
        try await ready(f)
        f.transport.push(#"{"type":"partial","seq":1,"text":"raw words","stable":"","words":[{"text":"raw","start":0,"end":0.2,"stable":false}]}"#)
        try await eventually { f.model.text == "raw words" }
        #expect(f.model.words.count == 1)
        f.model.stopDictation()
        f.transport.push(#"{"type":"correcting","seq":2,"raw":"raw words","profile":"default"}"#)
        try await eventually { f.model.phase == .correcting }
        f.transport.push(#"{"type":"final","text":"Raw words.","raw":"raw words","corrected":true}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.values.copied.isEmpty)
        #expect(try f.stores.history.entries().isEmpty)
        #expect(!f.audio.armed)
        f.model.copy()
        #expect(f.values.copied == ["Raw words."])
    }

    @Test func stopReleasesMicBeforeServerAndForegroundStartRearms() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(); try await ready(f)
        f.model.stopDictation()
        #expect(!f.audio.armed && f.model.microphoneReleased)
        f.transport.push(#"{"type":"final","text":"Done."}"#)
        try await eventually { f.model.phase == .finished }
        #expect(try keyboardView(f).state()?.microphoneReleased == true)
        f.values.active = false
        await #expect(throws: SessionFailure.expired) { try await f.model.begin(source: .keyboard) }
        #expect(!f.audio.armed)
        f.values.active = true
        try await f.model.begin()
        #expect(f.audio.armed && !f.model.microphoneReleased)
    }

    @Test func stopBeforeReadyAndRepeatedStopIntentsResolveTogether() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .companion)
        let first = Task { try await f.model.perform(action: .stop) }
        let second = Task { try await f.model.perform(action: .stop) }
        try await Task.sleep(for: .milliseconds(10))
        #expect(!f.transport.sent.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: true) } else { false } })
        try await ready(f)
        f.transport.push(#"{"type":"final","text":"Fresh synthetic final","raw":"Fresh synthetic final"}"#)
        _ = try await first.value
        _ = try await second.value
        #expect(f.values.copied == ["Fresh synthetic final"])
    }

    @Test func toggleStartsInArmedSessionThenStopsAndCopies() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        _ = try await f.model.perform(action: .toggle)
        try await ready(f)
        let stopping = Task { try await f.model.perform(action: .toggle) }
        try await Task.sleep(for: .milliseconds(10))
        f.transport.push(#"{"type":"final","text":"Hotkey final"}"#)
        #expect(try await stopping.value == "Copied. Paste with ⌘V.")
        #expect(f.values.copied == ["Hotkey final"])
        #expect(f.model.armed)
    }

    /// A hardware-keyboard toggle must never stop or copy dictation that Chirp Keyboard owns.
    @Test func toggleRefusesKeyboardOwnedUtterance() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .keyboard)
        try await ready(f)
        #expect(try await f.model.perform(action: .toggle) == "Chirp Keyboard is dictating. Stop it in the keyboard.")
        #expect(f.model.phase == .listening && f.audio.finishCount == 0)
        f.model.stopDictation()
        f.transport.push(#"{"type":"final","text":"Keyboard final"}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.values.copied.isEmpty)
    }

    /// With no session and Chirp in the background, start and toggle need the foreground; nothing arms.
    @Test func toggleWithoutPermissionInBackgroundNeedsForeground() async throws {
        let f = try await fixture(permission: false); defer { f.clean() }
        f.values.active = false
        #expect(f.model.needsForegroundToStart && !f.model.startsSessionInBackground)
        // Paired, so the refusal names the microphone rather than "pair your computer".
        await #expect(throws: SessionFailure.permission) { try await f.model.perform(action: .toggle) }
        await #expect(throws: SessionFailure.permission) { try await f.model.perform(action: .start) }
        #expect(!f.model.armed && f.values.transports.isEmpty && f.model.lastToggle == nil)
        f.values.active = true
        #expect(!f.model.needsForegroundToStart, "On screen Chirp asks for the microphone itself")
    }

    /// After the intent brought Chirp to the front, the start goes ahead even if the app still reads inactive.
    @Test func onScreenStartSkipsTheBackgroundCheck() async throws {
        let f = try await fixture(permission: false); defer { f.clean() }
        f.values.active = false
        #expect(f.model.needsForegroundToStart)
        // It reaches the real permission request (which this fixture denies) instead of refusing up front.
        await #expect(throws: SessionFailure.permission) { try await f.model.perform(action: .toggle, onScreen: true) }
        #expect(!f.model.armed)
    }

    /// A second start while the first is still setting up says so, instead of "pair your computer".
    @Test func toggleDuringAStartSaysBusy() async throws {
        let f = try await fixture(); defer { f.clean() }
        let first = Task { try await f.model.perform(action: .toggle) }
        await Task.yield()
        await #expect(throws: SessionFailure.busy) { try await f.model.perform(action: .start) }
        _ = try await first.value
        #expect(f.model.armed)
    }

    /// A dictation key pressed in another app with no session: a paired Chirp with the microphone arms one in the
    /// background and starts, so the key works without opening Chirp first.
    @Test func toggleWithoutSessionStartsOneInBackground() async throws {
        let f = try await fixture(); defer { f.clean() }
        f.values.active = false
        #expect(!f.model.needsForegroundToStart && f.model.startsSessionInBackground)
        _ = try await f.model.perform(action: .toggle)
        #expect(f.model.armed && f.model.lastToggle?.started == true)
        #expect(!f.model.needsForegroundToStart && !f.model.startsSessionInBackground, "An armed session starts from any app")
        try await ready(f)
        let stopping = Task { try await f.model.perform(action: .toggle) }
        try await Task.sleep(for: .milliseconds(10))
        f.transport.push(#"{"type":"final","text":"From the key."}"#)
        #expect(try await stopping.value == "Copied. Paste with ⌘V.")
        #expect(f.values.copied == ["From the key."] && f.model.lastToggle?.started == false)
    }

    /// Chirp Keyboard showing in a field adopts a dictation Toggle (a key, the floating mic) started: it types the text,
    /// so nothing is copied and Toggle says where the text went.
    @Test func keyboardAdoptsAToggleDictation() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        _ = try await f.model.perform(action: .toggle)
        try await ready(f)
        let keyboard = try keyboardView(f)
        let state = try #require(try keyboard.state())
        #expect(state.adoptable == true, "A live Toggle dictation is offered to the keyboard")
        let id = try #require(state.utteranceID)
        try keyboard.send(BridgeCommand(generation: state.generation, utteranceID: id, action: .adopt,
                                        createdAt: Date(), expiresAt: Date().addingTimeInterval(10)))
        // The app takes commands on its heartbeat (every 2 s).
        for _ in 0..<60 where (try? keyboard.state()?.adoptable) == true { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try keyboard.state()?.adoptable == nil, "Adopted: no longer offered")
        let stopping = Task { try await f.model.perform(action: .toggle) }
        try await Task.sleep(for: .milliseconds(10))
        f.transport.push(#"{"type":"final","text":"Typed by the keyboard."}"#)
        #expect(try await stopping.value == "Typed into the field.")
        #expect(f.values.copied.isEmpty && f.model.notice == "Typed into the field.")
    }

    /// A dictation the keyboard or the app started is never offered: only Toggle's (companion) ones are.
    @Test func onlyToggleDictationsAreOffered() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .app)
        try await ready(f)
        #expect(try keyboardView(f).state()?.adoptable == nil)
    }

    @Test func toggleStopWithEmptyFinalNeverCopies() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        _ = try await f.model.perform(action: .toggle)
        try await ready(f)
        let stopping = Task { () -> Bool in
            do { _ = try await f.model.perform(action: .toggle); return false }
            catch { return (error as? SessionFailure) == .cancelled }
        }
        try await eventually { f.audio.finishCount == 1 }
        f.transport.push(#"{"type":"final","text":""}"#)
        #expect(await stopping.value)
        #expect(f.values.copied.isEmpty && f.model.armed)
    }

    @Test func keyboardStopIntentDoesNotCopy() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .keyboard)
        try await ready(f)
        let stopping = Task { try await f.model.perform(action: .stop) }
        try await Task.sleep(for: .milliseconds(10))
        f.transport.push(#"{"type":"final","text":"Keyboard final"}"#)
        _ = try await stopping.value
        #expect(f.values.copied.isEmpty)
    }

    @Test func cancelAndEndFenceDelayedCompanionFinal() async throws {
        for ending in [false, true] {
            let f = try await fixture(); defer { f.clean() }
            try await f.model.begin(source: .companion); try await ready(f)
            if ending { f.model.endSession() } else { f.model.cancelDictation() }
            f.transport.push(#"{"type":"final","text":"Must never copy"}"#)
            try await Task.sleep(for: .milliseconds(20))
            #expect(f.model.text.isEmpty)
            #expect(f.values.copied.isEmpty)
            #expect(try f.stores.history.entries().isEmpty)
        }
    }

    @Test func sessionExpiryClearsTextAndMicrophone() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(); try await ready(f)
        f.transport.push(#"{"type":"partial","seq":1,"text":"transient","stable":""}"#)
        try await eventually { !f.model.text.isEmpty }
        // The session's time runs out: the dictation under way stops like Stop and lands (#381), then the session ends
        // and clears it all.
        f.values.timeUp = true
        try await eventually { f.audio.finishCount == 1 }
        #expect(f.model.armed && f.model.expiryDue)
        f.transport.push(#"{"type":"final","text":"transient","raw":"transient"}"#)
        try await eventually { f.model.phase == .finished }
        f.model.reconcile()
        #expect(!f.model.armed && !f.audio.armed && f.model.notice == "Session ended.")
        #expect(f.model.text.isEmpty && f.model.raw.isEmpty && f.model.words.isEmpty)
        #expect(try f.stores.bridge.state() == nil)
    }

    @Test func permissionAndActivityFailureNeverArmCapture() async throws {
        let denied = try await fixture(permission: false); defer { denied.clean() }
        await #expect(throws: SessionFailure.permission) { try await denied.model.armSession() }
        #expect(!denied.audio.armed)
        let dismissed = try await fixture(); defer { dismissed.clean() }
        try await dismissed.model.armSession()
        dismissed.values.activity = false
        dismissed.model.reconcile()
        #expect(!dismissed.audio.armed && !dismissed.model.armed)
    }

    @Test func duplicateBeginDoesNotEndCurrentUtterance() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(); try await ready(f)
        do { try await f.model.begin(source: .keyboard); Issue.record("Duplicate start accepted") } catch {}
        #expect(f.model.armed && f.model.phase == .listening)
    }

    @Test func staleCaptureCallbacksCannotStopOrFailNextUtterance() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(); try await ready(f)
        let oldLimit = try #require(f.audio.limits.first)
        let oldFailure = try #require(f.audio.failures.first)
        f.model.cancelDictation()
        try await f.model.begin()
        #expect(f.values.transports.count == 2)
        #expect(f.values.transports[0] !== f.values.transports[1])
        try await ready(f, index: 1)
        oldLimit(); oldFailure()
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.model.armed && f.model.phase == .listening)
        #expect(f.audio.finishCount == 0)
    }

    @Test func useRawUpdatesExistingEncryptedHistory() async throws {
        let f = try await fixture(); defer { f.clean() }
        try f.stores.history.setEnabled(true)
        try await f.model.begin(); try await ready(f); f.model.stopDictation()
        f.transport.push(#"{"type":"final","text":"Cleaned.","raw":"raw","corrected":true}"#)
        try await eventually { f.model.phase == .finished }
        let before = try #require(f.stores.history.entries().first)
        f.model.useRaw()
        let after = try #require(f.stores.history.entries().first)
        #expect(after.id == before.id && after.text == "raw" && !after.corrected)
        #expect(f.values.copied.isEmpty)
    }

    @Test func privateModeNeverEntersHistory() async throws {
        let f = try await fixture(); defer { f.clean() }
        try f.stores.history.setEnabled(true)
        f.model.preferences.privacyMode = true; f.model.savePreferences()
        try await f.model.begin(); try await ready(f); f.model.stopDictation()
        f.transport.push(#"{"type":"final","text":"Private final"}"#)
        try await eventually { f.model.phase == .finished }
        #expect(try f.stores.history.entries().isEmpty)
    }

    @Test(arguments: ["", " \n\t"])
    func blankCompanionFinalResolvesStopWithoutHistoryOrClipboard(_ blank: String) async throws {
        let f = try await fixture(); defer { f.clean() }
        try f.stores.history.setEnabled(true)
        try await f.model.begin(source: .companion); try await ready(f)
        let stopping = Task { () -> Bool in
            do { _ = try await f.model.perform(action: .stop); return false }
            catch { return (error as? SessionFailure) == .cancelled }
        }
        try await eventually { f.audio.finishCount == 1 }
        let message = try JSONSerialization.data(withJSONObject: ["type": "final", "text": blank, "raw": blank])
        f.transport.push(String(decoding: message, as: UTF8.self))
        #expect(await stopping.value, "Blank final must resolve the pending companion waiter with an error")
        #expect(f.model.armed && f.model.phase == .armed)
        #expect(f.model.text.isEmpty && f.model.raw.isEmpty && f.model.words.isEmpty)
        #expect(f.model.notice == SessionFailure.noResult.localizedDescription)
        f.transport.push(#"{"type":"final","text":"Delayed stale final"}"#)
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.values.copied.isEmpty)
        #expect(try f.stores.history.entries().isEmpty)
    }

    @Test func cleanupChoiceSurvivesHealthRefreshAndForgetPairing() async throws {
        let f = try await fixture(); defer { f.clean() }
        await f.model.checkConnection()
        #expect(f.model.health.map { f.model.preferences.permitsCorrection(health: $0) } == true)
        for choice in [false, true] {
            f.model.setCleanup(choice)
            await f.model.checkConnection()
            #expect(f.model.preferences.correction == choice)
            #expect(try f.stores.preferences.load().correction == choice)
        }
        f.model.setCleanup(false)
        f.model.forgetPairing()
        #expect(!f.model.preferences.correction)
    }

    @Test func localCleanupDefaultsOnAndExternalRequiresKnownDestinationConsent() {
        var preferences = IOSPreferences()
        let local = Health(correction: "available", correctionLeavesMachine: false)
        #expect(preferences.permitsCorrection(health: local))
        preferences.correction = true
        #expect(preferences.permitsCorrection(health: local))
        let external = Health(correction: "available", correctionLeavesMachine: true, correctionHost: "synthetic.example")
        #expect(!preferences.permitsCorrection(health: external))
        preferences.consentHost = "synthetic.example"
        #expect(preferences.permitsCorrection(health: external))
        #expect(!preferences.permitsCorrection(health: Health(correction: "available", correctionLeavesMachine: true)))
    }
}

/// Synthetic health that can fail with a chosen URL error, as an unreachable Mac would.
final class FlakyHTTP: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var failure: URLError.Code?
    private var inner: SyntheticHTTP?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let failure = Self.failure { client?.urlProtocol(self, didFailWithError: URLError(failure)); return }
        let inner = SyntheticHTTP(request: request, cachedResponse: nil, client: client)
        self.inner = inner
        inner.startLoading()
    }
    override func stopLoading() {}
}

/// "Keep listening until I stop" (#381) from Chirp Keyboard, and the session's own time running out mid-dictation.
@MainActor
extension SessionCoordinatorTests {
    @Test func theKeyboardsDictationReadsKeepListening() async throws {
        let f = try await fixture(); defer { f.clean() }
        f.model.preferences.stopOnPause = true; f.model.preferences.continuousListening = true; f.model.savePreferences()
        // The shared preferences file the keyboard's session uses has it.
        #expect(try f.stores.preferences.load().continuousListening)
        try await f.model.armSession()
        let keyboard = try keyboardView(f)
        let state = try #require(try keyboard.state())
        let id = UUID()
        try keyboard.send(BridgeCommand(generation: state.generation, utteranceID: id, action: .start,
                                        createdAt: Date(), expiresAt: Date().addingTimeInterval(10)))
        f.model.reconcile()
        try await eventually { f.audio.autoStops.count == 1 }
        #expect(f.audio.autoStops.last?.silence == nil && !f.model.limitsUtterance && f.model.keepListening)
        #expect(try keyboardView(f).state()?.utteranceID == id)
    }

    /// Keep listening on: the session's time takes the countdown away, but the dictation carries on until Stop.
    @Test func theSessionsTimeWaitsForADictationThatKeepsListening() async throws {
        let f = try await fixture(); defer { f.clean() }
        f.model.preferences.continuousListening = true; f.model.savePreferences()
        try await f.model.begin(source: .keyboard)
        try await ready(f)
        let countdown = try keyboardView(f).state()?.sessionExpiresAt
        #expect(f.model.expiresAt != nil && countdown != nil)
        f.values.timeUp = true
        try await eventually { f.model.expiryDue }
        // Told early, before the countdown the keyboard reads runs out (the bridge would retire the session with it).
        #expect(f.values.expiryWaits == [SessionDuration.fiveMinutes.seconds! - SessionCoordinator.expiryLead])
        #expect(f.model.armed && f.model.phase == .listening && f.model.expiresAt == nil && f.audio.finishCount == 0)
        let state = try #require(try keyboardView(f).state())
        #expect(state.sessionExpiresAt == nil && state.phase == .listening)   // no countdown the keyboard would read as over
        f.transport.push(#"{"type":"partial","seq":1,"text":"A long","stable":""}"#)
        try await eventually { f.model.text == "A long" }
        f.model.reconcile()
        #expect(f.model.armed && f.model.phase == .listening && f.audio.finishCount == 0)
        f.model.stopDictation()
        f.transport.push(#"{"type":"final","text":"A long one."}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.text == "A long one." && f.model.armed)
        f.model.reconcile()
        #expect(!f.model.armed && f.model.notice == "Session ended.")   // then the session ends
    }

    /// Off, the session's time stops the dictation like Stop: what was heard lands, then the session ends.
    @Test func offTheSessionsTimeStopsADictationAndKeepsItsText() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.begin(source: .keyboard)
        try await ready(f)
        f.values.timeUp = true
        try await eventually { f.model.expiryDue }
        #expect(f.values.expiryWaits == [SessionDuration.fiveMinutes.seconds! - SessionCoordinator.expiryLead])
        #expect(f.model.armed && f.model.expiresAt == nil && f.audio.finishCount == 1)
        try await eventually { f.transport.sent.contains { if case .string(let v) = $0 { v == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: true) } else { false } } }
        f.transport.push(#"{"type":"final","text":"Cut short."}"#)
        try await eventually { f.model.phase == .finished }
        #expect(f.model.text == "Cut short." && f.model.armed)
        f.model.reconcile()
        #expect(!f.model.armed && f.model.notice == "Session ended.")
    }

    /// An idle session ends when its time is up, not early.
    @Test func theSessionTimerEndsAnIdleSessionOnTime() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        f.values.timeUp = true
        try await eventually { f.values.expiryWaits.count == 2 }
        #expect(f.model.armed && f.values.expiryWaits == [SessionDuration.fiveMinutes.seconds! - SessionCoordinator.expiryLead,
                                                          SessionCoordinator.expiryLead])
        f.values.timeUp = true
        try await eventually { !f.model.armed }
        #expect(!f.model.expiryDue && f.model.notice == "Session ended.")
    }

    /// A tap in the session's last seconds is not lost: in the app it starts a fresh session and the dictation.
    @Test func aStartInTheSessionsLastSecondsBeginsAFreshSession() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        let old = try #require(try keyboardView(f).state()?.generation)
        f.values.timeUp = true
        try await eventually { f.model.inLastSeconds }
        try await f.model.begin()
        let state = try #require(try keyboardView(f).state())
        #expect(f.model.armed && !f.model.inLastSeconds && f.model.expiresAt != nil && f.model.notice.isEmpty)
        #expect(state.generation != old && state.utteranceID != nil && f.audio.autoStops.count == 1)
        try await ready(f)
        try await eventually { f.values.expiryWaits.count == 3 }      // the fresh session has its own full length
        #expect(f.values.expiryWaits.last == SessionDuration.fiveMinutes.seconds! - SessionCoordinator.expiryLead)
    }

    /// From the keyboard (the app is in the background and cannot start the microphone again) the session ends now,
    /// and the keyboard offers Open Chirp as at any session's end.
    @Test func aKeyboardStartInTheSessionsLastSecondsEndsTheSession() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        f.values.timeUp = true
        try await eventually { f.model.inLastSeconds }
        let keyboard = try keyboardView(f)
        let state = try #require(try keyboard.state())
        try keyboard.send(BridgeCommand(generation: state.generation, utteranceID: UUID(), action: .start,
                                        createdAt: Date(), expiresAt: Date().addingTimeInterval(10)))
        f.model.reconcile()
        try await eventually { !f.model.armed }
        #expect(f.audio.autoStops.isEmpty && f.model.notice == "Session ended.")
        #expect(try keyboardView(f).state() == nil)
    }

    @Test func theSessionsTimeEndsAnIdleSessionAtOnce() async throws {
        let f = try await fixture(); defer { f.clean() }
        try await f.model.armSession()
        f.values.date = f.values.date.addingTimeInterval(SessionDuration.fiveMinutes.seconds! + 1)
        f.model.reconcile()
        #expect(!f.model.armed && !f.model.expiryDue && f.model.notice == "Session ended.")
    }
}
