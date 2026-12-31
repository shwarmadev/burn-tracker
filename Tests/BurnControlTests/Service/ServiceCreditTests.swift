import BurnCore
import BurnLogic
import Foundation
import os
import Testing
@testable import BurnAccounts
@testable import BurnControl

/// The service's own loop over the real accounts, reset journal and sender, with invented providers.
struct ServiceCreditTests {
    static let plan = "aaaaaaaa-0000-4000-8000-000000000001", payer = "aaaaaaaa-0000-4000-8000-000000000002"

    @Test("a Claude reset that never gets a clear answer gives way to paid use, which stays; a new week may ask again",
          arguments: ["one credit", "two credits", "a list that stops naming them"])
    func paysWhenAResetNeverAnswers(row: String) async throws {
        let providers = Providers()
        providers.set {
            $0.active = Self.plan
            $0.used = [Self.plan: 100, Self.payer: 100]
            $0.credits = row == "two credits" ? ["g-1", "g-2"] : ["g-1"]
        }
        let service = try await providers.service()

        await providers.run(service, minutes: 1)
        #expect(providers.state.sent.map(\.credit) == ["g-1"])
        if row == "a list that stops naming them" { providers.set { $0.listed = false } }
        // Each asked for twice, with ten minutes to show each time, and the loop backs off between.
        await providers.run(service, minutes: row == "two credits" ? 60 : 30)
        #expect(providers.state.active == Self.payer)
        let tries = providers.state.sent.count
        #expect(tries == ["one credit": 2, "two credits": 4][row, default: 1])
        await providers.run(service, minutes: 30)
        #expect(providers.state.active == Self.payer && providers.state.sent.count == tries)
        #expect(Set(providers.state.sent.map(\.id)).count == (row == "two credits" ? 2 : 1), "one request ID a credit")

        guard row == "one credit" else { return }
        await providers.run(service, minutes: 300, every: 5)
        #expect(providers.state.active == Self.payer && providers.state.sent.count == tries, "not again this week")
        providers.set { $0.ends += 7 * 86_400; $0.answers = true }
        await providers.run(service, minutes: 10)
        #expect(providers.state.sent.count == tries + 1 && Set(providers.state.sent.map(\.id)).count == 1)
        #expect(providers.state.used[Self.plan] == 0 && providers.state.active == Self.plan)
    }

    @Test("answers that leave out a known credit let paid use go, and the credit goes once it is listed again")
    func paysWhileTheListIsMissing() async throws {
        let providers = Providers()
        providers.set {
            $0.active = Self.plan
            $0.used = [Self.plan: 50, Self.payer: 100]
            $0.credits = ["g-1"]
            $0.answers = true
        }
        let service = try await providers.service()
        await providers.run(service, minutes: 1)
        providers.set { $0.used[Self.plan] = 100; $0.listed = false }
        await providers.run(service, minutes: 10)
        #expect(providers.state.active == Self.payer && providers.state.sent.isEmpty)

        providers.set { $0.listed = true }
        await providers.run(service, minutes: 10)
        #expect(providers.state.active == Self.plan && providers.state.sent.map(\.credit) == ["g-1"])
    }

    @Test("an open Codex attempt leaves the loop free to move to an account with room")
    func codexMovesOnWhileAnAttemptIsOpen() async throws {
        let providers = Providers()
        providers.set {
            $0.active = "cx-1"
            $0.used = ["cx-1": 100, "cx-2": 100]
            $0.credits = ["cr-1"]
        }
        let service = try await providers.service()
        await providers.run(service, .codex, minutes: 20)
        #expect(providers.state.sent.count > 1 && providers.state.active == "cx-1")

        providers.set { $0.used["cx-2"] = 0 }
        await providers.run(service, .codex, minutes: 6)

        #expect(providers.state.active == "cx-2")
        #expect(Set(providers.state.sent.map(\.credit)) == ["cr-1"])
    }
}

/// Both providers: whose login is live, what each account has used, and the first account's credits. Until `answers`,
/// every reset request ends in an error that says nothing.
private final class Providers: ClaudeAccountServicing, CodexAccountServicing, ClaudeSwitching {
    struct State {
        var active = ""
        var used: [String: Double] = [:]
        var ends = after(5 * 86_400)
        var credits: [String] = []
        var listed = true, answers = false
        var sent: [(credit: String?, id: String)] = []
    }

    static let config = """
    {"usage_only": false, "automatic_resets": true, "track_reset_credits": true, "paid_usage_allowed": true,
     "claude_paid_fallback_account_uuid": "\(ServiceCreditTests.payer)",
     "claude_profiles": [
      {"account_uuid": "\(ServiceCreditTests.plan)", "email": "a@example.com"},
      {"account_uuid": "\(ServiceCreditTests.payer)", "email": "b@example.com"}],
     "codex": {"active_account_id": "cx-1", "profiles": [
      {"account_id": "cx-1", "email": "c@example.com", "plan": "plus"},
      {"account_id": "cx-2", "email": "d@example.com", "plan": "plus"}]}}
    """
    static let expires = after(20 * 86_400)

    let harness = Harness(config: config)
    private let held = OSAllocatedUnfairLock(initialState: State())
    var state: State { held.withLock { $0 } }
    func set(_ change: (inout State) -> Void) { held.withLockUnchecked { change(&$0) } }

