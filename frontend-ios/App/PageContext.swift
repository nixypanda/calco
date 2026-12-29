import CalCoCore
import SwiftUI

/// What a page knows about where it is shown.
struct PageContext {
    let id: UInt32
    let presentation: EditorPresentation
    let isDirty: Bool
    /// Editors offer Cancel beside another pane; other pages there are left by choosing something else.
    var isEditor = false
    /// Leaves the page, losing whatever the user typed.
    let close: @MainActor () -> Void
}

extension View {
    /// Puts the right way out in the toolbar, and asks before it throws away what the user typed.
    func leavable(_ page: PageContext, identifier: String, isBusy: Bool = false) -> some View {
        modifier(LeaveGuard(page: page, identifier: identifier, isBusy: isBusy))
    }
}

private struct LeaveGuard: ViewModifier {
    let page: PageContext
    let identifier: String
    let isBusy: Bool
    @State private var isAsking = false

    private var isGuarded: Bool {
        page.isDirty || isBusy
    }

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(isGuarded || page.presentation != .page)
            .interactiveDismissDisabled(isGuarded)
            .toolbar {
                if isGuarded || page.presentation == .sheet || (page.isEditor && page.presentation == .pane) {
                    ToolbarItem(placement: page.presentation.usesCancel ? .cancellationAction : .topBarLeading) {
                        Button(action: leave) {
                            if page.presentation.usesCancel {
                                Text(String(localized: "diary.common.cancel"))
                            } else {
                                Label(String(localized: "library.common.back"), systemImage: "chevron.left")
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        .disabled(isBusy)
                        .accessibilityIdentifier(identifier)
                    }
                }
            }
            .alert(String(localized: "diary.editor.discard.title"), isPresented: $isAsking) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive, action: page.close)
                Button(String(localized: "diary.common.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "editor.discard.message"))
            }
    }

    private func leave() {
        if page.isDirty {
            isAsking = true
        } else {
            page.close()
        }
    }
}
