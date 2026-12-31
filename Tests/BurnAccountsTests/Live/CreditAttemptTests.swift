import BurnCore
import Foundation
import Testing
@testable import BurnAccounts

@Suite("Credits: what happens to one attempt now")
struct CreditAttemptTests {
    static let sent = Date(timeIntervalSince1970: 1_900_000_000), ends = sent + 400_000

    /// One of another grant with one use, confirmed unless `state` says, sent `ago` seconds before `sent`.
    static func other(_ ago: Double, _ state: String = "complete", account: String = "a") -> CreditAttempt {
        CreditAttempt(key: "claude:\(account):1900086400:1", entry: ResetJournal.Entry(
            requestID: "o", started: sent - ago, lastAttempt: sent - ago, state: state, creditID: "h", creditLeft: 1))!
    }

    /// The same, used on the week `answer` reads, at 80%.
    static func spent(_ ago: Double) -> CreditAttempt {
        var other = other(ago)
        (other.entry.weekUsed, other.entry.weekEnds) = (80, ends)
        return other
    }

    /// One Codex picked, out of one, confirmed.
    static func unnamed(_ ago: Double, shown: Bool?) -> CreditAttempt {
        var other = other(ago)
        (other.entry.creditID, other.entry.listShowed) = (nil, shown)
        return other
    }

    /// One use of two, sent on a week at 80%, whose credit expires in a day.
    static func sent(_ tool: Tool, _ change: (inout ResetJournal.Entry) -> Void) -> CreditAttempt {
        var entry = ResetJournal.Entry(requestID: "r", started: sent, lastAttempt: sent, state: "pending", creditID: "g",
                                       creditLeft: 2, creditExpires: sent + 86_400)
        entry.weekUsed = 80
        entry.weekEnds = ends
        change(&entry)
        return CreditAttempt(key: "\(tool.rawValue):a:1900086400:2", entry: entry)!
    }

    /// An answer `at` seconds after the request: how many uses it lists, and what became of the week.
    static func answer(_ tool: Tool, at: Double, left: Int? = 2, complete: Bool = true, usable: Bool = true,
                       used: Double = 80, moved: Double = 0, others: Bool = false) -> CreditListing {
        CreditListing(at: sent + at, week: UsageWindow(utilization: used, resetsAt: ends + moved),
                      credits: (left.map { [ResetCredit(id: "g", expires: sent + 86_400, left: $0, usableNow: usable)] } ?? [])
                          + (others ? [ResetCredit(id: "h", expires: sent + 86_400, left: 1)] : []),
                      ids: complete ? Set((left == nil ? [] : ["g"]) + (others ? ["h"] : [])) : nil, goneIsUsed: tool == .codex, count: left ?? 0)
    }

    static func end(_ tool: Tool = .claude, at after: Double = 60, on answer: CreditListing?, others: [CreditAttempt] = [],
                    _ change: (inout ResetJournal.Entry) -> Void = { _ in }) -> CreditAttempt.End? {
        sent(tool, change).end(answer, among: others, now: sent + after)
    }

