// The service loop at its edge: polls in; actions, report, store and log lines out.
@testable import BurnAccounts
@testable import BurnCore
import BurnLogic
import Foundation
import SQLite3
import Testing
@testable import BurnControl

/// Claude on `a`, past the switch point, with `b` (ending sooner) and `c` (later) both holding room.
private func movingOff(stale: String? = nil) -> Poll {
    poll(reading("a", 99, fresh: stale != "a"), reading("b", 50, days: 2, fresh: stale != "b"),
         reading("c", 50, days: 4), active: "a")
}

private let paidConfig = #"{"usage_only": false, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "p"}"#
private let everyPower = #"{"usage_only": false, "automatic_resets": true, "paid_usage_allowed": true, "#
    + #""claude_paid_fallback_account_uuid": "p"}"#
private let usageOnly = #"{"usage_only": true}"#

/// Every plan empty, so paid use on `p` is next.
private func plansEmpty(staleB: Bool = false) -> Poll {
    poll(reading("a", 100), reading("b", 100, fresh: !staleB), reading("p", 100, bills: true), active: "a")
}

struct BurnServiceTests {
    // MARK: Acting

    @Test func movesAfterASecondFullPollAndTheReportShowsTheNewAccount() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        await harness.service().pass(.claude)
        #expect(harness.accounts.calls.filter { $0.hasPrefix("poll") } == ["poll claude", "poll claude"])
        #expect(harness.accounts.acts == ["switch claude b plan"])
        #expect(harness.report?.activity.map(\.account) == ["b"])
        #expect(harness.shown(.claude)?.active == "b")
    }

    @Test func aSignInDuringTheSecondPollDropsItAndOnlyANewPollActs() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.during("poll claude", skip: 1) { harness.accounts.signInSaved() }
        let service = await harness.service()
        await service.pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
        #expect(harness.alerts.fed.count == 1)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
        #expect(harness.accounts.count("poll claude") == 4)
    }

    @Test(arguments: ["a", "b"]) func aRowTheActLeansOnThatWasNotReadAfreshBlocksIt(stale: String) async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff(), movingOff(stale: stale))
        await harness.service().pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
        #expect(harness.accounts.acts.isEmpty)
    }

    @Test func aLoginTurnedDownIsLeftThoughItHasNoReading() async {
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 99, login: .rejected, fresh: false), reading("b", 50), active: "a"))
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
    }

    /// Its limit is known from Claude Code, whether or not its usage can be read. Once that limit is over, it isn't.
    @Test(arguments: [(3_600.0, true), (nil, true), (-60, false)])
    func anAccountThatRefusesWorkIsLeftThoughItCantBeRead(until: Double?, leaves: Bool) async {
        let note = Refusal(source: .note, until: until.map(after))
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 50), reading("b", 50, days: 4), active: "a"),
                             poll(reading("a", 50, refusal: note, fresh: false), reading("b", 50, days: 4), active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.accounts.acts == (leaves ? ["switch claude b plan"] : []))
        #expect(harness.accounts.holds == (leaves ? [until.map(after)] : []))
    }

    /// Paid use goes past a plan that refuses work too, for as long as every such limit lasts.
    @Test func paidUseGoesPastAPlanThatRefusesWork() async {
        let harness = Harness(config: paidConfig)
        func seen(_ id: String, limit: Double, fresh: Bool) -> Reading {
            reading(id, 100, refusal: Refusal(source: .note, until: after(limit)), fresh: fresh)
        }
        harness.accounts.set(.claude, plansEmpty(), poll(seen("a", limit: 7_200, fresh: true), seen("b", limit: 3_600, fresh: false),
                                                         reading("p", 100, bills: true), active: "a"))
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude p paid"])
        #expect(harness.accounts.holds == [after(3_600)])
    }

    /// Never onto an account nobody could read, whatever it is known to refuse.
    @Test(arguments: [Mode.plan, .lastPoints, .paid]) func theAccountMovedToIsAlwaysRead(mode: Mode) {
        let note = Refusal(source: .note, until: after(3_600))
        func rests(read: Bool) -> Bool {
            Action.switchTo("p", mode).rests(on: poll(reading("a", 100, refusal: note, fresh: false),
                                                      reading("p", 100, bills: true, refusal: note, fresh: read), active: "a"))
        }
        #expect(rests(read: true))
        #expect(!rests(read: false))
    }

    /// Codex signed in, outside Burn, to a login Burn never saved: a switch would lose it, and a credit would buy nothing.
    @Test(arguments: [true, false]) func nothingIsDoneWhileTheLoginInUseIsUnknown(unknown: Bool) async {
        for (used, act) in [(50.0, "switch codex b plan"), (100, "credit codex b#1 week 100.0")] {
            let harness = Harness(config: #"{"usage_only": false, "automatic_resets": true}"#)
            harness.accounts.set(.codex, Poll(at: serviceStart, readings: [
                reading("a", 99, login: .rejected, fresh: false), reading("b", used, credits: [credit("b#1", "b")]),
            ], active: nil, isLoginUnknown: unknown))
            await harness.service().pass(.codex)
            #expect(harness.accounts.acts == (unknown ? [] : [act]))
        }
    }

    @Test func aPollThatComesBackLateStillActs() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.during("poll claude") { harness.clock.advance(90) }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
    }

    @Test func anActCarriesTheSwitchPointItWasDecidedOn() async {
        let harness = Harness(config: #"{"usage_only": false, "threshold": 96}"#)
        harness.accounts.set(.claude, movingOff())
        await harness.service().pass(.claude)
        #expect(harness.accounts.switchPoints == [96])
    }

    @Test func aSwitchPointMovedDuringTheSecondPollStopsTheAct() async {
        let harness = Harness(config: #"{"usage_only": false, "threshold": 98}"#)
        harness.accounts.set(.claude, poll(reading("a", 98.5), reading("b", 50, days: 4), active: "a"))
        harness.accounts.during("poll claude", skip: 1) {
            harness.write(config: #"{"usage_only": false, "threshold": 99}"#)
        }
        await harness.service().pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
        #expect(harness.accounts.acts.isEmpty)
    }

    @Test func paidUseRestsOnEveryPlan() async {
        let harness = Harness(config: paidConfig)
        harness.accounts.set(.claude, plansEmpty(), plansEmpty(staleB: true))
        await harness.service().pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
        #expect(harness.accounts.acts.isEmpty)
    }

    // MARK: One trial: both pictures, the settings of the moment, candidates left out for good

    @Test func aRefusalThenANewSwitchPointDecidesOnTheNewOne() async {
        let resets = #"{"usage_only": false, "automatic_resets": true, "threshold": 98}"#
        let harness = Harness(config: resets)
        harness.accounts.set(.claude, poll(reading("a", 100, credits: [credit("g#1", "a")]),
                                           reading("b", 98.5, days: 4, credits: [credit("h#1", "b", days: 2)]),
                                           active: "a"))
        harness.accounts.answer("g#1", .refused)
        harness.accounts.during("credit claude g#1 week 100.0") {
            harness.write(config: resets.replacingOccurrences(of: "98", with: "99"))
        }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts.first == "credit claude g#1 week 100.0")
        #expect(!harness.accounts.acts.contains { $0.contains("h#1") })
    }

    @Test func aFallbackOnlyTheNewestPollSupportsIsNotTaken() async {
        let harness = Harness(config: paidConfig)
        let first = poll(reading("a", 100), reading("b", 50, days: 1), reading("c", 10, days: 2),
                         reading("p", 100, bills: true), active: "a")
        let second = poll(reading("a", 100), reading("b", 50, days: 1), reading("c", 100, days: 2),
                          reading("p", 100, bills: true), active: "a")
        harness.accounts.set(.claude, first, first, second)
        harness.accounts.answer("b", .refused)
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
    }

    @Test func aSignInWhileThePassSettlesOrdersNothingInIt() async {
        let harness = Harness(config: paidConfig)
        harness.accounts.set(.claude, plansEmpty())
        harness.accounts.during("settle claude") { harness.accounts.signInSaved() }
        let service = await harness.service()
        await service.pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude p paid"])
    }

    @Test func aSwitchOnAnotherToolKeepsTheCreditsAClaudeAccountHolds() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 10, credits: [credit("g#1", "a")]), reading("p", 100, bills: true),
                                           active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        harness.accounts.signInSaved()   // a Codex switch moves the one generation
        harness.accounts.set(.claude, poll(reading("a", 100), reading("p", 100, bills: true), active: "a"),
                             poll(reading("a", 100, credits: [credit("g#1", "a")]), reading("p", 100, bills: true),
                                  active: "a"))
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0"])
    }

    @Test func aSignInAfterThePollIsTakenPollsAgainWithinAMinute() async {
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 5), active: "a"))
        harness.alerts.onNext { harness.accounts.signInSaved() }
        let service = await harness.service()
        await service.pass(.claude)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
    }

    @Test func aRefusingAccountIsOutUntilTheNextPoll() async {
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 100, days: 4), reading("b", 10, days: 1),
                                           reading("c", 50, days: 2), active: "a"))
        harness.accounts.answer("b", .refused)
        harness.accounts.during("switch claude b plan") { harness.clock.advance(2) }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan", "switch claude c plan"])
        let shown = harness.shown(.claude)
        #expect(shown?.accounts.first { $0.id == "b" }?.note == "Refusing work")
        #expect(shown?.left == 25, "of a and c alone")
    }

    @Test func aNotedLimitEndsAtTheTimeTheChosenZoneShows() async throws {
        // Ten hours ahead of UTC and five and a half: whichever this Mac is on, one of them differs.
        for zone in ["Australia/Brisbane", "Asia/Kolkata"] {
            let harness = Harness(config: #"{"usage_only": false, "time_zone": "\#(zone)"}"#)
            harness.accounts.set(.claude, poll(reading("a", 50), reading("b", 50, refusal: Refusal(
                source: .note, until: after(3_600)), fresh: false), active: "a"))
            await harness.service().pass(.claude)
            let ends = after(3_600).formatted(Date.FormatStyle(date: .numeric, time: .shortened, timeZone: try #require(TimeZone(identifier: zone))))
            #expect(harness.shown(.claude)?.accounts.first { $0.id == "b" }?.note == "Refusing work until \(ends)")
        }
    }

    /// Claude's was decided before the zone changed, and Codex's pass writes the report again.
    @Test func aNewZoneCountsForWhatWasShownBeforeIt() async throws {
        let harness = Harness(config: #"{"usage_only": false, "time_zone": "Australia/Brisbane"}"#), service = await harness.service()
        harness.accounts.set(.claude, poll(reading("a", 50), reading("b", 50, refusal: Refusal(
            source: .note, until: after(3_600)), fresh: false), active: "a"))
        await service.pass(.claude)
        harness.write(config: #"{"usage_only": false, "time_zone": "Asia/Kolkata"}"#)
        await service.pass(.codex)
        let ends = after(3_600).formatted(Date.FormatStyle(date: .numeric, time: .shortened, timeZone: try #require(TimeZone(identifier: "Asia/Kolkata"))))
        #expect(harness.shown(.claude)?.accounts.first { $0.id == "b" }?.note == "Refusing work until \(ends)")
    }

    @Test func aPollThatCouldNotReadTheAccountsForgetsNothing() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 10, credits: [credit("g#1", "a")]), reading("p", 100, bills: true),
                                           active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        harness.accounts.losePoll()
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.shown(.claude)?.accounts.count == 2)
        harness.accounts.set(.claude, poll(reading("a", 100), reading("p", 100, bills: true), active: "a"),
                             poll(reading("a", 100, credits: [credit("g#1", "a")]), reading("p", 100, bills: true),
                                  active: "a"))
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0"])
    }

    @Test func aSignInDuringASwitchIsNoFailedTry() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.answer("b", .notNow("moved on"), .notNow("busy"))
        harness.accounts.during("switch claude b plan") { harness.accounts.signInSaved() }
        let service = await harness.service()
        for _ in 0..<3 {
            await service.pass(.claude)
            harness.clock.advance(60)
        }
        #expect(harness.accounts.acts.count == 3)   // the sign-in's at 0, busy at 60, then a minute later
    }

    @Test func aNewChoiceAndALimitNoteDropTheOldRetryWait() async {
        let harness = Harness()
        let full = poll(reading("a", 99), reading("b", 99, days: 2), reading("c", 50, days: 4), active: "a")
        harness.accounts.set(.claude, movingOff(), movingOff(), movingOff(), movingOff(), movingOff(), full)
        harness.accounts.answer("b", .notNow("busy"), .notNow("busy"))
        let service = await harness.service()
        for wait in [60.0, 120, 0] {
            await service.pass(.claude)
            harness.clock.advance(wait)
        }
        #expect(harness.accounts.acts == ["switch claude b plan", "switch claude b plan"])
        #expect(harness.accounts.count("poll claude") == 6)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts.last == "switch claude c plan")
    }

    /// Five seconds to spare each time: to write what a credit's answer said, then to close the store.
    @Test func aStopOutlastsACreditAlreadySentAndLaunchdOutlastsTheStop() {
        #expect(.seconds(ClaudeResetClient.limit + 5) <= BurnService.drainLimit)
        #expect(BurnService.drainLimit + .seconds(5) <= .seconds(Setup.exitTimeOut))
    }

    @Test func cancellingRunBehindAStuckProviderStopsAtOnce() async {
        let harness = Harness(config: usageOnly)
        let hung = Gate()
        harness.accounts.during("poll claude") { await hung.wait() }
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.accounts.calls.contains("poll claude") }
        running.cancel()
        await harness.until { harness.clock.isAwaited(at: BurnService.drainLimit) }
        harness.clock.advance(40)
        #expect(await service.stop() == false)
        #expect(await service.admitted { true } == nil)
        #expect((try? Store(harness.paths)) != nil)
        hung.open()
        await running.value
    }

    @Test func theReportShowsTheSettingsTheLastRecheckRead() async {
        let budget = #"{"usage_only": false, "monthly_budget": 10, "currency": "USD"}"#
        let harness = Harness(config: budget)
        harness.accounts.set(.claude, poll(reading("a", 99, spend: 12), reading("b", 50, days: 2), active: "a"))
        harness.accounts.during("poll claude", skip: 1) {
            harness.write(config: budget.replacingOccurrences(of: "10", with: "20"))
        }
        let service = await harness.service()
        try? await service.open()
        await service.pass(.claude)
        #expect(harness.shown(.claude)?.target?.amount == 20)
    }

    @Test(arguments: ["20", "{"]) func onePollItsAlertsAndItsReportShareOneTarget(written: String) async throws {
        let budget = #"{"usage_only": true, "monthly_budget": 10, "currency": "USD"}"#
        let harness = Harness(config: budget)
        harness.accounts.set(.claude, poll(reading("a", 10, spend: 12), reading("b", 50, days: 2), active: "a"))
        harness.accounts.during("poll claude") {
            harness.write(config: written == "{" ? "{" : budget.replacingOccurrences(of: "10", with: written))
        }
        let service = await harness.service()
        try await service.open()
        await service.pass(.claude)
        if written == "{" {
            #expect(harness.report?.notices == [BurnService.unreadableConfig])
        } else {
            #expect(harness.alerts.fed.map(\.target?.amount) == [20])
            #expect(harness.shown(.claude)?.target?.amount == 20)
        }
    }

    @Test(arguments: ["poll claude", "switch claude b plan"])
    func settingsThatStopReadingStopTheTrialAndSaySo(during call: String) async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.answer("b", .refused)
        harness.accounts.during(call, skip: call.hasPrefix("poll") ? 1 : 0) { harness.write(config: "{") }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == (call.hasPrefix("poll") ? [] : ["switch claude b plan"]))
        #expect(harness.report?.notices == [BurnService.unreadableConfig])
    }

    @Test func aNewMonthSumsItsOwnSpend() async {
        let harness = Harness(config: #"{"usage_only": true, "monthly_budget": 10, "currency": "USD"}"#)
        harness.clock.jump(1_440_000 - 30)   // 30 seconds before February
        harness.accounts.set(.claude, poll(reading("a", 10, spend: 12), active: "a"))
        harness.accounts.set(.codex, poll(reading("c", 10), active: "c"))
        let service = await harness.service()
        try? await service.open()
        await service.pass(.claude)
        #expect(harness.shown(.claude)?.target?.spent == 12)
        await service.pass(.codex)
        #expect(harness.shown(.codex) != nil && harness.shown(.codex)?.target == nil)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 1)
        #expect(harness.shown(.claude)?.target?.spent == 0)
    }

    @Test func aRefusedChoiceTriesTheNextAndTheReportAndLogShowIt() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.answer("b", .refused)
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan", "switch claude c plan"])
        #expect(harness.accounts.count("poll claude") == 3, "the next choice rests on a poll taken after the refusal")
        #expect(harness.shown(.claude)?.active == "c")
        #expect(harness.logLines.last { $0.contains(" claude ") }?.contains("-> use c") == true)
    }

    @Test func anUnsureActIsTheOnlyOneAndLeavesNoFeedEntry() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.answer("b", .unsure)
        let service = await harness.service()
        await service.pass(.claude)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
        #expect(harness.report?.activity.isEmpty == true)
    }

    @Test func anActThatDidNotGoThroughWaitsLongerEachTry() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.answer("b", .notNow("busy"), .notNow("busy"), .notNow("busy"), .notNow("busy"))
        let service = await harness.service()
        for _ in 0..<4 {
            await service.pass(.claude)
            harness.clock.advance(60)
        }
        #expect(harness.accounts.acts.count == 3)   // at 0, 60 and 180
    }

    @Test func aStopDuringTheSecondPollActsOnNothing() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        let service = await harness.service()
        harness.accounts.during("poll claude", skip: 1) { _ = await service.stop() }
        await service.pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
    }

    @Test func cancellingTheServiceDuringTheSecondPollActsOnNothing() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        let held = Gate()
        harness.accounts.during("poll claude", skip: 1) { await held.wait() }
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.accounts.count("poll claude") == 2 }
        running.cancel()
        held.open()
        await running.value
        #expect(harness.accounts.count("poll claude") == 2)
        #expect(harness.accounts.acts.isEmpty)
    }

    @Test func anUnfinishedSwitchActsOnNothingForItsToolAndSaysSo() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        harness.accounts.set(.codex, poll(reading("x", 99), reading("y", 10), active: "x"))
        harness.accounts.during("poll claude") { harness.accounts.setUnfinished(.claude) }
        let service = await harness.service()
        await service.pass(.claude)
        await service.pass(.codex)
        #expect(harness.accounts.acts == ["switch codex y plan"])
        #expect(harness.alerts.fed.map(\.outcome?.poll.active) == ["x"])
        #expect(harness.report?.notices.contains { $0.hasPrefix("A claude switch didn't finish") } == true)
        await service.pass(.claude)
        #expect(harness.accounts.calls.contains("recover claude"))
        #expect(harness.accounts.acts == ["switch codex y plan"])
    }

    @Test func usageOnlyNeverActs() async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, movingOff())
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
        #expect(harness.accounts.count("poll claude") == 1)
    }

    @Test func aCreditGoesWithItsFactAndTheWeekTheFinalPollRead() async {
        let harness = Harness(config: #"{"usage_only": false, "automatic_resets": true}"#)
        harness.accounts.set(.claude, poll(reading("a", 99, credits: [credit("g#1", "a")]), active: "a"),
                             poll(reading("a", 100, credits: [credit("g#1", "a")]), active: "a"))
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0"])
        #expect(harness.report?.activity.map(\.action) == [.credit])
    }

    /// A list that names one more credit on every answer can't hold the service in one pass.
    @Test func aCreditFirstListedDuringATrialWaitsForTheNextPass() async {
        let harness = Harness(config: #"{"usage_only": false, "automatic_resets": true}"#)
        func seen(_ ids: String...) -> Poll {
            let credits = ids.enumerated().map { credit($1, "a", days: Double($0 + 1)) }
            return poll(reading("a", 100, credits: credits), active: "a")
        }
        harness.accounts.set(.claude, seen("g#1", "h#1"), seen("g#1", "h#1"), seen("h#1", "i#1"), seen("i#1", "j#1"))
        for id in ["g#1", "h#1", "i#1"] {
            harness.accounts.answer(id, .refused)
        }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0", "credit claude h#1 week 100.0"])
        #expect(harness.accounts.count("poll claude") == 4)
    }

    /// The list may be missing for weeks, so what Burn would do without the credit goes ahead.
    @Test func aCreditTheSecondPollLeavesOutGivesWayToTheNextChoice() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 100, credits: [credit("g#1", "a")]),
                                           reading("p", 100, bills: true), active: "a"),
                             poll(reading("a", 100), reading("p", 100, bills: true), active: "a"))
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude p paid"])
    }

    @Test func aPlanThatRefilledWhileACreditWasRefusedIsUsedBeforePaying() async {
        let harness = Harness(config: everyPower)
        func seen(_ b: Double) -> Poll {
            poll(reading("a", 100, credits: [credit("g#1", "a")]), reading("b", b), reading("p", 100, bills: true), active: "a")
        }
        harness.accounts.set(.claude, seen(100), seen(100), seen(0))
        harness.accounts.answer("g#1", .refused)
        let service = await harness.service()
        await service.pass(.claude)
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0", "switch claude b plan"])
    }

    @Test func aPollThatFailsAfterARefusedCreditEndsThePass() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 100, credits: [credit("g#1", "a")]),
                                           reading("p", 100, bills: true), active: "a"))
        harness.accounts.answer("g#1", .refused)
        harness.accounts.during("credit claude g#1 week 100.0") { harness.accounts.losePoll() }
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0"])
    }

    @Test func aRefusedAccountStaysOutAfterARefusedCredit() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 100, credits: [credit("g#1", "a")]), reading("b", 50),
                                           reading("p", 100, bills: true), active: "a"))
        let refused = ActResult.refused
        harness.accounts.answer("b", refused)
        harness.accounts.answer("g#1", refused)
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan", "credit claude g#1 week 100.0", "switch claude p paid"])
    }

    @Test func aCreditPutOffPaysForNothingInTheSamePass() async {
        let harness = Harness(config: everyPower)
        harness.accounts.set(.claude, poll(reading("a", 100, credits: [credit("g#1", "a")]),
                                           reading("p", 100, bills: true), active: "a"))
        harness.accounts.answer("g#1", .notNow("its week changed"))
        await harness.service().pass(.claude)
        #expect(harness.accounts.acts == ["credit claude g#1 week 100.0"])
    }

    @Test func aCreditConfirmedLaterJoinsTheFeedAndPaidUseGoesAheadWithoutIt() async {
        let harness = Harness(config: everyPower)
        let p = reading("p", 100, bills: true)
        harness.accounts.set(.claude, poll(reading("a", 10, credits: [credit("g#1", "a")]), p, active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        harness.accounts.confirm(credit("g#1", "a"), for: .claude)
        harness.accounts.set(.claude, poll(reading("a", 100), p, active: "a"))   // no answer lists credits again
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude p paid"])
        #expect(harness.report?.activity.map(\.action) == [.switch, .credit])
    }

    // MARK: When a tool polls

    @Test func aTriggerDuringAPollIsKeptAndPollsAfterAMinute() async {
        let harness = Harness(config: usageOnly)
        let service = await harness.service()
        harness.accounts.during("poll claude") { await service.trigger(.claude) }
        await service.pass(.claude)
        harness.clock.advance(30)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 1)
        harness.clock.advance(30)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
    }

    @Test(arguments: [-3_600.0, 3_600]) func onlyAWallClockMovedBackMakesAPollDue(jump: Double) async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, poll(reading("a", 10), active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        harness.clock.jump(jump)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == (jump < 0 ? 2 : 1))
    }

    @Test func failedPollsBackOffAndATriggerStillPollsWithinAMinute() async {
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 10, fresh: false), active: "a"))
        let service = await harness.service()
        for _ in 0..<14 {
            await service.pass(.claude)
            harness.clock.advance(60)
        }
        #expect(harness.accounts.count("poll claude") == 2)   // at 0, then 300; the next waits until 900
        await service.trigger(.claude)
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 3)
    }

    @Test func aHungProviderHoldsUpOnlyItsOwnTool() async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, poll(reading("a", 10), active: "a"))
        let hung = Gate()
        harness.accounts.during("poll antigravity") { await hung.wait() }
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.shown(.claude) != nil }
        #expect(harness.shown(.claude)?.active == "a")
        hung.open()
        running.cancel()
        await running.value
    }

    @Test func aTriggerPollsAMinuteAfterTheLastPollInTheRunningLoop() async {
        let harness = Harness(config: usageOnly)
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.accounts.count("poll claude") == 1 && harness.accounts.count("poll codex") == 1 }
        await service.trigger(.claude)
        harness.clock.advance(60)
        await harness.until { harness.accounts.count("poll claude") == 2 }
        #expect(harness.accounts.count("poll claude") == 2)
        #expect(harness.accounts.count("poll codex") == 1)
        running.cancel()
        await running.value
    }

    @Test func onlyOneServiceRunsAtOnce() async {
        let harness = Harness()
        let first = Task { try? await harness.service().run() }
        await harness.until { harness.accounts.calls.contains("settle claude") }
        await #expect(throws: ApplicationLockError.alreadyRunning) { try await harness.service().run() }
        #expect(harness.logLines.contains { $0.hasPrefix("another Burn holds native-app.lock") })
        first.cancel()
        await first.value
    }

    @Test func aLockThatCantBeOpenedIsNotAnotherBurn() async throws {
        let harness = Harness()
        try FileManager.default.createDirectory(at: harness.app.applicationLock, withIntermediateDirectories: true)
        await #expect(throws: ApplicationLockError.unavailable(EISDIR)) { try await harness.service().run() }
        #expect(harness.logLines.contains { $0.contains("native-app.lock could not be taken: Is a directory") })
        #expect(!harness.logLines.contains { $0.contains("another Burn") })
    }

    // MARK: Report, alerts and log

    @Test func alertsAreJudgedOnceAPassAfterItsActAndNeverOnADroppedPoll() async {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        let service = await harness.service()
        await service.pass(.claude)
        #expect(harness.alerts.fed.map(\.outcome?.state.active) == ["b"])
        harness.accounts.during("poll claude") { harness.accounts.signInSaved() }
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.alerts.fed.count == 1)
    }

    @Test func pendingAlertsAndThePagesSettingsJoinTheReport() async {
        let harness = Harness(config: #"{"usage_only": true, "threshold": 96, "hotkey": "on", "menu_bar": "dials", "chart": "room", "time_zone": "Australia/Perth"}"#)
        let alert = Report.Alert(id: "alert-1", tool: .claude, title: "Sign-in needed", body: "b needs a sign-in")
        harness.alerts.answer([alert])
        harness.accounts.set(.claude, poll(reading("a", 10), active: "a"))
        await harness.service().pass(.claude)
        #expect(harness.report?.alerts == [alert])
        #expect(harness.report?.switchPoint == 96)
        #expect(harness.report?.shortcut == .standard)
        #expect(harness.report?.menuBar == .dials)
        #expect(harness.report?.page == PageSettings(chart: .room))
        #expect(harness.report?.zone == "Australia/Perth")
    }

    @Test func logsOneLinePerChangeOfDecision() async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, movingOff())
        let service = await harness.service()
        await service.pass(.claude)
        harness.clock.advance(300)
        await service.pass(.claude)
        let claude = harness.logLines.filter { $0.contains(" claude ") }
        #expect(claude.count == 1)
        #expect(claude.first?.contains("claude start -> use b; a week 99.0%, b week 50.0%, c week 50.0%") == true)
    }

    @Test func aWaitsShrinkingHoursAreNoNewLine() async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, poll(reading("a", 100, days: 2), reading("b", 100, days: 3), active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        harness.clock.advance(600)
        await service.pass(.claude)
        let claude = harness.logLines.filter { $0.contains(" claude ") }
        #expect(claude.count == 1)
        #expect(claude.first?.contains("-> wait ") == true)
    }

    @Test func anUnreadableConfigActsOnNothingAndKeepsTheLastFigures() async {
        let harness = Harness()
        harness.accounts.set(.claude, poll(reading("a", 10), active: "a"))
        let service = await harness.service()
        await service.pass(.claude)
        let figures = harness.report?.tools
        harness.accounts.set(.claude, movingOff())
        harness.write(config: "{")
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.accounts.acts.isEmpty)
        #expect(harness.report?.tools == figures)
        #expect(harness.report?.notices == [BurnService.unreadableConfig])
    }

    // MARK: Store and restart

    @Test(arguments: [false, true]) func storedReadingsComeBackAfterAStop(unfinished: Bool) async throws {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, poll(reading("a", 40), active: "a"))
        if unfinished { harness.accounts.setUnfinished(.claude) }
        let first = await harness.service()
        try await first.open()
        await first.pass(.claude)
        #expect(await first.stop())
        harness.clock.advance(800)
        harness.accounts.setUnfinished(.claude, false)
        harness.accounts.set(.claude, poll(reading("a", 45), active: "a"))
        let second = await harness.service()
        try await second.open()   // throws while the first still holds the store
        await second.pass(.claude)
        harness.clock.advance(3_000)   // into the next hour
        await second.pass(.claude)
        // Only a reading from before the stop makes the second one say how fast it went.
        #expect(harness.shown(.claude)?.burn.map(\.pace) == (unfinished ? [0] : [5]))
    }

    @Test func paidUseAloneMovesWhoOwnsAnHourAsARestartWould() async throws {
        let harness = Harness(config: usageOnly)
        // Twelve steady hours on `a`, then a dearer hour that a spend-only reading turns into paid use.
        let start = serviceStart.addingTimeInterval(-12 * 3_600), ends = after(3 * 86_400)
        do {
            let store = try Store(harness.paths)
            try store.add((0..<72).map { step in
                Sample(at: start.addingTimeInterval(300 + Double(step) * 600), tool: .claude, account: "a",
                       weekPct: Double(step) * 5 / 6, weekResetsAt: ends, fiveHourPct: nil)
            }, spend: [], quota: [])
            var priced = Dictionary(uniqueKeysWithValues: (0..<12).map {
                (start.addingTimeInterval(Double($0) * 3_600), 5.0)
            })
            priced[serviceStart] = 9
            try store.addWork(usd: priced, read: start..<after(3_600))
        }
        let paid = Reading(account: "a", email: nil, at: serviceStart, windows: [], login: .ok, bills: true, paid: Paid(usd: 6),
                           refusal: nil, credits: nil)
        harness.accounts.set(.claude, poll(reading("a", 60, spend: 0), active: "a"),
                             poll(reading("a", 65, spend: 0), active: "a"),
                             Poll(at: serviceStart, readings: [paid], active: "a"))
        let service = await harness.service()
        try await service.open()
        await service.pass(.claude)
        harness.clock.advance(600)
        await service.pass(.claude)
        let before = await service.work
        harness.clock.advance(300)
        await service.pass(.claude)
        let running = await service.work
        #expect(await service.stop())
        let again = await harness.service()
        try await again.open()
        await again.pass(.claude)
        #expect(before?.hours.last?.account == "a" && running?.hours.last?.usd == 9 && running?.hours.last?.account == nil)
        #expect(await running == again.work)
    }

    /// With another Mac on the plan this one's logs can't say what a point costs, so the budget buys no pace, and is still
    /// shown and warned about.
    @Test(arguments: [12, 9]) func aPayersBudgetRaisesTheIdealPaceOnlyWhenItsPointsWereWorkedHere(loggedHours: Int) async throws {
        func shown(budget: String) async throws -> (Report.ToolReport?, Report.Target?) {
            let harness = Harness(config: #"{"usage_only": false, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "p""#
                + budget + "}")
            try harness.work(hours: loggedHours, account: "p")
            harness.accounts.set(.claude, poll(reading("p", 36, bills: true, spend: 10), active: "p"))
            let service = await harness.service()
            try await service.open()
            await service.pass(.claude)
            #expect(await service.stop())
            return (harness.shown(.claude), harness.alerts.fed.last?.target)
        }
        let isKnown = loggedHours == 12
        let (paid, warned) = try await shown(budget: #", "monthly_budget": 2000, "currency": "USD", "usd_per_currency": 1"#)
        let (plain, _) = try await shown(budget: "")
        #expect(paid?.usedElsewhere == (isKnown ? nil : true))
        #expect((paid?.paidCost != nil) == isKnown)
        let (ideal, without) = (try #require(paid?.ideal), try #require(plain?.ideal))
        #expect(isKnown ? ideal > without : ideal == without)
        #expect(paid?.target?.spent == 10 && warned == paid?.target)
    }

    /// Logs are read off to the side, so a scan may end while an act is under way. The page then shows the logged work the act
    /// was decided on, as it shows its ideal pace, and the next pass takes in the rest.
    @Test func whatTheLogsSayDuringASwitchIsForTheNextPass() async throws {
        let harness = Harness(config: #"{"usage_only": false}"#), start = after(-24 * 3_600)
        do {
            let store = try Store(harness.paths)
            try store.add((0...288).map { step in
                Sample(at: start + Double(step) * 300, tool: .claude, account: "a",
                       weekPct: Double(step) / 3, weekResetsAt: after(3 * 86_400))
            }, spend: [], quota: [])
            let hours = (12..<24).map { (start + Double($0) * 3_600, 4.0) }
            try store.addWork(usd: Dictionary(uniqueKeysWithValues: hours), read: after(-12 * 3_600)..<serviceStart)
        }
        harness.accounts.set(.claude, movingOff())
        harness.accounts.during("switch claude b plan") { [path = harness.paths.db.path] in
            // The hours before turn out to hold no work here.
            var db: OpaquePointer?
            #expect(sqlite3_open(path, &db) == SQLITE_OK)
            for hour in 0..<12 {
                let at = Int((start + Double(hour) * 3_600).timeIntervalSince1970) * 1_000
                #expect(sqlite3_exec(db, "INSERT INTO token_read VALUES ('claude', \(at))", nil, nil, nil) == SQLITE_OK)
            }
            sqlite3_close(db)
        }
        let service = await harness.service()
        try await service.open()
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude b plan"])
        #expect(harness.shown(.claude)?.usedElsewhere == nil && harness.shown(.claude)?.paidCost != nil)
        await service.pass(.claude)
        #expect(harness.shown(.claude)?.usedElsewhere == true && harness.shown(.claude)?.paidCost == nil)
        #expect(await service.stop())
    }

    @Test func aStopBeforeRunOpensNothing() async throws {
        let harness = Harness(config: usageOnly)
        let service = await harness.service()
        #expect(await service.stop())
        try await service.run()
        #expect((try? Store(harness.paths)) != nil)
        #expect(harness.accounts.calls.isEmpty)
    }

    @Test func theFeedSurvivesAStoreThatWillNotOpen() async throws {
        let harness = Harness()
        harness.accounts.set(.claude, movingOff())
        await harness.service().pass(.claude)
        try? FileManager.default.removeItem(at: harness.paths.db)
        try FileManager.default.createDirectory(at: harness.paths.db, withIntermediateDirectories: true)
        let second = await harness.service()
        await #expect(throws: StoreError.self) { try await second.open() }
        await second.pass(.codex)
        #expect(harness.report?.activity.map(\.account) == ["b"])
    }

    /// The report is the feed's only copy, and each version refuses the others' reports.
    @Test(arguments: [2, 4]) func theFeedSurvivesAChangeOfVersion(_ version: Int) async throws {
        let harness = Harness()
        let old = #"{"version": \#(version), "activity": [{"tool": "codex", "action": "credit", "account": "c", "at": 1000}]}"#
        try Data(old.utf8).write(to: harness.paths.report)
        let service = await harness.service()
        try await service.open()
        await service.pass(.codex)
        #expect(harness.report?.activity == [.init(tool: .codex, action: .credit, account: "c", at: Date(timeIntervalSince1970: 1))])
    }

    @Test func onlyToolsWithAccountsAreShownAndNoneSaysWhatToDo() async {
        let harness = Harness()
        let service = await harness.service()
        harness.accounts.set(.claude, poll(active: nil))
        harness.accounts.set(.codex, poll(active: nil))
        harness.accounts.set(.antigravity, poll(active: nil))
        await service.pass(.claude)
        await service.pass(.codex)
        #expect(harness.report?.notices == [], "Antigravity is still to be read")
        await service.pass(.antigravity)
        #expect(harness.report?.tools == [] && harness.report?.notices == ["No accounts yet. Ask your agent to add one."])
        harness.accounts.set(.antigravity, poll(reading("pro", 20), active: nil))
        harness.clock.advance(300)
        await service.pass(.antigravity)
        #expect(harness.report?.tools.map(\.tool) == [.antigravity] && harness.report?.notices == [])
    }

    @Test func aFiveHourOnlyReadingIsStoredWithNoWeek() async throws {
        let harness = Harness(config: usageOnly)
        let window = Window(name: Window.fiveHour, minutes: 300, used: 30, ends: after(3_600))
        let five = Reading(account: "a", email: nil, at: serviceStart, windows: [window], login: .ok, bills: false,
                           paid: nil, refusal: nil, credits: nil)
        harness.accounts.set(.claude, Poll(at: serviceStart, readings: [five], active: "a"))
        let service = await harness.service()
        try await service.open()
        await service.pass(.claude)
        #expect(await service.stop())
        var stored: [Sample] = []
        try Store(harness.paths).eachSample(since: serviceStart - 60) { stored.append($0) }
        #expect(stored.map(\.fiveHourPct) == [30])
        #expect(stored.map(\.weekPct) == [nil])
    }

    @Test(arguments: [true, false]) func tokenLogsAreReadOnlyOnceAReportWasWritten(written: Bool) async throws {
        let harness = Harness(config: usageOnly)
        let logs = harness.home.appending(path: "logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appending(path: "a.jsonl")
        try Data("{}\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: serviceStart], ofItemAtPath: file.path)
        // A folder where the report goes, so writing it fails.
        if !written { try FileManager.default.createDirectory(at: harness.paths.report, withIntermediateDirectories: true) }
        let service = await harness.service(logRoots: [.claude: [logs]])
        try await service.open()
        await service.pass(.claude)
        #expect(await service.stop())
        #expect(try Store(harness.paths).cursors(of: .claude).isEmpty == !written)
    }

    /// Codex moves a session into the archive once it is done with, often before its first read.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEX_HOME"] == nil),
          arguments: [(".claude/projects/p", Tool.claude), (".codex/sessions/2026/12/28", .codex),
                      (".codex/archived_sessions", .codex)])
    func workIsReadWhereverItsToolKeepsIt(folder: String, tool: Tool) async throws {
        let harness = Harness(config: usageOnly)
        let logs = harness.home.appending(path: folder)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appending(path: "a.jsonl")
        try Data("{}\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: serviceStart], ofItemAtPath: file.path)
        let service = await harness.service(logRoots: harness.app.logs)
        try await service.open()
        await service.pass(.claude)
        #expect(await service.stop())
        #expect(try Store(harness.paths).cursors(of: tool).count == 1)
    }

    /// Lines too long to be read stand in for volume: they cost the budget and hold no work.
    @Test(.timeLimit(.minutes(1))) func tokenLogsLeftOverAreReadOnWithARestAndNoHourIsKnownUntilCaughtUp() async throws {
        let harness = Harness(config: usageOnly)
        let logs = harness.home.appending(path: "logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        for name in ["a", "b", "c"] {
            let file = logs.appending(path: name + ".jsonl")
            try (Data(count: 33 << 20) + Data("\n".utf8)).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: serviceStart], ofItemAtPath: file.path)
        }
        let service = await harness.service(logRoots: [.claude: [logs]])
        try await service.open()
        await service.pass(.claude)
        for rest in 1...3 {
            await harness.until { harness.clock.isAwaited(at: BurnService.tokenRest * rest) }
            #expect(await service.work?.read.isEmpty == true)
            harness.clock.advance(2)
        }
        while await service.work?.read[.claude] == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await service.stop())
        #expect(try Store(harness.paths).cursors(of: .claude).map(\.offset) == Array(repeating: (33 << 20) + 1, count: 3))
    }

    // MARK: Admission

    @Test func twoStopsShareOneResultAtTheDeadline() async {
        let harness = Harness(config: usageOnly)
        harness.accounts.set(.claude, poll(reading("a", 10), active: "a"))
        let hung = Gate()
        harness.accounts.during("poll claude") { await hung.wait() }
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.accounts.calls.contains("poll claude") }
        let stops = [Task { await service.stop() }, Task { await service.stop() }]
        await harness.until { harness.clock.isAwaited(at: BurnService.drainLimit) }
        harness.clock.advance(40)
        #expect(await stops[0].value == false)
        #expect(await stops[1].value == false)
        hung.open()
        await running.value
        // The late poll is dropped: nothing shown, fed or saved, and the answer stays.
        #expect(await service.stop() == false)
        #expect(harness.shown(.claude) == nil)
        #expect(harness.alerts.fed.allSatisfy { $0.tool != .claude })
    }

    @Test func anUpdateUnderWayHoldsNothingUpAndAFailedOneIsTriedAgainAMinuteLater() async {
        let harness = Harness(config: usageOnly), under = Gate()
        harness.accounts.during("update") { await under.wait() }
        let service = await harness.service(updateFails: true)
        let running = Task { try? await service.run() }
        await harness.until(every: 1) { under.isHolding }
        #expect(harness.clock.now <= after(70))
        let polls = harness.accounts.count("poll claude")
        await harness.until(every: 30) { harness.accounts.count("poll claude") > polls }
        #expect(harness.accounts.count("poll claude") > polls && harness.accounts.count("update") == 1)
        #expect(await service.admitted { true } == true)
        under.open()
        await harness.until(every: 1) { harness.accounts.count("update") == 2 }
        #expect(harness.logLines.contains { $0.contains("update not installed") })
        await service.stop()
        await running.value
    }
}
