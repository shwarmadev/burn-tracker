import BurnAccounts
import Foundation

/// Codex's accounts on a Mac with no Codex command line: listed, never read.
struct MissingCodexService: CodexAccountServicing {
    func accounts(
        configuration: BurnConfiguration,
        now: Date
    ) -> [CodexAccountUsage] {
        configuration.codexProfiles.map { profile in
            CodexAccountUsage(
                accountID: profile.accountID,
                email: profile.email,
                isActive: profile.accountID == configuration.activeCodexAccountID,
                freshness: .unavailable,
                shortWindow: nil,
                weekly: nil,
                plan: profile.plan,
                issue: .cliUnavailable
            )
        }
    }

    func isLoginUnknown(among profiles: [CodexProfile]) -> Bool { true }

    func switchCodex(to target: CodexProfile, configuration: BurnConfiguration, beforeLiveWrite: (@Sendable () -> Bool)?) throws {
        throw CodexAppServerError.timedOut
    }
}
