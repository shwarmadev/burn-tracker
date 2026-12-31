// Two computers telling each other their readings: scratch stores, and each one's `burn share-readings` called in place of ssh.
import Foundation
import os
import Testing
@testable import BurnControl
@testable import BurnCore

/// A computer with a store of its own. Nothing is sent for real.
final class ScratchComputer: Sendable {
    let paths = BurnPaths(home: FileManager.default.temporaryDirectory.appending(path: "burn-readings-\(UUID().uuidString)"))
    let now: Date
    let answers = OSAllocatedUnfairLock(initialState: 0)
    var readings: SharedReadings { SharedReadings(paths: paths) }

    init(now: Date = serviceStart, _ samples: [Sample] = [], spend: [Spend] = [], quota: [Quota] = []) throws {
        self.now = now
        let store = try Store(paths)
        try store.add(samples, spend: spend, quota: quota)
        store.close()
    }

    /// Its `burn share-readings`, as another computer runs it.
    func answer(_ said: Data) throws -> (code: Int32, output: Data) {
        let input = paths.data.appending(path: UUID().uuidString), output = paths.data.appending(path: UUID().uuidString)
        try said.write(to: input)
        try Data().write(to: output)
        defer { for file in [input, output] { try? FileManager.default.removeItem(at: file) } }
        answers.withLock { $0 += 1 }
        let code = readings.answer(stdin: try FileHandle(forReadingFrom: input), stdout: try FileHandle(forWritingTo: output), now: now)
        return (code, try Data(contentsOf: output))
    }

    /// Reached as over ssh.
    var ask: OtherComputer.Ask {
        { _, said in
            guard let (code, output) = try? self.answer(said) else { return .failed }
            return code == 0 ? .said(output) : .failed
        }
    }

    /// What its service does with what was heard.
    func take() throws {
        let store = try Store(paths), heard = readings.waiting()
        defer { store.close() }
        try store.add(heard: heard.map(\.rows), now: now)
        readings.remove(heard.map(\.file))
    }

    func rows() throws -> [String] { try Self.rows(of: paths, now: now) }

    static func rows(of paths: BurnPaths, now: Date) throws -> [String] {
        let store = try Store(paths)
        defer { store.close() }
        var out: [String] = []
        try store.eachReading(since: .distantPast, spend: { out.append("\($0.at.timeIntervalSince(now)) \($0.account) \($0.paid)") }) {
            out.append("\($0.at.timeIntervalSince(now)) \($0.account) \($0.weekPct ?? -1)")
        }
        try store.eachQuota(since: .distantPast) { out.append("\($0.at.timeIntervalSince(now)) \($0.group) \($0.weekPct)") }
        return out
    }
}

@Suite("Shared readings")
struct SharedReadingsTests {
    static func week(_ hours: Double, _ used: Double) -> Sample {
        Sample(at: after(-hours * 3_600), tool: .claude, account: "a", weekPct: used, weekResetsAt: after(86_400))
    }

    @Test func oneAsksAndBothHoldTheSame() async throws {
        let quota = { Quota(at: after(-$0 * 3_600), group: "Pro", weekPct: 5, weekResetsAt: after(86_400)) }
        let one = try ScratchComputer([Self.week(5, 10), Self.week(2, 12)], quota: [quota(3)])
        let two = try ScratchComputer([Self.week(5, 10), Self.week(4, 11)], spend: [Spend(account: "a", at: after(-60), paid: Paid(usd: 3))], quota: [quota(2)])
        #expect(await one.readings.exchange(with: "two", now: serviceStart, through: two.ask))
        try one.take()
        try two.take()
        #expect(try one.rows() == two.rows())
        #expect(try one.rows().count == 6)
        #expect(one.readings.waiting().isEmpty && two.readings.waiting().isEmpty)
        // Nothing left to say: one question says so.
        two.answers.withLock { $0 = 0 }
        #expect(await one.readings.exchange(with: "two", now: serviceStart, through: two.ask))
        #expect(two.answers.withLock { $0 } == 1 && one.readings.waiting().isEmpty && two.readings.waiting().isEmpty)
    }

    /// Weeks of readings, unlike on each side, and cut off on the way.
    @Test func whatWasCutOffGoesOnTheNextTime() async throws {
        func many(_ offset: Double, _ count: Int) -> [Sample] { (0..<count).map { Self.week(700 - Double($0) / 13 - offset, Double($0 % 90)) } }
        let one = try ScratchComputer(many(0, 9_000)), two = try ScratchComputer(many(0.01, 5_000))
        let before = try one.rows().count + two.rows().count
        let cut = await one.readings.exchange(with: "two", now: serviceStart) { host, said in
            two.answers.withLock { $0 } == 2 ? .failed : await two.ask(host, said)
        }
        #expect(!cut)
        for computer in [one, two] { try computer.take() }
        #expect(try one.rows().count < before)
        #expect(await one.readings.exchange(with: "two", now: serviceStart, through: two.ask))
        for computer in [one, two] { try computer.take() }
        #expect(try one.rows() == two.rows())
        #expect(try one.rows().count == before)
    }

