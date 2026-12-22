import AVFoundation
import SwiftUI
import UIKit
import VisionKit

public enum BarcodeCameraAvailability: Equatable, Sendable {
    case ready
    case unsupported
    case unavailable
    case denied
    case restricted
}

public struct BarcodeCameraClient: Sendable {
    public var prepare: @MainActor @Sendable () async -> BarcodeCameraAvailability

    public init(prepare: @escaping @MainActor @Sendable () async -> BarcodeCameraAvailability) {
        self.prepare = prepare
    }

    /// Call in response to Scan, not on entry to the Barcode scope.
    public static let live = Self {
        guard !Task.isCancelled else { return .unavailable }
        guard DataScannerViewController.isSupported else { return .unsupported }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard !Task.isCancelled else { return .unavailable }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return .unavailable }
            guard granted else {
                return AVCaptureDevice.authorizationStatus(for: .video) == .restricted ? .restricted : .denied
            }
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .unavailable
        }

        return DataScannerViewController.isAvailable ? .ready : .unavailable
    }
}

public enum BarcodeCameraFailure: Equatable, Sendable {
    case couldNotStart
    case becameUnavailable
}

/// One scan session. Mount after `.ready`, and remove on Cancel, detection, failure,
/// scope exit, disappearance, or backgrounding. Give each new session its own view identity.
@MainActor
public struct BarcodeCameraView: UIViewControllerRepresentable {
    @Environment(\.scenePhase) private var scenePhase

    private let hint: String
    private let accessibilityLabel: String
    private let onDetected: @MainActor (String) -> Void
    private let onFailure: @MainActor (BarcodeCameraFailure) -> Void

    public init(
        hint: String,
        accessibilityLabel: String,
        onDetected: @escaping @MainActor (String) -> Void,
        onFailure: @escaping @MainActor (BarcodeCameraFailure) -> Void,
    ) {
        self.hint = hint
        self.accessibilityLabel = accessibilityLabel
        self.onDetected = onDetected
        self.onFailure = onFailure
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(scenePhase: scenePhase, onDetected: onDetected, onFailure: onFailure)
    }

    public func makeUIViewController(context: Context) -> UIViewController {
        context.coordinator.makePreview()
    }

    public func updateUIViewController(_: UIViewController, context: Context) {
        context.coordinator.onDetected = onDetected
        context.coordinator.onFailure = onFailure
        context.coordinator.setScenePhase(scenePhase)
    }

    public static func dismantleUIViewController(_: UIViewController, coordinator: Coordinator) {
        coordinator.stop()
    }

