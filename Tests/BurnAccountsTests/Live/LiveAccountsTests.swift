import BurnCore
import Foundation
import os
import Testing
@testable import BurnAccounts

@Suite("Accounts: one front door")
struct LiveAccountsTests {
    static let one = "aaaaaaaa-0000-4000-8000-000000000001"
    static let two = "aaaaaaaa-0000-4000-8000-000000000002"
    static let now = Date(timeIntervalSince1970: 1_900_000_000)

    /// Decided at the default switch point.
    static func basis(_ generation: Int) -> Basis { Basis(generation: generation, switchPoint: 98) }

    // MARK: Generation

    @Test("a pass begun before a sign-in, an enrolment change or a switch never acts")
    func oldGenerationNeverActs() async throws {
        let home = try Home()
        defer { home.remove() }
        let accounts = home.accounts()
        _ = await accounts.poll(.claude)
        let start = accounts.generation

        accounts.signInSaved()
        #expect(await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one, basis: Self.basis(start))
            == .notNow("a sign-in or enrolment changed since the readings"))
        #expect(await home.switcher.targets.isEmpty)

        let afterSignIn = accounts.generation
        try home.writeConfig(claude: [Self.one])
        _ = await accounts.poll(.claude)
        #expect(accounts.generation > afterSignIn)

