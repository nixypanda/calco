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
        public var photos: [AssistantPhoto] = []
        public var barcode: ChatAttachments.ScannedBarcode?
    }

    public enum Status: Equatable, Sendable {
        case idle
        case loading(requestID: UUID)
        case enabled(AssistantStatus)
        case disabled
        case failed(AssistantServiceError)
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
        public var log: ChatCardLog
        public var save: RowSave = .pending

        public var id: String {
            log.id
        }
    }

    public enum RowID: Equatable, Hashable, Sendable {
        case food(String)
        case log(String)
    }

    public struct Card: Equatable, Sendable {
        public var foods: [FoodRow]
        public var logs: [LogRow]

        init(_ card: ChatCard) {
            foods = card.foods.map { FoodRow(food: $0) }
            logs = card.logs.map { LogRow(log: $0) }
        }

        /// A reply says nothing about a save that may have gone through. Without this, "Save all"
        /// after the next message could log the same food twice. The name is compared because
        /// the server can reuse the ID of a removed row.
        mutating func keepUncertain(from previous: Card?) {
            guard let previous else { return }
            for old in previous.foods {
                guard case .uncertain = old.save, let index = foods.firstIndex(where: {
                    $0.id == old.id && $0.food.draft.name == old.food.draft.name
                }) else { continue }
                foods[index].save = old.save
            }
            for old in previous.logs {
                guard case .uncertain = old.save, let index = logs.firstIndex(where: {
                    $0.id == old.id && $0.log.name == old.log.name
                }) else { continue }
                logs[index].save = old.save
            }
        }

        var rows: [RowID] {
            foods.map { .food($0.id) } + logs.map { .log($0.id) }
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
        public var status: Status = .idle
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
        public var attachments: ChatAttachments.State
        /// Rows showing every nutrient.
        public var expandedRows: Set<RowID> = []
        @Presents public var editor: ChatRowEditor.State?
        var nextMessageID = 0

        public init(accountID: String, sessionGeneration: UInt64, today: LocalDiaryDate) {
            self.accountID = accountID
            self.sessionGeneration = sessionGeneration
            self.today = today
            attachments = ChatAttachments.State(sessionGeneration: sessionGeneration)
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
            !isSending && !isSaving && attachments.processingID == nil
                && !(attachments.isEmpty
                    && composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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

        public var supportsImages: Bool {
            if case let .enabled(status) = status {
                status.supportsImages
            } else {
                false
            }
        }

        /// Whether the latest reply still has nothing to act on, so a photo is the likely next step.
        public var isWaitingForDetails: Bool {
            guard supportsImages, card == nil, request == .idle, attachments.canAddPhotos,
                  attachments.photos.isEmpty,
                  let reply = messages.last, case .assistant = reply.kind,
                  let question = messages.dropLast().last
            else { return false }
            return question.barcode != nil && question.photos.isEmpty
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

        /// Takes a message out of the chat so the user can change it and send it again.
        mutating func returnToComposer(_ messageID: Int) {
            guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
            let message = messages.remove(at: index)
            composerText = [message.text, composerText]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            attachments.photos = message.photos + attachments.photos
            attachments.barcode = attachments.barcode ?? message.barcode
            countSentPhotos()
        }

        mutating func countSentPhotos() {
            attachments.sentPhotoCount = messages.reduce(0) { $0 + $1.photos.count }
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
        case attachments(ChatAttachments.Action)
        case rowExpansionToggled(RowID)
        case rowTapped(RowID)
        case rowRemoved(RowID)
        case rowSaveTapped(RowID)
        case saveAllTapped
        case foodSaved(id: String, Result<String, LibraryFailure>)
        case logSaved(id: String, LogSubmissionServiceResult)
        case todayChanged(LocalDiaryDate)
        case editor(PresentationAction<ChatRowEditor.Action>)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case diaryMutated(DiaryMutationDelivery)
        case sessionExpired
    }

    public struct Client: Sendable {
        public var status: @Sendable () async throws -> AssistantStatus
        public var reply: @Sendable (ChatRequest) async throws -> ChatReply
        public var timeZoneIdentifier: @Sendable () -> String
        public var country: @Sendable () -> String?

        public init(
            status: @escaping @Sendable () async throws -> AssistantStatus = { throw AssistantServiceError.disabled },
            reply: @escaping @Sendable (ChatRequest) async throws -> ChatReply,
            timeZoneIdentifier: @escaping @Sendable () -> String = { TimeZone.current.identifier },
            country: @escaping @Sendable () -> String? = { Locale.current.region?.identifier },
        ) {
            self.status = status
            self.reply = reply
            self.timeZoneIdentifier = timeZoneIdentifier
            self.country = country
        }

        public static func live(service: any AssistantServicing) -> Self {
            Self(status: { try await service.assistantStatus() }, reply: { try await service.chat($0) })
        }
    }

    private enum CancelID {
        case status
        case reply
    }

    @Dependency(\.assistantChatClient) private var chatClient
    @Dependency(\.customFoodEditorClient) private var foodClient
    @Dependency(\.libraryLogClient) private var logClient
    @Dependency(\.uuid) private var uuid
    @Dependency(\.date) private var date

    public init() {}

    public var body: some ReducerOf<Self> {
        Scope(state: \.attachments, action: \.attachments) {
            ChatAttachments()
        }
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
                    state.status = status.enabled ? .enabled(status) : .disabled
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
                state.messages.append(Message(
                    id: messageID, kind: .user, text: text,
                    photos: state.attachments.photos, barcode: state.attachments.barcode,
                ))
                state.nextMessageID += 1
                state.attachments.clear()
                state.countSentPhotos()
                return .merge(
                    .cancel(id: ChatAttachments.CancelID.productName),
                    send(&state, messageID: messageID),
                )

            case .retryTapped:
                guard state.canRetry,
                      let index = state.messages.lastIndex(where: { $0.kind == .user }) else { return .none }
                // Something saved since then left a note after it, and the server answers the last turn.
                let message = state.messages.remove(at: index)
                state.messages.append(message)
                return send(&state, messageID: message.id)

            case .cancelTapped:
                guard case let .sending(_, messageID) = state.request else { return .none }
                state.request = .idle
                if let messageID {
                    state.returnToComposer(messageID)
                }
                return .cancel(id: CancelID.reply)

            case let .replied(requestID, result):
                guard case .sending(requestID, let messageID) = state.request else { return .none }
                switch result {
                case let .success(reply):
                    state.request = .idle
                    state.append(.assistant(webSearches: reply.webSearches), reply.message)
                    if let reply = reply.card {
                        var card = Card(reply)
                        card.keepUncertain(from: state.card)
                        state.card = card.count == 0 ? nil : card
                        state.expandedRows.formIntersection(state.card?.rows ?? [])
                    }
                case .failure(.cancelled):
                    state.request = .idle
                case let .failure(error):
                    state.request = .failed(error)
                    if let messageID, Self.refusesMessage(error) {
                        // Left in the chat, it would make every later request fail too.
                        state.returnToComposer(messageID)
                    }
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

            case let .rowExpansionToggled(row):
                if state.expandedRows.remove(row) == nil {
                    state.expandedRows.insert(row)
                }
                return .none

            case let .rowTapped(row):
                guard state.canChangeCard, let card = state.card else { return .none }
                switch row {
                case let .food(id):
                    guard let food = card.foods.first(where: { $0.id == id }), food.save.isEditable else {
                        return .none
                    }
                    state.editor = ChatRowEditor.State(
                        food: food.food, today: state.today, requestContext: state.requestContext,
                    )
                case let .log(id):
                    guard let log = card.logs.first(where: { $0.id == id }), log.save.isEditable else {
                        return .none
                    }
                    state.editor = ChatRowEditor.State(
                        log: log.log, today: state.today, requestContext: state.requestContext,
                    )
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
                case .failure(.conflict):
                    setSave(.failed(String(localized: "chat.save.foodChanged")), for: .food(id), in: &state)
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

            case let .editor(.presented(.delegate(.logEdited(log)))):
                guard let index = state.card?.logs.firstIndex(where: { $0.id == log.id }) else { return .none }
                state.card?.logs[index].log = log
                state.card?.logs[index].save = .pending
                return .none

            case let .editor(.presented(.delegate(.removed(row)))):
                remove(row, from: &state)
                return .none

            case .editor, .attachments, .delegate:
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
                try await send(.statusCompleted(requestID: requestID, .success(chatClient.status())))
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
            photos: state.messages.flatMap(\.photos),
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
        return .merge(
            .cancel(id: CancelID.reply),
            .cancel(id: ChatAttachments.CancelID.photos),
            .cancel(id: ChatAttachments.CancelID.productName),
        )
    }

    private func remove(_ row: RowID, from state: inout State) {
        switch row {
        case let .food(id):
            guard let index = state.card?.foods.firstIndex(where: { $0.id == id }),
                  state.card?.foods[index].save.isEditable == true,
                  let food = state.card?.foods.remove(at: index).food else { return }
            for index in state.card?.logs.indices ?? 0 ..< 0
                where state.card?.logs[index].log.item == .newFood(foodID: id)
            {
                if let edit = food.edits {
                    var saved = food
                    saved.draft = edit.before
                    state.card?.logs[index].log.follow(saved)
                    state.card?.logs[index].log.item = .product(id: edit.foodID)
                } else {
                    // The portion totals are on the log, so it can still be logged without the food.
                    state.card?.logs[index].log.item = .oneOff
                }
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
                let editedFoodID = food.food.edits?.foodID
                return .run { send in
                    do {
                        let productID = if let editedFoodID {
                            try await foodClient.update(context, editedFoodID, request)
                        } else {
                            try await foodClient.create(context, request)
                        }
                        await send(.foodSaved(id: id, .success(productID)))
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
                    return try? AssistantConversationTurn(
                        role: .user,
                        text: String(message.text.prefix(limit)),
                        photos: message.photos.count,
                        barcode: message.barcode?.code,
                    )
                case .assistant:
                    return try? AssistantConversationTurn(role: .assistant, text: String(message.text.prefix(limit)))
                }
            }
        return try? AssistantConversation(turns: Array(turns))
    }

    private static func refusesMessage(_ error: AssistantServiceError) -> Bool {
        switch error {
        case .photosRejected, .invalidInput: true
        case .rateLimited, .providerUnavailable, .networkUnavailable, .timedOut, .server, .invalidResponse,
             .incomplete, .disabled, .sessionExpired, .cancelled: false
        }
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
            barcode: draft.barcode,
            expectedUpdatedAt: edits?.updatedAt,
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
        let gramsPerUnit: Decimal? = switch quantity.unit {
        case "g": 1
        case "kg": 1000
        case "mg": Decimal(sign: .plus, exponent: -3, significand: 1)
        case "ug": Decimal(sign: .plus, exponent: -6, significand: 1)
        default:
            food.draft.servings.first { $0.unit == quantity.unit }
                .flatMap { CatalogDecimal.parseNonNegative($0.gramsPerUnit) }
        }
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
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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
                        if store.isWaitingForDetails {
                            photoPrompt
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
                .safeAreaBar(edge: .bottom, spacing: 0) { composer }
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
                    VStack(alignment: .trailing, spacing: Spacing.s) {
                        if !message.photos.isEmpty {
                            HStack(spacing: Spacing.s) {
                                ForEach(message.photos) { photo in
                                    ChatPhotoThumbnail(photo: photo, label: "")
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            if let barcode = message.barcode {
                                Label {
                                    Text(verbatim: barcode.name ?? barcode.code)
                                } icon: {
                                    Image(systemName: "barcode")
                                }
                                .font(.footnote)
                            }
                            if !message.text.isEmpty {
                                Text(verbatim: message.text)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(message.text.isEmpty && message.barcode == nil ? 0 : Spacing.m)
                        .background(
                            Color.accentColor.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: CornerRadius.card),
                        )
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(message))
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

        private func spoken(_ message: Message) -> String {
            var parts = [String(localized: "assistant.transcript.you")]
            if !message.photos.isEmpty {
                parts.append(String.localizedStringWithFormat(
                    String(localized: "chat.message.photos"), message.photos.count,
                ))
            }
            if let barcode = message.barcode {
                parts.append(String(localized: "chat.food.barcode") + " " + (barcode.name ?? barcode.code))
            }
            if !message.text.isEmpty {
                parts.append(message.text)
            }
            return parts.joined(separator: ", ")
        }

        private var photoPrompt: some View {
            ChatAttachments.PhotoButtons(store: attachments)
        }

        private var attachments: StoreOf<ChatAttachments> {
            store.scope(state: \.attachments, action: \.attachments)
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
                ForEach(FoodGroup.allCases, id: \.self) { group in
                    let rows = card.foods.filter { FoodGroup(of: $0.food) == group }
                    if !rows.isEmpty {
                        sectionTitle(group.title)
                        ForEach(rows) { row in
                            foodRow(row)
                        }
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
            let food = row.food
            return VStack(alignment: .leading, spacing: Spacing.xs) {
                rowButton(.food(row.id), save: row.save) {
                    rowText(name: food.draft.name, brand: food.draft.brand) {
                        Text(verbatim: sourceText(food.source))
                    }
                } trailing: {
                    kcal(food.draft.nutrients.first { $0.code == NutrientCodes.energyKcal }?.amountPer100g)
                    Text(String(localized: "chat.card.per100g"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if food.edits != nil {
                    changeList(food.changes)
                }
                nutrition(
                    food.draft.nutrients.map {
                        NutrientAmountValue(
                            code: $0.code, amount: $0.amountPer100g, unit: ChatNutrientUnit.unit(for: $0.code),
                        )
                    },
                    row: .food(row.id),
                )
                if store.expandedRows.contains(.food(row.id)) {
                    foodDetails(food.draft)
                }
                if case .web = food.source.kind, !food.changedCodes.isEmpty {
                    Text(verbatim: String(
                        format: String(localized: "chat.card.changedSinceFound"),
                        food.changedCodes.map { logNutritionLabel(for: $0) }.formatted(.list(type: .and)),
                    ))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat.food.\(row.id).changed")
                }
                assumptions(food.assumptions)
                ForEach(food.source.warnings, id: \.self) { warning in
                    Notice(message: warning.message, tone: .warning, font: .footnote)
                }
                if case let .web(url) = food.source.kind {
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
                nutrition(row.log.nutrients, row: .log(row.id))
                assumptions(row.log.assumptions)
                saveStatus(row.save, row: .log(row.id))
            }
        }

        /// Protein, carbs and fat in one line, and every nutrient once opened.
        @ViewBuilder
        private func nutrition(_ nutrients: [NutrientAmountValue], row: RowID) -> some View {
            let isExpanded = store.expandedRows.contains(row)
            Button {
                withAnimation(.easeOut(duration: Motion.standard)) {
                    _ = store.send(.rowExpansionToggled(row))
                }
            } label: {
                HStack(spacing: Spacing.m) {
                    macro("chat.card.macro.protein", NutrientCodes.proteinG, in: nutrients)
                    macro("chat.card.macro.carbs", NutrientCodes.carbsG, in: nutrients)
                    macro("chat.card.macro.fat", NutrientCodes.fatG, in: nutrients)
                    Spacer(minLength: Spacing.s)
                    Text(isExpanded ? String(localized: "chat.card.hide") : String(localized: "chat.card.all"))
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .accessibilityHidden(true)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(
                isExpanded ? String(localized: "chat.card.hide.hint") : String(localized: "chat.card.all.hint"),
            )
            .accessibilityIdentifier(identifier(row) + ".nutrients")
            if isExpanded {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 140), spacing: Spacing.l, alignment: .top)],
                    alignment: .leading,
                    spacing: Spacing.xs,
                ) {
                    ForEach(nutrients, id: \.code) { nutrient in
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                            Text(logNutritionLabel(for: nutrient.code))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: Spacing.xs)
                            Text(verbatim: "\(DisplayNumberFormat.decimal(nutrient.amount)) \(nutrient.unit)")
                                .numeral(.footnote)
                        }
                        .font(.footnote)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(identifier(row) + ".nutrient.\(nutrient.code)")
                    }
                }
            }
        }

        private func macro(
            _ label: LocalizedStringResource, _ code: String, in nutrients: [NutrientAmountValue],
        ) -> some View {
            let amount = nutrients.first { $0.code == code }?.amount
            return Text(
                verbatim: "\(String(localized: label)) \(amount.map { DisplayNumberFormat.decimal($0) } ?? "—") g",
            )
            .numeral(.footnote)
            .accessibilityLabel(
                "\(logNutritionLabel(for: code)) \(amount.map { DisplayNumberFormat.decimal($0) } ?? "—") g",
            )
        }

        private func foodDetails(_ draft: AssistantFoodDraftPayload) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let quantity = draft.defaultQuantity, let unit = draft.defaultUnit {
                    detail(
                        String(localized: "assistant.draft.defaultPortion"),
                        "\(DisplayNumberFormat.decimal(quantity)) \(unit)",
                    )
                }
                ForEach(draft.servings, id: \.unit) { serving in
                    detail("1 \(serving.unit)", "\(DisplayNumberFormat.decimal(serving.gramsPerUnit)) g")
                }
                if !draft.categories.isEmpty {
                    detail(String(localized: "assistant.draft.categories"), draft.categories.joined(separator: ", "))
                }
                if let barcode = draft.barcode {
                    detail(String(localized: "chat.food.barcode"), barcode)
                }
            }
        }

        private func detail(_ label: String, _ value: String) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(verbatim: label)
                    .foregroundStyle(.secondary)
                Spacer(minLength: Spacing.s)
                Text(verbatim: value)
                    .multilineTextAlignment(.trailing)
            }
            .font(.footnote)
            .accessibilityElement(children: .combine)
        }

        private func changeList(_ changes: [ChatFoodChange]) -> some View {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(changes) { change in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Text(verbatim: change.label)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Spacing.s)
                        Text(verbatim: change.before ?? "—")
                            .strikethrough()
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                            .foregroundStyle(.secondary)
                        Text(verbatim: change.after ?? "—")
                            .fontWeight(.semibold)
                    }
                    .font(.footnote)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(
                        format: String(localized: "chat.card.change.accessibility"),
                        change.label, change.before ?? "—", change.after ?? "—",
                    ))
                }
                Text(
                    changes.isEmpty
                        ? String(localized: "chat.card.noChanges")
                        : String(localized: "chat.card.pastEntries"),
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }

        @ViewBuilder
        private func assumptions(_ values: [String]) -> some View {
            if !values.isEmpty {
                Notice(message: values.joined(separator: "\n"), tone: .warning, font: .footnote)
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
            case .photo: String(localized: "chat.source.photo")
            case .estimate: String(localized: "chat.source.estimate")
            case .saved: String(localized: "chat.source.saved")
            case .copy: String(localized: "chat.source.copy")
            }
        }

        private func note(for item: ChatCardItem) -> String? {
            switch item {
            case .product, .meal: nil
            case let .newFood(id):
                if store.card?.foods.first(where: { $0.id == id })?.food.edits == nil {
                    String(localized: "chat.card.newFood")
                } else {
                    String(localized: "chat.card.editedFood")
                }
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
                ChatAttachments.Tray(store: attachments, isDisabled: store.isSending)
                HStack(alignment: .bottom, spacing: FloatingBar.gap) {
                    messageField
                    sendButton
                }
            }
            // Lines up with the tab bar below it, or with the messages where there is none.
            .padding(.horizontal, horizontalSizeClass == .regular ? Spacing.l : FloatingBar.sideMargin)
            .padding(.vertical, FloatingBar.gap)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }

        /// The plus button and the text share one pill, as wide as the tabs under it.
        private var messageField: some View {
            HStack(alignment: .bottom, spacing: 0) {
                ChatAttachments.AddMenu(
                    store: attachments,
                    supportsImages: store.supportsImages,
                    isDisabled: store.isSending || store.isSaving,
                )
                Divider()
                    .frame(height: 24)
                    .frame(height: FloatingBar.fieldHeight)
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
                .padding(.leading, Spacing.m)
                .padding(.trailing, Spacing.l)
                .padding(.vertical, Spacing.m)
                .frame(minHeight: FloatingBar.fieldHeight)
                .accessibilityLabel(String(localized: "assistant.composer.label"))
                .accessibilityIdentifier("chat.composer")
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: FloatingBar.fieldHeight / 2))
        }

        private var sendButton: some View {
            Button {
                isComposerFocused = false
                store.send(.sendTapped)
            } label: {
                Image(systemName: "arrow.up")
                    .fontWeight(.semibold)
                    .foregroundStyle(store.canSend ? AnyShapeStyle(FamilyPalette.paper) : AnyShapeStyle(.tertiary))
                    .floatingBarButton(
                        store.canSend ? .regular.tint(.accentColor) : .regular,
                        height: FloatingBar.fieldHeight,
                    )
            }
            .buttonStyle(.plain)
            .disabled(!store.canSend)
            .accessibilityLabel(String(localized: "chat.send"))
            .accessibilityIdentifier("chat.send")
        }
    }

    internal enum FoodGroup: CaseIterable {
        case edited
        case copied
        case new

        init(of food: ChatCardFood) {
            self = if food.edits != nil {
                .edited
            } else if case .copy = food.source.kind {
                .copied
            } else {
                .new
            }
        }

        var title: String {
            switch self {
            case .edited: String(localized: "chat.card.editedFood")
            case .copied: String(localized: "chat.card.copiedFood")
            case .new: String(localized: "chat.card.newFood")
            }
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
