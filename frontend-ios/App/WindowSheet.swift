import ComposableArchitecture
import SwiftUI

@Reducer
public enum WindowSheet {
    case meals(MealFlow)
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
            case let .foodCreation(foodCreationStore):
                NavigationStack {
                    CustomFoodCreate.Content(store: foodCreationStore)
                }
            }
        }
    }
}
