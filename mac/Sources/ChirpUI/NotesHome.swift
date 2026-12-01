import AppKit
import ChirpCore
import SwiftUI

/// The colours of Home and its chrome (the "List first" design): a quiet paper surface, hairline rules, one record
/// colour. They belong to this screen only; the editor, the HUD and the recording overlays keep the Pond palette.
enum HomePalette {
    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Light and dark values; Increase Contrast turns muted text into full ink, as `NotesInk` does.
    private static func color(name: String, light: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil) -> Color {
        Color(nsColor: NSColor(name: name) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let contrast = match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
                || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            if contrast, let value = isDark ? contrastDark : contrastLight { return rgb(value) }
            return rgb(isDark ? dark : light)
        })
    }

    static let surface = color(name: "ChirpHomeSurface", light: 0xFDFDFB, dark: 0x191B1A)
    static let chrome = color(name: "ChirpHomeChrome", light: 0xF1F1EE, dark: 0x222522)
    static let rule = color(name: "ChirpHomeRule", light: 0xDEDFD9, dark: 0x3B403B)
    static let ink = color(name: "ChirpHomeInk", light: 0x252724, dark: 0xEEEFE8)
    static let muted = color(name: "ChirpHomeMuted", light: 0x60645E, dark: 0xB3B8AC, contrastLight: 0x252724, contrastDark: 0xEEEFE8)
    static let record = color(name: "ChirpHomeRecord", light: 0xAB440F, dark: 0xFFB180)
    static let onRecord = color(name: "ChirpHomeOnRecord", light: 0xFFF9F3, dark: 0x382014)
}

/// Home: Notes with one primary Record note button and a compact More menu above a flat list by day. A row opens the
/// note in the editor; the recording (or paused) note is pinned apart from the saved rows.
struct NotesHome: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel
    @Environment(\.undoManager) private var undoManager
    @Environment(\.chirpTextScale) private var textScale

    /// The list's measure: wide windows keep a comfortable column instead of stretching a one-line row across the screen.
    static let columnWidth: CGFloat = 760

    private var pending: NotesLibraryEntry? { library.pendingEntry(for: model) }
    private var recording: NotesLibraryEntry? { library.recordingEntry(for: model) }

    var body: some View {
        VStack(spacing: 0) {
            HomeHeader(model: model, library: library)
            if library.isSearching { HomeSearchBar(library: library) }
            if let readiness = library.readiness, !library.isSearching { ReadinessBanner(library: library, readiness: readiness) }
            content
        }
        .frame(maxWidth: Self.columnWidth)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(HomePalette.surface.ignoresSafeArea())
        .foregroundStyle(HomePalette.ink)
        .overlay(alignment: .bottom) { if let toast = library.toast { NotesToastView(library: library, toast: toast) } }
    }

    @ViewBuilder private var content: some View {
        if let results = library.results {
            if results.isEmpty {
                HomeMessage(symbol: "magnifyingglass", title: NotesLibraryText.noResults(library.query),
                            detail: "Search looks through titles, notes and transcripts.")
            } else {
                list { searchResults(results) }
            }
        } else if library.isEmpty, pending == nil {
            HomeEmpty(model: model, library: library)
        } else {
            list { dayList }
        }
    }

    private func list<Rows: View>(@ViewBuilder _ rows: () -> Rows) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { rows() }
                .scrollTargetLayout()
                .padding(.bottom, 24)
        }
        .scrollPosition(id: $library.homeScrollID, anchor: .top)
        .accessibilityLabel("Notes")
    }

    @ViewBuilder private var dayList: some View {
        if let recording {
            HomeSectionHeader(title: model.isPaused ? NotesStatus.paused : NotesLibraryText.recording)
            RecordingHomeRow(model: model, entry: recording) { library.openRecording() }
        }
        ForEach(library.dayGroups(pending: pending)) { group in
            HomeSectionHeader(title: group.title)
            ForEach(group.entries) { entry in
                HomeRow(entry: entry, library: library, model: model, timeText: NotesLibraryText.clock(entry.updatedAt, calendar: library.calendar),
                        highlight: nil, undoManager: undoManager)
                    .id(entry.id)
            }
        }
    }

    @ViewBuilder private func searchResults(_ results: [NotesSearchResult]) -> some View {
        HomeSectionHeader(title: NotesLibraryText.results(results.count))
        ForEach(results) { result in
            HomeRow(entry: result.entry, library: library, model: model,
                    timeText: NotesLibraryText.resultTime(result.entry.updatedAt, now: library.now(), calendar: library.calendar),
                    highlight: result, undoManager: undoManager)
                .id(result.entry.id)
        }
    }
}

