import CalCoCore
import PhotosUI
import SwiftUI

struct ChatPhotoThumbnail: View {
    @Environment(AppCore.self) private var core
    let id: String
    let label: String

    var body: some View {
        Group {
            if let image = core.device.photos[id].flatMap({ UIImage(data: $0.thumbnail) }) {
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

/// The plus button: take or choose photos, or scan a barcode.
struct ChatAddMenu: View {
    let view: ChatAttachmentsView
    let supportsImages: Bool
    let isDisabled: Bool
    let send: (ChatAttachmentsEvent) -> Void
    @State private var isPickerPresented = false
    @State private var isCameraPresented = false

    var body: some View {
        Menu {
            if supportsImages {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button(String(localized: "assistant.photos.take"), systemImage: "camera") {
                        isCameraPresented = true
                    }
                    .disabled(!view.canAddPhotos)
                    .accessibilityIdentifier("chat.photos.take")
                }
                Button(String(localized: "assistant.photos.choose"), systemImage: "photo.on.rectangle") {
                    isPickerPresented = true
                }
                .disabled(!view.canAddPhotos)
                .accessibilityIdentifier("chat.photos.choose")
            }
            Button(String(localized: "chat.add.barcode"), systemImage: "barcode.viewfinder") {
                send(.scanBarcode)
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
            room: view.photoRoom, isPickerPresented: $isPickerPresented,
            isCameraPresented: $isCameraPresented, send: send,
        ))
        .sheet(isPresented: Binding(
            get: { view.entry != nil },
            set: {
                if !$0, view.entry != nil {
                    send(.cancelEntry)
                }
            },
        )) {
            if let entry = view.entry {
                ChatBarcodeEntry(entry: entry, send: send)
            }
        }
    }
}

/// The photo choices as plain buttons, for a reply that asks for a photo.
struct ChatPhotoButtons: View {
    let view: ChatAttachmentsView
    let send: (ChatAttachmentsEvent) -> Void
    @State private var isPickerPresented = false
    @State private var isCameraPresented = false

    var body: some View {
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
            room: view.photoRoom, isPickerPresented: $isPickerPresented,
            isCameraPresented: $isCameraPresented, send: send,
        ))
    }
}

private struct PhotoSources: ViewModifier {
    @Environment(AppCore.self) private var core
    let room: UInt32
    @Binding var isPickerPresented: Bool
    @Binding var isCameraPresented: Bool
    let send: (ChatAttachmentsEvent) -> Void
    @State private var pickedItems: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPickerPresented,
                selection: $pickedItems,
                maxSelectionCount: max(1, Int(room)),
                matching: .images,
            )
            .onChange(of: pickedItems) { _, items in
                guard !items.isEmpty else { return }
                pickedItems = []
                choose(items.map { item in
                    {
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            throw AssistantPhotoError.unreadable
                        }
                        return data
                    }
                })
            }
            .fullScreenCover(isPresented: $isCameraPresented) {
                CameraCapture(
                    onCapture: { data in
                        isCameraPresented = false
                        choose([{ data }])
                    },
                    onCancel: { isCameraPresented = false },
                )
                .ignoresSafeArea()
            }
    }

    private func choose(_ sources: [DeviceEffects.PhotoSource]) {
        core.device.choosePhotos(sources)
        send(.photosChosen(count: UInt32(sources.count)))
    }
}

/// What is attached, above the message field.
struct ChatAttachmentTray: View {
    let view: ChatAttachmentsView
    let isDisabled: Bool
    let send: (ChatAttachmentsEvent) -> Void

    var body: some View {
        if let problem = view.problem {
            Notice(message: problem, tone: .error, messageIdentifier: "chat.photos.error")
        }
        if view.preparing {
            ContentState(
                kind: .loading(message: String(localized: "assistant.photos.processing")), placement: .row,
            )
            .font(.footnote)
            .accessibilityIdentifier("chat.photos.processing")
        }
        if !view.photos.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(Array(view.photos.enumerated()), id: \.element) { index, photo in
                        ZStack(alignment: .topTrailing) {
                            ChatPhotoThumbnail(id: photo, label: String(
                                format: String(localized: "assistant.photos.item"), index + 1, view.photos.count,
                            ))
                            removeButton(
                                String(localized: "assistant.photos.remove"),
                                identifier: "chat.photos.remove.\(index)",
                            ) { send(.removePhoto(photo)) }
                        }
                    }
                }
            }
        }
        if let barcode = view.barcode {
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
                    send(.removeBarcode)
                }
            }
            .padding(.leading, Spacing.m)
            .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.control))
        }
    }

    private func removeButton(_ label: String, identifier: String, action: @escaping () -> Void) -> some View {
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
private struct ChatBarcodeEntry: View {
    @Environment(AppCore.self) private var core
    @Environment(\.scenePhase) private var scenePhase
    let entry: EntryView
    let send: (ChatAttachmentsEvent) -> Void

    private var isScanning: Bool {
        switch entry.scanner {
        case .starting, .scanning: true
        default: false
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    BarcodeCameraSection(scanner: entry.scanner)
                    if !isScanning {
                        Button {
                            send(.scanBarcode)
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
                                get: { entry.text },
                                set: {
                                    // The field writes once more as the sheet closes.
                                    if $0 != entry.text {
                                        send(.entry($0))
                                    }
                                },
                            ))
                            .keyboardType(.asciiCapableNumberPad)
                            .monospacedDigit()
                            .padding(Spacing.m)
                            .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.control))
                            .accessibilityIdentifier("chat.scanner.field")
                            Button(String(localized: "chat.scanner.use")) { send(.submitEntry) }
                                .buttonStyle(.borderedProminent)
                                .disabled(entry.text.isEmpty)
                                .accessibilityIdentifier("chat.scanner.use")
                        }
                    }
                    if let error = entry.error {
                        Notice(message: error, tone: .error, messageIdentifier: "chat.scanner.error")
                    }
                }
                .padding()
            }
            .background(FamilyPalette.paper)
            .navigationTitle(String(localized: "search.scanner.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "diary.common.cancel")) { send(.cancelEntry) }
                        .accessibilityIdentifier("chat.scanner.cancel")
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, isScanning {
                send(.scanner(.stopped))
            }
        }
    }
}
