import BurnCore
import Foundation
import os
import Testing
@testable import BurnAccounts

@Suite("Credits: one credit, one attempt, one request ID")
struct CreditTests {
    static let one = LiveAccountsTests.one, two = LiveAccountsTests.two
    static let now = LiveAccountsTests.now, day = 86_400.0
    static let providers = [Tool.claude, .codex]
    static func account(_ tool: Tool) -> String { tool == .claude ? one : "cx-1" }

    // MARK: Orders

    @Test("a fact names its account, its credit and which use it is; a list with no expiries proves nothing")
    func facts() async throws {
        let world = try World(), epoch = Int(Self.now.timeIntervalSince1970 + Self.day)
        defer { world.remove() }
        world.set {
            $0[Self.one].credits = [.init(left: 2), .init(id: "g-2", needsFull: true)]
            $0["cx-1"].credits = [.init(id: "cr-1"), .init(id: "cr-2")]
        }
        let accounts = world.live()

        let claude = try #require(await world.reading(accounts, Self.one)?.credits)
        #expect(claude.map(\.id) == ["\(Self.one)/g-1#1", "\(Self.one)/g-1#2", "\(Self.one)/g-2#1"])
        #expect(claude.map(\.usable) == [true, true, false] && claude.map(\.needsFull) == [false, false, true])
        #expect(await world.reading(accounts, "cx-1")?.credits?.map(\.id) == ["cx-1/\(epoch)#1", "cx-1/\(epoch)#2"])
        #expect(await world.reading(accounts, "cx-2")?.credits == [])
        world.set { $0[Self.two].credits = [.init(expires: 2 * Self.day, left: 100_000_000), .init(id: "g-2")] }
        let many = try #require(await world.reading(accounts, Self.two)?.credits)
        #expect(many.count == 50 && many.first?.grant == "g-2", "a count no one could use up is cut short, soonest kept")
        world.set {
            $0[Self.two].credits = [.init(left: .max), .init(id: "g-2", expires: 2 * Self.day, left: .max)]
            $0[Self.two].credits[0].usable = false
        }
        let mixed = try #require(await world.reading(accounts, Self.two)?.credits)
        #expect(mixed.filter(\.usable).map(\.grant) == Array(repeating: "g-2", count: 50), "never crowded out")

        world.set { $0[Self.one].listed = false; $0["cx-1"].listed = false }
        #expect(await world.reading(accounts, Self.one)?.credits == nil)
        #expect(await world.reading(accounts, "cx-1")?.credits == nil)
    }

    @Test("the credit ordered goes, and the next one once a list shows the first gone", arguments: providers)
    func ordersInTurn(tool: Tool) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set { $0[account].credits = [.init(), .init(id: "g-2", expires: 2 * Self.day)] }
        world.set { $0[account].shown = $0[account].credits }
        let accounts = world.live()

