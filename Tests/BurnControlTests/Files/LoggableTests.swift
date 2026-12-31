@testable import BurnControl
import Testing

struct LoggableTests {
    @Test func aLoggedLineCannotSplitOrCarryEscapes() {
        let raw = "a\nb\r2026-12-27T00:00:00Z forged\u{1b}[31mred\u{0}\u{202e}rtl\u{2028}c\td"
        let line = loggable(raw)
        #expect(!line.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        #expect(!line.contains("\n") && !line.contains("\r") && !line.contains("\u{2028}"))
        #expect(line.contains("forged") && line.contains("red"), "the words stay")
    }

    @Test func plainTextIsUnchanged() {
        #expect(loggable("switched claude to b@example.com (5h 92%)") == "switched claude to b@example.com (5h 92%)")
    }
}
