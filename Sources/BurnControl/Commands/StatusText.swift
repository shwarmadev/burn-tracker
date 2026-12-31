// `burn status` as plain text: the service's state from status.json, then each tool from report.json,
// or from status.json when the report is missing or old.
import BurnAccounts
import BurnCore
import Foundation

public enum StatusText {
    public static func render(_ status: ControlStatus, report: Report?, now: Date) -> String {
        var lines = ["State: \(status.state)\(status.usageOnly ? " (usage-only)" : "")"]
        if let message = status.message { lines.append("Message: \(message)") }
        if let sessions = status.codexSessions { lines.append("Codex sessions: \(sessions)") }
        if let reason = status.codexKeychain { lines.append(reason) }
        guard let report, !isOld(report, now: now) else {
            lines.append(report.map { "The report is \(age($0.writtenAt, now: now)) old, so this is what the service last read." } ?? "No report yet.")
            return (lines + accounts(status, now: now)).joined(separator: "\n")
        }
        lines += report.notices.map { "Notice: \($0)" }
        for tool in report.tools { lines += [""] + text(tool, now: now) }
        return lines.joined(separator: "\n")
    }

    static func isOld(_ report: Report, now: Date) -> Bool {
        now.timeIntervalSince(report.writtenAt) > ControlDoctor.reportLimit
    }

    private static func accounts(_ status: ControlStatus, now: Date) -> [String] {
        let due = ControlDoctor.signInsDue(status)
        func row(_ provider: String, _ id: String, _ email: String, _ active: Bool, _ week: UsageWindow?) -> String {
            line(id: id, email: email, active: active, left: week.map { 100 - $0.utilization }, resets: week?.resetsAt,
                 needsSignIn: due.contains { $0.provider == provider && $0.id == id }, note: nil, now: now)
        }
        let claude = status.claudeAccounts.map { row("claude", $0.accountUUID, $0.email, $0.isActive, $0.weekly) }
        let codex = status.codexAccounts.map { row("codex", $0.accountID, $0.email, $0.isActive, $0.weekly) }
        return (claude.isEmpty ? [] : ["", "Claude:"] + claude) + (codex.isEmpty ? [] : ["", "Codex:"] + codex)
    }

    private static func line(id: String, email: String?, active: Bool, left: Double?, resets: Date?, needsSignIn: Bool, note: String?, now: Date) -> String {
        // Once its week has ended, what was left waits for a new reading.
        let current = resets.map { $0 > now } ?? true ? left : nil
        var parts = [current.map { "\(clampedInt($0.rounded()))% left" } ?? "? left"]
        if let resets { parts.append("resets \(ahead(resets, now: now) ?? "any minute")") }
        if needsSignIn { parts.append("needs a sign-in") }
        if let note { parts.append(note) }
        return "\(active ? "*" : " ") \(email.map { "\($0) [\(id)]" } ?? id)  \(parts.joined(separator: "  "))"
    }

    private static func text(_ tool: Report.ToolReport, now: Date) -> [String] {
        var heading = pace(tool, now: now)
        // Once the next reset has passed, what is left waits for a new reading.
        if tool.isFresh(now), tool.nextReset.map({ $0 > now }) ?? true, let left = tool.left {
            heading.append("\(clampedInt(left.rounded()))% left")
        }
        if let read = tool.readAt { heading.append("\(tool.isFresh(now) ? "read" : "last read") \(age(read, now: now)) ago") }
        var lines = ["\(tool.tool.name): \(heading.joined(separator: ", "))"]
        lines += tool.accounts.map { account in
            line(id: account.id, email: account.email, active: account.id == tool.active,
                 left: tool.isFresh(now) ? account.left : nil, resets: account.resets,
                 needsSignIn: account.signIn != .ok, note: account.note, now: now)
        }
        if let credits = tool.credits, let next = credits.map(\.expires).min() {
            lines.append("  Reset credits: \(credits.count), the first expires \(ahead(next, now: now) ?? "any minute")")
        }
        if let target = tool.target {
            let budget = "\(Money.budget(target.amount)) \(target.currency)"
            lines.append(target.spent.map { "  Paid: \(Money.amount($0)) of \(budget) this month" }
                ?? "  Paid: waiting for this month's spend, of \(budget)")
        }
        if !tool.reopen.isEmpty { lines.append("  Reopen: \(tool.reopen.joined(separator: ", "))") }
        if !tool.startAgain.isEmpty { lines.append("  Start again: \(tool.startAgain.joined(separator: ", "))") }
        return lines
    }

    private static func pace(_ tool: Report.ToolReport, now: Date) -> [String] {
        if tool.signedOut { return ["signed out"] }
        guard tool.isFresh(now) else { return ["no reading"] }
        if let level = tool.level { return ["\(rate(tool.pace)) (\(level.words))", "just right is \(rate(tool.ideal))"] }
        if let room = tool.roomReturns {
            return ["nothing left to burn", "room returns \(ahead(room, now: now) ?? "any minute")"]
        }
        return [tool.covers == 0 ? "no pace yet" : rate(tool.pace)]
    }

    /// "3.80%/h", "12.5%/h".
    private static func rate(_ pace: Double) -> String { String(format: pace < 9.995 ? "%.2f%%/h" : "%.1f%%/h", pace) }

    /// `Int(_:)` traps on NaN, infinity and anything past Int's range, and these files are
    /// read from disk: a bad number prints as a large or zero value, never a crash.
    static func clampedInt(_ value: Double) -> Int {
        guard !value.isNaN else { return 0 }
        let limit = 1e15
        return Int(min(max(value, -limit), limit))
    }

    /// "in 3m": how long until `date`, rounded up as the page and the menu do. Nil once it has passed.
    static func ahead(_ date: Date, now: Date) -> String? {
        date > now ? "in \(length(clampedInt((date.timeIntervalSince(now) / 60).rounded(.up))))" : nil
    }

    /// How long ago `date` was.
    static func age(_ date: Date, now: Date) -> String { length(max(0, clampedInt(now.timeIntervalSince(date) / 60))) }

    /// "3m", "2h 5m", "1d 4h".
    private static func length(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes / (24 * 60))d \(minutes / 60 % 24)h"
    }
}
