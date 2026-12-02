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
    let messageColor: Color?
    let messageIdentifier: String?
    let action: UiAction?
    /// Rendered as an "xmark" icon button; its title is the VoiceOver label.
    let dismiss: UiAction?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        message: String,
        tone: Tone = .info,
        systemImage: String? = nil,
        font: Font = .footnote,
        messageColor: Color? = nil,
        messageIdentifier: String? = nil,
        action: UiAction? = nil,
        dismiss: UiAction? = nil,
    ) {
        self.message = message
        self.tone = tone
        self.systemImage = systemImage
        self.font = font
        self.messageColor = messageColor
        self.messageIdentifier = messageIdentifier
        self.action = action
        self.dismiss = dismiss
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
                .foregroundStyle(messageColor ?? textColor)
                .accessibilityIdentifier(ifPresent: messageIdentifier)
        } icon: {
            Image(systemName: systemImage ?? defaultImage)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
        }
        .font(font)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func dismissButton(_ dismiss: UiAction) -> some View {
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
