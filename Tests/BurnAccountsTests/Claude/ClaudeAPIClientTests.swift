import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude usage API")
struct ClaudeAPIClientTests {
    @Test("a window's precise figure is its use, and its rounded one stands in when there is none", arguments: [
        ("25.3", 25.3),
        ("0", 0),
        ("null", 26),
        ("-1", 26),
        ("104.5", 100),
        ("\"unknown\"", 26),
        // JSONDecoder refuses a number too large for a Double, so no reading is ever infinite.
        ("1e999", 26),
    ])
    func preciseUse(apiValue: String, expected: Double) async throws {
        let body = #"{"five_hour":null,"seven_day":{"utilization":26,"utilization_precise":\#(apiValue),"resets_at":"2026-12-25T03:00:00Z"}}"#
        let usage = try await ClaudeAPIClient(transport: StubHTTPTransport(response: body))
            .usage(accessToken: "s", resetCredits: true)

        #expect(usage.fiveHour == nil)
        let weekly = try #require(usage.weekly)
        #expect(weekly.utilization == expected)
        #expect(weekly.resetsAt == ISO8601DateFormatter().date(from: "2026-12-25T03:00:00Z"))
    }

    @Test("decodes usage windows and sends OAuth headers with Burn's own User-Agent", arguments: [
        #""type":"fable","utilization":25"#,
        #""kind":"weekly_scoped","scope":{"model":{"display_name":"Fable"}},"percent":25"#,
    ])
    func fetchesUsage(modelWeek: String) async throws {
        let transport = StubHTTPTransport(response: #"{"five_hour":{"utilization":17.5,"resets_at":"2026-09-02T10:00:00Z"},"seven_day":{"utilization":82,"resets_at":"2026-09-03T10:00:00Z"},"limits":[{\#(modelWeek),"resets_at":"2026-09-04T10:00:00Z"}],"cedar_ember":{"eligible":true,"grants":[{"id":"g","clears":["seven_day"],"resets_left":1}]}}"#)
        let client = ClaudeAPIClient(transport: transport)

        let usage = try await client.usage(accessToken: "secret", resetCredits: false)

        #expect(usage.fiveHour?.utilization == 17.5)
        #expect(usage.weekly?.utilization == 82)
        #expect(usage.fable?.utilization == 25)
        // Not tracking reset credits: grants are not read even when an answer carries them.
        #expect(usage.resetGrants == nil)
        #expect(usage.extraUsage == nil)
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "burn/\(burnVersion)")
        #expect(request.value(forHTTPHeaderField: "x-app") == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.timeoutInterval == 20)
        #expect(await transport.requests.count == 1)
    }

    @Test("tracking reset credits, the same one call asks for grants and sends the Claude CLI's headers")
    func fetchesUsageWithResetCredits() async throws {
        let transport = StubHTTPTransport(response: Self.withGrants)
        let usage = try await ClaudeAPIClient(transport: transport).usage(accessToken: "secret", resetCredits: true)

        #expect(usage.weekly?.utilization == 97)
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "claude-cli/2.1.322 (external, cli)")
        #expect(request.value(forHTTPHeaderField: "x-app") == "cli")
        #expect(await transport.requests.count == 1)

