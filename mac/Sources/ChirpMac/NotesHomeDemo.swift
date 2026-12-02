#if DEBUG
import AppKit
import ChirpCore
import ChirpUI
import ScreenCaptureKit
import SwiftUI

/// `ChirpMac --notes-home-demo <directory> [--light|--dark]`: the real Notes window (`NotesWindowController.makeNotesWindow`,
/// the real `NotesWorkspaceView`) around synthetic models, shown on screen and captured one window at a time. Nothing of
/// the user's is read or written: no library, no History, no preferences, no frame autosave, no hotkeys or microphone.
/// Use it through `scripts/notes-home-demo.sh`, which wraps the debug binary in a throwaway bundle (its own defaults domain
/// and the AccentColor asset) so a running Chirp is never touched.
@MainActor
enum NotesHomeDemo {
    /// Today at noon and the board's four notes (two today, two yesterday), one older note, in the local calendar.
    private static func library(empty: Bool = false) -> (NotesLibraryModel, [(UUID, String)]) {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date())
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let d = calendar.date(byAdding: .day, value: -daysAgo, to: day)!
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: d)!
        }
        func note(_ n: Int, _ title: String, _ snippet: String, _ when: Date, duration: TimeInterval = 0) -> NotesLibraryEntry {
            NotesLibraryEntry(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", 700 + n))!, title: title,
                              snippet: snippet, createdAt: when, updatedAt: when, duration: duration)
        }
        let library = NotesLibraryModel()
        library.calendar = calendar
        library.now = { at(0, 12, 30) }
        library.destination = .home
        let notes = [
            note(1, "Courtyard walk", "Move the listening bench under the oak.", at(0, 10, 42), duration: 190),
            note(2, "Workshop supplies", "Two felt pads for each stool.", at(0, 9, 15)),
            note(3, "Window seat", "Try the wider cushion by the window.", at(1, 16, 20), duration: 75),
            note(4, "Rain recordings", "Keep the take from the covered steps.", at(1, 11, 5), duration: 420),
            note(5, "Garden plan", "Tomatoes along the south wall, herbs by the door.", at(4, 14, 30)),
        ]
        library.notes = empty ? [] : notes
        return (library, notes.map { ($0.id, $0.title) })
    }

    private static func history(now: Date) -> HistoryModel {
        let model = HistoryModel()
        model.now = { now }
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        model.enabled = true
        model.show([
            DictationEntry(date: ago(6), text: "Sounds good, I'll push the fix to staging after lunch.", bundleID: "com.apple.TextEdit",
                           appName: "TextEdit", duration: 3.8),
            DictationEntry(date: ago(52), text: "Bring the revised meeting notes to the rehearsal.", bundleID: "com.apple.Notes",
                           appName: "Notes", duration: 5.1),
            DictationEntry(date: ago(60 * 22), text: "Order two felt pads for each stool.", bundleID: "com.apple.TextEdit",
                           appName: "TextEdit", duration: 2.9),
        ])
        model.selection = model.entries.first?.id
        return model
    }

    static func run(directory: URL, only: Bool?) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        ChirpDesign.current = .pond
        let appearances: [Bool] = only.map { [$0] } ?? [false, true]
        for dark in appearances {
            let theme = dark ? "dark" : "light"
            app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let model = NotesModel()
            model.libraryEnabled = true
            model.notesKey = "⌃⌥N"
            model.dictationKey = "⌥"
            let (home, _) = library()
            let calendarNow = home.now()
            let historyModel = history(now: calendarNow)
            let size = ChirpTextSize()
            let window = NotesWindowController.makeNotesWindow(content: NotesWorkspaceView(model: model, library: home, history: historyModel,
                                                                                         historyTextSize: size))
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.center()
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            home.windowResized(window.contentLayoutRect.size)
            func shot(_ name: String) async throws {
                try await Task.sleep(for: .milliseconds(900))
                guard #available(macOS 14.4, *) else { throw CocoaError(.featureUnsupported) }
                try await capture(window, to: directory.appendingPathComponent("\(name)-\(theme).png"), name: "\(name)-\(theme)")
            }
            try await shot("home")
            // Search: a hit that exists only in the transcript.
            let hit = home.notes[0]
            home.revealSearch()
            home.query = "fountain"
            let text = "…from there you can hear the fountain without blocking the path."
            home.results = [NotesSearchResult(entry: hit, snippet: text, matches: [(text as NSString).range(of: "fountain")])]
            try await shot("search")
            home.endSearch()
            // The microphone banner, in context.
            home.readiness = .microphoneOff
            try await shot("microphone")
            home.readiness = nil
            // First visit.
            let saved = home.notes
            home.notes = []
            try await shot("first-visit")
            home.notes = saved
            // One click to History, in the same window.
            home.show(.history)
            try await shot("history")
            home.show(.home)
            window.orderOut(nil)
        }
    }

    /// The window alone, with its title bar and toolbar, without its shadow. ScreenCaptureKit exposes this process's own
    /// windows without the screen-recording grant a background shell lacks.
    @available(macOS 14.4, *)
    private static func capture(_ window: NSWindow, to url: URL, name: String) async throws {
        let scale = window.backingScaleFactor
        if CGPreflightScreenCaptureAccess() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        } else {
            let content = try await SCShareableContent.currentProcess
            guard let shared = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                throw CocoaError(.featureUnsupported)
            }
            let filter = SCContentFilter(desktopIndependentWindow: shared)
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: url)
        }
        print("\(name): window \(Int(window.frame.width))x\(Int(window.frame.height)) pt, content \(Int(window.contentLayoutRect.width))x\(Int(window.contentLayoutRect.height)) pt, scale \(scale)x -> \(url.path)")
    }
}
#endif
