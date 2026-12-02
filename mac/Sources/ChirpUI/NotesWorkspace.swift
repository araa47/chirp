import ChirpCore
import SwiftUI

/// The Notes window's content: Home (the default), a note in the editor, or Dictation History, one at a time in the same
/// window. `library.destination` says which; Notes and History switch with one click from the toolbar, and the editor
/// has a visible way back to Home.
public struct NotesWorkspaceView: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel
    let history: HistoryModel
    let historyTextSize: ChirpTextSize

    public init(model: NotesModel, library: NotesLibraryModel, history: HistoryModel = HistoryModel(),
                historyTextSize: ChirpTextSize = ChirpTextSize()) {
        self.model = model
        self.library = library
        self.history = history
        self.historyTextSize = historyTextSize
    }

    public var body: some View {
        switch library.destination {
        case .home:
            NotesHomeScreen(model: model, library: library)
        case .editor:
            NotesView(model: model, library: library)
        case .history:
            HistoryView(model: history, textSize: historyTextSize)
                .toolbar { NotesDestinationSwitcher(library: library) }
        }
    }
}

/// Home as a window screen: the list under a unified toolbar with the Notes | History switch.
struct NotesHomeScreen: View {
    @Bindable var model: NotesModel
    @Bindable var library: NotesLibraryModel

    var body: some View {
        NotesHome(model: model, library: library)
            .toolbar { NotesDestinationSwitcher(library: library) }
            .navigationTitle("Chirp Notes")
            .frame(minWidth: NotesViewMetrics.minimumSize.width, minHeight: NotesViewMetrics.minimumSize.height)
            .onGeometryChange(for: CGSize.self, of: \.size) { library.windowResized($0) }
            .tint(Color.chirp.nativeAccent)
            .environment(\.chirpTextScale, library.textSize.factor)
    }
}

/// Notes | History in the title bar: one click either way, outside every menu.
struct NotesDestinationSwitcher: ToolbarContent {
    @Bindable var library: NotesLibraryModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Show", selection: Binding(get: { library.destination == .history ? NotesDestination.history : .home },
                                              set: { library.show($0) })) {
                Text(NotesLibraryText.homeTitle).tag(NotesDestination.home)
                Text("History").tag(NotesDestination.history)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Switch between your notes and Dictation History")
            .accessibilityLabel("Notes or Dictation History")
        }
    }
}
