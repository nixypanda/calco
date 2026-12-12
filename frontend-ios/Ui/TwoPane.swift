import SwiftUI

/// Two equal-status columns, or the leading one alone. Unlike a split-view sidebar, both keep opaque
/// grouped colours. The trailing pane draws last, so it also covers a Diary day
/// preview that slides past the leading edge while paging.
struct TwoPane<Leading: View, Trailing: View>: View {
    private let leadingWidth: CGFloat
    private let showsTrailing: Bool
    private let leading: Leading
    private let trailing: Trailing

    init(
        leadingWidth: CGFloat,
        showsTrailing: Bool = true,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing,
    ) {
        self.leadingWidth = leadingWidth
        self.showsTrailing = showsTrailing
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 0) {
            // Without a trailing pane the leading column takes the whole width;
            // it stays the first child so its state survives the change.
            leading
                .frame(width: showsTrailing ? leadingWidth : nil)
            if showsTrailing {
                Divider()
                    .ignoresSafeArea()
                trailing
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }
}
