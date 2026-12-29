import CalCoCore
import SwiftUI

struct FoodLogEntry: View {
    let view: LogEntryView
    let page: PageContext
    let send: @MainActor (LogEntryEvent) -> Void

    @FocusState private var focusedField: LogFormField?

    private var isBusy: Bool {
        view.form?.busy == true
    }

    var body: some View {
        List {
            LoadedSections(
                status: view.status,
                identifier: "diary.editor",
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
        .navigationTitle(String(localized: "diary.editor.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(
            page,
            identifier: page.presentation.usesCancel ? "diary.editor.cancel" : "diary.editor.back",
            isBusy: isBusy,
        )
        .toolbar {
            ToolbarItem(placement: .keyboard) {
                Button(String(localized: "diary.editor.keyboardDone")) {
                    focusedField = nil
                }
                .accessibilityIdentifier("diary.editor.keyboardDone")
            }
            ToolbarItem(placement: .confirmationAction) {
                // Clearing focus first would tear the toolbar down under the tap.
                Button {
                    send(.submit)
                    focusedField = nil
                } label: {
                    SaveButtonLabel(
                        title: String(localized: "diary.editor.save"),
                        isBusy: isBusy && !view.deleting,
                    )
                }
                .disabled(!page.isDirty || isBusy || view.conflict || view.form?.amountError != nil)
                .accessibilityIdentifier("diary.editor.save")
            }
        }
        .confirmationDialog(
            String(localized: "diary.editor.delete.confirm"),
            isPresented: Binding(
                get: { view.confirmingDelete },
                set: {
                    if !$0 {
                        send(.cancelDelete)
                    }
                },
            ),
        ) {
            Button(String(localized: "diary.editor.delete.confirm.action"), role: .destructive) {
                send(.confirmDelete)
            }
            .accessibilityIdentifier("diary.editor.delete.confirm")
            Button(String(localized: "diary.common.cancel"), role: .cancel) {
                send(.cancelDelete)
            }
        }
    }

    @ViewBuilder
    private func content(_ form: FormView) -> some View {
        if view.conflict {
            Section {
                EditConflictNotice(identifierPrefix: "diary.editor") { send(.reload) }
            }
            .listRowBackground(FamilyPalette.card)
        } else if let error = form.error {
            Section {
                Notice(message: error, tone: .error, messageIdentifier: "diary.editor.error")
            }
            .listRowBackground(FamilyPalette.card)
        }
        Section {
            FoodLogHeader(
                name: view.name,
                details: [view.brand, DiaryDayText.relative(view.date)].compactMap(\.self),
            )
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("diary.editor.header")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(.vertical, 0)
        FoodLogForm(
            form: form,
            send: { send(.form($0)) },
            focusedField: $focusedField,
            amountFocused: focusedField == .amount,
            mealSlotIdentifier: "diary.editor.mealSlot",
            amountIdentifier: "diary.editor.amount",
            unitIdentifier: "diary.editor.unit",
            validationIdentifier: "diary.editor.validation",
            notesIdentifier: "diary.editor.notes",
        )
        .disabled(view.conflict)
        .listRowBackground(FamilyPalette.card)
        nutrition(form)
        if !view.conflict {
            deleteSection
                .listRowBackground(FamilyPalette.card)
        }
    }

    @ViewBuilder
    private func nutrition(_ form: FormView) -> some View {
        if view.nutrition == nil, form.amountError == nil {
            Section {
                Text(String(localized: "diary.editor.nutrition.unavailable"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("diary.editor.nutrition.unavailable")
            }
            .listRowBackground(FamilyPalette.card)
        } else {
            FoodLogComposition(nutrition: view.nutrition, identifierPrefix: "diary.editor.nutrition")
            if let nutrition = view.nutrition {
                FoodLogOtherNutrients(nutrition: nutrition, tableIdentifier: "diary.editor.nutrition.table")
            }
        }
    }

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                focusedField = nil
                send(.delete)
            } label: {
                if view.deleting {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "diary.editor.deleting"))
                    }
                } else {
                    Text(String(localized: "diary.editor.delete"))
                }
            }
            .disabled(isBusy)
            .accessibilityIdentifier("diary.editor.delete")
        }
    }
}
