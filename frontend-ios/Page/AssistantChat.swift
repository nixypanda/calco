import ComposableArchitecture
import Foundation
import SwiftUI

/// The AI tab: a chat whose replies propose foods and logs on a card. Nothing is
/// written until the user saves the card.
@Reducer
public struct AssistantChat {
    public struct Message: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case user
            case assistant(webSearches: [String])
            /// What the user saved from a card. It is sent as the user's own words, so the
            /// model knows and never learns to claim a save itself.
            case saved
        }

        public let id: Int
        public let kind: Kind
        public let text: String
    }

    public enum Request: Equatable, Sendable {
        case idle
        case sending(requestID: UUID, messageID: Int?)
        case failed(AssistantServiceError)
    }

    public enum RowSave: Equatable, Sendable {
        case pending
        case saving
        case saved
        case failed(String)
        /// The server may have saved it, so saving everything skips it.
        case uncertain(String)

        var isEditable: Bool {
            switch self {
            case .pending, .failed, .uncertain: true
            case .saving, .saved: false
            }
        }
    }

    public struct FoodRow: Equatable, Identifiable, Sendable {
        public var food: ChatCardFood
        public var save: RowSave = .pending

        public var id: String {
            food.id
        }
    }

    public struct LogRow: Equatable, Identifiable, Sendable {
        public let id: Int
        public var log: ChatCardLog
        public var save: RowSave = .pending
    }

    public enum RowID: Equatable, Hashable, Sendable {
        case food(String)
        case log(Int)
    }

    public struct Card: Equatable, Sendable {
        public var foods: [FoodRow]
        public var logs: [LogRow]

        init(_ card: ChatCard) {
            foods = card.foods.map { FoodRow(food: $0) }
            logs = card.logs.enumerated().map { LogRow(id: $0.offset, log: $0.element) }
        }

        var saves: [RowSave] {
            foods.map(\.save) + logs.map(\.save)
        }

        public var savedCount: Int {
            saves.count { $0 == .saved }
        }

        public var count: Int {
            foods.count + logs.count
        }

        public var isFullySaved: Bool {
            savedCount == count
        }

        /// Rows that "Save all" writes: foods first, because logs can use them.
        var savable: [RowID] {
            func isSavable(_ save: RowSave) -> Bool {
                switch save {
                case .pending, .failed: true
                case .saving, .saved, .uncertain: false
                }
            }
            return foods.filter { isSavable($0.save) }.map { .food($0.id) }
                + logs.filter { isSavable($0.save) }.map { .log($0.id) }
        }

        /// The rows still to save, as the server knows them.
        var unsaved: ChatCard? {
            let card = ChatCard(
                foods: foods.filter { $0.save != .saved }.map(\.food),
                logs: logs.filter { $0.save != .saved }.map(\.log),
            )
            return card.foods.isEmpty && card.logs.isEmpty ? nil : card
        }

        public var totalKcal: Decimal {
            logs.reduce(0) { $0 + $1.log.energyKcal }
        }
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let accountID: String
        public let sessionGeneration: UInt64
        public var today: LocalDiaryDate
        public var status: FoodAssistant.Status = .idle
        public var conversationID: UUID?
        public var messages: [Message] = []
        public var composerText = ""
        public var composerError: String?
        public var request: Request = .idle
        public var card: Card?
        public var saveQueue: [RowID] = []
        public var savingRow: RowID?
        public var savedNames: [String] = []
        public var isConfirmingNewChat = false
        @Presents public var editor: ChatRowEditor.State?
        var nextMessageID = 0

        public init(accountID: String, sessionGeneration: UInt64, today: LocalDiaryDate) {
            self.accountID = accountID
            self.sessionGeneration = sessionGeneration
            self.today = today
        }

        public var isSending: Bool {
            if case .sending = request {
                true
            } else {
                false
            }
        }

        public var isSaving: Bool {
            savingRow != nil
        }

        public var canSend: Bool {
            !isSending && !isSaving
                && !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public var canChangeCard: Bool {
            !isSending && !isSaving
        }

        public var canRetry: Bool {
            guard case let .failed(error) = request, canChangeCard else { return false }
            switch error {
            case .rateLimited, .providerUnavailable, .networkUnavailable, .timedOut, .server,
                 .invalidResponse:
                return true
            case .incomplete, .photosRejected, .disabled, .invalidInput, .sessionExpired, .cancelled:
                return false
            }
        }

        var hasUnsavedCard: Bool {
            card.map { !$0.isFullySaved } ?? false
        }

        var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: conversationID ?? UUID(uuid: UUID_NULL),
            )
        }

        mutating func append(_ kind: Message.Kind, _ text: String) {
            messages.append(Message(id: nextMessageID, kind: kind, text: text))
            nextMessageID += 1
        }
    }

    public enum Action: Equatable, Sendable {
        case appeared
        case retryStatus
        case statusCompleted(requestID: UUID, Result<AssistantStatus, AssistantServiceError>)
        case composerChanged(String)
        case sendTapped
        case retryTapped
        case cancelTapped
        case replied(requestID: UUID, Result<ChatReply, AssistantServiceError>)
        case newChatTapped
        case newChatConfirmed
        case newChatCancelled
        case rowTapped(RowID)
        case rowRemoved(RowID)
        case rowSaveTapped(RowID)
        case saveAllTapped
        case foodSaved(id: String, Result<String, LibraryFailure>)
        case logSaved(id: Int, LogSubmissionServiceResult)
        case todayChanged(LocalDiaryDate)
        case editor(PresentationAction<ChatRowEditor.Action>)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case diaryMutated(DiaryMutationDelivery)
        case sessionExpired
    }

    public struct Client: Sendable {
        public var reply: @Sendable (ChatRequest) async throws -> ChatReply
        public var timeZoneIdentifier: @Sendable () -> String
        public var country: @Sendable () -> String?

        public init(
            reply: @escaping @Sendable (ChatRequest) async throws -> ChatReply,
            timeZoneIdentifier: @escaping @Sendable () -> String = { TimeZone.current.identifier },
            country: @escaping @Sendable () -> String? = { Locale.current.region?.identifier },
        ) {
            self.reply = reply
            self.timeZoneIdentifier = timeZoneIdentifier
            self.country = country
        }

        public static func live(service: any AssistantServicing) -> Self {
            Self(reply: { try await service.chat($0) })
        }
    }

    private enum CancelID {
        case status
        case reply
    }

    @Dependency(\.assistantClient) private var assistantClient
    @Dependency(\.assistantChatClient) private var chatClient
    @Dependency(\.customFoodEditorClient) private var foodClient
    @Dependency(\.libraryLogClient) private var logClient
    @Dependency(\.uuid) private var uuid
    @Dependency(\.date) private var date

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .appeared:
                switch state.status {
                case .idle, .failed: return loadStatus(&state)
                case .loading, .enabled, .disabled: return .none
                }

            case .retryStatus:
                return loadStatus(&state)

            case let .statusCompleted(requestID, result):
                guard state.status == .loading(requestID: requestID) else { return .none }
                switch result {
                case let .success(status):
                    state.status = status.enabled && status.supportsChat ? .enabled(status) : .disabled
                case .failure(.disabled):
                    state.status = .disabled
                case .failure(.cancelled):
                    state.status = .idle
                case let .failure(error):
                    state.status = .failed(error)
                    if error == .sessionExpired {
                        return .send(.delegate(.sessionExpired))
                    }
                }
                return .none

            case let .composerChanged(text):
                state.composerText = text
                state.composerError = nil
                return .none

            case .sendTapped:
                guard state.canSend else { return .none }
                let text = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count <= AssistantConversationTurn.maximumMessageCharacters else {
                    state.composerError = AssistantConversationError.messageTooLong.message
                    return .none
                }
                state.composerText = ""
                state.composerError = nil
                let messageID = state.nextMessageID
                state.append(.user, text)
                return send(&state, messageID: messageID)

            case .retryTapped:
                guard state.canRetry else { return .none }
                return send(&state, messageID: nil)

            case .cancelTapped:
                guard case let .sending(_, messageID) = state.request else { return .none }
                state.request = .idle
                if let messageID, let index = state.messages.firstIndex(where: { $0.id == messageID }) {
                    let message = state.messages.remove(at: index)
                    if state.composerText.isEmpty {
                        state.composerText = message.text
                    }
                }
                return .cancel(id: CancelID.reply)

            case let .replied(requestID, result):
                guard case .sending(requestID, _) = state.request else { return .none }
                switch result {
                case let .success(reply):
                    state.request = .idle
                    state.append(.assistant(webSearches: reply.webSearches), reply.message)
                    if let card = reply.card {
                        state.card = card.foods.isEmpty && card.logs.isEmpty ? nil : Card(card)
                    }
                case .failure(.cancelled):
                    state.request = .idle
                case let .failure(error):
                    state.request = .failed(error)
                    if error == .disabled {
                        state.status = .disabled
                    }
                    if error == .sessionExpired {
                        return .send(.delegate(.sessionExpired))
                    }
                }
                return .none

            case .newChatTapped:
                guard !state.isSaving else { return .none }
                if state.hasUnsavedCard {
                    state.isConfirmingNewChat = true
                    return .none
                }
                return startNewChat(&state)

            case .newChatConfirmed:
                state.isConfirmingNewChat = false
                guard !state.isSaving else { return .none }
                return startNewChat(&state)

            case .newChatCancelled:
                state.isConfirmingNewChat = false
                return .none

            case let .rowTapped(row):
                guard state.canChangeCard, let card = state.card else { return .none }
                switch row {
                case let .food(id):
                    guard let food = card.foods.first(where: { $0.id == id }), food.save.isEditable else {
                        return .none
                    }
                    state.editor = ChatRowEditor.State(food: food.food, today: state.today)
                case let .log(id):
                    guard let log = card.logs.first(where: { $0.id == id }), log.save.isEditable else {
                        return .none
                    }
                    state.editor = ChatRowEditor.State(logID: id, log: log.log, today: state.today)
                }
                return .none

            case let .rowRemoved(row):
                guard state.canChangeCard else { return .none }
                remove(row, from: &state)
                return .none

            case let .rowSaveTapped(row):
                guard state.canChangeCard, let card = state.card else { return .none }
                var queue = [row]
                if case let .log(id) = row,
                   case let .newFood(foodID)? = card.logs.first(where: { $0.id == id })?.log.item
                {
                    queue.insert(.food(foodID), at: 0)
                }
                state.saveQueue = queue
                return saveNext(&state)

            case .saveAllTapped:
                guard state.canChangeCard, let card = state.card else { return .none }
                state.saveQueue = card.savable
                return saveNext(&state)

            case let .foodSaved(id, result):
                guard state.savingRow == .food(id) else { return .none }
                switch result {
                case let .success(productID):
                    setSave(.saved, for: .food(id), in: &state)
                    if let name = state.card?.foods.first(where: { $0.id == id })?.food.draft.name {
                        state.savedNames.append(name)
                    }
                    for index in state.card?.logs.indices ?? 0 ..< 0
                        where state.card?.logs[index].log.item == .newFood(foodID: id)
                    {
                        state.card?.logs[index].log.item = .product(id: productID)
                    }
                case let .failure(.uncertain(message)):
                    setSave(.uncertain(message), for: .food(id), in: &state)
                case let .failure(failure):
                    setSave(.failed(failure.message), for: .food(id), in: &state)
                    if failure == .unauthorized {
                        return expireDuringSave(&state)
                    }
                }
                return saveNext(&state)

            case let .logSaved(id, result):
                guard state.savingRow == .log(id) else { return .none }
                switch result {
                case let .success(logs):
                    setSave(.saved, for: .log(id), in: &state)
                    if let name = state.card?.logs.first(where: { $0.id == id })?.log.name {
                        state.savedNames.append(name)
                    }
                    return .concatenate(
                        .send(.delegate(.diaryMutated(DiaryMutationDelivery(
                            generation: state.sessionGeneration, logs: logs,
                        )))),
                        saveNext(&state),
                    )
                case let .failure(.uncertain(message)):
                    setSave(.uncertain(message), for: .log(id), in: &state)
                case let .failure(failure):
                    setSave(.failed(failure.message), for: .log(id), in: &state)
                    if failure == .unauthorized {
                        return expireDuringSave(&state)
                    }
                }
                return saveNext(&state)

            case let .todayChanged(today):
                state.today = today
                return .none

            case let .editor(.presented(.delegate(.foodEdited(food)))):
                guard let index = state.card?.foods.firstIndex(where: { $0.id == food.id }) else { return .none }
                state.card?.foods[index].food = food
                state.card?.foods[index].save = .pending
                for index in state.card?.logs.indices ?? 0 ..< 0 {
                    state.card?.logs[index].log.follow(food)
                }
                return .none

            case let .editor(.presented(.delegate(.logEdited(id, log)))):
                guard let index = state.card?.logs.firstIndex(where: { $0.id == id }) else { return .none }
                state.card?.logs[index].log = log
                state.card?.logs[index].save = .pending
                return .none

            case let .editor(.presented(.delegate(.removed(row)))):
                remove(row, from: &state)
                return .none

            case .editor, .delegate:
                return .none
            }
        }
        .ifLet(\.$editor, action: \.editor) {
            ChatRowEditor()
        }
    }

    private func loadStatus(_ state: inout State) -> Effect<Action> {
        let requestID = uuid()
        state.status = .loading(requestID: requestID)
        return .run { send in
            do {
                try await send(.statusCompleted(requestID: requestID, .success(assistantClient.status())))
            } catch {
                await send(.statusCompleted(requestID: requestID, .failure(Self.map(error))))
            }
        }
        .cancellable(id: CancelID.status, cancelInFlight: true)
    }

    private func send(_ state: inout State, messageID: Int?) -> Effect<Action> {
        guard let conversation = Self.conversation(from: state.messages) else { return .none }
        let requestID = uuid()
        let conversationID = state.conversationID ?? uuid()
        state.conversationID = conversationID
        state.request = .sending(requestID: requestID, messageID: messageID)
        let request = ChatRequest(
            conversationID: conversationID,
            conversation: conversation,
            today: state.today,
            localTime: Self.localTime(date.now, timeZone: chatClient.timeZoneIdentifier()),
            country: chatClient.country(),
            card: state.card?.unsaved,
        )
        return .run { send in
            do {
                try await send(.replied(requestID: requestID, .success(chatClient.reply(request))))
            } catch {
                await send(.replied(requestID: requestID, .failure(Self.map(error))))
            }
        }
        .cancellable(id: CancelID.reply, cancelInFlight: true)
    }

    private func startNewChat(_ state: inout State) -> Effect<Action> {
        let status = state.status
        let nextMessageID = state.nextMessageID
        state = State(
            accountID: state.accountID, sessionGeneration: state.sessionGeneration, today: state.today,
        )
        state.status = status
        state.nextMessageID = nextMessageID
        return .cancel(id: CancelID.reply)
    }

    private func remove(_ row: RowID, from state: inout State) {
        switch row {
        case let .food(id):
            guard let index = state.card?.foods.firstIndex(where: { $0.id == id }),
                  state.card?.foods[index].save.isEditable == true
            else { return }
            state.card?.foods.remove(at: index)
            // The portion totals are on the log, so it can still be logged without the food.
            for index in state.card?.logs.indices ?? 0 ..< 0
                where state.card?.logs[index].log.item == .newFood(foodID: id)
            {
                state.card?.logs[index].log.item = .oneOff
            }
        case let .log(id):
            guard let index = state.card?.logs.firstIndex(where: { $0.id == id }),
                  state.card?.logs[index].save.isEditable == true
            else { return }
            state.card?.logs.remove(at: index)
        }
        if state.card?.count == 0 {
            state.card = nil
        }
    }

    // MARK: - Saving

    /// Saves one row at a time, so a failure leaves the rows around it alone.
    private func saveNext(_ state: inout State) -> Effect<Action> {
        while !state.saveQueue.isEmpty {
            let row = state.saveQueue.removeFirst()
            switch row {
            case let .food(id):
                guard let food = state.card?.foods.first(where: { $0.id == id }),
                      food.save.isEditable else { continue }
                guard let request = food.food.writeRequest else {
                    setSave(.failed(String(localized: "assistant.draft.invalid")), for: row, in: &state)
                    continue
                }
                setSave(.saving, for: row, in: &state)
                state.savingRow = row
                let context = state.requestContext
                return .run { send in
                    do {
                        try await send(.foodSaved(id: id, .success(foodClient.create(context, request))))
                    } catch {
                        await send(.foodSaved(id: id, .failure(LibraryFailure.map(error))))
                    }
                }
            case let .log(id):
                guard let log = state.card?.logs.first(where: { $0.id == id }),
                      log.save.isEditable else { continue }
                guard let draft = log.log.submissionDraft(timeZone: chatClient.timeZoneIdentifier()) else {
                    setSave(.failed(String(localized: "chat.save.foodFirst")), for: row, in: &state)
                    continue
                }
                setSave(.saving, for: row, in: &state)
                state.savingRow = row
                let accountID = state.accountID
                let generation = state.sessionGeneration
                return .run { send in
                    let result = await logClient.submitAsync(
                        drafts: [draft], accountID: accountID, generation: generation,
                    )
                    await send(.logSaved(id: id, result))
                }
            }
        }
        finishSaving(&state)
        return .none
    }

    private func finishSaving(_ state: inout State) {
        state.savingRow = nil
        state.saveQueue = []
        guard !state.savedNames.isEmpty else { return }
        var seen: Set<String> = []
        let names = state.savedNames.filter { seen.insert($0).inserted }
        state.append(.saved, String(
            format: String(localized: "chat.saved.message"), names.formatted(.list(type: .and)),
        ))
        state.savedNames = []
    }

    private func expireDuringSave(_ state: inout State) -> Effect<Action> {
        finishSaving(&state)
        return .send(.delegate(.sessionExpired))
    }

    private func setSave(_ save: RowSave, for row: RowID, in state: inout State) {
        switch row {
        case let .food(id):
            guard let index = state.card?.foods.firstIndex(where: { $0.id == id }) else { return }
            state.card?.foods[index].save = save
        case let .log(id):
            guard let index = state.card?.logs.firstIndex(where: { $0.id == id }) else { return }
            state.card?.logs[index].save = save
        }
    }

    // MARK: - Requests

    /// The newest turns the server accepts, starting with something the user said.
    static func conversation(from messages: [Message]) -> AssistantConversation? {
        let turns = messages.suffix(AssistantConversation.maximumTurns)
            .drop { message in
                if case .assistant = message.kind {
                    true
                } else {
                    false
                }
            }
            .compactMap { message -> AssistantConversationTurn? in
                let limit = AssistantConversationTurn.maximumMessageCharacters
                switch message.kind {
                case .user, .saved:
                    return try? AssistantConversationTurn(role: .user, text: String(message.text.prefix(limit)))
                case .assistant:
                    return try? AssistantConversationTurn(role: .assistant, text: String(message.text.prefix(limit)))
                }
            }
        return try? AssistantConversation(turns: Array(turns))
    }

    static func localTime(_ date: Date, timeZone: String) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private static func map(_ error: Error) -> AssistantServiceError {
        if let error = error as? AssistantServiceError {
            return error
        }
        return error is CancellationError ? .cancelled : .server(error.localizedDescription)
    }
}

