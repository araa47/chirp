import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ChirpCore
@testable import ChirpUI

/// The list-first Home: its day sections and times, the destination state the Notes window follows, the commands each
/// destination allows, the first-visit and microphone cases, and the screen at the window's smallest and regular sizes.
@MainActor
@Suite struct NotesHomeTests {
    private func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    private func date(_ s: String, _ zone: String) -> Date {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: zone)!
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime]
        return f.date(from: s)!
    }

    private func entry(_ at: Date, _ title: String = "n", id: UUID = UUID()) -> NotesLibraryEntry {
        NotesLibraryEntry(id: id, title: title, createdAt: at, updatedAt: at)
    }

    private let us = Locale(identifier: "en_US")

    private func libraryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chirp-home-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: sections and times

    @Test func daysAreLocalCalendarDaysWithTodayAndYesterdayFirst() {
        let utc = calendar("UTC")
        let now = date("2026-10-20 14:03:00", "UTC")
        let list = [entry(date("2026-10-20 09:15:00", "UTC"), "a"), entry(date("2026-10-20 10:42:00", "UTC"), "b"),
                    entry(date("2026-10-19 16:20:00", "UTC"), "c"), entry(date("2026-10-19 11:05:00", "UTC"), "d"),
                    entry(date("2026-10-05 08:00:00", "UTC"), "e"), entry(date("2025-12-31 23:59:00", "UTC"), "f")]
        let groups = NotesLibraryText.dayGroups(list, now: now, calendar: utc, locale: us)
        #expect(groups.map(\.title) == ["Today", "Yesterday", "Mon, Oct 5", "Wed, Dec 31, 2025"])
        #expect(groups[0].entries.map(\.title) == ["b", "a"] && groups[1].entries.map(\.title) == ["c", "d"])
    }

    @Test func midnightSplitsTodayFromYesterdayInTheCalendarsZone() {
        let now = date("2026-10-20 00:30:00", "UTC")
        let late = entry(date("2026-10-19 23:59:59", "UTC"), "late"), early = entry(date("2026-10-20 00:00:00", "UTC"), "early")
        let utc = NotesLibraryText.dayGroups([late, early], now: now, calendar: calendar("UTC"), locale: us)
        #expect(utc.map(\.title) == ["Today", "Yesterday"])
        // The same instants in Los Angeles are both Monday evening: one section, and it is Yesterday's date there.
        let la = NotesLibraryText.dayGroups([late, early], now: date("2026-10-19 20:30:00", "America/Los_Angeles"),
                                            calendar: calendar("America/Los_Angeles"), locale: us)
        #expect(la.map(\.title) == ["Today"] && la[0].entries.count == 2)
    }

    @Test func aDaylightSavingDayIsStillOneDay() {
        // 2026-03-08 has 23 hours in New York; the note from the evening of the 7th is Yesterday, not two days ago.
        let ny = calendar("America/New_York")
        let now = date("2026-03-08 09:00:00", "America/New_York")
        let groups = NotesLibraryText.dayGroups([entry(date("2026-03-07 23:30:00", "America/New_York")),
                                                 entry(date("2026-03-06 00:10:00", "America/New_York"))], now: now, calendar: ny, locale: us)
        #expect(groups.map(\.title) == ["Yesterday", "Fri, Mar 6"])
        // Fall back (2026-11-01, 25 hours): 00:30 on the 1st and 23:30 on the 1st are the same day.
        let fall = NotesLibraryText.dayGroups([entry(date("2026-11-01 00:30:00", "America/New_York")), entry(date("2026-11-01 23:30:00", "America/New_York"))],
                                              now: date("2026-11-01 23:45:00", "America/New_York"), calendar: ny, locale: us)
        #expect(fall.map(\.title) == ["Today"] && fall[0].entries.count == 2)
    }

    @Test func theYearAppearsOnlyOutsideThisYear() {
        let now = date("2027-01-02 10:00:00", "UTC")
        let groups = NotesLibraryText.dayGroups([entry(date("2026-12-30 10:00:00", "UTC")), entry(date("2027-01-01 10:00:00", "UTC"))],
                                                now: now, calendar: calendar("UTC"), locale: us)
        #expect(groups.map(\.title) == ["Yesterday", "Wed, Dec 30, 2026"])
    }

    @Test func tiesAreOrderedByNoteIDSoTheListNeverShuffles() {
        let at = date("2026-10-20 09:00:00", "UTC")
        let ids = (0..<5).map { _ in UUID() }
        let entries = ids.map { entry(at, "n", id: $0) }
        let want = ids.map(\.uuidString).sorted()
        for _ in 0..<3 {
            let got = NotesLibraryText.dayGroups(entries.shuffled(), now: at, calendar: calendar("UTC"), locale: us)[0].entries.map(\.id.uuidString)
            #expect(got == want)
        }
    }

    @Test func rowTimesFollowTheReadersLocale() {
        let at = date("2026-10-20 13:03:00", "UTC")
        // Recent macOS puts a narrow no-break space before PM.
        #expect(NotesLibraryText.clock(at, calendar: calendar("UTC"), locale: us).replacingOccurrences(of: "\u{202F}", with: " ") == "1:03 PM")
        #expect(NotesLibraryText.clock(at, calendar: calendar("UTC"), locale: Locale(identifier: "de_DE")) == "13:03")
    }

    // MARK: destinations

    @Test func homeOmitsTheBlankRecorderDocumentButIncludesAnUnsavedDraft() {
        let library = NotesLibraryModel()
        let model = NotesModel()
        library.notes = [entry(Date(), "Previously saved note")]
        library.selection = .note(model.document.id)
        library.show(.home)
        #expect(library.pendingEntry(for: model) == nil)
        library.show(.editor)
        #expect(library.pendingEntry(for: model)?.id == model.document.id)
        library.show(.home)
        model.document.rename("Draft in progress")
        #expect(library.pendingEntry(for: model)?.id == model.document.id)
    }

    @Test func aRowOpensTheNoteInTheEditorAndTheWindowOpensOnTheEditorOnlyWhenAsked() {
        let library = NotesLibraryModel()
        var seen: [NotesDestination] = [], selected: [NotesSidebarItem?] = []
        library.onDestination = { seen.append($0) }
        library.onSelect = { selected.append($0) }
        let id = UUID()
        library.show(.home)
        library.openNote(id)
        #expect(library.destination == .editor && library.selection == .note(id) && seen == [.home, .editor] && selected == [.note(id)])
        // Showing the destination it is already on says nothing.
        library.show(.editor)
        #expect(seen == [.home, .editor])
        library.openRecentlyDeleted()
        #expect(library.selection == .recentlyDeleted && library.destination == .editor)
    }

    @Test func recordNoteStartsANewNoteOrOpensTheRecordingOrFixesTheBlocker() {
        let library = NotesLibraryModel()
        var started = 0, fixed: [NotesReadiness] = []
        library.onRecordNew = { started += 1 }
        library.onFixReadiness = { fixed.append($0) }
        library.show(.home)
        library.recordNote()
        #expect(started == 1 && fixed.isEmpty)
        // Blocked: the fix runs and nothing starts (it would only land in an empty note with an error).
        library.readiness = .microphoneOff
        library.recordNote()
        #expect(started == 1 && fixed == [.microphoneOff] && library.destination == .home)
        // Recording: the button is the way to that note.
        let recording = UUID()
        library.recordingID = recording
        library.recordNote()
        #expect(started == 1 && library.destination == .editor && library.selection == .note(recording))
    }

    @Test func searchRevealsAndFocusesFromHomeAndHistoryAndEndsClean() {
        let library = NotesLibraryModel()
        var focus = 0
        library.onFocusSearch = { focus += 1 }
        library.show(.history)
        library.revealSearch()
        #expect(library.destination == .home && library.searchRevealed && library.searchFocusRequest == 1 && focus == 1)
        library.revealSearch()
        #expect(library.searchFocusRequest == 2)
        library.query = "lantern"
        library.results = []
        #expect(library.isSearching)
        library.endSearch()
        #expect(library.query.isEmpty && library.results == nil && !library.searchRevealed && !library.isSearching)
        // In the editor the sidebar's own field takes it (the window finds it), not Home's.
        library.show(.editor)
        library.revealSearch()
        #expect(!library.searchRevealed && library.searchFocusRequest == 2 && focus == 3)
    }

    @Test func eachDestinationAllowsOnlyItsOwnCommands() {
        let model = NotesModel()
        let library = NotesLibraryModel()
        func enabled(_ d: NotesDestination) -> Set<NotesCommand> {
            library.destination = d
            return Set(NotesCommand.items(for: model, library: library, windowIsKey: true).filter(\.enabled).map(\.command))
        }
        #expect(enabled(.history) == [.showNotesList])
        let home = enabled(.home)
        #expect(home.isSuperset(of: [.newNote, .record, .findNotes, .showHistory]) && !home.contains(.showNotesList))
        #expect(home.isDisjoint(with: [.copyMarkdown, .export, .toggleInspector, .showMarkdown, .renameNote, .deleteNote, .restoreOrganize]))
        let editor = enabled(.editor)
        #expect(editor.contains(.toggleInspector) && editor.contains(.showNotesList) && editor.contains(.showHistory))
        // Never from another window.
        library.destination = .home
        #expect(NotesCommand.items(for: model, library: library, windowIsKey: false).allSatisfy { !$0.enabled })
    }

    @Test func recordOnHomeMeansANewNoteNotContinuingTheNoteThatIsNotShown() {
        let model = NotesModel()
        model.document = Snapshots.demoNotes()
        model.state = .stopped
        let library = NotesLibraryModel()
        library.destination = .home
        var toggled = 0, started = 0
        model.onRecordToggle = { toggled += 1 }
        library.onRecordNew = { started += 1 }
        let item = NotesCommand.items(for: model, library: library, windowIsKey: true).first { $0.command == .record }!
        #expect(item.title == NotesLibraryText.recordNote && item.enabled)
        model.perform(.record, library: library)
        #expect(toggled == 0 && started == 1)
        library.recordingID = UUID()
        #expect(NotesCommand.items(for: model, library: library, windowIsKey: true).first { $0.command == .record }!.title == NotesLibraryText.openRecording)
    }

    @Test func theMenuCommandsSwitchDestinations() {
        let model = NotesModel()
        let library = NotesLibraryModel()
        library.destination = .home
        model.perform(.showHistory, library: library)
        #expect(library.destination == .history)
        model.perform(.showNotesList, library: library)
        #expect(library.destination == .home)
    }

    // MARK: the session

    @Test func aCaptureFromHomeMovesTheWindowToTheEditorAndMicrophoneAccessDrivesTheBanner() async throws {
        let dir = libraryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = NotesHarness(library: NotesLibrary(store: NotesLibraryStore(directory: dir)))
        let w = h.session.window
        w.show(.home)
        #expect(w.readiness == nil)
        // Denied or restricted: the banner (and the fix) appear; not determined and granted do not.
        for (status, want) in [(2, NotesReadiness.microphoneOff), (1, .microphoneOff), (0, nil), (3, nil)] as [(Int, NotesReadiness?)] {
            h.edges.micStatus = status
            h.session.refreshReadiness()
            #expect(w.readiness == want, "status \(status)")
        }
        h.edges.micStatus = 2
        h.session.refreshReadiness()
        w.onFixReadiness(.microphoneOff)
        #expect(h.edges.settingsOpened == 1)
        // Allowed again: Record note starts the note through the same session path, and the window follows it.
        h.edges.micStatus = 3
        h.session.refreshReadiness()
        w.recordNote()
        await h.until("recording") { h.recorder.state.isCapturing }
        #expect(w.destination == .editor && w.recordingID == h.document.id)
        await h.stop()
    }

    @Test func newNoteFromHomeOpensTheEditor() {
        let dir = libraryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = NotesHarness(library: NotesLibrary(store: NotesLibraryStore(directory: dir)))
        h.session.window.show(.home)
        h.session.window.onNew()
        #expect(h.session.window.destination == .editor && h.model.composing)
    }

    // MARK: palette

    private func srgb(_ color: Color, dark: Bool) -> (Double, Double, Double) {
        var out = (0.0, 0.0, 0.0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = NSColor(color).usingColorSpace(.sRGB)!
            out = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        }
        return out
    }

    private func luminance(_ c: (Double, Double, Double)) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2)
    }

    private func contrast(_ a: Color, _ b: Color, dark: Bool) -> Double {
        let x = luminance(srgb(a, dark: dark)), y = luminance(srgb(b, dark: dark))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test func homeTextAndTheRecordButtonMeetContrastInBothAppearances() {
        for dark in [false, true] {
            #expect(contrast(HomePalette.ink, HomePalette.surface, dark: dark) >= 7)
            #expect(contrast(HomePalette.muted, HomePalette.surface, dark: dark) >= 4.5)
            #expect(contrast(HomePalette.muted, HomePalette.chrome, dark: dark) >= 4.5)
            #expect(contrast(HomePalette.onRecord, HomePalette.record, dark: dark) >= 4.5)
        }
        // Home is aliases over the design tokens: the card surface, and ink as the Record button's fill.
        let light = srgb(HomePalette.surface, dark: false), night = srgb(HomePalette.surface, dark: true)
        #expect(abs(light.0 - 0xFF / 255.0) < 0.003 && abs(night.1 - 0x16 / 255.0) < 0.003)
        let record = srgb(HomePalette.record, dark: false), recordDark = srgb(HomePalette.record, dark: true)
        #expect(record.0 < 0.003 && recordDark.0 > 0.997)
    }

    // MARK: layout

    private func render(_ view: some View, width: CGFloat, height: CGFloat, dark: Bool) async -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func populated() -> (NotesModel, NotesLibraryModel) {
        let model = NotesModel()
        model.libraryEnabled = true
        let library = NotesLibraryModel()
        library.now = { Snapshots.notesNow }
        library.calendar = Snapshots.notesCalendar
        library.notes = Snapshots.demoLibrary(current: nil)
        library.destination = .home
        return (model, library)
    }

    @Test func homeLaysOutAtTheSmallestAndTheRegularWindowSizeInBothAppearancesAndAtTwiceTheText() async {
        let (model, library) = populated()
        let sizes = [NotesViewMetrics.minimumSize, NotesViewMetrics.defaultSize]
        for size in sizes {
            for dark in [false, true] {
                let rep = await render(NotesHome(model: model, library: library), width: size.width, height: size.height, dark: dark)
                #expect(rep != nil, "\(size) dark=\(dark)")
                // The paper surface fills the window: the corner pixel is the surface colour, light or dark (the offscreen dark
                // render comes back about 0.03 lighter in an HDR-managed space, so this is a presence check, not a colour match;
                // the colours themselves are pinned by the palette test above).
                let corner = rep?.colorAt(x: 4, y: Int(size.height) - 4)?.usingColorSpace(.sRGB)
                let want = srgb(HomePalette.surface, dark: dark)
                #expect(corner.map { abs(Double($0.redComponent) - want.0) < 0.04 } == true,
                        "\(size) dark=\(dark) got \(String(describing: corner)) want \(want)")
            }
        }
        library.textSize.restore(2)
        #expect(await render(NotesHome(model: model, library: library).environment(\.chirpTextScale, 2), width: 760, height: 460, dark: false) != nil)
    }

    @Test func theFirstVisitAndNoResultsAndTheMicrophoneBannerLayOut() async {
        let (model, library) = populated()
        library.notes = []
        model.notesKey = "⌃⌥N"
        library.readiness = .microphoneOff
        #expect(await render(NotesHome(model: model, library: library), width: 760, height: 460, dark: true) != nil)
        library.notes = Snapshots.demoLibrary(current: nil)
        library.query = "zzz"
        library.results = []
        #expect(await render(NotesHome(model: model, library: library), width: 760, height: 460, dark: false) != nil)
    }
}
