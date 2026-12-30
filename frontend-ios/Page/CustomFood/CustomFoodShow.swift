import CalCoCore
import SwiftUI

struct CustomFoodShow: View {
    let view: CustomFoodView
    let page: PageContext
    let send: @MainActor (CustomFoodEvent) -> Void

    var body: some View {
        Form {
            LoadedSections(
                status: view.status,
                identifier: "library.detail",
                loading: String(localized: "library.detail.loading"),
            ) {
                loadedContent
                    .listRowBackground(FamilyPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .navigationTitle(view.name.isEmpty ? String(localized: "library.detail.title") : view.name)
        // In a pane the only thing behind a lone detail is the empty state.
        .navigationBarBackButtonHidden(view.deleting || page.presentation == .pane)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if view.status == .ready {
                    Button(String(localized: "library.detail.edit")) { send(.edit) }
                        .disabled(view.deleting)
                        .accessibilityIdentifier("library.detail.edit")
                }
            }
        }
        .alert(
            String(localized: "library.detail.delete.confirmTitle"),
            isPresented: Binding(get: { view.confirmingDelete }, set: {
                if !$0 {
                    send(.cancelDelete)
                }
            }),
        ) {
            Button(String(localized: "library.detail.delete.confirmAction"), role: .destructive) {
                send(.confirmDelete)
            }
            .accessibilityIdentifier("library.detail.delete.confirm.action")
            Button(String(localized: "diary.common.cancel"), role: .cancel) { send(.cancelDelete) }
                .accessibilityIdentifier("library.detail.delete.confirm.cancel")
        } message: {
            Text(String(localized: "library.detail.delete.confirmMessage"))
        }
        .accessibilityIdentifier("library.detail")
    }

    @ViewBuilder
    private var loadedContent: some View {
        if let brand = view.brand {
            Section {
                LabeledContent(String(localized: "library.adHoc.brand"), value: brand)
            }
        }
        if let url = view.sourceUrl.flatMap(URL.init), let host = view.sourceLabel {
            Section {
                Link(destination: url) {
                    LabeledContent(String(localized: "library.detail.foundOnline")) {
                        Text(verbatim: host)
                    }
                }
                .accessibilityIdentifier("library.detail.foundOnline")
            }
        }
        if let categories = view.categories {
            Section {
                Text(categories)
            } header: {
                Text(String(localized: "library.editor.categories"))
            }
        }
        if let nutrition = view.nutrition, !nutrition.rows.isEmpty {
            Section {
                MacroBreakdown(nutrition: nutrition)
                    .accessibilityIdentifier("library.detail.macros")
                NutritionTable(rows: nutrition.rows, accessibilityScope: "library.detail.nutrients")
            } header: {
                Text(String(localized: "library.editor.nutrients"))
            }
        }
        if let portion = view.defaultPortion {
            Section {
                LabeledContent {
                    Text(portion)
                        .numeral(.body)
                } label: {
                    Text(String(localized: "library.detail.defaultPortion"))
                }
            }
        }
        ServingSizes(servings: view.servingSizes, identifier: "library.detail.servings")
        if !view.units.isEmpty {
            Section {
                ForEach(view.units, id: \.code) { unit in
                    LabeledContent(unit.name, value: unit.code)
                }
            } header: {
                Text(String(localized: "library.editor.unit"))
            }
            .accessibilityIdentifier("library.detail.units")
        }
        Section {
            Button(String(localized: "library.detail.delete"), role: .destructive) { send(.delete) }
                .disabled(view.deleting || view.confirmingDelete)
                .accessibilityIdentifier("library.detail.delete")
            if let error = view.error {
                Notice(message: error, tone: .error, font: .body, messageIdentifier: "library.detail.delete.error")
            }
        }
    }
}
