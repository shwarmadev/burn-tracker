// Made-up people and providers, worked by the real service: a day of each story in a plain run. `BURN_SIMULATE=60` runs
// that many days and judges them against hindsight; `BURN_SEEDS=1,2` and `BURN_STORY=credits` pick which.
import BurnAccounts
import BurnCore
import BurnLogic
import Foundation
import Testing
@testable import BurnControl

struct Story: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// Week ends are in hours. Every other time here is a share of the run.
    let plans: [Pool.Plan]
    /// Points a week asked of each tool by this Mac.
    let weekly: [Tool: Double]
    var grants: [Pool.Grant] = [], outages: [Pool.Outage] = [], gifts: [Pool.Gift] = []
    /// The other Mac, always on one account.
    var other: (account: String, weekly: Double)?
    var powers = [(0.0, Powers())]
    /// When the Mac is shut for nine hours, the service with it.
    var restarts: [Double] = []
    /// How often a reading, its credits or a switch fails, a credit's answer is lost, a switch is left unfinished, and
    /// somebody signs in during a poll.
    var fails = 0.0, lost = 0.0, stuck = 0.0, signIns = 0.0
    /// Every answer takes up to 40 seconds.
    var isSlow = false

    var tools: [Tool] { [.claude, .codex].filter { weekly[$0] != nil } }

    func pool(hours: Double) -> Pool {
        func scaled<Part>(_ parts: [Part], _ times: WritableKeyPath<Part, Double>...) -> [Part] {
            parts.map { part in times.reduce(into: part) { $0[keyPath: $1] *= hours } }
        }
        return Pool(plans: scaled(plans, \.joins), grants: scaled(grants, \.from, \.expires),
                    outages: scaled(outages, \.from, \.to), gifts: scaled(gifts, \.at))
    }

    private static let four: [Pool.Plan] = [
        .init(id: "a", tool: .claude, used: 90, ends: 60), .init(id: "b", tool: .claude, used: 60, ends: 20, bills: true),
        .init(id: "c", tool: .claude, used: 70, ends: 100), .init(id: "p", tool: .claude, used: 80, ends: 140, bills: true),
    ]
    private static let two: [Pool.Plan] = [
        .init(id: "x", tool: .codex, used: 85, ends: 50), .init(id: "y", tool: .codex, used: 60, ends: 120),
    ]
    private static let refills: [Pool.Grant] = [
        .init(id: "g1", account: "a", kind: .refill, from: 0, expires: 0.5, needsFull: true),
        .init(id: "g2", account: "c", kind: .refill, from: 0.2, expires: 0.9, uses: 2),
    ]
    private static let newWeeks: [Pool.Grant] = [
        .init(id: "n1", account: "x", kind: .newWeek, from: 0, expires: 0.4),
        .init(id: "n2", account: "y", kind: .newWeek, from: 0.3, expires: 0.95, uses: 2),
    ]
    private static let paying = Powers(paid: true, payer: "p")

    static let all = steady + troubled

    private static let steady: [Story] = [
        Story(testDescription: "one account", plans: [four[0]], weekly: [.claude: 130],
              grants: [.init(id: "g", account: "a", kind: .refill, from: 0, expires: 0.7, uses: 2)], restarts: [0.3]),
        Story(testDescription: "a gift, a login that dies and work refused", plans: four,
              weekly: [.claude: 380], outages: [.init(account: "c", kind: .login, from: 0.3, to: 0.4),
                                                .init(account: "a", kind: .work, from: 0.6, to: 0.62)],
              gifts: [.init(account: "a", at: 0.45)], other: ("c", 40), restarts: [0.25, 0.7], fails: 0.02),
        Story(testDescription: "accounts of different sizes",
              plans: [.init(id: "a", tool: .claude, used: 90, ends: 60),
                      .init(id: "b", tool: .claude, used: 50, ends: 30, size: 4),
                      .init(id: "c", tool: .claude, used: 70, ends: 100)], weekly: [.claude: 550]),
        Story(testDescription: "credits of both kinds, lost answers and another Mac", plans: four + two,
              weekly: [.claude: 480, .codex: 260], grants: refills + newWeeks,
              gifts: [.init(account: "c", at: 0.6, grant: "g2")],
              other: ("c", 40), fails: 0.02, lost: 0.3),
        Story(testDescription: "a target set, changed and cleared, and a gift", plans: four, weekly: [.claude: 480],
              gifts: [.init(account: "p", at: 0.55)],
              powers: [(0, paying), (0.2, Powers(paid: true, payer: "p", target: 400)),
                       (0.5, Powers(paid: true, payer: "p", target: 900)), (0.8, paying)], restarts: [0.5]),
        Story(testDescription: "plans with a week alone, credits and a paid target",
              plans: four.map { plan in var plan = plan; plan.weekAlone = true; return plan }, weekly: [.claude: 480],
              grants: refills, powers: [(0, Powers(paid: true, payer: "p", target: 400))], restarts: [0.4], fails: 0.02),
        Story(testDescription: "switching off", plans: four, weekly: [.claude: 480], grants: refills,
              powers: [(0, Powers(switching: false, paid: true, payer: "p"))]),
        Story(testDescription: "resets denied", plans: four + two, weekly: [.claude: 480, .codex: 260],
              grants: refills + newWeeks, powers: [(0, Powers(resets: false, paid: true, payer: "p"))]),
        Story(testDescription: "paid denied", plans: four, weekly: [.claude: 480], grants: refills,
              powers: [(0, Powers(payer: "p", target: 400))]),
    ]

    private static let troubled: [Story] = [
        Story(testDescription: "slow answers", plans: four, weekly: [.claude: 480], grants: refills, isSlow: true),
        Story(testDescription: "a moving switch point, a new account and sign-ins",
              plans: Array(four.dropLast()) + [.init(id: "n", tool: .claude, used: 20, ends: 90, joins: 0.4)],
              weekly: [.claude: 380], powers: [(0, Powers()), (0.3, Powers(threshold: 95)), (0.6, Powers(threshold: 99))],
              restarts: [0.5], signIns: 0.03),
        Story(testDescription: "a paused credit, a shared grant name and switches refused", plans: four,
              weekly: [.claude: 480], grants: [
                  .init(id: "g", account: "a", kind: .refill, from: 0, expires: 0.6, isPaused: true),
                  .init(id: "g", account: "c", kind: .refill, from: 0, expires: 0.7),
                  .init(id: "h", account: "a", kind: .refill, from: 0.1, expires: 0.9),
              ], outages: [.init(account: "c", kind: .switching, from: 0.1, to: 0.2),
                           .init(account: "b", kind: .switching, from: 0.4, to: 0.5)]),
        Story(testDescription: "switches left unfinished, paid use and credits", plans: four + two,
              weekly: [.claude: 480, .codex: 260], grants: refills + newWeeks, powers: [(0, paying)], restarts: [0.35],
              lost: 0.3, stuck: 0.3, signIns: 0.01),
    ]

    /// Stories that may lose more than 3%, and how much at most. After a slow day, the last day's pace spends a credit
    /// that had weeks left. On the owner's real days no longer look back did better, so rule 5 keeps it.
    static let knownMisses = [
        "one account": 0.032,
        "credits of both kinds, lost answers and another Mac": 0.04,
        "paid denied": 0.045,
        "slow answers": 0.045,
        "switches left unfinished, paid use and credits": 0.05,
    ]

    /// The owner left every power Burn needs on, so its work can be judged against hindsight.
    var isJudged: Bool { powers.allSatisfy { $0.1.switching && ($0.1.resets || grants.isEmpty) } }
}