extension ChatCardFood {
    /// Nil when an amount is not a number the server can store.
    var writeRequest: CustomFoodWriteRequest? {
        var nutrients: [CustomFoodNutrientWrite] = []
        for nutrient in draft.nutrients {
            guard let amount = CatalogDecimal.parseNonNegative(nutrient.amountPer100g) else { return nil }
            nutrients.append(CustomFoodNutrientWrite(code: nutrient.code, amountPer100g: amount))
        }
        var servings: [CustomFoodServingWrite] = []
        for serving in draft.servings {
            guard let grams = CatalogDecimal.parseNonNegative(serving.gramsPerUnit), grams > 0 else { return nil }
            servings.append(CustomFoodServingWrite(unit: serving.unit, gramsPerUnit: grams))
        }
        return CustomFoodWriteRequest(
            name: draft.name,
            brand: draft.brand,
            categories: draft.categories,
            defaultQuantity: draft.defaultQuantity.flatMap(CatalogDecimal.parseNonNegative),
            defaultUnit: draft.defaultUnit,
            nutrients: nutrients,
            servings: servings,
            sourceURL: source.sourceURL,
        )
    }
}

extension ChatCardLog {
    /// Nil while the log still points at a food that has not been saved.
    func submissionDraft(timeZone: String) -> LogSubmissionDraft? {
        let item: LogSubmissionItem
        var ownNutrients: [NutrientAmountValue]?
        switch self.item {
        case let .product(id): item = .product(id: id)
        case let .meal(id): item = .meal(id: id)
        case .newFood: return nil
        case .oneOff:
            item = .adHoc(name: name, brand: brand)
            ownNutrients = nutrients
        }
        return LogSubmissionDraft(
            item: item,
            date: logDate,
            mealSlot: mealSlot,
            amount: quantity.amount,
            unit: quantity.unit,
            notes: nil,
            timeZone: timeZone,
            nutrients: ownNutrients,
        )
    }

