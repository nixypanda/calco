@testable import CalCo
import ComposableArchitecture
import Foundation
import PhotosUI
import SwiftUI
import Testing
import UIKit

@MainActor
@Suite(.isolatedDependencies)
final class FoodAssistantPhotosTests {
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
        return try #require(image.pngData())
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

    @Test func supportsImagesRequiresEnabledStatusWithFlag() {
        var state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: .enabled(AssistantStatus(enabled: true, supportsImages: true)),
        )
        #expect(state.supportsImages)

        state.status = .enabled(AssistantStatus(enabled: true, supportsImages: false))
        #expect(!state.supportsImages)

        let otherStatuses: [FoodAssistant.Status] = [
            .idle,
            .loading(requestID: UUID(0)),
            .disabled,
            .failed(.networkUnavailable),
        ]
        for status in otherStatuses {
            state.status = status
            #expect(!state.supportsImages)
        }
    }

    @Test func canAddPhotosTruthTable() throws {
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

        #expect(!state(status: .idle).canAddPhotos)
        #expect(!state(status: .disabled).canAddPhotos)
        #expect(!state(status: .failed(.networkUnavailable)).canAddPhotos)
        #expect(!state(status: enabledTextOnly).canAddPhotos)
        #expect(state(status: enabledImages).canAddPhotos)
        let photo0 = photo(index: 0)
        let photo1 = photo(index: 1)
        let photo2 = photo(index: 2)
        let photo3 = photo(index: 3)
        #expect(state(status: enabledImages, photos: [photo0, photo1, photo2]).canAddPhotos)
        #expect(!state(status: enabledImages, photos: [photo0, photo1, photo2, photo3]).canAddPhotos)
        #expect(!state(status: enabledImages, photoProcessingID: UUID(9)).canAddPhotos)
        let sending = try FoodAssistant.Request.sending(
            requestID: UUID(0),
            conversation: conversation(),
            pendingUserMessageID: nil,
            pendingComposerText: nil,
        )
        #expect(!state(status: enabledImages, request: sending).canAddPhotos)
        #expect(state(status: enabledImages, photoError: "old").canAddPhotos)
    }

    @Test func canSendRequiresTextAndBlocksWhileProcessing() throws {
        let photo0 = photo(index: 0)
        var state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            composerText: "hello",
            photos: [photo0],
        )
        #expect(state.canSend)

        state.composerText = "   "
        #expect(!state.canSend, "Photos alone never satisfy the text requirement.")

        state.composerText = "hello"
        state.photoProcessingID = UUID(9)
        #expect(!state.canSend)

        state.photoProcessingID = nil
        state.request = try .sending(
            requestID: UUID(0),
            conversation: conversation(),
            pendingUserMessageID: nil,
            pendingComposerText: nil,
        )
        #expect(!state.canSend)

        state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledTextOnly,
            composerText: "hello",
        )
        #expect(state.canSend)
    }

    @Test func canStartOverTrueWithOnlyPhotos() async {
        let state = FoodAssistant.State(
            purpose: .customFood,
            sessionGeneration: generation,
            status: enabledImages,
            photos: [photo(index: 0)],
        )
        #expect(state.messages.isEmpty)
        #expect(state.composerText.isEmpty)
        #expect(state.draft == .none)
        #expect(state.canStartOver)

        var emptyState = state
        emptyState.photos = []
        #expect(!emptyState.canStartOver)

        let store = makeStore(state: state)
        await store.send(.requestStartOver) {
            $0.startOverConfirmation = .pending(messages: [], draft: nil)
        }
        await store.send(.cancelStartOver) {
            $0.startOverConfirmation = nil
        }
    }

    @Test func photoDataSelectedRunsProcessorAndAppendsOnSuccess() async {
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
        #expect(store.state.photoError == nil)
        #expect(store.state.photoProcessingID == nil)
        #expect(store.state.photos == [existing, newPhoto])
        #expect(inputs.value == [[Data([0xAA, 0xBB]), Data([0xCC])]])
        await store.finish()
    }

    @Test func photoDataSelectedRejectsSelectionThatExceedsCountLimit() async {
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
                Issue.record("processor must not run")
                return []
            }),
        )
        await store.send(.photoDataSelected([Data([1]), Data([2])])) {
            $0.photoError = AssistantPhotoError.tooMany.message
        }
        await store.finish()
        #expect(store.state.photos == existing)
        #expect(store.state.photoProcessingID == nil)
        #expect(store.state.photoError == AssistantPhotoError.tooMany.message)

        let emptyStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(process: { _ in
                Issue.record("processor must not run")
                return []
            }),
        )
        await emptyStore.send(
            .photoDataSelected([Data([0]), Data([1]), Data([2]), Data([3]), Data([4])]),
        ) {
            $0.photoError = AssistantPhotoError.tooMany.message
        }
        await emptyStore.finish()
        #expect(emptyStore.state.photoError == AssistantPhotoError.tooMany.message)
        #expect(emptyStore.state.photos.isEmpty)
    }

    @Test func photoDataSelectedIgnoredForEmptyInputUnsupportedOrBusy() async throws {
        let failingProcessor = AssistantPhotoProcessor(process: { _ in
            Issue.record("processor must not run")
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
        #expect(textOnlyStore.state.status == enabledTextOnly)
        #expect(textOnlyStore.state.photos.isEmpty)
        #expect(textOnlyStore.state.photoProcessingID == nil)
        #expect(textOnlyStore.state.photoError == nil)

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
        #expect(busyStore.state.photoProcessingID == UUID(9))
        #expect(busyStore.state.photos == [photo0])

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
        #expect(emptyInputStore.state.photos.isEmpty)
        #expect(emptyInputStore.state.photoProcessingID == nil)
        #expect(emptyInputStore.state.photoError == nil)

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
        #expect(sendingStore.state.request == sending)
        #expect(sendingStore.state.photos == [photo0])
        #expect(sendingStore.state.photoProcessingID == nil)
    }

    @Test func photoPickerItemsSelectedLoadsProcessesAndBlocksSend() async {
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
                    #expect(datas == [Data([0xAA]), Data([0xBB])])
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
        #expect(!store.state.canSend, "A pending picker load must block send.")
        #expect(!store.state.canAddPhotos, "A pending picker load must block adding more.")
        await store.receive(.photosProcessed(UUID(0), .success([newPhoto]))) {
            $0.photoProcessingID = nil
            $0.photos = [newPhoto]
        }
        #expect(loaded.value == ["item-1", "item-2"])
        #expect(store.state.canSend)
        await store.finish()
    }

    @Test func photoPickerItemsSelectedAllLoadFailuresReportUnreadable() async {
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(
                process: { _ in
                    Issue.record("processor must not run when every item fails to load")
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
        #expect(store.state.photos.isEmpty)
        await store.finish()
    }

    @Test func photoPickerItemsSelectedPartialLoadFailureKeepsLoadedPhotosAndReportsError() async {
        let newPhoto = photo(index: 0)
        let store = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
            processor: AssistantPhotoProcessor(
                process: { datas in
                    #expect(datas == [Data([0xAA])])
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
        #expect(store.state.photos == [newPhoto])
        await store.finish()
    }

    @Test func startOverDuringPickerLoadCancelsWithoutDeliveringPhotosProcessed() async {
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
                    Issue.record("process must not run once the picker load is cancelled")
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
        #expect(cancelled, "Start over must cancel the picker load task.")
        await store.finish()
        #expect(store.state.photoProcessingID == nil)
        #expect(store.state.photos.isEmpty)
    }

    @Test func photosProcessedCountRaceRejectsAndKeepsExistingPhotos() async {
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
        #expect(store.state.photos == existing)
        #expect(store.state.photoError == AssistantPhotoError.tooMany.message)
        await store.finish()
    }

    @Test func photosProcessedEnforcesTotalBytesLimitOnResult() async {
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
        #expect(exactStore.state.photoError == nil)
        #expect(exactStore.state.photoProcessingID == nil)
        #expect(
            exactStore.state.photos.map(\.byteCount) ==
                [12 * mib, 12 * mib, 12 * mib, 4 * mib],
        )
        await exactStore.finish()

        let overLimitStore = makeStore(state: initialState)
        let over3 = photo(index: 3, bytes: 4 * mib + 1)
        await overLimitStore.send(.photosProcessed(UUID(0), .success([new2, over3]))) {
            $0.photoProcessingID = nil
            $0.photoError = AssistantPhotoError.totalTooLarge.message
        }
        #expect(overLimitStore.state.photos == [photo0, photo1])
        #expect(
            overLimitStore.state.photoError ==
                AssistantPhotoError.totalTooLarge.message,
        )
        await overLimitStore.finish()
    }

    @Test func photosProcessedFailureSetsErrorAndKeepsPhotos() async {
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
        #expect(store.state.photos == [existing])
        #expect(store.state.photoError == AssistantPhotoError.tooLarge.message)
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
        #expect(unreadableStore.state.photos == [existing])
        #expect(unreadableStore.state.photoError == AssistantPhotoError.unreadable.message)
        await unreadableStore.finish()
    }

    @Test func photosProcessedUnknownErrorMapsToUnreadable() async {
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
        #expect(store.state.photos.isEmpty)
        #expect(store.state.photoError == AssistantPhotoError.unreadable.message)
        await store.finish()
    }

    @Test func photoProcessingWithoutOverridesUsesThrowingTestValue() async throws {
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
        #expect(store.state.photos.isEmpty)
        await store.finish()
    }

    @Test func stalePhotosProcessedIsIgnored() async {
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
        #expect(store.state.photoProcessingID == UUID(0))
        #expect(store.state.photos == [photo0])
        #expect(store.state.photoError == nil)

        await store.send(.photosProcessed(UUID(1), .failure(.tooLarge)))
        #expect(store.state.photoProcessingID == UUID(0))
        #expect(store.state.photos == [photo0])
        #expect(store.state.photoError == nil)

        let idleStore = makeStore(
            state: FoodAssistant.State(
                purpose: .customFood,
                sessionGeneration: generation,
                status: enabledImages,
            ),
        )
        await idleStore.send(.photosProcessed(UUID(0), .success([photo1])))
        #expect(idleStore.state.photos.isEmpty)
    }

    @Test func photoRemovedRemovesMatchingPhotoAndClearsError() async {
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
        #expect(store.state.photos == [photo1])
        #expect(store.state.photoError == nil)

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
        #expect(unknownStore.state.photos == [photo0])
        #expect(unknownStore.state.photoError == nil)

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
        #expect(fullStore.state.canAddPhotos)
    }

    @Test func photoRemovedIsIgnoredWhileSending() async throws {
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
        #expect(store.state.photos == [photo0])
        #expect(store.state.photoError == "keep")
        await store.finish()
    }

    @Test func sendPassesCurrentPhotosAndNeedsClarificationKeepsThem() async throws {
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
        #expect(store.state.photos == [photo0, photo1])
        await store.receive(.requestCompleted(
            UUID(0),
            .success(.needsClarification(assistantMessage: "Which brand?")),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Which brand?"))
            $0.nextMessageID = 2
            $0.draft = .none
        }
        #expect(capturedPhotos.value == [photo0, photo1])
        #expect(capturedPurpose.value == .customFood)
        #expect(try capturedConversation.value == conversation("hello"))
        #expect(store.state.photos == [photo0, photo1])
        await store.finish()
    }

    @Test func retryRequestPassesCurrentPhotos() async throws {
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
        #expect(capturedPhotos.value == [photo0])
        #expect(capturedPurpose.value == .customFood)
        #expect(try capturedConversation.value == conversation("hello"))
        #expect(store.state.photos == [photo0])
        await store.receive(.requestCompleted(
            UUID(0),
            .success(.needsClarification(assistantMessage: "Which brand?")),
        )) {
            $0.request = .idle
            $0.messages.append(.init(id: 1, role: .assistant, text: "Which brand?"))
            $0.nextMessageID = 2
            $0.draft = .none
        }
        #expect(store.state.photos == [photo0])
        await store.finish()
    }

    @Test func draftReadyClearsPhotosAndPhotoError() async throws {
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
        #expect(store.state.photos.isEmpty)
        #expect(store.state.photoError == nil)
        #expect(store.state.photoProcessingID == nil)
        #expect(try store.state.reviewedDraft == reviewed())
        await store.finish()
    }

    @Test func cancelRequestKeepsPhotos() async throws {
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
        #expect(store.state.photos == [photo0, photo1])
        #expect(store.state.photoError == nil)
        #expect(store.state.composerText == "hello")
        await store.finish()
    }

    @Test func requestStartOverAllowedAndConfirmClearsPhotosErrorAndProcessing() async {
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
        #expect(store.state.messages.isEmpty)
        #expect(store.state.photos.isEmpty)
        #expect(store.state.photoError == nil)
        #expect(store.state.photoProcessingID == nil)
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
        #expect(inFlightStore.state.photos == [photo0])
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
        #expect(cancelled, "Start over must cancel the in-flight processing task.")
        // The cancelled effect must not deliver .photosProcessed; finish()
        // fails on any unhandled received action.
        await inFlightStore.finish()
        #expect(inFlightStore.state.photos.isEmpty)
        #expect(inFlightStore.state.photoProcessingID == nil)
        #expect(inFlightStore.state.photoError == nil)
    }

    @Test func resetForSessionChangeClearsPhotosErrorAndProcessing() async {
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
        #expect(store.state.status == .idle)
        #expect(store.state.photos.isEmpty)
        #expect(store.state.photoError == nil)
        #expect(store.state.photoProcessingID == nil)
        await store.finish()
    }

    @Test func resetForSessionChangeCancelsInFlightProcessing() async {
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
        #expect(cancelled, "Session change must cancel the in-flight processing task.")
        // The cancelled effect must not deliver .photosProcessed; finish()
        // fails on any unhandled received action.
        await store.finish()
        #expect(store.state.status == .idle)
        #expect(store.state.photos.isEmpty)
        #expect(store.state.photoProcessingID == nil)
    }

    @Test func photosRejectedFailureKeepsPhotosAndIsNotRetryable() async throws {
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
            Issue.record("photosRejected must not retry")
            throw AssistantServiceError.disabled
        }
        await store.send(.requestCompleted(
            UUID(0),
            .failure(.photosRejected("These photos couldn't be used.")),
        )) {
            $0.request = .failed(.photosRejected("These photos couldn't be used."))
        }
        #expect(store.state.photos == [photo0, photo1])
        #expect(!store.state.canRetryRequest)
        await store.send(.retryRequest)
        #expect(
            store.state.request ==
                .failed(.photosRejected("These photos couldn't be used.")),
        )
        #expect(store.state.photoError == nil)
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
            #expect(state.canRetryRequest, "Expected retryable: \(error)")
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
            #expect(!state.canRetryRequest, "Expected non-retryable: \(error)")
        }
    }

    @Test func directClientCalCoAPIErrorPhotoCodeMapsToPhotosRejected() async {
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
        #expect(store.state.photoError == nil)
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
