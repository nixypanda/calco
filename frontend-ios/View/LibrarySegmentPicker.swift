import SwiftUI

public enum LibrarySegment: String, CaseIterable, Equatable, Sendable {
    case foods
    case meals
}

struct LibrarySegmentPicker: View {
    @Binding var selection: LibrarySegment

    var body: some View {
        Picker(String(localized: "library.title"), selection: $selection) {
            Text(String(localized: "library.hub.foods")).tag(LibrarySegment.foods)
            Text(String(localized: "meals.title")).tag(LibrarySegment.meals)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("library.segment")
        .padding(.top, 8)
    }
}
