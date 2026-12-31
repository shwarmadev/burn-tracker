// The menu bar item as numbers: each company's logo and its last hour's burn in %/h.
import AppKit
import BurnLogic

extension MenuLabel {
    private static let mark: CGFloat = 12, inset: CGFloat = 2, gap: CGFloat = 6
    /// Between the ends of the background and its words.
    private static let padding: CGFloat = 2.5

    var numbersWidth: CGFloat {
        if isLearning { return Self.width(Self.learning).rounded(.up) }
        return items.reduce(-Self.gap) { $0 + Self.gap + Self.mark + Self.inset + Self.width($1.value.words) }.rounded(.up)
    }

    /// Only the logos follow the menu bar's appearance. White words on a background of their own read on any wallpaper.
    func drawNumbers(dark: Bool) {
        if isLearning { return Self.draw(Self.learning, on: .plain, x: 0) }
        var x: CGFloat = 0
        for item in items {
            item.tool.mark(dark: dark)?.draw(in: NSRect(x: x, y: 3.5, width: Self.mark, height: Self.mark))
            x += Self.mark + Self.inset
            let words = item.value.words
            Self.draw(words, on: item.value.background, x: x)
            x += Self.width(words) + Self.gap
        }
    }

    private static func width(_ words: NSAttributedString) -> CGFloat { words.size().width + 2 * padding }

    /// Capitals and digits are centred on the logo.
    private static func draw(_ words: NSAttributedString, on background: NSColor, x: CGFloat) {
        background.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: 2, width: width(words), height: 15), xRadius: 4, yRadius: 4).fill()
        words.draw(at: NSPoint(x: x + padding, y: 5.6 + NSFont.systemFont(ofSize: 11).descender))
    }

    private static var learning: NSAttributedString {
        NSAttributedString(string: "Learning…", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white])
    }
}

private extension NSColor {
    static let right = NSColor(0x0a8f45), wrong = NSColor(0xe0162b), plain = NSColor(0x5f5f64)
}

private extension MenuLabel.Value {
    /// Green for about right, red for too fast or signed out, and grey for the rest.
    var background: NSColor {
        switch self {
        case .signedOut, .burning(.over, _), .burning(.wayOver, _): .wrong
        case .burning(.ideal, _): .right
        case .missing, .learning, .returns, .anyMinute, .burning: .plain
        }
    }

    /// Red alone can't be the only sign of too fast a burn, so that number is bold and ends in "!".
    var words: NSAttributedString {
        switch self {
        case .signedOut: return text("Sign in")
        case .missing: return text("–")
        case .learning: return text("…")
        case .returns(let wait): return text("Back in \(wait)")
        case .anyMinute: return text("Back soon")
        case .burning(let level, let rate):
            guard level != .idle, let rate else { return text("Idle") }
            let isFast = level == .over || level == .wayOver, weight: NSFont.Weight = isFast ? .bold : .between
            let words = text(rate, weight: weight)
            words.append(text("%/h", size: 9.5, weight: weight))
            if isFast { words.append(text("!", weight: weight)) }
            return words
        }
    }

    private func text(_ string: String, size: CGFloat = 11, weight: NSFont.Weight = .between) -> NSMutableAttributedString {
        NSMutableAttributedString(string: string, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.white, .kern: -0.2,
        ])
    }
}

private extension NSFont.Weight {
    /// Halfway from medium to semibold.
    static let between = Self((medium.rawValue + semibold.rawValue) / 2)
}
