// What a person is told about an account: which one they named, what its card offers, and why
// something did not work.
@testable import BurnAccounts
import Foundation
import Testing
@testable import BurnControl

@Suite struct AccountMatchTests {
    let claude = [
        ClaudeProfile(accountUUID: "UUID-1", email: "one@example.com"),
        ClaudeProfile(accountUUID: "uuid-2", email: "two@example.com"),
    ]
    let codex = [
        CodexProfile(accountID: "acct-a", email: "shared@example.com", plan: "pro"),
        CodexProfile(accountID: "acct-b", email: "shared@example.com", plan: "team"),
        CodexProfile(accountID: "acct-c", email: "solo@example.com", plan: "pro"),
    ]

    @Test func claudeByEmailOrUUIDIgnoringCase() throws {
        #expect(try NamedAccount.claude("ONE@example.com", in: claude).accountUUID == "UUID-1")
        #expect(try NamedAccount.claude("uuid-1", in: claude).email == "one@example.com")
        #expect(throws: CommandRefusal.self) { try NamedAccount.claude("three@example.com", in: claude) }
        #expect(throws: CommandRefusal.self) { try NamedAccount.claude(nil, in: claude) }
        #expect(throws: CommandRefusal.self) { try NamedAccount.claude("", in: claude) }
    }

    @Test func codexSharedEmailNeedsTheID() throws {
        #expect(throws: CommandRefusal.self) { try NamedAccount.codex("shared@example.com", in: codex) }
        #expect(try NamedAccount.codex("acct-b", in: codex).plan == "team")
        #expect(try NamedAccount.codex("SOLO@example.com", in: codex).accountID == "acct-c")
        #expect(throws: CommandRefusal.self) { try NamedAccount.codex("ACCT-A", in: codex) }
    }
}

@Suite struct CardRuleTests {
    func claude(active: Bool = false, freshness: UsageFreshness = .fresh) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: "u", email: "e", isActive: active, freshness: freshness, fiveHour: nil, weekly: nil, fable: nil)
    }

    func codex(active: Bool = false, freshness: UsageFreshness = .fresh, credits: Int? = nil,
               issue: CodexUsageIssue? = nil) -> CodexAccountUsage {
        CodexAccountUsage(accountID: "a", email: "e", isActive: active, freshness: freshness, shortWindow: nil, weekly: nil,
                          availableResetCredits: credits, issue: issue)
    }

    @Test func claudeCard() {
        #expect(AccountRules.claude(claude(), usageOnly: false) == .switchAccount)
        #expect(AccountRules.claude(claude(), usageOnly: false, loginUsable: false) == .reauthenticate)
        #expect(AccountRules.claude(claude(), usageOnly: true) == nil)
        for freshness: UsageFreshness in [.rejected, .malformed] {
            #expect(AccountRules.claude(claude(freshness: freshness), usageOnly: false) == .reauthenticate)
            #expect(AccountRules.claude(claude(freshness: freshness), usageOnly: true) == .reauthenticate)
        }
    }

    /// The active account offers Reauth only when its live login is already unusable: the server refused it, or Burn
    /// cannot read a usable token from it. Usage-only mode doesn't matter, since reauth keeps it active.
    @Test func claudeCardActive() {
        #expect(AccountRules.claude(claude(active: true), usageOnly: false) == nil)
        #expect(AccountRules.claude(claude(active: true, freshness: .stale), usageOnly: false) == nil)
        #expect(AccountRules.claude(claude(active: true, freshness: .rejected), usageOnly: true) == .reauthenticate)
        #expect(AccountRules.claude(claude(active: true, freshness: .stale), usageOnly: false, loginUsable: false) == .reauthenticate)
        #expect(AccountRules.claude(claude(active: true), usageOnly: true, loginUsable: false) == .reauthenticate)
    }

    @Test func codexCard() {
        #expect(AccountRules.codex(codex(), usageOnly: false) == .switchAccount)
        #expect(AccountRules.codex(codex(active: true), usageOnly: false) == nil)
        #expect(AccountRules.codex(codex(), usageOnly: true) == nil)
        #expect(AccountRules.codex(codex(freshness: .stale, issue: .credentialUnavailable), usageOnly: true) == .reauthenticate)
        #expect(AccountRules.codex(codex(active: true, freshness: .stale, issue: .signedOut), usageOnly: false) == .reauthenticate)
        #expect(AccountRules.codex(codex(freshness: .stale, issue: .timedOut), usageOnly: false) == .switchAccount)
        // A check Burn skipped on purpose: no sign-in fixes it, and no switch is offered either.
        for skip in [CodexCheckSkip.sharedLogin, .liveFileUnreadable, .codexBusy] {
            for freshness in [UsageFreshness.stale, .unavailable] {
                var account = codex(freshness: freshness)
                account.checkSkipped = skip
                #expect(AccountRules.codex(account, usageOnly: false) == nil)
                #expect(AccountRules.codex(account, usageOnly: true) == nil)
            }
        }
    }

    @Test("a skip reason from a newer service still reads, and asks for no sign-in")
    func skippedCodexRow() throws {
        let newer = Data(#"{"accountID":"a","email":"e","isActive":false,"freshness":"stale","plan":"pro","issue":"unknown","checkSkipped":"someFutureReason"}"#.utf8)
        let future = try JSONDecoder().decode(CodexAccountUsage.self, from: newer)
        #expect(future.checkSkipped == .unknown)
        #expect(AccountRules.codex(future, usageOnly: false) == nil)
    }

    /// A too-soon reset is fixed by waiting for the next poll, so the message never points at
    /// a sign-in or reauth the card would refuse anyway.
    @Test func codexTooSoonResetSaysWait() {
        let message = BurnService.kept(.tokenExpiring, "a@example.com")
        for hint in ["reauth", "sign", "log in", "login", "authenticat"] {
            #expect(!message.lowercased().contains(hint), "\(hint)")
        }
    }

    @Test func codexReset() {
        #expect(AccountRules.codexResetOffered(codex(credits: 1)))
        #expect(!AccountRules.codexResetOffered(codex(credits: 0)))
        #expect(!AccountRules.codexResetOffered(codex(credits: nil)))
        #expect(!AccountRules.codexResetOffered(codex(freshness: .stale, credits: 2)))
    }

    @Test func refusals() {
        #expect(AccountRules.refusal(asked: .switchAccount, offered: .reauthenticate, isActive: false, usageOnly: false).contains("reauth"))
        #expect(AccountRules.refusal(asked: .reauthenticate, offered: .switchAccount, isActive: false, usageOnly: false).contains("switch"))
        #expect(AccountRules.refusal(asked: .switchAccount, offered: nil, isActive: true, usageOnly: false).contains("already active"))
        #expect(AccountRules.refusal(asked: .switchAccount, offered: nil, isActive: false, usageOnly: true).contains("Usage-only"))
        #expect(AccountRules.refusal(asked: .reauthenticate, offered: nil, isActive: true, usageOnly: false)
            == "That account is active and its sign-in still works. Reauth is only for a sign-in that stopped working.")
        #expect(AccountRules.refusal(asked: .reauthenticate, offered: nil, isActive: false, usageOnly: false).hasPrefix("Control would not offer"))
    }
}

