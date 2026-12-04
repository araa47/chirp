import Foundation
import Testing
import ChirpCore
@testable import ChirpIOSCore

struct OrganizeDictationTests {
    @Test func oldAutomaticAndSpokenCommandPreferencesCannotSelectRewrite() throws {
        let preferences = try JSONDecoder().decode(IOSPreferences.self,
            from: Data(#"{"cleanupMode":"auto","spokenCommands":true}"#.utf8))
        #expect(preferences.correction)
        #expect(DictationMode.literal.wire == .literal)
        #expect(DictationMode.allCases.map(\.label) == ["Transcribe", "Rewrite"])
    }

    @Test func rewriteChoicesAreBoundToTheCurrentRecordingBeforeStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = MemorySecretStore(), generation = UUID(), utterance = UUID(), time = Date()
        let app = try SharedBridge(root: root, secrets: secrets, role: .app)
        let keyboard = try SharedBridge(root: root, secrets: secrets, role: .keyboard)
        var state = BridgeState(generation: generation, phase: .listening, utteranceID: utterance,
                                leaseUntil: time.addingTimeInterval(8), cleanupMode: .literal)
        try app.publish(state)
        let command = BridgeCommand(generation: generation, utteranceID: utterance, action: .cleanup(.organize), expiresAt: time.addingTimeInterval(5))
        try keyboard.send(command)
        #expect(try app.takeCommands(generation: generation).map(\.action) == [.cleanup(.organize)])
        #expect(throws: CoreError.foreignUtterance) {
            try keyboard.send(BridgeCommand(generation: generation, utteranceID: UUID(), action: .cleanup(.organize), expiresAt: time.addingTimeInterval(5)))
        }
        state.phase = .correcting; try app.publish(state)
        #expect(throws: CoreError.invalidState) {
            try keyboard.send(BridgeCommand(generation: generation, utteranceID: utterance, action: .cleanup(.literal), expiresAt: time.addingTimeInterval(5)))
        }
    }
    @Test func unrelatedFailedAndEmptyRewriteResponsesAreRejected() throws {
        let valid = DictationOrganizeResponse(raw: "raw", text: "Rewritten.", corrected: true)
        #expect(try OrganizeDictation.validate(valid, raw: "raw").text == "Rewritten.")
        for response in [DictationOrganizeResponse(raw: "different", text: "Wrong.", corrected: true),
                         DictationOrganizeResponse(raw: "raw", text: "raw", corrected: false, correctionError: "timeout"),
                         DictationOrganizeResponse(raw: "raw", text: "", corrected: true)] {
            #expect(throws: (any Error).self) { try OrganizeDictation.validate(response, raw: "raw") }
        }
    }
    @Test func olderCleanedEntriesWithoutRawNeverPretendTheirCleanedTextWasSpoken() {
        #expect(HistoryEntry(text: "cleaned text", corrected: true).rewriteRaw == nil)
        #expect(HistoryEntry(text: "original words", corrected: false).rewriteRaw == "original words")
        #expect(HistoryEntry(text: "cleaned text", raw: "original words", corrected: true).rewriteRaw == "original words")
    }
    @Test func historyRewriteKeepsRawAndDoesNotReviveDeletedOrChangedEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(root: root, secrets: MemorySecretStore())
        try store.setEnabled(true)
        let generation = try store.settings().generation
        let original = try #require(try store.record(text: "Cleaned.", raw: "raw words", corrected: true))
        let rewritten = try #require(try store.organize(original, text: "Rewritten.", corrected: true, generation: generation))
        #expect(rewritten.raw == "raw words" && rewritten.id == original.id && rewritten.createdAt == original.createdAt)
        #expect(try store.organize(original, text: "Late.", corrected: true, generation: generation) == nil)
        try store.delete(id: original.id)
        #expect(try store.organize(rewritten, text: "Deleted.", corrected: true, generation: generation) == nil)
        #expect(try store.entries().isEmpty)
    }
    @Test func disablingAndReenablingHistoryFencesAnInflightRewrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(root: root, secrets: MemorySecretStore())
        try store.setEnabled(true)
        let generation = try store.settings().generation
        let entry = try #require(try store.record(text: "old raw"))
        try store.setEnabled(false); try store.setEnabled(true)
        #expect(try store.organize(entry, text: "Late.", corrected: true, generation: generation) == nil)
        #expect(try store.entries().first?.text == "old raw")
    }
}
