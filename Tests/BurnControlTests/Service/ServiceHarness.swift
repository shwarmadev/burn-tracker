// The service harness: a movable clock and fake accounts in; actions, report, store and log lines out.
@testable import BurnAccounts
@testable import BurnCore
import BurnLogic
import Foundation
import Testing
@testable import BurnControl

let serviceStart = Date(timeIntervalSince1970: 1_800_000_000)

func after(_ seconds: TimeInterval) -> Date { serviceStart.addingTimeInterval(seconds) }

/// An account `used` percent through a week that ends in `days`. Not fresh: the provider's answer failed.
func reading(_ account: String, _ used: Double, days: Double = 3, login: Login = .ok, bills: Bool? = false,
             spend: Double? = nil, refusal: Refusal? = nil, credits: [CreditFact]? = nil, fresh: Bool = true) -> Reading {
    Reading(account: account, email: "\(account)@example.com", at: fresh ? serviceStart : .distantPast,
            windows: [Window(name: Window.week, minutes: 10_080, used: used, ends: after(days * 86_400))],
            login: login, bills: bills, paid: spend.map(Paid.init(usd:)), refusal: refusal, credits: credits)
}

func credit(_ id: String, _ account: String, days: Double = 1) -> CreditFact {
    CreditFact(id: id, account: account, grant: nil, kind: .refill, expires: after(days * 86_400),
               needsFull: false, usable: true)
}

func poll(_ readings: Reading..., active: String?) -> Poll { Poll(at: serviceStart, readings: readings, active: active) }

extension Store {
    /// Claude work worth this many US$, in input tokens at US$4 per 1M, in hours whose logs were all read.
    func addWork(usd work: [Date: Double], read: Range<Date>) throws {
        func at(_ hour: Date) -> Int { Int(hour.timeIntervalSince1970 * 1_000) }
        for hour in stride(from: read.lowerBound, to: read.upperBound, by: 3_600) {
            try exec("INSERT INTO token_read VALUES ('claude', \(at(hour)))")
        }
        for (hour, usd) in work {
            try exec("INSERT INTO token_hours VALUES (\(at(hour)), 'claude', 'claude-opus-5-5', \(usd * 250_000), 0, 0, 0, 0)")
        }
    }
}

