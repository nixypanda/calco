import SwiftUI

/// The screen's primary action, outside the scroll content and above the keyboard.
/// Use as `.safeAreaInset(edge: .bottom, spacing: 0) { PinnedActionBar { ... } }`.
struct PinnedActionBar<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}

/// Full-width label for a pinned primary button, with an optional busy spinner.
struct PinnedActionLabel: View {
    let title: String
    var isBusy = false

    var body: some View {
        HStack(spacing: 8) {
            if isBusy {
                ProgressView()
                    .accessibilityHidden(true)
            }
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }
}