    /// Takes the name and portion totals from an edited new food this log uses.
    mutating func follow(_ food: ChatCardFood) {
        guard item == .newFood(foodID: food.id) else { return }
        name = food.draft.name
        brand = food.draft.brand
        let gramsPerUnit = quantity.unit == "g"
            ? 1
            : food.draft.servings.first { $0.unit == quantity.unit }
            .flatMap { CatalogDecimal.parseNonNegative($0.gramsPerUnit) }
        guard let gramsPerUnit, let amount = CatalogDecimal.parseNonNegative(quantity.amount) else { return }
        let units = Dictionary(nutrients.map { ($0.code, $0.unit) }, uniquingKeysWith: { first, _ in first })
        nutrients = food.draft.nutrients.compactMap { nutrient in
            guard let per100g = CatalogDecimal.parseNonNegative(nutrient.amountPer100g) else { return nil }
            return NutrientAmountValue(
                code: nutrient.code,
                amount: CatalogDecimal.canonical(per100g * amount * gramsPerUnit / 100),
                unit: units[nutrient.code] ?? ChatNutrientUnit.unit(for: nutrient.code),
            )
        }
    }
}

public extension DependencyValues {
    var assistantChatClient: AssistantChat.Client {
        get { self[AssistantChatClientKey.self] }
        set { self[AssistantChatClientKey.self] = newValue }
    }
}