/// Sleepers wake when the clock passes them. Every field is touched only under `lock`.
final class TestClock: ServiceClock, @unchecked Sendable {
    private let lock = NSLock()
    private var gone = Duration.zero, wall = serviceStart
    private var sleepers: [UUID: (at: Duration, wake: CheckedContinuation<Void, any Error>)] = [:]

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var now: Date { locked { wall } }
    var elapsed: Duration { locked { gone } }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                let ready = locked {
                    guard gone < deadline, !Task.isCancelled else { return true }
                    sleepers[id] = (deadline, wake)
                    return false
                }
                if ready { Task.isCancelled ? wake.resume(throwing: CancellationError()) : wake.resume() }
            }
        } onCancel: {
            locked { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    /// Whether something sleeps until exactly `deadline`, so a test moves the clock only once it does.
    func isAwaited(at deadline: Duration) -> Bool { locked { sleepers.values.contains { $0.at == deadline } } }

    /// The serve loop is asleep, so a test may move its second on.
    var isAwaitedWithinASecond: Bool { locked { sleepers.values.contains { $0.at <= gone + .seconds(1) } } }

    /// Moves both clocks on.
    func advance(_ seconds: Double) {
        let due = locked {
            gone += .milliseconds(Int(seconds * 1_000))
            wall += seconds
            let due = sleepers.filter { $0.value.at <= gone }
            due.keys.forEach { sleepers.removeValue(forKey: $0) }
            return due.values.map(\.wake)
        }
        due.forEach { $0.resume() }
    }

    /// Moves the wall clock alone, as a time change would.
    func jump(_ seconds: Double) { locked { wall += seconds } }
}

/// Every field is read and written under `lock`, so the fake is safe to share across tasks. Like the real one, a
/// switch raises the generation and goes only from the expected account.
final class FakeAccounts: Accounts, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: TestClock
    private var polls: [Tool: [Poll]] = [:]
    private var answers: [String: [ActResult]] = [:]
    private var settled: [Tool: [CreditFact]] = [:]
    private var unfinished: Set<Tool> = []
    private var unreadable = false
    private var reset = CreditAnswer.done
    private var stamp = 0, last = LastRead(), refusing: (any Error)?
    private var log: [String] = [], bases: [Basis] = []
    private var during: [String: (skip: Int, body: @Sendable () async -> Void)] = [:]

    init(clock: TestClock) { self.clock = clock }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// What the next polls answer, in order; the last one repeats.
    func set(_ tool: Tool, _ answers: Poll...) { locked { polls[tool] = answers } }
    /// Answers for the next acts on `id` (an account or a credit), in order. `.done` once they run out.
    func answer(_ id: String, _ results: ActResult...) { locked { answers[id] = results } }
    func answerReset(_ answer: CreditAnswer) { locked { reset = answer } }
    func confirm(_ credits: CreditFact..., for tool: Tool) { locked { settled[tool] = credits } }
    func setUnfinished(_ tool: Tool, _ isUnfinished: Bool = true) {
        locked { unfinished = isUnfinished ? unfinished.union([tool]) : unfinished.subtracting([tool]) }
    }
    func signInSaved() { locked { stamp += 1 } }
    func stop() {}
    var lastRead: LastRead {
        get { locked { last } }
        set { locked { last = newValue } }
    }
    /// The next switch a person orders throws this.
    func refuse(_ error: any Error) { locked { refusing = error } }
    /// The next poll can't read config.json.
    func losePoll() { locked { unreadable = true } }
    /// Runs once, while the named call is in flight, after `skip` such calls: "poll claude" or "switch claude b plan".
    func during(_ call: String, skip: Int = 0, _ body: @escaping @Sendable () async -> Void) {
        locked { during[call] = (skip, body) }
    }
    /// Every call, in order, the updater's steps among them.
    var calls: [String] { locked { log } }
    /// The switch point each automatic act was decided on.
    var switchPoints: [Double] { locked { bases.map(\.switchPoint) } }
    /// When the limits each automatic act was decided on end.
    var holds: [Date?] { locked { bases.map(\.until) } }
    var acts: [String] { calls.filter { $0.hasPrefix("switch") || $0.hasPrefix("credit") } }
    func count(_ call: String) -> Int { calls.filter { $0 == call }.count }

    func note(_ call: String) async {
        let body: (@Sendable () async -> Void)? = locked {
            log.append(call)
            guard let entry = during[call] else { return nil }
            guard entry.skip == 0 else {
                during[call] = (entry.skip - 1, entry.body)
                return nil
            }
            return during.removeValue(forKey: call)?.body
        }
        await body?()
    }

    private func act(_ id: String, _ call: String) async -> ActResult {
        await note(call)
        return locked { answers[id]?.isEmpty == false ? answers[id]!.removeFirst() : .done }
    }

    /// Fresh rows are stamped when the answer comes back.
    func poll(_ tool: Tool) async -> Poll? {
        await note("poll \(tool.rawValue)")
        let now = clock.now
        return locked {
            guard !unreadable else { unreadable = false; return nil }
            guard let next = polls[tool]?.first else { return Poll(at: now, readings: [], active: nil) }
            if polls[tool]!.count > 1 { polls[tool]!.removeFirst() }
            let rows = next.readings.map { row in
                row.at == .distantPast ? row : Reading(account: row.account, email: row.email, at: now,
                    windows: row.windows, login: row.login, bills: row.bills, paid: row.paid,
                    refusal: row.refusal, credits: row.credits)
            }
            return Poll(at: now, readings: rows, active: next.active, isLoginUnknown: next.isLoginUnknown)
        }
    }
    func switchTo(_ account: String, tool: Tool, mode: Mode, expectActive: String?, basis: Basis) async -> ActResult {
        let active = locked { polls[tool]?.first?.active }
        locked { bases.append(basis) }
        guard active == expectActive, basis.generation == generation else { return .notNow("moved on") }
        let result = await act(account, "switch \(tool.rawValue) \(account) \(mode)")
        if result == .done {
            locked {
                stamp += 1
                polls[tool] = polls[tool]?.map { Poll(at: $0.at, readings: $0.readings, active: account) }
            }
        }
        return result
    }
    func useCredit(_ credit: CreditFact, week: Window?, tool: Tool, basis: Basis) async -> ActResult {
        locked { bases.append(basis) }
        guard basis.generation == generation else { return .notNow("moved on") }
        return await act(credit.id, "credit \(tool.rawValue) \(credit.id) week \(week?.used ?? -1)")
    }
    func settle(_ tool: Tool) async -> [CreditFact] {
        await note("settle \(tool.rawValue)")
        return locked { settled.removeValue(forKey: tool) ?? [] }
    }
    func unfinishedSwitch(_ tool: Tool) -> Bool { locked { unfinished.contains(tool) } }
    func recover(_ tool: Tool) async { await note("recover \(tool.rawValue)") }
    var generation: Int { locked { stamp } }
    func manualSwitch(_ account: String, tool: Tool) async throws {
        await note("order \(tool.rawValue) \(account)")
        if let error = locked({ defer { refusing = nil }; return refusing }) { throw error }
        signInSaved()
    }
    func manualReset(_ account: String, tool: Tool) async -> CreditAnswer {
        await note("order reset \(tool.rawValue) \(account)")
        return locked { reset }
    }
}

struct UpdateFailed: Error {}

/// Holds until opened, for a call a test keeps in flight.
final class Gate: @unchecked Sendable {   // `waiting` and `isOpen` are touched only under `lock`
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { go in
            lock.lock()
            if isOpen { lock.unlock(); go.resume() } else { waiting.append(go); lock.unlock() }
        }
    }
    var opened: Bool { lock.lock(); defer { lock.unlock() }; return isOpen }
    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return !waiting.isEmpty }
    func open() {
        lock.lock()
        isOpen = true
        let all = waiting
        waiting = []
        lock.unlock()
        all.forEach { $0.resume() }
    }
}

