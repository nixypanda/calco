import SwiftUI
import UIKit

public enum LibrarySegment: String, CaseIterable, Equatable, Sendable {
    case foods
    case meals
}

/// A UIKit control, because in a navigation bar SwiftUI's segmented picker is
/// taller than the buttons beside it and ignores any height it is given.
struct LibrarySegmentPicker: UIViewRepresentable {
    @Binding var selection: LibrarySegment

    private static let height: CGFloat = 44

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: LibrarySegment.allCases.map(\.title))
        control.accessibilityIdentifier = "library.segment"
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegmentIndex = LibrarySegment.allCases.firstIndex(of: selection) ?? 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func sizeThatFits(_: ProposedViewSize, uiView _: UISegmentedControl, context: Context) -> CGSize? {
        // The sidebar's toolbar slot is shared with the Add and sidebar buttons.
        CGSize(width: context.environment.paneLayout == .stack ? 240 : 190, height: Self.height)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<LibrarySegment>

        init(selection: Binding<LibrarySegment>) {
            self.selection = selection
        }

        @objc func changed(_ control: UISegmentedControl) {
            selection.wrappedValue = LibrarySegment.allCases[control.selectedSegmentIndex]
        }
    }
}

private extension LibrarySegment {
    var title: String {
        switch self {
        case .foods: String(localized: "library.hub.foods")
        case .meals: String(localized: "meals.title")
        }
    }
}
