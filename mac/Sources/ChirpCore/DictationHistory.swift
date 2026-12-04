import CryptoKit
import Foundation
import Observation
import Security

public enum DictationDeliveryStatus: String, Codable, Sendable { case failed, partlyDelivered }

/// One dictation in local history. Its description is redacted.
public struct DictationEntry: Codable, Sendable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public var id: UUID
    public var date: Date
    /// What went into the field (after "Use raw", the raw transcript).
    public var text: String
    /// The raw transcript, only when clean-up changed it.
    public var raw: String?
    /// The app that was frontmost when the dictation started.
    public var bundleID: String?
    public var appName: String?
    /// Seconds of audio.
    public var duration: TimeInterval
    /// The clean-up style id, when clean-up ran.
    public var style: String?
    /// History's "Rewrite this" result (#417), kept beside `text` and never in its place. Absent from older entries.
    public var rewritten: String?
    /// The previous insertion when the user chose Use raw, which puts the original words back in the field.
    public var previousInsertion: String?
    /// How `text` was produced (`literal` Transcribe or `organize` Rewrite), by its wire name so a value this version
    /// does not know never stops a day's entries from loading. Use `mode`.
    public var cleanupMode: String?
    /// Present only when delivery failed or was incomplete; successful rows retain their legacy encoding.
    public var deliveryStatus: DictationDeliveryStatus?
    /// Only encoded inside the sealed day file.
    var recovery: RecoveryAudioReference?
    public var recoveryAudioID: UUID? { recovery?.id }
    public var recoveryExpiresAt: Date? { recovery?.expiresAt }

    public init(id: UUID = UUID(), date: Date, text: String = "", raw: String? = nil, bundleID: String? = nil, appName: String? = nil,
                duration: TimeInterval = 0, style: String? = nil, deliveryStatus: DictationDeliveryStatus? = nil) {
        self.id = id
        self.date = date
        self.text = text
        self.raw = raw == text ? nil : raw
        self.bundleID = bundleID
        self.appName = appName
        self.duration = duration
        self.style = style
        self.deliveryStatus = deliveryStatus
    }

    public var isRecoverableFailure: Bool { deliveryStatus != nil }

    public func withoutRecoveryAudio() -> Self {
        var entry = self
        entry.recovery = nil
        return entry
    }

    /// How `text` was produced, when clean-up ran: Transcribe (`literal`) or Rewrite (`organize`).
    public var mode: CleanupMode? {
        get { cleanupMode.flatMap(CleanupMode.init(rawValue:)) }
        set { cleanupMode = newValue?.rawValue }
    }
    /// The words this entry was transcribed from: what "Rewrite this" rewrites.
    public var source: String { raw ?? text }

    /// Clean-up changed the words: the row shows a "cleaned" badge and the detail a diff.
    public var cleaned: Bool { raw != nil }
    /// What the History window calls the app.
    public var appTitle: String { appName ?? bundleID ?? "Unknown app" }

    public var description: String { "DictationEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// How long dictation history is kept (Settings → History & privacy). 30 days by default.
public enum DictationRetention: String, CaseIterable, Codable, Sendable {
    case oneDay, sevenDays, thirtyDays, ninetyDays, forever

    public static let `default` = DictationRetention.thirtyDays

    public var days: Int? {
        switch self {
        case .oneDay: 1
        case .sevenDays: 7
        case .thirtyDays: 30
        case .ninetyDays: 90
        case .forever: nil
        }
    }

    public var title: String {
        switch self {
        case .oneDay: "1 day"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        case .ninetyDays: "90 days"
        case .forever: "Forever"
        }
    }
}

/// What history keeps, and what it never does. Pure, so it is unit-tested.
public enum HistoryPolicy {
    /// Longest dictation kept (characters); anything longer is not recorded.
    public static let maxCharacters = 20_000
    /// Most entries kept, whatever the retention; the oldest go first.
    public static let maxEntries = 10_000

    public static func shouldRetainFailureAudio(historyEnabled: Bool, isPrivate: Bool, secureField: Bool, bundleID: String?, excluded: [String]) -> Bool {
        historyEnabled && !isPrivate && !secureField && !(bundleID.map(excluded.contains) ?? false)
    }

    /// Password managers: never recorded unless the user takes them off the list.
    public static let defaultExcludedApps = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.Passwords",
        "com.apple.keychainaccess",
    ]

    /// Whether this insertion goes into the history. Only text that reached the user (inserted, written but
    /// unverified, or copied) counts; a secure field, a refused insertion, an excluded app or an empty or oversized
    /// text never does. A cancelled dictation never gets here.
    public static func shouldRecord(enabled: Bool, outcome: InsertionOutcome, secureField: Bool, bundleID: String?,
                                    excluded: [String], text: String) -> Bool {
        guard enabled, !secureField, outcome != .refusedSecure else { return false }
        if let bundleID, excluded.contains(bundleID) { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= maxCharacters
    }
}

/// Where the history's key lives. The app's is the Keychain; tests use memory.
public protocol HistoryKeyStore: Sendable {
    /// The key, or nil when there is none.
    func read() throws -> Data?
    func write(_ key: Data) throws
    func delete() throws
}

public final class MemoryHistoryKeyStore: HistoryKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    public init(key: Data? = nil) { self.key = key }
    public func read() throws -> Data? { lock.withLock { key } }
    public func write(_ key: Data) throws { lock.withLock { self.key = key } }
    public func delete() throws { lock.withLock { key = nil } }
}

