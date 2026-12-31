// Fake providers with the real ones' rules, and a run of the real service against them. Time is in hours from the start.
@testable import BurnAccounts
import BurnCore
import BurnLogic
import Foundation
@testable import BurnControl

/// The same seed is the same run on any Mac.
struct Dice: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    mutating func share() -> Double { .random(in: 0..<1, using: &self) }
}

/// What the providers hold and the rules they hold it by. A value, so hindsight can replay it.
struct Pool: Sendable {
    struct Plan: Sendable {
        let id: String, tool: Tool
        var used: Double, ends: Double
        /// Points one of its percent is worth: the smallest plan's percent is one point.
        var size = 1.0
        var bills = false, joins = 0.0
        /// Claude names a five-hour limit only for plans that have one. Codex has the week alone.
        var weekAlone = false
        var five = 0.0, fiveEnds = 0.0
        var hasFive: Bool { tool == .claude && !weekAlone }
    }

    struct Grant: Sendable {
        let id: String, account: String, kind: Room.Credit.Kind
        var from: Double, expires: Double
        /// A paused one is listed, and refuses every order.
        var uses = 1, needsFull = false, isPaused = false, used = 0
    }

    struct Outage: Sendable {
        /// A login turned away, work refused while the meters show room, or only a switch to the account refused.
        enum Kind { case login, work, switching }
        let account: String, kind: Kind
        var from: Double, to: Double
    }

    /// A reset nobody here asked for: the provider's gift, or the other Mac using a grant.
    struct Gift: Sendable { let account: String; var at: Double; var grant: String? }

    var plans: [Plan]
    var grants: [Grant] = [], outages: [Outage] = [], gifts: [Gift] = []
    private(set) var now = 0.0
    /// Points of plan work done.
    private(set) var done = 0.0

    mutating func move(to time: Double) {
        for i in plans.indices {
            while plans[i].ends <= time { (plans[i].used, plans[i].ends) = (0, plans[i].ends + Room.week) }
        }
        for gift in gifts where now < gift.at && gift.at <= time {
            guard let id = gift.grant else { refill(index(gift.account)!); continue }
            let g = grants.firstIndex { ($0.id, $0.account) == (id, gift.account) }!
            if grants[g].used < grants[g].uses { use(g) }
        }
        now = time
    }

    func index(_ id: String?) -> Int? { plans.firstIndex { $0.id == id } }

    func outage(_ i: Int) -> Outage? { outages.first { $0.account == plans[i].id && $0.from <= now && now < $0.to } }

    /// The account holds Burn's work and can be moved to.
    func isOpen(_ i: Int, under limit: Double = 100) -> Bool {
        plans[i].joins <= now && outage(i) == nil && takesWork(i, under: limit)
    }

    func five(_ i: Int) -> Double { plans[i].fiveEnds > now ? plans[i].five : 0 }

    func takesWork(_ i: Int, under limit: Double = 100) -> Bool {
        plans[i].used < limit && five(i) < limit && [nil, .switching].contains(outage(i)?.kind)
    }

    /// The open plan whose week ends first.
    func soonest(_ tool: Tool) -> Int? {
        plans.indices.lazy.filter { plans[$0].tool == tool && isOpen($0) }.min { plans[$0].ends < plans[$1].ends }
    }

    /// Works `points` on a plan and answers what it had no room for.
    mutating func burn(_ points: Double, on i: Int) -> Double {
        guard points > 0, takesWork(i) else { return points }
        if plans[i].fiveEnds <= now { (plans[i].five, plans[i].fiveEnds) = (0, now + 5) }
        // Five hours hold a sixth of the week.
        let ratio = plans[i].hasFive ? 6.0 : 0
        let part = min(points / plans[i].size, 100 - plans[i].used, ratio > 0 ? (100 - plans[i].five) / ratio : .infinity)
        plans[i].used = Self.whole(plans[i].used + part)
        plans[i].five = Self.whole(plans[i].five + part * ratio)
        done += part * plans[i].size
        return points - part * plans[i].size
    }

