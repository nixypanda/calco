import CalCoCore
import SwiftUI

/// Logs a food typed in by hand, and optionally keeps it in the user's foods.
struct FoodLogCreateAdHoc: View {
    let view: FoodEditorView
    let log: LogView
    let page: PageContext
    let send: @MainActor (FoodEditorEvent) -> Void

    @State private var isReviewing = false

    var body: some View {
        Form {
            Group {
                formContent
            }
            .disabled(view.busy)
            .listRowBackground(FamilyPalette.card)
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        // On the Form itself, so it doesn't override the pinned Review id.
        .accessibilityIdentifier("library.adHoc")
        .navigationTitle(String(localized: "library.adHoc.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(
            page,
            identifier: page.presentation == .sheet ? "library.adHoc.cancel" : "library.adHoc.back",
            isBusy: view.busy,
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PinnedActionBar {
                if let error = view.error {
                    Notice(message: error, tone: .error, messageIdentifier: "library.adHoc.formError")
                }
                Button {
                    UIApplication.shared.hideKeyboard()
                    // An incomplete form goes straight to the core, which says what is missing.
                    if view.complete, !view.foodLocked {
                        isReviewing = true
                    } else {
                        send(.submit)
                    }
                } label: {
                    PinnedActionLabel(
                        title: view.foodLocked
                            ? String(localized: "library.adHoc.retry")
                            : String(localized: "library.adHoc.review"),
                        isBusy: view.busy,
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(view.busy)
                .accessibilityIdentifier(view.foodLocked ? "library.adHoc.retry" : "library.adHoc.review")
            }
        }
        .alert(String(localized: "library.adHoc.review.title"), isPresented: $isReviewing) {
            Button(String(localized: "library.adHoc.review.confirm")) { send(.submit) }
                .accessibilityIdentifier("library.adHoc.review.confirm")
            Button(String(localized: "diary.common.cancel"), role: .cancel) {}
        } message: {
            Text(reviewMessage)
        }
        .toolbar {
            // Decimal pads have no return key; give every field one way out.
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "library.common.done")) {
                    UIApplication.shared.hideKeyboard()
                }
                .accessibilityIdentifier("library.adHoc.keyboard.done")
            }
        }
    }

    private var reviewMessage: String {
        let message = String(
            format: String(localized: "library.adHoc.review.message"),
            view.name,
            DisplayNumberFormat.decimal(log.amount),
            log.unit,
        )
        return log.keepFood
            ? message + "\n" + String(localized: "library.adHoc.review.saveNote")
            : message
    }

    private func text(_ key: String.LocalizationValue, _ value: String, _ event: @escaping (String) -> FoodEditorEvent)
        -> some View
    {
        TextField(String(localized: key), text: Binding(get: { value }, set: { send(event($0)) }))
    }

    @ViewBuilder
    private var formContent: some View {
        Section {
            text("library.adHoc.name", view.name, FoodEditorEvent.name)
            text("library.adHoc.brand", view.brand, FoodEditorEvent.brand)
        }
        .disabled(view.foodLocked)

        Section {
            Toggle(String(localized: "library.adHoc.saveToFoods"), isOn: Binding(
                get: { log.keepFood },
                set: { send(.keepFood($0)) },
            ))
            .accessibilityIdentifier("library.adHoc.saveToFoods")
            if log.keepFood {
                CategoriesField(categories: view.categories, send: send)
                    .accessibilityIdentifier("library.adHoc.categories")
            }
        } footer: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(String(localized: "library.adHoc.saveToFoods.description"))
                if let barcode = view.barcode {
                    Text(String(format: String(localized: "library.adHoc.keepsBarcode"), barcode))
                        .accessibilityIdentifier("library.adHoc.keepsBarcode")
                }
                if log.keepFood {
                    Text(String(localized: "library.adHoc.categories.hint"))
                }
            }
        }
        .disabled(view.foodLocked)

        if log.keepFood {
            ServingsEditor(
                rows: view.servings,
                isDisabled: view.foodLocked,
                addIdentifier: "library.adHoc.serving.add",
                send: send,
            )
        }

        Section {
            DatePicker(
                String(localized: "library.adHoc.date"),
                selection: Binding(
                    get: { DiaryDayText.date(log.date) ?? .now },
                    set: { send(.logDate(DiaryDayText.day($0))) },
                ),
                displayedComponents: .date,
            )
            .environment(\.calendar, .gregorianInCurrentTimeZone)
            Picker(String(localized: "library.adHoc.slot"), selection: Binding(
                get: { log.slot },
                set: { send(.logSlot($0)) },
            )) {
                Text(String(localized: "foodDetail.mealSlot.none")).tag(MealSlot?.none)
                ForEach(log.slots, id: \.code) { slot in
                    Text(slot.label).tag(MealSlot(code: slot.code))
                }
            }
        }

        Section {
            AmountField(label: String(localized: "library.adHoc.amount"), value: log.amount) { send(.logAmount($0)) }
                .accessibilityIdentifier("library.adHoc.amount")
            Picker(String(localized: "library.adHoc.unit"), selection: Binding(
                get: { log.unit },
                set: { send(.logUnit($0)) },
            )) {
                ForEach(view.units, id: \.code) { unit in
                    Text(unit.name).tag(unit.code)
                }
            }
            if log.keepFood {
                AmountField(
                    label: String(localized: "library.adHoc.portionWeight"),
                    value: log.portionWeight,
                ) { send(.portionWeight($0)) }
                    .disabled(view.foodLocked)
                    .accessibilityIdentifier("library.adHoc.portionWeight")
            }
            text("library.adHoc.notes", log.notes, FoodEditorEvent.logNotes)
        }

        NutrientEditor(
            title: String(localized: "library.adHoc.nutrients"),
            rows: view.nutrients,
            choices: view.nutrientChoices,
            isDisabled: view.busy || view.foodLocked,
            send: send,
        )
    }
}
