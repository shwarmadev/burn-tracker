// Every report the page, its tests, its shots and the menu read is made here from invented polls, through
// StateBuilder, Decision and ReportBuilder: never typed by hand. UPDATE_GOLDEN=1 writes the files; else they must match.
@testable import BurnAccounts
@testable import BurnControl
@testable import BurnCore
import BurnLogic
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_798_092_000)
private let hour: TimeInterval = 3_600
private let web = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../web/samples").standardized

/// One invented account: its week rises at `rate` percent an hour, in waves, and starts again `ends` hours from now.
private struct Plan {
    var id: String
    var rate: Double
    var ends: Double
    var price = 1.0
    var bills = false
    /// A$ of paid use this month, and the provider's own limit on it.
    var spent: Double?, limit: Double?
    /// Its prepaid credit is used up.
    var needsTopUp = false
    var credits: [CreditFact]? = nil
    /// The last poll finds it signed out.
    var signedOut = false
    /// Faster than `rate` now, not slower.
    var busy = false

    /// When the week that holds `hours` began.
    func start(_ hours: Double) -> Double { ends - 168 * ((ends - hours) / 168).rounded(.up) }
    func used(_ hours: Double) -> Double { min(100, (work(hours) - work(start(hours))) * rate) }
    /// US$ of work in the hour from `hours`, some of it dearer than the rest.
    func cost(_ hours: Double) -> Double { (work(hours + 1) - work(hours)) * rate * price * (1 + 0.15 * sin(hours)) }
    /// Busy and quiet days, with a rise of `rate` an hour over the last one.
    private func work(_ hours: Double) -> Double { hours + (busy ? -8 : 8) * sin((hours + 29.28) / 11) }
}

private struct Invented {
    var tool: Tool
    var plans: [Plan]
    var config = #"{"usage_only": false}"#
    var monthSpend: Double?
    /// Hours of readings.
    var known = 8 * 24.0

    func report(at now: Date, activeIndex: Int = 0) -> Report.ToolReport {
        var builder = StateBuilder(tool: tool)
        let polls = Array(stride(from: -known, through: 0, by: 5.0 / 60))
        for (index, hours) in polls.enumerated() {
            let at = now.addingTimeInterval(hours * hour), last = index == polls.count - 1
            let readings = plans.map { plan in
                Reading(account: plan.id, email: "\(plan.id)@example.com", at: at,
                        windows: [Window(name: Window.week, minutes: 10_080, used: plan.used(hours),
                                         ends: now.addingTimeInterval((plan.start(hours) + 168) * hour))],
                        login: last && plan.signedOut ? .rejected : .ok, bills: plan.bills && !plan.needsTopUp,
                        paid: plan.spent.map { Paid($0, currency: "AUD", usdPerUnit: 0.65) }, limit: plan.limit,
                        needsTopUp: plan.needsTopUp, refusal: nil, credits: plan.credits, plan: "US$\(plan.price)")
            }
            let poll = Poll(at: at, readings: readings, active: plans[activeIndex].id)
            guard !last else { builder.take(poll, now: at); continue }
            // The days before come back as a restart reads them from the store, far quicker than polling them again.
            let stored = PollRows(poll, tool: tool, now: at)
            stored.spend.forEach { builder.take($0) }
            stored.samples.forEach { builder.take($0) }
            stored.quota.forEach { builder.take($0) }
        }
        // Each plan did the work alone in turn, so each one's price, and so its size, is known.
        let top = hourStart(now)
        let work = plans.count < 2 ? nil : LoggedWork(hours: (1...168).reversed().map { back in
            let plan = plans[back % plans.count]
            return WorkHour(hour: top - Double(back) * hour, tool: tool, account: plan.id, usd: plan.cost(-Double(back)))
        }, read: top - 168 * hour..<top)
        let config = try! BurnConfiguration.decode(Data(config.utf8))
        let state = builder.state(config: config, monthSpend: monthSpend, work: work, unfinished: false, now: now)
        var report = ReportBuilder.tool(builder, state: state, decision: Decision(state),
                                  work: work, needsSignIn: Set(plans.filter(\.signedOut).map(\.id)), zone: .gmt, now: now)
        report.target = config.target(for: tool, spent: monthSpend, now: now)
        return report
    }
}

private let budget = #"{"usage_only": false, "paid_usage_allowed": true, "claude_paid_fallback_account_uuid": "work", "#
    + #""monthly_budget": 300, "currency": "AUD", "usd_per_currency": 0.65}"#

private func credit(_ account: String, in hours: Double) -> CreditFact {
    CreditFact(id: "\(account)#1", account: account, grant: "g", kind: .refill,
               expires: now.addingTimeInterval(hours * hour), needsFull: false, usable: true)
}

private let claude = Invented(tool: .claude, plans: [
    Plan(id: "personal", rate: 0.5, ends: 40, price: 2, credits: []),
    Plan(id: "work", rate: 0.35, ends: 110, price: 4, bills: true, credits: [credit("work", in: 60)]),
], config: budget, monthSpend: 185)
private let codex = Invented(tool: .codex, plans: [Plan(id: "acct-c", rate: 0.6, ends: 70, credits: [], busy: true)])
private let antigravity = Invented(tool: .antigravity, plans: [Plan(id: "gemini-pro", rate: 0.4, ends: 30)])

