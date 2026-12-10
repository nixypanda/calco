import SwiftUI

/// Two equal-status columns. Unlike a split-view sidebar, both keep opaque
/// grouped colours. The trailing pane draws last, so it also covers a Diary day
/// preview that slides past the leading edge while paging.
struct TwoPane<Leading: View, Trailing: View>: View {
    private let leadingWidth: CGFloat
    private let leading: Leading
    private let trailing: Trailing

    init(
        leadingWidth: CGFloat,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing,
    ) {
        self.leadingWidth = leadingWidth
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 0) {
            leading
                .frame(width: leadingWidth)
            Divider()
                .ignoresSafeArea()
            trailing
                .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }
}
