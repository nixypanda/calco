@testable import CalCo
import ComposableArchitecture
import Foundation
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
          "default_quantity": "1", "default_unit": "bar",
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
        }
      }],
      "logs": [
        {
          "log_date": "2026-12-27", "meal_slot": "lunch", "item": {"type": "one_off"},
          "name": "Roti", "brand": null, "quantity": {"amount": "2", "unit": "piece"},
          "nutrients": [
            {"code": "ENERGY_KCAL", "amount": "240", "unit": "kcal"},
            {"code": "PROTEIN_G", "amount": "7", "unit": "g"}
          ]
        },
        {
          "log_date": "2026-12-27", "meal_slot": "late_night_snack",
          "item": {"type": "new_food", "food_id": "food_1"},
          "name": "Protein bar", "brand": "Acme", "quantity": {"amount": "1", "unit": "bar"},
          "nutrients": [{"code": "ENERGY_KCAL", "amount": "200", "unit": "kcal"}]
        }
      ]
    }
    """

    private func makeCard() throws -> ChatCard {
        try JSONDecoder().decode(ChatCard.self, from: Data(Self.cardJSON.utf8))
    }

    private func makeState(card: ChatCard? = nil, messages: [String] = []) -> AssistantChat.State {
        var state = AssistantChat.State(accountID: "acct-1", sessionGeneration: 7, today: today)
        state.status = .enabled(AssistantStatus(enabled: true, supportsImages: false, supportsChat: true))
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
        await store.send(.cancelTapped)
        #expect(store.state.composerText == "dal")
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
        #expect(store.state.card?.savable == [.food("food_1"), .log(1)])
        #expect(submitted.value == [.adHoc(name: "Roti", brand: nil)])

        store.dependencies.customFoodEditorClient.create = { _, _ in "product-9" }
        await store.send(.rowSaveTapped(.log(1)))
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
    }

    @Test func removingANewFoodKeepsItsLogAsAOneOff() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowRemoved(.food("food_1")))
        #expect(store.state.card?.logs.map(\.log.item) == [.oneOff, .oneOff])
        await store.send(.rowRemoved(.log(0)))
        await store.send(.rowRemoved(.log(1)))
        #expect(store.state.card == nil)
    }

    @Test func editingAFoodUpdatesTheLogsThatUseIt() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowTapped(.food("food_1")))
        await store.send(\.editor.nutrientChanged, (code: "ENERGY_KCAL", "500"))
        await store.send(\.editor.servingChanged, (unit: "bar", "60"))
        await store.send(\.editor.doneTapped)
        await store.receive(\.editor.delegate)
        let log = try #require(store.state.card?.logs.last?.log)
        #expect(log.nutrients.first { $0.code == "ENERGY_KCAL" }?.amount == "300")
        #expect(log.nutrients.first { $0.code == "PROTEIN_G" }?.amount == "18")
        #expect(log.nutrients.first { $0.code == "PROTEIN_G" }?.unit == "g")
    }

    @Test func changingAPortionScalesItsTotalsWithoutDrift() async throws {
        let store = try makeStore(makeState(card: makeCard()))
        await store.send(.rowTapped(.log(0)))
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
        store.dependencies.assistantClient.status = { AssistantStatus(enabled: true, supportsImages: true) }
        await store.send(.appeared)
        await store.receive(\.statusCompleted)
        #expect(store.state.status == .disabled)
    }
}
