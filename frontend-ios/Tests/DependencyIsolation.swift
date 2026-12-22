import Dependencies
import Testing

/// Gives each test its own dependency cache. Without it, tests running in parallel share TCA's
/// `stackElementID` generator, so the path IDs they assert on depend on what else is running.
struct DependencyIsolation: TestScoping, TestTrait, SuiteTrait {
    var isRecursive: Bool {
        true
    }

    func provideScope(
        for _: Test,
        testCase _: Test.Case?,
        performing function: @concurrent @Sendable () async throws -> Void,
    ) async throws {
        try await withDependencies {
            $0 = DependencyValues()
        } operation: {
            try await function()
        }
    }
}

extension Trait where Self == DependencyIsolation {
    static var isolatedDependencies: Self {
        Self()
    }
}
