import CalCoCore
import SwiftUI

struct FoodEditor: View {
    let view: FoodEditorView
    let title: String
    let page: PageContext
    let send: @MainActor (FoodEditorEvent) -> Void

    var body: some View {
        Form {
            LoadedSections(
                status: view.status,
                identifier: "library.editor",
                loading: String(localized: "library.editor.loading"),
            ) {
                editorContent
                    .disabled(view.busy || view.conflict)
                    .listRowBackground(FamilyPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .leavable(
            page,
            identifier: page.presentation.usesCancel ? "library.editor.cancel" : "library.editor.back",
            isBusy: view.busy,
        )
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { send(.submit) } label: {
                    SaveButtonLabel(title: String(localized: "library.editor.save"), isBusy: view.busy)
                }
                .disabled(view.status != .ready || view.busy || view.conflict)
                .accessibilityIdentifier("library.editor.save")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "library.common.done")) {
                    UIApplication.shared.hideKeyboard()
                }
                .accessibilityIdentifier("library.editor.keyboard.done")
            }
        }
        .accessibilityIdentifier("library.editor")
        // Outside the identifier above, which would replace the ones on its buttons.
        .safeAreaInset(edge: .bottom) { saveProblemBar }
    }

    @ViewBuilder
    private var editorContent: some View {
        Section {
            TextField(String(localized: "library.editor.name"), text: Binding(
                get: { view.name },
                set: { send(.name($0)) },
            ))
            .accessibilityIdentifier("library.editor.name")
            TextField(String(localized: "library.editor.brand"), text: Binding(
                get: { view.brand },
                set: { send(.brand($0)) },
            ))
            CategoriesField(categories: view.categories, send: send)
        }

        Section {
            Picker(String(localized: "library.editor.unit"), selection: Binding(
                get: { view.defaultUnit },
                set: { send(.defaultUnit($0)) },
            )) {
                ForEach(view.defaultUnits, id: \.code) { unit in
                    Text(unit.label).tag(unit.code)
                }
            }
            .accessibilityIdentifier("library.editor.unit")
            if !view.defaultUnit.isEmpty {
                AmountField(
                    label: String(localized: "library.editor.quantity"),
                    value: view.defaultQuantity,
                ) { send(.defaultQuantity($0)) }
                    .accessibilityIdentifier("library.editor.quantity")
            }
        }

        ServingsEditor(rows: view.servings, isDisabled: false, send: send)

        NutrientEditor(
            title: String(localized: "library.editor.nutrients"),
            rows: view.nutrients,
            choices: view.nutrientChoices,
            isDisabled: view.busy || view.conflict,
            send: send,
        )
    }

    @ViewBuilder
    private var saveProblemBar: some View {
        if view.conflict {
            PinnedActionBar {
                EditConflictNotice(identifierPrefix: "library.editor") { send(.reload) }
            }
        } else if let error = view.error {
            PinnedActionBar {
                Notice(message: error, tone: .error, font: .body, messageIdentifier: "library.editor.error")
            }
        }
    }
}
