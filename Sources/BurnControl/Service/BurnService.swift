import BurnAccounts
import BurnCore
import BurnLogic
import Foundation

/// Burn's one loop per tool, and the only path from a reading to an action. Each pass of a tool settles, polls when
/// due, decides, acts at most once on a fresh whole picture, and rebuilds the report from every tool's last part.
public actor BurnService {
    /// A poll every 5 minutes, doubled per failed poll in a row, up to an hour. A trigger or a dropped poll brings the
    /// next to a minute after the last; an act that didn't go through, to a minute doubled per try at it, up to 5.
    static let minute: Duration = .seconds(60), pollEvery: Duration = .seconds(300), shareEvery: Duration = .seconds(1_800)
    static let pollAtMost: Duration = .seconds(3_600), actWaitAtMost: Duration = .seconds(300)
    /// A stop waits this long for work in flight: longer than `ClaudeResetClient.limit`, inside `Setup.exitTimeOut`.
    static let drainLimit: Duration = .seconds(40)
    /// The rest between two reads of the token logs while more is left.
    static let tokenRest: Duration = .seconds(2)
    /// A command waits this long for a pass already running, then answers busy.
    static let holdLimit: Duration = .seconds(120)
    static let unreadableConfig = "Burn can't read its settings, so it does nothing until they read again."
    static let olderBurn = "Update Burn on your other computers: until then Burn can't tell what paid usage would cost."
    static let newerBurn = "Another of your computers has a newer Burn. Update this one: until then Burn can't tell what paid usage would cost."
    static let olderReadings = "Update Burn on your other computers: until then each shows its own numbers."
    static let newerReadings = "Another of your computers has a newer Burn. Update this one: until then each shows its own numbers."
    static let noAccounts = "No accounts yet. Ask your agent to add one."

    private struct Part {
        var builder: StateBuilder
        var poll: Poll?
        /// When the last poll began, and when the next falls due.
        var polled: Duration?, due = Duration.zero
        var failedPolls = 0
        /// Misses in a row at the act wanted when the last one failed.
        var missed = 0, missedAct: Action?
        /// A pass is running; a command holds the tool, so the loop starts none.
        var passing = false, held = false
        /// When a poll last read the tool, on the wall clock.
        var read: Date?
        /// `shown`: what the last pass decided, said in the zone asked for. `pricedWith`: the other computers named then.
        var shown: ((TimeZone) -> Report.ToolReport)?, pricedWith: [String]?, line: DecisionLine?, alerts: [Report.Alert] = []
        var wake: CheckedContinuation<Void, Never>?

        mutating func soon(_ wait: Duration) { due = min(due, (polled ?? .zero) + wait) }
    }

    let paths: BurnPaths, app: AppPaths, folder: ControlFolder
    let accounts: any Accounts, logins: SavedLogins, ops: any ControlExtension, clock: any ServiceClock
    let configuration: ConfigurationStore, blockNotes: ClaudeBlockNotesFile
    let updater: any Updater
    private let logRoots: [Tool: [URL]]
    private let askHours: OtherComputer.Ask, askReadings: OtherComputer.Ask, readings: SharedReadings
    /// Fed each pass that took a poll: what it decided, the paid target and the settings. Answers the tool's
    /// pending alerts.
    private let alerting: @Sendable (Tool, Outcome?, Report.Target?, BurnConfiguration?) async -> [Report.Alert]
    private var parts = Dictionary(uniqueKeysWithValues: Tool.allCases.map { ($0, Part(builder: StateBuilder(tool: $0))) })
    private var store: Store?
    /// The settings as last read, nil while they can't be: what the report, its target and its notice show.
    private(set) var settings: BurnConfiguration?
    /// When each other computer was last asked, the asking under way, and those that didn't answer.
    private var asked: [String: Duration] = [:], asking: [String: Task<Void, Never>] = [:], away: Set<String> = []
    /// Those with which sharing readings was last cut short.
    private var cutShort: Set<String> = []
    private var pruned: Duration?, tokensRead: Duration?
    private(set) var readingTokens = false
    /// As last written; nil until the first.
    private var report: Report?
    private var activity: [Report.Activity] = []
    /// A stop came: nothing new starts, for good.
    private(set) var stopping = false
    /// The one request being served, and what ends its wait while a person signs in.
    var serving: ControlRequest?, cancelSignIn: (@Sendable () -> Void)?
    /// The Claude accounts whose saved login refused a switch a person ordered, in lower case, each until a new login
    /// is saved for it, a switch to it works, or it leaves Burn.
    var refusedClaude: Set<String> = []
    /// What status.json last said and when, and what it says that no poll reads.
    var written: (status: ControlStatus, at: Date)?, host = HostStatus()
    /// The watch-only setting the extension last heard, and its word still on the way.
    var usageOnlyTold = true
    private var telling: Task<Void, Never>?
    let started: Date
    private var updateLooked: Duration
    private var updating = false
    private(set) var inFlight = 0
    /// The stop's one answer, kept for good once the store is closed.
    private var stopped: Bool?
    private var idle: CheckedContinuation<Bool, Never>?, draining: Task<Bool, Never>?

    init(paths: BurnPaths, app: AppPaths, accounts: any Accounts, logins: SavedLogins, updater: any Updater,
         folder: ControlFolder, ops: any ControlExtension, clock: any ServiceClock, logRoots: [Tool: [URL]],
         askHours: @escaping OtherComputer.Ask, askReadings: @escaping OtherComputer.Ask,
         alerts: @escaping @Sendable (Tool, Outcome?, Report.Target?, BurnConfiguration?) async -> [Report.Alert]) {
        (self.paths, self.app, self.folder) = (paths, app, folder)
        (self.accounts, self.logins, self.ops, self.clock) = (accounts, logins, ops, clock)
        (self.updater, self.logRoots, alerting) = (updater, logRoots, alerts)
        (self.askHours, self.askReadings, readings) = (askHours, askReadings, SharedReadings(paths: paths))
        (configuration, blockNotes) = (logins.configuration, logins.blockNotes)
        (started, updateLooked) = (clock.now, clock.elapsed)
    }

    /// Holds `native-app.lock` for its whole life, so only one service ever acts on these logins. Cancelling it stops
    /// at once, without waiting for a tool stuck in its provider.
    /// `beside` runs with the loops, never before the lock is held. Throws only when it can't be taken:
    /// `ApplicationLockError.alreadyRunning` when another Burn holds it.
    public func run(beside: @escaping @Sendable () async -> Void = {}) async throws {
        let lock: ApplicationLock
        do { lock = try ApplicationLock.acquire(at: app.applicationLock) } catch {
            append(error as? ApplicationLockError == .alreadyRunning ? "another Burn holds native-app.lock"
                : "native-app.lock could not be taken: \(error.localizedDescription)")
            throw error
        }
        defer { lock.release() }
        // A stop that came first leaves nothing to open.
        guard !stopping else { return }
        // Without its store Burn still reads, switches and answers; only history is missing.
        do { try open() } catch { append("the store did not open: \(error)") }
        await prepareRequests()
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { others in
                others.addTask { await self.serveRequests() }
                others.addTask { await beside() }
                await withTaskGroup(of: Void.self) { tools in
                    for tool in Tool.allCases { tools.addTask { await self.loop(tool) } }
                }
                // Only a stop ends the tools' loops, so the others need not sleep out their second.
                others.cancelAll()
            }
        } onCancel: { Task { await self.stop() } }
        await Task { _ = await self.stop() }.value
    }

    /// Opens the store and replays what it kept, so history, pace and the feed survive a restart.
    func open() throws {
        // First: the feed is only in the report, and the next one written replaces it whether or not the store opens.
        activity = Report.activity(paths.report)
        let opened = try Store(paths)
        for (tool, builder) in try built(from: opened) { parts[tool]!.builder = builder }
        store = opened
    }

    /// Each tool as the stored readings alone say.
    private func built(from store: Store) throws -> [Tool: StateBuilder] {
        var builders = Dictionary(uniqueKeysWithValues: Tool.allCases.map { ($0, StateBuilder(tool: $0)) })
        let since = clock.now - Store.keep
        // Only Claude reports paid use.
        try store.eachReading(since: since, spend: { builders[.claude]!.take($0) }, sample: { builders[$0.tool]!.take($0) })
        try store.eachQuota(since: since) { builders[.antigravity]!.take($0) }
        return builders
    }

    /// Stores what other computers read and works every tool's history out again from all of it, as theirs do. Between passes
    /// only: one under way decides on the history it began with. What can't be stored now waits.
    private func takeReadings() {
        guard let store, !parts.values.contains(where: \.passing) else { return }
        let heard = readings.waiting()
        guard !heard.isEmpty else { return }
        do {
            try store.add(heard: heard.map(\.rows), now: clock.now)
            for (tool, builder) in try built(from: store) { parts[tool]!.builder.takeHistory(of: builder) }
            readings.remove(heard.map(\.file))
        } catch { append("other computers' readings not stored: \(error)") }
    }

    /// Brings the tool's next poll, or every tool's, to a minute after its last.
    public func trigger(_ tool: Tool? = nil) {
        for tool in tool.map({ [$0] }) ?? Tool.allCases {
            parts[tool]!.soon(Self.minute)
            wake(tool)
        }
    }

    /// Stops for good: no new work, and what is in flight finishes, all within `drainLimit`, then the store closes.
    /// Every caller gets the one answer.
    @discardableResult
    public func stop() async -> Bool {
        let finished = await close()
        ops.cancelTasks()
        // Only over a status of its own: without the lock, the file is another Burn's.
        if written != nil { await writeStatus() }
        return finished
    }

    /// Looks once a minute for a build brew brought, so `brew upgrade` moves Burn by itself. The job this starts stops
    /// this process as any setup does, with SIGTERM, so work goes on until then and drains.
    func lookForUpdate() {
        guard !updating, serving == nil, admits, clock.elapsed - updateLooked >= Self.minute else { return }
        updateLooked = clock.elapsed
        updating = true
        Task {
            defer { updating = false }
            do { try await updater.update() } catch { append("update not installed: \((error as? SetupRefusal)?.message ?? "\(error)")") }
        }
    }

    /// Keeps the loop off these tools and waits for a pass already running, so an act a person orders runs alone.
    /// False when that pass outlasts `holdLimit` or the service stops. Always `release` after.
    func hold(_ tools: [Tool]) async -> Bool {
        keepOff(tools)
        let deadline = clock.elapsed + Self.holdLimit
        while tools.contains(where: { parts[$0]!.passing }) {
            guard clock.elapsed < deadline, !stopping else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return !stopping
    }

    /// The loop starts no new pass of these tools; one already running goes on.
    func keepOff(_ tools: [Tool]) { for tool in tools { parts[tool]!.held = true } }

    func release(_ tools: [Tool]) {
        for tool in tools {
            parts[tool]!.held = false
            wake(tool)
        }
    }

    /// Every one of these tools polls on its next pass.
    func makeDue(_ tools: [Tool]) { for tool in tools { parts[tool]!.due = clock.elapsed } }

    /// The alerts waiting now, when they changed between polls: another computer's came, or the menu app showed one.
    func show(_ alerts: [Report.Alert]) {
        guard report != nil, stopped == nil, alerts != Tool.allCases.flatMap({ parts[$0]!.alerts }) else { return }
        for tool in Tool.allCases { parts[tool]!.alerts = alerts.filter { $0.tool == tool } }
        writeReport()
    }

    /// Settings that can't be read allow nothing.
    var usageOnly: Bool { settings?.switching != true }

    /// A change of it reaches the extension at once, each after the one before, and brings the next pass sooner.
    func tellUsageOnly() {
        guard usageOnly != usageOnlyTold else { return }
        usageOnlyTold = usageOnly
        telling = Task { [before = telling, usageOnly = usageOnly] in
            await before?.value
            _ = await admitted { await ops.usageOnlyChanged(usageOnly) }
        }
        trigger()
    }

    func isPassing(_ tool: Tool) -> Bool { parts[tool]!.passing }
    /// The tool's last poll, and since when it has gone unread: its last good read, or the service's start.
    func lastPoll(_ tool: Tool) -> (poll: Poll?, readAt: Date?) { (parts[tool]!.poll, parts[tool]!.read) }

    /// Cancelling `run()` counts as a stop, so a pass it cancels starts nothing new.
    var admits: Bool { !stopping && !Task.isCancelled }

    /// Runs `body` as admitted work, which a stop waits for; nil once one came.
    func admitted<T: Sendable>(_ body: () async -> T) async -> T? {
        guard !stopping else { return nil }
        inFlight += 1
        defer { finish() }
        return await body()
    }

    /// A pass every minute on a fixed deadline, and sooner when the tool's next poll falls due.
    private func loop(_ tool: Tool) async {
        var minute = clock.elapsed
        while admits {
            guard !parts[tool]!.held else {
                await nap(tool, until: nil)
                continue
            }
            _ = await admitted { await pass(tool) }
            while minute <= clock.elapsed { minute += Self.minute }
            while admits, !parts[tool]!.held, clock.elapsed < min(minute, parts[tool]!.due) {
                await nap(tool, until: min(minute, parts[tool]!.due))
            }
        }
    }

    /// One generation for the whole pass: if a sign-in or switch moves it, the pass orders nothing. False when it did
    /// not run: another pass of the tool still does, or the service is closing. Without `acts` it orders nothing new and
    /// leaves that to the next, but still records what came of earlier requests.
    @discardableResult
    func pass(_ tool: Tool, acts: Bool = true) async -> Bool {
        guard !parts[tool]!.passing, !stopping else { return false }
        takeReadings()
        parts[tool]!.passing = true
        defer { parts[tool]!.passing = false }
        let generation = accounts.generation
        if accounts.unfinishedSwitch(tool) {
            await accounts.recover(tool)
        } else {
            for credit in await accounts.settle(tool) {
                parts[tool]!.builder.used(credit: credit.id)
                recordDone(.credit(id: credit.id, account: credit.account), tool: tool)
            }
        }
        readSettings()
        tellUsageOnly()
        await telling?.value
        let due = clock.elapsed >= parts[tool]!.due || parts[tool]!.poll.map { $0.at > clock.now } == true
        let took = admits && due ? await poll(tool, generation: generation) != nil : false
        let outcome = await act(tool, generation: generation, took: took && acts)
        if !acts { parts[tool]!.soon(Self.minute) }
        if took {
            parts[tool]!.alerts = await alerting(tool, outcome, target(for: tool), settings)
        }
        if tool != .antigravity {
            host = await logins.look(after: host, restarts: await ops.codexRestartHosts, now: clock.now)
        }
        // The login moved since the poll, by this pass's own switch or by a sign-in: the next look comes in a minute,
        // as after a dropped poll.
        if accounts.generation != generation { parts[tool]!.soon(Self.minute) }
        // A pass that comes back after the store closed publishes nothing.
        guard stopped == nil else { return true }
        if let outcome { show(tool, outcome) }
        writeReport()
        if took, let report { await ops.didPoll(tool, report, accounts.lastRead) }
        guard stopped == nil else { return true }
        if tool == .claude { blockNotes.compactIfNeeded(now: clock.now) }
        prune()
        readTokens()
        return true
    }

    /// Taken only at the pass's generation, with the unfinished marker unchanged and the store open; else dropped. A
    /// taken poll is saved, then the settings read again, so its alerts and its report share one target.
    private func poll(_ tool: Tool, generation: Int) async -> Poll? {
        let unfinished = accounts.unfinishedSwitch(tool)
        let wait = min(Self.pollEvery * (1 << min(parts[tool]!.failedPolls, 4)), Self.pollAtMost)
        (parts[tool]!.polled, parts[tool]!.due) = (clock.elapsed, clock.elapsed + wait)
        let answer = await accounts.poll(tool)
        guard let poll = answer, stopped == nil, accounts.generation == generation,
              accounts.unfinishedSwitch(tool) == unfinished else {
            parts[tool]!.soon(Self.minute)
            return nil
        }
        // Failed: it named accounts and read none of them afresh.
        let read = poll.readings.isEmpty || poll.readings.contains { $0.at >= poll.at }
        parts[tool]!.failedPolls = read ? 0 : parts[tool]!.failedPolls + 1
        if read {
            parts[tool]!.soon(Self.pollEvery)
            parts[tool]!.read = poll.at
        }
        parts[tool]!.poll = poll
        if let rows = parts[tool]!.builder.take(poll, unfinished: unfinished, now: clock.now) { save(rows) }
        readSettings()
        return poll
    }

    /// The standing decision; after a poll taken, if it wants an act, a trial on a second poll. Each turn rereads the
    /// settings and decides on both pictures, acting only when both want the same act and it rests on the second poll.
    /// A credit the poll didn't list is left out for the whole trial, as is what was refused for certain. After a
    /// refusal the trial goes on from a new poll: what is chosen in its place must never rest on an older picture. A
    /// credit first listed since the trial began waits for the next pass, so the trial always ends.
    private func act(_ tool: Tool, generation: Int, took: Bool) async -> Outcome? {
        guard let settings, let last = parts[tool]!.poll else { return nil }
        var one = parts[tool]!.builder
        let unfinished = accounts.unfinishedSwitch(tool)
        let standing = decide(one, poll: last, settings: settings, unfinished: unfinished)
        guard took, standing.action != nil, tool != .antigravity, settings.switching, !unfinished,
              admits, var poll = await self.poll(tool, generation: generation) else { return standing }
        let offered = Set(poll.readings.flatMap { $0.credits ?? [] }.map(\.id))
        var two = parts[tool]!.builder, out: [Action] = []
        defer { parts[tool]!.builder = two }
        while true {
            guard let settings = readSettings() else { return missed(tool, standing) }
            let first = decide(one, poll: poll, settings: settings), latest = decide(two, poll: poll, settings: settings)
            guard accounts.generation == generation else { return latest }
            guard let action = latest.action, action == first.action, action.rests(on: poll),
                  settings.switching, admits, !accounts.unfinishedSwitch(tool) else { return missed(tool, latest) }
            let result: ActResult
            let basis = Basis(generation: generation, switchPoint: settings.threshold, until: action.holds(on: poll))
            switch action {
            case .credit(let id, let account):
                guard poll.readings.contains(where: { $0.account == account && $0.credits != nil }) else {
                    out.append(action)
                    one.exclude(action)
                    two.exclude(action)
                    continue
                }
                guard offered.contains(id) else { return missed(tool, latest) }
                let chosen = two.credit(id)!
                result = await accounts.useCredit(chosen.fact, week: chosen.week, tool: tool, basis: basis)
            case .switchTo(let account, let mode):
                result = await accounts.switchTo(account, tool: tool, mode: mode, expectActive: poll.active,
                                                 basis: basis)
            }
            switch result {
            case .refused:
                out.append(action)
                two.exclude(action)
                one = two
                guard let newer = await self.poll(tool, generation: generation) else { return missed(tool, latest) }
                (poll, two) = (newer, parts[tool]!.builder)
                out.forEach { two.exclude($0) }
            case .notNow:
                // Stopped by a sign-in: the pass ends as any it catches, and nothing failed.
                return accounts.generation == generation ? missed(tool, latest) : latest
            default:
                if result == .done {
                    switch action {
                    case .switchTo(let account, _): two.moved(to: account)
                    case .credit(let id, _): two.used(credit: id)
                    }
                    recordDone(action, tool: tool)
                }
                (parts[tool]!.missed, parts[tool]!.missedAct) = (0, nil)
                parts[tool]!.soon(Self.minute)
                // On the same logged work: what they gained since is for the next pass, not for a decision already made.
                var after = decide(two, poll: poll, settings: settings, work: latest.work)
                (after.decision, after.otherComputers) = (latest.decision, latest.otherComputers)
                return after
            }
        }
    }

    /// Who the last poll would have Burn switch to next; nil when it would stay, or may not switch.
    func nextSwitch(_ tool: Tool) -> String? {
        guard let settings, settings.switching, let poll = parts[tool]!.poll,
              case .switchTo(let next, _) = decide(parts[tool]!.builder, poll: poll, settings: settings).action else { return nil }
        return poll.readings.first { $0.account == next }?.email ?? next
    }

    private func decide(_ builder: StateBuilder, poll: Poll, settings: BurnConfiguration, unfinished: Bool = false) -> Outcome {
        decide(builder, poll: poll, settings: settings, unfinished: unfinished, work: work)
    }

    private func decide(_ builder: StateBuilder, poll: Poll, settings: BurnConfiguration, unfinished: Bool = false, work: LoggedWork?) -> Outcome {
        let state = builder.state(config: settings, monthSpend: monthSpent(settings), work: work, unfinished: unfinished,
                                  now: clock.now)
        return Outcome(state: state, decision: Decision(state), poll: poll, work: work, otherComputers: otherComputers)
    }

    /// Replaces the one settings value; nil while config.json can't be read.
    @discardableResult func readSettings() -> BurnConfiguration? {
        settings = try? configuration.load()
        // One no longer named is told nothing more.
        for (host, asked) in asking where otherComputers?.contains(host) != true { asked.cancel() }
        return settings
    }

    /// The work the logs hold, for what it costs: every computer's when there are others. Nil when the store can't say, or
    /// what another said can't be read.
    var work: LoggedWork? {
        switch otherLogs() {
        case nil: try? store?.work()
        case .hours(let hours): try? store?.work(with: hours)
        case .older, .newer, .unreadable: nil
        }
    }

    private var otherComputers: [String]? { settings?.hosts }

    private func otherLogs() -> OtherLogs? { folder.hours.others(hosts: otherComputers ?? [], now: clock.now) }

    private func monthSpent(_ settings: BurnConfiguration) -> Double? {
        try? store?.monthSpend(now: clock.now) { PaidBudget.usd(per: $0, settings.paidBudget) }
    }

    private func target(for tool: Tool) -> Report.Target? {
        settings.flatMap { $0.target(for: tool, spent: monthSpent($0), now: clock.now) }
    }

    /// Charged to the act wanted when it failed: a different one starts again at a minute.
    private func missed(_ tool: Tool, _ outcome: Outcome) -> Outcome {
        if outcome.action != parts[tool]!.missedAct { (parts[tool]!.missed, parts[tool]!.missedAct) = (0, outcome.action) }
        parts[tool]!.missed += 1
        parts[tool]!.soon(min(Self.minute * (1 << min(parts[tool]!.missed - 1, 3)), Self.actWaitAtMost))
        return outcome
    }

    /// A confirmed act joins the feed.
    func recordDone(_ action: Action, tool: Tool) {
        switch action {
        case .switchTo(let account, _):
            addActivity(Report.Activity(tool: tool, action: .switch, account: account, at: clock.now))
        case .credit(_, let account):
            addActivity(Report.Activity(tool: tool, action: .credit, account: account, at: clock.now))
        }
    }

    func addActivity(_ entry: Report.Activity) { activity = Array(([entry] + activity).prefix(20)) }

    /// The zone for the days and times shown: the one in the settings, else this Mac's.
    private var zone: TimeZone { settings?.timeZone ?? .current }

    private func show(_ tool: Tool, _ outcome: Outcome) {
        let builder = parts[tool]!.builder, state = outcome.state
        let needs = ControlStatus.NeedsSignIn(accounts.lastRead)
        let needsSignIn = tool == .claude ? needs?.claude : tool == .codex ? needs?.codex : nil
        let now = clock.now
        parts[tool]!.shown = {
            ReportBuilder.tool(builder, state: state, decision: outcome.decision, work: outcome.work,
                               needsSignIn: Set(needsSignIn ?? []), zone: $0, now: now)
        }
        parts[tool]!.pricedWith = outcome.otherComputers
        let line = DecisionLine(outcome.decision, poll: outcome.poll)
        if let text = line.text(after: parts[tool]!.line, tool: tool, now: clock.now) { append(text) }
        parts[tool]!.line = line
    }

    /// The settings, zone, target, notices and alerts as they are at writing, whichever pass last showed each tool.
    private func writeReport() {
        let unfinished = Tool.allCases.filter { accounts.unfinishedSwitch($0) }.map {
            "A \($0.rawValue) switch didn't finish, so Burn changes nothing for \($0.rawValue) until it does."
        }
        // A tool with no accounts has nothing to show.
        let shown = Tool.allCases.compactMap { parts[$0]!.shown?(zone) }, tools = shown.filter { !$0.accounts.isEmpty }
        let (isPriced, other) = switch otherLogs() {
        case .older: (false, [Self.olderBurn])
        case .newer: (false, [Self.newerBurn])
        case .unreadable: (false, [])
        case .hours, nil: (true, apart)
        }
        let none = shown.count == Tool.allCases.count && tools.isEmpty ? [Self.noAccounts] : []
        var report = Report(writtenAt: clock.now, zone: zone.identifier,
                            tools: tools, activity: activity,
                            notices: (settings == nil ? [Self.unreadableConfig] : none) + unfinished + other,
                            alerts: Tool.allCases.flatMap { parts[$0]!.alerts })
        if let settings {
            (report.switchPoint, report.shortcut) = (settings.threshold, settings.shortcut)
            (report.menuBar, report.page) = (settings.menuBar, settings.page)
        }
        for index in report.tools.indices {
            report.tools[index].target = target(for: report.tools[index].tool)
            // What a tool's last pass made of the work of computers that aren't the ones named now, or can't be read now, is gone.
            if !isPriced || parts[report.tools[index].tool]!.pricedWith != otherComputers {
                (report.tools[index].paidCost, report.tools[index].usedElsewhere) = (nil, nil)
            }
            guard report.tools[index].tool == .codex else { continue }
            (report.tools[index].reopen, report.tools[index].startAgain) = (host.reopen.reopen, host.reopen.startAgain)
        }
        do {
            try report.write(paths.report)
            self.report = report
        } catch { append("report not written: \(error)") }
    }

    /// Why this computer's numbers may not be another's.
    private var apart: [String] {
        let formats = folder.hours.readings(hosts: otherComputers ?? [], now: clock.now)
        return formats.contains { $0 < ReadingRows.format } ? [Self.olderReadings]
            : formats.contains { $0 > ReadingRows.format } ? [Self.newerReadings] : []
    }

    private func save(_ rows: PollRows) {
        do { try store?.add(rows.samples, spend: rows.spend, quota: rows.quota) } catch { append("readings not stored: \(error)") }
    }

    private func prune() {
        guard let store, pruned.map({ clock.elapsed - $0 >= .seconds(86_400) }) ?? true else { return }
        pruned = clock.elapsed
        do { try store.prune(now: clock.now) } catch { append("the store did not prune: \(error)") }
        folder.hours.prune(now: clock.now)
    }

    /// As often as a poll, after a report was written, off the actor at low priority so a pass never waits for the files.
    /// While more is left it reads on, with a rest between, so a busy week catches up in minutes. In flight but for the
    /// rests, so a drain waits for what can still be saved.
    private func readTokens() {
        guard report != nil, !readingTokens, admits, store != nil,
              tokensRead.map({ clock.elapsed - $0 >= Self.pollEvery }) ?? true else { return }
        (tokensRead, readingTokens, inFlight) = (clock.elapsed, true, inFlight + 1)
        Task.detached(priority: .background) { [clock, logRoots] in
            tools: for (tool, roots) in logRoots {
                guard var scan = await self.scan(tool, roots: roots) else { break }
                scan.list(now: clock.now)
                while scan.read() {
                    guard await self.restFromTokens() else { break tools }
                }
                await self.saveTokens(scan)
            }
            await self.endTokens()
        }
    }

    private func scan(_ tool: Tool, roots: [URL]) -> TokenScan? {
        do { return try store?.scan(tool, roots: roots) } catch {
            append("token logs not read: \(error)")
            return nil
        }
    }

    /// Whether to go on after it.
    private func restFromTokens() async -> Bool {
        finish()
        try? await clock.sleep(until: clock.elapsed + Self.tokenRest)
        inFlight += 1
        return admits
    }

    private func saveTokens(_ scan: TokenScan) {
        if !scan.isWhole { append("some \(scan.tool.rawValue) token logs could not be read") }
        do { try store?.save(scan) } catch { append("token logs not saved: \(error)") }
    }

    private func endTokens() {
        readingTokens = false
        shareHours()
        finish()
    }

    /// Tells each other computer what this one knows and hears what it knows back, now and then and whether it answers or
    /// not: the hours it logged, then readings. Only one of any two needs to name the other.
    private func shareHours() {
        let hosts = otherComputers ?? [], hours = folder.hours, now = clock.now
        guard admits, !hosts.isEmpty || otherLogs() != nil, let logged = try? store?.logged() else { return }
        let own = KnownHours(from: hours.me, own: logged, at: now)
        guard let mine = try? JSONEncoder().encode(own) else { return }
        do { try PrivateAtomicFile.write(mine, to: hours.mine) } catch { append("logged hours not written: \(error)") }
        // One named again is asked again at once.
        asked = asked.filter { hosts.contains($0.key) }
        for host in hosts where asking[host] == nil && asked[host].map({ clock.elapsed - $0 >= Self.shareEvery }) ?? true {
            let known = hours.telling(hours.computer(at: host), own: own, hosts: hosts, now: now)
            guard let told = try? JSONEncoder().encode(known) else { continue }
            asked[host] = clock.elapsed
            // Not in flight: a stop cuts it off and waits only for the child to be gone.
            asking[host] = Task { [askHours, askReadings, readings] in
                let answer = await askHours(host, told)
                self.heard(answer, from: host)
                if case .said(let data) = answer, case .known(let said) = ToldHours(data), said.readings == ReadingRows.format {
                    self.shared(with: host, isWhole: await readings.exchange(with: host, now: now, through: askReadings))
                }
                self.asking[host] = nil
            }
        }
    }

    private func shared(with host: String, isWhole: Bool) {
        if isWhole { cutShort.remove(host) } else if !Task.isCancelled, cutShort.insert(host).inserted {
            append("\(host) didn't share all its readings")
        }
    }

    private func heard(_ answer: OtherComputer.Answer, from host: String) {
        guard !stopping, !Task.isCancelled else { return }
        if answer == .failed {
            if away.insert(host).inserted { append("\(host) didn't answer") }
        } else if away.remove(host) != nil { append("\(host) answers again") }
        let data: Data
        switch answer {
        case .said(let hours): data = hours
        case .unknown: data = ToldHours.nothing
        case .failed: return
        }
        do { try PrivateAtomicFile.write(data, to: folder.hours.answered(by: host)) } catch {
            append("what \(host) said not saved: \(error)")
        }
    }

    /// Lets nothing new start, waits for the work in flight within `drainLimit` and closes the store. Every caller
    /// shares one result.
    private func close() async -> Bool {
        if let stopped { return stopped }
        stopping = true
        accounts.stop()
        asking.values.forEach { $0.cancel() }
        cancelWaitingSignIn()
        Tool.allCases.forEach(wake)
        let drain = draining ?? Task { [asking] in
            let finished = await self.waitIdle()
            for asked in asking.values { await asked.value }
            return finished
        }
        draining = drain
        let finished = await drain.value
        draining = nil
        store?.close()
        (store, stopped) = (nil, stopped ?? finished)
        return stopped!
    }

    private func waitIdle() async -> Bool {
        guard inFlight > 0 else { return true }
        let deadline = clock.elapsed + Self.drainLimit
        let timer = Task { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            self.ended(idle: false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { idle = $0 }
    }

    private func finish() {
        inFlight -= 1
        if inFlight == 0 { ended(idle: true) }
    }

    private func ended(idle finished: Bool) {
        idle?.resume(returning: finished)
        idle = nil
    }

    /// Until `wake`, or the deadline if there is one.
    private func nap(_ tool: Tool, until deadline: Duration?) async {
        let timer = deadline.map { deadline in
            Task { [clock] in
                guard (try? await clock.sleep(until: deadline)) != nil else { return }
                self.wake(tool)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { parts[tool]!.wake = $0 }
        } onCancel: { Task { await self.wake(tool) } }
        timer?.cancel()
    }

    func wake(_ tool: Tool) {
        parts[tool]!.wake?.resume()
        parts[tool]!.wake = nil
    }

    /// A log line never fails a pass: the log is a record, not part of the work. One create-or-append write, so two
    /// writers never truncate each other's line.
    func append(_ line: String) {
        let file = Darwin.open(paths.serviceLog.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard file >= 0 else { return }
        defer { Darwin.close(file) }
        _ = Data((loggable(line) + "\n").utf8).withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
    }
}