        let beforeSwitch = accounts.generation
        try home.writeConfig()
        await home.switcher.answer(Self.answer(billing: false, used: 40))
        _ = await accounts.poll(.claude)
        #expect(await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one,
                                        basis: Self.basis(accounts.generation)) == .done)
        #expect(accounts.generation > beforeSwitch + 1)
    }

    @Test("an account added or removed counts once: the next poll keeps its generation")
    func enrolmentCountsOnce() async throws {
        let home = try Home()
        defer { home.remove() }
        let accounts = home.accounts()
        _ = await accounts.poll(.claude)

        try home.writeConfig(claude: [Self.one])
        accounts.signInSaved()
        let generation = accounts.generation
        _ = await accounts.poll(.claude)

        #expect(generation == 1 && accounts.generation == generation)
    }

    @Test("a confirmed switch, ordered or automatic, is the account in use at once")
    func switchShowsAtOnce() async throws {
        let home = try Home()
        defer { home.remove() }
        let accounts = home.accounts()
        for tool in [Tool.claude, .codex] { _ = await accounts.poll(tool) }

        try await accounts.manualSwitch(Self.two, tool: .claude)
        #expect(await accounts.switchTo("cx-2", tool: .codex, mode: .plan, expectActive: "cx-1",
                                        basis: Self.basis(accounts.generation)) == .done)

        #expect(accounts.lastRead.claude?.filter(\.isActive).map(\.accountUUID) == [Self.two])
        #expect(accounts.lastRead.codex?.filter(\.isActive).map(\.accountID) == ["cx-2"])
    }

    // MARK: Unfinished switch (row 5)

    @Test("while the marker exists nothing switches, and recovery is asked to settle it")
    func unfinishedSwitchStopsActing() async throws {
        let home = try Home()
        defer { home.remove() }
        try Data().write(to: home.marker)
        let accounts = home.accounts()

        #expect(accounts.unfinishedSwitch(.claude))
        #expect(!accounts.unfinishedSwitch(.codex))
        #expect(await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one,
                                        basis: Self.basis(accounts.generation)) == .notNow("a switch is unfinished"))
        await accounts.recover(.claude)
        #expect(await home.switcher.targets.isEmpty)
        #expect(await home.switcher.recoveries == 1)
    }

    // MARK: Live write checks (rows 7, 12)

    @Test("switching denied or the payer changed during the switch stops every mode, on a plan that can't bill too",
          arguments: [Mode.plan, .lastPoints], [true, false])
    func configurationChangedDuringSwitch(mode: Mode, denied: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        await home.switcher.answer(Self.answer(billing: false, used: 40))
        await home.switcher.setDuring { try? home.writeConfig(payer: denied ? Self.two : Self.one, usageOnly: denied) }

        #expect(await home.accounts().switchTo(Self.two, tool: .claude, mode: mode, expectActive: Self.one, basis: Self.basis(0))
            == .notNow("target_check_failed"))
        #expect(await home.switcher.written.isEmpty)
    }

    @Test("a limit noted while the switch reads the target stops a login that bills", arguments: [Self.one, Self.two])
    func limitNotedDuringSwitch(payer: String) async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(payer: payer, paidAllowed: false)
        await home.switcher.answer(Self.answer(billing: true, used: 99))
        await home.switcher.setDuring {
            try? home.notes.append(ClaudeBlockNote(time: Self.now, accountUUID: Self.two, limitType: .fiveHour,
                                                   resetsAt: Self.now + 3_600, resetsAtSource: .transcript))
        }

        _ = await home.accounts().switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one, basis: Self.basis(0))

        #expect(await home.switcher.written.isEmpty)
    }

    @Test("a limit the move was decided on that ends during the switch stops the live write",
          arguments: [Tool.claude, .codex], [2.0, 60])
    func limitEndsDuringSwitch(tool: Tool, limit: Double) async throws {
        let home = try Home()
        defer { home.remove() }
        await home.switcher.answer(Self.answer(billing: true, used: 100))
        let during: @Sendable () -> Void = { home.time.withLock { $0 += 3 } }
        await home.switcher.setDuring(during)
        await home.codex.setDuring(during)

        let result = await home.accounts().switchTo(tool == .claude ? Self.two : "cx-2", tool: tool,
                                                    mode: tool == .claude ? .paid : .plan,
                                                    expectActive: tool == .claude ? Self.one : "cx-1",
                                                    basis: Basis(generation: 0, switchPoint: 98, until: Self.now + limit))

        #expect((result == .done) == (limit > 3))
    }

    @Test("the owner's hold or a stop, asked right before the live write, writes nothing", arguments: [Tool.claude, .codex])
    func holdIsAskedLast(tool: Tool) async throws {
        let home = try Home()
        defer { home.remove() }
        let hold = OSAllocatedUnfairLock(initialState: false)
        await home.switcher.answer(Self.answer(billing: false, used: 40))
        await home.switcher.setDuring { hold.withLock { $0 = true } }
        await home.codex.setDuring { hold.withLock { $0 = true } }
        let accounts = home.accounts(mayWriteLive: { _ in !hold.withLock { $0 } })

        _ = await accounts.switchTo(tool == .claude ? Self.two : "cx-2", tool: tool, mode: .plan,
                                    expectActive: tool == .claude ? Self.one : "cx-1", basis: Self.basis(accounts.generation))

        #expect(hold.withLock { $0 })
        #expect(await home.switcher.written.isEmpty)
        #expect(await home.codex.written.isEmpty)
    }

    @Test("the live account is checked under the lock against the one the pass judged")
    func expectedActiveIsPassed() async throws {
        let home = try Home()
        defer { home.remove() }
        await home.switcher.setLive(Self.two)
        let accounts = home.accounts()

        let result = await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one,
                                             basis: Self.basis(accounts.generation))

        #expect(result == .notNow("live_identity_unverified"))
        #expect(await home.switcher.written.isEmpty)
    }

    @Test("a target that needs a sign-in refuses for certain; a busy lock or a Keychain hiccup only for now")
    func refusalsAreSorted() async throws {
        let provider = ActResult.refused
        for (error, expected) in [(ClaudeSwitchError.targetUnavailable, provider), (.busy, .notNow("switch_busy")),
                                  (.invalidCredential, .notNow(ClaudeSwitchError.invalidCredential.code))] {
            let home = try Home()
            defer { home.remove() }
            await home.switcher.fail(with: error)
            let accounts = home.accounts()

            #expect(await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one,
                                            basis: Self.basis(accounts.generation)) == expected)
            #expect(accounts.generation == 0)
        }
    }

    // MARK: Paid moves (rows 9, 12)

    @Test("a paid move refuses when the payer or permission changes during the switch", arguments: ["payer", "deny"])
    func paidMoveReadsConfigAgain(change: String) async throws {
        let home = try Home()
        defer { home.remove() }
        await home.switcher.setDuring {
            try? home.writeConfig(payer: change == "payer" ? Self.one : Self.two, paidAllowed: change != "deny")
        }
        let accounts = home.accounts()

        _ = await accounts.switchTo(Self.two, tool: .claude, mode: .paid, expectActive: Self.one,
                                    basis: Self.basis(accounts.generation))

        #expect(await home.switcher.written.isEmpty)
    }

    @Test("a paid move waits while a credit attempt is open, before the switch or during it")
    func paidMoveWaitsForCredit() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.openAttempt(account: Self.one)
        let accounts = home.accounts()
        #expect(await accounts.switchTo(Self.two, tool: .claude, mode: .paid, expectActive: Self.one,
                                        basis: Self.basis(accounts.generation)) == .notNow("a credit attempt is settling"))
        #expect(await home.switcher.targets.isEmpty)

        let opening = try Home()
        defer { opening.remove() }
        await opening.switcher.setDuring { try? opening.openAttempt(account: Self.one) }
        let later = opening.accounts()
        _ = await later.switchTo(Self.two, tool: .claude, mode: .paid, expectActive: Self.one, basis: Self.basis(later.generation))
        #expect(await opening.switcher.written.isEmpty)
    }

    @Test("paying names the account: a payer changed before the switch stops it")
    func payingNamesTheAccount() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(payer: Self.one)
        let accounts = home.accounts()
        _ = await accounts.switchTo(Self.two, tool: .claude, mode: .paid, expectActive: Self.one,
                                    basis: Self.basis(accounts.generation))
        #expect(await home.switcher.written.isEmpty)
    }

    @Test("with paying denied, last points never go to a billing account; its own plan room still does")
    func deniedOntoBillingAccount() async throws {
        let answer = Self.answer(billing: true, used: 40)
        #expect(try await !Self.goesLive(.lastPoints, on: answer, payer: Self.one, paidAllowed: false))
        #expect(try await Self.goesLive(.plan, on: answer, payer: Self.one, paidAllowed: false))
    }

    @Test("a sign-in saved, an account enrolled, a new switch point or a stop during the switch stops the live write", arguments: [Tool.claude, .codex])
    func basisIsAskedLast(tool: Tool) async throws {
        for change in ["sign-in", "enrol", "switch point", "stop"] {
            let home = try Home()
            defer { home.remove() }
            await home.switcher.answer(Self.answer(billing: false, used: 40))
            let accounts = home.accounts()
            _ = await accounts.poll(tool)
            let during: @Sendable () -> Void = {
                if change == "sign-in" { accounts.signInSaved() }
                else if change == "stop" { accounts.stop() }
                else if change == "switch point" { try? home.writeConfig(threshold: 99) }
                else { try? home.writeConfig(claude: [Self.one, Self.two, "aaaaaaaa-0000-4000-8000-000000000003"]) }
            }
            await home.switcher.setDuring(during)
            await home.codex.setDuring(during)
            let target = tool == .claude ? Self.two : "cx-2"

            _ = await accounts.switchTo(target, tool: tool, mode: .plan, expectActive: tool == .claude ? Self.one : "cx-1",
                                        basis: Self.basis(accounts.generation))

            #expect(await home.switcher.written.isEmpty, "\(change)")
            #expect(await home.codex.written.isEmpty, "\(change)")
        }
    }

    // MARK: Codex

    @Test("a Codex switch stops if Codex moved off the account judged, and denied switching before the write wins")
    func codexSwitchChecks() async throws {
        let home = try Home()
        defer { home.remove() }
        await home.codex.setDuring { try? home.writeConfig(usageOnly: true) }
        let accounts = home.accounts()

        _ = await accounts.switchTo("cx-2", tool: .codex, mode: .plan, expectActive: "cx-3",
                                    basis: Self.basis(accounts.generation))

        #expect(await home.codex.decidedActive == ["cx-3"])
        #expect(await home.codex.written.isEmpty)
    }

    @Test("a Codex login that needs a sign-in refuses for certain; a busy login lock only for now")
    func codexRefusalsAreSorted() async throws {
        for (error, refused) in [(CodexAccountServiceError.credentialUnavailable, true), (.liveLoginBusy, false)] {
            let home = try Home()
            defer { home.remove() }
            await home.codex.fail(with: error)
            let accounts = home.accounts()

            let result = await accounts.switchTo("cx-2", tool: .codex, mode: .plan, expectActive: "cx-1",
                                                 basis: Self.basis(accounts.generation))

            #expect((result == .refused) == refused)
        }
    }

    // MARK: Manual verbs (row 3, beside row 10)

    @Test("a manual switch keeps its own checks: switching off, an agent run on Codex, an account not enrolled")
    func manualSwitchChecks() async throws {
        let home = try Home()
        defer { home.remove() }
        await #expect(throws: AccountError.codexHeld) {
            try await home.accounts(mayWriteLive: { _ in false }).manualSwitch("cx-2", tool: .codex)
        }
        await #expect(throws: AccountError.accountNotEnrolled) {
            try await home.accounts().manualSwitch("ffffffff-0000-4000-8000-000000000009", tool: .claude)
        }
        try home.writeConfig(usageOnly: true)
        await #expect(throws: AccountError.switchingDisabled) {
            try await home.accounts().manualSwitch(Self.two, tool: .claude)
        }
        #expect(await home.switcher.targets.isEmpty)
        #expect(await home.codex.written.isEmpty)
    }

    @Test("switching denied, or config.json gone unreadable, while a manual switch runs stops it before the live write",
          arguments: [Tool.claude, .codex], [true, false])
    func denialStopsAManualSwitch(tool: Tool, readable: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        let during: @Sendable () -> Void = {
            do {
                if readable { return try home.writeConfig(usageOnly: true) }
                try Data("{".utf8).write(to: home.root.appending(path: "config.json"))
            } catch { Issue.record(error) }
        }
        await home.switcher.setDuring(during)
        await home.codex.setDuring(during)
        let accounts = home.accounts()

        let refusal = await #expect(throws: (any Error).self) {
            try await accounts.manualSwitch(tool == .claude ? Self.two : "cx-2", tool: tool)
        }

        #expect((refusal as? AccountError == .switchingDisabled) == readable)
        #expect(await home.switcher.written.isEmpty)
        #expect(await home.codex.written.isEmpty)
        #expect(accounts.generation == 0)
    }

    @Test("a manual switch is the person's: no automatic check, logged as manual, and it raises the generation")
    func manualSwitchSkipsAutomaticChecks() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(paidAllowed: false)
        let accounts = home.accounts()

        try await accounts.manualSwitch(Self.two, tool: .claude)

        #expect(await home.switcher.reasons == [.manual])
        #expect(accounts.generation == 1)
    }

    // MARK: Readings

    @Test("a Claude reading carries its windows, a rejected login and a limit note as a refusal")
    func claudeReading() async throws {
        let home = try Home()
        defer { home.remove() }
        let resets = Self.now.addingTimeInterval(3_600)
        try home.notes.append(ClaudeBlockNote(time: Self.now, accountUUID: Self.two, limitType: .fiveHour, resetsAt: resets,
                                              resetsAtSource: .transcript))
        let accounts = home.accounts()

        let poll = try #require(await accounts.poll(.claude))

        #expect(poll.active == Self.one)
        #expect(poll.readings.allSatisfy { $0.credits == nil })
        let first = try #require(poll.readings.first { $0.account == Self.one })
        #expect(first.login == .ok)
        #expect(first.at == Self.now)
        let second = try #require(poll.readings.first { $0.account == Self.two })
        #expect(second.login == .rejected)
        #expect(second.refusal == Refusal(source: .note, until: resets))
    }

    @Test("two profiles with one account id are one reading; a window not started is whole, ending a length from now")
    func readingShape() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(claude: [Self.one, Self.two, Self.one.uppercased()])

        let poll = try #require(await home.accounts().poll(.claude))

        #expect(poll.readings.map(\.account) == [Self.one, Self.two])
        let first = try #require(poll.readings.first)
        #expect(first.windows.map(\.name) == [Window.fiveHour, Window.week])
        #expect(first.windows.first?.ends == Self.now.addingTimeInterval(5 * 3_600))
    }

    @Test("a full limit with no end stops work for one length; a week in use with no end is left out")
    func limitsWithoutAnEnd() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ClaudeAccountUsage(
            accountUUID: Self.one, email: "a@example.com", isActive: true, freshness: .fresh,
            fiveHour: .init(utilization: 100, resetsAt: nil), weekly: .init(utilization: 30, resetsAt: nil), fable: nil,
            plan: "tier-5x")
        let reading = LiveAccounts.reading(usage, blocks: [], budget: nil, now: now)
        #expect(reading.plan == "tier-5x")
        #expect(reading.windows
            == [Window(name: Window.fiveHour, minutes: 300, used: 100, ends: now.addingTimeInterval(18_000))])
    }

    @Test("a Codex plan counts only as named with a fresh reading", arguments: [
        (UsageFreshness.fresh, "pro", "pro"), (.fresh, "unknown", nil), (.stale, "pro", nil),
    ] as [(UsageFreshness, String, String?)])
    func codexPlan(_ freshness: UsageFreshness, named: String, plan: String?) {
        let usage = CodexAccountUsage(accountID: "a", email: "a@example.com", isActive: true, freshness: freshness,
                                      shortWindow: nil, weekly: nil, plan: named)
        #expect(LiveAccounts.reading(usage, now: Self.now).plan == plan)
    }

    /// Whether the last read showed a five-hour limit, and the end it gave, in seconds from now.
    @Test("an answer that leaves out a limit still running has no plan room; one never reported, or over, is no limit",
          arguments: [(false, nil, true), (true, 3_600, false), (true, nil, false), (true, -60, true)]
              as [(Bool, TimeInterval?, Bool)])
    func planRoomNeedsEveryLimit(seen: Bool, ends: TimeInterval?, allowed: Bool) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let known = ClaudeAccountUsage(
            accountUUID: Self.one, email: "a@example.com", isActive: false, freshness: .fresh,
            fiveHour: seen ? .init(utilization: 100, resetsAt: ends.map(now.addingTimeInterval)) : nil,
            weekly: .init(utilization: 30, resetsAt: nil), fable: nil)
        let fresh = ClaudeUsageSnapshot(fiveHour: nil, weekly: .init(utilization: 30, resetsAt: nil), fable: nil,
                                        extraUsageEnabled: true)
        #expect(ClaudePlanRoom.allows(fresh, known: known, target: Self.one, blocks: [], at: now) == allowed)
    }

    @Test("a reading keeps only its own answer's spend; a missing one is don't know")
    func claudeSpend() {
        let own = PaidSpendReading(usedMinor: 1_234, limitMinor: nil, currency: "USD", decimals: 2, enabled: true,
                                   readAt: Self.now)
        let older = PaidSpendReading(usedMinor: 0, limitMinor: nil, currency: "USD", decimals: 2, enabled: false,
                                     readAt: Self.now.addingTimeInterval(-60))
        let fresh = LiveAccounts.reading(FakeClaude.usage(spend: own), blocks: [], budget: nil, now: Self.now)
        #expect(fresh.bills == true)
        #expect(fresh.paid == Paid(usd: 12.34))
        let carried = LiveAccounts.reading(FakeClaude.usage(spend: older), blocks: [], budget: nil, now: Self.now)
        #expect(carried.bills == nil)
        #expect(carried.paid == nil)
    }

    @Test("paid use is kept as charged, worth US$ at the budget's rate in the budget's currency, and never at a guessed one", arguments: [
        ("AUD", #""monthly_budget":500,"currency":"AUD","usd_per_currency":0.5,"#, 0.5), ("AUD", "", nil),
        ("USD", #""monthly_budget":500,"currency":"AUD","usd_per_currency":0.5,"#, 1), ("USD", "", 1),
        ("EUR", #""monthly_budget":500,"currency":"AUD","usd_per_currency":0.5,"#, nil),
    ])
    func claudeSpendInUSD(currency: String, budget: String, rate: Double?) async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(budget: budget)
        let spend = PaidSpendReading(usedMinor: 1_234, limitMinor: nil, currency: currency, decimals: 2, enabled: true,
                                     readAt: Self.now)
        let reading = try #require(await home.accounts(spend: spend).poll(.claude)?.readings.first)
        #expect(reading.paid == rate.map { Paid(12.34, currency: currency, usdPerUnit: $0) })
        #expect(reading.bills == true)
    }

    @Test("paid use that is off still says so with an amount that makes no sense, which counts as none")
    func claudeSpendOffAndInvalid() {
        let spend = PaidSpendReading(usedMinor: 1_234, limitMinor: nil, currency: "USD", decimals: -1, enabled: false,
                                     readAt: Self.now)
        let reading = LiveAccounts.reading(FakeClaude.usage(spend: spend), blocks: [], budget: nil, now: Self.now)
        #expect(reading.bills == false)
        #expect(reading.paid == nil)
    }

    @Test("the limit at Claude is read in the currency of the amount, and only while paid use is on or needs a top-up")
    func claudeLimit() {
        #expect(Self.paid(limit: 5_000).limit == 50)
        #expect(Self.paid(limit: nil).limit == nil)
        #expect(Self.paid(enabled: false, limit: 5_000).limit == nil)
        #expect(Self.paid(enabled: false, off: "org_level_disabled", limit: 5_000).limit == nil)
        #expect(Self.paid(enabled: false, off: "out_of_credits", limit: 5_000).limit == 50)
        // Reached with the credit gone too, a new month alone would not bring work back.
        #expect(Self.paid(enabled: false, off: "out_of_credits", used: 5_000, limit: 5_000).limit == nil)
        #expect(Self.paid(limit: 5_000, currency: "AUD").limit == nil)
    }

    @Test("empty prepaid credit needs a top-up, unless the month's limit is reached too, in any currency", arguments: ["USD", "AUD"])
    func claudeTopUp(currency: String) {
        func needsTopUp(used: Double, reason: String? = "out_of_credits") -> Bool {
            Self.paid(enabled: false, off: reason, used: used, limit: 5_000, currency: currency).needsTopUp
        }
        #expect(needsTopUp(used: 100) && !needsTopUp(used: 5_000))
        #expect(!needsTopUp(used: 100, reason: "org_level_disabled") && !needsTopUp(used: 100, reason: nil))
    }

    @Test("an account can be charged while paid use is on and under its limit at Claude; no word on it is don't know")
    func claudeBills() {
        #expect(Self.paid(used: 999, limit: 1_000).bills == true)
        #expect(Self.paid(used: 1_000, limit: 1_000).bills == false)
        #expect(Self.paid(used: 0, limit: 0).bills == false)
        #expect(Self.paid(enabled: false, used: 0, limit: 1_000).bills == false)
        #expect(LiveAccounts.reading(FakeClaude.usage(spend: nil), blocks: [], budget: nil, now: Self.now).bills == nil)
    }

    /// An hour-old weekly limit on account one, and one later thing that may have ended it. Asked where a pass decides,
    /// and again where a switch onto a plan that bills goes live.
    @Test("a limit note ends with a refill or a person's choice since, wherever it is asked about", arguments: [
        (Since.nothing, true), (.refill(60), false), (.refill(3_600), false), (.refill(3_601), true),
        (.chosen("manual", 60), false), (.chosen("command", 60), false), (.chosen("manual", 3_600), false),
        (.chosen("manual", 3_601), true), (.chosen("automatic", 60), true), (.other, true), (.failed, true),
        (.chosenThenLeft, false),
    ])
    func noteEnds(since: Since, stands: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        try home.notes.append(ClaudeBlockNote(time: Self.now - 3_600, accountUUID: Self.one, limitType: .sevenDay,
                                              resetsAt: Self.now + 86_400, resetsAtSource: .transcript))
        // As text: an older Burn wrote "command", which this one no longer can.
        var log = ""
        func switched(_ account: String, _ reason: String, _ ago: Double, _ outcome: String = "switched") {
            log += #"{"host":"test","outcome":"\#(outcome)","reason":"\#(reason)","time":"\#((Self.now - ago).ISO8601Format())","to_account_uuid":"\#(account)","to_email":"a@example.com"}"# + "\n"
        }
        switch since {
        case .nothing: break
        case .refill(let ago):
            var refill = ResetJournal.Entry(requestID: "invented", started: Self.now - ago, lastAttempt: Self.now - ago,
                                            state: "complete")
            refill.completed = Self.now - ago
            try JSONEncoder().encode(["claude:\(Self.one):1900086400:1": refill]).write(to: home.journal)
        case .chosen(let reason, let ago): switched(Self.one.uppercased(), reason, ago)
        case .other: switched(Self.two, "manual", 60)
        case .failed: switched(Self.one, "manual", 60, "target_check_failed")
        case .chosenThenLeft:
            switched(Self.one, "manual", 120)
            switched(Self.two, "automatic", 60)
        }
        try Data(log.utf8).write(to: home.switchLog.path)
        await home.switcher.answer(Self.answer(billing: true, used: 40))
        // Claude's own figure can stop just short of full while it turns work away.
        let accounts = home.accounts(used: 97)

        let reading = try #require(await accounts.poll(.claude)?.readings.first { $0.account == Self.one })
        #expect((reading.refusal != nil) == stands)
        _ = await accounts.switchTo(Self.one, tool: .claude, mode: .plan, expectActive: nil, basis: Self.basis(accounts.generation))
        #expect(await home.switcher.written.isEmpty == stands)
    }

    /// A refill Burn didn't order: another computer's credit, one used at Claude, or a gift.
    @Test("a limit note ends for good once Claude shows that limit well short of full", arguments: [
        (ClaudeLimitType.sevenDay, ClaudeBlockSource.transcript, 5.0, 60.0, true), (.sevenDay, .transcript, 95, 60, false),
        (.fiveHour, .transcript, 95, 60, true), (.sevenDayOpus, .transcript, 5, 60, false),
        (.unknown, .transcript, 5, 60, false),
        // The limit is a guess: Claude's message couldn't be read.
        (.fiveHour, .default, 5, 60, false), (.fiveHour, .cache, 5, 60, false),
    ])
    func noteEndsOnRoom(limit: ClaudeLimitType, source: ClaudeBlockSource, used: Double, ago: Double,
                        ends: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        try home.notes.append(ClaudeBlockNote(time: Self.now - ago, accountUUID: Self.one.uppercased(), limitType: limit,
                                              resetsAt: Self.now + 86_400, resetsAtSource: source))
        let accounts = home.accounts(used: used)
        func refuses() async throws -> Bool {
            try #require(await accounts.poll(.claude)?.readings.first { $0.account == Self.one }).refusal != nil
        }

        #expect(try await refuses() != ends)
        home.week.withLock { $0 = 95 }
        home.time.withLock { $0 += 300 }
        #expect(try await refuses() != ends)
    }

    @Test("room doesn't end a limit note written since it was asked for, whatever the clock says", arguments: [true, false])
    func noteAfterRoom(duringTheRead: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        // Dated before the read: the clock was put back between the two.
        let note = ClaudeBlockNote(time: Self.now - 60, accountUUID: Self.one, limitType: .sevenDay,
                                   resetsAt: Self.now + 86_400, resetsAtSource: .transcript)
        let accounts = home.accounts(used: 5)
        if duringTheRead { home.duringRead.withLock { [notes = home.notes] in $0 = { try? notes.append(note) } } }
        let first = try #require(await accounts.poll(.claude)?.readings.first { $0.account == Self.one })
        #expect((first.refusal != nil) == duringTheRead)
        home.duringRead.withLock { $0 = nil }
        if !duringTheRead { try home.notes.append(note) }
        home.week.withLock { $0 = 95 }

        let reading = try #require(await accounts.poll(.claude)?.readings.first { $0.account == Self.one })
        #expect(reading.refusal != nil)
    }

    @Test("a Codex reading that isn't fresh counts from when it was taken, and never from later than now", arguments: [
        (UsageFreshness.fresh, nil as Double?, 0.0 as Double?), (.stale, -300, -300), (.stale, 0, nil), (.stale, 600, nil),
        (.stale, nil, nil),
    ])
    func readingTime(freshness: UsageFreshness, read: Double?, at: Double?) {
        let week = UsageWindow(utilization: 40, resetsAt: Self.now + 3_600)
        var codex = CodexAccountUsage(accountID: "cx-1", email: "one@example.com", isActive: true, freshness: freshness,
                                      shortWindow: nil, weekly: week, plan: "plus")
        codex.readAt = read.map { Self.now + $0 }
        #expect(LiveAccounts.reading(codex, now: Self.now).at == at.map { Self.now + $0 } ?? .distantPast)
    }

    enum Since { case nothing, refill(Double), chosen(String, Double), other, failed, chosenThenLeft }

    // MARK: The last checks

    @Test("the last check before a Claude login goes live", arguments: [
        // mode, payer, mayPay, billingOff, planAllows, creditOpen, live
        (Mode.plan, false, false, false, true, true, true), (.plan, false, true, false, false, false, false),
        (.plan, true, true, false, false, false, false), (.plan, true, false, false, true, false, true),
        (.plan, true, true, false, true, true, true), (.plan, true, true, false, false, true, false),
        (.plan, true, false, false, false, false, false),
        (.lastPoints, false, false, true, false, true, true), (.lastPoints, false, true, false, true, false, false),
        (.lastPoints, true, true, false, false, true, false), (.lastPoints, true, true, false, true, true, true),
        (.lastPoints, true, false, false, true, false, false),
        (.paid, true, true, false, false, false, true), (.paid, false, true, true, true, false, false),
        (.paid, true, false, true, true, false, false), (.paid, true, true, true, true, true, false),
        (.paid, true, true, true, false, false, false),
    ])
    func mayGoLive(row: (Mode, Bool, Bool, Bool, Bool, Bool, Bool)) {
        #expect(LiveAccounts.mayGoLive(row.0, payer: row.1, mayPay: row.2, billingOff: row.3, planAllows: row.4,
                                       creditOpen: row.5) == row.6)
    }

    @Test("a plan move onto a billing account at its limit never goes live, even with paid use allowed")
    func planOntoBillingFullAccount() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(payer: Self.one)
        await home.switcher.answer(Self.answer(billing: true, used: 100))
        let accounts = home.accounts()
        _ = await accounts.poll(.claude)

        _ = await accounts.switchTo(Self.two, tool: .claude, mode: .plan, expectActive: Self.one,
                                    basis: Self.basis(accounts.generation))

        #expect(await home.switcher.written.isEmpty)
    }

    @Test("the payer goes live on its own plan room, paid use on or off, and when full only if it can't be charged",
          arguments: [false, true])
    func payerOnItsPlan(paidAllowed: Bool) async throws {
        for (answer, writes) in [(Self.answer(billing: true, used: 40), true),
                                 (Self.answer(billing: true, used: 100), false),
                                 (Self.answer(billing: true, used: 40, fiveHour: nil), true),
                                 (Self.answer(billing: true, used: 40, fiveHour: 100), false),
                                 (Self.answer(billing: true, used: 100, spent: 1_000, limit: 1_000), true),
                                 (Self.answer(billing: false, used: 100), true), (nil, false)] {
            #expect(try await Self.goesLive(.plan, on: answer, paidAllowed: paidAllowed) == writes, "\(String(describing: answer))")
        }
    }

    @Test("an account whose answer says nothing of billing needs its plan room, as one that can be charged")
    func unknownBilling() async throws {
        for (used, writes) in [(40.0, true), (100, false)] {
            let answer = ClaudeUsageSnapshot(
                fiveHour: nil, weekly: UsageWindow(utilization: used, resetsAt: Self.now.addingTimeInterval(3_600)), fable: nil)
            #expect(try await Self.goesLive(.plan, on: answer) == writes, "\(used)")
        }
    }

    @Test("paid use never goes live on a payer that can't be charged: paid use off, or its limit at Claude reached")
    func paidOntoPayer() async throws {
        for (answer, writes) in [(Self.answer(billing: true, used: 100), true),
                                 (Self.answer(billing: true, used: 100, spent: 999, limit: 1_000), true),
                                 (Self.answer(billing: true, used: 100, spent: 1_000, limit: 1_000), false),
                                 (Self.answer(billing: false, used: 100), false),
                                 (Self.answer(billing: false, used: 100, amount: false), false), (nil, true)] {
            #expect(try await Self.goesLive(.paid, on: answer) == writes, "\(String(describing: answer))")
        }
    }

    @Test("a full plan at its limit at Claude can't be charged, so a plan move onto it is an ordinary one")
    func planOntoAccountAtItsLimit() async throws {
        #expect(try await Self.goesLive(.plan, on: Self.answer(billing: true, used: 100, spent: 1_000, limit: 1_000), payer: Self.one))
    }

    @Test("last points go to a billing non-payer never; with billing off in either form, yes")
    func lastPointsBillingForms() async throws {
        for (answer, writes) in [(Self.answer(billing: true, used: 40), false),
                                 (Self.answer(billing: false, used: 40), true),
                                 (Self.answer(billing: false, used: 40, amount: false), true),
                                 (Self.answer(billing: true, used: 40, spent: 1_000, limit: 1_000), true)] {
            #expect(try await Self.goesLive(.lastPoints, on: answer, payer: Self.one) == writes, "\(answer)")
        }
    }

    @Test("a Claude account spelled in capitals is read under the same ID")
    func oneSpelling() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(claude: [Self.one.uppercased(), Self.two])
        try home.openAttempt(account: Self.one.uppercased())

        let poll = try #require(await home.accounts().poll(.claude))

        #expect(poll.readings.map(\.account) == [Self.one, Self.two])
        #expect(poll.active == Self.one && poll.settling == [Self.one])
    }

    @Test("a config.json that can't be read is no poll, not one without accounts")
    func unreadableConfig() async throws {
        let home = try Home()
        defer { home.remove() }
        try Data("{".utf8).write(to: home.root.appending(path: "config.json"))
        let accounts = home.accounts()

        #expect(await accounts.poll(.claude) == nil)
        #expect(await accounts.poll(.codex) == nil)
        #expect(accounts.generation == 0)
    }

    @Test("a Codex account only a sign-in brings back is not in use and turns work away, whatever its old reading says",
          arguments: [CodexUsageIssue.signedOut, .identityMismatch])
    func codexNeedsSignIn(issue: CodexUsageIssue) async throws {
        let home = try Home()
        defer { home.remove() }
        await home.codex.set(issue, for: "cx-1")

        let poll = try #require(await home.accounts().poll(.codex))

        #expect(poll.active == nil)
        #expect(poll.readings.map(\.login) == [.rejected, .ok])
    }

    @Test("a Codex login Burn never saved is told whichever accounts were read, or with none in use", arguments: [true, false])
    func codexLoginUnknown(unknown: Bool) async throws {
        let home = try Home()
        defer { home.remove() }
        home.codex.setLoginUnknown(unknown)
        try home.store.editDocument { document in
            var codex = document["codex"] as? [String: Any] ?? [:]
            codex["active_account_id"] = nil
            document["codex"] = codex
        }

        let poll = try #require(await home.accounts().poll(.codex))

        #expect(poll.active == nil)
        #expect(poll.isLoginUnknown == unknown)
    }

    @Test("a standby Codex account with no saved login turns work away; one whose check was skipped or failed does not",
          arguments: [(CodexUsageIssue.credentialUnavailable, nil as CodexCheckSkip?, Login.rejected),
                      (.credentialUnavailable, .sharedLogin, .ok), (.timedOut, nil, .ok)])
    func standbyCodexLogin(issue: CodexUsageIssue, skipped: CodexCheckSkip?, login: Login) async throws {
        let home = try Home()
        defer { home.remove() }
        await home.codex.set(issue, skipped: skipped, for: "cx-2")

        let poll = try #require(await home.accounts().poll(.codex))

        #expect(poll.active == "cx-1")
        #expect(poll.readings.map(\.login) == [.ok, login])
    }

    @Test("a standby Claude account whose saved login is gone or broken turns work away; the live one is read again",
          arguments: [(UsageFreshness.malformed, false, Login.rejected), (.malformed, true, .ok), (.rejected, true, .rejected),
                      (.stale, false, .ok), (.unavailable, false, .ok)])
    func claudeLogin(freshness: UsageFreshness, active: Bool, login: Login) {
        let usage = ClaudeAccountUsage(accountUUID: Self.one, email: "one@example.com", isActive: active,
                                       freshness: freshness, fiveHour: nil,
                                       weekly: UsageWindow(utilization: 10, resetsAt: Self.now + 3_600), fable: nil)

        #expect(LiveAccounts.reading(usage, blocks: [], budget: nil, now: Self.now).login == login)
    }

    @Test("a Codex short limit of another length is its own window, with its own minutes")
    func shortCodexWindow() async throws {
        let home = try Home()
        defer { home.remove() }
        await home.codex.setShort(minutes: 15, used: 100)

        let reading = try #require(await home.accounts().poll(.codex)?.readings.first)

        let short = try #require(reading.windows.first)
        #expect(short.name == "short" && short.minutes == 15 && short.used == 100)
    }

    /// The target's answer the switch reads: billing on or off, with an amount or as the bare flag.
    static func answer(billing: Bool, used: Double, fiveHour: Double? = 0, amount: Bool = true, spent: Double = 0,
                       limit: Double? = nil) -> ClaudeUsageSnapshot {
        let ends = now.addingTimeInterval(3_600)
        let extra = ClaudeExtraUsage(enabled: billing, usedMinor: spent, limitMinor: limit, currency: "USD", decimals: 2)
        return ClaudeUsageSnapshot(fiveHour: fiveHour.map { UsageWindow(utilization: $0, resetsAt: ends) },
                                   weekly: UsageWindow(utilization: used, resetsAt: ends), fable: nil,
                                   extraUsage: amount ? extra : nil, extraUsageEnabled: amount ? nil : billing)
    }

    /// Whether a switch from account one to account two goes live when the target answers this.
    static func goesLive(_ mode: Mode, on answer: ClaudeUsageSnapshot?, payer: String = two,
                         paidAllowed: Bool = true) async throws -> Bool {
        let home = try Home()
        defer { home.remove() }
        try home.writeConfig(payer: payer, paidAllowed: paidAllowed)
        if let answer { await home.switcher.answer(answer) }
        let accounts = home.accounts()
        _ = await accounts.switchTo(two, tool: .claude, mode: mode, expectActive: one, basis: basis(accounts.generation))
        let written = await home.switcher.written
        #expect(written.isEmpty || written == [two])
        return !written.isEmpty
    }

    /// Account one's reading with this much paid use on its answer.
    static func paid(enabled: Bool = true, off reason: String? = nil, used: Double = 100, limit: Double?,
                     currency: String = "USD") -> Reading {
        let spend = PaidSpendReading(usedMinor: used, limitMinor: limit, currency: currency, decimals: 2, enabled: enabled, readAt: now)
        return LiveAccounts.reading(FakeClaude.usage(spend: spend, paidUsageOffReason: reason), blocks: [], budget: nil, now: now)
    }
}

