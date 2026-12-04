import Carbon.HIToolbox
import Foundation
import Testing
@testable import ChirpCore
@testable import ChirpUI

private enum Flags {
    static let leftOption: UInt64 = 0x80000 | 0x20
    static let rightOption: UInt64 = 0x80000 | 0x40
    static let command: UInt64 = 0x100000 | 0x8
}

private let space = UInt16(kVK_Space)
private let rightOption = UInt16(kVK_RightOption)

/// #417 on the Mac: ⌥Space starts or turns on Rewrite for one recording, the overlay's chip toggles it, the permit
/// keeps today's consent rules, and History keeps a rewrite beside the original.
@Suite struct RewriteGestureTests {
    // MARK: the event tap (ShortcutMatcher)

    /// Claimed, Space with Right ⌥ held is the `space` action: swallowed with its repeats and key-up, and the press goes on
    /// (its release is an ordinary `up`, never a chord that cancels the dictation).
    @Test func claimedSpaceIsSwallowedAndThePressGoesOn() {
        var m = ShortcutMatcher(combo: .rightOption)
        #expect(m.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption).action == .down)
        let down = m.keyDown(keyCode: space, cgFlags: Flags.rightOption, isRepeat: false, claimSpace: true)
        #expect(down.action == .space && down.swallow)
        let repeated = m.keyDown(keyCode: space, cgFlags: Flags.rightOption, isRepeat: true, claimSpace: true)
        #expect(repeated.action == nil && repeated.swallow)
        #expect(m.flagsChanged(keyCode: rightOption, cgFlags: 0).action == .up)
        // The Space key-up after letting go of ⌥ still never reaches the app.
        #expect(m.keyUp(keyCode: space).swallow)
        #expect(!m.keyUp(keyCode: space).swallow)
    }

    /// Case 15: unclaimed (no dictation starting or running) ⌥Space is a chord as before, and every other key (⌥←) is a
    /// chord whatever the claim, as is ⌥-click. Space with another modifier added (⌘⌥Space) is not ours either.
    @Test func otherChordsAreUnchanged() {
        var m = ShortcutMatcher(combo: .rightOption)
        _ = m.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)
        let unclaimed = m.keyDown(keyCode: space, cgFlags: Flags.rightOption, isRepeat: false, claimSpace: false)
        #expect(unclaimed.action == .chord && !unclaimed.swallow)

