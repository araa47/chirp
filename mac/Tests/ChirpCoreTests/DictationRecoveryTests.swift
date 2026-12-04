import Foundation
import Testing
@testable import ChirpCore

final class RecoveryTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

struct RecoveryFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chirp-recovery-test-\(UUID())")
    let clock = RecoveryTestClock()
    let keys: HistoryKeyStore
    let store: DictationHistoryStore

    init(keys: HistoryKeyStore = MemoryHistoryKeyStore()) {
        self.keys = keys
        let clock = clock
        store = DictationHistoryStore(directory: directory, keys: keys, now: { clock.now })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    var audioFiles: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "recovery" }
    }

    func save(block: Data = Data(count: 3200), repetitions: Int = 1,
              bundleID: String? = nil, style: String? = nil, mode: CleanupMode? = nil) async throws -> DictationEntry {
        let capture = RecoveryAudioCapture(directory: directory, allowed: { true })
        for _ in 0..<repetitions { capture.append(block) }
        let audio = try #require(try capture.finish())
        var row = DictationEntry(id: capture.rowID, date: clock.now, text: "partial words", bundleID: bundleID,
                                 style: style, deliveryStatus: .partlyDelivered)
        row.mode = mode
        try #require(try await store.recordFailure(row, audio: audio))
        return try #require(try await store.entry(row.id))
    }

    func source(_ row: DictationEntry, from store: DictationHistoryStore? = nil) async throws -> RecoveryAudioSource {
        let audioID = try #require(row.recoveryAudioID)
        return try #require(try await (store ?? self.store).recoverySource(row.id, audioID: audioID))
    }

    func url(_ row: DictationEntry) throws -> URL {
        try directory.appendingPathComponent(#require(row.recoveryAudioID).uuidString + DictationHistoryStore.audioSuffix)
    }
}

private final class CapturePolicy: @unchecked Sendable {
    struct State {
        var enabled = true
        var isPrivate = false
        var secure = false
        var excluded: [String] = []
    }

    static let app = "com.example.editor"
    private let lock = NSLock()
    private var state = State()

    func set(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }
    var allowed: Bool {
        lock.withLock {
            HistoryPolicy.shouldRetainFailureAudio(historyEnabled: state.enabled, isPrivate: state.isPrivate,
                                                   secureField: state.secure, bundleID: Self.app, excluded: state.excluded)
        }
    }
}