// MARK: Doubles

/// A scratch folder with config.json, the reset journal, block notes and the switch marker.
private final class Home: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let switcher = FakeClaudeSwitcher()
    let codex = FakeCodex()
    let time = OSAllocatedUnfairLock(initialState: LiveAccountsTests.now)
    /// Percent of account one's Claude week used.
    let week = OSAllocatedUnfairLock(initialState: 40.0)
    /// Runs while Claude is being asked.
    let duringRead = OSAllocatedUnfairLock(initialState: (@Sendable () -> Void)?.none)
    var store: ConfigurationStore { ConfigurationStore(path: root.appending(path: "config.json")) }
    var marker: URL { root.appending(path: "switch-marker") }
    var journal: URL { root.appending(path: ResetJournal.file) }
    var notes: ClaudeBlockNotesFile { ClaudeBlockNotesFile(path: root.appending(path: "blocks.jsonl")) }
    var switchLog: ClaudeSwitchLog { ClaudeSwitchLog(path: root.appending(path: "switches.jsonl")) }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeConfig()
    }

    func writeConfig(claude: [String] = [LiveAccountsTests.one, LiveAccountsTests.two],
                     payer: String = LiveAccountsTests.two, paidAllowed: Bool = true, usageOnly: Bool = false,
                     threshold: Double = 98, budget: String = "") throws {
        let profiles = claude.enumerated().map { index, id in
            #"{"account_uuid":"\#(id)","email":"claude\#(index)@example.com"}"#
        }.joined(separator: ",")
        try Data(#"""
        {"claude_profiles":[\#(profiles)],"claude_paid_fallback_account_uuid":"\#(payer)",\#(budget)"paid_usage_allowed":\#(paidAllowed),"usage_only":\#(usageOnly),
         "automatic_resets":true,"track_reset_credits":true,"threshold":\#(threshold),
         "codex":{"active_account_id":"cx-1","profiles":[{"account_id":"cx-1","email":"c1@example.com","plan":"plus"},
         {"account_id":"cx-2","email":"c2@example.com","plan":"plus"}]}}
        """#.utf8).write(to: root.appending(path: "config.json"))
    }

    func openAttempt(account: String) throws {
        let entry = ResetJournal.Entry(requestID: "invented", started: LiveAccountsTests.now,
                                                lastAttempt: LiveAccountsTests.now,
                                                state: "pending")
        try JSONEncoder().encode(["claude:\(account):1900086400:1": entry]).write(to: journal)
    }

    func accounts(spend: PaidSpendReading? = nil, used: Double = 40,
                  mayWriteLive: @escaping @Sendable (Tool) -> Bool = { _ in true }) -> LiveAccounts {
        week.withLock { $0 = used }
        let codex = codex, clock: @Sendable () -> Date = { [time] in time.withLock { $0 } }
        // No credit is spent here: `CreditTests` does that.
        let credits = CreditSender(directory: root, claudeLogin: { _ in throw URLError(.unsupportedURL) },
                                   claudeReset: { _, _, _, _ in .ineligible }, codex: { _, _, _ in .noCredit },
                                   clock: clock)
        return LiveAccounts(store: store, claude: FakeClaude(spend: spend, used: week, during: duringRead), claudeSwitcher: switcher, codex: codex, blockNotes: notes,
                            switchLog: switchLog, unfinishedMarker: marker, credits: credits,
                            mayWriteLive: mayWriteLive, clock: clock)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct FakeClaude: ClaudeAccountServicing {
    /// What account one is said to have paid.
    var spend: PaidSpendReading?
    let used: OSAllocatedUnfairLock<Double>
    let during: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    static func usage(spend: PaidSpendReading?, paidUsageOffReason: String? = nil) -> ClaudeAccountUsage {
        ClaudeAccountUsage(accountUUID: LiveAccountsTests.one, email: "claude0@example.com", isActive: true,
                           freshness: .fresh, fiveHour: nil, weekly: nil, fable: nil, spend: spend,
                           spendAmountMissing: false, paidUsageOff: false, paidUsageOffReason: paidUsageOffReason)
    }

    func accounts(configuration: BurnConfiguration, now: Date) async -> [ClaudeAccountUsage] {
        during.withLock { $0 }?()
        let week = UsageWindow(utilization: used.withLock { $0 }, resetsAt: now.addingTimeInterval(86_400))
        // Account one is in use and fresh, its five hours not started; every other login is rejected.
        return configuration.claudeProfiles.map { profile in
            let one = profile.accountUUID.caseInsensitiveCompare(LiveAccountsTests.one) == .orderedSame
            return ClaudeAccountUsage(accountUUID: profile.accountUUID, email: profile.email, isActive: one,
                                      freshness: one ? .fresh : .rejected,
                                      fiveHour: one ? UsageWindow(utilization: 0, resetsAt: nil) : nil, weekly: week,
                                      fable: nil, spend: one ? spend : nil)
        }
    }
}

/// Runs `during` as the target's network check would, then asks the activation check last with the target's answer,
/// as the real service does.
actor FakeClaudeSwitcher: ClaudeSwitching {
    private(set) var targets: [String] = []
    private(set) var reasons: [ClaudeSwitchReason] = []
    private(set) var written: [String] = []
    private(set) var recoveries = 0
    private var during: (@Sendable () -> Void)?
    private var live: String?
    private var error: ClaudeSwitchError?
    private var fresh: ClaudeUsageSnapshot?

    func setDuring(_ body: @escaping @Sendable () -> Void) { during = body }
    func setLive(_ account: String) { live = account }
    func fail(with error: ClaudeSwitchError) { self.error = error }
    func answer(_ snapshot: ClaudeUsageSnapshot) { fresh = snapshot }

    func switchAccount(to target: ClaudeProfile, enrolledProfiles: [ClaudeProfile], reason: ClaudeSwitchReason, now: Date,
                       activationCheck: (@Sendable (ClaudeUsageSnapshot?) -> Bool)?,
                       expectedActive: String?) async throws -> ClaudeSwitchResult {
        targets.append(target.accountUUID)
        reasons.append(reason)
        if let error { throw error }
        if let expectedActive, let live, live != expectedActive { throw ClaudeSwitchError.liveIdentityUnverified }
        during?()
        if let activationCheck, !activationCheck(fresh) { throw ClaudeSwitchError.targetCheckFailed }
        written.append(target.accountUUID)
        return .switched
    }

    func recover(enrolledProfiles: [ClaudeProfile]) async throws { recoveries += 1 }
    func tellSessionsIfPending() async {}
}

private actor FakeCodex: CodexAccountServicing {
    private(set) var decidedActive: [String?] = []
    private(set) var written: [String] = []
    private var during: (@Sendable () -> Void)?
    private var error: CodexAccountServiceError?
    private var issues: [String: (issue: CodexUsageIssue, skipped: CodexCheckSkip?)] = [:]
    private var short: (minutes: Int, used: Double)?

    private let loginUnknown = OSAllocatedUnfairLock(initialState: false)

    nonisolated func setLoginUnknown(_ unknown: Bool) { loginUnknown.withLock { $0 = unknown } }
    nonisolated func isLoginUnknown(among profiles: [CodexProfile]) -> Bool { loginUnknown.withLock { $0 } }
    func setDuring(_ body: @escaping @Sendable () -> Void) { during = body }
    func fail(with error: CodexAccountServiceError) { self.error = error }
    func set(_ issue: CodexUsageIssue, skipped: CodexCheckSkip? = nil, for account: String) { issues[account] = (issue, skipped) }
    func setShort(minutes: Int, used: Double) { short = (minutes, used) }

    func accounts(configuration: BurnConfiguration, now: Date) async -> [CodexAccountUsage] {
        configuration.codexProfiles.map { profile in
            var usage = CodexAccountUsage(accountID: profile.accountID, email: profile.email,
                                          isActive: profile.accountID == configuration.activeCodexAccountID,
                                          freshness: .fresh,
                                          shortWindow: short.map { UsageWindow(utilization: $0.used, resetsAt: now) },
                                          weekly: UsageWindow(utilization: 50, resetsAt: now.addingTimeInterval(3_600)),
                                          availableResetCredits: 0, resetCreditExpiries: [],
                                          issue: issues[profile.accountID]?.issue)
            usage.checkSkipped = issues[profile.accountID]?.skipped
            usage.shortMinutes = short?.minutes
            return usage
        }
    }

    func switchCodex(to target: CodexProfile, configuration: BurnConfiguration,
                     beforeLiveWrite: (@Sendable () -> Bool)?) async throws {
        decidedActive.append(configuration.activeCodexAccountID)
        if let error { throw error }
        during?()
        if let beforeLiveWrite, !beforeLiveWrite() { throw CodexAccountServiceError.switchingDenied }
        written.append(target.accountID)
    }
}
