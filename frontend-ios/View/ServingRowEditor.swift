import SwiftUI

/// Serving row fields and remove actions shared by the custom-food editor and
/// the ad-hoc "Save to My Foods" form. Identifiers and remove semantics stay
/// identical across both editors.
struct ServingRowEditor: View {
    let row: ServingEditorRow
    let isEditable: Bool
    @FocusState.Binding private var focusedServingID: String?
    let onUnitChange: (String) -> Void
    let onGramsChange: (String) -> Void
    let onRemove: () -> Void

    init(
        row: ServingEditorRow,
        isEditable: Bool,
        focusedServingID: FocusState<String?>.Binding,
        onUnitChange: @escaping (String) -> Void,
        onGramsChange: @escaping (String) -> Void,
        onRemove: @escaping () -> Void,
    ) {
        self.row = row
        self.isEditable = isEditable
        _focusedServingID = focusedServingID
        self.onUnitChange = onUnitChange
        self.onGramsChange = onGramsChange
        self.onRemove = onRemove
    }

    var body: some View {
        let content = HStack(spacing: Spacing.s) {
            TextField(String(localized: "library.editor.serving.unit"), text: Binding(
                get: { row.unit },
                set: { onUnitChange($0) },
            ))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            TextField(String(localized: "library.editor.serving.grams"), text: Binding(
                get: {
                    FocusAwareAmountText.display(
                        row.gramsPerUnit,
                        isFocused: focusedServingID == row.id,
                    )
                },
                set: {
                    if FocusAwareAmountText.shouldStore(
                        incoming: $0, current: row.gramsPerUnit,
                        isFocused: focusedServingID == row.id,
                    ) {
                        onGramsChange($0)
                    }
                },
            ))
            .focused($focusedServingID, equals: row.id)
            .keyboardType(.decimalPad)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isEditable {
                Button(role: .destructive, action: onRemove) {
                    Label(
                        String(localized: "library.editor.serving.remove"),
                        systemImage: "trash",
                    )
                }
            }
        }

        if isEditable {
            content.accessibilityAction(
                named: Text(String(localized: "library.editor.serving.remove")),
                onRemove,
            )
        } else {
            content
        }
    }
}
