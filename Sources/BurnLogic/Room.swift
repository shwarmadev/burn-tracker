/// Everything one tool can still burn. Times are hours from now. Amounts are points: 1% of one account's week.
public struct Room: Equatable, Sendable {
    public static let week = 168.0

    struct Account: Equatable, Sendable {
        var left: Double
        /// When this week ends and the account is full again.
        var ends: Double
        var full: Double
        /// When it takes work again, if something other than its week stops it now.
        var opens: Double
        /// When its last points could go, if a limit other than its week is completely spent now. Never after `opens`.
        var lastOpens: Double
        /// Points past empty: Burn leaves the account before burning them, and comes back only when every account is empty
        /// or a credit needs this one at nothing.
        var tail: Double
        /// `tail` in a full account.
        var fullTail: Double
        /// When Burn may burn the tail, once every account is empty. Infinite: never.
        var tailOpens: Double

        /// A week that has already ended counts as the next one.
        init(left: Double, ends: Double, full: Double, opens: Double = 0, lastOpens: Double? = nil, tail: Double = 0,
                    fullTail: Double? = nil, tailOpens: Double = 0) {
            self.left = min(max(0, left), full)
            self.ends = ends
            self.full = full
            self.opens = opens
            self.lastOpens = lastOpens ?? opens
            self.tail = tail
            self.fullTail = fullTail ?? tail
            self.tailOpens = tailOpens
            refill(at: 0)
        }

        var isEmpty: Bool { left <= Room.dust }

        /// When a full week here could be worked on.
        var takesFullWeek: Double { tailOpens < .infinity ? lastOpens : opens }

        /// Starts every week that has begun by `now`. True if one did.
        @discardableResult
        mutating func refill(at now: Double) -> Bool {
            guard ends <= now + Room.dust else { return false }
            ends += Room.week * ((now + Room.dust - ends) / Room.week + 1).rounded(.down)
            fill()
            return true
        }

        /// A full account has no last points to wait for.
        mutating func fill() {
            (left, tail) = (full, fullTail)
            if tailOpens < .infinity { tailOpens = 0 }
        }
    }

    public struct Credit: Equatable, Sendable {
        public enum Kind: Sendable {
            /// Claude: the same week, full again.
            case refill
            /// Codex: a new week starts at once.
            case newWeek
        }
        /// Index into `accounts`.
        let account: Int
        let kind: Kind
        let expires: Double
        /// Only works while the account is empty.
        let needsEmpty: Bool

        init(account: Int, kind: Kind, expires: Double, needsEmpty: Bool = false) {
            self.account = account
            self.kind = kind
            self.expires = max(0, expires)
            self.needsEmpty = needsEmpty
        }
    }

    /// Paid use for a billing month. What is left of it ends with the month, and the next brings all of it back.
    public struct Month: Equatable, Sendable {
        static let length = 730.0
        /// Paid use nothing stops.
        static let endless = Month(left: .infinity, ends: .infinity, monthly: .infinity)
        public internal(set) var left: Double
        public private(set) var ends: Double
        public let monthly: Double

        public init(left: Double, ends: Double, monthly: Double) {
            self.left = max(0, left)
            self.ends = max(Room.dust, ends)
            self.monthly = monthly
        }

        /// Starts the month that has begun by `now`.
        mutating func renew(at now: Double) {
            guard ends <= now + Room.dust else { return }
            (left, ends) = (monthly, ends + Self.length)
        }
    }

    var accounts: [Account]
    var credits: [Credit] = []
    /// The paid use the owner is aiming for.
    var target: Month?

    /// What the plans give back, on average, per hour.
    var refillPace: Double { accounts.reduce(0) { $0 + $1.full } / Self.week }

    /// Less than this is nothing: far below what any meter can show.
    static let dust = 1e-6
}
