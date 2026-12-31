import Foundation

public protocol ClaudeAccountServicing: Sendable {
    func accounts(
        configuration: BurnConfiguration,
        now: Date
    ) async -> [ClaudeAccountUsage]
}

/// What `LiveAccounts` needs of `ClaudeSwitchService`.
public protocol ClaudeSwitching: Sendable {
    /// `activationCheck` runs on the target's usage answer the switch itself just read, before anything goes live. A
    /// false answer stops the switch with `targetCheckFailed`. Nil reading: the answer named no paid amount, or Claude
    /// rate limited the check. A non-nil `expectedActive` stops the switch with `liveIdentityUnverified`, before
    /// anything is written, when the live account read under the switch lock is another one (an automatic switch never
    /// acts on a sign-in made since its readings).
    func switchAccount(
        to target: ClaudeProfile,
        enrolledProfiles: [ClaudeProfile],
        reason: ClaudeSwitchReason,
        now: Date,
        activationCheck: (@Sendable (ClaudeUsageSnapshot?) -> Bool)?,
        expectedActive: String?
    ) async throws -> ClaudeSwitchResult
    func recover(enrolledProfiles: [ClaudeProfile]) async throws
    func tellSessionsIfPending() async
}

extension ClaudeSwitchService: ClaudeSwitching {}

public protocol CodexAccountServicing: Sendable {
    func accounts(
        configuration: BurnConfiguration,
        now: Date
    ) async -> [CodexAccountUsage]
    /// Whether Codex is signed in to a login that is none of `profiles`', or that Burn can't tell: a switch would lose
    /// it. The login file answers, not the account Burn has as active: that one may have been removed since.
    func isLoginUnknown(among profiles: [CodexProfile]) -> Bool
    /// `beforeLiveWrite` is asked right before the live login is written.
    func switchCodex(
        to target: CodexProfile,
        configuration: BurnConfiguration,
        beforeLiveWrite: (@Sendable () -> Bool)?
    ) async throws
    /// One credit for `CreditSender`; `choose` sees this session's limits and names the credit or throws.
    func consumeCredit(profile: CodexProfile, requestID: String,
                       choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome
}

extension CodexAccountServicing {
    public func consumeCredit(profile: CodexProfile, requestID: String,
                              choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        throw ResetNotSent(reason: CodexResetError.codexUnavailable)
    }
}
