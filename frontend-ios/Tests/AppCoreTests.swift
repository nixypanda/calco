@testable import CalCo
import CalCoCore
import Foundation
import Testing

/// Runs the real Rust core behind a server that isn't there or answers as told.
@MainActor
@Suite(.serialized)
final class AppCoreTests {
    private let server = URL(string: "http://calco.test")

    private func makeCore(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> AppCore {
        StubServer.answer = answer
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return AppCore(network: Network(session: URLSession(configuration: configuration)))
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0 ..< 200 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }

    @Test func anUnknownSessionOpensTheSignInPage() async throws {
        let core = makeCore { _ in (401, #"{"error":{"code":"unauthorized","message":"No"}}"#) }
        core.start(server: server, keepsWidget: false)
        try await wait {
            if case .signIn = core.model.panes.last?.page {
                true
            } else {
                false
            }
        }
        #expect(core.model.user == nil)
    }

    @Test func anUnreachableServerIsNotASignOut() async throws {
        let core = makeCore { _ in throw URLError(.cannotConnectToHost) }
        core.start(server: server, keepsWidget: false)
        try await wait { core.model.startError != nil }
        #expect(core.model.startError?.pose == .unreachable)
    }
}

private final class StubServer: URLProtocol {
    nonisolated(unsafe) static var answer: (URLRequest) throws -> (Int, String) = { _ in (500, "") }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            let (status, body) = try Self.answer(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"],
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
