import Foundation

/// Whether a Claude account has room on its plan, on its own fresh answer.
enum ClaudePlanRoom {
    /// The last check before an automatic switch onto a plan. Unless its own fresh answer says Claude can't charge
    /// for work past it, it goes live only with plan room in that answer: one picked at 98% that is full by now would
    /// bill. `known` is what the last read showed: a limit still running there that this answer leaves out may be full. One read
    /// without an end counts as running.
    static func allows(_ fresh: ClaudeUsageSnapshot?, known: ClaudeAccountUsage?, target: String,
                       blocks: [ClaudeAccountBlock], at: Date) -> Bool {
        guard let fresh else { return false }
        guard fresh.bills != false else { return true }
        // Claude names a five-hour limit only for a plan that has one. Every plan has a week, so none named is no answer.
        guard let week = fresh.weekly else { return false }
        func lost(_ now: UsageWindow?, _ before: UsageWindow?) -> Bool {
            now == nil && before.map { $0.resetsAt ?? .distantFuture > at } ?? false
        }
        guard !lost(fresh.fiveHour, known?.fiveHour), !lost(fresh.fable, known?.fable) else { return false }
        return [week, fresh.fiveHour, fresh.fable].compactMap(\.self).allSatisfy { $0.utilization < 100 }
            && !blocks.contains { $0.resetsAt > at && $0.accountUUID.caseInsensitiveCompare(target) == .orderedSame }
    }
}
