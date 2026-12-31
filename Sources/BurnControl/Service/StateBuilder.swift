import BurnAccounts
import BurnCore
import BurnLogic
import Foundation

/// Turns polls and stored readings into one tool's State: the last poll says where each account stands, and the history of
/// what is stored says how fast it got there. It works on what it was given and the clock it was handed, and reads nothing else.
public struct StateBuilder: Sendable {
    /// What Burn last saw of one account.
    struct Seen: Sendable {
        let id: String
        var reading: Reading?
        /// Each limit's newest reading, and when: one missing from a newer answer before it ends makes it unreadable.
        var windows: [String: (at: Date, window: Window)] = [:]
        /// Nil until they could be read.
        var credits: [CreditFact]?
        /// What the last poll said, or the service's own finding until the next one.
        var refusal: Refusal?
        /// When its week was last read into history.
        var weekAt: Date?

        /// An answer from no known time, or from after now, doesn't say when.
        mutating func readWeek(at: Date, now: Date) {
            if (now - Store.keep ... now).contains(at) { weekAt = max(weekAt ?? at, at) }
        }

        mutating func hold(_ window: Window, at: Date) {
            if at >= windows[window.name]?.at ?? .distantPast { windows[window.name] = (at, window) }
        }
    }

    private(set) var history: UsageHistory
    private(set) var seen: [String: Seen] = [:]
    /// Enrolled accounts, once each, in the order the last full poll gave them, and the one in use.
    private var order: [String] = [], active: String?
    /// Credits the service is trying, left out until the next poll.
    private var withheld: Set<String> = []
    /// Accounts whose credits wait for an attempt to settle, as the last poll said.
    private var settling: Set<String> = []

    public var tool: Tool { history.tool }
    var plans: [String: String] { history.plans }

    /// `price` is how a plan's price is learned.
    public init(tool: Tool, price: @escaping @Sendable ([Worth.Tick]) -> Worth? = { Worth($0) }) {
        history = UsageHistory(tool: tool, price: price)
    }

    /// A full poll: every enrolled account, each refusing exactly as its reading says. One missing from it is no
    /// longer enrolled, and takes its credits with it. Gives the readings history took, for the store to keep. During a
    /// switch that didn't finish it takes none, as whose they are isn't sure.
    @discardableResult
    public mutating func take(_ poll: Poll, unfinished: Bool = false, now: Date) -> PollRows? {
        forget(after: now)
        (active, order, withheld, settling) = (poll.active, [], [], poll.settling)
        for reading in poll.readings where !order.contains(reading.account) {
            order.append(reading.account)
            var account = seen[reading.account] ?? Seen(id: reading.account)
            (account.reading, account.refusal) = (reading, reading.refusal)
            account.credits = reading.credits ?? account.credits
            for window in reading.windows { account.hold(window, at: reading.at) }
            if !unfinished, reading.login == .ok, reading.windows.contains(where: { $0.name == Window.week }) {
                account.readWeek(at: reading.at, now: now)
            }
            seen[reading.account] = account
        }
        seen = seen.filter { order.contains($0.key) }
        history.keep(now)
        guard !unfinished else { return nil }
        let rows = PollRows(poll, tool: tool, now: now)
        rows.spend.forEach { history.take($0) }
        rows.samples.forEach { history.take($0) }
        rows.quota.forEach { history.take($0) }
        return rows
    }

    /// Anything from after now was read before the clock was put back, and would hide every reading until it came
    /// round again.
    private mutating func forget(after now: Date) {
        for id in seen.keys {
            seen[id]!.windows = seen[id]!.windows.filter { $0.value.at <= now }
            if let at = seen[id]!.weekAt, at > now { seen[id]!.weekAt = nil }
        }
    }

    /// A stored reading, streamed oldest first at start-up, so history, pace and seen limits survive a restart.
    /// What another computer read is history alone: this one's limits are the ones it saw. A stale one is an older answer again.
    public mutating func take(_ sample: Sample) {
        guard sample.tool == tool, !sample.stale else { return }
        history.take(sample)
        guard !sample.isHeard else { return }
        var account = seen[sample.account] ?? Seen(id: sample.account)
        // A stored five-hour reading counts as seen until five hours after it, so a restart can't hide a spent limit.
        if let used = sample.fiveHourPct {
            account.hold(Window(name: Window.fiveHour, minutes: 300, used: used, ends: sample.at + 5 * 3_600), at: sample.at)
        }
        if sample.weekPct != nil { account.weekAt = sample.at }
        seen[sample.account] = account
    }

