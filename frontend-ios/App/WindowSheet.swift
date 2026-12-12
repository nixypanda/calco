import ComposableArchitecture
import SwiftUI

@Reducer
public enum WindowSheet {
    case meals(MealFlow)
    case foodLog(FoodLogCreate)
    case foodCreation(CustomFoodCreate)
}

extension WindowSheet.State: Equatable {}
extension WindowSheet.Action: Sendable {}

extension WindowSheet {
    struct Content: View {
        @Bindable var store: StoreOf<WindowSheet>

        var body: some View {
            switch store.case {
            case let .meals(mealsStore):
                MealFlow.Content(store: mealsStore, showsClose: true)
            case let .foodLog(foodLogStore):
                FoodLogCreate.Content(store: foodLogStore)
            case let .foodCreation(foodCreationStore):
                NavigationStack {
                    CustomFoodCreate.Content(store: foodCreationStore)
                }
                // A nested review's dismissal modifier cannot lock its presenting sheet.
                .interactiveDismissDisabled(foodCreationStore.isSheetDismissalLocked)
            }
        }
    }
}
