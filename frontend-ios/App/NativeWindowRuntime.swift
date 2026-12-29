import ComposableArchitecture
import SwiftUI

@MainActor
final class NativeWindowRuntime: ObservableObject {
    let store: StoreOf<AppRoot>

    init(
        sessionAuthority: CalCoSessionAuthority,
        logSubmissionService: LogSubmissionService? = nil,
        configureDependencies: ((inout DependencyValues) -> Void)? = nil,
    ) {
        let sessionContextProvider: LogSubmissionSessionContextProvider = { [weak sessionAuthority] in
            guard let sessionAuthority,
                  case let .signedIn(user) = sessionAuthority.session.phase
            else { return nil }
            return LogSubmissionSessionContext(
                accountID: user.id,
                generation: sessionAuthority.session.sessionGeneration,
                baseURL: sessionAuthority.client.configuration.baseURL,
            )
        }
        let submissionService = logSubmissionService ?? LogSubmissionService(
            sender: CalCoLogSubmissionSender(client: sessionAuthority.client),
            sessionContextProvider: sessionContextProvider,
        )
        let isCurrentGeneration: @MainActor @Sendable (UInt64) -> Bool = { [weak sessionAuthority] generation in
            guard let sessionAuthority else { return false }
            return sessionAuthority.session.sessionGeneration == generation
        }
        let currentAccountID: @MainActor @Sendable () -> String? = { [weak sessionAuthority] in
            guard let sessionAuthority,
                  case let .signedIn(user) = sessionAuthority.session.phase
            else { return nil }
            return user.id
        }
        let isCurrentSession: @MainActor @Sendable (String, UInt64)
            -> Bool = { [weak sessionAuthority] accountID, generation in
                guard let sessionAuthority,
                      case let .signedIn(user) = sessionAuthority.session.phase,
                      user.id == accountID,
                      sessionAuthority.session.sessionGeneration == generation
                else { return false }
                return true
            }
        let isCurrentFeatureContext: RequestContextGuard = { context in
            isCurrentSession(context.accountID, context.generation)
        }
        let isCurrentSettingsContext: @MainActor @Sendable (DiarySettings.RequestContext) -> Bool = { context in
            isCurrentSession(context.accountID, context.generation)
        }
        let editorContextIsCurrent: @MainActor @Sendable (FoodLogEntry.RequestContext) -> Bool = { context in
            isCurrentSession(context.accountID, context.generation)
        }
        let submit: LogSubmissionHandler = { drafts, completion in
            Task { @MainActor in
                guard let accountID = currentAccountID() else {
                    completion(.failure(.unauthorized))
                    return
                }
                let result = await submissionService.submit(
                    accountID: accountID,
                    drafts: drafts,
                )
                completion(result)
            }
        }

        let store = Store(initialState: AppRoot.State.initial) {
            AppRoot()
        } withDependencies: {
            $0.sessionClient = SessionClient.live(authority: sessionAuthority)
            let assistantService = CalCoAssistantServiceAdapter(client: sessionAuthority.client)
            $0.assistantChatClient = AssistantChat.Client.live(service: assistantService)

            $0.nutritionDetailsClient = NutritionDetails.Client.live(
                service: CalCoNutritionDetailsServiceAdapter(client: sessionAuthority.client),
            )
            let foodSearchService = CalCoFoodSearchServiceAdapter(client: sessionAuthority.client)
            $0.foodSearchClient = FoodSearchClient.live(service: foodSearchService)
            $0.searchHistoryClient = SearchHistoryClient.live(service: foodSearchService)
            $0.barcodeClient = BarcodeClient.live(
                service: CalCoBarcodeServiceAdapter(client: sessionAuthority.client),
            )
            let diaryService = CalCoDiaryServiceAdapter(client: sessionAuthority.client)
            $0.diaryClient = DiaryEntries.Client.guarded(
                base: { date, expectedGeneration in
                    guard await MainActor.run(body: { isCurrentGeneration(expectedGeneration) }) else {
                        throw DiaryServiceError.cancelled
                    }
                    return try await diaryService.fetchDiary(for: date)
                },
                isCurrentGeneration: isCurrentGeneration,
            )
            // Disabled in E2E/Test so journeys' exact fixture request counts
            // are unaffected; the dependency's no-op liveValue then applies
            // (refresh/clear no-ops; snapshot never written in Test app group).
            #if !CALCO_E2E
                $0.widgetSummaryClient = WidgetSummaryClient.live(
                    refresher: WidgetSummaryRefresher.shared,
                    fetch: { date in try await diaryService.fetchDiary(for: date) },
                    fetchWeek: { today in
                        try await diaryService.logSummaries(from: today.addingDays(-6), to: today)
                    },
                    isCurrentGeneration: { generation in
                        await MainActor.run { isCurrentGeneration(generation) }
                    },
                )
            #endif
            $0.diaryLatestClient = DiaryLatest.Client.guarded(
                base: { before, lookbackDays, expectedGeneration in
                    guard await MainActor.run(body: { isCurrentGeneration(expectedGeneration) }) else {
                        throw DiaryServiceError.cancelled
                    }
                    return try await diaryService.latestSlots(
                        before: before,
                        lookbackDays: lookbackDays,
                    )
                },
                isCurrentGeneration: isCurrentGeneration,
            )
            $0.diaryCalendarClient = DiaryCalendar.Client.guarded(
                base: { from, toDate, expectedGeneration in
                    guard await MainActor.run(body: { isCurrentGeneration(expectedGeneration) }) else {
                        throw DiaryServiceError.cancelled
                    }
                    return try await diaryService.logSummaries(from: from, to: toDate)
                },
                isCurrentGeneration: isCurrentGeneration,
            )
            $0.diaryLatestSubmissionClient = DiaryLatest
                .SubmissionClient { drafts, expectedGeneration in
                    guard await MainActor.run(body: { isCurrentGeneration(expectedGeneration) }) else {
                        return .failure(.unauthorized)
                    }
                    return await withCheckedContinuation { continuation in
                        submit(drafts) { result in
                            continuation.resume(returning: result)
                        }
                    }
                }

            let foodDetailService = CalCoFoodDetailServiceAdapter(client: sessionAuthority.client)
            $0.logEditorClient = FoodLogEntry.Client(
                fetchUnits: { context in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    return try await diaryService.fetchUnits()
                },
                fetchLog: { context, id in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    return try await diaryService.fetchLog(id: id)
                },
                updateLog: { context, id, request in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    return try await diaryService.updateLog(id: id, request: request)
                },
                deleteLog: { context, id in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    try await diaryService.deleteLog(id: id)
                },
                fetchFood: { context, id in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    return try await foodDetailService.fetchFoodDetail(id: id)
                },
                lastUsed: { context, id, date, slot in
                    guard await MainActor.run(body: { editorContextIsCurrent(context) })
                    else { throw DiaryServiceError.cancelled }
                    return try await foodDetailService.lastUsed(
                        for: .product(id: id), date: date, mealSlot: slot,
                    )
                },
            )
            $0.logUndoClient = .live(
                client: sessionAuthority.client,
                isCurrentSession: isCurrentSession,
            )
            $0.diaryRowActionsClient = .live(
                client: sessionAuthority.client,
                isCurrentSession: isCurrentSession,
            )
            $0.diarySettingsClient = DiarySettings.Client.live(
                service: CalCoSettingsServiceAdapter(client: sessionAuthority.client),
                isCurrent: isCurrentSettingsContext,
            )

            $0.foodLogCreateClient = FoodLogCreate.Client.live(
                service: foodDetailService,
                isCurrent: isCurrentFeatureContext,
            )
            let libraryService = CalCoLibraryServiceAdapter(client: sessionAuthority.client)
            let libraryLogClient = LibraryLogClient(
                submit: { drafts, accountID, generation, completion in
                    Task { @MainActor in
                        guard isCurrentSession(accountID, generation) else {
                            completion(.failure(.unauthorized))
                            return
                        }
                        let result = await submissionService.submit(
                            accountID: accountID,
                            drafts: drafts,
                            generation: generation,
                        )
                        completion(result)
                    }
                },
                isCurrentOwner: isCurrentSession,
            )
            $0.libraryClient = Library.Client.live(
                service: libraryService,
                isCurrent: isCurrentFeatureContext,
            )
            $0.libraryLogClient = libraryLogClient
            $0.customFoodEditorClient = FoodEditor.Client.live(
                service: libraryService,
                isCurrent: isCurrentFeatureContext,
            )
            $0.adHocLogClient = FoodLogCreateAdHoc.Client.live(
                service: libraryService,
                log: libraryLogClient,
                isCurrent: isCurrentFeatureContext,
            )

            $0.mealsClient = MealsClient.live(
                service: CalCoMealsServiceAdapter(client: sessionAuthority.client),
                submissionHandler: submit,
                isCurrentSession: isCurrentSession,
            )
            $0.apiKeyClient = APIKeyClient.live(
                service: CalCoAPIKeysServiceAdapter(client: sessionAuthority.client),
                isCurrentSession: isCurrentSession,
            )

            configureDependencies?(&$0)
        }
        self.store = store
    }
}