    /// An Antigravity quota group's stored week, as `take(_ sample:)`.
    public mutating func take(_ quota: Quota) {
        guard tool == .antigravity else { return }
        history.take(quota)
        if !quota.isHeard { seen[quota.group, default: Seen(id: quota.group)].weekAt = quota.at }
    }

    /// A stored spend reading, for the paid part of the last hour and of history.
    public mutating func take(_ spend: Spend) { history.take(spend) }

    /// Its history read again, by another that took every stored reading. Where each account stands stays as last seen.
    mutating func takeHistory(of other: StateBuilder) { history = other.history }

    /// A credit as last read and its account's week, for the service to send exactly what it decided on.
    func credit(_ id: String) -> (fact: CreditFact, week: Window?)? {
        seen.values.lazy.compactMap { account in
            account.credits?.first { $0.id == id }.map { ($0, account.windows[Window.week]?.window) }
        }.first
    }

    /// What the service found refused for certain, left out until the next poll: an account from every role, a credit
    /// with every other use of its grant.
    mutating func exclude(_ action: Action) {
        switch action {
        case .switchTo(let account, _):
            seen[account]?.refusal = Refusal(source: .provider, until: nil)
        case .credit(let id, let account):
            let all = seen[account]?.credits ?? [], grant = all.first { $0.id == id }?.grant
            withheld.formUnion(all.filter { $0.id == id || grant != nil && $0.grant == grant }.map(\.id))
        }
    }

    /// A credit confirmed used, gone even if no later answer lists the account's credits.
    public mutating func used(credit id: String) {
        for account in seen.keys { seen[account]!.credits?.removeAll { $0.id == id } }
    }

    /// A confirmed switch: the account in use until the next poll says otherwise.
    public mutating func moved(to account: String) { active = account }

    public func state(config: BurnConfiguration, monthSpend: @autoclosure () -> Double?, work: LoggedWork?, unfinished: Bool, now: Date) -> State {
        func used(_ id: String) -> Double { week(seen[id], now: now)?.used ?? 0 }
        var ids = order
        if tool == .antigravity, let tightest = ids.max(by: { used($0) < used($1) }) { ids = [tightest] }
        let (sizes, unit, isLearned) = history.sizes(ids, work: work, enrolled: order)
        // A plan used outside this Mac's logs can't be learned here, and an older plan's price says nothing about it.
        let paidUnit = !isLearned && isUsedElsewhere(work: work) ? nil : unit
        // Burn plans only with what it may use.
        let held = config.switching && config.automaticResets ? ids.flatMap { seen[$0]?.credits ?? [] }.filter { !withheld.contains($0.id) } : []
        let named = config.paidUsageAllowed && config.switching && tool == .claude ? config.payer : nil
        let payer = named.flatMap { ids.contains($0) ? $0 : nil }
        return State(
            accounts: ids.compactMap { seen[$0] }.map { account($0, size: sizes[plans[$0.id]] ?? 1, now: now) },
            active: unfinished ? nil : active,
            credits: held.compactMap { credit($0, now: now) },
            switchPoint: config.threshold,
            payer: payer,
            limit: payer.flatMap { limit(of: $0, unit: paidUnit, now: now) },
            needsTopUp: payer.flatMap { seen[$0]?.reading?.needsTopUp } ?? false,
            target: paidUnit.flatMap { target(config, unit: $0, monthSpend: monthSpend(), now: now) },
            price: paidUnit,
            history: history.hours(ids, sizes: sizes, unit: unit, now: now),
            lastHour: history.lastHour(ids, sizes: sizes, unit: unit, now: now)
        )
    }

    /// Whether some of the use of a plan an enrolled account is on now isn't in the logs.
    func isUsedElsewhere(work: LoggedWork?) -> Bool { order.contains { history.isUsedElsewhere(plan: plans[$0], work: work) } }

    /// Percent left of these accounts' weeks together, by the hour.
    func room(of accounts: [State.Account], now: Date) -> [Report.Room] { history.room(of: accounts, now: now) }

