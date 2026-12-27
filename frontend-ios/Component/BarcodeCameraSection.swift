import SwiftUI
import UIKit

/// The camera part of a barcode scanner: the preview, or why there isn't one.
struct BarcodeCameraSection: View {
    let camera: BarcodeScan.Camera
    let send: @MainActor (BarcodeScan.Action) -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch camera {
        case .idle:
            EmptyView()
        case .preparing:
            HStack(spacing: Spacing.s) {
                ProgressView()
                Text("barcode.camera.starting")
            }
        case let .active(id):
            BarcodeCameraView(
                hint: String(localized: "barcode.camera.guide"),
                accessibilityLabel: String(localized: "barcode.camera.preview"),
                onDetected: { send(.detected($0, sessionID: id)) },
                onFailure: { send(.cameraFailed($0, sessionID: id)) },
            )
            .framedPreview
            .id(id)
        case let .failed(problem):
            Notice(message: message(problem), tone: .info, messageIdentifier: "search.barcode.cameraMessage")
            if problem == .denied {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    Label(String(localized: "barcode.camera.openSettings"), systemImage: "gearshape")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("search.barcode.openSettings")
            }
        }
    }

    private func message(_ problem: BarcodeScan.CameraProblem) -> String {
        switch problem {
        case .unsupported: String(localized: "barcode.camera.unsupported")
        case .unavailable, .scanner(.becameUnavailable): String(localized: "barcode.camera.unavailable")
        case .denied: String(localized: "barcode.camera.denied")
        case .restricted: String(localized: "barcode.camera.restricted")
        case .scanner(.couldNotStart): String(localized: "barcode.camera.failed")
        }
    }
}