    mutating func use(_ g: Int) {
        let i = index(grants[g].account)!
        grants[g].used += 1
        refill(i)
        if grants[g].kind == .newWeek { plans[i].ends = now + Room.week }
    }

    private mutating func refill(_ i: Int) { (plans[i].used, plans[i].five) = (0, 0) }

    private static func whole(_ used: Double) -> Double { used > 100 - 1e-9 ? 100 : used }
}

/// The owner's three powers and target, as config.json holds them.
struct Powers: Sendable {
    var switching = true, resets = true, paid = false
    var payer: String?, target: Double?, threshold = 98.0

    var pays: String? { switching && paid ? payer : nil }

    var json: String {
        let payer = payer.map { #", "claude_paid_fallback_account_uuid": "\#($0)""# } ?? ""
        let target = target.map { #", "currency": "USD", "monthly_budget": \#($0)"# } ?? ""
        return #"{"usage_only": \#(!switching), "automatic_resets": \#(resets)"#
            + #", "threshold": \#(threshold), "paid_usage_allowed": \#(paid)\#(payer)\#(target)}"#
    }
}

/// `Accounts` as the providers answer it, the people who burn the plans, and the clock. It notes each broken rule it sees.
/// The run awaits every pass, so one task at a time touches it.
final class World: Accounts, ServiceClock, @unchecked Sendable {
    static let start = Date(timeIntervalSince1970: 1_806_451_200)   // 31 March 2027, 00:00 UTC
    static let price = 2.0   // US$ a point

    let story: Story
    var powers: Powers
    private(set) var pool: Pool
    private(set) var active: [Tool: String] = [:]
    private(set) var generation = 0
    /// Acts known to have gone through, newest first: what the feed must say.
    private(set) var confirmed: [Report.Activity] = []
    /// Acts sent in this pass, and every one ordered.
    private(set) var sent = 0, ordered: Set<String> = []
    /// The provider or the Mac stood in the way in this pass: no fault of Burn's, so what Burn may be charged for
    /// counts from here again.
    private(set) var isBlocked = false { didSet { if isBlocked { overrun = [:] } } }
    private(set) var polled: [Tool: Double] = [:]
    private(set) var faults: [String] = [], known: Set<String> = []
    private(set) var paid = 0.0, charged = 0.0, dry = 0.0, switches = 0
    /// The live account just refused work, which Claude Code notes for the service.
    var noted = false
    /// This Mac's Claude work since the log was last written.
    var logged = 0.0
    private var dice: Dice
    private let asks: [Tool: [Double]], theirs: [Double]
    private var told: [String: (windows: [Window], credits: [CreditFact], isGood: Bool)] = [:]
    private var notes: [String: Refusal] = [:], unfinished: (account: String, at: Double)?
    private var attempts: [(tool: Tool, credit: CreditFact, at: Double, arrived: Bool)] = []
    private var spent: [String: Double] = [:], toldSpent: [String: Double] = [:], overrun: [String: Double] = [:]
    private var lived = 0.0, month = billingMonth(of: World.start).start

    init(_ story: Story, days: Double, seed: UInt64) {
        (self.story, powers) = (story, story.powers[0].1)
        pool = story.pool(hours: days * 24)
        var dice = Dice(state: seed)
        let hours = Int(days * 24) + 2
        // Tool by tool: a dictionary's own order changes from run to run.
        asks = story.tools.reduce(into: [:]) { $0[$1] = Self.rates(story.weekly[$1]!, hours, &dice) }
        theirs = Self.rates(story.other?.weekly ?? 0, hours, &dice)
        self.dice = dice
        for tool in story.tools { active[tool] = pool.plans.first { $0.tool == tool }?.id }
    }

    var now: Date { date(pool.now) }
    var elapsed: Duration { .milliseconds(Int((pool.now * 3_600_000).rounded())) }
    /// Only a stop's deadline sleeps here, and the stop comes long before it.
    func sleep(until: Duration) async throws { try await Task.sleep(for: .seconds(60)) }

    func date(_ time: Double) -> Date { Self.start + (time * 3_600).rounded() }

    static func isNight(_ hour: Int) -> Bool { local.component(.hour, from: start + Double(hour) * 3_600) < 7 }

    private static let local = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Melbourne")!
        return calendar
    }()

    /// Points an hour: long local days, short nights, slow weekends, and hours that differ a lot. Never so fast that an
    /// account goes from the switch point to full between two polls.
    private static func rates(_ weekly: Double, _ hours: Int, _ dice: inout Dice) -> [Double] {
        let shape = (0..<hours).map { hour in
            let normal = (0..<12).reduce(-6) { sum, _ in sum + dice.share() }
            return exp(0.7 * normal) * (isNight(hour) ? 0.05 : 1)
                * (local.isDateInWeekend(start + Double(hour) * 3_600) ? 0.5 : 1)
        }
        let scale = weekly / Room.week * Double(hours) / shape.reduce(0, +)
        return shape.map { min($0 * scale, 18) }
    }

    // MARK: Work

    /// What this Mac asks of `tool`, in points, at `time`.
    func ask(_ tool: Tool, at time: Double, asleep: Bool) -> Double { asleep ? 0 : asks[tool]?[Int(time)] ?? 0 }
    func theirAsk(at time: Double) -> Double { theirs[Int(time)] }

    func live(to time: Double, asleep: Bool) {
        let hours = time - lived
        lived = time
        pool.move(to: time)
        if billingMonth(of: now).start != month { (month, spent, toldSpent) = (billingMonth(of: now).start, [:], [:]) }
        if let other = story.other { _ = pool.burn(theirAsk(at: time) * hours, on: pool.index(other.account)!) }
        for tool in story.tools {
            let i = pool.index(active[tool])!, plan = pool.plans[i], ask = ask(tool, at: time, asleep: asleep) * hours
            let left = pool.burn(ask, on: i)
            if tool == .claude { logged += ask - left }
            if left <= 1e-9 { overrun[plan.id] = 0 } else if plan.bills, pool.outage(i) == nil {
                charge(left, plan.id, hours)
                if tool == .claude { logged += left }
            } else {
                dry += hours
                refuse(i)
            }
        }
    }

    private func charge(_ points: Double, _ id: String, _ hours: Double) {
        spent[id, default: 0] += points * Self.price
        if id == powers.pays { return paid += points }
        charged += points
        overrun[id, default: 0] += hours
        // One good poll and one act must end it: no longer than the five minutes between two polls, and the act's own.
        if powers.switching, overrun[id]! > 0.12 { fault("\(id) was charged and isn't the payer") }
    }

    private func refuse(_ i: Int) {
        let plan = pool.plans[i], outage = pool.outage(i)
        guard plan.tool == .claude, outage?.kind != .login, notes[plan.id]?.until ?? .distantPast <= now else { return }
        let ends = outage?.to ?? max(plan.used >= 100 ? plan.ends : 0, pool.five(i) >= 100 ? plan.fiveEnds : 0)
        notes[plan.id] = Refusal(source: .note, until: date(ends))
        noted = true
    }

    // MARK: What Burn may ask

    private func takeTime() {
        if story.isSlow { pool.move(to: pool.now + dice.share() * 40 / 3_600) }
    }

    /// A fresh throw of the dice for a failure the provider or the Mac causes.
    private func blocks(_ chance: Double) -> Bool {
        guard dice.share() < chance else { return false }
        isBlocked = true
        return true
    }

    func poll(_ tool: Tool) async -> Poll? {
        polled[tool] = pool.now
        takeTime()
        if blocks(story.signIns) { generation += 1 }
        let at = now
        let enrolled = pool.plans.indices.filter { pool.plans[$0].tool == tool && pool.plans[$0].joins <= pool.now }
        let readings = enrolled.map { i in
            let plan = pool.plans[i], id = plan.id, isDead = pool.outage(i)?.kind == .login
            let isGood = !blocks(story.fails) && !isDead, lists = isGood && dice.share() >= story.fails
            told[id] = (isGood ? windows(i) : told[id]?.windows ?? windows(i),
                        lists ? facts(plan) : told[id]?.credits ?? [], isGood)
            if isGood, plan.bills { toldSpent[id] = spent[id] ?? 0 }
            return Reading(account: id, email: nil, at: isGood ? at : .distantPast, windows: told[id]!.windows,
                           login: isDead ? .rejected : .ok, bills: isGood ? plan.bills : nil,
                           paid: isGood && plan.bills ? Paid(usd: spent[id] ?? 0) : nil,
                           refusal: notes[id].flatMap { $0.until! > at ? $0 : nil }, credits: lists ? facts(plan) : nil,
                           plan: "\(plan.size)x")
        }
        return Poll(at: at, readings: readings, active: active[tool],
                    settling: Set(attempts.filter { $0.tool == tool }.map(\.credit.account)))
    }

    /// The meters show whole percents.
    private func windows(_ i: Int) -> [Window] {
        let plan = pool.plans[i], used = plan.used.rounded(.down)
        let week = Window(name: Window.week, minutes: 10_080, used: used, ends: date(plan.ends))
        guard plan.hasFive else { return [week] }
        let ends = plan.fiveEnds > pool.now ? plan.fiveEnds : pool.now + 5
        return [Window(name: Window.fiveHour, minutes: 300, used: pool.five(i).rounded(.down), ends: date(ends)), week]
    }

    /// One fact a use left, named as the real accounts name them: Codex tells its credits apart by expiry alone.
    private func facts(_ plan: Pool.Plan) -> [CreditFact] {
        let live = pool.grants.filter { $0.account == plan.id && $0.from <= pool.now && $0.expires > pool.now }
        return live.flatMap { grant in
            (0..<grant.uses - grant.used).map { use in
                let expires = date(grant.expires), name = plan.tool == .claude ? grant.id : nil
                return CreditFact(
                    id: "\(plan.id)/\(name ?? String(Int(expires.timeIntervalSince1970)))#\(use + 1)", account: plan.id,
                    grant: name, kind: grant.kind, expires: expires, needsFull: grant.needsFull, usable: true)
            }
        }
    }

    /// What holds for any order: it stands on what is true now, and goes once.
    private func order(_ what: String, _ tool: Tool, _ basis: Basis) {
        takeTime()
        if (basis.generation, basis.switchPoint) != (generation, powers.threshold) { fault("\(what) ordered on an old basis") }
        if tool == .claude, unfinished != nil { fault("\(what) ordered over an unfinished switch") }
        if !ordered.insert(what).inserted { fault("\(what) ordered twice in one pass") }
        if !powers.switching { fault("\(what) ordered with switching off") }
    }

    func switchTo(_ account: String, tool: Tool, mode: Mode, expectActive: String?, basis: Basis) async -> ActResult {
        order(account, tool, basis)
        let i = pool.index(account)!, bills = pool.plans[i].bills
        if expectActive != active[tool] { fault("moved from \(expectActive ?? "none"), which isn't in use") }
        if account == active[tool] { fault("switched to \(account) twice") }
        if told[account]?.isGood != true { fault("moved to \(account) unread") }
        if [.login, .switching].contains(pool.outage(i)?.kind) { return .refused }
        if bills, account != powers.pays, !hasRoom(i) { fault("moved to \(account), which bills, with no room") }
        // A credit that needs a full account is the one reason to finish an account while another has room.
        let finishes = mode == .lastPoints && told[account]?.credits.contains(where: \.needsFull) == true
        if mode != .plan, !finishes, let other = room(for: tool, besides: account) {
            fault("\(mode) on \(account) while \(other) has room")
        }
        if mode == .paid {
            if account != powers.pays { fault("paid on \(account) without leave") }
            if attempts.contains(where: { $0.tool == tool }) { fault("paid while a credit is still open") }
            for plan in pool.plans where plan.tool == tool && plan.joins <= pool.now && told[plan.id]?.isGood != true
                && pool.outage(pool.index(plan.id)!)?.kind != .login { fault("paid with \(plan.id) unread") }
        }
        if blocks(story.fails) { return .notNow("lock busy") }
        sent += 1
        if tool == .claude, blocks(story.stuck) {
            unfinished = (account, pool.now)
            return .unsure
        }
        move(tool, to: account)
        confirm(.switch, account, tool)
        return .done
    }

    private func move(_ tool: Tool, to account: String) {
        (active[tool], generation, switches) = (account, generation + 1, switches + 1)
    }

    private func confirm(_ action: Report.Activity.Action, _ account: String, _ tool: Tool) {
        confirmed.insert(Report.Activity(tool: tool, action: action, account: account, at: now), at: 0)
    }

    func useCredit(_ credit: CreditFact, week: Window?, tool: Tool, basis: Basis) async -> ActResult {
        order(credit.id, tool, basis)
        let known = told[credit.account]
        if !powers.resets { fault("\(credit.id) sent with resets off") }
        if known?.credits.contains(credit) != true || known?.windows.last != week {
            fault("\(credit.id) sent as it wasn't read")
        }
        if attempts.contains(where: { $0.credit.account == credit.account }) { fault("\(credit.id) sent while one is open") }
        guard let g = pool.grants.firstIndex(where: {
            $0.account == credit.account && date($0.expires) == credit.expires && $0.id == credit.grant ?? $0.id
        }), pool.grants[g].expires > pool.now else { return .notNow("the credit can't go now") }
        let grant = pool.grants[g], used = pool.plans[pool.index(grant.account)!].used
        guard grant.used < grant.uses else {
            fault("\(credit.id) used past its grant")
            return .refused
        }
        if grant.isPaused || (grant.needsFull && used < 100) { return .refused }
        if used < powers.threshold, grant.expires - pool.now > 0.2 {
            fault("\(credit.id) used at \(Int(used))% with time to spare")
        }
        let isLost = dice.share() < story.lost, arrives = !isLost || dice.share() < 0.5
        if arrives {
            pool.use(g)
            notes[grant.account] = nil
        }
        sent += 1
        if isLost { attempts.append((tool, credit, pool.now, arrives)) } else { confirm(.credit, credit.account, tool) }
        return isLost ? .unsure : .done
    }

    /// An attempt with a lost answer is settled ten minutes on, whichever way it went.
    func settle(_ tool: Tool) async -> [CreditFact] {
        let known = attempts.filter { $0.tool == tool && pool.now - $0.at > 1 / 6 }
        attempts.removeAll { $0.tool == tool && pool.now - $0.at > 1 / 6 }
        for attempt in known where attempt.arrived { confirm(.credit, attempt.credit.account, tool) }
        return known.filter(\.arrived).map(\.credit)
    }

    func unfinishedSwitch(_ tool: Tool) -> Bool { tool == .claude && unfinished != nil }

    /// It takes a few minutes until the login can be written again.
    func recover(_ tool: Tool) async {
        isBlocked = true
        guard let left = unfinished, pool.now - left.at > 0.05 else { return }
        unfinished = nil
        move(tool, to: left.account)
    }

    // Nobody orders anything by hand in a run, and nothing here signs in through Burn.
    func signInSaved() {}
    func stop() {}
    let lastRead = LastRead()
    func manualSwitch(_ account: String, tool: Tool) async throws {}
    func manualReset(_ account: String, tool: Tool) async -> CreditAnswer { .kept(.noCredit) }

    // MARK: Checks

    /// Each broken rule once, when it first broke.
    func fault(_ text: String) {
        if known.insert(text).inserted { faults.append(String(format: "day %.3f: ", pool.now / 24) + text) }
    }

    /// Under the switch point, open, and Burn has been told so.
    private func hasRoom(_ i: Int) -> Bool {
        let limit = powers.threshold, id = pool.plans[i].id
        guard let told = told[id], told.isGood, pool.isOpen(i, under: limit) else { return false }
        return notes[id]?.until ?? .distantPast <= now && told.windows.allSatisfy { $0.used < limit || $0.ends <= now }
    }

    private func room(for tool: Tool, besides account: String?) -> String? {
        pool.plans.first { $0.tool == tool && $0.id != account && hasRoom(pool.index($0.id)!) }?.id
    }

    /// An account with room, while the one in use does no plan work.
    func missed(_ tool: Tool) -> String? {
        guard powers.switching, let i = pool.index(active[tool]), !pool.takesWork(i) else { return nil }
        return room(for: tool, besides: active[tool])
    }

    func hasOpenCredit(_ tool: Tool) -> Bool { attempts.contains { $0.tool == tool } }

    /// This month's paid use as Burn last heard it.
    var toldSpend: Double { toldSpent.values.reduce(0, +) }
    /// Early in a month the figure may still be last month's, so Burn may show none.
    var isMonthNew: Bool { now.timeIntervalSince(month) < 86_400 }

    func passBegins() { (sent, ordered, isBlocked) = (0, [], false) }
}

extension BurnService {
    /// Reading the token logs runs beside the passes. A run waits for it, so what a pass knows never depends on the Mac.
    fileprivate func finishTokens() async {
        while readingTokens { try? await Task.sleep(for: .microseconds(200)) }
    }
}

/// The real service, minute by minute, against one world.
struct Simulation {
    let story: Story
    let days: Double, seed: UInt64

