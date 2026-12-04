import Foundation
import Testing
@testable import ChirpCore

@MainActor
final class FakeKeys {
    var secure = false, bundle: String? = "com.tinyspeck.slackmacgap", posted = 0, postResult = true
    var processID: Int32? = 42
    var target: AutoEnterTarget? { processID.map { AutoEnterTarget(processID: $0, bundleID: bundle) } }
    var order: [String] = []
    var destinations: [AutoEnterTarget] = []
    var duringSettle: () -> Void = {}
    func sender() -> AutoEnterSender {
        AutoEnterSender(env: AutoEnterEnvironment(
            secureInputEnabled: { self.secure }, frontmostTarget: { self.target },
            postReturn: { self.posted += 1; self.destinations.append($0); self.order.append("return"); return self.postResult },
            sleep: { delay in
                #expect(delay == AutoEnterSender.settleDelay)
                self.order.append("wait")
                self.duringSettle()
            }))
    }
}

@MainActor
@Suite struct AutoEnterTests {
    let rules = AppStyleRule.defaults

    @Test func offByDefaultAndStored() {
        let suite = UserDefaults(suiteName: "autoenter-\(UUID())")!
        #expect(Preferences(defaults: suite).autoEnter == .off)
        Preferences(defaults: suite).autoEnter = .chatApps
        #expect(Preferences(defaults: suite).autoEnter == .chatApps)
        suite.set("bogus", forKey: "autoEnter")
        #expect(Preferences(defaults: suite).autoEnter == .off)
    }

    @Test func offNeverSends() async {
        let keys = FakeKeys()
        #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .off, rules: rules, skipped: false) == false)
        #expect(keys.posted == 0)
    }

    @Test func alwaysSendsAfterAXAndPaste() async {
        for method in [InsertionMethod.ax, .paste] {
            let keys = FakeKeys()
            keys.bundle = "com.apple.TextEdit"
            #expect(await keys.sender().send(after: .inserted(method), to: keys.target, mode: .always, rules: rules, skipped: false))
            #expect(keys.order == ["wait", "return"], "Return waits for the paste to land")
        }
    }

    @Test func neverAfterAFailedOrCopiedInsertion() async {
        for outcome in [InsertionOutcome.copied, .insertedUnverified, .refusedSecure, .pasteUnconfirmed(.notRead), .pasteUnconfirmed(.unchanged)] {
            let keys = FakeKeys()
            #expect(await keys.sender().send(after: outcome, to: keys.target, mode: .always, rules: rules, skipped: false) == false)
            #expect(keys.posted == 0, "\(outcome)")
        }
    }

    @Test func chatAppsOnlyUsesTheChatRules() async {
        let keys = FakeKeys()
        let sender = keys.sender()
        #expect(await sender.send(after: .inserted(.paste), to: keys.target, mode: .chatApps, rules: rules, skipped: false))
        for id in ["com.apple.mail", "com.apple.Terminal", "com.apple.TextEdit"] {
            keys.bundle = id
            #expect(await sender.send(after: .inserted(.ax), to: keys.target, mode: .chatApps, rules: rules, skipped: false) == false, "\(id)")
        }
        keys.bundle = nil
        #expect(await sender.send(after: .inserted(.ax), to: keys.target, mode: .chatApps, rules: rules, skipped: false) == false)
        #expect(keys.posted == 1)
    }

    @Test func chatAppsFollowTheEditedMapping() async {
        let keys = FakeKeys()
        keys.bundle = "com.apple.TextEdit"
        let edited = rules + [AppStyleRule(bundleID: "com.apple.TextEdit", profile: "chat")]
        #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .chatApps, rules: edited, skipped: false))
        keys.bundle = "com.tinyspeck.slackmacgap"
        let none = rules.filter { $0.profile != "chat" }
        #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .chatApps, rules: none, skipped: false) == false)
    }

    @Test func heldModifierSkipsEvenForAlways() async {
        let keys = FakeKeys()
        #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules, skipped: true) == false)
        #expect(keys.posted == 0)
    }

    @Test func originalAppMustStillBeFocusedBeforeSettling() async {
        for mode in [AutoEnter.always, .chatApps] {
            let keys = FakeKeys()
            let original = keys.target
            keys.bundle = "com.apple.MobileSMS"  // another chat app also allows Return
            keys.processID = 99
            #expect(await keys.sender().send(after: .inserted(.paste), to: original, mode: mode, rules: rules, skipped: false) == false)
            #expect(keys.order.isEmpty, "A destination mismatch does not even start the settle delay")
        }
    }