@MainActor @Suite struct DictationRecoveryTests {
    @Test func encryptedRecordingReopensAndExpiresAtExactly24HoursEvenWithForeverRetention() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let pcm = Data(repeating: 0x5A, count: 3200)
        let row = try await fixture.save(block: pcm)
        let url = try fixture.url(row)
        #expect(try Data(contentsOf: url).range(of: pcm) == nil)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let clock = fixture.clock
        let reopened = DictationHistoryStore(directory: fixture.directory, keys: fixture.keys, now: { clock.now })
        #expect(try await reopened.nextRecoveryExpiry() == clock.now.addingTimeInterval(86400))
        fixture.clock.advance(86399)
        let source = try await fixture.source(row, from: reopened)
        #expect(try await source.segment(at: 0) == pcm)
        fixture.clock.advance(1)
        await #expect(throws: RecoveryTranscriptionError.recordingUnavailable) { try await source.segment(at: 0) }
        #expect(fixture.audioFiles.isEmpty)
        #expect(try await reopened.nextRecoveryExpiry() == nil)
        #expect(try await reopened.prune(retention: .forever) == 0)
        #expect(try await reopened.entry(row.id)?.text == "partial words")
        #expect(try await reopened.entry(row.id)?.recoveryAudioID == nil)
    }

    @Test func aLockedKeychainStillAllowsExpiredCiphertextToBeRemovedOnStartup() async throws {
        struct LockedKeys: HistoryKeyStore {
            func read() throws -> Data? { throw CocoaError(.fileReadNoPermission) }
            func write(_ key: Data) throws { throw CocoaError(.fileWriteNoPermission) }
            func delete() throws {}
        }
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.save()
        let clock = fixture.clock
        let locked = DictationHistoryStore(directory: fixture.directory, keys: LockedKeys(), now: { clock.now })
        #expect(try await locked.nextRecoveryExpiry() == clock.now.addingTimeInterval(86400))
        clock.advance(86400)
        #expect(try await locked.nextRecoveryExpiry() == nil)
        #expect(fixture.audioFiles.isEmpty)
    }

    @Test(arguments: [false, true])
    func tamperedOrCrossRowCiphertextCannotBeReplayed(swap: Bool) async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save(block: Data(repeating: 0x5A, count: 3200))
        let other = try await fixture.save(block: Data(repeating: 0x19, count: 3200))
        let brokenURL = try fixture.url(row)
        var bytes = try Data(contentsOf: swap ? fixture.url(other) : brokenURL)
        if !swap { bytes[bytes.count - 1] ^= 0xFF }
        try bytes.write(to: brokenURL)
        let source = try await fixture.source(row)
        await #expect(throws: RecoveryTranscriptionError.recordingUnavailable) { try await source.segment(at: 0) }
        #expect(!FileManager.default.fileExists(atPath: brokenURL.path))
        #expect(try await fixture.store.entry(row.id)?.recoveryAudioID == nil)
        let intact = try await fixture.source(other)
        #expect(try await intact.segment(at: 0) == Data(repeating: 0x19, count: 3200))
    }

    @Test func completeFinalCancelAndAccidentalHoldDiscardThroughTheCaptureGate() throws {
        for ending in [DictationEvent.finalReceived, .escape, .hotkeyChord, .hotkeyUp(at: 0.1)] {
            let fixture = RecoveryFixture()
            defer { fixture.cleanUp() }
            var machine = DictationMachine(mode: .holdToTalk)
            #expect(machine.handle(.hotkeyDown(at: 0)) == [.start])
            let capture = RecoveryAudioCapture(directory: fixture.directory, allowed: { true })
            capture.append(Data(count: 64_000))
            if ending == .finalReceived {
                #expect(machine.handle(.hotkeyUp(at: 1)) == [.finalize])
            }
            let effect = machine.handle(ending).first
            #expect(effect == .insert || effect == .cancel || effect == .abort(DictationMachine.holdHint))
            capture.discard()
            #expect(try capture.finish() == nil)
            #expect(fixture.audioFiles.isEmpty)
        }
    }

    @Test(arguments: ["off", "private", "excluded", "secure"])
    func aPrivacyGateBeforeOrDuringCaptureDiscardsAllAudio(setting: String) throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        for beforeCapture in [true, false] {
            let policy = CapturePolicy()
            let capture = RecoveryAudioCapture(directory: fixture.directory, allowed: { policy.allowed })
            if !beforeCapture { capture.append(Data(count: 64_000)) }
            policy.set {
                switch setting {
                case "off": $0.enabled = false
                case "private": $0.isPrivate = true
                case "excluded": $0.excluded = [CapturePolicy.app]
                default: $0.secure = true
                }
            }
            capture.append(Data(count: 3200))
            policy.set { $0 = CapturePolicy.State() }
            capture.append(Data(count: 3200))
            #expect(try capture.finish() == nil)
        }
        #expect(fixture.audioFiles.isEmpty)
    }

    @Test func revokingAfterStopCancelsThePendingSaveWithoutAffectingTheNextCapture() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let first = RecoveryAudioCapture(directory: fixture.directory, allowed: { true })
        first.append(Data(repeating: 0x01, count: 32_000))
        let staged = try #require(try first.finish())
        let next = RecoveryAudioCapture(directory: fixture.directory, allowed: { true })
        let nextPCM = Data(repeating: 0x02, count: 1600)
        next.append(nextPCM)
        first.discard()    // a privacy change before the failed row commits
        let row = DictationEntry(id: first.rowID, date: fixture.clock.now, deliveryStatus: .failed)
        #expect(try await !fixture.store.recordFailure(row, audio: staged))
        #expect(try await fixture.store.entry(row.id) == nil)
        let newRow = DictationEntry(id: next.rowID, date: fixture.clock.now, deliveryStatus: .failed)
        let newAudio = try #require(try next.finish())
        #expect(try await fixture.store.recordFailure(newRow, audio: newAudio))
        let saved = try #require(try await fixture.store.entry(newRow.id))
        let source = try await fixture.source(saved)
        #expect(try await source.segment(at: 0) == nextPCM)
    }

    @Test func startsOfNewSessionsDoNotLoseOldAudioAndContinuousCaptureSurvivesPastTenMinutes() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let capture = RecoveryAudioCapture(directory: fixture.directory, allowed: { true })
        let oneSecond = Data(repeating: 0x01, count: 32_000)
        for _ in 0..<600 { capture.append(oneSecond) }
        let lastSecond = Data(repeating: 0x7A, count: 32_000)
        capture.append(lastSecond)
        let audio = try #require(try capture.finish())
        let next = RecoveryAudioCapture(directory: fixture.directory, allowed: { true })
        next.append(Data(count: 1600))
        capture.append(Data(count: 1600))    // stale callback is ignored
        let row = DictationEntry(id: capture.rowID, date: fixture.clock.now, deliveryStatus: .failed)
        #expect(try await fixture.store.recordFailure(row, audio: audio))
        let saved = try #require(try await fixture.store.entry(row.id))
        let source = try await fixture.source(saved)
        #expect(source.segmentCount == 7)
        var bytes = 0
        for index in 0..<source.segmentCount {
            let pcm = try await source.segment(at: index)
            bytes += pcm.count
            if index == 6 { #expect(pcm.suffix(32_000) == lastSecond) }
        }
        #expect(bytes == 601 * 32_000)
        #expect(try next.finish()?.byteCount == 1600)
    }

    @Test func keyWriteFailureAndMissingOrCorruptKeysLeaveNoReachableAudio() async throws {
        struct WriteFailure: HistoryKeyStore {
            func read() throws -> Data? { nil }
            func write(_ key: Data) throws { throw CocoaError(.fileWriteNoPermission) }
            func delete() throws {}
        }
        let fixture = RecoveryFixture(keys: WriteFailure())
        defer { fixture.cleanUp() }
        await #expect(throws: CocoaError.self) { try await fixture.save() }
        #expect(fixture.audioFiles.isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)) == [])
        for key in [nil, Data(count: 7), Data(count: 32)] {
            let healthy = RecoveryFixture()
            defer { healthy.cleanUp() }
            _ = try await healthy.save()
            let reopened = DictationHistoryStore(directory: healthy.directory, keys: MemoryHistoryKeyStore(key: key),
                                                 now: { healthy.clock.now })
            #expect(try await reopened.entries().isEmpty)
            #expect(healthy.audioFiles.isEmpty)
        }
    }

    @Test func restartRemovesOrphanedCiphertextAndUndoDoesNotRestoreAudio() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save()
        let url = try fixture.url(row)
        let orphan = fixture.directory.appendingPathComponent(UUID().uuidString + DictationHistoryStore.audioSuffix)
        try FileManager.default.copyItem(at: url, to: orphan)
        let clock = fixture.clock
        let reopened = DictationHistoryStore(directory: fixture.directory, keys: fixture.keys, now: { clock.now })
        #expect(try await reopened.entries().count == 1)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        let deleted = try #require(try await reopened.delete(row.id))
        #expect(deleted.recoveryAudioID == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try await reopened.add(row)
        #expect(try await reopened.entry(row.id) == deleted)
    }

    @Test func clipboardFailureKeepsAudioAndSuccessfulRetryCommitsTheOlderDay() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save()
        fixture.clock.advance(17 * 3600)
        _ = try await fixture.save()
        #expect(DictationHistoryStore.dayName(row.date) != DictationHistoryStore.dayName(fixture.clock.now))
        let transcript = "Recovered all words."
        let failed = try await RecoveryRetry.run(row, store: fixture.store, transcribe: { _ in RecoveryTranscript(text: transcript) },
                                                 canPublish: { true }, copy: { _ in false })
        #expect(failed == .clipboardFailed)
        #expect(try await fixture.store.entry(row.id) == row)
        #expect(fixture.audioFiles.count == 2)
        var clipboard = ""
        let success = try await RecoveryRetry.run(row, store: fixture.store, transcribe: { _ in RecoveryTranscript(text: transcript) },
                                                  canPublish: { true }, copy: { clipboard = $0; return true })
        #expect(success == .copied)
        #expect(clipboard == transcript)
        let completed = try #require(try await fixture.store.entry(row.id))
        #expect(completed.text == transcript && completed.deliveryStatus == nil && completed.recoveryAudioID == nil)
        #expect(fixture.audioFiles.count == 1)
    }

    @Test func failedHistoryCommitAfterClipboardWriteKeepsRecoveryAndDoesNotChangeVisibleRow() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save()
        let blocked = fixture.directory.appendingPathComponent(DictationHistoryStore.dayName(row.date) + ".tmp")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let result = try await RecoveryRetry.run(row, store: fixture.store, transcribe: { _ in RecoveryTranscript(text: "complete text") },
                                                 canPublish: { true }, copy: { $0 == "complete text" })
        #expect(result == .copiedHistoryUpdateFailed)
        #expect(try await fixture.store.entry(row.id) == row)
        #expect(fixture.audioFiles.count == 1)
    }

    @Test(arguments: ["delete", "clear", "expiry", "replace"])
    func invalidationDuringInferenceCannotCopyOrResurrectTheRow(action: String) async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save()
        let result = try await RecoveryRetry.run(row, store: fixture.store, transcribe: { source in
            #expect(try await source.segment(at: 0).count == 3200)
            switch action {
            case "delete": _ = try await fixture.store.delete(row.id)
            case "clear": try await fixture.store.clear()
            case "expiry": fixture.clock.advance(86400)
            default: try await fixture.store.add(DictationEntry(id: row.id, date: row.date, text: "replacement"))
            }
            return RecoveryTranscript(text: "stale result")
        }, canPublish: { true }, copy: { _ in Issue.record("copied invalidated result"); return true })
        #expect(result == .recordingUnavailable)
        let current = try await fixture.store.entry(row.id)
        #expect(current?.recoveryAudioID == nil)
        #expect(fixture.audioFiles.isEmpty)
        switch action {
        case "delete", "clear": #expect(current == nil)
        case "expiry": #expect(current?.isRecoverableFailure == true)
        default: #expect(current?.text == "replacement")
        }
    }

    @Test func aRevokedOrExpiredPublicationLeaseNeverCallsClipboard() {
        let clock = RecoveryTestClock()
        let revoked = RecoveryPublication(expiresAt: clock.now.addingTimeInterval(2), now: { clock.now })
        revoked.invalidate()
        let expired = RecoveryPublication(expiresAt: clock.now.addingTimeInterval(2), now: { clock.now })
        clock.advance(2)
        for lease in [revoked, expired] {
            #expect(lease.copy("pending", canPublish: { true }, write: { _ in
                Issue.record("invalid lease wrote the clipboard")
                return true
            }) == .recordingUnavailable)
        }
    }

    @Test func aNewDictationDuringInferencePreventsCopyWithoutConsumingTheAudio() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.cleanUp() }
        let row = try await fixture.save()
        var newDictation = false
        let result = try await RecoveryRetry.run(row, store: fixture.store, transcribe: { _ in
            newDictation = true
            return RecoveryTranscript(text: "recovered")
        }, canPublish: { !newDictation }, copy: { _ in Issue.record("overwrote clipboard"); return true })
        #expect(result == .interrupted)
        #expect(try await fixture.store.entry(row.id) == row)
        #expect(fixture.audioFiles.count == 1)
    }
}