struct SimulatorTests {
    private static let settings = ProcessInfo.processInfo.environment
    static let days = settings["BURN_SIMULATE"].flatMap { Double($0) }
    static let seeds = settings["BURN_SEEDS"]?.split(separator: ",").compactMap { UInt64($0) } ?? [1]
    static let chosen = Story.all.filter { story in
        settings["BURN_STORY"].map(story.testDescription.contains) ?? true
    }

    /// One story at a time: together they would hold every shared thread of a small Mac, and tests that wait would fail.
    @Test(.serialized, arguments: chosen, seeds)
    func burnsWellAndBreaksNoRule(_ story: Story, seed: UInt64) async throws {
        let (world, hindsight) = try await Simulation(story: story, days: Self.days ?? 1, seed: seed).run()
        #expect(world.faults.isEmpty, "\(world.faults.count): \(world.faults.prefix(6).joined(separator: "; "))")
        guard Self.days != nil else { return }
        let work = world.pool.done, best = hindsight.best(), noCredits = hindsight.noCredits
        func off(_ other: Double) -> String { String(format: "%+.2f%%", (work / other - 1) * 100) }
        let grants = world.pool.grants, used = grants.reduce(0) { $0 + $1.used }, uses = grants.reduce(0) { $0 + $1.uses }
        print("\(story.testDescription), seed \(seed): Burn \(Int(work)), hindsight \(Int(best)) (\(off(best))),",
              "no credits \(Int(noCredits)) (\(off(noCredits))); credits \(used)/\(uses), switches \(world.switches),",
              "paid \(Int(world.paid)), charged \(Int(world.charged)), stopped \(Int(world.dry)) h")
        guard story.isJudged else { return }
        #expect(work >= (1 - Story.knownMisses[story.testDescription, default: 0.03]) * best)
        if !grants.isEmpty { #expect(work > noCredits) }
    }
}