/// Notes each call in the accounts' call list.
struct FakeUpdater: Updater {
    let accounts: FakeAccounts
    let fails: Bool

    func update() async throws {
        await accounts.note("update")
        if fails { throw UpdateFailed() }
    }
    func stopAdding() async throws { await accounts.note("stopAdding") }
}

/// What the alerts callback was fed: the tool, what the pass decided and the target.
final class AlertLog: @unchecked Sendable {   // `entries` is touched only under `lock`
    private let lock = NSLock()
    typealias Fed = (tool: Tool, outcome: Outcome?, target: Report.Target?)
    private var entries: [Fed] = []
    private var next: (@Sendable () -> Void)?, pending: [Report.Alert] = []
    func add(_ fed: Fed) {
        lock.lock(); entries.append(fed); let body = next; next = nil
        lock.unlock()
        body?()
    }
    /// What every feed answers from now on.
    func answer(_ alerts: [Report.Alert]) { lock.lock(); pending = alerts; lock.unlock() }
    var answer: [Report.Alert] { lock.lock(); defer { lock.unlock() }; return pending }
    /// Runs once, inside the next feed.
    func onNext(_ body: @escaping @Sendable () -> Void) { lock.lock(); next = body; lock.unlock() }
    var fed: [Fed] { lock.lock(); defer { lock.unlock() }; return entries }
}

struct Harness {
    let home = FileManager.default.temporaryDirectory.appending(path: "burn-service-\(UUID().uuidString)")
    let clock = TestClock()
    let accounts: FakeAccounts
    let alerts = AlertLog()
    let credentials = MemoryClaudeCredentials()
    var paths: BurnPaths { BurnPaths(home: home) }
    /// The account folder, apart from Burn's data folder.
    var app: AppPaths { AppPaths(home: home) }
    var folder: ControlFolder { ControlFolder(home: home) }
    var store: ConfigurationStore { ConfigurationStore(path: app.configuration) }

    init(config: String = #"{"usage_only": false}"#) {
        accounts = FakeAccounts(clock: clock)
        try! FileManager.default.createDirectory(at: paths.data, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: app.support, withIntermediateDirectories: true)
        write(config: config)
    }

    /// `signIn` stands in for the person's part of a Claude sign-in. The simulator brings its own accounts and clock.
    func service(accounts live: (any Accounts)? = nil, clock other: (any ServiceClock)? = nil,
                 updateFails: Bool = false, logRoots: [Tool: [URL]] = [:],
                 askHours: @escaping OtherComputer.Ask = { _, _ in .failed },
                 askReadings: @escaping OtherComputer.Ask = { _, _ in .failed },
                 ops: (any ControlExtension)? = nil, processes: (any CodexProcessReading)? = nil,
                 signIn: (@Sendable (String?) async throws -> ClaudeSignIn)? = nil) async -> BurnService {
        let ops = if let ops { ops } else { await NoControlExtension() }
        let clock = other ?? clock
        return BurnService(
            paths: paths, app: app, accounts: live ?? accounts,
            logins: SavedLogins(app: app, credentials: credentials, claudeAPI: OfflineClaudeAPI(),
                           codexVault: CodexCredentialVault(directory: app.codexCredentials), processes: processes,
                           sleepHold: SleepHold { true }, now: { clock.now }, claudeSignIn: signIn),
            updater: FakeUpdater(accounts: accounts, fails: updateFails), folder: folder, ops: ops, clock: clock,
            logRoots: logRoots, askHours: askHours, askReadings: askReadings, alerts: { [alerts] tool, outcome, target, _ in alerts.add((tool, outcome, target)); return alerts.answer })
    }

    var status: ControlStatus? {
        (try? Data(contentsOf: folder.status)).flatMap { try? JSONDecoder.control.decode(ControlStatus.self, from: $0) }
    }

    func write(config: String) { try! Data(config.utf8).write(to: app.configuration) }

    func shown(_ tool: Tool) -> Report.ToolReport? { (try? Report.read(paths.report))?.tools.first { $0.tool == tool } }
    var report: Report? { try? Report.read(paths.report) }
    var logLines: [String] {
        ((try? String(contentsOf: paths.serviceLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Lets the service's tasks run until `done` holds. Giving up is a failure, never a slow pass.
    func until(isolation: isolated (any Actor)? = #isolation, at place: SourceLocation = #_sourceLocation,
               _ done: () -> Bool) async {
        for _ in 0..<2_000 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("what this waits for never came", sourceLocation: place)
    }

    /// The same, moving the clock on by `seconds` each time the serve loop sleeps.
    func until(every seconds: Double, at place: SourceLocation = #_sourceLocation, _ done: () -> Bool) async {
        await until(at: place) {
            if done() { return true }
            if clock.isAwaitedWithinASecond { clock.advance(seconds) }
            return false
        }
    }
}
