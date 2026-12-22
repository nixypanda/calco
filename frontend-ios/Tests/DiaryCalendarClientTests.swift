@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

private struct CalendarSummaryCall: Equatable, Sendable {
    let from: LocalDiaryDate
    let toDate: LocalDiaryDate
    let generation: UInt64
}

@MainActor
final class DiaryCalendarClientTests {
    private let from = LocalDiaryDate(year: 2026, month: 7, day: 1)
    private let toDate = LocalDiaryDate(year: 2026, month: 12, day: 19)
    private let summary = DiaryDaySummary(
        date: LocalDiaryDate(year: 2026, month: 12, day: 5),
        energyKcal: Decimal(850),
        proteinG: Decimal(40),
        carbsG: Decimal(90),
        fatG: Decimal(30),
    )

    @Test func guardedClientReturnsSummariesAndChecksGenerationBeforeAndAfter() async throws {
        let calls = LockIsolated<[CalendarSummaryCall]>([])
        let checks = LockIsolated<[UInt64]>([])
        let summary = summary
        let base: @Sendable (
            LocalDiaryDate,
            LocalDiaryDate,
            UInt64,
        ) async throws -> [DiaryDaySummary] = { from, toDate, generation in
            calls.withValue { $0.append(CalendarSummaryCall(from: from, toDate: toDate, generation: generation)) }
            return [summary]
        }
        let client = DiaryCalendar.Client.guarded(base: base) { generation in
            checks.withValue { $0.append(generation) }
            return true
        }

        let result = try await client.summaries(from, toDate, 7)

        #expect(result == [summary])
        #expect(calls.value == [CalendarSummaryCall(from: from, toDate: toDate, generation: 7)])
        #expect(checks.value.count >= 2)
        #expect(checks.value.allSatisfy { $0 == 7 })
    }

    @Test func guardedClientThrowsCancelledWithoutCallingBaseWhenGenerationStale() async throws {
        let baseCalls = LockIsolated(0)
        let client = DiaryCalendar.Client.guarded(base: { _, _, _ in
            baseCalls.withValue { $0 += 1 }
            return []
        }, isCurrentGeneration: { _ in false })

        do {
            _ = try await client.summaries(from, toDate, 7)
            Issue.record("Expected a stale generation to throw")
        } catch {
            #expect(error as? DiaryServiceError == .cancelled)
        }
        #expect(baseCalls.value == 0)
    }

    @Test func guardedClientThrowsCancelledWhenGenerationBecomesStaleDuringCall() async throws {
        enum Outcome {
            case success
            case unauthorized
        }

        for outcome in [Outcome.success, Outcome.unauthorized] {
            let baseCalls = LockIsolated(0)
            let checks = LockIsolated(0)
            let summary = summary
            let base: @Sendable (
                LocalDiaryDate,
                LocalDiaryDate,
                UInt64,
            ) async throws -> [DiaryDaySummary] = { _, _, _ in
                baseCalls.withValue { $0 += 1 }
                switch outcome {
                case .success:
                    return [summary]
                case .unauthorized:
                    throw DiaryServiceError.unauthorized
                }
            }
            let client = DiaryCalendar.Client.guarded(base: base) { _ in
                let call = checks.withValue { count -> Int in
                    count += 1
                    return count
                }
                return call == 1
            }

            do {
                _ = try await client.summaries(from, toDate, 7)
                Issue.record("Expected a stale generation to throw")
            } catch {
                #expect(error as? DiaryServiceError == .cancelled)
            }
            #expect(baseCalls.value == 1)
        }
    }

    @Test func guardedClientPassesThroughCurrentErrorsAndTaskCancellation() async throws {
        let attempt = LockIsolated(0)
        let client = DiaryCalendar.Client.guarded(base: { _, _, _ in
            let current = attempt.withValue { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                throw DiaryServiceError.server("offline")
            }
            throw CancellationError()
        }, isCurrentGeneration: { _ in true })

        do {
            _ = try await client.summaries(from, toDate, 7)
            Issue.record("Expected server failure to throw")
        } catch {
            #expect(error as? DiaryServiceError == .server("offline"))
        }

        do {
            _ = try await client.summaries(from, toDate, 7)
            Issue.record("Expected cancellation to throw")
        } catch {
            #expect(error is CancellationError, "Expected CancellationError, got \(error)")
            #expect(error as? DiaryServiceError == nil)
        }
    }
}
