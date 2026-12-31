// What the service makes of the other computers' logged hours. Each is a closure; nothing is sent for real.
@testable import BurnControl
@testable import BurnCore
import Foundation
import os
import Testing

private let studio = "studio.example.com"
private let config = #"{"usage_only": false, "other_computers": "studio.example.com"}"#
private let start = after(-12 * 3_600)

extension Harness {
    /// Twelve hours of a steady three points an hour, with US$4 logged here in each of the first `hours`.
    func work(hours: Int, account: String = "a") throws {
        let store = try Store(paths)
        try store.add((0...144).map { step in
            Sample(at: start + Double(step) * 300, tool: .claude, account: account, weekPct: Double(step) / 4,
                   weekResetsAt: after(3 * 86_400))
        }, spend: [], quota: [])
        let work = (0..<hours).map { (start + Double($0) * 3_600, 4.0) }
        try store.addWork(usd: Dictionary(uniqueKeysWithValues: work), read: start..<serviceStart)
        accounts.set(.claude, poll(reading(account, 36), active: account))
    }

    /// Another computer's word: what `host` answered, or with none, what its `burn share` left here.
    func heard(_ data: Data, from host: String? = nil, at time: Date = serviceStart) throws {
        let hours = folder.hours, file = host.map(hours.answered) ?? hours.told(by: ToldHours(data)?.from)
        try PrivateAtomicFile.write(data, to: file)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
    }

    var hasMine: Bool { FileManager.default.fileExists(atPath: folder.hours.mine.path) }
    func hasTheirs(_ host: String = studio) -> Bool { FileManager.default.fileExists(atPath: folder.hours.answered(by: host).path) }
}

/// Another computer did US$8 in each of the twelve hours, as last said at `time`.
private func theirs(_ computer: String = "00000000000000aa", at time: Date = serviceStart) throws -> Data {
    let first = Int(start.timeIntervalSince1970 / 3_600)
    var hours = LoggedHours()
    hours.read = ["claude": Set(first..<first + 12)]
    hours.rows = (first..<first + 12).map {
        .init(hour: $0, tool: "claude", model: "claude-opus-5-5", input: 2e6, output: 0, cacheRead: 0, cacheWrite: 0, cacheWriteHour: 0)
    }
    return try JSONEncoder().encode(KnownHours(from: computer, own: hours, at: time))
}

private extension Harness {
    /// Open, with its first Claude pass done.
    func opened(askHours: @escaping OtherComputer.Ask = { _, _ in .failed }) async throws -> BurnService {
        let service = await self.service(askHours: askHours)
        try await service.open()
        await service.pass(.claude)
        return service
    }
}

struct SharedHoursServiceTests {
    private final class Asked: Sendable {
        let calls = OSAllocatedUnfairLock(initialState: [(host: String, mine: Data)]())
        var count: Int { calls.withLock { $0.count } }
        func ask(_ answer: OtherComputer.Answer) -> OtherComputer.Ask {
            { host, mine in
                self.calls.withLock { $0.append((host, mine)) }
                return answer
            }
        }
    }