// MARK: header

private struct HomeHeader: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel
    @Environment(\.chirpTextScale) private var textScale

    var body: some View {
        let layout = textScale > 1.3 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        layout {
            Text(NotesLibraryText.homeTitle)
                .pondFont(28, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            if textScale <= 1.3 { Spacer(minLength: 12) }
            HStack(spacing: 10) {
                RecordNoteButton(model: model, library: library)
                HomeMore(model: model, library: library)
            }
        }
        .padding(.top, 22)
        .padding(.bottom, 14)
    }
}

/// The one primary action: Record note, or the recording in progress.
private struct RecordNoteButton: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel

    var body: some View {
        let live = library.recordingID != nil
        Button {
            library.recordNote()
        } label: {
            Label {
                Text(live ? NotesLibraryText.openRecording : NotesLibraryText.recordNote)
            } icon: {
                Image(systemName: live ? "waveform" : "mic")
            }
            .labelStyle(.titleAndIcon)
            .pondFont(13, weight: .semibold)
        }
        .buttonStyle(HomeRecordStyle())
        .disabled(!live && !model.canToggle)
        .help(live ? "Go to the note that is recording" : "Start a new recorded note (⌘⇧R)")
        .accessibilityLabel(live ? "\(model.isPaused ? "Paused" : "Recording") \(model.displayTitle). Open recording" : NotesLibraryText.recordNote)
    }
}

private struct HomeRecordStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(HomePalette.onRecord)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(HomePalette.record.opacity(configuration.isPressed ? 0.82 : 1)))
            .opacity(enabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// More: search, New Note, Recently Deleted, and the setup actions that apply.
private struct HomeMore: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel

    var body: some View {
        Menu {
            Button(NotesLibraryText.searchNotes + "…") { library.revealSearch() }
            Button(NotesLibraryText.newNote) { library.onNew() }
            Button(NotesLibraryText.recentlyDeleted + (library.deleted.isEmpty ? "" : " (\(library.deleted.count))")) { library.openRecentlyDeleted() }
            Divider()
            if model.canManageModels { Button("Manage Local Models…") { model.onManageModels() } }
            if model.serverNotice != nil { Button("Server Settings…") { model.onServerSettings() } }
            Button("Notes Settings…") { library.onOpenSettings() }
        } label: {
            Label(NotesLibraryText.more, systemImage: "ellipsis")
                .labelStyle(.titleAndIcon)
                .pondFont(13, weight: .medium)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Search, new note, Recently Deleted and setup")
    }
}

// MARK: search

/// The inline search field: native, with a clear button, focus on request, Esc to leave.
private struct HomeSearchBar: View {
    @Bindable var library: NotesLibraryModel

    var body: some View {
        HomeSearchField(library: library)
            .frame(height: 28)
            .padding(.bottom, 10)
            .accessibilityLabel(NotesLibraryText.searchPrompt)
    }
}

private struct HomeSearchField: NSViewRepresentable {
    let library: NotesLibraryModel

    func makeCoordinator() -> Coordinator { Coordinator(library) }

    func makeNSView(context: Context) -> FocusingSearchField {
        let field = FocusingSearchField()
        field.placeholderString = NotesLibraryText.searchPrompt
        field.delegate = context.coordinator
        field.stringValue = library.query
        field.sendsSearchStringImmediately = true
        field.focusRequest = { [weak coordinator = context.coordinator] in coordinator?.library.searchFocusRequest ?? 0 }
        return field
    }

    func updateNSView(_ field: FocusingSearchField, context: Context) {
        context.coordinator.library = library
        if field.stringValue != library.query, field.currentEditor() == nil || library.query.isEmpty { field.stringValue = library.query }
        field.focusIfRequested()
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var library: NotesLibraryModel
        init(_ library: NotesLibraryModel) { self.library = library }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            library.query = field.stringValue
        }

        func searchFieldDidEndSearching(_ sender: NSSearchField) {
            library.query = ""
        }

        /// Esc: the text first, then the field.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if library.query.isEmpty { library.endSearch() } else { library.query = ""; control.stringValue = "" }
            return true
        }
    }
}