    /// Shut for nine hours, which ends the service too.
    private func isOff(_ time: Double) -> Bool {
        story.restarts.contains { $0 * days * 24 <= time && time < $0 * days * 24 + 9 }
    }

    /// The Mac sleeps every night, with the service still loaded.
    private func isAsleep(_ time: Double) -> Bool { World.isNight(Int(time)) || isOff(time) }

    func run() async throws -> (world: World, hindsight: Hindsight) {
        let world = World(story, days: days, seed: seed), first = world.pool
        let harness = Harness(config: world.powers.json)
        defer { try? FileManager.default.removeItem(at: harness.home) }
        let log = harness.home.appending(path: "logs/session.jsonl"), folder = log.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        func start() async throws -> BurnService {
            let service = await harness.service(accounts: world, clock: world, logRoots: [.claude: [folder]])
            try await service.open()
            return service
        }
        var service = try await start(), watch = Watch(world: world, paths: harness.paths)
        var powers = story.powers.dropFirst(), soon = Set(story.tools), wasOff = false, wrote = false
        for minute in 1...Int(days * 1_440) {
            let time = Double(minute) / 60, asleep = isAsleep(time)
            guard time > world.pool.now else { continue }   // the last pass ran past this minute
            world.live(to: time, asleep: asleep)
            if minute % 60 == 0, world.logged > 0 {
                await service.finishTokens()
                try write(world, to: log)
                wrote = true
            }
            if let next = powers.first, next.0 * days * 24 <= time {
                (world.powers, powers, soon) = (next.1, powers.dropFirst(), Set(story.tools))
                harness.write(config: next.1.json)
                await service.trigger()
            }
            wasOff = wasOff || isOff(time)
            if asleep { continue }
            if wasOff {   // what the store kept is all it knows
                if await !service.stop() { world.fault("the service did not stop in time") }
                (service, wasOff, soon) = (try await start(), false, Set(story.tools))
            }
            if world.noted {
                (world.noted, _) = (false, soon.insert(.claude))
                await service.trigger(.claude)
            }
            // A pass between polls orders nothing, so only those that may poll are run.
            for tool in story.tools where soon.contains(tool) || time - (world.polled[tool] ?? -1) > 4.99 / 60 {
                world.passBegins()
                await service.pass(tool)
                if watch.check(tool, hourly: minute % 60 == 0) { soon.insert(tool) } else { soon.remove(tool) }
                if wrote { await service.finishTokens() }
                wrote = false
            }
        }
        if await !service.stop() { world.fault("the service did not stop in time") }
        return (world, Hindsight(world: world, pool: first, hours: days * 24, isAsleep: isAsleep))
    }

