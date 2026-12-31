// Which action each account can take now: a switch, a new sign-in, or neither. A command runs only when it asks for
// the one offered.
import BurnAccounts
import Foundation

enum AccountAction: Equatable {
    case switchAccount
    case reauthenticate
}

enum AccountRules {
    /// A reauth is offered only for a login that stopped working: the last poll said so, or it is not `loginUsable`.
    /// That is asked only for a reauth: of the active account, whether Burn can read a usable live login
    /// (ClaudeSwitchService.liveLoginUsable); of another, whether the last switch a person ordered refused its saved
    /// login. A new sign-in is no switch, so usage-only mode does not hide it.
    static func claude(_ account: ClaudeAccountUsage, usageOnly: Bool, loginUsable: Bool = true) -> AccountAction? {
        if account.needsSignIn || !loginUsable { return .reauthenticate }
        return account.isActive || usageOnly ? nil : .switchAccount
    }

    /// A Claude reauth that is not offered is still allowed in the last 7 days of the
    /// account's sign-in (`signInEndsAt`, the saved login's `refreshTokenExpiresAt`), so a
    /// person renews every account in one sitting. A failed early sign-in leaves the working
    /// login as it was. With no date, only an offered one is.
    static func claudeReauthAllowed(offered: AccountAction?, signInEndsAt: Date?, now: Date) -> Bool {
        guard offered != .reauthenticate else { return true }
        guard let signInEndsAt else { return false }
        return signInEndsAt.timeIntervalSince(now) <= 7 * 24 * 60 * 60
    }

    /// Why a Claude reauth was refused, with the sign-in's end when Burn knows it.
    static func claudeReauthRefusal(offered: AccountAction?, isActive: Bool, usageOnly: Bool, signInEndsAt: Date?) -> String {
        let reason = refusal(asked: .reauthenticate, offered: offered, isActive: isActive, usageOnly: usageOnly)
        guard let signInEndsAt else {
            return reason + " Burn can't read when its sign-in ends, so an early reauth is not offered."
        }
        let day = signInEndsAt.formatted(.iso8601.year().month().day())
        return reason + " Its sign-in lasts until \(day); reauth opens 7 days before that."
    }

    static func codex(_ account: CodexAccountUsage, usageOnly: Bool) -> AccountAction? {
        // A check Burn skipped on purpose: a sign-in would not fix it, and a switch would refuse it.
        if account.checkSkipped != nil { return nil }
        if account.needsSignIn { return .reauthenticate }
        guard !account.isActive, !usageOnly else { return nil }
        return .switchAccount
    }

    /// A Codex reauth that is not offered is still allowed while the account can't be read, whatever the reason: a new
    /// sign-in may bring it back.
    static func codexReauthAllowed(_ account: CodexAccountUsage) -> Bool {
        account.checkSkipped == nil && account.freshness != .fresh
    }

    /// Reset is only offered when the account has an earned credit and a live credential.
    static func codexResetOffered(_ account: CodexAccountUsage) -> Bool {
        account.freshness == .fresh && (account.availableResetCredits ?? 0) > 0
    }

    /// Why the action asked for is not the one offered.
    static func refusal(asked: AccountAction, offered: AccountAction?, isActive: Bool, usageOnly: Bool) -> String {
        switch (asked, offered) {
        case (.switchAccount, .reauthenticate): "That account needs a new sign-in first. Use reauth."
        case (.reauthenticate, .switchAccount): "That account's sign-in is fine. Use switch."
        case (.switchAccount, nil) where isActive: "That account is already active."
        case (.reauthenticate, nil) where isActive: "That account is active and its sign-in still works. Reauth is only for a sign-in that stopped working."
        case (.switchAccount, nil) where usageOnly: "Usage-only mode is on, so switching is off."
        default: "Control would not offer that for this account right now. Check `\(burn) status`."
        }
    }
}
