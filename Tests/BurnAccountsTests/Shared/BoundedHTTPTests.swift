import Foundation
import Network
import Testing
@testable import BurnAccounts

/// Every HTTP reply that carries a token: no redirect is followed and no reply over 4 MB is read.
@Suite("Bounded HTTP replies", .serialized)
struct BoundedHTTPTests {
    @Test("a redirect is an ordinary failed request, the token never goes to the new host")
    func redirectIsRefused() async throws {
        let session = BoundedFixtureProtocol.session(.redirect)
        defer { session.invalidateAndCancel() }
        let client = ClaudeAPIClient(transport: URLSessionHTTPTransport(session: session))

        await #expect(throws: ProviderAPIError.httpStatus(302)) {
            try await client.usage(accessToken: "fixture-token", resetCredits: false)
        }
        await #expect(throws: ProviderAPIError.httpStatus(302)) {
            try await client.refresh(ClaudeOAuthCredential(accessToken: "a", refreshToken: "r", expiresAtMilliseconds: nil), now: Date())
        }
        #expect(BoundedFixtureProtocol.hosts.allSatisfy { $0 != BoundedFixtureProtocol.elsewhere })
        #expect(!BoundedFixtureProtocol.hosts.isEmpty)
    }

    @Test("the reset client refuses a redirect too")
    func resetRedirectIsRefused() async throws {
        let session = BoundedFixtureProtocol.session(.redirect)
        defer { session.invalidateAndCancel() }
        let profile = Data(#"{"account_uuid":"aaaaaaaa-1111-4111-8111-bbbbbbbbbbbb","oauth_account":{"accountUuid":"aaaaaaaa-1111-4111-8111-bbbbbbbbbbbb","organizationUuid":"22222222-2222-4222-8222-222222222222"},"claude_ai_oauth":{"accessToken":"fixture-token","expiresAt":1800003600000}}"#.utf8)

        await #expect(throws: ClaudeResetClientError.httpStatus(302)) {
            try await ClaudeResetClient(session: session, now: { Date(timeIntervalSince1970: 1_800_000_000) })
                .reset(profileData: profile, account: "aaaaaaaa-1111-4111-8111-bbbbbbbbbbbb", grantID: "g", requestID: "r")
        }
        #expect(BoundedFixtureProtocol.hosts.allSatisfy { $0 != BoundedFixtureProtocol.elsewhere })
    }

    @Test("a reply over 4 MB is refused, one at the cap is read", arguments: [
        (BoundedHTTP.maxReplyBytes + 1, false),
        (BoundedHTTP.maxReplyBytes, true),
    ])
    func replyCap(size: Int, read: Bool) async throws {
        let session = BoundedFixtureProtocol.session(.body(Data(repeating: 0x20, count: size)))
        defer { session.invalidateAndCancel() }
        let transport = URLSessionHTTPTransport(session: session)
        let request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!, timeoutInterval: 10)

        if read {
            let (data, response) = try await transport.data(for: request)
            #expect(data.count == size)
            #expect(response.statusCode == 200)
        } else {
            await #expect(throws: ProviderAPIError.invalidResponse) { try await transport.data(for: request) }
        }
    }

    /// A request's own timeout never ends one whose bytes keep coming.
    @Test("a reply that never stops coming ends with the session's limit")
    func slowReplyEnds() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            @Sendable func drip(_ text: String) {
                connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                    guard error == nil else { return }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { drip(" ") }
                })
            }
            drip("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n")
        }
        defer { listener.cancel() }
        let port = await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume(returning: listener.port!.rawValue) } }
            listener.start(queue: .global())
        }
        let session = privateSession(within: 1), started = ContinuousClock.now
        defer { session.invalidateAndCancel() }
        #expect(session.configuration.timeoutIntervalForResource == 1)

        await #expect(throws: URLError.self) {
            try await BoundedHTTP.data(session, for: URLRequest(url: URL(string: "http://127.0.0.1:\(port)")!, timeoutInterval: 300),
                                       invalid: ProviderAPIError.invalidResponse)
        }
        #expect(ContinuousClock.now - started < promptly)
    }
}

private final class BoundedFixtureProtocol: URLProtocol, @unchecked Sendable {
    enum Reply { case redirect, body(Data) }

    static let elsewhere = "elsewhere.invalid"
    nonisolated(unsafe) static var reply = Reply.body(Data())
    nonisolated(unsafe) static var hosts: [String] = []

    static func session(_ reply: Reply) -> URLSession {
        Self.reply = reply
        Self.hosts = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedFixtureProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.hosts.append(url.host ?? "")
        switch Self.reply {
        case .redirect where url.host != Self.elsewhere:
            let target = URL(string: "https://\(Self.elsewhere)/steal")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            // A refused redirect delivers the 3xx itself as the reply.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect:
            finish(Data("{}".utf8))
        case let .body(data):
            finish(data)
        }
    }

    private func finish(_ data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