    /// The hour's work as Claude Code logs it, priced at Haiku 4.5's US$5 a million out.
    private func write(_ world: World, to log: URL) throws {
        let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(world.now - 1_800)
        let usage = #""usage":{"output_tokens":\#(Int(world.logged * World.price / 5 * 1e6))}"#
        let message = #"{"id":"\#(time)","role":"assistant","model":"claude-haiku-4-5",\#(usage)}"#
        let file = try FileHandle(forWritingTo: log)
        try file.seekToEnd()
        try file.write(contentsOf: Data((#"{"timestamp":"\#(time)","message":\#(message)}"# + "\n").utf8))
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: world.now], ofItemAtPath: log.path)
        world.logged = 0
    }
}

/// Reads what Burn says after each pass, and holds it to that.
struct Watch {
    let world: World, paths: BurnPaths
    private var words: [Tool: [String]] = [:], read: UInt64 = 0
    private var waiting: [String: (what: String, passes: Int)] = [:]

    init(world: World, paths: BurnPaths) { (self.world, self.paths) = (world, paths) }

    /// True while something is still to be done, so the next pass is a minute away.
    mutating func check(_ tool: Tool, hourly: Bool) -> Bool {
        for line in newLines() {
            guard let arrow = line.range(of: " -> "), let end = line.range(of: ";") else {
                world.fault("log: \(line)")
                continue
            }
            words[tool] = line[arrow.upperBound..<end.lowerBound].split(separator: " ").map(String.init)
        }
        let polled = world.polled[tool].map { world.pool.now - $0 < 0.01 } ?? false, isOpen = world.unfinishedSwitch(tool)
        if world.sent > 1 { world.fault("\(tool) acted twice in one pass") }
        if world.sent > 0 || hourly || isOpen { checkReport(tool, isCurrent: polled && !isOpen && !world.isBlocked) }
        if polled {
            count("\(tool) decided", world.sent > 0 ? nil : due(tool))
            count("\(tool) stopped", world.missed(tool).map { "while \($0) has room" })
        }
        return world.sent > 0 || world.isBlocked || waiting.keys.contains { $0.hasPrefix("\(tool) ") }
    }

