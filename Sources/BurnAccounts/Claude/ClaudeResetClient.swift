import Foundation

public enum ClaudeResetOutcome: String, Decodable, Equatable, Sendable {
    case reset
    case alreadyUsed = "already_used"
    case notLimited = "not_limited"
    case cooldown
    case ineligible
    case unavailable
}

public enum ClaudeResetClientError: Error, Equatable, Sendable {
    case invalidProfile
    /// The access token ran out. The sign-in may be fine: its next renewal brings another.
    case loginExpired
    case invalidIdentifier
    case invalidResponse
    case httpStatus(Int)
}

/// Spends one weekly reset grant. The grants themselves come from the one usage poll
/// (`ClaudeUsageSnapshot.resetGrants`, written to native-claude-cache.json), so this client makes
/// no usage call of its own. Never renews the login it is given, and sends the Claude CLI's
/// headers, which the reset endpoint needs. Callers retain a request ID across ambiguous retries.
public struct ClaudeResetClient: Sendable {
    /// The longest a reset takes, in seconds, answer included: a service told to stop waits for one already sent.
    public static let limit: TimeInterval = 25
    private static let session = privateSession(within: limit)

    private let session: URLSession
    private let now: @Sendable () -> Date

    public init(session: URLSession? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session ?? Self.session
        self.now = now
    }

    /// `account`: the account the grant belongs to. A vault file signed in to any other refuses.
    public func reset(profileData: Data, account: String, grantID: String, requestID: String) async throws -> ClaudeResetOutcome {
        let profile = try profile(from: profileData)
        guard profile.identity.accountUUID.caseInsensitiveCompare(account) == .orderedSame else {
            throw ClaudeResetClientError.invalidProfile
        }
        guard Self.matches(grantID, pattern: "^[a-z0-9_-]{1,40}$"),
              Self.matches(requestID, pattern: "^[A-Za-z0-9_-]{1,64}$") else {
            throw ClaudeResetClientError.invalidIdentifier
        }
        let url = URL(string: "https://api.anthropic.com/api/organizations/\(profile.identity.organizationUUID)/reset_rate_limits")!
        var request = ClaudeAPIClient.request(url, token: profile.oauth.accessToken, asCLI: true, timeout: Self.limit)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(ResetRequest(grantID: grantID, requestID: requestID))
        let data = try await responseData(for: request)
        guard let payload = try? JSONDecoder().decode(ResetResponse.self, from: data) else {
            throw ClaudeResetClientError.invalidResponse
        }
        return payload.result
    }

    private func profile(from data: Data) throws -> Profile {
        guard let profile = try? JSONDecoder().decode(Profile.self, from: data),
              !profile.oauth.accessToken.isEmpty,
              UUID(uuidString: profile.identity.accountUUID) != nil,
              UUID(uuidString: profile.identity.organizationUUID) != nil,
              profile.accountUUID.map({ $0.caseInsensitiveCompare(profile.identity.accountUUID) == .orderedSame }) ?? true else {
            throw ClaudeResetClientError.invalidProfile
        }
        guard profile.oauth.expiresAt > now().timeIntervalSince1970 * 1_000 else { throw ClaudeResetClientError.loginExpired }
        return profile
    }

    private func responseData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await BoundedHTTP.data(session, for: request, invalid: ClaudeResetClientError.invalidResponse)
        guard (200..<300).contains(response.statusCode) else { throw ClaudeResetClientError.httpStatus(response.statusCode) }
        return data
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == value.startIndex..<value.endIndex
    }
}

private struct Profile: Decodable {
    let accountUUID: String?
    let oauth: OAuth
    let identity: Identity
    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case oauth = "claude_ai_oauth"
        case identity = "oauth_account"
    }
    struct OAuth: Decodable { let accessToken: String; let expiresAt: Double }
    struct Identity: Decodable {
        let accountUUID: String
        let organizationUUID: String
        enum CodingKeys: String, CodingKey {
            case accountUUID = "accountUuid"
            case organizationUUID = "organizationUuid"
        }
    }
}

private struct ResetRequest: Encodable {
    let program = "cedar_ember"
    let grantID: String
    let requestID: String
    enum CodingKeys: String, CodingKey { case program; case grantID = "grant_id"; case requestID = "request_id" }
}
private struct ResetResponse: Decodable { let result: ClaudeResetOutcome }
