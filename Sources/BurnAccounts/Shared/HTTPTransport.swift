import Foundation

public let noStoreSession = privateSession(within: 60)

/// A session that keeps nothing on disk. URLSession.shared caches each request, Bearer header
/// included, in ~/Library/Caches/<app>/Cache.db, which would store the token.
/// A request's own timeout only bounds the wait between bytes; `limit`, in seconds, bounds the whole of it.
func privateSession(within limit: TimeInterval) -> URLSession {
    let c = URLSessionConfiguration.ephemeral
    c.urlCache = nil
    c.httpCookieStorage = nil
    c.httpShouldSetCookies = false
    c.urlCredentialStorage = nil
    c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    c.timeoutIntervalForResource = limit
    return URLSession(configuration: c)
}

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = noStoreSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await BoundedHTTP.data(session, for: request, invalid: ProviderAPIError.invalidResponse)
    }
}

/// How Burn reads every HTTP reply that carries a token. It never follows a redirect: the 3xx comes
/// back as the reply, so callers see an ordinary failed status (never "sign in needed") and the
/// Bearer header never goes on to another host. A reply over `maxReplyBytes`, or one
/// that is not HTTP, throws `invalid`.
enum BoundedHTTP {
    static let maxReplyBytes = 4 * 1024 * 1024

    static func data(_ session: URLSession, for request: URLRequest, invalid: some Error) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect.shared)
        guard response.expectedContentLength <= maxReplyBytes else { throw invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxReplyBytes else { throw invalid }
            data.append(byte)
        }
        guard let response = response as? HTTPURLResponse else { throw invalid }
        return (data, response)
    }
}

/// A task delegate that refuses every redirect.
private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirect()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