/// The history's 256-bit key as one generic-password item, never synchronizable: the data-protection keychain as
/// `WhenUnlockedThisDeviceOnly` when the build may use it, else (a self-signed build) this Mac's login keychain,
/// which iCloud Keychain never syncs. The same rules as `KeychainVoiceProfileStore`.
public struct KeychainHistoryKeyStore: HistoryKeyStore {
    public static let service = "Chirp Dictation History"
    /// The history's key, and Learn from my edits' own (so Clear history leaves what was learned).
    public static let historyAccount = "history-key-v1"
    public static let learnedAccount = "learned-key-v1"
    let service: String
    let account: String

    public init(service: String = KeychainHistoryKeyStore.service, account: String = KeychainHistoryKeyStore.historyAccount) {
        self.service = service
        self.account = account
    }

    public enum KeychainError: Error, Equatable { case status(OSStatus) }

    private func query(_ dataProtection: Bool, _ extra: [String: Any] = [:]) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q.merging(extra) { $1 }
    }

    public func read() throws -> Data? {
        for dp in [true, false] {
            var data: AnyObject?
            let status = SecItemCopyMatching(query(dp, [kSecMatchLimit as String: kSecMatchLimitOne,
                                                        kSecReturnData as String: true]) as CFDictionary, &data)
            if status == errSecSuccess, let data = data as? Data { return data }
            guard [errSecItemNotFound, errSecMissingEntitlement].contains(status) else { throw KeychainError.status(status) }
        }
        return nil
    }

    public func write(_ key: Data) throws {
        for dp in [true, false] {
            var status = SecItemUpdate(query(dp) as CFDictionary, [kSecValueData as String: key] as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query(dp, [kSecValueData as String: key, kSecAttrLabel as String: "Chirp dictation history key",
                                               kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) as CFDictionary, nil)
            }
            if status == errSecMissingEntitlement { continue }
            guard status == errSecSuccess else { throw KeychainError.status(status) }
            return
        }
    }

    public func delete() throws {
        for dp in [true, false] {
            let status = SecItemDelete(query(dp) as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else { throw KeychainError.status(status) }
        }
    }
}

extension NotesJournalCodec {
    /// AES-GCM with `key`; `context` is authenticated with every file so a sealed file cannot be swapped for another.
    public static func aesGCM(key: SymmetricKey, context: String) -> NotesJournalCodec {
        let aad = Data(context.utf8)
        return NotesJournalCodec(
            seal: { plain in
                guard let combined = try AES.GCM.seal(plain, using: key, authenticating: aad).combined else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return combined
            },
            open: { sealed in try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad) })
    }
}

public enum DictationHistoryError: Error, Equatable { case keyUnavailable }