        #expect(await world.order(accounts, account, use: 1) == .done)
        world.advance(60)
        _ = await world.settle(accounts, tool)
        if case .refused = await world.order(accounts, account, use: 0) {} else { Issue.record("the list lags") }
        world.set { $0[account].shown = nil }
        #expect(await world.order(accounts, account, use: 0) == .done)
        #expect(world.sent.map(\.credit) == ["g-2", "g-1"])
    }

    /// The order rests on the poll just taken. Only Codex reads again in the session that sends.
    @Test("a change after the decision, in the poll it is ordered on or right before the request, sends nothing")
    func changesBeforeSending() async throws {
        typealias Change = @Sendable (World, LiveAccounts, String) -> Void
        let answers: [(String, [Tool], Change)] = [
            ("the week refilled", Self.providers, { world, _, id in world.set { $0[id].used = 0 } }),
            ("the week rolled", Self.providers, { world, _, id in world.set { $0[id].ends += 7 * Self.day } }),
            ("another credit in its place", Self.providers, { world, _, id in world.set { $0[id].credits[0].expires += 3_600 } }),
            ("the credit withdrawn", Self.providers, { world, _, id in world.set { $0[id].credits = [] } }),
            ("the credits left out", [.claude], { world, _, id in world.set { $0[id].listed = false } }),
        ]
        let others: [(String, [Tool], Change)] = [
            ("the credit expired", Self.providers, { world, _, _ in world.set { $0.now += Self.day + 1 } }),
            ("the week ends in 55 seconds", Self.providers, { world, _, id in
                world.set { $0.now = $0[id].ends - 55; $0[id].credits[0].expires = $0.now + 600 }
            }),
            ("the hold", Self.providers, { world, _, _ in world.set { $0.allowed = false } }),
            ("a sign-in", Self.providers, { _, accounts, _ in accounts.signInSaved() }),
            ("a Codex sign-in outside Burn", [.codex], { world, _, _ in world.set { $0.loginUnknown = true } }),
            ("a stop", Self.providers, { _, accounts, _ in accounts.stop() }),
            ("resets turned off", Self.providers, { world, _, _ in world.configure(resets: false) }),
            ("watch-only", Self.providers, { world, _, _ in world.configure(usageOnly: true) }),
            ("a new switch point", Self.providers, { world, _, _ in world.configure(threshold: 99) }),
            ("a switch left unfinished inside the last hold check", [.claude], { world, _, _ in
                world.set { $0.onHold = { FileManager.default.createFile(atPath: world.marker.path, contents: nil) } }
            }),
        ]
        for (index, (name, tools, change)) in (answers + others).enumerated() {
            for tool in tools {
                for early in [true, false] where early || tool == .codex || index >= answers.count {
                    let world = try World(), account = Self.account(tool)
                    defer { world.remove() }
                    world.set { $0[account].used = 100; $0[account].credits = [.init()] }
                    let accounts = world.live()

                    let result = await world.order(accounts, account) {
                        if early { change(world, accounts, account) }
                        else { world.set { $0.onSession = { change(world, accounts, account) } } }
                    }

                    let row = "\(name), \(tool), early: \(early)"
                    // .refused would let the same pass go on to paid use while the plan has just refilled.
                    if case .notNow = result {} else { Issue.record("\(row): \(result)") }
                    #expect(world.sent.isEmpty && world.journal.isEmpty, "\(row)")
                }
            }
        }
    }

    /// The time passes while the request is prepared, or inside the very last check.
    @Test("a Claude request never rests on a reading more than ten minutes old, or on one ahead of the clock",
          arguments: [(600.0, true), (601, false), (-1, false)], [false, true])
    func readingGoneOld(row: (wait: Double, goes: Bool), last: Bool) async throws {
        for byHand in [false, true] {
            let world = try World()
            defer { world.remove() }
            world.set { $0[Self.one].credits = [.init()] }
            let wait: @Sendable () -> Void = { world.advance(row.wait) }
            world.set { $0.onSession = last ? { world.set { $0.onHold = wait } } : wait }

            let done = byHand ? await world.live().manualReset(Self.one, tool: .claude) == .done
                : await world.order(world.live(), Self.one) == .done

            #expect(done == row.goes && world.sent.count == (row.goes ? 1 : 0), "by hand: \(byHand)")
        }
    }

    @Test("a grant ID that moved to another account is another credit")
    func grantOnAnotherAccount() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.two].credits = [.init()] }

        _ = await world.order(world.live(), Self.two) {
            world.set { $0[Self.one].credits = $0[Self.two].credits; $0[Self.two].credits = [] }
        }

        #expect(world.sent.isEmpty)
    }

    @Test("nothing to reset holds the account ten minutes, or one for a credit about to expire, never past it",
          arguments: providers, [(86_400.0, 645.0), (240, 105), (80, 80)])
    func refusedHolds(tool: Tool, row: (expires: Double, until: Double)) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set {
            $0[account].credits = [.init(expires: row.expires)]
            $0.refuse = true
            $0.onSession = { world.advance(45) }
        }
        let accounts = world.live()
        let until = Self.now + row.until

        #expect(await world.order(accounts, account) == .refused)
        #expect(world.journal.values.map(\.holdUntil) == [until])
        world.set { $0.refuse = false; $0.now = until - 1 }
        #expect(await world.order(accounts, account) == .refused)
        #expect(world.journal.values.map(\.holdUntil) == [until])
        #expect(world.sent.count == 1)
    }

    @Test("two orders at once make one request")
    func oneRequestAtOnce() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0["cx-1"].credits = [.init()]; $0.pause = true }

        async let first = world.order(world.live(), "cx-1")
        async let second = world.live().manualReset("cx-1", tool: .codex)

        #expect(await [first == .done, second == .done].filter(\.self).count == 1)
        #expect(world.sent.count == 1)
    }

    @Test("an order cancelled after its request leaves the attempt open")
    func cancelledOrder() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0["cx-1"].credits = [.init()]; $0.pause = true }

        let task = Task { await world.order(world.live(), "cx-1") }
        while world.sent.isEmpty { await Task.yield() }
        task.cancel()

        #expect(await task.value == .unsure)
        #expect(world.journal.values.map(\.requestID) == world.sent.map(\.id) && world.isOpen("cx-1"))
    }

    // MARK: Lost answers

    @Test("a lost request goes again only when ordered again, under its own ID and no sooner than a minute later",
          arguments: providers)
    func lostRequestRetries(tool: Tool) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set {
            $0[account].credits = tool == .claude ? [.init(left: 2)] : [.init(id: "cr-1"), .init(id: "cr-2")]
            $0.lose = .request
            $0.onSession = { world.advance(45) }
        }
        #expect(await world.order(world.live(), account, use: 1) == .unsure)
        #expect(world.isOpen(account))
        #expect(world.journal.values.map(\.started) == [Self.now + 45])

        let restarted = world.live()
        world.set { $0.now = Self.now + 104 }
        #expect(await world.order(restarted, account, use: 1) == .notNow(CreditAnswer.Reason.settling.rawValue))
        world.set { $0.now = Self.now + 105 }
        #expect(await world.settle(restarted, tool).isEmpty && world.sent.count == 1)
        #expect(await world.order(restarted, account, use: 1) == .done)
        #expect(world.sent.count == 2 && Set(world.sent.map(\.id)).count == 1 && !world.isOpen(account))
        #expect(world.journal.values.map(\.started) == [Self.now + 45], "the same week's order")
    }

    @Test("settling never asks again, whatever changed since", arguments: providers,
          ["nothing", "a sign-in", "another account enrolled", "a switch point", "a restart"])
    func settlingSendsNothing(tool: Tool, change: String) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set { $0[account].used = 100; $0[account].credits = [.init()]; $0.lose = .request }
        var accounts = world.live()
        #expect(await world.order(accounts, account) == .unsure)

        switch change {
        case "a sign-in": accounts.signInSaved()
        case "another account enrolled": world.configure(codex: "cx-3")
        case "a switch point": world.configure(threshold: 99)
        case "a restart": accounts = world.live()
        default: break
        }
        for _ in 0..<12 {
            world.advance(61)
            #expect(await world.settle(accounts, tool).isEmpty)
        }
        #expect(world.sent.count == 1 && !world.isOpen(account))
    }

    @Test("an order for a credit asked for before waits like any other: a refilled week, a hold, an unfinished switch",
          arguments: providers, ["refill", "hold", "marker"])
    func orderedAgainWaits(tool: Tool, change: String) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set { $0[account].used = 100; $0[account].credits = [.init()]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, account) == .unsure)

        world.advance(61)
        _ = await world.order(accounts, account) {
            switch change {
            case "refill": world.set { $0[account].used = 5 }
            case "hold": world.set { $0.onSession = { world.set { $0.allowed = false } } }
            default: FileManager.default.createFile(atPath: world.marker.path, contents: nil)
            }
        }

        // Codex has no unfinished switches.
        #expect(world.sent.count == (change == "marker" && tool == .codex ? 2 : 1))
        #expect(Set(world.sent.map(\.id)).count == 1)
    }

    @Test("a complete list without the credit proves the use with resets off, and nothing more is sent",
          arguments: providers)
    func listProvesUse(tool: Tool) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set { $0[account].credits = [.init()]; $0.lose = .answer }
        let accounts = world.live()
        #expect(await world.order(accounts, account) == .unsure)

        world.configure(resets: false)
        world.advance(61)
        #expect(await world.settle(accounts, tool).map(\.account) == [account])
        #expect(await world.settle(accounts, tool).isEmpty, "reported once")
        #expect(world.sent.count == 1 && !world.isOpen(account))
    }

    @Test("a paused grant leaves the list unused: nothing is reported")
    func pausedGrant() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].credits = [.init()]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == .unsure)

        world.set { $0[Self.one].shown = [] }
        world.advance(61)
        #expect(await world.settle(accounts, .claude).isEmpty)

        #expect(world.journal.values.allSatisfy { $0.state != "complete" })
    }

    @Test("a grant still listed is unused, though its expiry went missing, until its week shows a refill")
    func grantStillListed() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].credits = [.init()]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == .unsure)

        world.set { $0.dated = false }
        world.advance(61)
        #expect(await world.settle(accounts, .claude).isEmpty && world.unresolved(Self.one).count == 1)
        world.set { $0[Self.one].used = 0 }
        #expect(await world.settle(accounts, .claude).count == 1 && world.unresolved(Self.one).isEmpty)
    }

    @Test("a lost request whose grant was paused isn't sent again, and holds the account's other credit ten minutes")
    func pausedGrantFreesTheNext() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].used = 100; $0[Self.one].credits = [.init(), .init(id: "g-2")]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == .unsure)

        world.set { $0[Self.one].shown = [.init(id: "g-2")] }
        world.advance(599)
        #expect(await world.settle(accounts, .claude).isEmpty)
        #expect(await world.order(accounts, Self.one) == .notNow(CreditAnswer.Reason.settling.rawValue))
        #expect(world.sent.count == 1)
        world.advance(1)
        #expect(await world.order(accounts, Self.one) == .done)
        #expect(world.sent.map(\.credit) == ["g-1", "g-2"])

        // The refill was the second one's use, so the first is still there to use on the next full week.
        world.set { $0[Self.one].shown = nil }
        world.advance(300)
        #expect(await world.settle(accounts, .claude).isEmpty && world.unresolved(Self.one).count == 1)
        world.set { $0[Self.one].used = 100 }
        world.advance(18_000)
        #expect(await world.settle(accounts, .claude).isEmpty)
        #expect(await world.order(accounts, Self.one) == .done)
        #expect(world.sent.map(\.credit) == ["g-1", "g-2", "g-1"] && Set(world.sent.map(\.id)).count == 2)
        #expect(world.spent.count == 2)
    }

    @Test("a lost Codex request frees its credit once an answer ten minutes later still lists it")
    func unusedCreditIsFreed() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0["cx-1"].credits = [.init(), .init(id: "cr-2", expires: 2 * Self.day)]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, "cx-1") == .unsure)

        world.advance(599)
        #expect(await world.settle(accounts, .codex).isEmpty && world.isOpen("cx-1"))
        world.advance(1)
        #expect(await world.settle(accounts, .codex).isEmpty && world.journal.isEmpty && world.sent.count == 1)
        #expect(await world.order(accounts, "cx-1", use: 1) == .done, "nor does it hold back another")
        #expect(world.sent.map(\.credit) == ["g-1", "cr-2"])
    }

    /// The meter itself stays as Claude reads it: pace, history and worth are measured on it.
    @Test("a week Claude refuses work for is full enough for a credit that needs a full one, a fraction short of 100",
          arguments: [("week", 99.9, true), ("five hours", 99.9, false), ("opus", 99.9, false), ("week", 99, false),
                      ("refilled", 99.9, false)])
    func refusedWeekIsFull(row: (note: String, used: Double, goes: Bool)) async throws {
        let world = try World(), limits = ["five hours": ClaudeLimitType.fiveHour, "opus": .sevenDayOpus]
        defer { world.remove() }
        if row.note == "refilled" {
            world.set { $0[Self.one].credits = [.init(id: "g-0")] }
            #expect(await world.order(world.live(), Self.one) == .done)
        }
        try world.notes.append(ClaudeBlockNote(time: Self.now, accountUUID: Self.one,
                                               limitType: limits[row.note] ?? .sevenDay,
                                               resetsAt: Self.now + 5 * Self.day, resetsAtSource: .transcript))
        world.advance(60)
        world.set {
            $0[Self.one].used = row.used
            $0[Self.one].credits = [.init(needsFull: true)]
        }
        let accounts = world.live(), sent = world.sent.count

        let reading = try #require(await world.reading(accounts, Self.one))
        #expect(reading.windows.first { $0.name == Window.week }?.used == row.used)
        #expect(reading.credits?.map(\.needsFull) == [!row.goes])
        #expect((await world.order(accounts, Self.one) == .done) == row.goes)
        #expect(world.sent.count == sent + (row.goes ? 1 : 0))
    }

    @Test("the first answer after a refill is a reading")
    func readAfterRefill() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].credits = [.init()] }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == .done)

        world.advance(60)
        let reading = try #require(await world.reading(accounts, Self.one))

        #expect(reading.at == Self.now + 60 && reading.windows.first { $0.name == Window.week }?.used == 0)
    }

    @Test("ordered again while the list still shows it: an older build's use keeps its ID, a confirmed one waits an hour",
          arguments: [("older build", 1_200.0, 1), ("confirmed", 3_600, 1), ("confirmed", 3_601, 2)])
    func orderedAgain(row: (kind: String, after: Double, uses: Int)) async throws {
        let world = try World(), confirmed = row.kind == "confirmed"
        defer { world.remove() }
        world.set {
            $0[Self.one].credits = [.init(left: 2)]
            $0[Self.one].shown = $0[Self.one].credits
            $0.lose = confirmed ? nil : .answer
        }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == (confirmed ? .done : .unsure))
        if !confirmed { try world.asAnOlderBuildWrote() }

        world.advance(row.after)
        if confirmed { _ = await world.settle(accounts, .claude) }
        let again = await world.order(accounts, Self.one)
        if row.after == 3_600, case .refused = again {} else { #expect(again == .done && row.after != 3_600) }
        #expect(Set(world.sent.map(\.id)).count == row.uses && world.spent.count == row.uses)
    }

    @Test("an attempt that can't name its credit never goes again, and stops nothing after ten minutes")
    func unnamedAttempt() async throws {
        for olderBuild in [false, true] {
            let world = try World()
            defer { world.remove() }
            world.set { $0["cx-1"].credits = [.init()]; $0["cx-1"].listed = false; $0.lose = .request }
            let accounts = world.live()
            #expect(await accounts.manualReset("cx-1", tool: .codex) == .unsure)
            if olderBuild { try world.asAnOlderBuildWrote() }

            for after in [61.0, 599] {
                world.set { $0.now = Self.now + after }
                #expect(await world.settle(accounts, .codex).isEmpty)
            }
            #expect(world.sent.count == 1 && world.sent[0].credit == nil)
            world.set { $0.now = Self.now + 600 }
            #expect(await world.settle(accounts, .codex).isEmpty)
            #expect(world.journal.isEmpty)
            #expect(await accounts.manualReset("cx-1", tool: .codex) == .done)
        }
    }

    /// The first: a count alone, then none, then one named credit. The second: the list names the credit left, not when
    /// it expires.
    @Test("a confirmed Codex use holds no other credit back once an answer showed it", arguments: [true, false])
    func shownUseHoldsNothing(counted: Bool) async throws {
        let world = try World()
        defer { world.remove() }
        let left = World.Credit(id: "h", expires: 2_100)
        world.set { state in
            state["cx-1"].credits = counted ? [.init(id: "g")] : [.init(id: "g", expires: 2_000), left]
            state["cx-1"].listed = !counted
        }
        let accounts = world.live()
        #expect(await accounts.manualReset("cx-1", tool: .codex) == .done)
        world.advance(60)
        #expect(await world.settle(accounts, .codex).isEmpty)

        world.set { state in
            if counted { state["cx-1"].credits = [left] } else { state.dated = false }
            state["cx-1"].listed = true
        }
        world.advance(541)
        #expect(await accounts.manualReset("cx-1", tool: .codex) == .done)
        #expect(world.sent.count == 2)
    }

    @Test("another account's list says nothing of a use this account's has not shown yet")
    func usesAreShownByTheirOwnList() async throws {
        let world = try World()
        defer { world.remove() }
        let late = World.Credit(id: "g")
        world.set { $0["cx-1"].credits = [late]; $0["cx-2"].credits = [.init(id: "h")] }
        let accounts = world.live()
        #expect(await accounts.manualReset("cx-1", tool: .codex) == .done)
        world.set { $0["cx-1"].shown = [late] }
        world.advance(60)
        #expect(await accounts.manualReset("cx-2", tool: .codex) == .done)

        world.advance(601)
        #expect(await accounts.manualReset("cx-1", tool: .codex) != .done)
        #expect(world.sent.map(\.account) == ["cx-1", "cx-2"])
    }

    @Test("a credit expiring after its request holds the account as long as any, then its attempt is dropped")
    func expiredAttemptDrops() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].credits = [.init(expires: 240), .init(id: "g-2")]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, Self.one) == .unsure)

        world.set { $0[Self.one].shown = [.init(id: "g-2")] }
        world.advance(599)
        #expect(await world.settle(accounts, .claude).isEmpty && world.isOpen(Self.one))
        #expect(await world.order(accounts, Self.one) == .notNow(CreditAnswer.Reason.settling.rawValue))
        world.advance(1)
        #expect(await world.settle(accounts, .claude).isEmpty)
        #expect(world.journal.isEmpty)
        #expect(await world.order(accounts, Self.one) == .done && world.sent.map(\.credit) == ["g-1", "g-2"])
    }

    // MARK: A person's order

    @Test("a manual reset works in watch-only mode, never sends another account's attempt, and needs a login",
          arguments: providers)
    func manualReset(tool: Tool) async throws {
        let world = try World(), account = Self.account(tool), other = tool == .claude ? Self.two : "cx-2"
        defer { world.remove() }
        world.set { $0[account].credits = [.init()]; $0[other].credits = [.init()]; $0.lose = .request }
        let accounts = world.live()
        #expect(await world.order(accounts, account) == .unsure)

        world.configure(usageOnly: true)
        world.advance(61)
        #expect(await accounts.manualReset(other, tool: tool) == .done)
        #expect(world.sent.map(\.account) == [account, other] && Set(world.sent.map(\.id)).count == 2)

        let refused = try World()
        defer { refused.remove() }
        refused.set { $0[account].credits = [.init()]; $0.signedOut = true }
        #expect(await refused.live().manualReset(account, tool: tool) == .kept(.signedOut, certain: true))
        #expect(refused.sent.isEmpty && refused.journal.isEmpty)
    }

    @Test("a person's credit goes whatever Codex is signed in to")
    func manualResetWithUnknownLogin() async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0["cx-1"].credits = [.init()]; $0.loginUnknown = true }
        #expect(await world.live().manualReset("cx-1", tool: .codex) == .done)
    }

    /// Refused, the loop goes on without the credit and may start paid use. Not now, it asks again.
    @Test("a Claude login that ran out or can't be read holds the credit; only one that is gone refuses it", arguments: [
        (ClaudeResetClientError.loginExpired as any Error & Sendable, false), (ClaudeAccountServiceError.liveLoginUnverified, false),
        (ClaudeSharedCredentialError.notFound, false), (ClaudeAccountServiceError.credentialMissing, true),
    ])
    func loginLost(_ why: any Error & Sendable, isRefused: Bool) async throws {
        let world = try World()
        defer { world.remove() }
        world.set { $0[Self.one].credits = [.init()]; $0.loginError = why }
        let answer = await world.order(world.live(), Self.one)
        if case .refused = answer { #expect(isRefused) } else { #expect(!isRefused, "\(answer)") }
        #expect(world.sent.isEmpty && world.journal.isEmpty)
    }

    @Test("while a request may still show no other credit goes on its account, whoever orders it", arguments: providers)
    func oneAttemptPerAccount(tool: Tool) async throws {
        let world = try World(), account = Self.account(tool)
        defer { world.remove() }
        world.set { $0[account].credits = [.init(expires: 2 * Self.day)]; $0.lose = .request }
        #expect(await world.order(world.live(), account) == .unsure)
        world.set { $0[account].credits.insert(.init(id: "g-0"), at: 0) }

        let restarted = world.live()
        world.advance(30)
        #expect(await restarted.manualReset(account, tool: tool) == .kept(.settling))
        world.advance(31)
        #expect(await world.order(restarted, account) == .notNow(CreditAnswer.Reason.settling.rawValue))
        #expect(world.sent.count == 1)
        world.configure(resets: false)
        world.set { $0[account].credits.removeFirst() }
        #expect(await restarted.manualReset(account, tool: tool) == .done, "the same credit goes again")

        #expect(world.sent.map(\.credit) == ["g-1", "g-1"] && Set(world.sent.map(\.id)).count == 1)
        #expect(world.journal.count == 1 && !world.isOpen(account))
    }

    @Test("a grant asked for twice with no answer is a person's or the next week's to ask for again",
          arguments: ["person", "new week", "landed"])
    func claudeStopsAsking(next: String) async throws {
        let world = try World()
        defer { world.remove() }
        let shown = [World.Credit(expires: 9 * Self.day)]
        world.set { $0[Self.one].used = 100; $0[Self.one].credits = shown; $0[Self.one].shown = shown }
        let accounts = world.live()
        world.set { $0.lose = next == "landed" ? .answer : .request }
        #expect(await world.order(accounts, Self.one) == .unsure)
        world.set { $0[Self.one].used = 100 }
        world.advance(600)
        #expect(await world.settle(accounts, .claude).isEmpty && !world.isOpen(Self.one))
        #expect(await world.reading(accounts, Self.one)?.credits?.map(\.usable) == [true], "once more")

        world.set { $0.lose = .request }
        #expect(await world.order(accounts, Self.one) == .unsure)
        world.advance(600)
        #expect(await world.settle(accounts, .claude).isEmpty && !world.isOpen(Self.one))
        #expect(await world.reading(accounts, Self.one)?.credits?.map(\.usable) == [false], "not the loop's this week")
        if case .notNow = await world.order(accounts, Self.one) {} else { Issue.record("sent, or refused") }
        #expect(world.sent.count == 2)

        switch next {
        case "person": #expect(await accounts.manualReset(Self.one, tool: .claude) == .done)
        case "landed":
            world.set { $0[Self.one].shown = nil; $0[Self.one].used = 0 }
            #expect(await world.settle(accounts, .claude).map(\.account) == [Self.one])
        default:
            world.set { $0[Self.one].ends += 7 * Self.day }
            #expect(await world.order(accounts, Self.one) == .done)
        }
        #expect(Set(world.sent.map(\.id)).count == 1 && world.spent.count == 1 && !world.isOpen(Self.one))
    }

    @Test("a manual reset looks only at the tool named, though both tools have an account with that ID")
    func manualResetNamesItsTool() async throws {
        let world = try World()
        defer { world.remove() }
        world.configure(codex: Self.one)
        world.set { $0[Self.one].credits = [.init()] }

        #expect(await world.live().manualReset(Self.one, tool: .codex) == .done)

        #expect(world.journal.count == 1 && world.journal.keys.allSatisfy { $0.hasPrefix("codex:") })
    }

    @Test("a manual reset that sends nothing says why", arguments: [
        ("none listed", .noCredit), ("nothing exhausted", .nothingToReset), ("asked again at once", .turnedDown),
        ("held", .held), ("login lost", .signedOut), ("not read", .unread), ("last one unanswered", .settling),
        ("no journal", .noJournal), ("not enrolled", .notNow),
    ] as [(String, CreditAnswer.Reason)])
    func manualResetSaysWhy(row: String, reason: CreditAnswer.Reason) async throws {
        let world = try World(), accounts = world.live()
        defer { world.remove() }
        world.set { $0["cx-1"].credits = [.init()] }
        switch row {
        case "none listed": world.set { $0["cx-1"].credits = [] }
        case "nothing exhausted": world.set { $0.refuse = true }
        case "asked again at once":
            world.set { $0.refuse = true }
            _ = await accounts.manualReset("cx-1", tool: .codex)
        case "held": world.set { $0.allowed = false }
        case "login lost": world.set { $0.signedOut = true }
        case "not read": world.set { $0.stale = true }
        case "last one unanswered":
            world.set { $0.lose = .answer }
            #expect(await accounts.manualReset("cx-1", tool: .codex) == .unsure)
        case "no journal": try Data("{".utf8).write(to: world.root.appending(path: ResetJournal.file))
        default: world.configure(codex: "cx-9")
        }
        let sent = world.sent.count

        guard case .kept(reason, _) = await accounts.manualReset("cx-1", tool: .codex) else {
            Issue.record("another answer: \(row)")
            return
        }
        #expect(world.sent.count == (row == "nothing exhausted" ? 1 : sent))
    }

    // MARK: Any order of events

    @Test("whatever happens, no more uses go than were ordered, none on another week, and nothing is left open")
    func anySequence() async throws {
        var sent = 0, spent = 0
        try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            // Two lanes: file work blocks a thread, and tests that time a child process share them.
            for lane in UInt64(0)..<2 {
                group.addTask {
                    var total = (0, 0)
                    for seed in stride(from: lane, to: 1_000, by: 2) {
                        let world = try World()
                        defer { world.remove() }
                        await Self.play(world, seed: seed)
                        await Task.yield()
                        total = (total.0 + world.sent.count, total.1 + world.spent.count)
                    }
                    return total
                }
            }
            for try await total in group { sent += total.0; spent += total.1 }
        }
        #expect(sent > 1_000 && spent > 500, "\(sent) requests spent \(spent): enough to mean something")
    }

    private static func play(_ world: World, seed: UInt64) async {
        var random = Seeded(state: seed)
        let ids = [one, two, "cx-1", "cx-2"]
        world.set { state in
            for id in ids {
                let expires = Double.random(in: 600...(2 * day), using: &random)
                state[id].used = Double(Int.random(in: 60...100, using: &random))
                state[id].credits = id.hasPrefix("cx")
                    ? [.init(expires: expires), .init(id: "g-2", expires: expires)]
                    : [.init(expires: expires, left: Int.random(in: 1...2, using: &random))]
            }
        }
        var accounts = world.live()
        // By account: uses ordered, requests refused, and the week of its last request's order.
        var ordered: [String: Int] = [:], refused: [String: Int] = [:], weeks: [String: Window] = [:]
        // Accounts whose last use has no known end yet: ordering it again orders nothing more.
        var unknown: Set<String> = []
        for step in 0..<15 {
            let id = ids.randomElement(using: &random)!, tool: Tool = id.hasPrefix("cx") ? .codex : .claude
            let after = [5.0, 61, 300, 601, 3_601, 20_000].randomElement(using: &random)!
            world.advance(after)
            let event = Int.random(in: 0..<10, using: &random)
            world.set {
                switch event {
                case 0, 1: $0.lose = .answer
                case 2: $0.lose = .request
                case 3: $0[id].shown = $0[id].credits
                case 4: $0[id].shown = nil
                case 5: $0.allowed.toggle()
                case 6: $0[id].used = 0; $0[id].ends += 7 * day
                case 7: $0[id].used = min(100, $0[id].used + 20)
                default: break
                }
            }
            if event == 8 { accounts = world.live() }
            let before = world.sent.count, attempts = world.unresolved(id)
            if Bool.random(using: &random) {
                guard let reading = await world.reading(accounts, id),
                      let credit = reading.credits?.randomElement(using: &random),
                      let week = reading.windows.first(where: { $0.name == Window.week }) else { continue }
                let result = await accounts.useCredit(credit, week: week, tool: tool,
                                                      basis: Basis(generation: accounts.generation, switchPoint: 98))
                if result == .done || result == .unsure {
                    // One let go unused just before it was ordered again had a known end too.
                    if !unknown.contains(id) || !attempts.isSubset(of: world.requests) { ordered[id, default: 0] += 1 }
                    if result == .done { unknown.remove(id) } else { unknown.insert(id) }
                }
                if world.sent.count > before { weeks[id] = week }
                if world.sent.count > before, case .refused = result { refused[id, default: 0] += 1 }
            } else {
                for fact in await world.settle(accounts, tool) { unknown.remove(fact.account) }
            }
            // An attempt let go unused has a known end: the next order is one more.
            unknown = unknown.filter { !world.unresolved($0).isEmpty }
            let row = "seed \(seed), step \(step)"
            for request in world.sent[before...] {
                #expect(request.allowed, "sent while denied: \(row)")
                #expect(weeks[request.account].map { abs($0.ends.timeIntervalSince(request.week.ends)) < 300
                        && request.week.used >= $0.used } == true, "sent on another week: \(row)")
            }
            for id in ids {
                let uses = world.spent.values.filter { $0 == id }.count
                let requests = Set(world.sent.filter { $0.account == id }.map(\.id)).count
                let most = ordered[id, default: 0]
                #expect(uses <= most && requests <= most + refused[id, default: 0], "\(id): \(row)")
            }
        }
        world.set { $0.allowed = false }
        world.advance(2 * day)
        for tool in providers { _ = await world.settle(accounts, tool) }
        #expect(ids.allSatisfy { !world.isOpen($0) } && world.journal.values.allSatisfy { $0.state == "complete" },
                "left open: seed \(seed)")
    }
}