        m = ShortcutMatcher(combo: .rightOption)
        _ = m.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)
        let arrow = m.keyDown(keyCode: UInt16(kVK_LeftArrow), cgFlags: Flags.rightOption, isRepeat: false, claimSpace: true)
        #expect(arrow.action == .chord && !arrow.swallow)

        m = ShortcutMatcher(combo: .rightOption)
        _ = m.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)
        #expect(m.mouseDown().action == .chord)

        m = ShortcutMatcher(combo: .rightOption)
        _ = m.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)
        let withCommand = m.keyDown(keyCode: space, cgFlags: Flags.rightOption | Flags.command, isRepeat: false, claimSpace: true)
        #expect(withCommand.action == .chord && !withCommand.swallow)

        // Not held: Space is just typing.
        var idle = ShortcutMatcher(combo: .rightOption)
        #expect(idle.keyDown(keyCode: space, cgFlags: 0, isRepeat: false, claimSpace: true) == .init(action: nil))
    }

    /// The center asks the owner only for a Space while the shortcut is held, swallows it when claimed and runs `fire`.
    @MainActor @Test func theCenterAsksTheOwnerAndFires() {
        var log: [String] = []
        var claim = true
        let center = HotKeyCenter.shared
        center.addTapForTesting(id: 9417, combo: .rightOption, onDown: { log.append("down") }, onUp: { log.append("up") },
                                onChord: { log.append("chord") },
                                space: .init(claims: { log.append("asked"); return claim }, fire: { log.append("space") }))
        defer { center.unregister(id: 9417) }
        // Typing a space with nothing held never asks.
        #expect(!center.route(.keyDown(keyCode: space, cgFlags: 0, isRepeat: false)).swallow)
        #expect(log.isEmpty)
        for h in center.route(.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)).handlers { h() }
        let claimed = center.route(.keyDown(keyCode: space, cgFlags: Flags.rightOption, isRepeat: false))
        for h in claimed.handlers { h() }
        #expect(claimed.swallow)
        _ = center.route(.keyUp(keyCode: space))
        for h in center.route(.flagsChanged(keyCode: rightOption, cgFlags: 0)).handlers { h() }
        #expect(log == ["down", "asked", "space", "up"])
        log = []
        claim = false
        for h in center.route(.flagsChanged(keyCode: rightOption, cgFlags: Flags.rightOption)).handlers { h() }
        let chord = center.route(.keyDown(keyCode: space, cgFlags: Flags.rightOption, isRepeat: false))
        for h in chord.handlers { h() }
        #expect(!chord.swallow && log == ["down", "asked", "chord"])
    }

    // MARK: the gesture with the state machine

    private func run(_ events: [DictationEvent], _ machine: inout DictationMachine) -> [DictationEffect] {
        events.flatMap { machine.handle($0) }
    }

    /// Case 13: ⌥Space as the recording starts (hold to talk and auto-stop with Right ⌥): the dictation starts at once,
    /// in Rewrite. The arm timer adds nothing, and letting go after talking finishes it as usual.
    @Test(arguments: [ActivationMode.holdToTalk, .autoStop])
    func optionSpaceAtTheStartBeginsARewriteRecording(mode: ActivationMode) {
        var g = HotkeyGesture(mode: mode, modifierOnly: true, singleKey: true)
        var machine = DictationMachine(mode: mode)
        #expect(run(g.down(at: 0), &machine).isEmpty)
        #expect(g.spaceAction(recording: false) != .none)
        guard case .startRewrite(let events) = g.space(at: 0.05, recording: false) else { Issue.record("no start"); return }
        #expect(run(events, &machine) == [.start])
        _ = machine.handle(.serverReady)
        #expect(g.armDue(pressedAt: 0, at: 0.2).isEmpty)
        // Held while talking, then let go: finished (in auto-stop, a long hold ends on release too).
        #expect(run(g.up(at: 3), &machine) == [.finalize])
        #expect(machine.state == .finalizing)
    }

    /// Case 14: ⌥Space during a hold-to-talk recording turns Rewrite on; the press goes on and its release finishes.
    @Test func optionSpaceDuringHoldToTalkKeepsRecording() {
        var g = HotkeyGesture(mode: .holdToTalk, modifierOnly: true, singleKey: true)
        var machine = DictationMachine(mode: .holdToTalk)
        _ = g.down(at: 0)
        #expect(run(g.armDue(pressedAt: 0, at: 0.2), &machine) == [.start])
        _ = machine.handle(.serverReady)
        #expect(g.space(at: 2, recording: true) == .rewriteOn)
        #expect(machine.state == .listening)
        #expect(run(g.up(at: 4), &machine) == [.finalize])
    }

    /// Case 14: ⌥Space during a tap-started (hands-free) recording turns Rewrite on, and that press is used up: neither
    /// its arm timer nor its release (a tap, which would otherwise stop) touches the recording.
    @Test(arguments: [true, false])
    func optionSpaceDuringATapStartedRecordingNeitherStopsNorCancels(singleKey: Bool) {
        var g = HotkeyGesture(mode: .autoStop, modifierOnly: true, singleKey: singleKey)
        var machine = DictationMachine(mode: .autoStop)
        _ = g.down(at: 0)
        var started = run(g.armDue(pressedAt: 0, at: 0.2), &machine)
        started += run(g.up(at: 0.3), &machine)
        #expect(started == [.start])
        _ = machine.handle(.serverReady)
        #expect(machine.state == .listening)
        _ = g.down(at: 10)
        #expect(g.space(at: 10.05, recording: true) == .rewriteOn)
        #expect(run(g.armDue(pressedAt: 10, at: 10.2), &machine).isEmpty)
        #expect(run(g.up(at: 10.3), &machine).isEmpty)
        #expect(machine.state == .listening)
        // The next tap still stops it.
        _ = g.down(at: 20)
        #expect(run(g.armDue(pressedAt: 20, at: 20.2) + g.up(at: 20.3), &machine) == [.finalize])
    }

    /// On ⌥ (either side) with no dictation running, ⌥Space keeps typing a non-breaking space: Space is not claimed.
    @Test func eitherSideOptionNeverStartsOnSpace() {
        let g0 = HotkeyGesture(mode: .autoStop, modifierOnly: true, singleKey: false)
        var g = g0
        _ = g.down(at: 0)
        #expect(g.spaceAction(recording: false) == .none)
        var hold = HotkeyGesture(mode: .holdToTalk, modifierOnly: true, singleKey: false)
        _ = hold.down(at: 0)
        #expect(hold.spaceAction(recording: false) == .none)
        // A key shortcut (⌃⌥Space) has no Space action at all.
        var key = HotkeyGesture(mode: .autoStop, modifierOnly: false)
        _ = key.down(at: 0)
        #expect(key.spaceAction(recording: true) == .none)
    }
}