    @Test(arguments: ["", "[]", "{}", #"{"format":1}"#,
                      #"{"format":2,"from":"x","weeks":[],"digests":{},"rows":{"limits":[],"paid":[],"groups":[]},"before":0}"#,
                      #"{"format":1,"from":"x","weeks":[],"digests":{},"rows":{"limits":[{"at":"x"}],"paid":[],"groups":[]},"before":0}"#])
    func whatIsNoneIsRefused(said: String) async throws {
        let one = try ScratchComputer([Self.week(5, 10)])
        #expect(try one.answer(Data(said.utf8)).code == 1)
        #expect(!(await one.readings.exchange(with: "two", now: serviceStart) { _, _ in .said(Data(said.utf8)) }))
        #expect(one.readings.waiting().isEmpty)
    }

    /// Named no more as it answered.
    @Test func whatComesAfterItIsCancelledIsNotKept() async throws {
        let one = try ScratchComputer([Self.week(5, 10)]), two = try ScratchComputer([Self.week(5, 20)]), asked = OSAllocatedUnfairLock(initialState: 0)
        let isWhole = await Task {
            await one.readings.exchange(with: "two", now: serviceStart) { host, said in
                if asked.withLock({ $0 += 1; return $0 }) == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return await two.ask(host, said)
            }
        }.value
        #expect(!isWhole && asked.withLock { $0 } == 2 && one.readings.waiting().isEmpty)
    }

    @Test func aComputerDoesNotTellItself() async throws {
        let one = try ScratchComputer([Self.week(5, 10)])
        #expect(!(await one.readings.exchange(with: "one", now: serviceStart, through: one.ask)))
        for (from, code) in [(ComputerID.of(one.paths.control), 1), ("another", 0)] as [(String, Int32)] {
            let said = #"{"format":1,"from":"\#(from)","weeks":[],"digests":{},"rows":{"limits":[],"paid":[],"groups":[]},"before":0}"#
            #expect(try one.answer(Data(said.utf8)).code == code)
        }
    }

    /// Its pages never go further back: it would go on for ever.
    @Test func anAnswerThatNeverEndsIsLeft() async throws {
        let one = try ScratchComputer([Self.week(5, 10)]), asked = OSAllocatedUnfairLock(initialState: 0)
        let said = Data(#"{"format":1,"from":"x","weeks":[],"digests":{"1":"a"},"rows":{"limits":[],"paid":[],"groups":[]},"before":7}"#.utf8)
        let isDone = await one.readings.exchange(with: "two", now: serviceStart) { _, _ in
            asked.withLock { $0 += 1 }
            return .said(said)
        }
        #expect(!isDone && asked.withLock { $0 } == 3)
    }

    /// Done telling, then starting again, while this one still has pages of its own to tell.
    @Test func anAnswerThatStartsAgainIsLeft() async throws {
        let one = try ScratchComputer((0..<9_000).map { Self.week(700 - Double($0) / 13, Double($0 % 90)) })
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let isDone = await one.readings.exchange(with: "two", now: serviceStart) { _, _ in
            let before = asked.withLock { $0 += 1; return $0 == 3 ? 7 : 0 }
            return .said(Data(#"{"format":1,"from":"x","weeks":[],"digests":{"1":"a"},"rows":{"limits":[],"paid":[],"groups":[]},"before":\#(before)}"#.utf8))
        }
        #expect(!isDone && asked.withLock { $0 } == 3)
    }

    @Test func nothingMoreIsTakenWhileTooMuchWaits() throws {
        let one = try ScratchComputer(), two = try ScratchComputer([Self.week(5, 10)])
        let folder = one.paths.control.appending(path: "readings", directoryHint: .isDirectory)
        for file in 0..<SharedReadings.mostWaiting { try PrivateAtomicFile.write(Data("{}".utf8), to: folder.appending(path: "\(file).json")) }
        let page = String(decoding: try JSONEncoder().encode(ReadingLog(two.paths, now: serviceStart).shared(with: []).page(lackedBy: [:]).rows), as: UTF8.self)
        let said = Data(#"{"format":1,"from":"x","weeks":[],"digests":{},"rows":\#(page),"before":0}"#.utf8)
        #expect(try one.answer(said).code == 1)
        // None of those can be read, so they are let go of.
        #expect(one.readings.waiting().isEmpty)
        #expect(try one.answer(said).code == 0)
        #expect(one.readings.waiting().count == 1)
    }

    @Test func aComputerWithNoStoreAnswersNothing() async throws {
        let none = SharedReadings(paths: BurnPaths(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        #expect(!(await none.exchange(with: "two", now: serviceStart) { _, _ in Issue.record("asked with nothing to say"); return .unknown }))
    }

    @Test func commandLine() {
        guard case .shareReadings = ControlCommand.invocation(from: ["share-readings"]) else { Issue.record("share-readings"); return }
        guard case .badUsage = ControlCommand.invocation(from: ["share-readings", "x"]) else { Issue.record("x"); return }
    }
}

struct SharedReadingsServiceTests {
    private let config = #"{"usage_only": false, "other_computers": "studio.example.com"}"#

    /// Readings of one account every five minutes for twelve hours, those of `minutes` in the hour.
    private func readings(_ minutes: Range<Int>) -> [Sample] {
        let steps = (0...144).filter { minutes.contains($0 * 5 % 60) }
        return steps.map { step -> Sample in
            let used = Double(step * step) / 1_000
            return Sample(at: after(Double(step - 144) * 300), tool: .claude, account: "a", weekPct: used, weekResetsAt: after(259_200))
        }
    }

    /// The whole way: hours, then readings, then both show one history.
    @Test func bothShowOneHistory() async throws {
        let harness = Harness(config: config), other = try ScratchComputer(readings(0..<25))
        let mine = try Store(harness.paths)
        try mine.add(readings(30..<60), spend: [], quota: [])
        mine.close()
        harness.accounts.set(.claude, poll(reading("a", 21), active: "a"))
        let hours = try Self.hours()
        let service = await harness.service(askHours: { _, _ in .said(hours) }, askReadings: other.ask)
        try await service.open()
        await service.pass(.claude)
        let alone = try #require(harness.shown(.claude))
        let heard = SharedReadings(paths: harness.paths)
        await harness.until { !heard.waiting().isEmpty }
        harness.clock.advance(60)
        await service.pass(.codex)
        await service.pass(.claude)
        #expect(heard.waiting().isEmpty)
        let both = try #require(harness.shown(.claude))
        #expect(both.day != alone.day)
        #expect(await service.stop())

        // The other's service, once it took what it heard, works from the same.
        try other.take()
        #expect(try other.rows() == ScratchComputer.rows(of: harness.paths, now: other.now))
    }

    /// Whichever of the two asks, the hours it hears say which readings the other can share.
    @Test(arguments: [(nil, BurnService.olderReadings), (ReadingRows.format + 1, BurnService.newerReadings)], [true, false])
    func aBurnThatCannotShareIsNamed(says: (format: Int?, notice: String), isAsked: Bool) async throws {
        let harness = Harness(config: isAsked ? config : #"{"usage_only": false}"#), asked = OSAllocatedUnfairLock(initialState: 0)
        harness.accounts.set(.claude, poll(reading("a", 21), active: "a"))
        var hours = try #require(JSONSerialization.jsonObject(with: Self.hours()) as? [String: Any])
        #expect(hours["readings"] as? Int == ReadingRows.format)
        hours["readings"] = says.format
        let said = try JSONSerialization.data(withJSONObject: hours)
        if !isAsked { try harness.heard(said) }
        let service = await harness.service(askHours: { _, _ in .said(said) }, askReadings: { _, _ in asked.withLock { $0 += 1 }; return .failed })
        try await service.open()
        await service.pass(.claude)
        if isAsked {
            await harness.until { harness.hasTheirs() }
            try harness.heard(said, from: "studio.example.com")
            await service.pass(.claude)
        }
        #expect(harness.report?.notices == [says.notice])
        #expect(await service.stop())
        #expect(asked.withLock { $0 } == 0)
    }

    /// Not a page more, however much was left to tell it.
    @Test(.timeLimit(.minutes(1))) func aComputerNoLongerNamedIsToldNoMore() async throws {
        let harness = Harness(config: config)
        let isAsked = OSAllocatedUnfairLock(initialState: false), cut = OSAllocatedUnfairLock(initialState: false)
        harness.accounts.set(.claude, poll(reading("a", 21), active: "a"))
        let hours = try Self.hours()
        let service = await harness.service(askHours: { _, _ in .said(hours) }, askReadings: { _, _ in
            isAsked.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(50))
            cut.withLock { $0 = Task.isCancelled }
            return .failed
        })
        try await service.open()
        await service.pass(.claude)
        await harness.until { isAsked.withLock { $0 } }
        harness.write(config: #"{"usage_only": false}"#)
        harness.clock.advance(60)
        await service.pass(.claude)
        await harness.until { cut.withLock { $0 } }
        #expect(cut.withLock { $0 })
        #expect(await service.stop())
    }

    private static func hours() throws -> Data {
        try JSONEncoder().encode(KnownHours(from: "00000000000000aa", own: LoggedHours(), at: serviceStart))
    }
}
