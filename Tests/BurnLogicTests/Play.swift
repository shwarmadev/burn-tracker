@testable import BurnLogic

/// The same numbers on every run.
struct Seeded: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: Int) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func hours(_ range: ClosedRange<Double>) -> Double { .random(in: range, using: &self) }
}

/// Plays weeks forward in half hours, sharing no code with the module's own walk, so the two can disagree.
struct Play {
    static let step = 0.5
    var accounts: [Room.Account]
    var credits: [Room.Credit]
    var now = 0.0
    var work = 0.0
    /// Hours in which nothing could be burned.
    var dry = 0.0
    /// Points still there when a week ended.
    var lost = 0.0

    init(_ room: Room) { (accounts, credits) = (room.accounts, room.credits) }

    var room: Room {
        Room(accounts: accounts.map { .init(left: $0.left, ends: $0.ends - now, full: $0.full) },
             credits: credits.map { .init(account: $0.account, kind: $0.kind, expires: $0.expires - now) })
    }

    mutating func use(_ credit: Int) {
        let spent = credits.remove(at: credit)
        accounts[spent.account].left = accounts[spent.account].full
        if spent.kind == .newWeek { accounts[spent.account].ends = now + Room.week }
    }

    /// Burns for one step, from the accounts in the order given.
    mutating func burn(_ pace: Double, order: [Int]) {
        var need = pace * Self.step
        for index in order {
            let burned = min(need, accounts[index].left)
            accounts[index].left -= burned
            need -= burned
            work += burned
        }
        dry += pace > 0 ? need / pace : 0
        now += Self.step
        for index in accounts.indices where accounts[index].ends <= now + 1e-9 {
            lost += accounts[index].left
            accounts[index].left = accounts[index].full
            accounts[index].ends += Room.week
        }
        credits.removeAll { $0.expires <= now + 1e-9 }
    }

    /// Accounts by when their room dies, as rule 1 has it.
    func order(_ planned: Set<Int> = []) -> [Int] {
        accounts.indices.sorted { dies($0, planned) < dies($1, planned) }
    }

    private func dies(_ account: Int, _ planned: Set<Int>) -> Double {
        planned.filter { credits[$0].account == account }.map { credits[$0].expires }
            .reduce(accounts[account].ends, min)
    }
}

extension Room {
    static func seeded(_ random: inout Seeded, accounts: ClosedRange<Int>, credits: ClosedRange<Int> = 0...0) -> Room {
        let count = Int.random(in: accounts, using: &random)
        // Whole half hours, so the test's own clock lands on every end.
        func moment(_ range: ClosedRange<Double>) -> Double { (random.hours(range) * 2).rounded() / 2 }
        return Room(
            accounts: (0..<count).map { _ in .init(left: random.hours(0...98), ends: moment(1...167), full: 98) },
            credits: (0..<Int.random(in: credits, using: &random)).map { _ in
                .init(account: Int.random(in: 0..<count, using: &random), kind: Bool.random(using: &random) ? .refill : .newWeek,
                      expires: moment(1...400))
            }
        )
    }
}

extension LastHour {
    /// This many points, read every five minutes.
    static func steady(_ points: Double) -> LastHour {
        LastHour((0..<12).map { .init(from: Double($0 - 12) / 12, to: Double($0 - 11) / 12, points: points / 12) })
    }
}
