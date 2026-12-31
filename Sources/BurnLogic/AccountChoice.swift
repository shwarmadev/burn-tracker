/// Rules 1 and 7: which account to work on.
public enum AccountChoice: Equatable, Sendable {
    case use(String)
    /// Every account is past the switch point: this one's last points.
    case lastPoints(String)
    /// Every plan is empty: paid use on this account.
    case pay(String)
    /// Nothing left. Wait on this account; one of them has room again in this many hours.
    case wait(String, hours: Double)
    /// Burn can't tell when any account has room again, or every place to wait would be charged for and the account in
    /// use isn't one of Burn's.
    case unknown

    public var account: String? {
        switch self {
        case .use(let id), .lastPoints(let id), .pay(let id): id
        case .wait(let id, _): id
        case .unknown: nil
        }
    }

    /// `ends` is when an account's room dies: its week, or a planned credit's expiry if that is sooner.
    static func choose(_ state: State, ends: (State.Account) -> Double) -> AccountChoice {
        if let unread = state.unreadButWorking { return .use(unread.id) }
        func soonest(_ accounts: [State.Account], under limit: Double) -> String? {
            accounts.filter { $0.takesWork(under: limit) }
                .min { (ends($0), $0.id == state.active ? 0 : 1) < (ends($1), $1.id == state.active ? 0 : 1) }?.id
        }
        if let id = soonest(state.accounts, under: state.switchPoint) { return .use(id) }
        if let id = soonest(state.accounts.filter(state.isSafe), under: 100) { return .lastPoints(id) }
        if let payer = state.openPayer {
            // An account Burn can't read may still have room, so paid use never starts while there is one.
            let mayHaveRoom = state.accounts.contains {
                !$0.isReadable && ($0.opens(state.limit($0)) ?? 0) == 0
            }
            if payer.id == state.active || !mayHaveRoom { return .pay(payer.id) }
        }

        // Wait where room returns first, but only on an account Burn can read and that can't be charged for: work that
        // carries on while waiting is work on that account. With no such account, stay.
        let returns = state.accounts.filter { $0.isReadable || $0.id == state.active }.compactMap { account in
            account.opens(state.limit(account)).map { (account: account, hours: $0) }
        }.filter { $0.hours < .infinity }
        guard let hours = returns.map(\.hours).min() else { return .unknown }
        let free = returns.filter { !$0.account.bills && $0.account.isReadable }
            .min { ($0.hours, $0.account.id == state.active ? 0 : 1) < ($1.hours, $1.account.id == state.active ? 0 : 1) }
        guard let place = free?.account.id ?? state.accounts.first(where: { $0.id == state.active })?.id else {
            return .unknown
        }
        return .wait(place, hours: hours)
    }
}
