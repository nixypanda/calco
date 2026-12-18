@testable import CalCo
import ComposableArchitecture
import PhotosUI
import SwiftUI
import UIKit
import XCTest

@MainActor
final class FoodAssistantPhotosTests: XCTestCase {
    private let generation: UInt64 = 42

    private var enabledImages: FoodAssistant.Status {
        .enabled(AssistantStatus(enabled: true, supportsImages: true))
    }

    private var enabledTextOnly: FoodAssistant.Status {
        .enabled(AssistantStatus(enabled: true, supportsImages: false))
    }

    private func photo(index: Int, bytes: Int = 16) -> AssistantPhoto {
        AssistantPhoto(
            id: UUID(index),
            jpegData: Data(
                repeating: UInt8(truncatingIfNeeded: index + 1),
                count: bytes,
            ),
            thumbnail: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        )
    }

    private func tinyPNG() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format)
        let image = renderer.image { context in
            context.cgContext.setFillColor(UIColor.red.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func conversation(_ text: String = "hello") throws -> AssistantConversation {
        try AssistantConversation(turns: [.init(role: .user, text: text)])
    }

    private func draftPayload() -> AssistantFoodDraftPayload {
        AssistantFoodDraftPayload(
            name: "Oats",
            nutrients: [
                .init(code: "ENERGY_KCAL", amountPer100g: "380"),
                .init(code: "PROTEIN_G", amountPer100g: "10"),
                .init(code: "CARBS_G", amountPer100g: "60"),
                .init(code: "FAT_G", amountPer100g: "8"),
            ],
            servings: [],
        )
    }

    private func reviewed() throws -> AssistantReviewedDraft {
        try AssistantReviewedDraft(
            purpose: .customFood,
            assistantMessage: "Review before saving.",
            draft: draftPayload(),
            suggestedLog: nil,
            warnings: [],
        )
    }

    private func processorReturning(
        _ photos: [AssistantPhoto],
        inputs: LockIsolated<[[Data]]>? = nil,
        calls: LockIsolated<Int>? = nil,
    ) -> AssistantPhotoProcessor {
        AssistantPhotoProcessor(process: { datas in
            calls?.withValue { $0 += 1 }
            inputs?.withValue { $0.append(datas) }
            return photos
        })
    }

    private func makeStore(
        state: FoodAssistant.State,
        processor: AssistantPhotoProcessor? = nil,
        client: FoodAssistant.Client = FoodAssistant.Client(
            status: { AssistantStatus(enabled: true, supportsImages: true) },
            requestDraft: { _, _, _ in .needsClarification(assistantMessage: "unused") },
        ),
    ) -> TestStore<FoodAssistant.State, FoodAssistant.Action> {
        TestStore(initialState: state) {
            FoodAssistant()
        } withDependencies: {
            $0.uuid = .incrementing
            if let processor {
                $0.assistantPhotoProcessor = processor
            }
            $0.assistantClient = client
        }
    }

    func testSupportsImagesRequiresEnabledStatusWithFlag() {
        var state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: .enabled(AssistantStatus(enabled: true, supportsImages: true)),
        )
        XCTAssertTrue(state.supportsImages)

        state.status = .enabled(AssistantStatus(enabled: true, supportsImages: false))
        XCTAssertFalse(state.supportsImages)

        let otherStatuses: [FoodAssistant.Status] = [
            .idle,
            .loading(requestID: UUID(0)),
            .disabled,
            .failed(.networkUnavailable),
        ]
        for status in otherStatuses {
            state.status = status
            XCTAssertFalse(state.supportsImages)
        }
    }

    func testCanAddPhotosTruthTable() throws {
        func state(
            status: FoodAssistant.Status,
            photos: [AssistantPhoto] = [],
            photoProcessingID: UUID? = nil,
            request: FoodAssistant.Request = .idle,
            photoError: String? = nil,
        ) -> FoodAssistant.State {
            FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: status,
                request: request,
                photos: photos,
                photoError: photoError,
                photoProcessingID: photoProcessingID,
            )
        }

        XCTAssertFalse(state(status: .idle).canAddPhotos)
        XCTAssertFalse(state(status: .disabled).canAddPhotos)
        XCTAssertFalse(state(status: .failed(.networkUnavailable)).canAddPhotos)
        XCTAssertFalse(state(status: enabledTextOnly).canAddPhotos)
        XCTAssertTrue(state(status: enabledImages).canAddPhotos)
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let photo2 = photo(index: 2)
        let photo3 = photo(index: 3)
        XCTAssertTrue(state(status: enabledImages, photos: [photo0, photo1, photo2]).canAddPhotos)
        XCTAssertFalse(state(status: enabledImages, photos: [photo0, photo1, photo2, photo3]).canAddPhotos)
        XCTAssertFalse(state(status: enabledImages, photoProcessingID: UUID(9)).canAddPhotos)
        let sending = try FoodAssistant.Request.sending(
            requestID: UUID(0),
            conversation: conversation(),
            pendingUserMessageID: nil,
            pendingComposerText: nil,
        )
        XCTAssertFalse(state(status: enabledImages, request: sending).canAddPhotos)
        XCTAssertTrue(state(status: enabledImages, photoError: "old").canAddPhotos)
    }

    func testCanSendRequiresTextAndBlocksWhileProcessing() throws {
        let photo0 = photo(index: 0)
        var state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            composerText: "hello",
            photos: [photo0],
        )
        XCTAssertTrue(state.canSend)

        state.composerText = "   "
        XCTAssertFalse(state.canSend, "Photos alone never satisfy the text requirement.")

        state.composerText = "hello"
        state.photoProcessingID = UUID(9)
        XCTAssertFalse(state.canSend)

        state.photoProcessingID = nil
        state.request = try .sending(
            requestID: UUID(0),
            conversation: conversation(),
            pendingUserMessageID: nil,
            pendingComposerText: nil,
        )
        XCTAssertFalse(state.canSend)

        state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledTextOnly,
            composerText: "hello",
        )
        XCTAssertTrue(state.canSend)
    }

    func testCanStartOverTrueWithOnlyPhotos() async {
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: [photo(index: 0)],
        )
        XCTAssertTrue(state.messages.isEmpty)
        XCTAssertTrue(state.composerText.isEmpty)
        XCTAssertEqual(state.draft, .none)
        XCTAssertTrue(state.canStartOver)

        var emptyState = state
        emptyState.photos = []
        XCTAssertFalse(emptyState.canStartOver)

        let store = makeStore(state: state)
        await store.send(.requestStartOver) {
            $0.startOverConfirmation = .pending(messages: [], draft: nil)
        }
        await store.send(.cancelStartOver) {
            $0.startOverConfirmation = nil
        }
    }

    func testPhotoDataSelectedRunsProcessorAndAppendsOnSuccess() async {
        let existing = photo(index: 0)
        let newPhoto = photo(index: 1)
        let inputs = LockIsolated<[[Data]]>([])
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: [existing],
            photoError: "old error",
        )
        let store = makeStore(
            state: state,
            processor: processorReturning([newPhoto], inputs: inputs),
        )

        await store.send(.photoDataSelected([Data([0xAA, 0xBB]), Data([0xCC])])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await store.receive(.photosProcessed(UUID(0), .success([newPhoto]))) {
            $0.photoProcessingID = nil
            $0.photos = [existing, newPhoto]
        }
        XCTAssertNil(store.state.photoError)
        XCTAssertNil(store.state.photoProcessingID)
        XCTAssertEqual(store.state.photos, [existing, newPhoto])
        XCTAssertEqual(inputs.value, [[Data([0xAA, 0xBB]), Data([0xCC])]])
        await store.finish()
    }

    func testPhotoDataSelectedRejectsSelectionThatExceedsCountLimit() async {
        let existing = [photo(index: 0), photo(index: 1), photo(index: 2)]
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: existing,
        )
        let store = makeStore(
            state: state,
            processor: AssistantPhotoProcessor(process: { _ in
                XCTFail("processor must not run")
                return []
            }),
        )
        await store.send(.photoDataSelected([Data([1]), Data([2])])) {
            $0.photoError = AssistantPhotoError.tooMany.message
        }
        await store.finish()
        XCTAssertEqual(store.state.photos, existing)
        XCTAssertNil(store.state.photoProcessingID)
        XCTAssertEqual(store.state.photoError, AssistantPhotoError.tooMany.message)

        let emptyStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(process: { _ in
                XCTFail("processor must not run")
                return []
            }),
        )
        await emptyStore.send(
            .photoDataSelected([Data([0]), Data([1]), Data([2]), Data([3]), Data([4])]),
        ) {
            $0.photoError = AssistantPhotoError.tooMany.message
        }
        await emptyStore.finish()
        XCTAssertEqual(emptyStore.state.photoError, AssistantPhotoError.tooMany.message)
        XCTAssertTrue(emptyStore.state.photos.isEmpty)
    }

    func testPhotoDataSelectedIgnoredForEmptyInputUnsupportedOrBusy() async throws {
        let failingProcessor = AssistantPhotoProcessor(process: { _ in
            XCTFail("processor must not run")
            return []
        })
        let photo0 = photo(index: 0)

        let textOnlyStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledTextOnly,
            ),
            processor: failingProcessor,
        )
        await textOnlyStore.send(.photoDataSelected([Data([1])]))
        await textOnlyStore.finish()
        XCTAssertEqual(textOnlyStore.state.status, enabledTextOnly)
        XCTAssertTrue(textOnlyStore.state.photos.isEmpty)
        XCTAssertNil(textOnlyStore.state.photoProcessingID)
        XCTAssertNil(textOnlyStore.state.photoError)

        let busyStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [photo0],
                photoProcessingID: UUID(9),
            ),
            processor: failingProcessor,
        )
        await busyStore.send(.photoDataSelected([Data([1])]))
        await busyStore.finish()
        XCTAssertEqual(busyStore.state.photoProcessingID, UUID(9))
        XCTAssertEqual(busyStore.state.photos, [photo0])

        let emptyInputStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: failingProcessor,
        )
        await emptyInputStore.send(.photoDataSelected([]))
        await emptyInputStore.finish()
        XCTAssertTrue(emptyInputStore.state.photos.isEmpty)
        XCTAssertNil(emptyInputStore.state.photoProcessingID)
        XCTAssertNil(emptyInputStore.state.photoError)

        let sending = try FoodAssistant.Request.sending(
            requestID: UUID(0),
            conversation: conversation(),
            pendingUserMessageID: nil,
            pendingComposerText: nil,
        )
        let sendingStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                request: sending,
                photos: [photo0],
            ),
            processor: failingProcessor,
        )
        await sendingStore.send(.photoDataSelected([Data([1])]))
        await sendingStore.finish()
        XCTAssertEqual(sendingStore.state.request, sending)
        XCTAssertEqual(sendingStore.state.photos, [photo0])
        XCTAssertNil(sendingStore.state.photoProcessingID)
    }

    func testPhotoPickerItemsSelectedLoadsProcessesAndBlocksSend() async {
        let newPhoto = photo(index: 1)
        let loaded = LockIsolated<[String]>([])
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                composerText: "hello",
            ),
            processor: AssistantPhotoProcessor(
                process: { datas in
                    XCTAssertEqual(datas, [Data([0xAA]), Data([0xBB])])
                    return [newPhoto]
                },
                loadPickerItem: { item in
                    let identifier = item.itemIdentifier ?? ""
                    loaded.withValue { $0.append(identifier) }
                    return identifier == "item-1" ? Data([0xAA]) : Data([0xBB])
                },
            ),
        )
        await store.send(.photoPickerItemsSelected([
            PhotosPickerItem(itemIdentifier: "item-1"),
            PhotosPickerItem(itemIdentifier: "item-2"),
        ])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        XCTAssertFalse(store.state.canSend, "A pending picker load must block send.")
        XCTAssertFalse(store.state.canAddPhotos, "A pending picker load must block adding more.")
        await store.receive(.photosProcessed(UUID(0), .success([newPhoto]))) {
            $0.photoProcessingID = nil
            $0.photos = [newPhoto]
        }
        XCTAssertEqual(loaded.value, ["item-1", "item-2"])
        XCTAssertTrue(store.state.canSend)
        await store.finish()
    }

    func testPhotoPickerItemsSelectedAllLoadFailuresReportUnreadable() async {
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(
                process: { _ in
                    XCTFail("processor must not run when every item fails to load")
                    return []
                },
                loadPickerItem: { _ in throw AssistantPhotoError.unreadable },
            ),
        )
        await store.send(.photoPickerItemsSelected([
            PhotosPickerItem(itemIdentifier: "item-1"),
            PhotosPickerItem(itemIdentifier: "item-2"),
        ])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await store.receive(.photosProcessed(UUID(0), .failure(.unreadable))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.unreadable.message
        }
        XCTAssertTrue(store.state.photos.isEmpty)
        await store.finish()
    }

    func testPhotoPickerItemsSelectedPartialLoadFailureKeepsLoadedPhotosAndReportsError() async {
        let newPhoto = photo(index: 0)
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(
                process: { datas in
                    XCTAssertEqual(datas, [Data([0xAA])])
                    return [newPhoto]
                },
                loadPickerItem: { item in
                    if item.itemIdentifier == "bad" {
                        throw AssistantPhotoError.unreadable
                    }
                    return Data([0xAA])
                },
            ),
        )
        await store.send(.photoPickerItemsSelected([
            PhotosPickerItem(itemIdentifier: "good"),
            PhotosPickerItem(itemIdentifier: "bad"),
        ])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await store.receive(.photosProcessed(UUID(0), .partial([newPhoto]))) {
            $0.photoProcessingID = nil
            $0.photos = [newPhoto]
            $0.photoError = AssistantPhotoError.unreadable.message
        }
        XCTAssertEqual(store.state.photos, [newPhoto])
        await store.finish()
    }

    func testStartOverDuringPickerLoadCancelsWithoutDeliveringPhotosProcessed() async {
        let msg = AssistantTranscriptMessage(id: 0, role: .user, text: "hello")
        let gate = HangingGate<Data>()
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                messages: [msg],
                startOverConfirmation: .pending(messages: [msg], draft: nil),
                nextMessageID: 1,
            ),
            processor: AssistantPhotoProcessor(
                process: { _ in
                    XCTFail("process must not run once the picker load is cancelled")
                    return []
                },
                loadPickerItem: { _ in try await gate.hold(Data([0xAA])) },
            ),
        )
        await store.send(.photoPickerItemsSelected([
            PhotosPickerItem(itemIdentifier: "item-1"),
        ])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await gate.waitForEntry()
        await store.send(.confirmStartOver) {
            $0.startOverConfirmation = nil
            $0.messages = []
            $0.composerText = ""
            $0.composerError = nil
            $0.draft = .none
            $0.nextMessageID = 0
            $0.photos = []
            $0.photoError = nil
            $0.photoProcessingID = nil
        }
        await gate.waitForCancellation()
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled, "Start over must cancel the picker load task.")
        await store.finish()
        XCTAssertNil(store.state.photoProcessingID)
        XCTAssertTrue(store.state.photos.isEmpty)
    }

    func testPhotosProcessedCountRaceRejectsAndKeepsExistingPhotos() async {
        let existing = [photo(index: 0), photo(index: 1), photo(index: 2)]
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: existing,
            photoProcessingID: UUID(0),
        )
        let store = makeStore(state: state)
        await store.send(.photosProcessed(UUID(0), .success([photo(index: 3), photo(index: 4)]))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.tooMany.message
        }
        XCTAssertEqual(store.state.photos, existing)
        XCTAssertEqual(store.state.photoError, AssistantPhotoError.tooMany.message)
        await store.finish()
    }

    func testPhotosProcessedEnforcesTotalBytesLimitOnResult() async {
        let mib = 1024 * 1024
        let photo0 = photo(index: 0, bytes: 12 * mib)
        let photo1 = photo(index: 1, bytes: 12 * mib)
        let new2 = photo(index: 2, bytes: 12 * mib)
        let new3 = photo(index: 3, bytes: 4 * mib)
        let initialState = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: [photo0, photo1],
            photoProcessingID: UUID(0),
        )

        let exactStore = makeStore(state: initialState)
        await exactStore.send(.photosProcessed(UUID(0), .success([new2, new3]))) {
            $0.photoProcessingID = nil
            $0.photos = [photo0, photo1, new2, new3]
        }
        XCTAssertNil(exactStore.state.photoError)
        XCTAssertNil(exactStore.state.photoProcessingID)
        XCTAssertEqual(
            exactStore.state.photos.map(\.byteCount),
            [12 * mib, 12 * mib, 12 * mib, 4 * mib],
        )
        await exactStore.finish()

        let overLimitStore = makeStore(state: initialState)
        let over3 = photo(index: 3, bytes: 4 * mib + 1)
        await overLimitStore.send(.photosProcessed(UUID(0), .success([new2, over3]))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.totalTooLarge.message
        }
        XCTAssertEqual(overLimitStore.state.photos, [photo0, photo1])
        XCTAssertEqual(
            overLimitStore.state.photoError,
            AssistantPhotoError.totalTooLarge.message,
        )
        await overLimitStore.finish()
    }

    func testPhotosProcessedFailureSetsErrorAndKeepsPhotos() async {
        let existing = photo(index: 0)
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: [existing],
            photoProcessingID: UUID(0),
        )
        let store = makeStore(state: state)
        await store.send(.photosProcessed(UUID(0), .failure(.tooLarge))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.tooLarge.message
        }
        XCTAssertEqual(store.state.photos, [existing])
        XCTAssertEqual(store.state.photoError, AssistantPhotoError.tooLarge.message)
        await store.finish()

        let unreadableStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [existing],
                photoProcessingID: UUID(0),
            ),
        )
        await unreadableStore.send(.photosProcessed(UUID(0), .failure(.unreadable))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.unreadable.message
        }
        XCTAssertEqual(unreadableStore.state.photos, [existing])
        XCTAssertEqual(unreadableStore.state.photoError, AssistantPhotoError.unreadable.message)
        await unreadableStore.finish()
    }

    func testPhotosProcessedUnknownErrorMapsToUnreadable() async {
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
        )
        let store = makeStore(
            state: state,
            processor: AssistantPhotoProcessor(process: { _ in
                throw NSError(domain: "test", code: 1)
            }),
        )
        await store.send(.photoDataSelected([Data([1])])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await store.receive(.photosProcessed(UUID(0), .failure(.unreadable))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.unreadable.message
        }
        XCTAssertTrue(store.state.photos.isEmpty)
        XCTAssertEqual(store.state.photoError, AssistantPhotoError.unreadable.message)
        await store.finish()
    }

    func testPhotoProcessingWithoutOverridesUsesThrowingTestValue() async throws {
        // A valid image so .unreadable can only come from the throwing
        // dependency testValue, not from the live default processor.
        let input = try tinyPNG()
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
        )
        await store.send(.photoDataSelected([input])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await store.receive(.photosProcessed(UUID(0), .failure(.unreadable))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.unreadable.message
        }
        XCTAssertTrue(store.state.photos.isEmpty)
        await store.finish()
    }

    func testStalePhotosProcessedIsIgnored() async {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [photo0],
                photoProcessingID: UUID(0),
            ),
        )
        await store.send(.photosProcessed(UUID(1), .success([photo1])))
        await store.finish()
        XCTAssertEqual(store.state.photoProcessingID, UUID(0))
        XCTAssertEqual(store.state.photos, [photo0])
        XCTAssertNil(store.state.photoError)

        await store.send(.photosProcessed(UUID(1), .failure(.tooLarge)))
        XCTAssertEqual(store.state.photoProcessingID, UUID(0))
        XCTAssertEqual(store.state.photos, [photo0])
        XCTAssertNil(store.state.photoError)

        let idleStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
        )
        await idleStore.send(.photosProcessed(UUID(0), .success([photo1])))
        XCTAssertTrue(idleStore.state.photos.isEmpty)
    }

    func testPhotoRemovedRemovesMatchingPhotoAndClearsError() async {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [photo0, photo1],
                photoError: "old",
            ),
        )
        await store.send(.photoRemoved(photo0.id)) {
            $0.photos = [photo1]
            $0.photoError = nil
        }
        XCTAssertEqual(store.state.photos, [photo1])
        XCTAssertNil(store.state.photoError)

        let unknownStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [photo0],
                photoError: "old",
            ),
        )
        await unknownStore.send(.photoRemoved(UUID(99))) {
            $0.photoError = nil
        }
        XCTAssertEqual(unknownStore.state.photos, [photo0])
        XCTAssertNil(unknownStore.state.photoError)

        let fullStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                photos: [photo0, photo1, photo(index: 2), photo(index: 3)],
            ),
        )
        await fullStore.send(.photoRemoved(photo(index: 3).id)) {
            $0.photos = [photo0, photo1, self.photo(index: 2)]
        }
        XCTAssertTrue(fullStore.state.canAddPhotos)
    }

    func testPhotoRemovedIsIgnoredWhileSending() async throws {
        let photo0 = photo(index: 0)
        let state = try FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            request: .sending(
                requestID: UUID(7),
                conversation: conversation(),
                pendingUserMessageID: nil,
                pendingComposerText: nil,
            ),
            photos: [photo0],
            photoError: "keep",
        )
        let store = makeStore(state: state)
        await store.send(.photoRemoved(photo0.id))
        XCTAssertEqual(store.state.photos, [photo0])
        XCTAssertEqual(store.state.photoError, "keep")
        await store.finish()
    }

    func testSendPassesCurrentPhotosAndNeedsClarificationKeepsThem() async throws {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let capturedPhotos = LockIsolated<[AssistantPhoto]?>(nil)
        let capturedPurpose = LockIsolated<AssistantDraftPurpose?>(nil)
        let capturedConversation = LockIsolated<AssistantConversation?>(nil)
        let client = FoodAssistant.Client(
            status: { AssistantStatus(enabled: true, supportsImages: true) },
            requestDraft: { purpose, conversation, photos in
                capturedPurpose.withValue { $0 = purpose }
                capturedConversation.withValue { $0 = conversation }
                capturedPhotos.withValue { $0 = photos }
                return .needsClarification(assistantMessage: "Which brand?")
            },
        )
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                composerText: "hello",
                photos: [photo0, photo1],
            ),
            client: client,
        )
        await store.send(.send) {
            $0.messages = [.init(id: 0, role: .user, text: "hello")]
            $0.composerText = ""
            $0.nextMessageID = 1
            $0.request = try .sending(
                requestID: UUID(0),
                conversation: self.conversation("hello"),
                pendingUserMessageID: 0,
                pendingComposerText: "hello",
            )
        }
        XCTAssertEqual(store.state.photos, [photo0, photo1])
        await store.receive(.requestCompleted(
            UUID(0),
            .success(.needsClarification(assistantMessage: "Which brand?")),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Which brand?"))
            $0.nextMessageID = 2
            $0.draft = .none
        }
        XCTAssertEqual(capturedPhotos.value, [photo0, photo1])
        XCTAssertEqual(capturedPurpose.value, .customFood)
        XCTAssertEqual(capturedConversation.value, try conversation("hello"))
        XCTAssertEqual(store.state.photos, [photo0, photo1])
        await store.finish()
    }

    func testRetryRequestPassesCurrentPhotos() async throws {
        let photo0 = photo(index: 0)
        let capturedPhotos = LockIsolated<[AssistantPhoto]?>(nil)
        let capturedPurpose = LockIsolated<AssistantDraftPurpose?>(nil)
        let capturedConversation = LockIsolated<AssistantConversation?>(nil)
        let client = FoodAssistant.Client(
            status: { AssistantStatus(enabled: true, supportsImages: true) },
            requestDraft: { purpose, conversation, photos in
                capturedPurpose.withValue { $0 = purpose }
                capturedConversation.withValue { $0 = conversation }
                capturedPhotos.withValue { $0 = photos }
                return .needsClarification(assistantMessage: "Which brand?")
            },
        )
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                request: .failed(.networkUnavailable),
                messages: [.init(id: 0, role: .user, text: "hello")],
                nextMessageID: 1,
                photos: [photo0],
            ),
            client: client,
        )
        await store.send(.retryRequest) {
            $0.request = try .sending(
                requestID: UUID(0),
                conversation: self.conversation("hello"),
                pendingUserMessageID: nil,
                pendingComposerText: nil,
            )
        }
        XCTAssertEqual(capturedPhotos.value, [photo0])
        XCTAssertEqual(capturedPurpose.value, .customFood)
        XCTAssertEqual(capturedConversation.value, try conversation("hello"))
        XCTAssertEqual(store.state.photos, [photo0])
        await store.receive(.requestCompleted(
            UUID(0),
            .success(.needsClarification(assistantMessage: "Which brand?")),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Which brand?"))
            $0.nextMessageID = 2
            $0.draft = .none
        }
        XCTAssertEqual(store.state.photos, [photo0])
        await store.finish()
    }

    func testDraftReadyClearsPhotosAndPhotoError() async throws {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let state = try FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            request: .sending(
                requestID: UUID(0),
                conversation: conversation("hello"),
                pendingUserMessageID: nil,
                pendingComposerText: nil,
            ),
            messages: [.init(id: 0, role: .user, text: "hello")],
            nextMessageID: 1,
            photos: [photo0, photo1],
            photoError: "old",
        )
        let store = makeStore(state: state)
        await store.send(.requestCompleted(
            UUID(0),
            .success(.draftReady(
                assistantMessage: "Review before saving.",
                draft: draftPayload(),
                suggestedLog: nil,
                warnings: [],
            )),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Review before saving."))
            $0.nextMessageID = 2
            $0.draft = try .ready(self.reviewed(), accepted: false)
            $0.photos = []
            $0.photoError = nil
        }
        XCTAssertTrue(store.state.photos.isEmpty)
        XCTAssertNil(store.state.photoError)
        XCTAssertNil(store.state.photoProcessingID)
        XCTAssertEqual(store.state.reviewedDraft, try reviewed())
        await store.finish()
    }

    func testCancelRequestKeepsPhotos() async throws {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let store = try makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                request: .sending(
                    requestID: UUID(0),
                    conversation: conversation("hello"),
                    pendingUserMessageID: 0,
                    pendingComposerText: "hello",
                ),
                messages: [.init(id: 0, role: .user, text: "hello")],
                nextMessageID: 1,
                photos: [photo0, photo1],
            ),
        )
        await store.send(.cancelRequest) {
            $0.messages = []
            $0.composerText = "hello"
            $0.request = .idle
        }
        XCTAssertEqual(store.state.photos, [photo0, photo1])
        XCTAssertNil(store.state.photoError)
        XCTAssertEqual(store.state.composerText, "hello")
        await store.finish()
    }

    func testRequestStartOverAllowedAndConfirmClearsPhotosErrorAndProcessing() async {
        let msg = AssistantTranscriptMessage(id: 0, role: .user, text: "hello")
        let photo0 = photo(index: 0)
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                messages: [msg],
                startOverConfirmation: .pending(messages: [msg], draft: nil),
                nextMessageID: 1,
                photos: [photo0],
                photoError: "old",
                photoProcessingID: UUID(9),
            ),
        )
        await store.send(.confirmStartOver) {
            $0.startOverConfirmation = nil
            $0.messages = []
            $0.composerText = ""
            $0.composerError = nil
            $0.draft = .none
            $0.nextMessageID = 0
            $0.photos = []
            $0.photoError = nil
            $0.photoProcessingID = nil
        }
        XCTAssertTrue(store.state.messages.isEmpty)
        XCTAssertTrue(store.state.photos.isEmpty)
        XCTAssertNil(store.state.photoError)
        XCTAssertNil(store.state.photoProcessingID)
        await store.finish()

        let gate = HangingGate<[AssistantPhoto]>()
        let newPhoto = photo(index: 1)
        let inFlightStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                messages: [msg],
                startOverConfirmation: .pending(messages: [msg], draft: nil),
                nextMessageID: 1,
                photos: [photo0],
            ),
            processor: AssistantPhotoProcessor(process: { _ in
                try await gate.hold([newPhoto])
            }),
        )
        await inFlightStore.send(.photoDataSelected([Data([1])])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await gate.waitForEntry()
        XCTAssertEqual(inFlightStore.state.photos, [photo0])
        await inFlightStore.send(.confirmStartOver) {
            $0.startOverConfirmation = nil
            $0.messages = []
            $0.composerText = ""
            $0.composerError = nil
            $0.draft = .none
            $0.nextMessageID = 0
            $0.photos = []
            $0.photoError = nil
            $0.photoProcessingID = nil
        }
        await gate.waitForCancellation()
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled, "Start over must cancel the in-flight processing task.")
        // The cancelled effect must not deliver .photosProcessed; finish()
        // fails on any unhandled received action.
        await inFlightStore.finish()
        XCTAssertTrue(inFlightStore.state.photos.isEmpty)
        XCTAssertNil(inFlightStore.state.photoProcessingID)
        XCTAssertNil(inFlightStore.state.photoError)
    }

    func testResetForSessionChangeClearsPhotosErrorAndProcessing() async {
        let msg = AssistantTranscriptMessage(id: 0, role: .user, text: "hello")
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                messages: [msg],
                composerText: "typed",
                composerError: "err",
                startOverConfirmation: .pending(messages: [msg], draft: nil),
                nextMessageID: 1,
                photos: [photo(index: 0)],
                photoError: "old",
                photoProcessingID: UUID(7),
            ),
        )
        await store.send(.resetForSessionChange) {
            $0.startOverConfirmation = nil
            $0.status = .idle
            $0.request = .idle
            $0.draft = .none
            $0.messages = []
            $0.composerText = ""
            $0.composerError = nil
            $0.nextMessageID = 0
            $0.photos = []
            $0.photoError = nil
            $0.photoProcessingID = nil
        }
        XCTAssertEqual(store.state.status, .idle)
        XCTAssertTrue(store.state.photos.isEmpty)
        XCTAssertNil(store.state.photoError)
        XCTAssertNil(store.state.photoProcessingID)
        await store.finish()
    }

    func testResetForSessionChangeCancelsInFlightProcessing() async {
        let msg = AssistantTranscriptMessage(id: 0, role: .user, text: "hello")
        let photo0 = photo(index: 0)
        let newPhoto = photo(index: 1)
        let gate = HangingGate<[AssistantPhoto]>()
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                messages: [msg],
                nextMessageID: 1,
                photos: [photo0],
            ),
            processor: AssistantPhotoProcessor(process: { _ in
                try await gate.hold([newPhoto])
            }),
        )
        await store.send(.photoDataSelected([Data([1])])) {
            $0.photoProcessingID = UUID(0)
            $0.photoError = nil
        }
        await gate.waitForEntry()
        await store.send(.resetForSessionChange) {
            $0.status = .idle
            $0.request = .idle
            $0.draft = .none
            $0.messages = []
            $0.composerText = ""
            $0.composerError = nil
            $0.nextMessageID = 0
            $0.startOverConfirmation = nil
            $0.photos = []
            $0.photoError = nil
            $0.photoProcessingID = nil
        }
        await gate.waitForCancellation()
        let cancelled = await gate.wasCancelled()
        XCTAssertTrue(cancelled, "Session change must cancel the in-flight processing task.")
        // The cancelled effect must not deliver .photosProcessed; finish()
        // fails on any unhandled received action.
        await store.finish()
        XCTAssertEqual(store.state.status, .idle)
        XCTAssertTrue(store.state.photos.isEmpty)
        XCTAssertNil(store.state.photoProcessingID)
    }

    func testPhotosRejectedFailureKeepsPhotosAndIsNotRetryable() async throws {
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let store = try makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                request: .sending(
                    requestID: UUID(0),
                    conversation: conversation("hello"),
                    pendingUserMessageID: nil,
                    pendingComposerText: nil,
                ),
                messages: [.init(id: 0, role: .user, text: "hello")],
                nextMessageID: 1,
                photos: [photo0, photo1],
            ),
        )
        store.dependencies.assistantClient.requestDraft = { _, _, _ in
            XCTFail("photosRejected must not retry")
            throw AssistantServiceError.disabled
        }
        await store.send(.requestCompleted(
            UUID(0),
            .failure(.photosRejected("These photos couldn't be used.")),
        )) {
            $0.request = .failed(.photosRejected("These photos couldn't be used."))
        }
        XCTAssertEqual(store.state.photos, [photo0, photo1])
        XCTAssertFalse(store.state.canRetryRequest)
        await store.send(.retryRequest)
        XCTAssertEqual(
            store.state.request,
            .failed(.photosRejected("These photos couldn't be used.")),
        )
        XCTAssertNil(store.state.photoError)
        await store.finish()

        let retryable: [AssistantServiceError] = [
            .rateLimited(retryAfterSeconds: 1),
            .providerUnavailable,
            .networkUnavailable,
            .timedOut,
            .server("x"),
        ]
        for error in retryable {
            let state = FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                request: .failed(error),
            )
            XCTAssertTrue(state.canRetryRequest, "Expected retryable: \(error)")
        }
        let nonRetryable: [AssistantServiceError] = [
            .photosRejected("x"),
            .invalidInput("x"),
            .disabled,
            .sessionExpired,
            .invalidResponse,
            .cancelled,
        ]
        for error in nonRetryable {
            let state = FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                request: .failed(error),
            )
            XCTAssertFalse(state.canRetryRequest, "Expected non-retryable: \(error)")
        }
    }

    func testDirectClientCalCoAPIErrorPhotoCodeMapsToPhotosRejected() async {
        let payload = APIErrorPayload(code: "photo_too_large", message: "Photo is too large.")
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
                composerText: "hello",
            ),
            client: FoodAssistant.Client(
                status: { AssistantStatus(enabled: true, supportsImages: true) },
                requestDraft: { _, _, _ in
                    throw CalCoAPIError.badStatus(statusCode: 400, payload: payload)
                },
            ),
        )
        await store.send(.send) {
            $0.messages = [.init(id: 0, role: .user, text: "hello")]
            $0.composerText = ""
            $0.nextMessageID = 1
            $0.request = try .sending(
                requestID: UUID(0),
                conversation: self.conversation("hello"),
                pendingUserMessageID: 0,
                pendingComposerText: "hello",
            )
        }
        await store.receive(
            .requestCompleted(UUID(0), .failure(.photosRejected("Photo is too large."))),
        ) {
            $0.request = .failed(.photosRejected("Photo is too large."))
        }
        XCTAssertNil(store.state.photoError)
        await store.finish()
    }
}

/// Suspends until cancelled, recording that cancellation actually reached the
/// work. Used to prove that start-over/session-change cancellation interrupts
/// photo work instead of letting it run to completion.
private actor HangingGate<Value: Sendable> {
    private var entered = false
    private var cancelled = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var cancelWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Value, Error>?

    func hold(_: Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                entered = true
                entryWaiter?.resume()
                entryWaiter = nil
                if cancelled {
                    self.continuation = nil
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func waitForEntry() async {
        if entered {
            return
        }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func waitForCancellation() async {
        if cancelled {
            return
        }
        await withCheckedContinuation { cancelWaiter = $0 }
    }

    func wasCancelled() -> Bool {
        cancelled
    }

    private func cancel() {
        cancelled = true
        continuation?.resume(throwing: CancellationError())
        continuation = nil
        cancelWaiter?.resume()
        cancelWaiter = nil
    }
}
