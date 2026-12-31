import Foundation

/// Burn's version, sent as the User-Agent (`burn/<version>`). Kept equal to App/Info.plist's
/// CFBundleShortVersionString (AppBundleConfigurationTests checks).
public let burnVersion = "0.1.0"

public struct ClaudeOAuthCredential: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAtMilliseconds: Int64?

    public func expiresSoon(at now: Date, leeway: TimeInterval = 60) -> Bool {
        guard let expiresAtMilliseconds else {
            return false
        }
        return Double(expiresAtMilliseconds) <= (now.timeIntervalSince1970 + leeway) * 1_000
    }
}

/// One `/api/oauth/usage` answer: the usage windows, the month's extra-usage spend and, only
/// when reset-credit tracking is on, the reset grants. Stored as is in native-claude-cache.json,
/// which holds no secret.
public struct ClaudeUsageSnapshot: Codable, Equatable, Sendable {
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let fable: UsageWindow?
    /// The account's extra usage this month (`extra_usage`), nil when the answer has none.
    public internal(set) var extraUsage: ClaudeExtraUsage? = nil
    /// Whether extra usage is on, only when `extra_usage` names no amount spent. Then `extraUsage` is nil: read as 0 it
    /// would look like a billing reset, and the next answer like new spend.
    public internal(set) var extraUsageEnabled: Bool? = nil
    /// Why Claude says extra usage is off, such as "out_of_credits"; nil when it gives no reason.
    public internal(set) var extraUsageOffReason: String? = nil
    /// Weekly reset grants (`cedar_ember`). Nil when not asked for (tracking off) or absent
    /// from the answer; empty when the account is not eligible or has none.
    public internal(set) var resetGrants: [ClaudeResetGrant]? = nil

    /// Whether work past the plan is charged for, by this answer; nil when it doesn't say. An amount that makes no
    /// sense proves no limit reached.
    var bills: Bool? {
        ClaudeAccountService.spendReading(self, at: .distantPast)?.bills ?? extraUsage?.enabled ?? extraUsageEnabled
    }
}

/// `extra_usage`: pay-as-you-go spend this month, in the currency's minor units.
public struct ClaudeExtraUsage: Codable, Equatable, Sendable {
    public let enabled: Bool
    public let usedMinor: Double
    public let limitMinor: Double?
    public let currency: String
    public let decimals: Int
}

/// A reset grant that clears the weekly window, has resets left and is not paused.
public struct ClaudeResetGrant: Codable, Equatable, Sendable {
    public let id: String
    public let expiresAt: Date?
    public let resetsLeft: Int
    public let usableNow: Bool
    public let useRequiresLimit: Bool
}

public protocol ClaudeUsageAPI: Sendable {
    /// `resetCredits`: also read the reset grants, which sends Claude CLI headers
    /// (`track_reset_credits`, docs/control.md). False sends only Burn's own User-Agent.
    func usage(accessToken: String, resetCredits: Bool) async throws -> ClaudeUsageSnapshot
    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential
}

public struct ClaudeAPIClient: ClaudeUsageAPI, Sendable {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// The same call with the reset grants. Without the Claude CLI's User-Agent and `x-app` the
    /// API answers that the account is ineligible, so this one call sends them.
    private static let resetCreditsURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!
    static let userAgent = "burn/\(burnVersion)"
    private static let claudeCLIUserAgent = "claude-cli/2.1.322 (external, cli)"
    private static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func usage(accessToken: String, resetCredits: Bool) async throws -> ClaudeUsageSnapshot {
        let data = try await responseData(for: Self.request(
            resetCredits ? Self.resetCreditsURL : Self.usageURL, token: accessToken, asCLI: resetCredits, timeout: 20))
        let payload = try JSONDecoder().decode(ClaudeUsagePayload.self, from: data)
        return ClaudeUsageSnapshot(
            fiveHour: payload.fiveHour?.window,
            weekly: payload.sevenDay?.window,
            fable: payload.fableWindow,
            extraUsage: payload.extraUsage?.value,
            extraUsageEnabled: payload.extraUsage.flatMap(\.enabledWithoutAmount),
            extraUsageOffReason: payload.extraUsage?.isEnabled == false ? payload.extraUsage?.disabledReason : nil,
            // Grants only when asked for: an answer to the plain call carries none to read.
            resetGrants: resetCredits ? payload.cedarEmber?.grants(now: Date()) : nil
        )
    }

