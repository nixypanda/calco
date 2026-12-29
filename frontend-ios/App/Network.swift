import CalCoCore
import Foundation

/// Carries out the core's HTTP requests. Windows share the system cookie store, and with it the
/// session.
struct Network: Sendable {
    /// Longer than the server's own 150 second limit, so its error arrives first.
    static let chatTimeout: TimeInterval = 180

    private let session: URLSession

    init(session: URLSession = Self.live) {
        self.session = session
    }

    private static let live: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = .shared
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = chatTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    func perform(_ call: HttpRequest) async -> HttpResult {
        guard let url = URL(string: call.url) else { return .err(.url(call.url)) }
        var request = URLRequest(url: url)
        request.httpMethod = call.method
        request.httpBody = call.body.isEmpty ? nil : Data(call.body)
        for header in call.headers {
            request.addValue(header.value, forHTTPHeaderField: header.name)
        }
        do {
            let (data, response) = try await send(request)
            return .ok(HttpResponse(
                status: UInt16(response.statusCode),
                headers: response.allHeaderFields.compactMap { name, value in
                    guard let name = name as? String, let value = value as? String else { return nil }
                    return HttpHeader(name: name, value: value)
                },
                body: [UInt8](data),
            ))
        } catch URLError.timedOut {
            return .err(.timeout)
        } catch {
            return .err(.io(error.localizedDescription))
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
    }
}

/// A redirect would carry the session to an address the user never chose.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
    ) async -> URLRequest? {
        nil
    }
}

struct ChatUpload {
    let boundary: String
    let body: Data

    init(request: String, photos: [Data], boundary: String = "calco-boundary-\(UUID().uuidString)") {
        self.boundary = boundary
        var body = Data()
        func part(_ headers: String, _ content: Data) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; \(headers)\r\n\r\n".utf8))
            body.append(content)
            body.append(Data("\r\n".utf8))
        }
        part("name=\"request\"\r\nContent-Type: application/json", Data(request.utf8))
        for (index, photo) in photos.enumerated() {
            part("name=\"photos\"; filename=\"photo-\(index + 1).jpg\"\r\nContent-Type: image/jpeg", photo)
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        self.body = body
    }

    func urlRequest(to url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: Network.chatTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return request
    }
}
