@testable import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

/// When a refused login is told, and when Burn stays quiet. Invented accounts.
struct SignInAlertsTests {
    static let a = "00000000-0000-4000-8000-00000000000a", b = "00000000-0000-4000-8000-00000000000b"

    /// The emails told by each poll of account a.
    private func told(_ logins: SignInAlerts.Login...) -> [Int] {
        var alerts = SignInAlerts()
        return logins.map { alerts.check(.claude, [(Self.a, "a@example.com", $0)]).count }
    }

    @Test func aRefusedLoginIsToldOnceUntilItWorksAgain() {
        #expect(told(.refused, .refused, .refused) == [1, 0, 0])
        #expect(told(.refused, .works, .refused) == [1, 0, 1])
        #expect(told(.works, .unclear, .works) == [0, 0, 0])
    }

    @Test func aPollThatCannotTellChangesNothing() {
        #expect(told(.refused, .unclear, .refused, .works, .unclear, .refused) == [1, 0, 0, 0, 0, 1])
    }

    @Test func theAlertNamesTheAccountAndKeepsTheEmailOutOfTheTitle() throws {
        var alerts = SignInAlerts()
        let due = alerts.check(.codex, [("x1", "x1@example.com", .refused), ("x2", "x2@example.com", .works)])
        let alert = try #require(due.first)
        #expect(due.count == 1)
        #expect((alert.kind, alert.tool, alert.account) == (.signIn, .codex, "x1"))
        #expect((alert.title, alert.body) == ("Codex sign-in needed", "Sign in to x1@example.com again in Burn."))
    }

    @Test func aRemovedAccountIsForgotten() {
        var alerts = SignInAlerts()
        #expect(alerts.check(.claude, [(Self.a, "a@example.com", .refused)]).count == 1)
        #expect(alerts.check(.claude, [(Self.b, "b@example.com", .works)]).isEmpty)
        #expect(alerts.check(.claude, [(Self.a, "a@example.com", .refused)]).count == 1)
    }

    @Test func toolsAreKeptApartAndAnIDsCaseIsIgnored() {
        var alerts = SignInAlerts()
        #expect(alerts.check(.claude, [(Self.a.uppercased(), "a@example.com", .refused)]).count == 1)
        #expect(alerts.check(.codex, []).isEmpty)
        #expect(alerts.check(.claude, [(Self.a, "a@example.com", .refused)]).isEmpty)
    }

    // MARK: What a poll says of a login

    static func account(_ freshness: UsageFreshness, active: Bool = false) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: a, email: "a@example.com", isActive: active, freshness: freshness, fiveHour: nil,
                           weekly: nil, fable: nil)
    }

    @Test func claudeGoesByItsReading() {
        #expect(SignInAlerts.login(Self.account(.rejected)) == .refused)
        #expect(SignInAlerts.login(Self.account(.rejected, active: true)) == .refused)
        #expect(SignInAlerts.login(Self.account(.fresh)) == .works)
        #expect(SignInAlerts.login(Self.account(.malformed)) == .refused)
        #expect(SignInAlerts.login(Self.account(.malformed, active: true)) == .unclear)
        for freshness: UsageFreshness in [.stale, .unavailable] {
            #expect(SignInAlerts.login(Self.account(freshness)) == .unclear)
        }
    }

    @Test func codexGoesByItsReading() {
        func login(_ freshness: UsageFreshness, _ issue: CodexUsageIssue? = nil, active: Bool = false,
                   skipped: CodexCheckSkip? = nil) -> SignInAlerts.Login {
            var account = CodexAccountUsage(accountID: "x1", email: "x1@example.com", isActive: active,
                                            freshness: freshness, shortWindow: nil, weekly: nil, issue: issue)
            account.checkSkipped = skipped
            return SignInAlerts.login(account)
        }
        for issue: CodexUsageIssue in [.signedOut, .identityMismatch, .credentialUnavailable] {
            #expect(login(.unavailable, issue) == .refused)
            #expect(login(.stale, issue, skipped: .sharedLogin) == .unclear)
        }
        #expect(login(.unavailable, .credentialUnavailable, active: true) == .unclear)
        #expect(login(.fresh) == .works)
        #expect(login(.stale) == .unclear)
    }
}
