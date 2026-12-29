import CalCoCore
import SwiftUI
import UIKit

/// The camera part of a barcode scanner: the preview, or why there isn't one.
struct BarcodeCameraSection: View {
    @Environment(AppCore.self) private var core
    @Environment(\.openURL) private var openURL
    let scanner: BarcodeScanner

    var body: some View {
        switch scanner {
        case .idle:
            EmptyView()
        case .starting:
            HStack(spacing: Spacing.s) {
                ProgressView()
                Text("barcode.camera.starting")
            }
        case .scanning:
            if let scan = core.device.scan {
                BarcodeCameraView(
                    hint: String(localized: "barcode.camera.guide"),
                    accessibilityLabel: String(localized: "barcode.camera.preview"),
                    onDetected: { core.device.detected($0, in: scan) },
                    onFailure: { core.device.cameraFailed($0, in: scan) },
                )
                .framedPreview
                .id(scan)
            }
        case let .failed(message):
            Notice(message: message, tone: .info, messageIdentifier: "search.barcode.cameraMessage")
            if core.device.isCameraDenied {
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
}
