import Foundation
import Testing
@testable import ChirpCore

/// Long dictations into apps that are not browsers: an AX write that lands late or is ignored, a slow app taking in a
/// long paste, a field that stops answering, and the next dictation after any of them. Text is inserted exactly once.
@MainActor
@Suite struct LongInsertionTests {
    /// About a minute of speech.
    static let long = String(repeating: "We should ship the new onboarding flow next week and tell the team. ", count: 25)

    // MARK: windows scale with the text

    @Test func theAXVerifyWindowGrowsWithTheTextUpToOneSecond() {
        #expect(TextInserter.axVerifyWindow(length: 5) == .milliseconds(152))
        #expect(TextInserter.axVerifyWindow(length: 500) == .milliseconds(400))
        #expect(TextInserter.axVerifyWindow(length: 1_700) == .milliseconds(1_000))
        #expect(TextInserter.axVerifyWindow(length: 100_000) == .milliseconds(1_000))
        #expect(TextInserter.lateCheckWindow(length: 0) == .milliseconds(200))
        #expect(TextInserter.lateCheckWindow(length: 100_000) == .milliseconds(1_000))
    }

    @Test func thePasteCheckGrowsWithTheTextUpToAboutTwoSeconds() {
        #expect(TextInserter.pasteCheckCount(length: 10) == TextInserter.pasteChecks)
        #expect(TextInserter.pasteCheckCount(length: 1_700) == TextInserter.pasteChecks + 17)
        #expect(TextInserter.pasteCheckCount(length: 100_000) == TextInserter.maxPasteChecks)
        #expect(TextInserter.pasteCheckInterval * TextInserter.maxPasteChecks <= .milliseconds(2_000))
    }

    // MARK: unverified AX writes

