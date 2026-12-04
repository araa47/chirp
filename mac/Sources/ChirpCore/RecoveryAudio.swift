import CryptoKit
import Foundation

/// Identifies the audio and holds its per-recording key inside the sealed History day file.
struct RecoveryAudioReference: Codable, Sendable, Equatable {
    let id: UUID
    let key: Data
    let byteCount: Int
    let expiresAt: Date
}

/// One capture's privacy decision. Revocation is permanent, including while a failed recording is being saved.
final class RecoveryCapturePermission: @unchecked Sendable {
    private let lock = NSLock()
    private let allowed: @Sendable () -> Bool
    private var revoked = false

    init(allowed: @escaping @Sendable () -> Bool) { self.allowed = allowed }

    func revoke() { lock.withLock { revoked = true } }

    func whileAllowed<T>(_ work: () throws -> T) rethrows -> T? {
        try lock.withLock {
            guard !revoked, allowed() else { revoked = true; return nil }
            return try work()
        }
    }
}

/// Holds one block of PCM at most. Completed blocks are encrypted into an unlinked, owner-only scratch file.
/// Only the recording owns its key or a descriptor to the file. Exit, cancellation and a completed dictation
/// release the scratch file automatically.
public final class RecoveryAudioCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let permission: RecoveryCapturePermission
    public let rowID = UUID()
    private var pending = Data()
    private var recording: StagedRecoveryAudio?
    private var closed = false

    public init(directory: URL, allowed: @escaping @Sendable () -> Bool) {
        self.directory = directory
        self.permission = RecoveryCapturePermission(allowed: allowed)
    }

    public func append(_ frame: Data) {
        lock.withLock {
            guard !closed else { return }
            do {
                let accepted: Void? = try permission.whileAllowed {
                    var start = frame.startIndex
                    while start < frame.endIndex {
                        let end = min(start + StagedRecoveryAudio.blockBytes - pending.count, frame.endIndex)
                        pending.append(contentsOf: frame[start..<end])
                        start = end
                        if pending.count == StagedRecoveryAudio.blockBytes { try sealPending() }
                    }
                }
                if accepted == nil { discardLocked() }
            } catch {
                discardLocked()
                chirpLog.info("dictation recovery staging failed")
            }
        }
    }

    /// Call after the mic has delivered its trailing frame. Late callbacks cannot append to the sealed recording.
    public func finish() throws -> StagedRecoveryAudio? {
        try lock.withLock {
            guard !closed else { return nil }
            defer { discardLocked() }
            return try permission.whileAllowed {
                try sealPending()
                return recording
            } ?? nil
        }
    }

    public func discard() {
        lock.withLock {
            permission.revoke()
            discardLocked()
        }
    }

    private func discardLocked() {
        closed = true
        pending = Data()
        recording = nil
    }

    private func sealPending() throws {
        guard !pending.isEmpty else { return }
        if recording == nil { recording = try StagedRecoveryAudio(directory: directory, rowID: rowID, permission: permission) }
        try recording?.append(pending)
        pending = Data()
    }
}

/// The stopped capture transfers this to the store once. The store copies only ciphertext into History.
public final class StagedRecoveryAudio: @unchecked Sendable {
    static let blockBytes = 32_000
    static let sealOverhead = 28  // AES-GCM combined nonce and tag
    let rowID: UUID
    let id = UUID()
    let key = SymmetricKey(size: .bits256)
    private let file: FileHandle
    let permission: RecoveryCapturePermission
    public private(set) var byteCount = 0

    fileprivate init(directory: URL, rowID: UUID, permission: RecoveryCapturePermission) throws {
        self.rowID = rowID
        self.permission = permission
        try NotesAtomicFile.directory(directory)
        var template = Array(directory.appendingPathComponent(".recovery-stage-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard unlink(template) == 0 else { close(fd); throw CocoaError(.fileWriteNoPermission) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    fileprivate func append(_ pcm: Data) throws {
        let aad = Self.context(rowID: rowID, audioID: id, block: byteCount / Self.blockBytes)
        guard let sealed = try AES.GCM.seal(pcm, using: key, authenticating: aad).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        try file.write(contentsOf: sealed)
        byteCount += pcm.count
    }

    static func context(rowID: UUID, audioID: UUID, block: Int) -> Data {
        Data("chirp.history.audio.v1:\(rowID):\(audioID):\(block)".utf8)
    }

    func copyCiphertext(to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.seek(toOffset: 0)
            while let data = try file.read(upToCount: 128 * 1024), !data.isEmpty { try output.write(contentsOf: data) }
            try output.synchronize()
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
