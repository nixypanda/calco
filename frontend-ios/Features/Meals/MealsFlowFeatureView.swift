
import ComposableArchitecture
import SwiftUI

public struct MealsFlowFeatureView: View {
    @Bindable private var store: StoreOf<MealsFlowFeature>
    /// A modal sheet root owns Close; pushed Library pages keep only system Back.
    private let showsClose: Bool
    /// Management (Library hub) hosting uses one stack: this flow's stack is the
    /// only NavigationStack, so its root needs an explicit Back to the hub.
    /// Nil for the sheet/pushed variants, whose dismissal is owned by the host.
    private let onRootBack: (() -> Void)?

    private var libraryBackPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .navigationBarLeading
        #else
        .navigation
        #endif
    }

    public init(
        store: StoreOf<MealsFlowFeature>,
        showsClose: Bool = false,
        onRootBack: (() -> Void)? = nil
    ) {
        self.store = store
        self.showsClose = showsClose
        self.onRootBack = onRootBack
    }

    public var body: some View {
        NavigationStack(path: $store.scope(\.path, action: \.path)) {
            MealsListFeatureView(
                store: store.scope(state: \.list, action: \.list),
                showsAddButton: store.isAtRoot,
                dismissalLocked: store.isWriteInFlight
            )
            .toolbar {
                if showsClose, store.isAtRoot {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            store.send(.close)
                        } label: {
                            Label(String(localized: "meals.common.close"), systemImage: "xmark")
                        }
                        // Closing the sheet removes the flow child; a list
                        // quick-add (or any child write) must deliver its
                        // fanout before that can happen.
                        .disabled(store.isWriteInFlight)
                        .accessibilityIdentifier("meals.close")
                    }
                }
                if let onRootBack, store.isAtRoot {
                    ToolbarItem(placement: libraryBackPlacement) {
                        Button {
                            onRootBack()
                        } label: {
                            Label("Library", systemImage: "chevron.left")
                        }
                        // Same write lock as Close/sheet dismissal: a queued
                        // fanout must reach the parent before the child is removed.
                        .disabled(store.isWriteInFlight)
                        .accessibilityLabel("Library")
                        .accessibilityIdentifier("meals.library.back")
                    }
                }
            }
        } destination: { store in
            switch store.case {
            case .detail(let detailStore):
                MealDetailFeatureView(store: detailStore)
                    // The detail is pushed inside this stack. A delete (or a
                    // held log) must not be interrupted by native Back before
                    // its delegate reaches the parent.
                    .navigationBarBackButtonHidden(detailStore.isWriteInFlight)
            case .editor(let editorStore):
                // MealEditorFeatureView already hides the system Back and shows
                // its own custom Back for `hasUnsavedChanges || isSaving` (its
                // full busy set). Applying an outer
                // `.navigationBarBackButtonHidden(isWriteInFlight)` here
                // OVERRODE that when dirty-but-not-saving, so BOTH the system
                // chevron and the editor's custom chevron appeared. Leave the
                // editor's own guard as the single authority.
                MealEditorFeatureView(store: editorStore)
            }
        }
        // Sheet-level dismissal covers every screen in the flow, including a
        // list quick-add at the root. Write-free and dirty-editor behavior is
        // untouched; the editor keeps its own discard guard.
        .interactiveDismissDisabled(store.isWriteInFlight)
    }
}