    /// The last good reading of any account.
    public var readAt: Date? { seen.values.compactMap(\.weekAt).max() }

    /// Every unexpired credit the enrolled accounts hold, planned with or not, in their order.
    func held(now: Date) -> [CreditFact] {
        order.flatMap { seen[$0]?.credits ?? [] }.filter { $0.expires > now }
    }

    /// Whether any account's credits could be read.
    var creditsRead: Bool { seen.values.contains { $0.credits != nil } }

    private func account(_ account: Seen, size: Double, now: Date) -> State.Account {
        let reading = account.reading, sent = Set(reading?.windows.map(\.name) ?? [])
        let age = reading.map { now.timeIntervalSince($0.at) } ?? .infinity
        // A limit missing from the answer counts until its end: an idle account's limit drops out once it resets.
        let missing = account.windows.values.map(\.window).filter { !sent.contains($0.name) && $0.ends > now }
        let week = week(account, now: now)
        let refusal = account.refusal.flatMap { $0.holds(at: now) ? $0 : nil }
        return State.Account(
            id: account.id,
            week: week,
            others: ((reading?.windows ?? []) + missing).filter { $0.name != Window.week }.sorted { $0.name < $1.name }
                .map { meter($0, now: now) },
            isReadable: reading?.login == .ok && (0...Report.ToolReport.freshFor).contains(age) && missing.isEmpty && week != nil,
            refusesFor: reading?.login == .rejected ? .infinity
                : refusal.map { $0.until.map { hoursFrom(now, to: $0) } ?? .infinity },
            bills: reading?.bills ?? true,
            size: size
        )
    }

    /// The account's week now: its current reading's, rolled past its end. Without one it has no week.
    private func week(_ account: Seen?, now: Date) -> State.Meter? {
        account?.reading?.windows.first { $0.name == Window.week }.map { meter($0, now: now) }
    }

    /// Planned five minutes early so the act lands in time. In those minutes it stays, due now, so the rules take
    /// their last chance until it really expires.
    private func credit(_ fact: CreditFact, now: Date) -> State.Credit? {
        guard fact.usable, !settling.contains(fact.account), fact.expires > now else { return nil }
        let planned = max(0, hoursFrom(now, to: fact.expires.addingTimeInterval(-300)))
        return State.Credit(id: fact.id, account: fact.account, kind: fact.kind, expires: planned,
                            needsFull: fact.needsFull)
    }

    /// The paid target in points: what is left of this month's, and a whole month's.
    private func target(_ config: BurnConfiguration, unit: Double, monthSpend: @autoclosure () -> Double?, now: Date) -> Room.Month? {
        guard let budget = config.paidBudget, let target = config.target(for: tool, spent: monthSpend(), now: now),
              let left = target.balance else { return nil }
        let monthly = budget.amount * budget.usdPerCurrency
        return Room.Month(left: left * budget.usdPerCurrency / unit,
                          ends: hoursFrom(now, to: target.ends), monthly: monthly / unit)
    }

    /// The payer's own monthly limit at its provider, in points. With no price only a limit already reached is known.
    private func limit(of payer: String, unit: Double?, now: Date) -> Room.Month? {
        guard let reading = seen[payer]?.reading, reading.login == .ok, let limit = reading.limit, let paid = reading.paid
        else { return nil }
        func points(_ amount: Double) -> Double { amount > 0 ? unit.map { amount * paid.usdPerUnit / $0 } ?? .infinity : 0 }
        // A reading from before the month turned says nothing about what this one has spent.
        let month = billingMonth(of: now), spent = reading.at < month.start ? 0 : paid.amount
        return Room.Month(left: points(limit - spent), ends: hoursFrom(now, to: month.end), monthly: points(limit))
    }

    /// A window whose end has passed has reset: its old reading, even 100, says nothing about now.
    private func meter(_ window: Window, now: Date) -> State.Meter {
        let ends = hoursFrom(now, to: window.ends), length = Double(window.minutes) / 60
        guard ends <= 0, length > 0 else { return State.Meter(used: window.used, ends: ends) }
        return State.Meter(used: 0, ends: length - (-ends).truncatingRemainder(dividingBy: length))
    }
}

/// Hours from `now` to a date, as BurnLogic counts them.
func hoursFrom(_ now: Date, to date: Date) -> Double { date.timeIntervalSince(now) / 3_600 }