/// A search field that takes the keyboard once for each `searchFocusRequest`, as soon as it is in a window.
final class FocusingSearchField: NSSearchField {
    var focusRequest: () -> Int = { 0 }
    private var handled = -1

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusIfRequested()
    }

    func focusIfRequested() {
        let request = focusRequest()
        guard request != handled else { return }
        guard window != nil else { return }
        handled = request
        // The window may still be laying out (the field was just mounted): focus on the next turn of the run loop.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }
}

// MARK: readiness

private struct ReadinessBanner: View {
    let library: NotesLibraryModel
    let readiness: NotesReadiness
    @Environment(\.chirpTextScale) private var textScale

    var body: some View {
        let layout = textScale > 1.3 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        layout {
            Image(systemName: "mic.slash").foregroundStyle(HomePalette.record).accessibilityHidden(true)
            Text(readiness.message).pondFont(12.5).foregroundStyle(HomePalette.ink).fixedSize(horizontal: false, vertical: true)
            if textScale <= 1.3 { Spacer(minLength: 8) }
            Button(readiness.actionTitle) { library.onFixReadiness(readiness) }
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(HomePalette.chrome))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(HomePalette.rule, lineWidth: 1))
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
    }
}

// MARK: rows

private struct HomeSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .textCase(.uppercase)
            .pondFont(11, weight: .semibold)
            .kerning(1)
            .foregroundStyle(HomePalette.muted)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A saved note: semibold title, one muted line of its text, the time at the trailing edge.
private struct HomeRow: View {
    let entry: NotesLibraryEntry
    let library: NotesLibraryModel
    let model: NotesModel
    let timeText: String
    let highlight: NotesSearchResult?
    let undoManager: UndoManager?
    @Environment(\.chirpTextScale) private var textScale

    private var preview: Text? {
        if let highlight, !highlight.matches.isEmpty { return Text(Self.highlighted(highlight)) }
        let plain = NotesLibraryText.plain(entry.snippet)
        return plain.isEmpty ? nil : Text(plain)
    }