// MARK: Doubles

private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

/// Both providers and one scratch folder: what each account has, what its answers show, every request, and every use
/// spent. A repeated request ID spends nothing, as the real providers promise.
private final class World: ClaudeAccountServicing, CodexAccountServicing {
    struct Credit {
        var id = "g-1"
        var expires: Date
        var left: Int
        var needsFull: Bool

        /// Off, Claude lists it but won't take it now.
        var usable = true

        init(id: String = "g-1", expires: Double = CreditTests.day, left: Int = 1, needsFull: Bool = false) {
            self.id = id
            self.expires = CreditTests.now + expires
            self.left = left
            self.needsFull = needsFull
        }
    }

    struct Account {
        var used = 80.0
        var ends = CreditTests.now + 5 * CreditTests.day
        var credits: [Credit] = []
        /// What its answers list while they lag behind `credits`.
        var shown: [Credit]?
        /// Off, an answer says no more than how many.
        var listed = true
    }

    struct Sent {
        let account: String, id: String, credit: String?, allowed: Bool
        let week: (used: Double, ends: Date)
    }

    enum Lost { case request, answer }

    struct State {
        var now = CreditTests.now
        var accounts: [String: Account] = [:]
        var sent: [Sent] = []
        /// The account each request ID spent a use of.
        var spent: [String: String] = [:]
        var lose: Lost?
        /// Off, no credit says when it expires.
        var dated = true
        var loginError: (any Error & Sendable)?
        var allowed = true, refuse = false, signedOut = false, stale = false, pause = false, loginUnknown = false
        /// Run once: when a request is prepared, and at the next hold check.
        var onSession: (@Sendable () -> Void)?, onHold: (@Sendable () -> Void)?

