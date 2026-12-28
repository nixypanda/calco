import ComposableArchitecture
import Foundation
import PhotosUI
import SwiftUI
import UIKit

/// The photos and barcode waiting to go with the next chat message.
@Reducer
public struct ChatAttachments {
    public struct ScannedBarcode: Equatable, Sendable {
        public let code: String
        /// Nil until, or unless, CalCo knows the product.
        public var name: String?
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        let sessionGeneration: UInt64
        public var photos: [AssistantPhoto] = []
        public var barcode: ScannedBarcode?
        public var photoError: String?
        public var processingID: UUID?
        /// Photos in messages already sent, which count towards the chat's limit.
        public var sentPhotoCount = 0
        @Presents public var scanner: BarcodeScan.State?

        init(sessionGeneration: UInt64) {
            self.sessionGeneration = sessionGeneration
        }

        public var isEmpty: Bool {
            photos.isEmpty && barcode == nil
        }

        public var remainingPhotos: Int {
            max(0, min(
                AssistantPhotoLimits.maxPerMessage - photos.count,
                AssistantPhotoLimits.maxPerChat - sentPhotoCount - photos.count,
            ))
        }

        public var canAddPhotos: Bool {
            processingID == nil && remainingPhotos > 0
        }

        mutating func clear() {
            photos = []
            barcode = nil
            photoError = nil
        }
    }

    public enum Action: Equatable, Sendable {
        case photoTaken(Data)
        case photosPicked([PhotosPickerItem])
        case photosProcessed(UUID, AssistantPhotoProcessingOutcome)
        case photoRemoved(UUID)
        case scanTapped
        case scanner(PresentationAction<BarcodeScan.Action>)
        case productNamed(code: String, name: String)
        case barcodeRemoved
    }

    enum CancelID {
        case photos
        case productName
    }

    @Dependency(\.assistantPhotoProcessor) private var photoProcessor
    @Dependency(\.barcodeClient) private var barcodeClient
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .photoTaken(data):
                return process(&state, count: 1) { .success([data]) }

            case let .photosPicked(items):
                return process(&state, count: items.count) { [photoProcessor] in
                    var loaded: [Data] = []
                    for item in items {
                        try Task.checkCancellation()
                        do {
                            try await loaded.append(photoProcessor.loadPickerItem(item))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            continue
                        }
                    }
                    return loaded.count == items.count ? .success(loaded) : .partial(loaded)
                }

            case let .photosProcessed(id, outcome):
                guard id == state.processingID else { return .none }
                state.processingID = nil
                switch outcome {
                case let .success(photos):
                    state.photos += photos.prefix(state.remainingPhotos)
                case let .partial(photos):
                    state.photos += photos.prefix(state.remainingPhotos)
                    state.photoError = AssistantPhotoError.unreadable.message
                case let .failure(error):
                    state.photoError = error.message
                }
                return .none

            case let .photoRemoved(id):
                state.photos.removeAll { $0.id == id }
                state.photoError = nil
                return .none

            case .scanTapped:
                state.scanner = BarcodeScan.State(
                    sessionGeneration: state.sessionGeneration, onlyCaptures: true,
                )
                return .none

            case let .scanner(.presented(.delegate(.captured(code)))):
                state.scanner = nil
                state.barcode = ScannedBarcode(code: code)
                return .run { [barcodeClient] send in
                    // The number is enough to ask with, so a failed lookup is not an error here.
                    guard let product = try? await barcodeClient.lookup(code).product else { return }
                    await send(.productNamed(code: code, name: product.name))
                }
                .cancellable(id: CancelID.productName, cancelInFlight: true)

            case let .productNamed(code, name):
                if state.barcode?.code == code {
                    state.barcode?.name = name
                }
                return .none

            case .barcodeRemoved:
                state.barcode = nil
                return .cancel(id: CancelID.productName)

