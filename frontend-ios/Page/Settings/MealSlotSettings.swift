import CalCoCore
import SwiftUI

struct MealSlotSettings: View {
    let view: SlotsView
    let page: PageContext
    let send: @MainActor (SlotsEvent) -> Void

    var body: some View {
        Form {
            LoadedSections(
                status: view.status, identifier: "settings.slots", loading: String(localized: "settings.loading"),
            ) {
                Section {
                    ForEach(view.slots, id: \.slot) { slot in
                        Toggle(isOn: Binding(get: { slot.enabled }, set: { _ in send(.toggle(slot.slot)) })) {
                            Text(slot.label)
                        }
                        .disabled(view.busy)
                        .accessibilityIdentifier("settings.slots.\(slot.slot.code)")
                    }
                    if let error = view.error {
                        Notice(message: error, tone: .error, messageIdentifier: "settings.slots.validationError")
                    }
                } footer: {
                    Text(String(localized: "settings.slots.description"))
                }
                .listRowBackground(FamilyPalette.card)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .accessibilityIdentifier("settings.slots")
        .navigationTitle(String(localized: "settings.slots.title"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "settings.slots.back", isBusy: view.busy)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { send(.submit) } label: {
                    SaveButtonLabel(title: String(localized: "settings.slots.save"), isBusy: view.busy)
                }
                .disabled(!view.canSave)
                .accessibilityIdentifier("settings.slots.save")
            }
        }
    }
}