private func report(_ tools: [Invented], at moment: Date = now, notices: [String] = [],
                    alerts: [Report.Alert] = []) -> Report {
    Report(writtenAt: moment, zone: "Australia/Melbourne", switchPoint: 98, tools: tools.map { $0.report(at: moment) },
           // Codex's credit is what started its week.
           activity: [Report.Activity(tool: .claude, action: .switch, account: "personal", at: moment - 3 * hour),
                      Report.Activity(tool: .codex, action: .credit, account: "acct-c", at: moment - 98 * hour)],
           notices: notices, alerts: alerts, shortcut: .standard)
}

/// Every state the shots draw, by the name `fixture.ts` gives it.
private let states: [String: Report] = {
    var paid = claude, out = claude, staggered = claude, noBudget = claude, signedOut = claude, learning = claude
    paid.plans[0].rate = 0.75
    paid.plans[1].rate = 0.9
    paid.plans[1].spent = 185
    // Paid use reaches Claude's own limit inside a block, so the rest of it is out.
    var limited = paid
    limited.plans[1].limit = 300
    var topUp = paid
    topUp.plans[1].needsTopUp = true
    out.plans[0] = Plan(id: "personal", rate: 0.62, ends: 3, price: 2, credits: [])
    out.plans[1].rate = 0.62
    out.plans[1].ends = 3
    out.config = #"{"usage_only": false}"#
    var topUpNow = out
    topUpNow.config = budget
    topUpNow.plans[1].rate = 0.86
    topUpNow.plans[1].ends = 60
    topUpNow.plans[1].spent = 185
    topUpNow.plans[1].needsTopUp = true
    staggered.plans[0].ends = 24
    staggered.plans[1].ends = 96
    // The first day of a billing month, before its spend is read.
    staggered.monthSpend = nil
    noBudget.config = #"{"usage_only": false}"#
    signedOut.plans[1].signedOut = true
    learning.known = 0
    var newCodex = codex
    newCodex.known = 12
    var attentionClaude = claude, attentionCodex = codex
    for index in attentionClaude.plans.indices { attentionClaude.plans[index].signedOut = true }
    attentionCodex.plans[0].signedOut = true
    attentionClaude.monthSpend = 20
    let alert = Report.Alert(id: "alert-0001", tool: .claude, title: "Claude sign-in needed",
                             body: "Sign in to work@example.com again in Burn.", signIn: "work")
    var one = report([claude])
    one.page = PageSettings(chart: .room, theme: .light, keys: .init("g,1,t")!)
    return [
        "quiet": report([claude, codex, antigravity]),
        "empty": Report(writtenAt: now, zone: "Australia/Melbourne", tools: [],
                        notices: ["No accounts yet. Ask your agent to add one."], shortcut: .standard),
        "paid": report([paid, codex, antigravity]),
        "limit": report([limited, codex, antigravity]),
        "top-up": report([topUp, codex, antigravity]),
        "top-up-now": report([topUpNow, codex, antigravity]),
        "attention": report([attentionClaude, attentionCodex, antigravity], notices: ["Burn can't switch right now."],
                            alerts: [alert]),
        "one": one,
        "signed-out": report([signedOut, codex, antigravity]),
        "stale": report([claude, codex, antigravity], at: now - hour),
        "out": report([out, codex, antigravity]),
        "nobudget": report([noBudget, codex, antigravity]),
        "staggered": report([staggered, codex, antigravity]),
        "learning": report([learning, newCodex, antigravity]),
    ]
}()

@Suite("Page states", .serialized)
struct PageStatesTests {
    @Test func theGoldenReportHasEverythingThePageDraws() throws {
        let golden = states["quiet"]!, shown = golden.tools[0]
        #expect(Set(shown.accounts.map(\.id)) == ["personal", "work"])
        #expect(shown.credits?.count == 1 && shown.target != nil && shown.paidCost != nil)
        #expect(golden.tools.allSatisfy { $0.burn.count == 168 && $0.level != nil && $0.dayLevel != nil })
        #expect(shown.forecast?.refills.isEmpty == false && shown.nextReset != nil && shown.unused != nil)
        #expect(shown.forecast?.room != nil && shown.forecast?.idealRoom != nil)
        #expect(golden.tools.map(\.tool) == [.claude, .codex, .antigravity])
        #expect(golden.tools.allSatisfy { $0.readAt == now && $0.left.map { $0 > 0 && $0 < 100 } == true })
    }

    @Test func theFilesAreMadeHere() throws {
        let encoder = Report.encoder
        let files = [("report.json", try encoder.encode(states["quiet"]!)), ("states.json", try encoder.encode(states))]
        for (name, data) in files {
            let file = web.appending(path: name)
            if ProcessInfo.processInfo.environment["UPDATE_GOLDEN"] == "1" { try data.write(to: file) }
            #expect(try Data(contentsOf: file) == data, "run with UPDATE_GOLDEN=1 to write \(name)")
        }
    }
}