    /// The inline scanner, including its SwiftUI framing guide and hint.
    public var framedPreview: some View {
        VStack(spacing: Spacing.s) {
            frame(height: 220)
                .frame(maxWidth: .infinity)
                .background(.black)
                .clipShape(.rect(cornerRadius: CornerRadius.control))
                .overlay {
                    Capsule()
                        .fill(.white)
                        .frame(maxWidth: 280)
                        .frame(height: 2)
                        .padding(.horizontal, Spacing.xxl)
                        .shadow(color: .black, radius: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityRepresentation {
                    Image(systemName: "camera")
                        .accessibilityLabel(Text(accessibilityLabel))
                        .accessibilityAddTraits(.isImage)
                }

            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @MainActor
    public final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        fileprivate var onDetected: @MainActor (String) -> Void
        fileprivate var onFailure: @MainActor (BarcodeCameraFailure) -> Void

        private let clock = ContinuousClock()
        private var confirmation = BarcodeConfirmation()
        private var sessionStart: ContinuousClock.Instant?
        private var scanner: DataScannerViewController?
        private var scenePhase: ScenePhase
        private var isVisible = false
        private var isFinished = false

        fileprivate init(
            scenePhase: ScenePhase,
            onDetected: @escaping @MainActor (String) -> Void,
            onFailure: @escaping @MainActor (BarcodeCameraFailure) -> Void,
        ) {
            self.scenePhase = scenePhase
            self.onDetected = onDetected
            self.onFailure = onFailure
        }

        fileprivate func makePreview() -> UIViewController {
            let scanner = DataScannerViewController(
                // EAN-13 also covers UPC-A.
                recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8, .upce])],
                qualityLevel: .balanced,
                recognizesMultipleItems: false,
                isHighFrameRateTrackingEnabled: false,
                isPinchToZoomEnabled: false,
                isGuidanceEnabled: false,
                isHighlightingEnabled: true,
            )
            scanner.delegate = self
            self.scanner = scanner
            return PreviewHost(preview: scanner, coordinator: self)
        }

        fileprivate func setScenePhase(_ phase: ScenePhase) {
            guard scenePhase != phase else { return }
            scenePhase = phase
            if phase == .background {
                stop()
            } else if phase == .active {
                scheduleStart()
            }
        }

        private func didAppear() {
            isVisible = true
            scheduleStart()
        }

        private func willDisappear() {
            // A cancelled interactive Back may return to this very same preview.
            // Pause capture and discard the candidate, but keep the session resumable.
            isVisible = false
            guard sessionStart != nil else { return }
            sessionStart = nil
            confirmation.reset()
            scanner?.stopScanning()
        }

        private func scheduleStart() {
            // Leave SwiftUI's update pass before starting; start can report a failure.
            Task { @MainActor [weak self] in
                self?.startIfReady()
            }
        }

        private func startIfReady() {
            guard !isFinished, isVisible, scenePhase == .active, sessionStart == nil, let scanner else { return }
            sessionStart = clock.now
            do {
                try scanner.startScanning()
            } catch {
                fail(.couldNotStart)
            }
        }

        fileprivate func stop() {
            guard !isFinished else { return }
            isFinished = true
            sessionStart = nil
            confirmation.reset()
            scanner?.delegate = nil
            scanner?.stopScanning()
            scanner = nil
        }

        public func dataScanner(
            _: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems _: [RecognizedItem],
        ) {
            observe(addedItems)
        }

        public func dataScanner(
            _: DataScannerViewController,
            didUpdate updatedItems: [RecognizedItem],
            allItems _: [RecognizedItem],
        ) {
            observe(updatedItems)
        }

        public func dataScanner(
            _: DataScannerViewController,
            becameUnavailableWithError _: DataScannerViewController.ScanningUnavailable,
        ) {
            guard isVisible else { return }
            fail(.becameUnavailable)
        }

        private func observe(_ items: [RecognizedItem]) {
            guard !isFinished, scenePhase == .active, let sessionStart else { return }
            let elapsed = sessionStart.duration(to: clock.now)
            for case let .barcode(barcode) in items {
                guard let payload = barcode.payloadStringValue,
                      let code = confirmation.observe(payload, at: elapsed)
                else { continue }
                stop()
                onDetected(code)
                return
            }
        }

        private func fail(_ failure: BarcodeCameraFailure) {
            guard !isFinished else { return }
            stop()
            onFailure(failure)
        }

        private final class PreviewHost: UIViewController {
            private let preview: UIViewController
            private weak var coordinator: Coordinator?

            init(preview: UIViewController, coordinator: Coordinator) {
                self.preview = preview
                self.coordinator = coordinator
                super.init(nibName: nil, bundle: nil)
            }

            @available(*, unavailable)
            required init?(coder _: NSCoder) {
                nil
            }

            override func viewDidLoad() {
                super.viewDidLoad()
                addChild(preview)
                preview.view.frame = view.bounds
                preview.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                preview.view.accessibilityElementsHidden = true
                view.addSubview(preview.view)
                preview.didMove(toParent: self)
            }

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                coordinator?.didAppear()
            }

            override func viewWillDisappear(_ animated: Bool) {
                super.viewWillDisappear(animated)
                coordinator?.willDisappear()
            }
        }
    }
}
