@testable import CalCo
import ComposableArchitecture
import Foundation
import PhotosUI
import SwiftUI
import Testing

@MainActor
@Suite(.isolatedDependencies)
final class AssistantChatTests {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 27)

    private static let cardJSON = """
    {
      "foods": [{
        "id": "food_1",
        "draft": {
          "name": "Protein bar", "brand": "Acme", "categories": [],
          "default_quantity": "1", "default_unit": "bar", "barcode": null,
          "nutrients": [
            {"code": "ENERGY_KCAL", "amount_per_100g": "400"},
            {"code": "PROTEIN_G", "amount_per_100g": "30"},
            {"code": "CARBS_G", "amount_per_100g": "40"},
            {"code": "FAT_G", "amount_per_100g": "13.333333"}
          ],
          "servings": [{"unit": "bar", "grams_per_unit": "50"}]
        },
        "source": {
          "kind": "web", "matched_name": "Acme Protein Bar", "basis": "per_100g",
          "basis_quote": "per 100 g", "serving_grams": null,
          "evidence": [{"code": "ENERGY_KCAL", "quote": "Energy 400 kcal"}],
          "source_url": "https://www.acme.example/bar", "warnings": ["sources_disagree", "from_the_future"]
        },
        "changed_codes": ["FAT_G"], "assumptions": ["One bar is 50 g"], "edits": null
      }],
      "logs": [
        {
          "id": "log_1", "log_date": "2026-12-27", "meal_slot": "lunch", "item": {"type": "one_off"},
          "name": "Roti", "brand": null, "quantity": {"amount": "2", "unit": "piece"},
          "nutrients": [
            {"code": "ENERGY_KCAL", "amount": "240", "unit": "kcal"},
            {"code": "PROTEIN_G", "amount": "7", "unit": "g"}
          ],
          "assumptions": ["Medium rotis"]
        },
        {
          "id": "log_2", "log_date": "2026-12-27", "meal_slot": "late_night_snack",
          "item": {"type": "new_food", "food_id": "food_1"},
          "name": "Protein bar", "brand": "Acme", "quantity": {"amount": "1", "unit": "bar"},
          "nutrients": [{"code": "ENERGY_KCAL", "amount": "200", "unit": "kcal"}],
          "assumptions": []
        }
      ]
    }
    """

    private func makeCard() throws -> ChatCard {
        try JSONDecoder().decode(ChatCard.self, from: Data(Self.cardJSON.utf8))
    }

    private func makeState(card: ChatCard? = nil, messages: [String] = []) -> AssistantChat.State {
        var state = AssistantChat.State(accountID: "acct-1", sessionGeneration: 7, today: today)
        state.status = .enabled(AssistantStatus(enabled: true, supportsImages: true))
        state.card = card.map(AssistantChat.Card.init)
        for message in messages {
            state.append(.user, message)
        }
        return state
    }

    private func makeStore(_ state: AssistantChat.State) -> TestStore<AssistantChat.State, AssistantChat.Action> {
        let store = TestStore(initialState: state) {
            AssistantChat()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.date = .constant(Date(timeIntervalSince1970: 1_798_363_800))
            $0.dismiss = DismissEffect {}
            $0.barcodeClient = BarcodeClient(lookup: { throw BarcodeServiceError.notFound(barcode: $0) })
            $0.assistantChatClient = AssistantChat.Client(
                reply: { _ in throw AssistantServiceError.timedOut },
                timeZoneIdentifier: { "UTC" },
                country: { "BR" },
            )
            $0.libraryLogClient = LibraryLogClient(
                submit: { drafts, _, _, completion in
                    completion(.success(drafts.map { WidgetTestSupport.foodLog(date: $0.date) }))
                },
                isCurrentOwner: { $0 == "acct-1" && $1 == 7 },
            )
        }
        store.exhaustivity = .off
        return store
    }

    private func saveAll(
        _ store: TestStore<AssistantChat.State, AssistantChat.Action>,
    ) async {
        await store.send(.saveAllTapped)
        await store.finish()
        await store.skipReceivedActions(strict: false)
    }

    @Test func cardAndItsSourceGoBackToTheServerUnchanged() throws {
        let card = try makeCard()
        let sent = try JSONEncoder().encode(card)
        #expect(try JSONDecoder().decode(ChatCard.self, from: sent) == card)
        #expect(
            try JSONDecoder().decode(JSONValue.self, from: sent)["foods"]?.arrayValue.first?["source"]
                == JSONDecoder().decode(JSONValue.self, from: Data(Self.cardJSON.utf8))["foods"]?
                .arrayValue.first?["source"],
        )
        let source = try #require(card.foods.first?.source)
        #expect(source.warnings == [.sourcesDisagree])
        #expect(try source.kind == .web(#require(URL(string: "https://www.acme.example/bar"))))
    }

    @Test func onlyHttpsPagesAreLinked() {
        #expect(FoodSourceLink.url("javascript:alert(1)") == nil)
        #expect(FoodSourceLink.url("http://acme.example/bar") == nil)
        #expect(FoodSourceLink.url("https:///bar") == nil)
        #expect(FoodSourceLink.url("https://www.acme.example/bar").flatMap(FoodSourceLink.host) == "acme.example")
    }

    @Test func failedReplyIsRetriedWithTheSameTurnsAndTheUnsavedCard() async throws {
        let requests = LockIsolated<[ChatRequest]>([])
        var card = try makeCard()
        card.logs.removeLast()
        var state = makeState(card: card)
        state.card?.foods[0].save = .saved
        state.composerText = "  two rotis  "
        let store = makeStore(state)
        store.dependencies.assistantChatClient.reply = { request in
            requests.withValue { $0.append(request) }
            if requests.value.count == 1 {
                throw AssistantServiceError.timedOut
            }
            return ChatReply(message: "Added.", webSearches: ["roti nutrition"])
        }

        await store.send(.sendTapped)
        await store.receive(\.replied)
        #expect(store.state.request == .failed(.timedOut))
        await store.send(.retryTapped)
        await store.receive(\.replied)

        #expect(requests.value.count == 2)
        #expect(requests.value[0] == requests.value[1])
        let request = try #require(requests.value.first)
        #expect(request.conversation.turns.map(\.text) == ["two rotis"])
        #expect(request.card == ChatCard(foods: [], logs: card.logs))
        #expect(request.localTime == "09:30")
        #expect(request.country == nil, "The server rejects countries it does not know.")
        #expect(store.state.messages.last?.kind == .assistant(webSearches: ["roti nutrition"]))
        #expect(store.state.card?.logs.count == 1, "A reply without a card keeps the one on screen.")
    }

    @Test func cancelPutsTheMessageBackAndIgnoresTheLateReply() async {
        var state = makeState()
        state.composerText = "dal"
        let store = makeStore(state)
        store.dependencies.assistantChatClient.reply = { _ in
            try await Task.never()
        }
        await store.send(.sendTapped)
        await store.send(.composerChanged("and rice"))
        await store.send(.cancelTapped)
        #expect(store.state.composerText == "dal\nand rice")
        #expect(store.state.messages.isEmpty)
        await store.send(.replied(requestID: UUID(0), .success(ChatReply(message: "Late"))))
        #expect(store.state.messages.isEmpty)
    }

    @Test func longChatsSendTheNewestTurnsStartingWithTheUser() throws {
        var state = makeState()
        for turn in 0 ..< 15 {
            state.append(.user, "u\(turn)")
            state.append(.assistant(webSearches: []), "a\(turn)")
        }
        state.append(.user, "last")
        let turns = try #require(AssistantChat.conversation(from: state.messages)).turns
        #expect(turns.count == 19)
        #expect(turns.first?.text == "u6")
        #expect(turns.last?.text == "last")
    }

    @Test func savingWritesFoodsFirstThenPointsTheirLogsAtTheSavedFood() async throws {
        let created = LockIsolated<[CustomFoodWriteRequest]>([])
        let submitted = LockIsolated<[LogSubmissionDraft]>([])
        let store = try makeStore(makeState(card: makeCard()))
        store.dependencies.customFoodEditorClient.create = { _, request in
            created.withValue { $0.append(request) }
            return "product-9"
        }
        store.dependencies.libraryLogClient.submit = { drafts, _, _, completion in
            submitted.withValue { $0 += drafts }
            completion(.success(drafts.map { WidgetTestSupport.foodLog(date: $0.date) }))
        }

        await saveAll(store)

        #expect(created.value.map(\.sourceURL) == ["https://www.acme.example/bar"])
        #expect(submitted.value.map(\.item) == [.adHoc(name: "Roti", brand: nil), .product(id: "product-9")])
        #expect(submitted.value.map { $0.nutrients?.count } == [2, nil])
        #expect(store.state.card?.isFullySaved == true)
        #expect(store.state.card?.unsaved == nil)
        #expect(!store.state.isSaving)
        #expect(store.state.messages.map(\.kind) == [.saved])
    }

    @Test func aFailedFoodKeepsItsLogUnsavedAndSavesTheRest() async throws {
        let submitted = LockIsolated<[LogSubmissionItem]>([])
        let store = try makeStore(makeState(card: makeCard()))
        store.dependencies.customFoodEditorClient.create = { _, _ in
            throw CustomFoodServiceError.failed("No room")
        }
        store.dependencies.libraryLogClient.submit = { drafts, _, _, completion in
            submitted.withValue { $0 += drafts.map(\.item) }
            completion(.success(drafts.map { WidgetTestSupport.foodLog(date: $0.date) }))
        }

        await saveAll(store)
        #expect(store.state.card?.foods.map(\.save) == [.failed("No room")])
        #expect(store.state.card?.savedCount == 1)
        #expect(store.state.card?.savable == [.food("food_1"), .log("log_2")])
        #expect(submitted.value == [.adHoc(name: "Roti", brand: nil)])

        store.dependencies.customFoodEditorClient.create = { _, _ in "product-9" }
        await store.send(.rowSaveTapped(.log("log_2")))
        await store.finish()
        await store.skipReceivedActions(strict: false)
        #expect(submitted.value == [.adHoc(name: "Roti", brand: nil), .product(id: "product-9")])
        #expect(store.state.card?.isFullySaved == true)
    }

    @Test func anUncertainSaveIsNeverRepeatedBySaveAll() async throws {
        var card = try makeCard()
        card.foods = []
        card.logs.removeLast()
        let attempts = LockIsolated(0)
        let store = makeStore(makeState(card: card))
        store.dependencies.libraryLogClient.submit = { _, _, _, completion in
            attempts.withValue { $0 += 1 }
            completion(.failure(.uncertain("Timed out")))
        }
        await saveAll(store)
        await saveAll(store)
        #expect(attempts.value == 1)
        #expect(store.state.card?.logs.map(\.save) == [.uncertain("Timed out")])

        store.dependencies.assistantChatClient.reply = { ChatReply(message: "Here it is.", card: $0.card) }
        await store.send(.composerChanged("show it again"))
        await store.send(.sendTapped)
        await store.receive(\.replied)
        await saveAll(store)
        #expect(attempts.value == 1, "A reply that repeats the card must not clear the mark.")
    }

    @Test func aRetryAfterSavingStillEndsWithTheFailedMessage() async throws {
        let turns = LockIsolated<[[String]]>([])
        var card = try makeCard()
        card.foods = []
        card.logs.removeLast()
        let store = makeStore(makeState(card: card))
        store.dependencies.assistantChatClient.reply = { request in
            turns.withValue { $0.append(request.conversation.turns.map(\.text)) }
            throw AssistantServiceError.timedOut
        }
        store.dependencies.libraryLogClient.submit = { drafts, _, _, completion in
            completion(.success(drafts.map { WidgetTestSupport.foodLog(date: $0.date) }))
        }
        await store.send(.composerChanged("now add tea"))
        await store.send(.sendTapped)
        await store.receive(\.replied)
        await saveAll(store)
        await store.send(.retryTapped)
        await store.receive(\.replied)
        #expect(turns.value.last?.count == 2)
        #expect(turns.value.last?.last == "now add tea")
    }

    @Test func removingANewFoodKeepsItsLogAsAOneOff() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowRemoved(.food("food_1")))
        #expect(store.state.card?.logs.map(\.log.item) == [.oneOff, .oneOff])
        await store.send(.rowRemoved(.log("log_1")))
        await store.send(.rowRemoved(.log("log_2")))
        #expect(store.state.card == nil)
    }

    @Test func editingAFoodUpdatesTheLogsThatUseIt() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowTapped(.food("food_1")))
        await store.send(\.editor.nutrientChanged, (code: "ENERGY_KCAL", "500"))
        await store.send(\.editor.servingChanged, (id: 0, "60"))
        await store.send(\.editor.doneTapped)
        await store.receive(\.editor.delegate)
        let log = try #require(store.state.card?.logs.last?.log)
        #expect(log.nutrients.first { $0.code == "ENERGY_KCAL" }?.amount == "300")
        #expect(log.nutrients.first { $0.code == "PROTEIN_G" }?.amount == "18")
        #expect(log.nutrients.first { $0.code == "PROTEIN_G" }?.unit == "g")
        #expect(store.state.card?.foods.first?.food.changedCodes == ["FAT_G", "ENERGY_KCAL"])
    }

    @Test func theEditorChangesEverythingAFoodStores() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        store.dependencies.customFoodEditorClient.definitions = { _ in
            [
                NutrientDefinition(code: "ENERGY_KCAL", name: "Energy", unit: "kcal", category: "energy"),
                NutrientDefinition(code: "IRON_MG", name: "Iron", unit: "mg", category: "mineral"),
            ]
        }
        await store.send(.rowTapped(.food("food_1")))
        await store.send(\.editor.appeared)
        await store.receive(\.editor.definitionsLoaded)
        #expect(store.state.editor?.missingNutrients.map(\.code) == ["IRON_MG"])
        let iron = try #require(store.state.editor?.missingNutrients.first)
        await store.send(\.editor.nutrientAdded, iron)
        await store.send(\.editor.nutrientChanged, (code: "IRON_MG", "2,5"))
        await store.send(\.editor.categoriesChanged, "Snack, snack, bars")
        await store.send(\.editor.barcodeChanged, "8901 0630-10031")
        await store.send(\.editor.servingUnitChanged, (id: 0, "piece"))
        await store.send(\.editor.servingAdded)
        await store.send(\.editor.servingUnitChanged, (id: 1, "box"))
        await store.send(\.editor.servingChanged, (id: 1, "300"))
        await store.send(\.editor.doneTapped)
        await store.receive(\.editor.delegate)

        let food = try #require(store.state.card?.foods.first?.food)
        #expect(food.draft.categories == ["snack", "bars"])
        #expect(food.draft.barcode == "8901063010031")
        #expect(food.draft.servings.map(\.unit) == ["piece", "box"])
        #expect(food.draft.defaultUnit == "piece", "The default portion follows its renamed serving.")
        #expect(food.draft.nutrients.last == AssistantDraftNutrient(code: "IRON_MG", amountPer100g: "2.5"))
        #expect(food.changedCodes == ["FAT_G", "IRON_MG"])
    }

    @Test func changingAPortionScalesItsTotalsWithoutDrift() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowTapped(.log("log_1")))
        for amount in ["3", "", "7", "1,5"] {
            await store.send(\.editor.amountChanged, amount)
        }
        await store.send(\.editor.doneTapped)
        await store.receive(\.editor.delegate)
        let log = try #require(store.state.card?.logs.first?.log)
        #expect(log.quantity.amount == "1.5")
        #expect(log.nutrients.map(\.amount) == ["180", "5.25"])
    }

    @Test func aBlankCoreNutrientKeepsTheEditorOpen() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowTapped(.food("food_1")))
        await store.send(\.editor.nutrientChanged, (code: "FAT_G", " "))
        await store.send(\.editor.doneTapped)
        #expect(store.state.editor?.error != nil)
        #expect(try store.state.card == AssistantChat.Card(makeCard()))
    }

    @Test func newChatAsksOnlyWhenACardIsUnsaved() async throws {
        let store = try makeStore(makeState(card: makeCard(), messages: ["hi"]))
        await store.send(.newChatTapped)
        #expect(store.state.isConfirmingNewChat)
        #expect(store.state.messages.count == 1)
        await store.send(.newChatConfirmed)
        #expect(store.state.messages.isEmpty)
        #expect(store.state.card == nil)
        #expect(store.state.conversationID == nil)
    }

    @Test func aServerWithoutChatShowsTheTabAsUnavailable() async {
        var state = makeState()
        state.status = .idle
        let store = makeStore(state)
        store.dependencies.assistantChatClient.status = { AssistantStatus(enabled: false, supportsImages: false) }
        await store.send(.appeared)
        await store.receive(\.statusCompleted)
        #expect(store.state.status == .disabled)
    }

    // MARK: - Editing saved foods

    /// The card with its food changed from a new one into an edit of `product-3`.
    private func makeEditCard() throws -> ChatCard {
        var json = try #require(JSONSerialization.jsonObject(with: Data(Self.cardJSON.utf8)) as? [String: Any])
        var foods = try #require(json["foods"] as? [[String: Any]])
        var before = try #require(foods[0]["draft"] as? [String: Any])
        before["nutrients"] = [
            ["code": "ENERGY_KCAL", "amount_per_100g": "300"], ["code": "PROTEIN_G", "amount_per_100g": "30"],
            ["code": "CARBS_G", "amount_per_100g": "40"], ["code": "FAT_G", "amount_per_100g": "13.333333"],
            ["code": "SODIUM_MG", "amount_per_100g": "20"],
        ]
        foods[0]["source"] = ["kind": "saved"]
        foods[0]["edits"] = [
            "food_id": "product-3", "updated_at": "2026-12-27T09:00:00.123456Z", "before": before,
        ]
        json["foods"] = foods
        return try JSONDecoder().decode(ChatCard.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func anEditShowsOnlyWhatChanges() throws {
        let food = try #require(makeEditCard().foods.first)
        #expect(food.changes.map(\.before) == ["300 kcal", "20 mg"])
        #expect(food.changes.map(\.after) == ["400 kcal", nil])
    }

    @Test func savingAnEditUpdatesTheFoodTheChatRead() async throws {
        let updates = LockIsolated<[(String, CustomFoodWriteRequest)]>([])
        let submitted = LockIsolated<[LogSubmissionItem]>([])
        let store = try makeStore(makeState(card: makeEditCard()))
        store.dependencies.customFoodEditorClient.create = { _, _ in
            Issue.record("An edit must not create a food")
            return "wrong"
        }
        store.dependencies.customFoodEditorClient.update = { _, id, request in
            updates.withValue { $0.append((id, request)) }
            return id
        }
        store.dependencies.libraryLogClient.submit = { drafts, _, _, completion in
            submitted.withValue { $0 += drafts.map(\.item) }
            completion(.success(drafts.map { WidgetTestSupport.foodLog(date: $0.date) }))
        }
        await saveAll(store)
        #expect(updates.value.map(\.0) == ["product-3"])
        #expect(updates.value.first?.1.expectedUpdatedAt == "2026-12-27T09:00:00.123456Z")
        #expect(submitted.value.last == .product(id: "product-3"))
    }

    @Test func aFoodChangedElsewhereIsNotOverwrittenAndHoldsItsLog() async throws {
        let store = try makeStore(makeState(card: makeEditCard()))
        store.dependencies.customFoodEditorClient.update = { _, _, _ in
            throw CustomFoodServiceError.conflict("changed")
        }
        await saveAll(store)
        #expect(store.state.card?.foods.map(\.save) == [.failed(String(localized: "chat.save.foodChanged"))])
        #expect(store.state.card?.savable == [.food("food_1"), .log("log_2")])
    }

    @Test func droppingAnEditLogsTheFoodAsItIs() async throws {
        let store = try makeStore(makeState(card: makeEditCard()))
        await store.send(.rowRemoved(.food("food_1")))
        let log = try #require(store.state.card?.logs.last?.log)
        #expect(log.item == .product(id: "product-3"))
        #expect(log.nutrients.first { $0.code == "ENERGY_KCAL" }?.amount == "150")
    }

    // MARK: - Photos and barcodes

    private func photo(_ index: Int) -> AssistantPhoto {
        AssistantPhoto(id: UUID(index), jpegData: Data([UInt8(index)]), thumbnail: Data())
    }

    @Test func everyRequestCarriesAllPhotosAndSaysWhichTurnTheyCameWith() async throws {
        let requests = LockIsolated<[ChatRequest]>([])
        var state = makeState()
        state.attachments.photos = [photo(1), photo(2)]
        let store = makeStore(state)
        store.dependencies.assistantChatClient.reply = { request in
            requests.withValue { $0.append(request) }
            return ChatReply(message: "ok")
        }
        await store.send(.sendTapped)
        await store.receive(\.replied)
        #expect(store.state.attachments.isEmpty)

        await store.send(.attachments(.scanTapped))
        await store.send(.attachments(.scanner(.presented(.delegate(.captured("8901063010031"))))))
        #expect(store.state.attachments.scanner == nil)
        await store.send(.sendTapped)
        await store.receive(\.replied)

        #expect(requests.value.map { $0.photos.map(\.id) } == [[UUID(1), UUID(2)], [UUID(1), UUID(2)]])
        let turns = try #require(requests.value.last?.conversation.turns)
        #expect(turns.map(\.photos) == [2, 0, 0])
        #expect(turns.map(\.barcode) == [nil, nil, "8901063010031"])
        #expect(store.state.attachments.sentPhotoCount == 2)
    }

    @Test func aRefusedPhotoLeavesTheChatSoLaterMessagesWork() async {
        var state = makeState(messages: ["hi"])
        state.composerText = "this label"
        state.attachments.photos = [photo(1)]
        let store = makeStore(state)
        store.dependencies.assistantChatClient.reply = { _ in throw AssistantServiceError.photosRejected("bad") }
        await store.send(.sendTapped)
        await store.receive(\.replied)
        #expect(store.state.messages.map(\.text) == ["hi"])
        #expect(store.state.composerText == "this label")
        #expect(store.state.attachments.photos == [photo(1)])
        #expect(store.state.attachments.sentPhotoCount == 0)
        #expect(!store.state.canRetry)
    }

    @Test func photosStopAtTheChatLimit() async {
        var state = makeState()
        state.attachments.sentPhotoCount = 6
        let photos = [photo(1), photo(2)]
        let store = makeStore(state)
        store.dependencies.assistantPhotoProcessor = AssistantPhotoProcessor(process: { _ in photos })
        await store.send(.attachments(.photosPicked([PhotosPickerItem](
            repeating: PhotosPickerItem(itemIdentifier: "p"), count: 3,
        ))))
        #expect(store.state.attachments.photoError == AssistantPhotoError.tooMany.message)
        await store.send(.attachments(.photoTaken(Data([1]))))
        #expect(!store.state.canSend, "A photo still being prepared would be left behind.")
        await store.receive(\.attachments.photosProcessed)
        #expect(!store.state.attachments.canAddPhotos)
        #expect(store.state.canSend, "A photo is enough without text.")
    }

    @Test func aPickedPhotoThatCannotBeReadKeepsTheOthers() async {
        let photo = photo(1)
        let loads = LockIsolated(0)
        let store = makeStore(makeState())
        store.dependencies.assistantPhotoProcessor = AssistantPhotoProcessor(
            process: { $0.map { _ in photo } },
            loadPickerItem: { _ in
                if loads.withValue({ $0 += 1; return $0 }) == 1 {
                    throw AssistantPhotoError.unreadable
                }
                return Data([1])
            },
        )
        await store.send(.attachments(.photosPicked([
            PhotosPickerItem(itemIdentifier: "a"), PhotosPickerItem(itemIdentifier: "b"),
        ])))
        await store.receive(\.attachments.photosProcessed)
        #expect(store.state.attachments.photos == [photo])
        #expect(store.state.attachments.photoError == AssistantPhotoError.unreadable.message)
    }

    @Test func aScannedBarcodeGetsItsNameOnlyWhileItIsAttached() async throws {
        let hit = try barcodeLookupFixture()
        let store = makeStore(makeState())
        store.dependencies.barcodeClient = BarcodeClient(lookup: { _ in hit })
        await store.send(.attachments(.scanTapped))
        await store.send(.attachments(.scanner(.presented(.delegate(.captured("0123456789012"))))))
        #expect(store.state.canSend)
        await store.receive(\.attachments.productNamed)
        #expect(store.state.attachments.barcode?.name == "Native QA Apple")
        await store.send(.attachments(.barcodeRemoved))
        await store.send(.attachments(.productNamed(code: "0123456789012", name: "Late")))
        #expect(store.state.attachments.barcode == nil)
    }
}

@MainActor
@Suite(.isolatedDependencies)
final class ChatRowEditorTests {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 27)

    private func editor(item: String) throws -> TestStoreOf<ChatRowEditor> {
        let log = try JSONDecoder().decode(ChatCardLog.self, from: Data("""
        {
          "id": "log_1", "log_date": "2026-12-27", "meal_slot": null, "item": \(item),
          "name": "Roti", "brand": null, "quantity": {"amount": "1", "unit": "piece"},
          "nutrients": [{"code": "ENERGY_KCAL", "amount": "2000", "unit": "kcal"}], "assumptions": []
        }
        """.utf8))
        let context = RequestContext(accountID: "account", generation: 1, presentationID: UUID(0))
        let store = TestStore(
            initialState: ChatRowEditor.State(log: log, today: today, requestContext: context),
        ) { ChatRowEditor() } withDependencies: { $0.dismiss = DismissEffect {} }
        store.exhaustivity = .off
        return store
    }

    @Test func scalingAOneOffPastTheNutrientLimitIsRejected() async throws {
        let store = try editor(item: #"{"type": "one_off"}"#)
        await store.send(.amountChanged("1000000"))
        await store.send(.doneTapped)
        #expect(store.state.error == String(
            format: String(localized: "library.nutrient.tooLarge"), logNutritionLabel(for: "ENERGY_KCAL"),
        ))
    }

    @Test func aFoodLogIsNotHeldToTheEnteredNutrientLimit() async throws {
        let store = try editor(item: #"{"type": "new_food", "food_id": "food_1"}"#)
        await store.send(.amountChanged("1000000"))
        await store.send(.doneTapped)
        #expect(store.state.error == nil)
    }
}
