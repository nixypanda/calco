import SwiftUI

public enum LibrarySegment: String, CaseIterable, Equatable, Sendable {
    case foods
    case meals
}

struct LibrarySegmentPicker: View {
    @Binding var selection: LibrarySegment
    @Environment(\.paneLayout) private var paneLayout

    var body: some View {
        Picker(String(localized: "library.title"), selection: $selection) {
            Text(String(localized: "library.hub.foods")).tag(LibrarySegment.foods)
            Text(String(localized: "meals.title")).tag(LibrarySegment.meals)
        }
        .pickerStyle(.segmented)
        // Roomy segments in the full-width bar; the sidebar's toolbar slot is
        // shared with the Add and sidebar buttons, so it gets what fits.
        .frame(minWidth: paneLayout == .stack ? 240 : 190, maxWidth: paneLayout == .stack ? 320 : 190)
        .accessibilityIdentifier("library.segment")
        .padding(.top, Spacing.s)
    }
}
