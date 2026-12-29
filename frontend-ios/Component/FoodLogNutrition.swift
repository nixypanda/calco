import CalCoCore
import SwiftUI
import UIKit

/// Calories and macros for the quantity being logged or edited. It sits right
/// under the form so it stays in view while the amount changes, with dashes
/// rather than a gap while there is no valid amount.
struct FoodLogComposition: View {
    let nutrition: NutritionView?
    let identifierPrefix: String

    fileprivate static let scrollID = "foodLog.composition"

    var body: some View {
        Section {
            MacroBreakdown(nutrition: nutrition, showsCalories: true, identifierPrefix: identifierPrefix)
                .listRowInsets(.vertical, Spacing.m)
                .id(Self.scrollID)
        }
        .listRowBackground(FamilyPalette.card)
    }
}

extension View {
    /// Keeps `FoodLogComposition` above the keypad while the amount is typed,
    /// unless that would scroll the amount itself out of view.
    func keepsCompositionVisible(
        whileTypingAmount isTyping: Bool, quickAmountCount: Int, isAmountValid: Bool,
    ) -> some View {
        modifier(CompositionReveal(
            isTyping: isTyping, quickAmountCount: quickAmountCount, isAmountValid: isAmountValid,
        ))
    }
}

private struct CompositionReveal: ViewModifier {
    let isTyping: Bool
    let quickAmountCount: Int
    let isAmountValid: Bool

    /// From the top of the amount row to the bottom of the card.
    @ScaledMetric private var neededHeight: CGFloat = 290
    @State private var visibleHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
                } action: { _, height in
                    visibleHeight = height
                }
                // Before the keyboard is up, the form still counts the space it will cover.
                .onReceive(
                    NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification),
                ) { _ in reveal(proxy) }
                .onChange(of: quickAmountCount) { reveal(proxy) }
                .onChange(of: isAmountValid) { reveal(proxy) }
        }
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        // A field scrolled off screen loses focus: iPad landscape and large text leave too little room.
        guard isTyping, visibleHeight >= neededHeight else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: Motion.standard)) {
            proxy.scrollTo(FoodLogComposition.scrollID, anchor: .bottom)
        }
    }
}

/// Every nutrient `FoodLogComposition` leaves out.
struct FoodLogOtherNutrients: View {
    let nutrition: NutritionView
    let tableIdentifier: String

    var body: some View {
        if !rows.isEmpty {
            Section {
                NutritionTable(rows: rows, accessibilityScope: tableIdentifier)
            } header: {
                Text(String(localized: "foodDetail.otherNutrients"))
            }
            .listRowBackground(FamilyPalette.card)
        }
    }

    private var rows: [NutrientAmountView] {
        nutrition.rows.filter { !NutritionView.summarised.contains($0.code) }
    }
}