    var body: some View {
        Button {
            library.openNote(entry.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                let layout = textScale > 1.3 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                layout {
                    Text(entry.title)
                        .pondFont(14, weight: .semibold)
                        .foregroundStyle(HomePalette.ink)
                        .lineLimit(1)
                    if textScale <= 1.3 { Spacer(minLength: 8) }
                    Text(timeText)
                        .pondFont(12, digits: true)
                        .foregroundStyle(HomePalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                }
                if let preview {
                    preview
                        .pondFont(13)
                        .foregroundStyle(HomePalette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeRowStyle())
        .overlay(alignment: .bottom) { Rectangle().fill(HomePalette.rule).frame(height: 1) }
        .contextMenu { menu }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the note")
    }

    @ViewBuilder private var menu: some View {
        Button("Open") { library.openNote(entry.id) }
        Divider()
        Button("Delete", role: .destructive) { trash() }.disabled(!library.canTrash(entry.id))
    }

    /// The toast's Undo and ⌘Z, as in the sidebar.
    private func trash() {
        guard library.canTrash(entry.id) else { NSSound.beep(); return }
        let id = entry.id
        library.onTrash(id)
        undoManager?.registerUndo(withTarget: library) { $0.onRestore(id); $0.toast = nil }
        undoManager?.setActionName("Delete Note")
    }

    /// The preview with every match tinted in the record colour.
    static func highlighted(_ result: NotesSearchResult) -> AttributedString {
        // Newlines become spaces one for one, so the UTF-16 match ranges still line up.
        let text = result.snippet.replacingOccurrences(of: "\n", with: " ")
        var out = AttributedString(text)
        let ns = text as NSString
        for match in result.matches where NSMaxRange(match) <= ns.length {
            guard let range = Range(match, in: text), let lower = AttributedString.Index(range.lowerBound, within: out),
                  let upper = AttributedString.Index(range.upperBound, within: out) else { continue }
            out[lower..<upper].foregroundColor = HomePalette.ink
            out[lower..<upper].backgroundColor = HomePalette.record.opacity(0.22)
            out[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return out
    }
}

private struct HomeRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? HomePalette.chrome : .clear)
    }
}

/// The pinned recording (or paused) note: a mic mark, its live timer and what it holds so far.
private struct RecordingHomeRow: View {
    @Bindable var model: NotesModel
    let entry: NotesLibraryEntry
    let open: () -> Void
    @Environment(\.chirpTextScale) private var textScale

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 3) {
                let layout = textScale > 1.3 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                layout {
                    HStack(spacing: 7) {
                        Image(systemName: model.isPaused ? "pause.fill" : "circle.fill")
                            .imageScale(.small)
                            .foregroundStyle(HomePalette.record)
                            .accessibilityHidden(true)
                        Text(entry.title).pondFont(14, weight: .semibold).foregroundStyle(HomePalette.ink).lineLimit(1)
                    }
                    if textScale <= 1.3 { Spacer(minLength: 8) }
                    Text(model.elapsedText)
                        .pondFont(12, weight: .semibold, digits: true)
                        .foregroundStyle(model.isPaused ? HomePalette.muted : HomePalette.record)
                }
                let preview = NotesLibraryText.plain(entry.snippet)
                Text(preview.isEmpty ? (model.isPaused ? NotesStatus.paused : NotesStatus.listening) : preview)
                    .pondFont(13).foregroundStyle(HomePalette.muted).lineLimit(1).truncationMode(.tail)
            }
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeRowStyle())
        .overlay(alignment: .bottom) { Rectangle().fill(HomePalette.rule).frame(height: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.isPaused ? "Paused" : "Recording"): \(entry.title), \(model.elapsedText)")
        .accessibilityHint("Opens the recording")
    }
}

// MARK: empty and no results

private struct HomeMessage: View {
    let symbol: String
    let title: String
    let detail: String?

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).pondFont(24, weight: .light).foregroundStyle(HomePalette.muted).accessibilityHidden(true)
            Text(title).pondFont(14, weight: .semibold).foregroundStyle(HomePalette.ink).multilineTextAlignment(.center)
            if let detail { Text(detail).pondFont(12.5).foregroundStyle(HomePalette.muted).multilineTextAlignment(.center) }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// First visit: what a note is, the same primary button above, and the shortcut that starts one from anywhere.
private struct HomeEmpty: View {
    let model: NotesModel
    let library: NotesLibraryModel
    @Environment(\.chirpTextScale) private var textScale

    var body: some View {
        VStack(spacing: 10) {
            Text(NotesLibraryText.emptyTitle)
                .pondFont(20, weight: .semibold)
                .foregroundStyle(HomePalette.ink)
                .multilineTextAlignment(.center)
            Text(NotesLibraryText.homeEmptyBody + " " + NotesLibraryText.emptyPrivacy)
                .pondFont(13)
                .foregroundStyle(HomePalette.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if !model.notesKey.isEmpty {
                let hint = textScale > 1.3 ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
                hint {
                    HStack(spacing: 6) { ForEach(KeycapRow.keys(model.notesKey), id: \.self) { NotesKeycap(key: $0) } }
                    Text("starts a note from any app").pondFont(12).foregroundStyle(HomePalette.muted)
                }
                .padding(.top, 6)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}
