import CalCoCore
import SwiftUI

/// What one of each serving unit weighs.
struct ServingSizes: View {
    let servings: [ServingView]
    var identifier = "foodDetail.servings"

    var body: some View {
        if !servings.isEmpty {
            Section {
                ForEach(servings, id: \.unit) { serving in
                    LabeledContent {
                        Text("\(DisplayNumberFormat.decimal(serving.grams)) g")
                            .numeral(.body)
                    } label: {
                        Text(serving.unit)
                    }
                }
            } header: {
                Text(String(localized: "foodDetail.servings"))
            }
            .listRowBackground(FamilyPalette.card)
            .accessibilityIdentifier(identifier)
        }
    }
}
