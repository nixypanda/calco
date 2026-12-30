import UIKit
import UniformTypeIdentifiers

/// Copies a secret to this device only, and takes it back unless something else was copied since.
@MainActor
final class SecretClipboard {
    private var changeCount: Int?

    func copy(_ secret: String) {
        let pasteboard = UIPasteboard.general
        pasteboard.setItems(
            [[UTType.utf8PlainText.identifier: secret]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(5 * 60)],
        )
        changeCount = pasteboard.changeCount
    }

    func clear() {
        defer { changeCount = nil }
        let pasteboard = UIPasteboard.general
        guard let changeCount, pasteboard.changeCount == changeCount else { return }
        pasteboard.items = []
    }
}
