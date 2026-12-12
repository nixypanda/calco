@testable import CalCo
import XCTest

enum ResourceCacheTestFailure: Error, Equatable {
    case server
}

typealias TestResourceCache = ResourceCache<String, Int, ResourceCacheTestFailure>

final class ResourceCacheTests: XCTestCase {
    private let key = "2024-01-01"
    private let otherKey = "2024-01-02"

    func testSettleCachesSuccessAndFailureAndInvalidateAllowsRetry() {
        let cache = TestResourceCache()

        guard let (inFlight, token) = cache.request(key) else {
            return XCTFail("the first request should have been issued")
        }
        XCTAssertNil(inFlight.cached(key))
        XCTAssertNil(inFlight.request(key))

        guard case let .accepted(settled) = inFlight.settle(key, token: token, result: .success(42)) else {
            return XCTFail("the live token should settle")
        }
        XCTAssertEqual(settled.cached(key), .success(42))
        XCTAssertNil(settled.request(key))

        let invalidated = settled.invalidate(key)
        XCTAssertNil(invalidated.cached(key))
        XCTAssertTrue(isRejected(invalidated.settle(key, token: token, result: .success(1))))
        guard let (retry, retryToken) = invalidated.request(key) else {
            return XCTFail("an invalidated resource should be retryable")
        }
        guard case let .accepted(failed) = retry.settle(key, token: retryToken, result: .failure(.server)) else {
            return XCTFail("the retry token should settle")
        }
        XCTAssertEqual(failed.cached(key), .failure(.server))
    }

    func testTokensGuardRequestIdentityGenerationAndCopies() {
        let cacheA = TestResourceCache()
        let cacheB = TestResourceCache()

        guard let (inFlightA, tokenA) = cacheA.request(key) else {
            return XCTFail("cache A request should have been issued")
        }
        guard let (bothInFlight, tokenB) = inFlightA.request(otherKey) else {
            return XCTFail("second independent request should have been issued")
        }
        guard let (inFlightB, foreignToken) = cacheB.request(key) else {
            return XCTFail("cache B request should have been issued")
        }

        guard case let .accepted(copied) = inFlightA.settle(key, token: tokenA, result: .success(5)) else {
            return XCTFail("a value copy should preserve the issuance namespace")
        }
        XCTAssertEqual(copied.cached(key), .success(5))
        XCTAssertTrue(isRejected(inFlightB.settle(key, token: tokenA, result: .success(1))))
        XCTAssertTrue(isRejected(inFlightA.settle(key, token: foreignToken, result: .success(1))))
        XCTAssertTrue(isRejected(copied.settle(key, token: tokenA, result: .success(2))))
        XCTAssertTrue(isRejected(cacheA.invalidate(key).settle(key, token: tokenA, result: .success(2))))
        XCTAssertTrue(isRejected(cacheA.seed(key, value: 99).settle(key, token: tokenA, result: .success(2))))

        guard let (afterReset, liveToken) = bothInFlight.reset().request(key) else {
            return XCTFail("request after reset should have been issued")
        }
        XCTAssertTrue(isRejected(afterReset.settle(key, token: tokenA, result: .success(1))))
        XCTAssertTrue(isRejected(afterReset.settle(key, token: tokenB, result: .success(1))))
        guard case let .accepted(settled) = afterReset.settle(key, token: liveToken, result: .success(7)) else {
            return XCTFail("the live post-reset token should settle")
        }
        XCTAssertEqual(settled.cached(key), .success(7))
    }

    func testResetAndScopedInvalidationClearOnlyIntendedKeys() {
        let seeded = TestResourceCache()
            .seed(key, value: 1)
            .seed(otherKey, value: 2)
            .seed("units", value: 3)
        guard let (withOutstanding, token) = seeded.request("unseeded") else {
            return XCTFail("an unseeded resource should be requestable")
        }

        let resetCache = withOutstanding.reset()
        XCTAssertEqual(resetCache.generation, withOutstanding.generation + 1)
        XCTAssertNil(resetCache.cached(key))
        XCTAssertNil(resetCache.cached(otherKey))
        XCTAssertNil(resetCache.cached("units"))
        XCTAssertNil(resetCache.cached("unseeded"))
        XCTAssertTrue(isRejected(resetCache.settle("unseeded", token: token, result: .success(4))))
        XCTAssertNotNil(resetCache.request(key))

        let families = TestResourceCache()
            .seed("goal:\(key)", value: 1)
            .seed("slots:\(key)", value: 2)
            .seed("logs:\(key)", value: 3)
            .seed("units", value: 4)
        let withoutGoals = families.invalidateWhere { $0.hasPrefix("goal:") }
        XCTAssertNil(withoutGoals.cached("goal:\(key)"))
        XCTAssertEqual(withoutGoals.cached("slots:\(key)"), .success(2))
        XCTAssertEqual(withoutGoals.cached("logs:\(key)"), .success(3))
        XCTAssertEqual(withoutGoals.cached("units"), .success(4))

        let withoutSlots = families.invalidate("slots:\(key)")
        XCTAssertNil(withoutSlots.cached("slots:\(key)"))
        XCTAssertEqual(withoutSlots.cached("goal:\(key)"), .success(1))

        let cleared = families.invalidateWhere { _ in true }
        XCTAssertNil(cleared.cached("goal:\(key)"))
        XCTAssertNil(cleared.cached("slots:\(key)"))
        XCTAssertNil(cleared.cached("units"))
        XCTAssertEqual(cleared.generation, families.generation)
    }

    func testMapSettledTransformsOnlySuccess() {
        var cache = TestResourceCache()
            .seed("success", value: 1)
            .seed("failure", value: 2)
        cache = cache.invalidate("failure")
        guard let (failureInFlight, failureToken) = cache.request("failure") else {
            return XCTFail("Expected the failure request token")
        }
        guard let settledFailure = failureInFlight.settling(
            "failure", token: failureToken, result: .failure(.server),
        ) else {
            return XCTFail("Expected the failure read to settle")
        }
        cache = settledFailure
        guard let (inFlight, token) = cache.request("inflight") else {
            return XCTFail("Expected the in-flight token")
        }
        cache = inFlight
        let generation = cache.generation

        let mapped = cache.mapSettled { $0 * 10 }

        XCTAssertEqual(mapped.cached("success"), .success(10))
        XCTAssertEqual(mapped.cached("failure"), .failure(.server))
        XCTAssertEqual(mapped.entry(for: "inflight"), .inFlight(token))
        XCTAssertEqual(mapped.entry(for: "missing"), .notRequested)
        XCTAssertEqual(mapped.generation, generation)
    }

    private func isRejected(_ settlement: TestResourceCache.Settlement) -> Bool {
        if case .rejected = settlement {
            return true
        }
        return false
    }
}