    /// The report says what was done and nothing else, and shows what is true now.
    private func checkReport(_ tool: Tool, isCurrent: Bool) {
        guard let report = try? Report.read(paths.report), let shown = report.tools.first(where: { $0.tool == tool }) else {
            return world.fault("no report for \(tool)")
        }
        func same(_ said: Report.Activity, _ did: Report.Activity) -> Bool {
            (said.tool, said.action, said.account) == (did.tool, did.action, did.account)
                && abs(said.at.timeIntervalSince(did.at)) < 60
        }
        for (said, did) in zip(report.activity, world.confirmed) where !same(said, did) {
            world.fault("the feed skips the \(did.action) of \(did.account) at \(did.at.formatted(.iso8601))")
            break
        }
        if report.activity.count != min(20, world.confirmed.count) { world.fault("the feed is too long or too short") }
        if report.notices.contains(where: { $0.hasPrefix("A \(tool.rawValue) switch didn't finish") })
            != world.unfinishedSwitch(tool) { world.fault("the notice of an unfinished switch is wrong") }
        guard isCurrent else { return }
        if shown.active != world.active[tool] { world.fault("the report shows \(shown.active ?? "none") in use") }
        if (shown.target != nil) != (world.powers.target != nil && tool == .claude) { world.fault("the target is shown or hidden wrongly") }
        if let target = shown.target {
            if let spent = target.spent {
                if abs(spent - world.toldSpend) > 0.01 { world.fault("the target shows \(spent) spent, not \(world.toldSpend)") }
            } else if !world.isMonthNew { world.fault("the target's spend isn't shown") }
        }
    }

