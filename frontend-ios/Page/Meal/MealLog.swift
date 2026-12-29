import CalCoCore
import SwiftUI

/// Logs a portion of a meal: a sheet over the recipe, or its own page from the diary's search.
struct MealLog: View {
    let view: MealView
    let page: PageContext
    let send: @MainActor (MealEvent) -> Void

    @FocusState private var focusedField: LogFormField?

    private var isBusy: Bool {
        view.form?.busy == true
    }

    var body: some View {
        Form {
            LoadedSections(
                status: view.status,
                identifier: "meals.log",
                loading: String(localized: "meals.detail.loading"),
            ) {
                Section {
                    Text(view.name).font(.headline)
                    LabeledContent(
                        String(localized: "library.adHoc.date"),
                        value: DiaryDayText.relative(view.date),
                    )
                    if view.degraded {
                        Notice(
                            message: String(localized: "meals.detail.error.missingComponents"),
                            tone: .error,
                            font: .body,
                        )
                    }
                }
                .listRowBackground(FamilyPalette.card)
                if let form = view.form {
                    content(form)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(String(localized: "meals.detail.logTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "meals.log.cancel", isBusy: isBusy)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(String(localized: "meals.detail.keyboardDone")) { focusedField = nil }
                    .accessibilityIdentifier("meals.detail.keyboardDone")
            }
        }
        // Below the inset, or its buttons would take this name too.
        .accessibilityIdentifier("meals.log.sheet")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PinnedActionBar {
                Button {
                    focusedField = nil
                    send(.submit)
                } label: {
                    PinnedActionLabel(title: String(localized: "meals.detail.log"), isBusy: isBusy)
                }
                .buttonStyle(.borderedProminent)
                .disabled(view.form == nil || view.form?.amountError != nil || isBusy)
                .accessibilityIdentifier("meals.detail.log")
            }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private func content(_ form: FormView) -> some View {
        FoodLogForm(
            form: form,
            send: { send(.form($0)) },
            focusedField: $focusedField,
            amountFocused: focusedField == .amount,
        )
        .listRowBackground(FamilyPalette.card)
        if let error = form.error {
            Section {
                Notice(message: error, tone: .error, font: .body, messageIdentifier: "meals.detail.log.error")
            }
            .listRowBackground(FamilyPalette.card)
        }
        Section {
            if let error = view.nutritionError {
                Text(error).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    MacroBreakdown(nutrition: view.nutrition, showsCalories: true)
                    if let nutrition = view.nutrition {
                        NutritionTable(rows: nutrition.rows, accessibilityScope: "meals.log.nutrients")
                    }
                }
            }
        } header: {
            HStack(spacing: Spacing.s) {
                Text(String(localized: "foodDetail.nutritionPreview"))
                    .accessibilityIdentifier("meals.log.preview.title")
                if view.nutritionLoading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(String(localized: "meals.detail.loading"))
                }
                Spacer()
            }
        }
        .listRowBackground(FamilyPalette.card)
    }
}