        subscript(_ account: String) -> Account {
            get { accounts[account] ?? Account() }
            set { accounts[account] = newValue }
        }
    }

    enum Answer { case spent, again, nothing }

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let state = OSAllocatedUnfairLock(initialState: State())
    var marker: URL { root.appending(path: "switch-marker") }
    var notes: ClaudeBlockNotesFile { ClaudeBlockNotesFile(path: root.appending(path: "blocks.jsonl")) }
    private var journalPath: URL { root.appending(path: ResetJournal.file) }
    var journal: [String: ResetJournal.Entry] { (try? ResetJournal.load(journalPath)) ?? [:] }
    var sent: [Sent] { state.withLock { $0.sent } }
    var spent: [String: String] { state.withLock { $0.spent } }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        configure()
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func set(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }

    /// A week that ends on the way starts anew.
    func advance(_ seconds: Double) {
        set { state in
            state.now += seconds
            for id in state.accounts.keys where state[id].ends <= state.now {
                state[id].used = 0
                state[id].ends += 7 * CreditTests.day
            }
        }
    }

    func configure(resets: Bool = true, usageOnly: Bool = false, codex: String = "cx-1", threshold: Double = 98) {
        try? Data(#"""
        {"claude_profiles":[{"account_uuid":"\#(CreditTests.one)","email":"a@example.com"},
         {"account_uuid":"\#(CreditTests.two)","email":"b@example.com"}],
         "automatic_resets":\#(resets),"usage_only":\#(usageOnly),"track_reset_credits":true,"threshold":\#(threshold),
         "codex":{"active_account_id":"\#(codex)","profiles":[{"account_id":"\#(codex)","email":"c@example.com","plan":"plus"},
         {"account_id":"cx-2","email":"d@example.com","plan":"plus"}]}}
        """#.utf8).write(to: root.appending(path: "config.json"))
    }

    /// The journal as an older build wrote it: only the fields it had.
    func asAnOlderBuildWrote() throws {
        struct Entry: Codable {
            let requestID: String, started: Date, lastAttempt: Date, state: String
            var creditID: String?, creditLeft: Int?, completed: Date?, creditExpires: Date?, holdUntil: Date?
        }
        let read = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: journalPath))
        try JSONEncoder().encode(read).write(to: journalPath)
    }

    func isOpen(_ account: String) -> Bool {
        ResetJournal.attemptOpen(tool(account), account: account, journal: journalPath, now: state.withLock { $0.now })
    }

    /// The request IDs its journal holds, and an account's with no answer yet.
    var requests: Set<String> { Set(journal.values.map(\.requestID)) }
    func unresolved(_ account: String) -> Set<String> {
        Set(journal.filter { $0.key.contains(":\(account):") && $0.value.state != "complete" }.map(\.value.requestID))
    }

    private func tool(_ account: String) -> Tool { account.hasPrefix("cx") ? .codex : .claude }

    // MARK: Through the front door

    func live() -> LiveAccounts {
        let clock: @Sendable () -> Date = { [self] in state.withLock { $0.now } }
        let store = ConfigurationStore(path: root.appending(path: "config.json"))
        let sender = CreditSender(directory: root, claudeLogin: { [self] _ in try prepare() }, claudeReset: {
            [self] _, account, grant, id in
            switch try await request(account, id, grant) {
            case .spent: .reset
            case .again: .alreadyUsed
            case .nothing: .notLimited
            }
        }, codex: { [self] account, id, pick in
            let data = try limits(account, prepare())
            switch try await request(account, id, try pick(try CodexUsageSnapshot.decode(data), data)) {
            case .spent: return .reset
            case .again: return .alreadyRedeemed
            case .nothing: return .nothingToReset
            }
        }, clock: clock)
        return LiveAccounts(store: store, claude: self, claudeSwitcher: FakeClaudeSwitcher(), codex: self,
                            blockNotes: notes,
                            switchLog: ClaudeSwitchLog(path: root.appending(path: "switches.jsonl")),
                            unfinishedMarker: marker, credits: sender,
                            mayWriteLive: { [self] _ in
                                run(\.onHold)
                                return state.withLock { $0.allowed }
                            }, clock: clock)
    }

    func reading(_ accounts: LiveAccounts, _ account: String) async -> Reading? {
        await accounts.poll(tool(account))?.readings.first { $0.account == account }
    }

    /// As the service does it: decides on a reading, lets `then` change the world, polls again and orders.
    func order(_ accounts: LiveAccounts, _ account: String, use: Int = 0, then: () -> Void = {}) async -> ActResult {
        let generation = accounts.generation
        guard let reading = await reading(accounts, account), let credits = reading.credits, credits.count > use else {
            return .notNow("not listed")
        }
        then()
        _ = await accounts.poll(tool(account))
        return await accounts.useCredit(credits[use], week: reading.windows.first { $0.name == Window.week },
                                        tool: tool(account), basis: Basis(generation: generation, switchPoint: 98))
    }

    /// The open attempts, on an answer read first.
    func settle(_ accounts: LiveAccounts, _ tool: Tool) async -> [CreditFact] {
        _ = await accounts.poll(tool)
        return await accounts.settle(tool)
    }

    // MARK: The providers

    private func run(_ hook: WritableKeyPath<State, (@Sendable () -> Void)?> & Sendable) {
        let body = state.withLock { state in
            defer { state[keyPath: hook] = nil }
            return state[keyPath: hook]
        }
        body?()
    }

    private func prepare() throws -> Data {
        if let error = state.withLock({ $0.loginError }), !(error is ClaudeResetClientError) { throw error }
        if state.withLock({ $0.signedOut }) { throw ClaudeResetClientError.invalidProfile }
        run(\.onSession)
        return Data()
    }

    private func request(_ account: String, _ id: String, _ credit: String?) async throws -> Answer {
        // The reset client checks the login itself, with the attempt already written down.
        if let error = state.withLock({ $0.loginError }) { throw error }
        let answer = try state.withLock { state -> Answer in
            let lost = state.lose, mine = state[account]
            state.lose = nil
            state.sent.append(Sent(account: account, id: id, credit: credit, allowed: state.allowed,
                                   week: (mine.used, mine.ends)))
            if lost == .request { throw URLError(.networkConnectionLost) }
            if state.spent[id] != nil { return .again }
            guard !state.refuse, let index = mine.credits.firstIndex(where: {
                (credit == nil || $0.id == credit) && $0.left > 0 && $0.expires > state.now
            }) else { return .nothing }
            state.spent[id] = account
            state[account].credits[index].left -= 1
            state[account].used = 0
            if lost == .answer { throw URLError(.networkConnectionLost) }
            return .spent
        }
        if state.withLock({ $0.pause }) { try await Task.sleep(for: .milliseconds(300)) }
        return answer
    }

    /// The account and the credits its answer lists.
    private func answer(_ account: String) -> (account: Account, listed: [Credit]) {
        let account = state.withLock { $0[account] }
        return (account, (account.shown ?? account.credits).filter { $0.left > 0 })
    }

    /// As the real service, it saves its answers: they show which account was read since its last refill.
    func accounts(configuration: BurnConfiguration, now: Date) async -> [ClaudeAccountUsage] {
        var cached: [String: CachedClaudeUsage] = [:]
        let usage = configuration.claudeProfiles.map { profile in
            let (mine, listed) = answer(profile.accountUUID)
            let week = UsageWindow(utilization: mine.used, resetsAt: mine.ends)
            let dated = state.withLock { $0.dated }
            let grants = listed.map {
                ClaudeResetGrant(id: $0.id, expiresAt: dated ? $0.expires : nil, resetsLeft: $0.left,
                                 usableNow: $0.usable && (!$0.needsFull || mine.used.rounded(.up) >= 100),
                                 useRequiresLimit: $0.needsFull)
            }
            cached[profile.accountUUID] = CachedClaudeUsage(
                usage: ClaudeUsageSnapshot(fiveHour: nil, weekly: week, fable: nil), updatedAt: now)
            return ClaudeAccountUsage(accountUUID: profile.accountUUID, email: profile.email,
                                      isActive: false,
                                      freshness: .fresh, fiveHour: nil, weekly: week, fable: nil,
                                      resetGrants: mine.listed ? grants : nil)
        }
        try? JSONEncoder().encode(ClaudeUsageCache(schemaVersion: 1, accounts: cached))
            .write(to: root.appending(path: "native-claude-cache.json"))
        return usage
    }

    func accounts(configuration: BurnConfiguration, now: Date) async -> [CodexAccountUsage] {
        let dated = state.withLock { $0.dated }
        return configuration.codexProfiles.map { profile in
            let (mine, listed) = answer(profile.accountID)
            var usage = CodexAccountUsage(accountID: profile.accountID, email: profile.email, isActive: false,
                                          freshness: state.withLock { $0.stale } ? .stale : .fresh, shortWindow: nil,
                                          weekly: UsageWindow(utilization: mine.used, resetsAt: mine.ends),
                                          availableResetCredits: listed.count,
                                          resetCreditExpiries: mine.listed ? dated ? listed.map(\.expires) : [] : nil)
            usage.creditIDs = mine.listed ? listed.map(\.id) : nil
            return usage
        }
    }

    /// The app-server's rate limits, read once the session is ready.
    private func limits(_ account: String, _: Data) -> Data {
        let (mine, listed) = answer(account), dated = state.withLock { $0.dated }
        let credits = listed.map {
            #"{"id":"\#($0.id)","status":"available"\#(dated ? ",\"expiresAt\":\($0.expires.timeIntervalSince1970)" : "")}"#
        }.joined(separator: ",")
        return Data(#"""
        {"rateLimits":{"secondary":{"usedPercent":\#(mine.used),"windowDurationMins":10080,
         "resetsAt":\#(mine.ends.timeIntervalSince1970)}},
         "rateLimitResetCredits":{"availableCount":\#(listed.count)\#(mine.listed ? #","credits":[\#(credits)]"# : "")}}
        """#.utf8)
    }

    func isLoginUnknown(among profiles: [CodexProfile]) -> Bool { state.withLock { $0.loginUnknown } }
    func switchCodex(to target: CodexProfile, configuration: BurnConfiguration, beforeLiveWrite: (@Sendable () -> Bool)?) async throws {}
}
