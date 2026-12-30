import CalCoCore
import SwiftUI

/// A recipe in the library, with the form that logs it in a sheet above.
struct MealShow: View {
    let view: MealView
    let page: PageContext
    let send: @MainActor (MealEvent) -> Void

    @State private var isLogging = false

    var body: some View {
        Group {
            switch view.status {
            case .loading:
                ContentState(kind: .loading(message: String(localized: "meals.detail.loading")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(problem):
                Form {
                    Section {
                        LoadFailure(problem: problem, retryIdentifier: "meals.detail.retry")
                    }
                    .listRowBackground(FamilyPalette.card)
                    .accessibilityIdentifier("meals.detail.error")
                    deleteSection
                }
            case .ready:
                Form { content }
                    .scrollDismissesKeyboard(.interactively)
                    .accessibilityIdentifier("meals.detail")
            }
        }
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .navigationTitle(view.name.isEmpty ? String(localized: "meals.title") : view.name)
        .navigationBarBackButtonHidden(view.deleting || page.presentation == .pane)
        .toolbar {
            if view.status == .ready {
                ToolbarItem(placement: .primaryAction) {
                    Button(String(localized: "meals.detail.edit")) { send(.edit) }
                        .disabled(view.deleting)
                        .accessibilityIdentifier("meals.detail.edit")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if view.form != nil {
                PinnedActionBar {
                    Button { isLogging = true } label: {
                        PinnedActionLabel(title: String(localized: "meals.detail.log"))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(view.deleting)
                    .accessibilityIdentifier("meals.detail.openLog")
                }
            }
        }
        .sheet(isPresented: $isLogging) {
            NavigationStack {
                MealLog(
                    view: view,
                    page: PageContext(id: page.id, presentation: .sheet, isDirty: false) { isLogging = false },
                    send: send,
                )
            }
        }
        .onChange(of: view.logged) { _, logged in
            if logged {
                isLogging = false
            }
        }
        .alert(
            String(localized: "meals.detail.delete.confirmTitle"),
            isPresented: Binding(get: { view.confirmingDelete }, set: {
                if !$0 {
                    send(.cancelDelete)
                }
            }),
        ) {
            Button(String(localized: "meals.detail.delete.confirmAction"), role: .destructive) {
                send(.confirmDelete)
            }
            Button(String(localized: "meals.editor.cancel"), role: .cancel) { send(.cancelDelete) }
        } message: {
            Text(String(localized: "meals.detail.delete.confirmMessage"))
        }
    }

    @ViewBuilder
    private var content: some View {
        Section {
            if let notes = view.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                Text(notes)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let recipe = view.recipe {
                HeroNumeral(recipe.kcal)
                    .accessibilityIdentifier("meals.detail.energy")
            }
            if let total = view.total {
                LabeledContent {
                    SecondaryNumeral(total)
                } label: {
                    Text(String(localized: "meals.detail.total"))
                }
            }
            if let recipe = view.recipe {
                MacroBreakdown(nutrition: recipe)
                    .accessibilityIdentifier("meals.detail.macros")
            }
        } header: {
            Text(String(localized: "meals.detail.recipe"))
        }
        .listRowBackground(FamilyPalette.card)

        Section {
            ForEach(Array(view.components.enumerated()), id: \.offset) { index, component in
                NutritionSummaryRow(title: component.name, subtitle: component.quantity, alignment: .top) {
                    if component.missing {
                        Notice(
                            message: String(localized: "meals.detail.missingBadge"),
                            tone: .warning,
                            systemImage: "exclamationmark.triangle.fill",
                            font: .caption,
                        )
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meals.detail.component.\(index)")
            }
            if view.degraded {
                Notice(
                    message: String(localized: "meals.detail.error.missingComponents"),
                    tone: .error,
                    messageIdentifier: "meals.detail.missing",
                )
            }
        } header: {
            Text(String(localized: "meals.detail.components"))
        }
        .listRowBackground(FamilyPalette.card)

        deleteSection
    }

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) { send(.delete) } label: {
                if view.deleting {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "meals.detail.delete.deleting"))
                    }
                } else {
                    Text(String(localized: "meals.detail.delete"))
                }
            }
            .disabled(view.deleting)
            .accessibilityIdentifier("meals.detail.delete")
            if let error = view.deleteError {
                Notice(message: error, tone: .error, messageIdentifier: "meals.detail.delete.error")
            }
        }
        .listRowBackground(FamilyPalette.card)
    }
}
