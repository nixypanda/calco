// Session-wide reset across all resource families is an integration
// responsibility: the session root must replace or reset every family cache
// together at the boundary. This primitive is one family's pure value
// bookkeeping, not a dependency service, and intentionally does not provide an
// aggregate wrapper.
import Foundation

public struct ResourceCache<Key: Hashable, Value, Failure: Error> {
    public enum Entry {
        case notRequested
        case inFlight(RequestToken)
        case settled(Result<Value, Failure>)
    }

    /// An opaque identity for one in-flight request.
    ///
    /// The payload is intentionally not public: callers cannot mint a token for a
    /// request that was never issued, nor pair one resource's generation with
    /// another resource's request id. Equality is still available so a cache can
    /// recognize the token it issued.
    public struct RequestToken: Equatable, Hashable, Sendable {
        fileprivate let issuanceID: UUID
        fileprivate let generation: Int
        fileprivate let requestID: Int
    }

    public enum Settlement {
        case accepted(ResourceCache)
        case rejected
    }

    public let generation: Int

    private let issuanceID: UUID

    private let nextRequestID: Int
    private let entries: [Key: Entry]

    public init() {
        generation = 0
        issuanceID = UUID()
        nextRequestID = 0
        entries = [:]
    }

    private init(issuanceID: UUID, generation: Int, nextRequestID: Int, entries: [Key: Entry]) {
        self.generation = generation
        self.issuanceID = issuanceID
        self.nextRequestID = nextRequestID
        self.entries = entries
    }

    public func entry(for key: Key) -> Entry {
        entries[key] ?? .notRequested
    }

    public func cached(_ key: Key) -> Result<Value, Failure>? {
        guard case let .settled(result) = entry(for: key) else {
            return nil
        }
        return result
    }

    public func request(_ key: Key) -> (ResourceCache, RequestToken)? {
        guard case .notRequested = entry(for: key) else {
            return nil
        }

        let requestID = nextRequestID + 1
        let token = RequestToken(issuanceID: issuanceID, generation: generation, requestID: requestID)
        var updatedEntries = entries
        updatedEntries[key] = .inFlight(token)

        return (
            ResourceCache(
                issuanceID: issuanceID,
                generation: generation,
                nextRequestID: requestID,
                entries: updatedEntries,
            ),
            token,
        )
    }

    public func settle(
        _ key: Key,
        token: RequestToken,
        result: Result<Value, Failure>,
    ) -> Settlement {
        guard case let .inFlight(pendingToken) = entry(for: key),
              pendingToken == token,
              pendingToken.issuanceID == issuanceID,
              pendingToken.generation == generation,
              pendingToken.requestID == token.requestID
        else {
            return .rejected
        }

        var updatedEntries = entries
        updatedEntries[key] = .settled(result)

        return .accepted(
            ResourceCache(
                issuanceID: issuanceID,
                generation: generation,
                nextRequestID: nextRequestID,
                entries: updatedEntries,
            ),
        )
    }

    public func settling(
        _ key: Key,
        token: RequestToken,
        result: Result<Value, Failure>,
    ) -> ResourceCache? {
        switch settle(key, token: token, result: result) {
        case let .accepted(cache):
            cache
        case .rejected:
            nil
        }
    }

    public func seed(_ key: Key, value: Value) -> ResourceCache {
        var updatedEntries = entries
        updatedEntries[key] = .settled(.success(value))
        return ResourceCache(
            issuanceID: issuanceID,
            generation: generation,
            nextRequestID: nextRequestID,
            entries: updatedEntries,
        )
    }

    /// Rewrites settled successes and leaves every other entry kind intact.
    ///
    /// Preference saves run while a day read may be in flight; replacing the
    /// token would strand the authoritative read.
    public func mapSettled(_ transform: (Value) -> Value) -> ResourceCache {
        var updatedEntries = entries
        for (key, entry) in entries {
            guard case let .settled(.success(value)) = entry else { continue }
            updatedEntries[key] = .settled(.success(transform(value)))
        }
        return ResourceCache(
            issuanceID: issuanceID,
            generation: generation,
            nextRequestID: nextRequestID,
            entries: updatedEntries,
        )
    }

    public func invalidate(_ key: Key) -> ResourceCache {
        var updatedEntries = entries
        updatedEntries[key] = .notRequested
        return ResourceCache(
            issuanceID: issuanceID,
            generation: generation,
            nextRequestID: nextRequestID,
            entries: updatedEntries,
        )
    }

    public func invalidateWhere(_ predicate: (Key) -> Bool) -> ResourceCache {
        let updatedEntries = entries.filter { key, _ in
            !predicate(key)
        }
        return ResourceCache(
            issuanceID: issuanceID,
            generation: generation,
            nextRequestID: nextRequestID,
            entries: updatedEntries,
        )
    }

    public func clearAll() -> ResourceCache {
        invalidateWhere { _ in true }
    }

    /// Moves to a new session generation and clears every entry.
    ///
    /// An in-flight token from the previous generation can no longer settle,
    /// even if its request id is later reused.
    public func reset() -> ResourceCache {
        withGeneration(generation + 1)
    }

    private func withGeneration(_ generation: Int) -> ResourceCache {
        ResourceCache(
            issuanceID: issuanceID,
            generation: generation,
            nextRequestID: 0,
            entries: [:],
        )
    }
}

extension ResourceCache: Equatable where Key: Equatable, Value: Equatable, Failure: Equatable {}

extension ResourceCache.Entry: Equatable where Value: Equatable, Failure: Equatable {}