@Suite struct AccountMessageTests {
    /// The one fact or command each message must hold: none may fall through to a general sentence.
    @Test(arguments: [
        (ClaudeSwitchError.liveIdentityUnverified, "sign in to the account Burn names"),
        (ClaudeSwitchError.macAsleep, "Wake the Mac and try again."),
        (MacAsleep(), "Wake the Mac and try again."),
        (ClaudeSwitchError.targetMayBeLiveLogin, "Run `burn reauth claude <email or ID>`"),
        (ProviderAuthenticatorError.identityMismatch, "different account than requested. Nothing changed."),
        (ProviderAuthenticatorError.timedOut, "timed out. Nothing changed."),
        (ProviderAuthenticatorError.partialCode, "only part of the code. Nothing changed."),
        (ProviderAuthenticatorError.credentialUnavailable, "could not read the new login. Nothing changed."),
        (CodexAccountServiceError.identityMismatch, "Codex may now be signed in to another account: check `burn status`."),
        (CodexAccountServiceError.liveLoginNotSaved, "sign out with `codex logout` and switch again only once that account shows fresh there."),
        (CodexAccountServiceError.liveLoginChanged, "Codex did not switch."),
    ] as [(any Error, String)])
    func aFailureSaysWhatToDo(error: any Error, fact: String) {
        #expect(AccountMessages.failure(error).contains(fact))
    }
}

@Suite struct StatusTextTests {
    @Test func age() {
        let now = Date()
        #expect(StatusText.age(now.addingTimeInterval(-59), now: now) == "0m")
        #expect(StatusText.age(now.addingTimeInterval(-3_660), now: now) == "1h 1m")
        #expect(StatusText.age(now.addingTimeInterval(-90_000), now: now) == "1d 1h")
        #expect(StatusText.age(now.addingTimeInterval(60), now: now) == "0m")
    }
}
