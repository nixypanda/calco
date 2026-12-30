import Foundation

/// Confirms at most one barcode per scan session.
public struct BarcodeConfirmation: Equatable, Sendable {
    private enum State: Equatable, Sendable {
        case waiting
        case candidate(code: String, lastSeen: Duration, count: Int)
        case stopped
    }

    private let requiredMatches: Int
    private let window: Duration
    private var state: State = .waiting

    public init(requiredMatches: Int = 2, window: Duration = .milliseconds(1500)) {
        precondition(requiredMatches > 0)
        precondition(window >= .zero)
        self.requiredMatches = requiredMatches
        self.window = window
    }

    /// Pass elapsed time from a fixed monotonic clock instant for this session.
    /// Invalid payloads neither replace the candidate nor refresh its window.
    public mutating func observe(_ payload: String, at elapsed: Duration) -> String? {
        guard state != .stopped else { return nil }

        // Match BarcodeValidation.validated without depending on app models.
        let code = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (4 ... 24).contains(code.count),
              code.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }

        let count: Int = if case let .candidate(previousCode, lastSeen, previousCount) = state,
                            code == previousCode,
                            elapsed >= lastSeen,
                            elapsed - lastSeen <= window
        {
            previousCount + 1
        } else {
            1
        }

        if count == requiredMatches {
            state = .stopped
            return code
        }

        state = .candidate(code: code, lastSeen: elapsed, count: count)
        return nil
    }

    public mutating func reset() {
        state = .waiting
    }
}