/// The sealed dictation history in `~/Library/Application Support/Chirp/History`: one AES-GCM file per day
/// (`yyyy-MM-dd.sealed`, a JSON array of entries), written atomically with owner-only permissions, never indexed by
/// Spotlight. The key is in the Keychain; a file that no longer opens (the key was lost) is discarded, never repaired.
/// Serial disk access and sealing run on this actor.
public actor DictationHistoryStore {
    public nonisolated let directory: URL
    private let keys: HistoryKeyStore
    private let now: @Sendable () -> Date
    /// Day file name → its entries, oldest first, once loaded.
    private var days: [String: [DictationEntry]]?
    private var cachedKey: SymmetricKey?
    static let suffix = ".sealed"
    public static let audioSuffix = ".recovery"
    public static let recoveryLifetime: TimeInterval = 24 * 60 * 60
    static let recoverySegmentBytes = Int(RollingDictationSegmenter.maxSegment * PCMConverter.sampleRate) * 2
    static let schemaContext = "chirp.history.v1:"
    private var publications: [UUID: RecoveryPublication] = [:]

    public static var defaultDirectory: URL {
        NotesJournalStore.defaultDirectory.deletingLastPathComponent().appendingPathComponent("History", isDirectory: true)
    }

    public init(directory: URL = DictationHistoryStore.defaultDirectory, keys: HistoryKeyStore = KeychainHistoryKeyStore(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.keys = keys
        self.now = now
    }

    /// The file a dictation at `date` belongs to (UTC days, so a time-zone change never splits one file in two).
    nonisolated static func dayName(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0) + suffix
    }

    private func key(create: Bool) throws -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        if let data = try keys.read(), data.count == 32 {
            cachedKey = SymmetricKey(data: data)
            return cachedKey
        }
        guard create else { return nil }
        let key = SymmetricKey(size: .bits256)
        try keys.write(key.withUnsafeBytes { Data($0) })
        cachedKey = key
        return key
    }

    private func codec(_ key: SymmetricKey, _ name: String) -> NotesJournalCodec { .aesGCM(key: key, context: Self.schemaContext + name) }

    private func dayFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasSuffix(Self.suffix + ".tmp") { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        return names.filter { $0.hasSuffix(Self.suffix) }
    }

    /// Opens every day file. A missing key with files on disk means they can never be read again: they are deleted.
    /// A Keychain error (locked, denied) throws and leaves everything as it is.
    private func load() throws {
        guard days == nil else { return }
        let files = dayFiles()
        if files.isEmpty {
            days = [:]
            removeOrphanedAudio()
            return
        }
        guard let key = try key(create: false) else {
            chirpLog.info("history key missing files=\(files.count, privacy: .public): discarded")
            for name in files { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            days = [:]
            removeOrphanedAudio()
            return
        }
        var loaded: [String: [DictationEntry]] = [:]
        for name in files {
            let url = directory.appendingPathComponent(name)
            guard let sealed = try? Data(contentsOf: url) else { continue }
            guard let plain = try? codec(key, name).open(sealed),
                  let entries = try? JSONDecoder().decode([DictationEntry].self, from: plain) else {
                chirpLog.info("history file unreadable bytes=\(sealed.count, privacy: .public): discarded")
                try? FileManager.default.removeItem(at: url)
                continue
            }
            loaded[name] = entries
        }
        days = loaded
        try expireAudio()
        for (name, current) in days ?? [:] {
            let available = current.map { entry in
                guard let recording = entry.recovery, !audioFileMatches(recording) else { return entry }
                return entry.withoutRecoveryAudio()
            }
            if available != current { try replaceDay(name, with: available, previous: current) }
        }
        removeOrphanedAudio()
    }

    private func save(_ name: String) throws {
        let entries = days?[name] ?? []
        let url = directory.appendingPathComponent(name)
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        guard let key = try key(create: true) else { throw DictationHistoryError.keyUnavailable }
        try prepareDirectory()
        let plain = try JSONEncoder().encode(entries)
        try NotesAtomicFile.write(try codec(key, name).seal(plain), to: url)
    }

    /// `0700`, and a marker that keeps Spotlight out.
    private func prepareDirectory() throws {
        try NotesAtomicFile.directory(directory)
        let marker = directory.appendingPathComponent(".metadata_never_index")
        if !FileManager.default.fileExists(atPath: marker.path) {
            FileManager.default.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    private func replaceDay(_ name: String, with entries: [DictationEntry], previous: [DictationEntry]) throws {
        days?[name] = entries
        do { try save(name) }
        catch { days?[name] = previous; throw error }
    }

    private func lookup(_ id: UUID) -> (day: String, index: Int)? {
        for (name, list) in days ?? [:] {
            if let index = list.firstIndex(where: { $0.id == id }) { return (name, index) }
        }
        return nil
    }

    private func currentEntry(_ id: UUID) -> DictationEntry? {
        guard let (name, index) = lookup(id) else { return nil }
        return days?[name]?[index]
    }

    /// Newest first.
    public func entries() throws -> [DictationEntry] {
        try load()
        try expireAudio()
        return (days ?? [:]).values.flatMap { $0 }.sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
    }

    public func entry(_ id: UUID) throws -> DictationEntry? {
        try load()
        try expireAudio()
        return currentEntry(id)
    }

    /// Undo restores the row without audio. Only a newly stopped capture can attach a recording.
    public func add(_ entry: DictationEntry) throws {
        try load()
        try put(entry.withoutRecoveryAudio())
        try trim()
    }

    private func put(_ entry: DictationEntry) throws {
        let previous = currentEntry(entry.id)
        let name = Self.dayName(previous?.date ?? entry.date)
        let list = days?[name] ?? []
        var next = list.filter { $0.id != entry.id }
        next.append(entry)
        next.sort { $0.date < $1.date }
        if previous?.recoveryAudioID != entry.recoveryAudioID { publications[entry.id]?.invalidate() }
        try replaceDay(name, with: next, previous: list)
        if let previous, previous.recoveryAudioID != entry.recoveryAudioID { removeAudio(previous) }
    }

    /// The scratch file contains only ciphertext. It becomes reachable from History after the day file commits.
    public func recordFailure(_ entry: DictationEntry, audio: StagedRecoveryAudio) throws -> Bool {
        guard entry.isRecoverableFailure, entry.id == audio.rowID, audio.byteCount >= 2,
              audio.byteCount.isMultiple(of: 2), audio.permission.whileAllowed({ true }) == true else { return false }
        try load()
        guard currentEntry(entry.id)?.recoveryAudioID != audio.id, try key(create: true) != nil else { return false }
        try prepareDirectory()
        let failedAt = min(entry.date, now())
        let expiry = failedAt.addingTimeInterval(Self.recoveryLifetime)
        let url = audioURL(audio.id)
        try audio.copyCiphertext(to: url)
        do {
            try FileManager.default.setAttributes([.modificationDate: failedAt], ofItemAtPath: url.path)
            var saved = entry
            saved.recovery = RecoveryAudioReference(id: audio.id, key: audio.key.withUnsafeBytes { Data($0) },
                                                    byteCount: audio.byteCount, expiresAt: expiry)
            guard try audio.permission.whileAllowed({
                guard expiry > now() else { return false }
                try put(saved)
                return true
            }) == true else {
                removeAudio(saved)
                return false
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        // Trimming is maintenance. A committed row and its audio remain paired if trimming a different day fails.
        do { try trim() } catch { chirpLog.info("history trim failed") }
        return true
    }

    private func audioURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + Self.audioSuffix)
    }

    private func audioFileMatches(_ recording: RecoveryAudioReference) -> Bool {
        guard recording.key.count == 32, recording.byteCount >= 2, recording.byteCount.isMultiple(of: 2) else { return false }
        let blocks = (recording.byteCount - 1) / StagedRecoveryAudio.blockBytes + 1
        let size = (try? audioURL(recording.id).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        return size == recording.byteCount + blocks * StagedRecoveryAudio.sealOverhead
    }

    public func recoverySource(_ id: UUID, audioID: UUID) throws -> RecoveryAudioSource? {
        try load()
        try expireAudio()
        guard let entry = currentEntry(id), let recording = entry.recovery, recording.id == audioID else { return nil }
        guard audioFileMatches(recording) else {
            try dropAudio(entry)
            return nil
        }
        let count = (recording.byteCount - 1) / Self.recoverySegmentBytes + 1
        return RecoveryAudioSource(entry: entry.withoutRecoveryAudio(), segmentCount: count) { [self] index in
            try await readRecoverySegment(id, audioID: audioID, index: index)
        }
    }

    private func readRecoverySegment(_ id: UUID, audioID: UUID, index: Int) throws -> Data {
        try expireAudio()
        guard let entry = currentEntry(id), let recording = entry.recovery, recording.id == audioID else {
            throw RecoveryTranscriptionError.recordingUnavailable
        }
        guard index >= 0, index <= (recording.byteCount - 1) / Self.recoverySegmentBytes else {
            throw RecoveryTranscriptionError.recordingUnavailable
        }
        let start = index * Self.recoverySegmentBytes
        let firstBlock = start / StagedRecoveryAudio.blockBytes
        let end = start + min(Self.recoverySegmentBytes, recording.byteCount - start)
        do {
            let file = try FileHandle(forReadingFrom: audioURL(audioID))
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(start + firstBlock * StagedRecoveryAudio.sealOverhead))
            let key = SymmetricKey(data: recording.key)
            var pcm = Data(capacity: end - start)
            for offset in stride(from: start, to: end, by: StagedRecoveryAudio.blockBytes) {
                let size = min(StagedRecoveryAudio.blockBytes, end - offset) + StagedRecoveryAudio.sealOverhead
                guard let sealed = try file.read(upToCount: size), sealed.count == size else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let aad = StagedRecoveryAudio.context(rowID: id, audioID: audioID, block: offset / StagedRecoveryAudio.blockBytes)
                pcm.append(try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad))
            }
            return pcm
        } catch {
            try dropAudio(entry)
            throw RecoveryTranscriptionError.recordingUnavailable
        }
    }

    /// The lease is checked and consumed synchronously on the main actor with the clipboard write. Deletion,
    /// expiry and replacement can revoke it while the callback is queued. No later finish recreates a row.
    func publishRecovery(_ id: UUID, audioID: UUID, transcript: RecoveryTranscript,
                         canPublish: @MainActor @Sendable () -> Bool,
                         copy: @MainActor @Sendable (String) -> Bool) async throws -> RecoveryRetryResult {
        try expireAudio()
        guard let recording = currentEntry(id)?.recovery, recording.id == audioID,
              audioFileMatches(recording) else { return .recordingUnavailable }
        guard publications[id] == nil else { return .interrupted }
        let publication = RecoveryPublication(expiresAt: recording.expiresAt, now: now)
        publications[id] = publication
        defer { publications[id] = nil }
        let result = await publication.copy(transcript.text, canPublish: canPublish, write: copy)
        guard result == .copied else {
            try expireAudio()
            return result
        }
        do {
            try expireAudio()
            guard let entry = currentEntry(id), entry.recoveryAudioID == audioID else { return .copied }
            var completed = entry.withoutRecoveryAudio()
            completed.text = transcript.text
            completed.raw = transcript.raw == transcript.text ? nil : transcript.raw
            completed.mode = transcript.mode
            completed.style = transcript.style
            completed.deliveryStatus = nil
            try put(completed)
            return .copied
        } catch {
            return .copiedHistoryUpdateFailed
        }
    }

    public func nextRecoveryExpiry() throws -> Date? {
        do {
            try load()
            try expireAudio()
            return (days ?? [:]).values.flatMap { $0 }.compactMap(\.recoveryExpiresAt).min()
        } catch {
            removeExpiredAudioFiles()
            let current = now()
            return audioFileExpiries().map(\.expiry).filter { $0 > current }.min()
        }
    }

    private func audioFileExpiries() -> [(url: URL, expiry: Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "recovery" }.compactMap { url in
            guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
            return (url, modified.addingTimeInterval(Self.recoveryLifetime))
        }
    }

    private func removeExpiredAudioFiles() {
        let current = now()
        for file in audioFileExpiries() where file.expiry <= current { try? FileManager.default.removeItem(at: file.url) }
    }

    private func removeOrphanedAudio() {
        let referenced = Set((days ?? [:]).values.flatMap { $0 }.compactMap(\.recoveryAudioID).map { audioURL($0).lastPathComponent })
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            where name.hasSuffix(Self.audioSuffix) && !referenced.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func expireAudio() throws {
        let current = now()
        for (name, list) in days ?? [:] {
            guard list.contains(where: { ($0.recoveryExpiresAt ?? .distantFuture) <= current }) else { continue }
            let next = list.map { entry in
                guard let expiry = entry.recoveryExpiresAt, expiry <= current else { return entry }
                // Enforce the audio deadline even if updating the visible row fails.
                publications[entry.id]?.invalidate()
                removeAudio(entry)
                return entry.withoutRecoveryAudio()
            }
            try replaceDay(name, with: next, previous: list)
        }
    }

    private func removeAudio(_ entry: DictationEntry) {
        if let id = entry.recoveryAudioID { try? FileManager.default.removeItem(at: audioURL(id)) }
    }

    private func dropAudio(_ entry: DictationEntry) throws {
        publications[entry.id]?.invalidate()
        removeAudio(entry)
        try put(entry.withoutRecoveryAudio())
    }

    /// Changes one entry in place ("Use raw" replaced the insertion); false when it is gone.
    @discardableResult
    public func update(_ id: UUID, _ change: @Sendable (inout DictationEntry) -> Void) throws -> Bool {
        try load()
        guard var entry = currentEntry(id) else { return false }
        change(&entry)
        entry.id = id
        try put(entry)
        return true
    }

    /// Removes one entry and returns it (for Undo).
    @discardableResult
    public func delete(_ id: UUID) throws -> DictationEntry? {
        try load()
        guard let (name, index) = lookup(id), let list = days?[name] else { return nil }
        publications[id]?.invalidate()
        var next = list
        let deleted = next.remove(at: index)
        try replaceDay(name, with: next, previous: list)
        removeAudio(deleted)
        return deleted.withoutRecoveryAudio()
    }

    /// Everything goes: the files and the key, so nothing left behind could be opened again.
    public func clear() throws {
        for publication in publications.values { publication.invalidate() }
        for name in dayFiles() { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        days = [:]
        removeOrphanedAudio()
        cachedKey = nil
        try keys.delete()
    }

    /// Drops entries older than `retention`; returns how many went.
    @discardableResult
    public func prune(retention: DictationRetention) throws -> Int {
        try load()
        try expireAudio()
        removeOrphanedAudio()
        guard let limit = retention.days else { return 0 }
        let cutoff = now().addingTimeInterval(-Double(limit) * 86400)
        var removed = 0
        for (name, list) in days ?? [:] {
            let expired = list.filter { $0.date < cutoff }
            guard !expired.isEmpty else { continue }
            for entry in expired { publications[entry.id]?.invalidate() }
            try replaceDay(name, with: list.filter { $0.date >= cutoff }, previous: list)
            for entry in expired { removeAudio(entry) }
            removed += expired.count
        }
        return removed
    }

    private func trim() throws {
        let all = try entries()
        for entry in all.dropFirst(HistoryPolicy.maxEntries) { try delete(entry.id) }
    }

    /// Entries whose text, raw text or app match `query` (case- and diacritic-insensitive), newest first.
    public func search(_ query: String) throws -> [DictationEntry] {
        let all = try entries()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { HistorySearch.matches($0, q) }
    }
}

public enum HistorySearch {
    public static func matches(_ entry: DictationEntry, _ query: String) -> Bool {
        [entry.text, entry.raw ?? "", entry.previousInsertion ?? "", entry.rewritten ?? "", entry.appTitle].contains {
            $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

/// How History's "Rewrite this" ended.
public enum HistoryRewriteOutcome: Equatable, Sendable {
    /// The rewrite is kept beside the original.
    case rewritten
    /// Nothing was stored; the entry is as it was.
    case failed(HistoryRewriteFailure)
    /// The entry was deleted meanwhile.
    case gone
}

public enum HistoryRewriteFailure: Equatable, Sendable {
    /// Longer than the server rewrites (`ServerConfig.maxDictationOrganizeChars`).
    case tooLong
    /// Clean-up is off on the server (409).
    case cleanupOff
    /// The rewrite did not pass its guard or timed out: the server kept the faithful text instead.
    case notRewritten
    /// Unreachable, an error or a client timeout.
    case server

    /// One short line for the History window.
    public var message: String {
        switch self {
        case .tooLong: "Too long to rewrite"
        case .cleanupOff: "Clean-up is off on your Chirp server"
        case .notRewritten: "Couldn’t rewrite this faithfully — kept as is"
        case .server: "Couldn’t reach your Chirp server to rewrite"
        }
    }
}

/// The dictation history the app and its windows observe. Every disk read, write and seal runs on `store`'s actor;
/// `entries` is the newest-first list. Nothing here is logged.
@MainActor @Observable public final class DictationHistory {
    public let store: DictationHistoryStore
    public private(set) var entries: [DictationEntry] = []
    /// The last load or write failed (the Keychain was locked or denied): the window says so instead of "No dictations".
    public private(set) var unavailable = false
    /// Called after every change of `entries`.
    @ObservationIgnored public var onChange: (() -> Void)?
    @ObservationIgnored public var onWillClear: (() -> Void)?

    public init(store: DictationHistoryStore = DictationHistoryStore()) { self.store = store }

    public func reload() async {
        do {
            entries = try await store.entries()
            unavailable = false
        } catch {
            unavailable = true
            chirpLog.info("history load failed")
        }
        onChange?()
    }

    /// Keeps a committed dictation; the caller already checked `HistoryPolicy.shouldRecord`.
    public func record(_ entry: DictationEntry) async {
        do { try await store.add(entry) } catch { chirpLog.info("history write failed") }
        await reload()
    }

    /// "Use raw" put the raw transcript in the field: the entry keeps what is really there now (and its rewrite).
    public func usedRaw(_ id: UUID) async {
        _ = try? await store.update(id) { entry in
            guard let raw = entry.raw else { return }
            entry.previousInsertion = entry.text
            entry.text = raw
            entry.raw = nil
            entry.mode = nil
        }
        await reload()
    }

    /// "Rewrite this" (#417): sends the entry's raw transcript (`source`) through `organize` (`POST /v1/dictation/organize`;
    /// the caller has checked the server's `dictation_organize` and the user's clean-up consent) and keeps a real rewrite
    /// beside the entry. When the server could only give back the faithful Transcribe text, or failed, nothing changes.
    /// No text is logged.
    public func rewrite(_ id: UUID, organize: @Sendable (String) async throws -> DictationOrganizeResponse) async -> HistoryRewriteOutcome {
        guard let entry = try? await store.entry(id) else { return .gone }
        let response: DictationOrganizeResponse
        do { response = try await organize(entry.source) } catch let error as DictationOrganizeError {
            return .failed(error == .tooLong ? .tooLong : error == .correctionOff ? .cleanupOff : .server)
        } catch { return .failed(.server) }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard response.corrected, response.correctionError == nil, !text.isEmpty else { return .failed(.notRewritten) }
        return await rewrote(id, text: text) ? .rewritten : .gone
    }

    /// "Rewrite this" (#417): keeps `rewritten` beside the entry's text and raw transcript, which stay as they are.
    /// Returns false when the entry is gone.
    @discardableResult
    public func rewrote(_ id: UUID, text rewritten: String) async -> Bool {
        let kept = (try? await store.update(id) { $0.rewritten = rewritten }) ?? false
        await reload()
        return kept
    }

    /// Deletes one entry and returns it, for Undo.
    @discardableResult
    public func delete(_ id: UUID) async -> DictationEntry? {
        let removed = try? await store.delete(id)
        await reload()
        return removed ?? nil
    }

    public func restore(_ entry: DictationEntry) async {
        try? await store.add(entry)
        await reload()
    }

    public func clear() async {
        onWillClear?()
        do { try await store.clear() } catch { chirpLog.info("history clear failed") }
        await reload()
    }

    public func maintain(retention: DictationRetention) async {
        _ = try? await store.prune(retention: retention)
        await reload()
    }

    /// The newest `limit` entries, for the menu's Recent submenu.
    public func recent(_ limit: Int = 3) -> [DictationEntry] { Array(entries.prefix(limit)) }
}
