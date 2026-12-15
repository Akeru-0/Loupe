import Foundation

/// Sends one request. Tests use a fake one, so they never touch the network.
public protocol HTTPTransport: Sendable {
    /// `file` is streamed from disk as the body.
    func send(_ request: URLRequest, file: URL?) async throws -> (Data, HTTPURLResponse)
}

/// A session of its own that keeps no cookies, cache or credentials, and hands redirects back instead of following
/// them: the request, with Loupe's key, only ever goes to the address it was made for.
public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionTaskDelegate {
    private let session: URLSession

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration)
    }

    public override convenience init() { self.init(configuration: Self.configuration) }

    public func send(_ request: URLRequest, file: URL?) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = if let file {
            try await session.upload(for: request, fromFile: file, delegate: self)
        } else {
            try await session.data(for: request, delegate: self)
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