    @Test func switchingToAnotherChatAppDuringSettleNeverSends() async {
        for mode in [AutoEnter.always, .chatApps] {
            let keys = FakeKeys()
            let original = keys.target
            keys.duringSettle = { keys.bundle = "com.apple.MobileSMS"; keys.processID = 99 }
            #expect(await keys.sender().send(after: .inserted(.paste), to: original, mode: mode, rules: rules, skipped: false) == false)
            #expect(keys.order == ["wait"])
            #expect(keys.destinations.isEmpty)
        }
    }

    @Test func anotherInstanceOfTheOriginalAppNeverReceivesReturn() async {
        let keys = FakeKeys()
        let original = keys.target
        keys.duringSettle = { keys.processID = 99 }
        #expect(await keys.sender().send(after: .inserted(.ax), to: original, mode: .always, rules: rules, skipped: false) == false)
        #expect(keys.destinations.isEmpty)
    }

    @Test func anUnknownOriginalOrCurrentAppNeverReceivesReturn() async {
        let keys = FakeKeys()
        #expect(await keys.sender().send(after: .inserted(.ax), to: nil, mode: .always, rules: rules, skipped: false) == false)
        let original = keys.target
        keys.duringSettle = { keys.processID = nil }
        #expect(await keys.sender().send(after: .inserted(.ax), to: original, mode: .always, rules: rules, skipped: false) == false)
        #expect(keys.destinations.isEmpty)
    }

    @Test func secureInputBeforeOrDuringSettleStopsReturn() async {
        for alreadySecure in [true, false] {
            let keys = FakeKeys()
            keys.secure = alreadySecure
            keys.duringSettle = { keys.secure = true }
            #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules, skipped: false) == false)
            #expect(keys.posted == 0)
        }
    }

    @Test func invalidatedDictationBeforeOrDuringSettleNeverSends() async {
        for initiallyCurrent in [true, false] {
            let keys = FakeKeys()
            var current = initiallyCurrent
            keys.duringSettle = { current = false }
            #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules,
                                            skipped: false, isCurrent: { current }) == false)
            #expect(keys.posted == 0)
        }
    }

    @Test func taskCancellationBeforeOrDuringSettleNeverSends() async {
        for cancelBeforeWait in [true, false] {
            let keys = FakeKeys()
            await Task { @MainActor in
                if cancelBeforeWait { withUnsafeCurrentTask { $0?.cancel() } }
                keys.duringSettle = { withUnsafeCurrentTask { $0?.cancel() } }
                #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules, skipped: false) == false)
            }.value
            #expect(keys.posted == 0)
        }
    }

    @Test func cancelledAndTooShortDictationsIgnoreLateFinals() async {
        // Cancel while listening, finalizing or correcting; also cover a hold shorter than the dictation threshold.
        for phase in 0...3 {
            let keys = FakeKeys()
            var machine = DictationMachine(mode: .holdToTalk)
            machine.handle(.hotkeyDown(at: 0))
            machine.handle(.serverReady)
            if phase == 3 {
                #expect(machine.handle(.hotkeyUp(at: 0.1)) == [.abort(DictationMachine.holdHint)])
            } else {
                if phase >= 1 { machine.handle(.hotkeyUp(at: 1)) }
                if phase >= 2 { machine.handle(.correctingReceived) }
                #expect(machine.handle(.escape) == [.cancel])
            }
            for event in [DictationEvent.correctingReceived, .finalReceived, .correctionFailed] {
                let effects = machine.handle(event)
                #expect(!effects.contains(.insert))
                if effects.contains(.insert) {
                    _ = await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules, skipped: false)
                }
            }
            #expect(keys.posted == 0)
        }
    }

    @Test func aShortValidDictationSendsOnceToItsOriginalApp() async {
        let keys = FakeKeys()
        let original = keys.target
        var machine = DictationMachine(mode: .holdToTalk)
        machine.handle(.hotkeyDown(at: 0))
        machine.handle(.serverReady)
        #expect(machine.handle(.hotkeyUp(at: DictationMachine.tapThreshold)) == [.finalize])
        #expect(machine.handle(.finalReceived) == [.insert])
        #expect(await keys.sender().send(after: .inserted(.paste), to: original, mode: .always, rules: rules, skipped: false))
        machine.handle(.insertionFinished)
        #expect(machine.handle(.finalReceived).isEmpty)
        #expect(keys.destinations == [original!])
    }

    @Test func aFailedPostReportsFalse() async {
        let keys = FakeKeys()
        keys.postResult = false
        #expect(await keys.sender().send(after: .inserted(.ax), to: keys.target, mode: .always, rules: rules, skipped: false) == false)
    }
}
