import SwiftUI

/// Shown when a save was refused because the item changed after it was opened.
/// The draft stays on screen until the user chooses to reload.
struct EditConflictNotice: View {
    static var message: String {
        String(localized: "edit.conflict.message")
    }

    let identifierPrefix: String
    let onReload: () -> Void

    var body: some View {
        Notice(message: Self.message, tone: .error, messageIdentifier: "\(identifierPrefix).conflict")
        Button(String(localized: "edit.conflict.reload"), action: onReload)
            .accessibilityIdentifier("\(identifierPrefix).reload")
    }
}
