import SwiftUI

/// A button that a primitive renders on the caller's behalf.
struct UiAction {
    enum Prominence {
        case prominent
        case bordered
        case borderless
        case plain
    }

    let title: String
    let identifier: String?
    let prominence: Prominence
    let isDisabled: Bool
    let perform: @MainActor () -> Void

    init(
        _ title: String,
        identifier: String? = nil,
        prominence: Prominence = .bordered,
        isDisabled: Bool = false,
        perform: @escaping @MainActor () -> Void,
    ) {
        self.title = title
        self.identifier = identifier
        self.prominence = prominence
        self.isDisabled = isDisabled
        self.perform = perform
    }
}

struct UiActionButton: View {
    let action: UiAction

    var body: some View {
        styled(Button(action.title) { action.perform() })
            .disabled(action.isDisabled)
            .accessibilityIdentifier(ifPresent: action.identifier)
    }

    @ViewBuilder
    private func styled(_ button: Button<Text>) -> some View {
        switch action.prominence {
        case .prominent: button.buttonStyle(.borderedProminent)
        case .bordered: button.buttonStyle(.bordered)
        case .borderless: button.buttonStyle(.borderless)
        case .plain: button.buttonStyle(.plain)
        }
    }
}

extension View {
    /// Applies an accessibility identifier only when one is given.
    @ViewBuilder
    func accessibilityIdentifier(ifPresent identifier: String?) -> some View {
        if let identifier {
            accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}
