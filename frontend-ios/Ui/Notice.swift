import SwiftUI

struct Notice: View {
    enum Tone {
        case success
        case info
        case warning
        case error
    }

    let message: String
    let tone: Tone
    let systemImage: String?
    let font: Font
    let messageIdentifier: String?
    let action: UiAction?
    let dismiss: UiAction?
    /// `true`: dismiss is an "xmark" icon (title becomes its VoiceOver label).
    /// `false`: dismiss is a text button.
    let dismissAsIcon: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        message: String,
        tone: Tone = .info,
        systemImage: String? = nil,
        font: Font = .footnote,
        messageIdentifier: String? = nil,
        action: UiAction? = nil,
        dismiss: UiAction? = nil,
        dismissAsIcon: Bool = true,
    ) {
        self.message = message
        self.tone = tone
        self.systemImage = systemImage
        self.font = font
        self.messageIdentifier = messageIdentifier
        self.action = action
        self.dismiss = dismiss
        self.dismissAsIcon = dismissAsIcon
    }

    var body: some View {
        if action == nil, dismiss == nil {
            leaf
        } else {
            let stacked = dynamicTypeSize.isAccessibilitySize
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                leaf
                if !stacked {
                    Spacer(minLength: 8)
                }
                if let action {
                    UiActionButton(action: action)
                }
                if let dismiss {
                    dismissButton(dismiss)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var leaf: some View {
        Label {
            Text(message)
                .foregroundStyle(textColor)
        } icon: {
            Image(systemName: systemImage ?? defaultImage)
                .foregroundStyle(iconColor)
        }
        .font(font)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier(ifPresent: messageIdentifier)
    }

    @ViewBuilder
    private func dismissButton(_ dismiss: UiAction) -> some View {
        if dismissAsIcon {
            Button {
                dismiss.perform()
            } label: {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(dismiss.isDisabled)
            .accessibilityLabel(dismiss.title)
            .accessibilityIdentifier(ifPresent: dismiss.identifier)
        } else {
            UiActionButton(action: dismiss)
        }
    }

    private var defaultImage: String {
        switch tone {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch tone {
        case .success: .green
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private var textColor: Color {
        switch tone {
        case .success, .info: .secondary
        case .warning, .error: .primary
        }
    }
}