    @Test("what became of a request, by the newest answer")
    func ends() {
        let unnamed: (inout ResetJournal.Entry) -> Void = { $0.creditID = nil }
        let olderBuild: (inout ResetJournal.Entry) -> Void = { ($0.weekEnds, $0.weekUsed) = (nil, nil) }
        let rows: [(String, CreditAttempt.End?, CreditAttempt.End?)] = [
            ("no credit ID, 599 s", Self.end(at: 599, on: Self.answer(.claude, at: 599, left: 1), unnamed), nil),
            ("no credit ID, 600 s", Self.end(at: 600, on: nil, unnamed), .dropped),
            ("Codex, gone from a complete list", Self.end(.codex, on: Self.answer(.codex, at: 60, left: nil)), .used),
            ("gone from an incomplete list", Self.end(.codex, on: Self.answer(.codex, at: 60, left: nil, complete: false)), nil),
            ("Claude, gone from a complete list", Self.end(on: Self.answer(.claude, at: 60, left: nil)), nil),
            ("Claude, gone and its week's use fell", Self.end(on: Self.answer(.claude, at: 60, left: nil, used: 78.9)), .used),
            ("Claude, gone and its week's use fell by no more than rounding",
             Self.end(on: Self.answer(.claude, at: 60, left: nil, used: 79)), nil),
            ("Claude, still listed and its week's use fell", Self.end(on: Self.answer(.claude, at: 60, used: 0)), .used),
            ("Claude, gone and another week's use is lower",
             Self.end(on: Self.answer(.claude, at: 60, left: nil, used: 0, moved: 300)), nil),
            ("Claude, an older build's, gone and its week's use fell",
             Self.end(on: Self.answer(.claude, at: 60, left: nil, used: 0), olderBuild), nil),
            ("Claude, its week's use fell after another's later request",
             Self.end(on: Self.answer(.claude, at: 60, used: 0), others: [Self.other(-30)]), nil),
            ("Claude, gone, and its week's use fell after another's later request",
             Self.end(on: Self.answer(.claude, at: 60, left: nil, used: 0), others: [Self.other(-30, "pending")]), nil),
            ("Claude, fewer left after another's later request",
             Self.end(on: Self.answer(.claude, at: 60, left: 1, used: 0), others: [Self.other(-30)]), .used),
            ("Claude, its week's use fell after a later request on another account",
             Self.end(on: Self.answer(.claude, at: 60, used: 0), others: [Self.other(-30, account: "b")]), .used),
            ("Claude, its week's use fell after another's earlier request",
             Self.end(on: Self.answer(.claude, at: 60, used: 0), others: [Self.other(30)]), .used),
            ("fewer left", Self.end(on: Self.answer(.claude, at: 60, left: 1)), .used),
            ("fewer left, a day later", Self.end(at: 86_399, on: Self.answer(.claude, at: 86_399, left: 1)), .used),
            ("fewer left in an answer from before the request", Self.end(on: Self.answer(.claude, at: 0, left: 1)), nil),
            ("no answer", Self.end(at: 9_000, on: nil), nil),
            ("expired", Self.end(.codex, at: 86_400, on: Self.answer(.codex, at: 86_400, left: nil)), .dropped),
            ("expired, no answer", Self.end(at: 86_400, on: nil), .dropped),
            ("Codex, still listed 599 s after it", Self.end(.codex, at: 700, on: Self.answer(.codex, at: 599)), nil),
            ("Codex, still listed 600 s after it", Self.end(.codex, at: 600, on: Self.answer(.codex, at: 600)), .dropped),
            ("Codex, the same on another week", Self.end(.codex, at: 600, on: Self.answer(.codex, at: 600, moved: 300)), .dropped),
            ("Codex, the same, an older build's", Self.end(.codex, at: 600, on: Self.answer(.codex, at: 600), olderBuild), .dropped),
            ("Claude, still listed 600 s after it", Self.end(at: 600, on: Self.answer(.claude, at: 600)), nil),
        ]
        for (name, end, expected) in rows { #expect(end == expected, "\(name)") }
    }

    /// An order made on a week at 80% for the grant, asked for before unless `first`, on an answer `at` seconds later.
    static func step(_ tool: Tool = .claude, first: Bool = false, at after: Double = 60, on answer: CreditListing?,
                     needsFull: Bool = false, week: Double = 400_000, mayGo: Bool = true,
                     others: [CreditAttempt] = []) -> CreditAttempt.Stay? {
        let credit = CreditFact(id: "a/g#1", account: "a", grant: "g", kind: .refill, expires: sent + 86_400,
                                needsFull: needsFull, usable: true)
        let order = CreditSender.Order(tool: tool, account: "a", credit: credit,
                                       week: Window(name: Window.week, minutes: 10_080, used: 80, ends: sent + week),
                                       allowed: .person)
        var attempt = first ? CreditAttempt(order, now: sent) : sent(tool) { _ in }
        attempt.order(order)
        return attempt.stays(answer, among: others, mayGo: mayGo, now: sent + after)
    }

    @Test("whether an order goes, on the answer it rests on")
    func stays() {
        let claude = Self.answer(.claude, at: 60), now = Self.answer(.claude, at: 0)
        let both = Self.answer(.claude, at: 0, others: true)
        let rows: [(String, CreditAttempt.Stay?, CreditAttempt.Stay?)] = [
            ("nothing against it", Self.step(on: claude), nil),
            ("a first request", Self.step(first: true, at: 0, on: now), nil),
            ("no answer", Self.step(on: nil), .wait),
            ("permission refused", Self.step(on: claude, mayGo: false), .wait),
            ("an answer from before the last request", Self.step(on: now), .wait),
            ("an answer ten minutes old", Self.step(at: 660, on: claude), nil),
            ("an answer over ten minutes old", Self.step(at: 661, on: claude), .wait),
            ("Codex, its use shows", Self.step(.codex, on: Self.answer(.codex, at: 60, left: nil), mayGo: false), .used),
            ("Codex, missing from an incomplete list", Self.step(.codex, on: Self.answer(.codex, at: 60, left: nil, complete: false)), nil),
            ("a first request, credit gone", Self.step(first: true, at: 0, on: Self.answer(.claude, at: 0, left: nil)), .wait),
            ("a grant asked for before, gone", Self.step(on: Self.answer(.claude, at: 60, left: nil)), .wait),
            ("its week moved five minutes", Self.step(on: Self.answer(.claude, at: 60, moved: 300)), .wait),
            ("its week moved a second less", Self.step(on: Self.answer(.claude, at: 60, moved: 299)), nil),
            ("its week's use fell a little", Self.step(on: Self.answer(.claude, at: 60, used: 79)), .wait),
            ("its week refilled", Self.step(on: Self.answer(.claude, at: 60, used: 0)), .used),
            ("its week ends in a minute", Self.step(on: Self.answer(.claude, at: 60, moved: 120 - 400_000), week: 120), .wait),
            ("needs a full week at 99%", Self.step(on: Self.answer(.claude, at: 60, used: 99), needsFull: true), .wait),
            ("needs a full week at 100%", Self.step(on: Self.answer(.claude, at: 60, used: 100), needsFull: true), nil),
            ("not usable now", Self.step(on: Self.answer(.claude, at: 60, usable: false)), .wait),
            ("as it expires", Self.step(first: true, at: 86_400, on: Self.answer(.claude, at: 86_400)), .wait),
            ("another's use may not show yet", Self.step(first: true, at: 0, on: both, others: [Self.other(3_600)]), .yield),
            ("another's use an hour old", Self.step(first: true, at: 0, on: both, others: [Self.other(3_601)]), nil),
            ("another's use, gone from the list, its week not refilled yet",
             Self.step(first: true, at: 0, on: now, others: [Self.spent(599)]), .yield),
            ("another's use, gone from the list, use back where it was",
             Self.step(first: true, at: 0, on: now, others: [Self.spent(600)]), nil),
            ("another's use, listed still and unnamed, that an answer showed before",
             Self.step(.codex, first: true, at: 0, on: Self.answer(.codex, at: 0), others: [Self.unnamed(60, shown: true)]), nil),
            ("the same, never shown",
             Self.step(.codex, first: true, at: 0, on: Self.answer(.codex, at: 0), others: [Self.unnamed(60, shown: nil)]), .yield),
            ("another's request that never showed",
             Self.step(first: true, at: 0, on: now, others: [Self.other(600, "pending")]), nil),
        ]
        for (name, step, expected) in rows { #expect(step == expected, "\(name)") }
    }

    @Test("open ten minutes from its last request", arguments: [(599.0, true), (600, false)])
    func open(after: Double, open: Bool) throws {
        var entry = ResetJournal.Entry(requestID: "r", started: Self.sent - 9_000, lastAttempt: Self.sent, state: "pending", creditID: "g")
        let key = "claude:a:1900086400:1"
        #expect(try #require(CreditAttempt(key: key, entry: entry)).open(Self.sent + after) == open)
        entry.state = "complete"
        #expect(try #require(CreditAttempt(key: key, entry: entry)).open(Self.sent) == false)
    }
}
