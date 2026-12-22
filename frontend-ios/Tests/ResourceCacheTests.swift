@testable import CalCo
import Foundation
import Testing

enum ResourceCacheTestFailure: Error, Equatable {
    case server
}

typealias TestResourceCache = ResourceCache<String, Int, ResourceCacheTestFailure>

final class ResourceCacheTests {
    private let key = "2024-01-01"
    private let otherKey = "2024-01-02"

    @Test func settleCachesSuccessAndFailureAndInvalidateAllowsRetry() {
        let cache = TestResourceCache()

        guard let (inFlight, token) = cache.request(key) else {
            Issue.record("the first request should have been issued")
            return
        }
        #expect(inFlight.cached(key) == nil)
        #expect(inFlight.request(key) == nil)

        guard case let .accepted(settled) = inFlight.settle(key, token: token, result: .success(42)) else {
            Issue.record("the live token should settle")
            return
        }
        #expect(settled.cached(key) == .success(42))
        #expect(settled.request(key) == nil)

        let invalidated = settled.invalidate(key)
        #expect(invalidated.cached(key) == nil)
        #expect(isRejected(invalidated.settle(key, token: token, result: .success(1))))
        guard let (retry, retryToken) = invalidated.request(key) else {
            Issue.record("an invalidated resource should be retryable")
            return
        }
        guard case let .accepted(failed) = retry.settle(key, token: retryToken, result: .failure(.server)) else {
            Issue.record("the retry token should settle")
            return
        }
        #expect(failed.cached(key) == .failure(.server))
    }

    @Test func tokensGuardRequestIdentityGenerationAndCopies() {
        let cacheA = TestResourceCache()
        let cacheB = TestResourceCache()

        guard let (inFlightA, tokenA) = cacheA.request(key) else {
            Issue.record("cache A request should have been issued")
            return
        }
        guard let (bothInFlight, tokenB) = inFlightA.request(otherKey) else {
            Issue.record("second independent request should have been issued")
            return
        }
        guard let (inFlightB, foreignToken) = cacheB.request(key) else {
            Issue.record("cache B request should have been issued")
            return
        }

        guard case let .accepted(copied) = inFlightA.settle(key, token: tokenA, result: .success(5)) else {
            Issue.record("a value copy should preserve the issuance namespace")
            return
        }
        #expect(copied.cached(key) == .success(5))
        #expect(isRejected(inFlightB.settle(key, token: tokenA, result: .success(1))))
        #expect(isRejected(inFlightA.settle(key, token: foreignToken, result: .success(1))))
        #expect(isRejected(copied.settle(key, token: tokenA, result: .success(2))))
        #expect(isRejected(cacheA.invalidate(key).settle(key, token: tokenA, result: .success(2))))
        #expect(isRejected(cacheA.seed(key, value: 99).settle(key, token: tokenA, result: .success(2))))

        guard let (afterReset, liveToken) = bothInFlight.reset().request(key) else {
            Issue.record("request after reset should have been issued")
            return
        }
        #expect(isRejected(afterReset.settle(key, token: tokenA, result: .success(1))))
        #expect(isRejected(afterReset.settle(key, token: tokenB, result: .success(1))))
        guard case let .accepted(settled) = afterReset.settle(key, token: liveToken, result: .success(7)) else {
            Issue.record("the live post-reset token should settle")
            return
        }
        #expect(settled.cached(key) == .success(7))
    }

    @Test func resetAndScopedInvalidationClearOnlyIntendedKeys() {
        let seeded = TestResourceCache()
            .seed(key, value: 1)
            .seed(otherKey, value: 2)
            .seed("units", value: 3)
        guard let (withOutstanding, token) = seeded.request("unseeded") else {
            Issue.record("an unseeded resource should be requestable")
            return
        }

        let resetCache = withOutstanding.reset()
        #expect(resetCache.generation == (withOutstanding.generation + 1))
        #expect(resetCache.cached(key) == nil)
        #expect(resetCache.cached(otherKey) == nil)
        #expect(resetCache.cached("units") == nil)
        #expect(resetCache.cached("unseeded") == nil)
        #expect(isRejected(resetCache.settle("unseeded", token: token, result: .success(4))))
        #expect(resetCache.request(key) != nil)

        let families = TestResourceCache()
            .seed("goal:\(key)", value: 1)
            .seed("slots:\(key)", value: 2)
            .seed("logs:\(key)", value: 3)
            .seed("units", value: 4)
        let withoutGoals = families.invalidateWhere { $0.hasPrefix("goal:") }
        #expect(withoutGoals.cached("goal:\(key)") == nil)
        #expect(withoutGoals.cached("slots:\(key)") == .success(2))
        #expect(withoutGoals.cached("logs:\(key)") == .success(3))
        #expect(withoutGoals.cached("units") == .success(4))

        let withoutSlots = families.invalidate("slots:\(key)")
        #expect(withoutSlots.cached("slots:\(key)") == nil)
        #expect(withoutSlots.cached("goal:\(key)") == .success(1))

        let cleared = families.invalidateWhere { _ in true }
        #expect(cleared.cached("goal:\(key)") == nil)
        #expect(cleared.cached("slots:\(key)") == nil)
        #expect(cleared.cached("units") == nil)
        #expect(cleared.generation == families.generation)
    }

    @Test func mapSettledTransformsOnlySuccess() {
        var cache = TestResourceCache()
            .seed("success", value: 1)
            .seed("failure", value: 2)
        cache = cache.invalidate("failure")
        guard let (failureInFlight, failureToken) = cache.request("failure") else {
            Issue.record("Expected the failure request token")
            return
        }
        guard let settledFailure = failureInFlight.settling(
            "failure", token: failureToken, result: .failure(.server),
        ) else {
            Issue.record("Expected the failure read to settle")
            return
        }
        cache = settledFailure
        guard let (inFlight, token) = cache.request("inflight") else {
            Issue.record("Expected the in-flight token")
            return
        }
        cache = inFlight
        let generation = cache.generation

        let mapped = cache.mapSettled { $0 * 10 }

        #expect(mapped.cached("success") == .success(10))
        #expect(mapped.cached("failure") == .failure(.server))
        #expect(mapped.entry(for: "inflight") == .inFlight(token))
        #expect(mapped.entry(for: "missing") == .notRequested)
        #expect(mapped.generation == generation)
    }

    private func isRejected(_ settlement: TestResourceCache.Settlement) -> Bool {
        if case .rejected = settlement {
            return true
        }
        return false
    }
}