    func service() async throws -> BurnService {
        let folder = harness.app.support, clock = harness.clock, now: @Sendable () -> Date = { clock.now }
        let notes = ClaudeBlockNotesFile(path: folder.appending(path: "blocks.jsonl"))
        let sender = CreditSender(directory: folder, claudeLogin: { _ in Data() }, claudeReset: { [self] _, _, grant, id in
            try spend(grant, id, or: ClaudeResetClientError.httpStatus(400))
            return .reset
        }, codex: { [self] account, id, pick in
            let data = limits(account)
            try spend(try pick(try CodexUsageSnapshot.decode(data), data), id, or: URLError(.networkConnectionLost))
            return .reset
        }, clock: now)
        let accounts = LiveAccounts(store: harness.store, claude: self, claudeSwitcher: self, codex: self, blockNotes: notes,
                                    switchLog: ClaudeSwitchLog(path: harness.app.claudeSwitchLog), unfinishedMarker: folder.appending(path: "marker"), credits: sender,
                                    mayWriteLive: { _ in true }, clock: now)
        return await harness.service(accounts: accounts)
    }

    /// The loop's passes, one every `every` minutes.
    func run(_ service: BurnService, _ tool: Tool = .claude, minutes: Int, every: Int = 1) async {
        for _ in 0..<(minutes / every) {
            await service.pass(tool)
            harness.clock.advance(Double(every) * 60)
        }
    }

    private func spend(_ credit: String?, _ id: String, or error: any Error) throws {
        try held.withLock { state in
            state.sent.append((credit, id))
            guard state.answers else { throw error }
            state.credits.removeAll { $0 == credit }
            state.used[ServiceCreditTests.plan] = 0
        }
    }

    private func week(_ account: String) -> UsageWindow {
        UsageWindow(utilization: state.used[account] ?? 0, resetsAt: state.ends)
    }
    private func credits(_ account: String) -> [String] {
        [ServiceCreditTests.plan, "cx-1"].contains(account) ? state.credits : []
    }

    /// Reads as the real service does: the answers also go in the usage cache, where a refill shows.
    func accounts(configuration: BurnConfiguration, now: Date) async -> [ClaudeAccountUsage] {
        func grants(_ account: String) -> [ClaudeResetGrant]? {
            guard state.listed else { return nil }
            return credits(account).map {
                ClaudeResetGrant(id: $0, expiresAt: Self.expires, resetsLeft: 1, usableNow: true, useRequiresLimit: false)
            }
        }
        let cached = configuration.claudeProfiles.map(\.accountUUID).map { account in
            (account, CachedClaudeUsage(usage: ClaudeUsageSnapshot(fiveHour: nil, weekly: week(account), fable: nil,
                                                                  resetGrants: grants(account)), updatedAt: now))
        }
        try? JSONEncoder().encode(ClaudeUsageCache(schemaVersion: 1, accounts: Dictionary(uniqueKeysWithValues: cached)))
            .write(to: harness.app.support.appending(path: "native-claude-cache.json"))
        return configuration.claudeProfiles.map {
            ClaudeAccountUsage(accountUUID: $0.accountUUID, email: $0.email, isActive: $0.accountUUID == state.active,
                               freshness: .fresh, fiveHour: nil, weekly: week($0.accountUUID), fable: nil,
                               resetGrants: grants($0.accountUUID))
        }
    }

    func accounts(configuration: BurnConfiguration, now: Date) async -> [CodexAccountUsage] {
        configuration.codexProfiles.map {
            let listed = credits($0.accountID)
            var usage = CodexAccountUsage(accountID: $0.accountID, email: $0.email, isActive: $0.accountID == state.active,
                                          freshness: .fresh, shortWindow: nil, weekly: week($0.accountID),
                                          availableResetCredits: listed.count,
                                          resetCreditExpiries: listed.map { _ in Self.expires })
            usage.creditIDs = listed
            return usage
        }
    }

    private func limits(_ account: String) -> Data {
        let listed = credits(account).map {
            #"{"id":"\#($0)","status":"available","expiresAt":\#(Self.expires.timeIntervalSince1970)}"#
        }
        return Data(#"""
        {"rateLimits":{"secondary":{"usedPercent":\#(state.used[account] ?? 0),"windowDurationMins":10080,
         "resetsAt":\#(state.ends.timeIntervalSince1970)}},
         "rateLimitResetCredits":{"availableCount":\#(listed.count),"credits":[\#(listed.joined(separator: ","))]}}
        """#.utf8)
    }

    func isLoginUnknown(among profiles: [CodexProfile]) -> Bool { false }

    func switchCodex(to target: CodexProfile, configuration: BurnConfiguration, beforeLiveWrite: (@Sendable () -> Bool)?) async throws {
        set { $0.active = target.accountID }
    }

    func switchAccount(to target: ClaudeProfile, enrolledProfiles: [ClaudeProfile], reason: ClaudeSwitchReason, now: Date,
                       activationCheck: (@Sendable (ClaudeUsageSnapshot?) -> Bool)?,
                       expectedActive: String?) async throws -> ClaudeSwitchResult {
        let answer = ClaudeUsageSnapshot(fiveHour: nil, weekly: week(target.accountUUID), fable: nil)
        if let activationCheck, !activationCheck(answer) { throw ClaudeSwitchError.targetCheckFailed }
        set { $0.active = target.accountUUID }
        return .switched
    }
    func recover(enrolledProfiles: [ClaudeProfile]) async throws {}
    func tellSessionsIfPending() async {}
}
