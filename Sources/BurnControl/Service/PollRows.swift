import BurnAccounts
import BurnCore
import Foundation

/// The readings of a poll worth keeping, as the store holds them. History takes these and nothing else of the poll, so it
/// is the same after a restart.
public struct PollRows: Equatable, Sendable {
    public private(set) var samples: [Sample] = [], spend: [Spend] = [], quota: [Quota] = []

    /// Each account's first answer, if it is fresh: an older one again was kept when it came. One from no known time, or
    /// from after now, says where the account stands but not when it got there.
    init(_ poll: Poll, tool: Tool, now: Date) {
        var taken: Set<String> = []
        for reading in poll.readings where taken.insert(reading.account).inserted {
            guard reading.at >= poll.at, (now - Store.keep ... now).contains(reading.at) else { continue }
            let at = Store.kept(reading.at), week = reading.windows.first { $0.name == Window.week }
            if tool == .antigravity {
                guard reading.login == .ok, let week else { continue }
                quota.append(Quota(at: at, group: reading.account, weekPct: week.used, weekResetsAt: Store.kept(week.ends)))
                continue
            }
            if let paid = reading.paid { spend.append(Spend(account: reading.account, at: at, paid: paid)) }
            let five = reading.windows.first { $0.name == Window.fiveHour && $0.minutes == 300 }
            let isRead = reading.login == .ok && (week != nil || five != nil)
            // Only Claude has paid use, so only its answer that nothing can be charged says anything alone.
            guard isRead || tool == .claude && reading.bills == false else { continue }
            samples.append(Sample(at: at, tool: tool, account: reading.account, weekPct: isRead ? week?.used : nil,
                                  weekResetsAt: isRead ? week.map { Store.kept($0.ends) } : nil,
                                  fiveHourPct: isRead ? five?.used : nil, plan: isRead ? reading.plan : nil, bills: reading.bills))
        }
    }
}