    public func refresh(
        _ credential: ClaudeOAuthCredential,
        now: Date
    ) async throws -> ClaudeOAuthCredential {
        var request = URLRequest(url: Self.tokenURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(
            RefreshRequest(
                grantType: "refresh_token",
                refreshToken: credential.refreshToken,
                clientID: Self.clientID
            )
        )
        let (data, response) = try await transport.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            // OAuth's invalid_grant is the only answer that means this refresh token is dead for good.
            if response.statusCode == 400,
               (try? JSONDecoder().decode(OAuthErrorResponse.self, from: data))?.error == "invalid_grant" {
                throw ProviderAPIError.invalidGrant
            }
            throw ProviderAPIError.httpStatus(response.statusCode)
        }
        let payload = try JSONDecoder().decode(RefreshResponse.self, from: data)
        guard let accessToken = payload.accessToken, !accessToken.isEmpty else {
            throw ProviderAPIError.invalidCredential
        }
        // A lifetime over a year is a mistake. The old refresh token is spent by now, so the login is kept either way.
        let lifetime = payload.expiresIn.flatMap { (0...31_536_000).contains($0) ? $0 : nil } ?? 3_600
        let expiresAt = payload.expiresAt ?? Int64((now.timeIntervalSince1970 + Double(lifetime)) * 1_000)
        return ClaudeOAuthCredential(
            accessToken: accessToken,
            refreshToken: payload.refreshToken ?? credential.refreshToken,
            expiresAtMilliseconds: expiresAt
        )
    }

    /// A request with an account's login; `asCLI` sends the Claude CLI's headers, which reset credits need.
    static func request(_ url: URL, token: String, asCLI: Bool, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(asCLI ? claudeCLIUserAgent : userAgent, forHTTPHeaderField: "User-Agent")
        if asCLI { request.setValue("cli", forHTTPHeaderField: "x-app") }
        return request
    }

    private func responseData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderAPIError.httpStatus(response.statusCode)
        }
        return data
    }
}

public enum ProviderAPIError: Error, Equatable, Sendable {
    case invalidResponse
    case invalidCredential
    /// The refresh token was superseded or revoked; only a new sign-in recovers.
    case invalidGrant
    case httpStatus(Int)
}

private struct OAuthErrorResponse: Decodable {
    let error: String?
}

private struct RefreshRequest: Encodable {
    let grantType: String
    let refreshToken: String
    let clientID: String

    enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case refreshToken = "refresh_token"
        case clientID = "client_id"
    }
}

private struct RefreshResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let expiresAt: Int64?
    let expiresIn: Int64?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case expiresIn = "expires_in"
    }
}

private struct ClaudeUsagePayload: Decodable {
    let fiveHour: WindowPayload?
    let sevenDay: WindowPayload?
    let limits: [LimitPayload]
    let extraUsage: ExtraUsagePayload?
    let cedarEmber: CedarEmberPayload?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case limits
        case extraUsage = "extra_usage"
        case cedarEmber = "cedar_ember"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try values.decodeIfPresent(WindowPayload.self, forKey: .fiveHour)
        sevenDay = try values.decodeIfPresent(WindowPayload.self, forKey: .sevenDay)
        limits = try values.decodeIfPresent([LimitPayload].self, forKey: .limits) ?? []
        // Spend and grants are extras: a shape this build does not know reads as absent and
        // never fails the usage windows.
        extraUsage = try? values.decodeIfPresent(ExtraUsagePayload.self, forKey: .extraUsage)
        cedarEmber = try? values.decodeIfPresent(CedarEmberPayload.self, forKey: .cedarEmber)
    }

    var fableWindow: UsageWindow? {
        limits.first(where: \.isFable)?.window
    }
}

private struct ExtraUsagePayload: Decodable {
    let isEnabled: Bool?
    let usedCredits: Double?
    let monthlyLimit: Double?
    let currency: String?
    let decimalPlaces: Int?
    let disabledReason: String?

    /// Whether extra usage is on when `value` is nil: as named, else on when spend is named, else unknown.
    var enabledWithoutAmount: Bool? {
        value == nil ? (isEnabled ?? (usedCredits != nil ? true : nil)) : nil
    }

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case usedCredits = "used_credits"
        case monthlyLimit = "monthly_limit"
        case currency
        case decimalPlaces = "decimal_places"
        case disabledReason = "disabled_reason"
    }

    /// Nil when the answer names no amount, no currency, or spend without saying extra usage is on or off: only an explicit
    /// false means off, so a missing `is_enabled` reads as on with no amount (`enabledWithoutAmount`) and paid use waits.
    var value: ClaudeExtraUsage? {
        // A spend in no known currency is no amount either, never USD by default.
        guard let isEnabled, let usedMinor = usedCredits, let currency, !currency.isEmpty else { return nil }
        return ClaudeExtraUsage(
            enabled: isEnabled,
            usedMinor: usedMinor,
            limitMinor: monthlyLimit,
            currency: currency,
            decimals: decimalPlaces ?? 2
        )
    }
}