        // Only grants that can clear the weekly limit now: not model-only, paused, empty, ended or with a bad date.
        let grants = try #require(usage.resetGrants)
        #expect(grants.map(\.id) == ["ready", "wait", "open"])
        #expect(grants[0].resetsLeft == 2)
        #expect(grants[0].expiresAt == ISO8601DateFormatter().date(from: "2030-01-01T00:00:00Z"))
        #expect(grants[0].usableNow)
        #expect(!grants[0].useRequiresLimit)
        #expect(!grants[1].usableNow)
        #expect(grants[1].useRequiresLimit)
        #expect(grants[2].expiresAt == nil)
    }

    @Test("ineligible or an empty list gives empty grants; absent, partial and malformed grant programs give nil, and never fail the windows")
    func noGrants() async throws {
        for (body, expected) in [
            (#"{"seven_day":{"utilization":100},"cedar_ember":{"eligible":false,"grants":[{"id":"g","clears":["seven_day"],"resets_left":2}]}}"#, [ClaudeResetGrant]?.some([])),
            (#"{"seven_day":{"utilization":100},"cedar_ember":"junk"}"#, nil),
            // No `eligible` field: unknown, not "no grants", so a reset waits instead of dropping.
            (#"{"seven_day":{"utilization":100},"cedar_ember":{}}"#, nil),
            (#"{"seven_day":{"utilization":100},"cedar_ember":{"grants":[{"id":"g","clears":["seven_day"],"resets_left":2}]}}"#, nil),
            // Eligible with no grant list (missing or null): unknown too. Only an explicit list reads as one.
            (#"{"seven_day":{"utilization":100},"cedar_ember":{"eligible":true}}"#, nil),
            (#"{"seven_day":{"utilization":100},"cedar_ember":{"eligible":true,"grants":null}}"#, nil),
            (#"{"seven_day":{"utilization":100},"cedar_ember":{"eligible":true,"grants":[]}}"#, [ClaudeResetGrant]?.some([])),
            (#"{"seven_day":{"utilization":100}}"#, nil),
        ] {
            let usage = try await ClaudeAPIClient(transport: StubHTTPTransport(response: body)).usage(accessToken: "s", resetCredits: true)
            #expect(usage.weekly?.utilization == 100)
            #expect(usage.resetGrants?.map(\.id) == expected?.map(\.id))
            #expect((usage.resetGrants == nil) == (expected == nil))
        }
    }

    @Test("reads extra usage from either call, with defaults, and never fails the windows on a bad shape")
    func extraUsage() async throws {
        for resetCredits in [false, true] {
            let full = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":{"is_enabled":true,"used_credits":12345,"monthly_limit":3000000,"currency":"AUD","decimal_places":2}}"#))
                .usage(accessToken: "s", resetCredits: resetCredits)
            #expect(full.extraUsage == ClaudeExtraUsage(enabled: true, usedMinor: 12_345, limitMinor: 3_000_000, currency: "AUD", decimals: 2))
            #expect(full.extraUsageEnabled == nil)
        }
        for (said, reason) in [(#""is_enabled":false,"disabled_reason":"out_of_credits""#, "out_of_credits"),
                               (#""is_enabled":false,"disabled_reason":null"#, nil), (#""is_enabled":false"#, nil),
                               (#""is_enabled":true,"disabled_reason":"out_of_credits""#, nil)] {
            let usage = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":{\#(said),"used_credits":5,"currency":"USD"}}"#)).usage(accessToken: "s", resetCredits: false)
            #expect(usage.extraUsage != nil && usage.extraUsageOffReason == reason)
        }
        let bare = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":{}}"#)).usage(accessToken: "s", resetCredits: false)
        #expect(bare.extraUsage == nil)
        #expect(bare.extraUsageEnabled == nil)
        for noAmount in [#"{"is_enabled":true}"#, #"{"is_enabled":true,"used_credits":null}"#] {
            let usage = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":\#(noAmount)}"#)).usage(accessToken: "s", resetCredits: false)
            #expect(usage.weekly?.utilization == 1)
            #expect(usage.extraUsage == nil, "an answer with no amount is unknown, never 0 spent")
            #expect(usage.extraUsageEnabled == true)
        }
        // Spend with no `is_enabled` is never off: only an explicit false is. Read as on with no amount, so paid use waits.
        let unsaid = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":{"used_credits":500,"currency":"USD"}}"#)).usage(accessToken: "s", resetCredits: false)
        #expect(unsaid.extraUsage == nil)
        #expect(unsaid.extraUsageEnabled == true)
        // Spend in no known currency is on with no amount too, never USD.
        for noCurrency in [#"{"is_enabled":true,"used_credits":500}"#, #"{"is_enabled":true,"used_credits":500,"currency":""}"#] {
            let usage = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":\#(noCurrency)}"#)).usage(accessToken: "s", resetCredits: false)
            #expect(usage.extraUsage == nil)
            #expect(usage.extraUsageEnabled == true)
        }
        let junk = try await ClaudeAPIClient(transport: StubHTTPTransport(response: #"{"seven_day":{"utilization":1},"extra_usage":"junk"}"#)).usage(accessToken: "s", resetCredits: false)
        #expect(junk.weekly?.utilization == 1)
        #expect(junk.extraUsage == nil)
    }

    @Test("refreshes OAuth tokens while retaining a rotated refresh token")
    func refreshesTokens() async throws {
        let transport = StubHTTPTransport(response: #"{"access_token":"new-access","expires_in":3600}"#)
        let client = ClaudeAPIClient(transport: transport)
        let existing = ClaudeOAuthCredential(
            accessToken: "old-access",
            refreshToken: "keep-refresh",
            expiresAtMilliseconds: 1
        )

        let refreshed = try await client.refresh(existing, now: Date(timeIntervalSince1970: 1_800_000_000))

        #expect(refreshed.accessToken == "new-access")
        #expect(refreshed.refreshToken == "keep-refresh")
        #expect(refreshed.expiresAtMilliseconds == 1_800_003_600_000)
        #expect(await transport.requests.first?.value(forHTTPHeaderField: "User-Agent") == "burn/\(burnVersion)")
    }

    @Test("a lifetime no login has is read as an hour: the renewed login is still kept",
          arguments: ["-1", "10000000000000000"])
    func absurdLifetime(seconds: String) async throws {
        let transport = StubHTTPTransport(response: #"{"access_token":"new","refresh_token":"next","expires_in":\#(seconds)}"#)
        let old = ClaudeOAuthCredential(accessToken: "old", refreshToken: "spent", expiresAtMilliseconds: 1)
        let renewed = try await ClaudeAPIClient(transport: transport).refresh(old, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(renewed.refreshToken == "next" && renewed.expiresAtMilliseconds == 1_800_003_600_000)
    }

    @Test("a refresh token the server says is invalid is reported as a dead grant")
    func invalidGrantIsDistinct() async throws {
        let client = ClaudeAPIClient(transport: StubHTTPTransport(
            response: #"{"error":"invalid_grant","error_description":"Refresh token not found or invalid"}"#,
            statusCode: 400
        ))

        await #expect(throws: ProviderAPIError.invalidGrant) {
            try await client.refresh(Self.expired, now: Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    @Test("other refresh errors keep their HTTP status", arguments: [
        (400, #"{"error":"invalid_request"}"#),
        (400, #"{"error":"invalid_client"}"#),
        (400, "not json"),
        (401, #"{"error":"invalid_grant"}"#),
        (503, ""),
    ])
    func otherRefreshErrorsKeepStatus(status: Int, body: String) async throws {
        let client = ClaudeAPIClient(transport: StubHTTPTransport(response: body, statusCode: status))

        await #expect(throws: ProviderAPIError.httpStatus(status)) {
            try await client.refresh(Self.expired, now: Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    private static let withGrants = #"{"seven_day":{"utilization":97},"cedar_ember":{"eligible":true,"grants":[{"id":"ready","clears":["seven_day"],"resets_left":2,"ends_at":"2030-01-01T00:00:00.000Z","usable_now":true,"use_requires_limit":false},{"id":"wait","clears":["seven_day"],"resets_left":1,"usable_now":false},{"id":"model-only","clears":["seven_day_opus"],"resets_left":1},{"id":"paused","clears":["seven_day"],"resets_left":1,"paused":true},{"id":"empty","clears":["seven_day"],"resets_left":0},{"id":"expired","clears":["seven_day"],"resets_left":1,"ends_at":"2020-01-01T00:00:00Z"},{"id":"bad-date","clears":["seven_day"],"resets_left":1,"ends_at":"invalid"},{"id":"Bad ID","clears":["seven_day"],"resets_left":1},{"id":"open","clears":["seven_day"],"resets_left":1}]}}"#

    private static let expired = ClaudeOAuthCredential(
        accessToken: "old-access",
        refreshToken: "superseded",
        expiresAtMilliseconds: 1
    )
}

private actor StubHTTPTransport: HTTPTransport {
    private let data: Data
    private let statusCode: Int
    private(set) var requests: [URLRequest] = []

    init(response: String, statusCode: Int = 200) {
        data = Data(response.utf8)
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (data, response)
    }
}
