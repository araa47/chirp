import AppKit
import ChirpCore
import ChirpUI
import SwiftUI

/// Dictation History, hosted by the Notes window as its second destination (menu bar: Dictation History… ⌥⌘H; Notes |
/// History in the title bar). This keeps the model, the text size and the callbacks the standalone window had: a dictation
/// is a short piece of text that belongs to another app, its main action (Insert Again) hands the keyboard back to that
/// app, and history is there for people who never use Notes.
@MainActor
final class HistoryWindowController: NSObject {
    let history: DictationHistory
    let model = HistoryModel()
    /// The view's text size, opened at the remembered one.
    let textSize = ChirpTextSize()
    /// Brings the Notes window forward on History.
    var present: () -> Void = {}
    /// The last app other than Chirp that was frontmost: Insert Again goes back to it.
    private var lastOtherApp: NSRunningApplication?
    var onInsertAgain: (String) async -> Void = { _ in }
    var onDelete: (UUID) -> Void = { _ in }
    var onRetry: (DictationEntry) async -> Void = { _ in }
    var onAddToNotes: (DictationEntry) -> Void = { _ in }
    var onOpenSettings: () -> Void = {}
    /// Teach Chirp: learn from what the user says the dictation should have been; returns what became active.
    var onTeach: (DictationEntry, String) async -> [String] = { _, _ in [] }
    /// The server's last health, for "Rewrite this" (offered only with `dictation_organize` and clean-up consent).
    var health: () -> Health? = { nil }

    init(history: DictationHistory) {
        self.history = history
        super.init()
        textSize.restore(settings.historyTextSize)
        textSize.onChange = { settings.historyTextSize = Double($0) }
        model.onCopy = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        model.onInsertAgain = { [weak self] entry in
            guard !entry.isRecoverableFailure else { return }
            self?.insertAgain(entry.text)
        }
        model.onAddToNotes = { [weak self] entry in self?.onAddToNotes(entry) }
        model.onDelete = { [weak self, history] id in
            self?.onDelete(id)
            Task { await history.delete(id) }
        }
        model.onRetry = { [weak self] entry in Task { await self?.onRetry(entry) } }
        model.onRestore = { [history] entry in Task { await history.restore(entry) } }
        model.onOpenSettings = { [weak self] in self?.onOpenSettings() }
        model.onRewrite = { [weak self] entry in self?.rewrite(entry) }
        model.onTeach = { [weak self] entry, wanted in
            Task { @MainActor in
                guard let self else { return }
                self.model.taught(await self.onTeach(entry, wanted))
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                                          queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self?.lastOtherApp = app
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastOtherApp = front
        }
    }

    /// The store changed (a new dictation, a delete, Clear): the window follows.
    func historyChanged() {
        model.show(history.entries)
        model.unavailable = history.unavailable
        model.enabled = settings.historyEnabled
        model.retention = settings.historyRetention
        model.canTeach = settings.learningEnabled
        model.canRewrite = settings.rewritePermit(health: health()) != nil
    }

    /// "Rewrite this" (#417): checked again now (the server or the consent may have changed since the button showed),
    /// then the saved raw transcript goes to the organize endpoint within the Rewrite budget.
    private func rewrite(_ entry: DictationEntry) {
        guard let permit = settings.rewritePermit(health: health()) else {
            model.canRewrite = false
            model.rewriteFinished(entry.id, .failed(.cleanupOff))
            return
        }
        let config = settings.serverConfig()
        Task { [history, model] in
            let outcome = await history.rewrite(entry.id) { raw in try await config.organizeDictation(raw: raw, timeout: permit.timeout) }
            model.rewriteFinished(entry.id, outcome)
        }
    }

    /// Shows History, on the dictation `id` when given.
    func show(selecting id: String? = nil) {
        historyChanged()
        Task { [history] in await history.maintain(retention: settings.historyRetention) }
        if let id, let uuid = UUID(uuidString: id) {
            model.query = ""
            model.selection = uuid
        }
        present()
    }

    /// Insert Again from the window or the menu: the app you were in comes back to the front (Chirp steps aside when
    /// it is active), then the text goes into its focused field.
    func insertAgain(_ text: String) {
        Task {
            if NSApp.isActive, let app = lastOtherApp, !app.isTerminated {
                app.activate()
                for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                // Let the app restore its focused field before the text arrives.
                try? await Task.sleep(for: .milliseconds(150))
            }
            await onInsertAgain(text)
        }
    }
}