            case .scanner:
                return .none
            }
        }
        .ifLet(\.$scanner, action: \.scanner) {
            BarcodeScan()
        }
    }

    private enum Loaded: Sendable {
        case success([Data])
        case partial([Data])
    }

    private func process(
        _ state: inout State,
        count: Int,
        load: @escaping @Sendable () async throws -> Loaded,
    ) -> Effect<Action> {
        guard state.processingID == nil, count > 0 else { return .none }
        guard count <= state.remainingPhotos else {
            state.photoError = AssistantPhotoError.tooMany.message
            return .none
        }
        let id = uuid()
        state.processingID = id
        state.photoError = nil
        return .run { [photoProcessor] send in
            let outcome: AssistantPhotoProcessingOutcome
            do {
                switch try await load() {
                case let .success(data):
                    outcome = try await .success(photoProcessor.process(data))
                case let .partial(data):
                    outcome = try await .partial(photoProcessor.process(data))
                }
            } catch is CancellationError {
                return
            } catch {
                outcome = .failure(error as? AssistantPhotoError ?? .unreadable)
            }
            await send(.photosProcessed(id, outcome))
        }
        .cancellable(id: CancelID.photos, cancelInFlight: true)
    }
}

/// A photo as a small square. Tapping does nothing; it only shows what was sent.
struct ChatPhotoThumbnail: View {
    let photo: AssistantPhoto
    let label: String

    var body: some View {
        Group {
            if let image = UIImage(data: photo.thumbnail) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.secondary.opacity(0.2)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.small))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isImage)
    }
}

public extension ChatAttachments {
    /// The plus button: take or choose photos, or scan a barcode.
    struct AddMenu: View {
        @Bindable var store: StoreOf<ChatAttachments>
        let supportsImages: Bool
        let isDisabled: Bool
        @SwiftUI.State private var isPickerPresented = false
        @SwiftUI.State private var isCameraPresented = false

