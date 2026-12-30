import CalCoCore
import SwiftUI

struct FoodLogCreate: View {
    let view: FoodView
    let page: PageContext
    let send: @MainActor (FoodEvent) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @FocusState private var focusedField: LogFormField?

    private var isBusy: Bool {
        view.form?.busy == true
    }

    var body: some View {
        Form {
            LoadedSections(
                status: view.status,
                identifier: "foodDetail",
                loading: String(localized: "foodDetail.loading"),
            ) {
                if let form = view.form {
                    content(form)
                }
            }
        }
        .listSectionSpacing(Spacing.s)
        .contentMargins(.top, 0, for: .scrollContent)
        .keepsCompositionVisible(
            whileTypingAmount: focusedField == .amount,
            quickAmountCount: view.form?.quick.count ?? 0,
            isAmountValid: view.form?.amountError == nil,
        )
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(String(localized: "foodDetail.log.section"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "foodLog.cancel", isBusy: isBusy)
        // Below the inset, or its buttons would take this name too.
        .accessibilityIdentifier("foodLog.sheet")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PinnedActionBar {
                HStack(spacing: Spacing.s) {
                    logButton
                    if focusedField != nil {
                        hideKeyboardButton
                    }
                }
            }
        }
        .onChange(of: view.form != nil, initial: true) { _, isLoaded in
            // On a pane or a wide screen the keypad would cover other content.
            if isLoaded, page.presentation == .sheet, horizontalSizeClass == .compact {
                focusedField = .amount
            }
        }
        .sensoryFeedback(.error, trigger: view.form?.error != nil) { !$0 && $1 }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private func content(_ form: FormView) -> some View {
        Section {
            FoodLogHeader(
                name: view.name,
                details: [view.detail, DiaryDayText.relative(view.date)].filter { !$0.isEmpty },
            )
        }
        .listRowBackground(Color.clear)
        .listRowInsets(.vertical, 0)
        .accessibilityIdentifier("foodDetail.header")

        if let note = view.note {
            Section {
                Notice(message: note, tone: .info, messageIdentifier: "foodLog.lookupNote")
            }
            .listRowBackground(FamilyPalette.card)
        }

        FoodLogForm(
            form: form,
            send: { send(.form($0)) },
            focusedField: $focusedField,
            amountFocused: focusedField == .amount,
        )
        .listRowBackground(FamilyPalette.card)

        if let error = form.error {
            Section {
                Notice(message: error, tone: .error, font: .body, messageIdentifier: "foodDetail.submit.error")
            }
            .listRowBackground(FamilyPalette.card)
        }

        FoodLogComposition(nutrition: view.nutrition, identifierPrefix: "foodDetail.liveNutrition")
        if let nutrition = view.nutrition {
            FoodLogOtherNutrients(nutrition: nutrition, tableIdentifier: "foodDetail.nutritionPreview")
        }
        ServingSizes(servings: view.servings)
    }

    private var logButton: some View {
        Button {
            focusedField = nil
            send(.submit)
        } label: {
            PinnedActionLabel(title: submitTitle, isBusy: isBusy)
        }
        .buttonStyle(.borderedProminent)
        .frame(maxWidth: .infinity)
        .disabled(view.form == nil || isBusy)
        .accessibilityIdentifier("foodLog.submit")
        .accessibilityLabel(isBusy ? String(localized: "foodDetail.logging") : submitTitle)
    }

    /// Beside Log rather than above the keypad, where it would take the
    /// height nutrition needs. Dragging the form down closes the sheet.
    private var hideKeyboardButton: some View {
        Button {
            focusedField = nil
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .foregroundStyle(FamilyPalette.accentInk)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "foodLog.hideKeyboard"))
        .accessibilityIdentifier("logForm.keyboard.done")
    }

    private var submitTitle: String {
        view.form?.error == nil ? String(localized: "foodDetail.log") : String(localized: "foodDetail.retryLog")
    }
}
