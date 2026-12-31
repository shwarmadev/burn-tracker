import BurnCore
import BurnLogic
import Foundation

public struct MenuLabel: Equatable, Sendable {
    /// No report to read shows "Burn". `now` is the clock as the label is drawn.
    public init(_ report: Report?, now: Date) {
        let style = report?.menuBar ?? .numbers
        self.init(items: (report?.tools ?? []).map { Item(tool: $0.tool, value: Self.value($0, style: style, now: now)) }, style: style)
    }

    private static func value(_ tool: Report.ToolReport, style: MenuBarStyle, now: Date) -> Value {
        if tool.signedOut { return .signedOut }
        guard tool.isFresh(now) else { return .missing }
        if let level = tool.level { return .burning(level, rate: style == .numbers ? rate(tool.pace) : nil) }
        if let returns = tool.roomReturns {
            return returns > now ? .returns(shortWait(returns.timeIntervalSince(now))) : .anyMinute
        }
        // On paid use no plan has room, so there is a rate and nothing to compare it with.
        if style == .numbers, tool.covers != 0, let paid = tool.forecast?.paid.first, paid.from <= now, paid.to.map({ now < $0 }) ?? true {
            return .burning(nil, rate: rate(tool.pace))
        }
        return style == .numbers && tool.covers == 0 && tool.day == nil ? .learning : .missing
    }

    init(items: [Item], style: MenuBarStyle) { (self.items, self.style) = (items, style) }

    /// "0.7", "12" from ten up, or "<0.1": the menu bar has room for one decimal.
    static func rate(_ pace: Double) -> String {
        pace < 0.05 ? "<0.1" : String(format: pace < 9.95 ? "%.1f" : "%.0f", pace)
    }

    /// "45m", "3h" or "2d", at most "99d": the menu bar has room for a few letters.
    static func shortWait(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((min(seconds, 99 * 86_400) / 60).rounded(.up)))
        if minutes < 60 { return "\(minutes)m" }
        let hours = Int((Double(minutes) / 60).rounded())
        return hours < 48 ? "\(hours)h" : "\(Int((Double(hours) / 24).rounded()))d"
    }

    enum Value: Equatable {
        case signedOut, missing
        /// No pace yet: a first reading, or paid use before Burn knows what 1% is worth. Numbers only.
        case learning
        /// `rate` is the last hour's burn in %/h, nil where a dial shows the level instead. The level is nil on paid use.
        case burning(Level?, rate: String? = nil)
        /// Nothing left to burn: room returns in this long.
        case returns(String)
        /// The time room returns has passed and no new reading shows it yet.
        case anyMinute

        var text: String {
            switch self {
            case .signedOut: "signed out"
            case .missing: "no reading"
            case .learning: "learning"
            case .burning(let level, let rate): level == .idle ? "idle" : [rate.map { $0 + "%/h" }, level?.words].compactMap { $0 }.joined(separator: " ")
            case .returns(let wait): "room returns in \(wait)"
            case .anyMinute: "room returns any minute"
            }
        }
    }

    struct Item: Equatable {
        let tool: Tool
        let value: Value
    }

    let items: [Item]
    let style: MenuBarStyle

    /// Nothing to compare yet, so one word stands for every tool.
    var isLearning: Bool { !items.isEmpty && items.allSatisfy { $0.value == .learning } }

    public var accessibilityLabel: String {
        if items.isEmpty { return "Burn" }
        return items.map { "\($0.tool.name) \($0.value.text)" }.joined(separator: ", ")
    }
}
