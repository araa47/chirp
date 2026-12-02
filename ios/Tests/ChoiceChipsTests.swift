import SwiftUI
import Testing
@testable import ChirpIOS

/// `ChoiceChips` is a segmented control when the options fit and wrapping chips when they do not. Both layouts are
/// built from the same `ChoiceChipItem`s, so what VoiceOver and the UI tests see (one selected option, the same labels
/// and traits) cannot differ between them.
@Suite struct ChoiceChipsTests {
    private let options = ["Off", "On Send, Go or Done", "Always"]

    @Test func exactlyOneOptionIsSelected() {
        for choice in options {
            let items = ChoiceChipItem.items(options, selection: choice) { $0 }
            #expect(items.filter(\.selected).map(\.option) == [choice])
            #expect(items.map(\.label) == options)
        }
    }

    @Test func aSelectionOutsideTheOptionsSelectsNothing() {
        let items = ChoiceChipItem.items(options, selection: "Sometimes") { $0 }
        #expect(items.allSatisfy { !$0.selected })
    }

    @Test func theSelectedItemCarriesTheSelectedTraitInBothLayouts() {
        let items = ChoiceChipItem.items([1, 2, 3], selection: 2) { "\($0)" }
        #expect(items.map { $0.traits.contains(.isSelected) } == [false, true, false])
    }
}