// MARK: permit

@Suite struct RewritePermitTests {
    private func prefs() -> (Preferences, UserDefaults, String) {
        let suite = "chirp-rewrite-permit-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        return (Preferences(defaults: defaults), defaults, suite)
    }

    private func health(local: Bool?, organize: Bool? = true, budget: Double? = nil) throws -> Health {
        var json: [String: Any] = ["ok": true, "correction": "available"]
        if let local { json["correction_leaves_machine"] = !local }
        if let organize { json["dictation_organize"] = organize }
        if let budget { json["operation_deadlines"] = ["dictation_organize": budget] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Health.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// Case 10c: clean-up off in Settings, model on this computer: Rewrite is offered and promotes correction for the
    /// recording; the stored clean-up choice is untouched.
    @Test func localWithCleanupOffPromotesAndNeverChangesTheStoredChoice() throws {
        let (p, defaults, suite) = prefs()
        defer { defaults.removePersistentDomain(forName: suite) }
        p.correction = false
        let permit = try #require(p.rewritePermit(health: try health(local: true, budget: 45)))
        #expect(permit.promotesCorrection)
        #expect(permit.timeout == 50)   // 45 s advertised + the 5 s client margin
        #expect(defaults.object(forKey: "correction") as? Bool == false)
        #expect(!p.permitsCorrection(health: try health(local: true)))
    }

    /// Case 10d: an external destination the user has not agreed to (or one that is unknown): no Rewrite at all.
    @Test func externalWithoutConsentIsNotOffered() throws {
        let (p, defaults, suite) = prefs()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(p.rewritePermit(health: try health(local: false)) == nil)
        #expect(p.rewritePermit(health: try health(local: nil)) == nil)
        p.correction = false
        #expect(p.rewritePermit(health: try health(local: false)) == nil)
        // Explicitly agreed: offered, and correction is already on, so nothing is promoted.
        p.correction = true
        #expect(p.rewritePermit(health: try health(local: false)) == RewritePermit(promotesCorrection: false, timeout: 50))
    }

    @Test func aServerWithoutTheCapabilityOffersNothing() throws {
        let (p, defaults, suite) = prefs()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(p.rewritePermit(health: try health(local: true, organize: nil)) == nil)
        #expect(p.rewritePermit(health: try health(local: true, organize: false)) == nil)
        #expect(p.rewritePermit(health: Health(correction: "unavailable", correctionLeavesMachine: false, dictationOrganize: true)) == nil)
        #expect(p.rewritePermit(health: nil) == nil)
    }
}

// MARK: overlay

@Suite @MainActor struct RewriteOverlayTests {
    /// Cases 13/17: the HUD and the island show the Rewrite chip while recording, with its state; it goes at stop and
    /// with `reset`. The island takes a click only while it shows.
    @Test func chipShowsWhileRecordingWithItsState() {
        let model = HUDModel()
        model.status = HUDStatus.listening
        #expect(IslandPresentation.of(model).rewrite == nil)
        model.rewriteOffered = true
        #expect(IslandPresentation.of(model).rewrite == false)
        model.rewriteOn = true
        let on = IslandPresentation.of(model)
        #expect(on.rewrite == true && on.accessibilityLabel.contains("Rewrite on"))
        model.stable = "so the plan is"
        #expect(IslandPresentation.of(model).rewrite == true)
        // Polishing (after stop) never shows the toggle.
        model.beginPolishing(raw: "so the plan is", style: "Rewrite")
        #expect(IslandPresentation.of(model).rewrite == nil)
        model.reset()
        #expect(!model.rewriteOffered && !model.rewriteOn && model.onToggleRewrite == nil)
    }

    @Test func rewriteProfileIsNamedAndHiddenFromPickers() {
        #expect(CorrectionProfile.name(for: CorrectionProfile.rewriteID, in: nil) == "Rewrite")
        #expect(!CorrectionProfile.offered(by: nil).contains { $0.id == CorrectionProfile.rewriteID })
        #expect(CorrectionProfile.builtIn.first { $0.id == "notes" }?.rewrites == false)
    }
}

// MARK: History

private func historyDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("chirp-rewrite-history-\(UUID().uuidString)", isDirectory: true)
}

@Suite(.serialized) struct RewriteHistoryTests {
    /// Case 18: an entry sealed before this change (no `rewritten`, no `cleanupMode`) decodes with its fields unchanged,
    /// and an unknown mode name never stops a day from loading.
    @Test func olderEntriesDecodeUnchanged() throws {
        let id = UUID()
        let old = #"{"id":"\#(id.uuidString)","date":800000000,"text":"Send it Friday.","raw":"send it friday","bundleID":"com.apple.mail","appName":"Mail","duration":3.5,"style":"email"}"#
        let entry = try JSONDecoder().decode(DictationEntry.self, from: Data(old.utf8))
        #expect(entry.id == id && entry.text == "Send it Friday." && entry.raw == "send it friday")
        #expect(entry.style == "email" && entry.duration == 3.5 && entry.appName == "Mail")
        #expect(entry.rewritten == nil && entry.mode == nil)
        let future = #"{"id":"\#(id.uuidString)","date":800000000,"text":"x","duration":0,"cleanupMode":"summary"}"#
        let tolerant = try JSONDecoder().decode(DictationEntry.self, from: Data(future.utf8))
        #expect(tolerant.mode == nil && tolerant.cleanupMode == "summary")
        // Round trip keeps the new fields.
        var e = entry
        e.mode = .organize
        e.rewritten = "We ship Friday."
        let back = try JSONDecoder().decode(DictationEntry.self, from: JSONEncoder().encode(e))
        #expect(back == e && back.mode == .organize)
    }