private enum AssistantChatClientKey: DependencyKey {
    static let liveValue = AssistantChat.Client(reply: { _ in throw AssistantServiceError.disabled })
    static let testValue = liveValue
}

public extension AssistantChat {
    struct Content: View {
        @Bindable private var store: StoreOf<AssistantChat>
        @FocusState private var isComposerFocused: Bool

        private static let bottomID = "chat.bottom"

        public init(store: StoreOf<AssistantChat>) {
            self.store = store
        }

        public var body: some View {
            NavigationStack {
                page
                    .navigationTitle(String(localized: "chat.title"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if !store.messages.isEmpty {
                            ToolbarItem(placement: .primaryAction) {
                                Button(String(localized: "chat.new")) { store.send(.newChatTapped) }
                                    .disabled(store.isSaving)
                                    .accessibilityIdentifier("chat.new")
                            }
                        }
                    }
            }
            .task { store.send(.appeared) }
            .alert(
                String(localized: "chat.new.confirm.title"),
                isPresented: Binding(
                    get: { store.isConfirmingNewChat },
                    set: {
                        if !$0 {
                            store.send(.newChatCancelled)
                        }
                    },
                ),
            ) {
                Button(String(localized: "assistant.discard"), role: .destructive) { store.send(.newChatConfirmed) }
                Button(String(localized: "assistant.keep"), role: .cancel) { store.send(.newChatCancelled) }
            } message: {
                Text(String(localized: "chat.new.confirm.message"))
            }
            .sheet(item: $store.scope(state: \.editor, action: \.editor)) { editor in
                ChatRowEditor.Content(store: editor)
            }
        }

        @ViewBuilder
        private var page: some View {
            switch store.status {
            case .idle, .loading:
                ContentState(kind: .loading(message: String(localized: "assistant.status.loading")))
                    .centeredContentWidth(560)
            case .disabled:
                ContentState(kind: .empty(
                    title: String(localized: "chat.disabled.title"),
                    message: String(localized: "chat.disabled.message"),
                    systemImage: "sparkles",
                    action: nil,
                    mascot: .empty,
                ))
                .padding()
                .centeredContentWidth(560)
                .accessibilityIdentifier("chat.disabled")
            case let .failed(error):
                ContentState.loadFailure(
                    message: error.message,
                    pose: .from(error),
                    retry: UiAction(
                        String(localized: "assistant.status.retry"), identifier: "chat.status.retry",
                    ) { store.send(.retryStatus) },
                )
                .padding()
                .centeredContentWidth(560)
            case .enabled:
                conversation
            }
        }

        private var conversation: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        if store.messages.isEmpty {
                            intro
                        }
                        ForEach(store.messages) { message in
                            messageView(message)
                        }
                        if let card = store.card {
                            cardView(card)
                        }
                        requestStatus
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomID)
                    }
                    .padding()
                }
                .adaptiveContentWidth(720)
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("chat.screen")
                .safeAreaInset(edge: .bottom, spacing: 0) { composer }
                .onChange(of: store.messages.last?.id) { _, _ in
                    guard let message = store.messages.last else { return }
                    withAnimation(.easeOut(duration: Motion.standard)) {
                        switch message.kind {
                        case .user:
                            proxy.scrollTo(Self.bottomID, anchor: .bottom)
                        case .assistant:
                            // A long card must not push the reply above it out of view.
                            proxy.scrollTo(message.id, anchor: .top)
                        case .saved:
                            break
                        }
                    }
                }
            }
        }

        private var intro: some View {
            ContentState(kind: .empty(
                title: String(localized: "chat.intro.title"),
                message: String(localized: "chat.intro.message"),
                systemImage: "sparkles",
                action: nil,
                mascot: .idle,
            ))
            .padding(.vertical, Spacing.xxl)
            .accessibilityIdentifier("chat.intro")
        }

        // MARK: - Messages

        @ViewBuilder
        private func messageView(_ message: Message) -> some View {
            switch message.kind {
            case .user:
                HStack(spacing: 0) {
                    Spacer(minLength: Spacing.xxl)
                    Text(verbatim: message.text)
                        .textSelection(.enabled)
                        .padding(Spacing.m)
                        .background(
                            Color.accentColor.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: CornerRadius.card),
                        )
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "assistant.transcript.you") + ", " + message.text)
                .accessibilityIdentifier("chat.message.\(message.id)")
            case let .assistant(webSearches):
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(webSearches, id: \.self) { search in
                        Label {
                            Text(verbatim: String(format: String(localized: "chat.searched"), search))
                        } icon: {
                            Image(systemName: "globe").accessibilityHidden(true)
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    Text(verbatim: message.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat.message.\(message.id)")
                }
            case .saved:
                Notice(message: message.text, tone: .success, messageIdentifier: "chat.message.\(message.id)")
            }
        }

        @ViewBuilder
        private var requestStatus: some View {
            switch store.request {
            case .idle:
                EmptyView()
            case .sending:
                HStack(spacing: Spacing.m) {
                    ContentState(kind: .loading(message: String(localized: "chat.thinking")), placement: .row)
                    Spacer(minLength: Spacing.s)
                    UiActionButton(action: UiAction(
                        String(localized: "diary.common.cancel"), identifier: "chat.cancel", prominence: .borderless,
                    ) { store.send(.cancelTapped) })
                }
            case let .failed(error):
                Notice(
                    message: error.message,
                    tone: .error,
                    font: .subheadline,
                    messageIdentifier: "chat.error",
                    action: store.canRetry ? UiAction(
                        String(localized: "assistant.retry"), identifier: "chat.retry",
                    ) { store.send(.retryTapped) } : nil,
                )
            }
        }

        // MARK: - Card

        private func cardView(_ card: Card) -> some View {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !card.foods.isEmpty {
                    sectionTitle(String(localized: "chat.card.newFood"))
                    ForEach(card.foods) { row in
                        foodRow(row)
                    }
                }
                ForEach(LogGroup.make(card.logs)) { group in
                    sectionTitle(group.title(today: store.today))
                    ForEach(group.rows) { row in
                        logRow(row)
                    }
                }
                Divider()
                cardFooter(card)
            }
            .padding(Spacing.l)
            .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat.card")
        }

        private func sectionTitle(_ title: String) -> some View {
            Text(verbatim: title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
        }

        private func foodRow(_ row: FoodRow) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                rowButton(.food(row.id), save: row.save) {
                    rowText(name: row.food.draft.name, brand: row.food.draft.brand) {
                        Text(verbatim: sourceText(row.food.source))
                    }
                } trailing: {
                    kcal(row.food.draft.nutrients.first { $0.code == NutrientCodes.energyKcal }?.amountPer100g)
                    Text(String(localized: "chat.card.per100g"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(row.food.source.warnings, id: \.self) { warning in
                    Notice(message: warning.message, tone: .warning, font: .footnote)
                }
                if case let .web(url) = row.food.source.kind {
                    Link(String(localized: "chat.card.openPage"), destination: url)
                        .font(.footnote)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("chat.food.\(row.id).source")
                }
                saveStatus(row.save, row: .food(row.id))
            }
        }

        private func logRow(_ row: LogRow) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                rowButton(.log(row.id), save: row.save) {
                    rowText(name: row.log.name, brand: row.log.brand) {
                        if let note = note(for: row.log.item) {
                            Text(verbatim: note)
                        }
                    }
                } trailing: {
                    kcal(row.log.nutrients.first { $0.code == NutrientCodes.energyKcal }?.amount)
                    Text(verbatim: row.log.quantity.described)
                        .numeral(.footnote)
                        .foregroundStyle(.secondary)
                }
                saveStatus(row.save, row: .log(row.id))
            }
        }

        private func rowButton(
            _ row: RowID,
            save: RowSave,
            @ViewBuilder leading: () -> some View,
            @ViewBuilder trailing: () -> some View,
        ) -> some View {
            Button {
                store.send(.rowTapped(row))
            } label: {
                HStack(alignment: .top, spacing: Spacing.m) {
                    leading()
                    Spacer(minLength: Spacing.s)
                    VStack(alignment: .trailing, spacing: Spacing.xxs) {
                        trailing()
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!save.isEditable || !store.canChangeCard)
            .contextMenu {
                if save.isEditable, store.canChangeCard {
                    Button(String(localized: "chat.editor.remove"), systemImage: "trash", role: .destructive) {
                        store.send(.rowRemoved(row))
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint(save.isEditable ? String(localized: "chat.card.editHint") : "")
            .accessibilityIdentifier(identifier(row))
        }

        private func rowText(
            name: String,
            brand: String?,
            @ViewBuilder note: () -> some View,
        ) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(verbatim: name)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                if let brand, !brand.isEmpty {
                    Text(verbatim: brand)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                note()
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
        }

        private func kcal(_ amount: String?) -> some View {
            Text(verbatim: amount.flatMap(CatalogDecimal.parseNonNegative).map(kcalText) ?? "—")
                .numeral(.body, weight: .semibold)
        }

        private func kcalText(_ value: Decimal) -> String {
            String(format: String(localized: "search.meal.kcal"), DisplayNumberFormat.trimmedDecimal(value, scale: 0))
        }

        @ViewBuilder
        private func saveStatus(_ save: RowSave, row: RowID) -> some View {
            switch save {
            case .pending:
                EmptyView()
            case .saving:
                ContentState(kind: .loading(message: String(localized: "chat.save.saving")), placement: .row)
                    .font(.footnote)
            case .saved:
                Notice(message: String(localized: "chat.save.saved"), tone: .success)
            case let .failed(message):
                Notice(
                    message: String(localized: "chat.save.notSaved") + " " + message,
                    tone: .error,
                    action: retrySave(row),
                )
            case let .uncertain(message):
                Notice(
                    message: message + " " + String(localized: "chat.save.uncertain"),
                    tone: .warning,
                    action: retrySave(row),
                )
            }
        }

        private func retrySave(_ row: RowID) -> UiAction {
            UiAction(
                String(localized: "assistant.retry"),
                identifier: identifier(row) + ".retry",
                isDisabled: !store.canChangeCard,
            ) { store.send(.rowSaveTapped(row)) }
        }

        private func identifier(_ row: RowID) -> String {
            switch row {
            case let .food(id): "chat.food.\(id)"
            case let .log(id): "chat.log.\(id)"
            }
        }

        private func sourceText(_ source: ChatFoodSource) -> String {
            switch source.kind {
            case let .web(url):
                String(format: String(localized: "chat.source.web"), FoodSourceLink.host(url) ?? "")
            case .user: String(localized: "chat.source.user")
            case .estimate: String(localized: "chat.source.estimate")
            }
        }

        private func note(for item: ChatCardItem) -> String? {
            switch item {
            case .product, .meal: nil
            case .newFood: String(localized: "chat.card.newFood")
            case .oneOff: String(localized: "chat.source.estimate")
            }
        }

        private func cardFooter(_ card: Card) -> some View {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !card.logs.isEmpty {
                    LabeledContent(String(localized: "chat.editor.total")) {
                        Text(verbatim: kcalText(card.totalKcal))
                            .numeral(.body, weight: .semibold)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chat.card.total")
                }
                if card.savedCount > 0 {
                    Text(String(format: String(localized: "chat.card.progress"), card.savedCount, card.count))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("chat.card.progress")
                } else {
                    Text(String(localized: "chat.card.editHint"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !card.savable.isEmpty || store.isSaving {
                    Button {
                        store.send(.saveAllTapped)
                    } label: {
                        PinnedActionLabel(
                            title: card.count == 1
                                ? String(localized: "chat.card.save")
                                : card.savedCount > 0
                                ? String(localized: "chat.card.saveRest")
                                : String(localized: "chat.card.saveAll"),
                            isBusy: store.isSaving,
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canChangeCard)
                    .accessibilityIdentifier("chat.card.save")
                }
            }
        }

        // MARK: - Composer

        private var composer: some View {
            VStack(alignment: .leading, spacing: Spacing.s) {
                if let error = store.composerError {
                    Notice(message: error, tone: .error, messageIdentifier: "chat.composer.error")
                }
                HStack(alignment: .bottom, spacing: Spacing.s) {
                    TextField(
                        store.card == nil
                            ? String(localized: "chat.composer.placeholder")
                            : String(localized: "chat.composer.followUp"),
                        text: Binding(
                            get: { store.composerText },
                            set: { store.send(.composerChanged($0)) },
                        ),
                        axis: .vertical,
                    )
                    .lineLimit(1 ... 5)
                    .focused($isComposerFocused)
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.m)
                    .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card))
                    .accessibilityLabel(String(localized: "assistant.composer.label"))
                    .accessibilityIdentifier("chat.composer")

                    Button {
                        isComposerFocused = false
                        store.send(.sendTapped)
                    } label: {
                        Image(systemName: "arrow.up")
                            .fontWeight(.semibold)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .disabled(!store.canSend)
                    .accessibilityLabel(String(localized: "chat.send"))
                    .accessibilityIdentifier("chat.send")
                }
            }
            .padding(.horizontal)
            .padding(.vertical, Spacing.s)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .background(FamilyPalette.paper)
        }
    }

    /// Card logs that share a day and meal, in the order they were proposed.
    internal struct LogGroup: Equatable, Identifiable {
        let date: LocalDiaryDate
        let slot: MealSlot?
        var rows: [LogRow]

        var id: String {
            date.formatted + (slot?.rawValue ?? "")
        }

        static func make(_ rows: [LogRow]) -> [LogGroup] {
            var groups: [LogGroup] = []
            for row in rows {
                if let index = groups.firstIndex(where: { $0.date == row.log.logDate && $0.slot == row.log.mealSlot }) {
                    groups[index].rows.append(row)
                } else {
                    groups.append(LogGroup(date: row.log.logDate, slot: row.log.mealSlot, rows: [row]))
                }
            }
            return groups
        }

        func title(today: LocalDiaryDate) -> String {
            let day = date.relativeDisplayTitle(today: today)
            return slot.map { "\(DiaryLabels.mealSlotName($0)) · \(day)" } ?? day
        }
    }
}
