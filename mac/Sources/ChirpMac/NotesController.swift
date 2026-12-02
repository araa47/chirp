import AppKit
import ChirpCore
import ChirpSpeakers
import ChirpUI

/// Live Notes in the app: `NotesSession` (ChirpUI) wired to the real microphone, server, sounds, permissions, its hotkey and
/// VoiceOver. The session itself is tested with fakes; this file only picks the system parts.
typealias NotesController = NotesSession

@MainActor
extension NotesSession {
    static let hotkeyID: UInt32 = 4

    /// Legacy-server fallback for structure calls.
    nonisolated static let structureTimeout: TimeInterval = 35
    /// A reorganize pass may take longer (up to 3500 chars in and out).
    nonisolated static let reorganizeTimeout: TimeInterval = 50
    /// A voice edit is bounded like a reorganize on the server.
    nonisolated static let editTimeout: TimeInterval = 50

    convenience init(health: @escaping @MainActor @Sendable () -> Health? = { nil }) {
        var deps = NotesSessionDependencies(
            settings: settings,
            engine: SystemCaptureEngine(pickedDevice: { InputDevice.pickedID(uid: settings.inputDeviceUID) }),
            makeSession: { StreamSession(config: settings.serverConfig(), options: $0) },
            structure: { request in try await Self.structure(request, timeout: await health()?.operationTimeout(.notesStructure, fallback: Self.structureTimeout) ?? Self.structureTimeout) },
            reorganize: { request in try await Self.reorganize(request, timeout: await health()?.operationTimeout(.notesReorganize, fallback: Self.reorganizeTimeout) ?? Self.reorganizeTimeout) },
            speakerStore: SortformerModelStore(), journalStore: NotesJournalStore())
        deps.library = NotesLibrary()
        // A re-transcribe start may wait behind live audio for up to a minute before `ready`.
        deps.retranscribeSession = { options in
            var limits = StreamLimits()
            limits.readyDeadline = NotesRetranscriber.readyDeadline
            return StreamSession(config: settings.serverConfig(), options: options, limits: limits)
        }
        deps.edit = { request in try await Self.edit(request, timeout: await health()?.operationTimeout(.notesEdit, fallback: Self.editTimeout) ?? Self.editTimeout) }
        deps.voiceClient = VoiceLibraryClient(list: { try await settings.serverConfig().savedVoices() },
            action: { try await settings.serverConfig().savedVoices($0) },
            identify: { try await settings.serverConfig().identifyVoices($0) },
            prepare: { try await Self.prepareSavedVoiceModel(settings.serverConfig()) })
        deps.voiceProfileStore = KeychainVoiceProfileStore()
        deps.requestMicrophone = { await Permissions.requestMicrophone() }
        deps.openMicrophoneSettings = { Permissions.openSettings(.microphone) }
        deps.microphoneStatus = { Permissions.microphone.rawValue }
        deps.play = { Sounds.play($0) }
        deps.soundStartDelay = { Sounds.startDelay() }
        deps.beep = { NSSound.beep() }
        deps.announce = { text in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        deps.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        deps.registerHotkey = { onDown in HotKeyCenter.shared.register(id: Self.hotkeyID, combo: settings.notesHotkey, onDown: onDown) }
        deps.unregisterHotkey = { HotKeyCenter.shared.unregister(id: Self.hotkeyID) }
        deps.callTap = CallAudio.makeTap()
        let callQueue = DispatchQueue(label: "chirp.notes.call-audio.control", qos: .userInitiated)
        deps.callAudioQueue = { callQueue.async(execute: $0) }
        deps.callApps = { CallAudio.apps() }
        deps.openCallAudioSettings = { Permissions.openSettings(.systemAudio) }
        self.init(deps)
    }

    /// The shared library uses the server's pinned model. Prepare it on first clip use, without a local-model prompt.
    /// Record and labels keep running while this request waits; failure leaves the name in its note for a retry.
    private nonisolated static func prepareSavedVoiceModel(_ server: ServerConfig) async throws {
        var state = try await server.fetchHealth().speakersModel?.state
        if state == .ready { return }
        if state == .notDownloaded || state == .failed { state = try await server.speakersModel(.download).state }
        for _ in 0..<90 {
            try Task.checkCancellation()
            if state == .ready { return }
            guard state == .downloading else { throw VoiceLibraryError.unavailable }
            try await Task.sleep(for: .seconds(1))
            state = try await server.fetchHealth().speakersModel?.state
        }
        throw VoiceLibraryError.unavailable
    }

    /// One structuring call, logged with counts and the guard name only.
    private nonisolated static func structure(_ request: NotesStructureRequest, timeout: TimeInterval) async throws -> NotesStructureResponse {
        try await timed({ try await settings.serverConfig().structureNotes(request, timeout: timeout) }) { result, ms in
            chirpLog.info("notes structure chars=\(request.transcript.count, privacy: .public) result=\(result, privacy: .public) ms=\(ms, privacy: .public)")
        } result: { $0.structured ? "ok" : $0.failureLabel }
    }

    /// One reorganize call, logged with counts and the guard name only.
    private nonisolated static func reorganize(_ request: NotesReorganizeRequest, timeout: TimeInterval) async throws -> NotesReorganizeResponse {
        try await timed({ try await settings.serverConfig().reorganizeNotes(request, timeout: timeout) }) { result, ms in
            chirpLog.info("notes reorganize chars=\(request.notes.count, privacy: .public) scope=\(request.range.length, privacy: .public) result=\(result, privacy: .public) ms=\(ms, privacy: .public)")
        } result: { $0.reorganized ? ($0.changed ? "changed" : "unchanged") : $0.failureLabel }
    }

    /// One voice edit, logged with counts and the outcome code only (never the instruction or the notes).
    private nonisolated static func edit(_ request: NotesEditRequest, timeout: TimeInterval) async throws -> NotesEditResponse {
        try await timed({ try await settings.serverConfig().editNotes(request, timeout: timeout) }) { result, ms in
            chirpLog.info("notes edit chars=\(request.notes.count, privacy: .public) instruction=\(request.instruction.count, privacy: .public) result=\(result, privacy: .public) ms=\(ms, privacy: .public)")
        } result: { $0.edited ? ($0.changed ? "changed" : "unchanged") : $0.failureLabel }
    }

    /// Runs `call`, then logs its outcome (`result` of the answer, or the error code) and duration.
    private nonisolated static func timed<R: Sendable>(_ call: () async throws -> R, log: (String, Int) -> Void,
                                                      result: (R) -> String) async throws -> R {
        let start = ContinuousClock.now
        func ms() -> Int {
            let e = (ContinuousClock.now - start).components
            return Int(Double(e.seconds) * 1000 + Double(e.attoseconds) / 1e15)
        }
        do {
            let r = try await call()
            log(result(r), ms())
            return r
        } catch let error as NotesStructureError {
            log(error.code, ms())
            throw error
        } catch {
            log((error as? URLError)?.code == .timedOut ? "timeout" : "http", ms())
            throw error
        }
    }

    /// New Note: a fresh note starts recording and its window comes forward. Never continues the note on screen.
    func recordNewNote() { recordNew() }

    /// Recent Notes: the note opens in the window. While a note records it opens beside the recording (the window's
    /// selection), so browsing never stops or replaces the recording.
    func showNote(_ id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        window.select(.note(uuid))
    }

    /// The library's newest notes for the menu's Recent Notes, without the one being recorded.
    var recentNotes: [RecentNote] {
        (library?.notes ?? []).filter { !$0.recording }.map { RecentNote(id: $0.id.uuidString, title: $0.title, updatedAt: $0.updatedAt) }
    }

    /// The menu's view of Notes.
    var menuState: MenuBarController.NotesMenuState {
        MenuBarController.NotesMenuState(
            recording: isRecording, finishing: recorder.state == .stopping, paused: isPaused,
            elapsed: model.elapsedText, title: recorder.state.isActive ? recorder.document.title : nil, hasDocument: hasDocument,
            hotkeyRegistered: gate.hotkeyRegistered, debugRetention: isRecording && recorder.debugRetention)
    }
}
