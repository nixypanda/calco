import SwiftUI

/// The host owns the toast's lifetime and supplies user-facing strings.
struct ToastContent: Identifiable {
    /// Keep this stable across renders; change it for each new announcement.
    let id: UUID
    let message: String
    let tone: Notice.Tone
    let action: UiAction?
    let dismiss: UiAction?
    let feedback: SensoryFeedback?

    init(
        id: UUID,
        message: String,
        tone: Notice.Tone = .info,
        action: UiAction? = nil,
        dismiss: UiAction? = nil,
        feedback: SensoryFeedback? = nil,
    ) {
        self.id = id
        self.message = message
        self.tone = tone
        self.action = action
        self.dismiss = dismiss
        self.feedback = feedback ?? (tone == .success ? .success : tone == .error ? .error : nil)
    }
}

/// Wrap one stable host (such as a window's TabView), not each tab.
struct Toast<Host: View>: View {
    private let content: ToastContent?
    private let bottomInset: CGFloat
    private let host: Host
    @Binding private var cardHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `bottomInset` is clearance from the host's bottom overlay edge. The default
    /// allows room for the iOS 26 floating tab bar above the bottom safe area.
    /// Use measured clearance when available; top-tab layouts may need less.
    /// The overlay does not reserve scroll space in the host's tabs.
    init(
        _ content: ToastContent?,
        bottomInset: CGFloat = 72,
        cardHeight: Binding<CGFloat> = .constant(0),
        @ViewBuilder host: () -> Host,
    ) {
        self.content = content
        self.bottomInset = bottomInset
        _cardHeight = cardHeight
        self.host = host()
    }

    var body: some View {
        host
            .overlay(alignment: .bottom) {
                ZStack {
                    if let content {
                        card(content)
                            .id(content.id)
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.height
                            } action: { height in
                                cardHeight = height
                            }
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: content?.id)
                .padding(.horizontal, 16)
                .padding(.bottom, bottomInset)
            }
            .onChange(of: content?.id, initial: false) { _, id in
                if let content, content.id == id {
                    AccessibilityNotification.Announcement(content.message).post()
                }
            }
            .sensoryFeedback(trigger: content?.id) { _, newID in newID == nil ? nil : content?.feedback }
    }

    private func card(_ content: ToastContent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack {
            Notice(
                message: content.message,
                tone: content.tone,
                font: .subheadline,
                messageColor: .primary,
                messageIdentifier: "toast.message",
                action: content.action,
                dismiss: content.dismiss,
            )
            .controlSize(.large)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 560)
        .background {
            shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
        }
        .overlay {
            shape.strokeBorder(.primary.opacity(0.12))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toast")
    }
}
