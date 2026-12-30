import CalCoCore
import SwiftUI

struct MealForm: View {
    let view: MealEditorView
    let title: String
    let page: PageContext
    let send: @MainActor (MealEditorEvent) -> Void

    @State private var selectingIngredient: UInt32?

    var body: some View {
        Group {
            switch view.status {
            case .loading:
                ContentState(kind: .loading(message: String(localized: "meals.editor.loading")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(problem):
                ScrollView {
                    LoadFailure(problem: problem, retryIdentifier: "meals.editor.retry")
                        .frame(maxWidth: 480)
                        .padding()
                        .frame(maxWidth: .infinity, minHeight: 320)
                }
                .accessibilityIdentifier("meals.editor.error")
            case .ready:
                form
                    .scrollDismissesKeyboard(.interactively)
                    .safeAreaInset(edge: .bottom) { errorBar }
            }
        }
        .background(FamilyPalette.paper)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "meals.editor.back", isBusy: view.busy)
        .navigationDestination(item: $selectingIngredient) { key in
            if let row = view.rows.first(where: { $0.key == key }) {
                ingredientPicker(row)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "library.common.done")) {
                    UIApplication.shared.hideKeyboard()
                }
                .accessibilityIdentifier("meals.editor.keyboard.done")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    UIApplication.shared.hideKeyboard()
                    send(.submit)
                } label: {
                    SaveButtonLabel(title: String(localized: "meals.editor.save"), isBusy: view.busy)
                }
                .disabled(view.status != .ready || view.busy || view.conflict)
                .accessibilityIdentifier("meals.editor.save")
            }
        }
    }

    private var form: some View {
        Form {
            Group {
                basicSection
                recipeTotalSection
                componentsSection
                if let nutrition = view.nutrition {
                    Section {
                        MacroBreakdown(nutrition: nutrition)
                            .accessibilityIdentifier("meals.editor.macros")
                    } header: {
                        Text(String(localized: "meals.editor.nutrition"))
                    }
                }
            }
            .listRowBackground(FamilyPalette.card)
        }
        .scrollContentBackground(.hidden)
        .disabled(view.busy)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private var basicSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                caption(String(localized: "meals.editor.name"))
                TextField(
                    String(localized: "meals.editor.name"),
                    text: Binding(get: { view.name }, set: { send(.name($0)) }),
                )
                .labelsHidden()
                .accessibilityLabel(String(localized: "meals.editor.name"))
                .accessibilityIdentifier("meals.editor.name")
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                caption(String(localized: "meals.editor.notes"))
                TextField(
                    String(localized: "meals.editor.notes.placeholder"),
                    text: Binding(get: { view.notes }, set: { send(.notes($0)) }),
                    axis: .vertical,
                )
                .lineLimit(2 ... 5)
                .labelsHidden()
                .accessibilityLabel(String(localized: "meals.editor.notes"))
                .accessibilityIdentifier("meals.editor.notes")
            }
        } header: {
            Text(String(localized: "meals.editor.basic"))
        }
    }

    private func amountField(_ label: String, _ value: String, change: @escaping (String) -> Void) -> some View {
        AmountField(label: label, value: value, change: change)
            // iPad's numeric popover blocks the keyboard's Done button.
            .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .decimalPad)
            .labelsHidden()
            .accessibilityLabel(label)
    }

    private var recipeTotalSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                caption(String(localized: "foodDetail.amount"))
                amountField(String(localized: "meals.editor.total.amount"), view.totalAmount) { send(.totalAmount($0)) }
                    .accessibilityIdentifier("meals.editor.total.amount")
            }
            Picker(
                String(localized: "meals.editor.unit"),
                selection: Binding(get: { view.totalUnit }, set: { send(.totalUnit($0)) }),
            ) {
                ForEach(view.totalUnits, id: \.code) { unit in
                    Text(unit.name).tag(unit.code)
                }
            }
            .pickerStyle(.menu)
            .accessibilityLabel(String(localized: "meals.editor.total.unit"))
            .accessibilityIdentifier("meals.editor.total.unit")
        } header: {
            Text(String(localized: "meals.editor.total"))
        } footer: {
            if let error = view.totalError {
                Text(error)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("meals.editor.total.helper")
            }
        }
    }

    private var componentsSection: some View {
        Section {
            ForEach(view.rows, id: \.key, content: component)
            Button {
                UIApplication.shared.hideKeyboard()
                send(.addRow)
            } label: {
                Label(String(localized: "meals.editor.addComponent"), systemImage: "plus.circle")
            }
            .accessibilityIdentifier("meals.editor.addComponent")
        } header: {
            Text(String(localized: "meals.editor.components"))
        }
    }

    private func component(_ row: MealEditorRowView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Button {
                UIApplication.shared.hideKeyboard()
                selectingIngredient = row.key
            } label: {
                HStack(spacing: 0) {
                    Text(row.picked ?? String(localized: "meals.editor.searchFood"))
                    Spacer(minLength: Spacing.s)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("meals.editor.component.\(row.key).choose")
            .accessibilityAction(named: Text(String(localized: "meals.editor.removeComponent"))) {
                send(.removeRow(row.key))
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: Spacing.s) {
                    quantityField(row)
                    unitPicker(row)
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    quantityField(row)
                    unitPicker(row)
                }
            }
        }
        .padding(.vertical, Spacing.xxs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meals.editor.component.\(row.key)")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if row.canRemove {
                Button(role: .destructive) {
                    send(.removeRow(row.key))
                } label: {
                    Label(String(localized: "meals.editor.removeComponent"), systemImage: "trash")
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("meals.editor.component.\(row.key).remove")
            }
        }
    }

    private func quantityField(_ row: MealEditorRowView) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            caption(String(localized: "meals.editor.quantity"))
            amountField(String(localized: "meals.editor.quantity"), row.amount) {
                send(.amount(key: row.key, amount: $0))
            }
            .accessibilityIdentifier("meals.editor.component.\(row.key).quantity")
        }
    }

    private func unitPicker(_ row: MealEditorRowView) -> some View {
        Picker(
            String(localized: "meals.editor.unit"),
            selection: Binding(get: { row.unit }, set: { send(.unit(key: row.key, unit: $0)) }),
        ) {
            ForEach(row.units, id: \.code) { unit in
                Text(unit.name).tag(unit.code)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("meals.editor.component.\(row.key).unit")
    }

    private func ingredientPicker(_ row: MealEditorRowView) -> some View {
        Form {
            TextField(
                String(localized: "meals.editor.searchFood"),
                text: Binding(get: { row.query }, set: { send(.query(key: row.key, query: $0)) }),
            )
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .listRowBackground(FamilyPalette.card)
            .accessibilityIdentifier("meals.editor.component.\(row.key).search")
            if let message = row.message {
                HStack(spacing: Spacing.s) {
                    if row.searching {
                        ProgressView().controlSize(.small)
                    }
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(FamilyPalette.card)
            }
            ForEach(row.results, id: \.id) { food in
                Button {
                    UIApplication.shared.hideKeyboard()
                    send(.pick(key: row.key, id: food.id))
                    selectingIngredient = nil
                } label: {
                    NutritionSummaryRow(title: food.name, subtitle: food.brand, trailing: food.kcal)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(FamilyPalette.card)
                .accessibilityIdentifier("meals.editor.component.\(row.key).result.\(food.id)")
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .navigationTitle(String(localized: "meals.editor.searchFood"))
        .accessibilityIdentifier("meals.editor.ingredientPicker")
    }

    @ViewBuilder
    private var errorBar: some View {
        if view.conflict {
            PinnedActionBar {
                EditConflictNotice(identifierPrefix: "meals.editor") { send(.reload) }
            }
        } else if let error = view.error {
            PinnedActionBar {
                Notice(message: error, tone: .error, messageIdentifier: "meals.editor.message")
            }
        }
    }
}