    /// Case 19: Rewrite this sends the saved raw transcript and stores the rewrite beside the original. Text and raw
    /// stay, both are searchable, and the faithful-only answer or an error stores nothing.
    @Test @MainActor func rewriteThisStoresBesideTheOriginal() async throws {
        let store = DictationHistoryStore(directory: historyDirectory(), keys: MemoryHistoryKeyStore())
        let history = DictationHistory(store: store)
        let original = DictationEntry(date: Date(), text: "So we should ship it on Friday.", raw: "um so we should ship it on friday",
                                      bundleID: "com.example.chat", appName: "Chat", duration: 4, style: "chat")
        await history.record(original)
        let sent = OrganizeCalls()
        let outcome = await history.rewrite(original.id) { raw in
            sent.add(raw)
            return DictationOrganizeResponse(raw: raw, text: " Ship it Friday. ", corrected: true)
        }
        #expect(outcome == .rewritten)
        #expect(sent.all == ["um so we should ship it on friday"])
        let kept = try #require(history.entries.first { $0.id == original.id })
        #expect(kept.text == original.text && kept.raw == original.raw && kept.style == "chat")
        #expect(kept.rewritten == "Ship it Friday.")
        #expect(HistorySearch.matches(kept, "Ship it Friday"))

        let faithful = await history.rewrite(original.id) { raw in
            DictationOrganizeResponse(raw: raw, text: "So we should ship it on Friday.", corrected: true, correctionError: "guard")
        }
        #expect(faithful == .failed(.notRewritten))
        let tooLong = await history.rewrite(original.id) { _ in throw DictationOrganizeError.tooLong }
        #expect(tooLong == .failed(.tooLong))
        #expect(history.entries.first { $0.id == original.id }?.rewritten == "Ship it Friday.")
        #expect(await history.rewrite(UUID()) { _ in throw DictationOrganizeError.emptyText } == .gone)

        // "Use raw" afterwards keeps the rewrite too.
        await history.usedRaw(original.id)
        let raw = try #require(history.entries.first { $0.id == original.id })
        #expect(raw.text == original.raw && raw.rewritten == "Ship it Friday.")
        #expect(raw.previousInsertion == original.text)
    }

    /// The History model: the action is hidden without a permit, and runs once at a time.
    @Test @MainActor func modelOffersRewriteOnlyWhenPermitted() {
        let model = HistoryModel()
        let entry = DictationEntry(date: Date(), text: "Hi.", raw: "hi")
        var asked = 0
        model.onRewrite = { _ in asked += 1 }
        model.rewrite(entry)
        #expect(asked == 0)
        model.canRewrite = true
        model.rewrite(entry)
        model.rewrite(entry)
        #expect(asked == 1 && model.rewriting == [entry.id])
        model.rewriteFinished(entry.id, .rewritten)
        #expect(model.rewriting.isEmpty && model.flash == HistoryText.rewriteSaved)
    }
}

private final class OrganizeCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var raws: [String] = []
    var all: [String] { lock.withLock { raws } }
    func add(_ raw: String) { lock.withLock { raws.append(raw) } }
}