    /// The app accepted `AXSelectedText` and ignored it (the field reads exactly as before): ⌘V is safe, and it lands once.
    @Test func anIgnoredAXWriteFallsBackToOnePaste() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .unverified
        sys.field = "Notes: "
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert(Self.long) == .inserted(.paste))
        #expect(sys.calls == ["ax", "paste"])
        #expect(sys.field == "Notes: " + Self.long)
        await inserter.settle()
        #expect(board.text == "user clipboard")          // the user's clipboard is put back
    }

    /// A slow app applies the AX write after the verify window: it is not pasted again, and the clipboard is untouched.
    @Test(arguments: [0, 3, 10])
    func aLateAXWriteIsNeverPastedAgain(readsLate: Int) async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .unverified
        sys.axLandsAfterReads = readsLate
        sys.field = "Notes: "
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert(Self.long, undoRaw: "raw") == .inserted(.ax))
        #expect(sys.calls == ["ax"])
        #expect(sys.field == "Notes: " + Self.long)      // exactly once
        #expect(board.text == "user clipboard")
        #expect(inserter.lastAXRange == nil)              // where it landed is not known, so nothing is replaced in place
        #expect(inserter.canUseRaw)
    }

    /// The field stops answering right after the write (a busy app): it may still land, so no ⌘V. The text waits on the
    /// clipboard as a normal copy, and stays there.
    @Test func aFieldThatStopsAnsweringKeepsTheTextOnTheClipboard() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .unverified
        sys.field = "Notes: "
        sys.fieldUnreadableAfterAX = true
        let inserter = sys.inserter(board: board)
        let outcome = await inserter.insert(Self.long)
        #expect(outcome == .insertedUnverified && outcome.leftOnClipboard)
        #expect(sys.calls == ["ax"])
        #expect(board.text == Self.long && board.lastWriteTransient == false)
        await inserter.settle()
        #expect(board.text == Self.long)
    }

    // MARK: slow pastes

    /// A long paste a slow app shows only after about a second: confirmed, not a "press ⌘V" warning.
    @Test func aLongPasteGetsLongerToShowUpInTheField() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .notAttempted
        sys.field = ""
        sys.pasteLandsAfterReads = 25                     // past the 15 checks a short text gets
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert(Self.long) == .inserted(.paste))
        #expect(sys.field == Self.long)
        await inserter.settle()
        #expect(board.text == "user clipboard")
    }

    @Test func aShortPasteKeepsTheShortCheck() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .notAttempted
        sys.field = ""
        sys.pasteLandsAfterReads = 25
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert("ok") == .pasteUnconfirmed(.unchanged))
        await inserter.settle()
        #expect(board.text == "ok")                       // kept for a manual ⌘V
    }

    // MARK: Chromium and Electron apps

    @Test func anElectronAppNotInTheListPastesFirst() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.bundle = "com.example.electron-notes"
        sys.webEngine = true
        sys.ax = .unverified                              // it would accept and maybe apply the AX write late
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert("dictated text") == .pasteUnconfirmed(.unreadable))
        #expect(sys.calls == ["paste"])
        #expect(!inserter.canReplaceInPlace())
        #expect(InsertionPolicy.plan(secureInput: false, axTrusted: true, bundleID: "com.example.electron-notes", webEngine: true)
                == .try_([.paste, .copy]))
        #expect(InsertionPolicy.plan(secureInput: true, axTrusted: true, bundleID: nil, webEngine: true) == .refuseSecure)
        #expect(InsertionPolicy.plan(secureInput: false, axTrusted: false, bundleID: nil, webEngine: true) == .try_([.copy]))
    }

    // MARK: the next dictation

    /// After an unverified or failed insertion the next one works as usual, and the earlier one's clipboard state does
    /// not eat it.
    @Test func theNextInsertionWorksAfterAnUnverifiedOne() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .unverified
        sys.field = "Notes: "
        sys.fieldUnreadableAfterAX = true
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert("first") == .insertedUnverified)
        // The app recovers; the next dictation goes in by AX.
        sys.fieldUnreadableAfterAX = false
        sys.field = "Notes: first"
        sys.ax = .verified(NSRange(location: 12, length: 6))
        #expect(await inserter.insert("second") == .inserted(.ax))
        #expect(board.text == "first")                    // the earlier text is still there for ⌘V
        // And the one after that, in an app that ignores the AX write, pastes the new text, not the old.
        sys.ax = .unverified
        sys.field = "Draft: "
        #expect(await inserter.insert("third") == .inserted(.paste))
        #expect(sys.pastedTexts == ["third"])
        #expect(sys.field == "Draft: third")
        await inserter.settle()
        #expect(board.text == "first")
    }

    @Test func aPendingRestoreNeverEatsTheNextPaste() async {
        let sys = FakeSystem(), board = FakePasteboard()
        sys.ax = .notAttempted
        sys.field = ""
        let inserter = sys.inserter(board: board)
        #expect(await inserter.insert("one") == .inserted(.paste))
        #expect(await inserter.insert("two") == .inserted(.paste))   // inside the first one's restore window
        #expect(sys.pastedTexts == ["one", "two"])
        #expect(sys.field == "onetwo")
        await inserter.settle()
        #expect(board.text == "user clipboard")           // the original, not "one"
        // A paste that fails to post leaves nothing behind for the next.
        sys.pasteResult = false
        #expect(await inserter.insert("three") == .copied)
        sys.pasteResult = true
        #expect(await inserter.insert("four") == .inserted(.paste))
        #expect(sys.pastedTexts.last == "four")
        await inserter.settle()
        #expect(board.text == "three")                    // the copy-only fallback's text, as the user's clipboard now
    }

    /// The dictation itself: whatever the insertion's outcome, the machine goes back to idle and the next press starts.
    @Test(arguments: [DictationEvent.insertionFinished, .failed("Couldn't insert")])
    func theNextDictationStartsAfterAnyInsertion(end: DictationEvent) {
        var machine = DictationMachine()
        _ = machine.handle(.hotkeyDown(at: 0))
        _ = machine.handle(.serverReady)
        _ = machine.handle(.toggle)
        _ = machine.handle(.correctingReceived)
        #expect(machine.handle(.correctionFailed) == [.insert])
        #expect(machine.state == .inserting)
        _ = machine.handle(end)
        #expect(!machine.state.isActive)
        #expect(machine.handle(.hotkeyDown(at: 40)) == [.start])
        #expect(machine.state == .connecting)
    }
}
