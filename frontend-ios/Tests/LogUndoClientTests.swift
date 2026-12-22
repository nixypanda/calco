@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

final class LogUndoClientTests {
    @Test func liveDeleteNormalizesMissingAndGuardsSessionAtBothEdges() async {
        let calls = LockIsolated<[String]>([])
        let sessionIsCurrent = LockIsolated(true)
        let client = LogUndoClient.live(
            deleteLog: { id in
                calls.withValue { $0.append(id) }
                switch id {
                case "missing":
                    throw CalCoAPIError.badStatus(
                        statusCode: 404,
                        payload: APIErrorPayload(code: "not_found", message: "Missing"),
                    )
                case "unauthorized":
                    throw CalCoAPIError.unauthorized(nil)
                case "stale":
                    sessionIsCurrent.withValue { $0 = false }
                    return
                default:
                    throw CalCoAPIError.badStatus(
                        statusCode: 503,
                        payload: APIErrorPayload(code: "temporarily_unavailable", message: "Retry"),
                    )
                }
            },
            isCurrentSession: { accountID, generation in
                sessionIsCurrent.value && accountID == "acct-1" && generation == 7
            },
        )
        let context = LogUndoClient.RequestContext(
            accountID: "acct-1",
            generation: 7,
            ownerID: UUID(1),
        )
        let date = LocalDiaryDate(year: 2026, month: 11, day: 17)

        let missing = await client.deleteLog(context, "missing", date)
        #expect(missing == .success(.alreadyMissing))

        sessionIsCurrent.withValue { $0 = true }
        let unauthorized = await client.deleteLog(context, "unauthorized", date)
        #expect(unauthorized == .failure(.sessionExpired))

        sessionIsCurrent.withValue { $0 = true }
        let failed = await client.deleteLog(context, "failed", date)
        #expect(failed == .failure(.requestFailed))

        sessionIsCurrent.withValue { $0 = true }
        let stale = await client.deleteLog(context, "stale", date)
        #expect(stale == .failure(.sessionChanged))

        sessionIsCurrent.withValue { $0 = false }
        let callCount = calls.value.count
        let rejected = await client.deleteLog(context, "not-started", date)
        #expect(rejected == .failure(.sessionChanged))
        #expect(calls.value.count == callCount, "A stale context must not start a DELETE.")
        #expect(calls.value == ["missing", "unauthorized", "failed", "stale"])
    }
}