    /// What Burn decided and the world doesn't show yet.
    private func due(_ tool: Tool) -> String? {
        guard world.powers.switching, let words = words[tool], words != ["unknown"] else { return nil }
        if words[0] == "credit" { return world.powers.resets ? words.joined(separator: " ") : nil }
        let account = words[0] == "last" ? words[2] : words[1]
        let isDone = account == world.active[tool] || (words[0] == "pay" && world.hasOpenCredit(tool))
        return isDone ? nil : words.prefix(3).joined(separator: " ")
    }

    private mutating func count(_ slot: String, _ what: String?) {
        guard let what else { return waiting[slot] = nil }
        if waiting[slot]?.what != what { waiting[slot] = (what, 0) }
        guard !world.isBlocked else { return }
        waiting[slot]!.passes += 1
        if waiting[slot]!.passes == 4 { world.fault("\(slot): \(what), for 4 passes") }
    }

    private mutating func newLines() -> [String] {
        guard let file = try? FileHandle(forReadingFrom: paths.serviceLog) else { return [] }
        defer { try? file.close() }
        try? file.seek(toOffset: read)
        let data = (try? file.readToEnd()) ?? Data()
        read += UInt64(data.count)
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

/// The same people and providers, worked by someone who knew what was coming.
struct Hindsight {
    private typealias Use = (grant: Int, from: Double)
    private var pool: Pool
    private let hours: Double, other: Int?
    /// The points asked in each hour, by the other Mac and of each tool here.
    private let theirs: [Double], asks: [(tool: Tool, points: [Double])]

    init(world: World, pool: Pool, hours: Double, isAsleep: (Double) -> Bool) {
        (self.pool, self.hours, other) = (pool, hours, pool.index(world.story.other?.account))
        self.pool.grants.removeAll(where: \.isPaused)
        let times = (0...Int(hours)).map(Double.init)
        theirs = times.map(world.theirAsk)
        asks = world.story.tools.map { tool in
            (tool, times.map { world.ask(tool, at: $0, asleep: isAsleep($0)) })
        }
    }

    var noCredits: Double { work([], stepsAnHour: 60) }

    /// Always the soonest week, and every credit at its best moment: each in turn, against the others as they stand.
    func best() -> Double {
        var plan: [Use] = pool.grants.indices.flatMap { g in
            Array(repeating: (g, pool.grants[g].from), count: pool.grants[g].uses)
        }
        var most = work(plan)
        for _ in 0..<2 {
            for use in plan.indices {
                let grant = pool.grants[plan[use].grant]
                for moment in stride(from: grant.from, to: min(grant.expires, hours), by: 12) {
                    var changed = plan
                    changed[use].from = moment
                    let done = work(changed)
                    if done > most { (most, plan) = (done, changed) }
                }
            }
        }
        return work(plan, stepsAnHour: 60)
    }

    /// Plan points done when each use goes the first time its account is empty from its moment on, or at its last chance.
    private func work(_ plan: [Use], stepsAnHour: Double = 6) -> Double {
        var pool = pool, uses = plan
        for index in 1...Int(hours * stepsAnHour) {
            let time = Double(index) / stepsAnHour
            pool.move(to: time)
            if let other { _ = pool.burn(theirs[Int(time)] / stepsAnHour, on: other) }
            for (tool, points) in asks {
                var left = points[Int(time)] / stepsAnHour
                while left > 1e-9, let i = pool.soonest(tool) { left = pool.burn(left, on: i) }
            }
            uses.removeAll { use in
                guard use.from <= time else { return false }
                let grant = pool.grants[use.grant], isFull = pool.plans[pool.index(grant.account)!].used >= 100
                guard isFull || (!grant.needsFull && grant.expires - time <= 1 / stepsAnHour) else { return false }
                if grant.expires > time, grant.used < grant.uses { pool.use(use.grant) }
                return true
            }
        }
        return pool.done
    }
}
