import CalCoCore
import SwiftUI

/// The serving sizes of a food, shared by the food editor and the one-off form that keeps its food.
struct ServingsEditor: View {
    let rows: [FoodEditorRowView]
    let isDisabled: Bool
    var addIdentifier: String?
    let send: (FoodEditorEvent) -> Void

    var body: some View {
        Section {
            ForEach(Array(rows.enumerated()), id: \.offset) { offset, row in
                let index = UInt32(offset)
                HStack(spacing: Spacing.s) {
                    TextField(String(localized: "library.editor.serving.unit"), text: Binding(
                        get: { row.key },
                        set: { send(.servingUnit(index: index, unit: $0)) },
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    AmountField(
                        label: String(localized: "library.editor.serving.grams"),
                        value: row.amount,
                    ) { send(.servingGrams(index: index, grams: $0)) }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        send(.removeServing(index))
                    } label: {
                        Label(String(localized: "library.editor.serving.remove"), systemImage: "trash")
                    }
                }
                .accessibilityAction(named: Text(String(localized: "library.editor.serving.remove"))) {
                    send(.removeServing(index))
                }
            }
            Button(String(localized: "library.editor.serving.add")) {
                send(.addServing)
            }
            .accessibilityIdentifier(ifPresent: addIdentifier)
        } header: {
            Text(String(localized: "library.editor.servings"))
        }
        .disabled(isDisabled)
    }
}

/// Categories as one comma-separated field. The core keeps a list, so the text stays here.
struct CategoriesField: View {
    let categories: [String]
    let send: (FoodEditorEvent) -> Void
    @State private var text: String?

    var body: some View {
        TextField(String(localized: "library.editor.categories"), text: Binding(
            get: { text ?? categories.joined(separator: ", ") },
            set: { newText in
                guard newText != text ?? categories.joined(separator: ", ") else { return }
                text = newText
                send(.categories(newText))
            },
        ))
    }
}