    @Test func anHourCostsTheWorkOfEveryComputer() async throws {
        var cost: [Double] = []
        for others in 0...2 {
            let harness = Harness()
            try harness.work(hours: 12)
            // Named by the others only: what each left here is enough.
            for other in 0..<others { try harness.heard(theirs("00000000000000a\(other)")) }
            let service = try await harness.opened()
            cost.append(try #require(harness.shown(.claude)?.paidCost?.low))
            #expect(await service.stop())
        }
        #expect(abs(cost[1] / cost[0] - 3) < 0.01 && abs(cost[2] / cost[0] - 5) < 0.01)
    }

    /// Points another computer worked for are no longer use from elsewhere.
    @Test func whatAnotherComputerDidIsNotUsedElsewhere() async throws {
        for both in [false, true] {
            let harness = Harness()
            try harness.work(hours: 6)
            if both { try harness.heard(theirs()) }
            let service = try await harness.opened()
            #expect(harness.shown(.claude)?.usedElsewhere == (both ? nil : true) && (harness.shown(.claude)?.paidCost != nil) == both)
            #expect(await service.stop())
        }
    }

    /// Twice an hour, whether it answers or not.
    @Test func itAsksEveryHalfHour() async throws {
        for answer in [OtherComputer.Answer.said(try theirs()), .failed] {
            let harness = Harness(config: config), asked = Asked()
            try harness.work(hours: 12)
            let service = await harness.service(askHours: asked.ask(answer))
            try await service.open()
            var counts: [Int] = []
            for step in 0...12 {
                if step > 0 { harness.clock.advance(300) }
                // Written each time the logs were read, just before it would ask.
                try? FileManager.default.removeItem(at: harness.folder.hours.mine)
                await service.pass(.claude)
                await harness.until { harness.hasMine }
                #expect(harness.hasMine)
                await harness.until { asked.count == 1 + step / 6 }
                counts.append(asked.count)
            }
            #expect(counts == [1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 3])
            #expect(asked.calls.withLock { $0.first?.host } == studio)
            let mine = try #require(asked.calls.withLock { $0.first?.mine })
            guard case .known(let said) = ToldHours(mine) else { Issue.record("not hours"); return }
            #expect(said.from == harness.folder.hours.me && said.computers[said.from]?.hours.rows.count == 12)
            #expect(await service.stop())
        }
    }

    /// Each is asked on its own, and told what the other said: a third computer needs to be named by one of them only.
    @Test func eachComputerNamedIsAskedAndToldOfTheOthers() async throws {
        let harness = Harness(config: #"{"usage_only": false, "other_computers": "studio.example.com,mini.example.com"}"#)
        let asked = Asked(), (first, second) = (try theirs("00000000000000aa"), try theirs("00000000000000bb"))
        try harness.work(hours: 12)
        let service = await harness.service(askHours: { host, mine in
            await asked.ask(.said(host == studio ? first : second))(host, mine)
        })
        try await service.open()
        await service.pass(.claude)
        await harness.until { harness.hasTheirs() && harness.hasTheirs("mini.example.com") }
        #expect(Set(asked.calls.withLock { $0.map(\.host) }) == [studio, "mini.example.com"])
        // Written by the real clock.
        try harness.heard(first, from: studio)
        try harness.heard(second, from: "mini.example.com")
        harness.clock.advance(1_800)
        await service.pass(.claude)
        await harness.until { asked.count == 4 }
        for (host, other) in [(studio, "00000000000000bb"), ("mini.example.com", "00000000000000aa")] {
            let told = try #require(asked.calls.withLock { $0.last { $0.host == host }?.mine })
            guard case .known(let known) = ToldHours(told) else { Issue.record("not hours"); return }
            #expect(Set(known.computers.keys) == [harness.folder.hours.me, other])
        }
        #expect(await service.stop())
    }

    /// Another computer named is asked at once, and what the last one said counts no more, even when it answers late.
    @Test(.timeLimit(.minutes(1))) func anotherComputerNamedStartsAfresh() async throws {
        let harness = Harness(config: config), asked = Asked(), late = Asked(), said = try theirs()
        try harness.work(hours: 12)
        let service = await harness.service(askHours: { host, mine in
            guard host == studio else { return await asked.ask(.failed)(host, mine) }
            _ = await late.ask(.failed)(host, mine)
            while late.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
            return .said(said)
        })
        try await service.open()
        await service.pass(.claude)
        await harness.until { late.count == 1 }
        let alone = try #require(harness.shown(.claude)?.paidCost?.low)
        harness.write(config: #"{"usage_only": false, "other_computers": "mini.example.com"}"#)
        _ = await late.ask(.failed)("", Data())
        await harness.until { harness.hasTheirs() }
        try harness.heard(said, from: studio)
        harness.clock.advance(300)
        await service.pass(.claude)
        await harness.until { asked.count == 1 }
        #expect(asked.calls.withLock { $0.first?.host } == "mini.example.com")
        #expect(harness.shown(.claude)?.paidCost?.low == alone)
        #expect(await service.stop())
    }

    @Test func aComputerThatNamesNoneAndHeardFromNoneSaysNothing() async throws {
        let harness = Harness(), asked = Asked()
        try harness.work(hours: 12)
        let service = try await harness.opened(askHours: asked.ask(.failed))
        #expect(await service.stop())
        #expect(asked.count == 0 && !harness.hasMine)
    }

    /// Once another computer asked, this one's hours are kept ready for the next time.
    @Test func aComputerThatWasAskedKeepsItsHoursReady() async throws {
        let harness = Harness()
        try harness.work(hours: 12)
        try harness.heard(theirs())
        let service = try await harness.opened()
        await harness.until { harness.hasMine }
        guard case .known(let mine) = ToldHours(try Data(contentsOf: harness.folder.hours.mine)) else {
            Issue.record("not hours"); return
        }
        #expect(mine.computers[harness.folder.hours.me]?.hours.rows.count == 12)
        #expect(await service.stop())
    }

    @Test(arguments: [(OtherComputer.Answer.unknown, BurnService.olderBurn), (.said(Data(#"{"format":9}"#.utf8)), BurnService.newerBurn)])
    func aBurnThatCantBeReadIsSaidAndNothingIsGuessed(answer: OtherComputer.Answer, notice: String) async throws {
        let harness = Harness(config: config)
        try harness.work(hours: 12)
        let service = try await harness.opened(askHours: Asked().ask(answer))
        #expect(harness.report?.notices.isEmpty == true && harness.shown(.claude)?.paidCost != nil)
        await harness.until { harness.hasTheirs() }
        try harness.heard(Data(contentsOf: harness.folder.hours.answered(by: studio)), from: studio)
        harness.clock.advance(300)
        await service.pass(.claude)
        #expect(harness.report?.notices == [notice] && harness.shown(.claude)?.paidCost == nil)
        #expect(await service.stop())
    }

    /// A price made before the other computer's Burn changed is not shown beside the word that it can't be told, whichever tool
    /// passes first after it.
    @Test(arguments: [(#"{"format":9}"#, [BurnService.newerBurn]), (#"{"format":0}"#, [BurnService.olderBurn]), ("{", [String]())])
    func noPriceIsShownOnceItCantBeTold(said: String, notices: [String]) async throws {
        let harness = Harness(config: config)
        try harness.work(hours: 12)
        try harness.heard(theirs(), from: studio)
        let service = try await harness.opened()
        #expect(harness.shown(.claude)?.paidCost != nil)
        try harness.heard(Data(said.utf8), from: studio)
        await service.pass(.codex)
        #expect(harness.report?.notices == notices)
        #expect(harness.shown(.claude)?.paidCost == nil && harness.shown(.claude)?.usedElsewhere == nil)
        #expect(await service.stop())
    }

    /// The page never shows what the last computer's hours made of it once another is named, whichever tool passes first.
    @Test func thePriceGoesWithTheComputersNamed() async throws {
        let harness = Harness(config: config)
        try harness.work(hours: 12)
        try harness.heard(theirs(), from: studio)
        let service = try await harness.opened()
        let both = try #require(harness.shown(.claude)?.paidCost?.low)
        harness.write(config: #"{"usage_only": false, "other_computers": "mini.example.com"}"#)
        await service.pass(.codex)
        #expect(harness.report?.notices == [] && harness.shown(.claude) != nil && harness.shown(.claude)?.paidCost == nil)
        await service.pass(.claude)
        #expect(abs(both / (try #require(harness.shown(.claude)?.paidCost?.low)) - 3) < 0.01)
        #expect(await service.stop())
    }

    /// Not heard from since, what it did in these hours isn't known, so nothing is guessed. Gone a week, it did nothing.
    @Test func aComputerGoneForAWeekNoLongerCounts() async throws {
        for (days, counts) in [(6.0, true), (8, false)] {
            let harness = Harness(config: config)
            try harness.work(hours: 12)
            try harness.heard(theirs(at: after(-days * 86_400)), from: studio, at: after(-days * 86_400))
            let service = try await harness.opened()
            #expect((harness.shown(.claude)?.paidCost == nil) == counts, "\(days) days")
            #expect(await service.stop())
        }
    }

    @Test(.timeLimit(.minutes(1))) func aStopNeverWaitsForAnotherComputer() async throws {
        let harness = Harness(config: config), asked = Asked()
        try harness.work(hours: 12)
        let ended = Asked()
        let service = await harness.service(askHours: { host, mine in
            _ = await asked.ask(.failed)(host, mine)
            try? await Task.sleep(for: .seconds(600))
            return await ended.ask(.said(mine))(host, mine)
        })
        try await service.open()
        await service.pass(.claude)
        await harness.until { asked.count == 1 }
        // Cut off, and over before the service is.
        #expect(await service.stop() && ended.count == 1 && !harness.hasTheirs())
    }
}