private struct CedarEmberPayload: Decodable {
    let eligible: Bool?
    let grants: [GrantPayload]?

    /// Grants a weekly reset can be spent from: valid id, resets left, not paused, clears the
    /// weekly window, and an expiry (when given) still ahead. Empty when not eligible or the list is
    /// empty; nil when the answer has no `eligible` field, or is eligible with no grant list (missing
    /// or null), so a partial reply never reads as "no grants".
    func grants(now: Date) -> [ClaudeResetGrant]? {
        guard let eligible else { return nil }
        guard eligible else { return [] }
        guard let grants else { return nil }
        return grants.compactMap { grant in
            guard grant.id.range(of: "^[a-z0-9_-]{1,40}$", options: .regularExpression)
                    == grant.id.startIndex..<grant.id.endIndex,
                  grant.resetsLeft > 0, !grant.paused, grant.clears.contains("seven_day") else { return nil }
            let expiry: Date?
            if let raw = grant.endsAt {
                guard let parsed = ProviderDateParser.parse(raw), parsed > now else { return nil }
                expiry = parsed
            } else {
                expiry = nil
            }
            return ClaudeResetGrant(id: grant.id, expiresAt: expiry, resetsLeft: grant.resetsLeft,
                                    usableNow: grant.usableNow, useRequiresLimit: grant.useRequiresLimit)
        }
    }

    struct GrantPayload: Decodable {
        let id: String
        let resetsLeft: Int
        let endsAt: String?
        let paused: Bool
        let usableNow: Bool
        let useRequiresLimit: Bool
        let clears: [String]

        enum CodingKeys: String, CodingKey {
            case id, paused, clears
            case resetsLeft = "resets_left"
            case endsAt = "ends_at"
            case usableNow = "usable_now"
            case useRequiresLimit = "use_requires_limit"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            resetsLeft = try values.decode(Int.self, forKey: .resetsLeft)
            endsAt = try values.decodeIfPresent(String.self, forKey: .endsAt)
            paused = try values.decodeIfPresent(Bool.self, forKey: .paused) ?? false
            usableNow = try values.decodeIfPresent(Bool.self, forKey: .usableNow) ?? false
            useRequiresLimit = try values.decodeIfPresent(Bool.self, forKey: .useRequiresLimit) ?? true
            clears = try values.decodeIfPresent([String].self, forKey: .clears) ?? []
        }
    }
}

private struct WindowPayload: Decodable {
    let utilization: Double?
    let resetsAt: String?
    let utilizationPrecise: Double?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
        case utilizationPrecise = "utilization_precise"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        utilization = try values.decodeIfPresent(Double.self, forKey: .utilization)
        resetsAt = try values.decodeIfPresent(String.self, forKey: .resetsAt)
        let precise = try? values.decodeIfPresent(Double.self, forKey: .utilizationPrecise)
        utilizationPrecise = precise.flatMap { $0 >= 0 ? $0 : nil }
    }

    var window: UsageWindow? {
        guard let utilization, utilization >= 0 else {
            return nil
        }
        // `utilization` is `utilization_precise` rounded up to a whole percent.
        return UsageWindow(
            utilization: utilizationPrecise ?? utilization,
            resetsAt: resetsAt.flatMap(ProviderDateParser.parse)
        )
    }
}

private struct LimitPayload: Decodable {
    let kind: String?
    let type: String?
    let percent: Double?
    let utilization: Double?
    let resetsAt: String?
    let scope: ScopePayload?

    enum CodingKeys: String, CodingKey {
        case kind
        case type
        case percent
        case utilization
        case resetsAt = "resets_at"
        case scope
    }

    var isFable: Bool {
        type?.localizedCaseInsensitiveContains("fable") == true
            || (kind == "weekly_scoped"
                && scope?.model?.displayName.localizedCaseInsensitiveContains("fable") == true)
    }

    var window: UsageWindow? {
        guard let value = percent ?? utilization, value >= 0 else {
            return nil
        }
        return UsageWindow(
            utilization: value,
            resetsAt: resetsAt.flatMap(ProviderDateParser.parse)
        )
    }
}

private struct ScopePayload: Decodable {
    let model: ScopedModelPayload?
}

private struct ScopedModelPayload: Decodable {
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
    }
}

private enum ProviderDateParser {
    static func parse(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}
