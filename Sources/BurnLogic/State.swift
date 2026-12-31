/// What is true of one tool right now. Times are hours from now, meters are percent used.
public struct State: Equatable, Sendable {
    public struct Meter: Equatable, Sendable {
        public let used: Double
        /// When it is empty again.
        public let ends: Double

        public init(used: Double, ends: Double) {
            self.used = used
            self.ends = ends
        }
    }

    public struct Account: Equatable, Sendable {
        public let id: String
        /// The last known week; nil if it was never read.
        public let week: Meter?
        /// Shorter or narrower limits, such as five hours or one model.
        public let others: [Meter]
        /// The reading is recent enough to move here.
        public let isReadable: Bool
        /// Hours until a limit it refused work for resets, without end for a login that is turned away; nil if it isn't
        /// refusing.
        public let refusesFor: Double?
        /// Work past its plan would be charged for. True when Burn doesn't know.
        public let bills: Bool
        /// Points one of its percent is worth, when accounts differ in size.
        public let size: Double

        public init(id: String, week: Meter?, others: [Meter] = [], isReadable: Bool = true, refusesFor: Double? = nil,
                    bills: Bool = false, size: Double = 1) {
            self.id = id
            self.week = week
            self.others = others
            self.isReadable = isReadable
            self.refusesFor = refusesFor
            self.bills = bills
            self.size = size
        }
    }

    public struct Credit: Equatable, Sendable {
        public let id: String
        public let account: String
        public let kind: Room.Credit.Kind
        /// The last moment Burn would still use it, a little before it really expires.
        public let expires: Double
        /// Only works once the account is at 100%.
        public let needsFull: Bool

        public init(id: String, account: String, kind: Room.Credit.Kind, expires: Double, needsFull: Bool = false) {
            self.id = id
            self.account = account
            self.kind = kind
            self.expires = expires
            self.needsFull = needsFull
        }
    }

    public var accounts: [Account]
    /// Id of the account in use.
    public var active: String?
    public var credits: [Credit]
    /// Percent used at which an account counts as empty.
    public var switchPoint: Double
    /// The one account allowed to go past its plan on paid use; nil when the owner hasn't allowed any.
    public var payer: String?
    /// What the provider's own monthly limit still lets the payer be charged; nil when it sets none or didn't say.
    public var limit: Room.Month?
    /// The payer's prepaid credit at its provider is used up: paid use waits for the owner to top it up.
    public var needsTopUp: Bool
    public var target: Room.Month?
    /// US$ a point costs on paid use; nil until it is learned.
    public var price: Double?
    public var history: History
    public var lastHour: LastHour

    public init(accounts: [Account], active: String?, credits: [Credit] = [], switchPoint: Double = 98,
                payer: String? = nil, limit: Room.Month? = nil, needsTopUp: Bool = false, target: Room.Month? = nil,
                price: Double? = nil, history: History, lastHour: LastHour) {
        self.accounts = accounts
        self.active = active
        self.credits = credits
        self.switchPoint = switchPoint
        self.payer = payer
        self.limit = limit
        self.needsTopUp = needsTopUp
        self.target = target
        self.price = price
        self.history = history
        self.lastHour = lastHour
    }

    /// Can be used past the switch point without a charge the owner hasn't allowed.
    func isSafe(_ account: Account) -> Bool { !account.bills || account.id == payer }

    /// Accounts with a week to burn: the ones a decision plans over.
    public var planned: [Account] { accounts.filter { $0.week != nil && !$0.isGone } }

    /// Hours until its last points can go too, once it stops refusing work. Never if they would be charged for or Burn
    /// can't see it.
    func tailOpens(_ account: Account) -> Double { isSafe(account) && account.isReadable ? account.refusesFor ?? 0 : .infinity }

    /// Percent used at which an account has nothing left that Burn may use.
    func limit(_ account: Account) -> Double { isSafe(account) ? 100 : switchPoint }

    /// The payer, while paid use on it works.
    var openPayer: Account? { accounts.first { $0.id == payer && $0.bills && $0.takesWork(under: .infinity) } }

    /// The account in use, when Burn can't see it but it still takes work: Burn stays on it.
    var unreadButWorking: Account? {
        accounts.first { $0.id == active && $0.refusesFor == nil && (!$0.isReadable || $0.week == nil) }
    }

    /// The credit works now, or can once its account is worked down to nothing. Never on an account Burn can't see.
    func canUse(_ credit: Credit, on account: Account) -> Bool {
        guard account.isReadable else { return false }
        guard credit.needsFull, let used = account.week?.used, used < 100 else { return true }
        guard isSafe(account) else { return false }
        return used < switchPoint || (account.takesWork(under: 100) && unreadButWorking == nil)
    }
}

extension State.Account {
    /// Burn can see it, it isn't refusing, and every limit is under `limit`.
    func takesWork(under limit: Double) -> Bool {
        guard isReadable, refusesFor == nil, let week else { return false }
        return ([week] + others).allSatisfy { $0.used < limit }
    }

    /// Its login is turned away: whatever it last held can't be burned.
    var isGone: Bool { refusesFor == .infinity }

    /// Hours until everything but its week is under `limit`. While the week is spent, a refusal is only the week's.
    func blocked(under limit: Double, switchPoint: Double) -> Double {
        let refused = (week?.used ?? 0) < switchPoint ? refusesFor ?? 0 : 0
        return others.filter { $0.used >= limit }.map(\.ends).reduce(refused, max)
    }

    /// Hours until it takes work again, going by the last reading. Nil if it has never been read.
    func opens(_ limit: Double) -> Double? {
        guard let week else { return refusesFor }
        return ([week] + others).filter { $0.used >= limit }.map(\.ends).reduce(refusesFor ?? 0, max)
    }
}
