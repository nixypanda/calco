import ComposableArchitecture
import SwiftUI

public struct LibraryFeatureView: View {
    @Bindable public var store: StoreOf<LibraryFeature>

    private var searchFieldPlacement: SearchFieldPlacement {
#if os(iOS)
        .navigationBarDrawer(displayMode: .always)
#else
        .automatic
#endif
    }

    public var body: some View {
        List {
            if let error = store.refreshError {
                Section {
                    Text(error).foregroundStyle(.orange)
                }
            }
            if store.isLoading && store.foods.isEmpty {
                HStack {
                    ProgressView()
                    Text(String(localized: "library.loading"))
                }
                .accessibilityIdentifier("library.loading")
            } else if case let .failed(message) = store.phase, store.foods.isEmpty {
                Section {
                    Text(message).foregroundStyle(.red)
                    Button(String(localized: "foodDetail.retry")) { store.send(.load) }
                        .accessibilityIdentifier("foodDetail.retry")
                }
            } else if store.foods.isEmpty {
                Text(String(localized: "library.empty"))
                    .accessibilityIdentifier("library.empty")
            } else if store.filteredFoods.isEmpty {
                Text(String(localized: "library.search.empty"))
                    .accessibilityIdentifier("library.search.empty")
            } else {
                ForEach(store.filteredFoods) { food in
                    Button {
                        store.send(.openDetail(id: food.id))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(food.name)
                            if let brand = food.brand, !brand.isEmpty {
                                Text(brand).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("library.row.\(food.id)")
                }
            }
        }
        .searchable(
            text: Binding(
                get: { store.searchText },
                set: { store.send(.searchChanged($0)) }
            ),
            placement: searchFieldPlacement,
            prompt: Text(String(localized: "library.search.placeholder"))
        )
        .navigationTitle(String(localized: "library.title"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(String(localized: "library.add.custom")) {
                        store.send(.openCustomFoodEditor)
                    }
                    .accessibilityIdentifier("library.add.custom")
                    Button(String(localized: "library.createWithAI")) {
                        store.send(.openCreation(
                            entry: .assistant(purpose: .customFood, barcode: nil)
                        ))
                    }
                    .accessibilityIdentifier("library.createWithAI")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "library.add"))
                .accessibilityIdentifier("library.add")
            }
        }
        .refreshable { store.send(.refresh) }
        .onAppear { store.send(.load) }
        .navigationDestination(
            isPresented: Binding(
                get: { store.detail != nil },
                set: { if !$0 { store.send(.detailDismissed) } }
            )
        ) {
            IfLetStore(store.scope(state: \.detail, action: \.detail)) { detailStore in
                CustomFoodDetailFeatureView(store: detailStore)
            }
        }
    }
}

public struct CustomFoodDetailFeatureView: View {
    @Bindable public var store: StoreOf<CustomFoodDetailFeature>

    public var body: some View {
        Form {
            switch store.phase {
            case .loading:
                HStack {
                    ProgressView()
                    Text(String(localized: "library.detail.loading"))
                }
            case .removed:
                Text(String(localized: "library.detail.removed"))
            case let .failed(message):
                Text(message).foregroundStyle(.red)
                Button(String(localized: "foodDetail.retry")) { store.send(.load) }
            case let .loaded(food):
                loadedContent(food)
            }
        }
        .navigationTitle(store.food?.name ?? String(localized: "library.detail.title"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if store.food != nil {
                    Button(String(localized: "library.detail.edit")) {
                        store.send(.delegate(.edit(
                            id: store.foodID, generation: store.sessionGeneration
                        )))
                    }
                    .accessibilityIdentifier("library.detail.edit")
                }
            }
        }
        .alert(
            String(localized: "library.detail.delete.confirmTitle"),
            isPresented: Binding(
                get: { store.isConfirmingDelete },
                set: { if !$0 { store.send(.cancelDelete) } }
            )
        ) {
            Button(String(localized: "library.detail.delete.confirmAction"), role: .destructive) {
                store.send(.confirmDelete)
            }
            .accessibilityIdentifier("library.detail.delete.confirm.action")
            Button(String(localized: "diary.common.cancel"), role: .cancel) {
                store.send(.cancelDelete)
            }
            .accessibilityIdentifier("library.detail.delete.confirm.cancel")
        } message: {
            Text(String(localized: "library.detail.delete.confirmMessage"))
        }
        .accessibilityIdentifier("library.detail.delete.confirm")
        .onAppear { store.send(.load) }
        .accessibilityIdentifier("library.detail")
    }

    /// The title already carries the name; every section below shows only data
    /// actually present in the loaded DTO. Missing values are omitted and
    /// unparseable values render as "—" rather than a fabricated zero.
    @ViewBuilder
    private func loadedContent(_ food: CustomFood) -> some View {
        if let brand = food.brand, !brand.isEmpty {
            Section {
                LabeledContent(String(localized: "library.adHoc.brand"), value: brand)
            }
        }
        if !food.categories.isEmpty {
            Section {
                Text(food.categories.joined(separator: ", "))
            } header: {
                Text(String(localized: "library.editor.categories"))
            }
        }
        if !food.nutrients.isEmpty {
            Section {
                NutritionTable(rows: food.nutrients.map { nutrient in
                    NutritionTableRow(
                        id: nutrient.code,
                        name: logNutritionLabel(for: nutrient.code),
                        amount: DisplayNumberFormat.decimal(nutrient.amountPer100g),
                        unit: nutrient.unit
                    )
                })
            } header: {
                Text(String(localized: "library.editor.nutrients"))
            }
            .accessibilityIdentifier("library.detail.nutrients")
        }
        if let quantity = food.defaultQuantity, let unit = food.defaultUnit,
           !quantity.isEmpty, !unit.isEmpty {
            Section {
                LabeledContent(
                    String(localized: "library.detail.defaultPortion"),
                    value: "\(quantity) \(unit)"
                )
            }
        }
        if !food.servings.isEmpty {
            Section {
                ForEach(food.servings) { serving in
                    LabeledContent(
                        serving.unit,
                        value: String(
                            format: String(localized: "library.detail.gramsPerServing"),
                            DisplayNumberFormat.decimal(serving.gramsPerUnit)
                        )
                    )
                }
            } header: {
                Text(String(localized: "library.detail.servings"))
            }
            .accessibilityIdentifier("library.detail.servings")
        }
        if !food.allowedUnits.isEmpty {
            Section {
                ForEach(food.allowedUnits) { unit in
                    LabeledContent(unit.name, value: unit.code)
                }
            } header: {
                Text(String(localized: "library.editor.unit"))
            }
            .accessibilityIdentifier("library.detail.units")
        }
        Section {
            Button(String(localized: "library.detail.delete"), role: .destructive) {
                store.send(.delete)
            }
            .disabled(store.isDeleting || store.isConfirmingDelete)
            .accessibilityIdentifier("library.detail.delete")
            if let error = store.deleteErrorMessage {
                Text(error).foregroundStyle(.red)
                    .accessibilityIdentifier("library.detail.delete.error")
                Button(String(localized: "diary.common.dismiss")) {
                    store.send(.clearDeleteError)
                }
            }
        } header: {
            Text(String(localized: "library.detail.delete"))
        } footer: {
            Text(String(localized: "library.detail.delete.footnote"))
        }
    }
}