        public var body: some View {
            Menu {
                if supportsImages {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button(String(localized: "assistant.photos.take"), systemImage: "camera") {
                            isCameraPresented = true
                        }
                        .disabled(!store.canAddPhotos)
                        .accessibilityIdentifier("chat.photos.take")
                    }
                    Button(String(localized: "assistant.photos.choose"), systemImage: "photo.on.rectangle") {
                        isPickerPresented = true
                    }
                    .disabled(!store.canAddPhotos)
                    .accessibilityIdentifier("chat.photos.choose")
                }
                Button(String(localized: "chat.add.barcode"), systemImage: "barcode.viewfinder") {
                    store.send(.scanTapped)
                }
                .accessibilityIdentifier("chat.barcode.scan")
            } label: {
                Image(systemName: "plus")
                    .fontWeight(.semibold)
                    .frame(width: 48, height: FloatingBar.fieldHeight)
                    .contentShape(Rectangle())
            }
            .disabled(isDisabled)
            .accessibilityLabel(String(localized: "chat.add"))
            .accessibilityIdentifier("chat.add")
            .modifier(PhotoSources(
                store: store, isPickerPresented: $isPickerPresented, isCameraPresented: $isCameraPresented,
            ))
            .sheet(item: $store.scope(state: \.scanner, action: \.scanner)) { scanner in
                Scanner(store: scanner)
            }
        }
    }

    /// The photo choices as plain buttons, for a reply that asks for a photo.
    struct PhotoButtons: View {
        let store: StoreOf<ChatAttachments>
        @SwiftUI.State private var isPickerPresented = false
        @SwiftUI.State private var isCameraPresented = false

        public var body: some View {
            HStack(spacing: Spacing.s) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    UiActionButton(action: UiAction(
                        String(localized: "assistant.photos.take"), identifier: "chat.prompt.take",
                        systemImage: "camera",
                    ) { isCameraPresented = true })
                }
                UiActionButton(action: UiAction(
                    String(localized: "assistant.photos.choose"),
                    identifier: "chat.prompt.choose",
                    systemImage: "photo.on.rectangle",
                ) { isPickerPresented = true })
            }
            .modifier(PhotoSources(
                store: store, isPickerPresented: $isPickerPresented, isCameraPresented: $isCameraPresented,
            ))
        }
    }

    private struct PhotoSources: ViewModifier {
        let store: StoreOf<ChatAttachments>
        @Binding var isPickerPresented: Bool
        @Binding var isCameraPresented: Bool
        @SwiftUI.State private var pickedItems: [PhotosPickerItem] = []

        func body(content: Content) -> some View {
            content
                .photosPicker(
                    isPresented: $isPickerPresented,
                    selection: $pickedItems,
                    maxSelectionCount: max(1, store.remainingPhotos),
                    matching: .images,
                )
                .onChange(of: pickedItems) { _, items in
                    guard !items.isEmpty else { return }
                    pickedItems = []
                    store.send(.photosPicked(items))
                }
                .fullScreenCover(isPresented: $isCameraPresented) {
                    CameraCapture(
                        onCapture: { data in
                            isCameraPresented = false
                            store.send(.photoTaken(data))
                        },
                        onCancel: { isCameraPresented = false },
                    )
                    .ignoresSafeArea()
                }
        }
    }

    /// What is attached, above the message field.
    struct Tray: View {
        let store: StoreOf<ChatAttachments>
        let isDisabled: Bool

        public var body: some View {
            if let error = store.photoError {
                Notice(message: error, tone: .error, messageIdentifier: "chat.photos.error")
            }
            if store.processingID != nil {
                ContentState(
                    kind: .loading(message: String(localized: "assistant.photos.processing")), placement: .row,
                )
                .font(.footnote)
                .accessibilityIdentifier("chat.photos.processing")
            }
            if !store.photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        ForEach(Array(store.photos.enumerated()), id: \.element.id) { index, photo in
                            thumbnail(photo, index: index)
                        }
                    }
                }
            }
            if let barcode = store.barcode {
                HStack(spacing: Spacing.s) {
                    Image(systemName: "barcode").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(verbatim: barcode.name ?? barcode.code)
                        if barcode.name != nil {
                            Text(verbatim: barcode.code)
                                .numeral(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chat.barcode")
                    Spacer(minLength: Spacing.s)
                    removeButton(String(localized: "chat.barcode.remove"), identifier: "chat.barcode.remove") {
                        store.send(.barcodeRemoved)
                    }
                }
                .padding(.leading, Spacing.m)
                .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.control))
            }
        }

        private func thumbnail(_ photo: AssistantPhoto, index: Int) -> some View {
            ZStack(alignment: .topTrailing) {
                ChatPhotoThumbnail(photo: photo, label: String(
                    format: String(localized: "assistant.photos.item"), index + 1, store.photos.count,
                ))
                removeButton(
                    String(localized: "assistant.photos.remove"), identifier: "chat.photos.remove.\(index)",
                ) { store.send(.photoRemoved(photo.id)) }
            }
        }

        private func removeButton(
            _ label: String, identifier: String, action: @escaping () -> Void,
        ) -> some View {
            Button(action: action) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.7))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
        }
    }

    /// Reads one barcode, by camera or by hand.
    internal struct Scanner: View {
        let store: StoreOf<BarcodeScan>
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase

        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        BarcodeCameraSection(camera: store.camera) { store.send($0) }
                        if !store.isScanning {
                            Button {
                                store.send(.scanTapped)
                            } label: {
                                Label(String(localized: "barcode.scan"), systemImage: "barcode.viewfinder")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("chat.scanner.scan")
                        }
                        VStack(alignment: .leading, spacing: Spacing.s) {
                            Text(String(localized: "chat.scanner.type"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            HStack(spacing: Spacing.s) {
                                TextField(String(localized: "barcode.field"), text: Binding(
                                    get: { store.barcodeInput },
                                    set: {
                                        // The field writes once more as the sheet closes.
                                        if $0 != store.barcodeInput {
                                            store.send(.barcodeChanged($0))
                                        }
                                    },
                                ))
                                .keyboardType(.asciiCapableNumberPad)
                                .monospacedDigit()
                                .padding(Spacing.m)
                                .background(
                                    FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.control),
                                )
                                .accessibilityIdentifier("chat.scanner.field")
                                Button(String(localized: "chat.scanner.use")) { store.send(.lookupSubmitted) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(store.barcodeInput.isEmpty)
                                    .accessibilityIdentifier("chat.scanner.use")
                            }
                        }
                        if case let .invalid(error) = store.lookup {
                            Notice(message: error.message, tone: .error, messageIdentifier: "chat.scanner.error")
                        }
                    }
                    .padding()
                }
                .background(FamilyPalette.paper)
                .navigationTitle(String(localized: "search.scanner.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) { dismiss() }
                            .accessibilityIdentifier("chat.scanner.cancel")
                    }
                }
            }
            .task { store.send(.scanTapped) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    store.send(.backgrounded)
                }
            }
        }
    }
}
