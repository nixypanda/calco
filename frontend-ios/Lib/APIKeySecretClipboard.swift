// Deliberate, user-triggered clipboard copy for a one-time API-key secret.
//
// The receipt is the pasteboard change count at copy time. Lifecycle cleanup
// clears only when that count is still current, so copying something else
// after the secret is never erased by this feature. Tests inject a fake; no
// test touches the system pasteboard.

import Foundation
import UIKit
import UniformTypeIdentifiers

public struct APIKeyClipboardReceipt: Equatable, Sendable {
    public let changeCount: Int

    public init(changeCount: Int) {
        self.changeCount = changeCount
    }
}

@MainActor
public protocol APIKeySecretCopying {
    func copySecretToClipboard(_ secret: String) -> APIKeyClipboardReceipt?
    func clearSecretFromClipboard(_ receipt: APIKeyClipboardReceipt)
}

public struct SystemAPIKeySecretClipboard: APIKeySecretCopying {
    public nonisolated init() {}

    @MainActor
    public func copySecretToClipboard(_ secret: String) -> APIKeyClipboardReceipt? {
        let pasteboard = UIPasteboard.general
        let options: [UIPasteboard.OptionsKey: Any] = [
            .localOnly: true,
            .expirationDate: Date().addingTimeInterval(5 * 60),
        ]
        pasteboard.setItems(
            [[UTType.utf8PlainText.identifier: secret]],
            options: options,
        )
        return APIKeyClipboardReceipt(changeCount: pasteboard.changeCount)
    }

    @MainActor
    public func clearSecretFromClipboard(_ receipt: APIKeyClipboardReceipt) {
        let pasteboard = UIPasteboard.general
        guard pasteboard.changeCount == receipt.changeCount else { return }
        pasteboard.items = []
    }
}
