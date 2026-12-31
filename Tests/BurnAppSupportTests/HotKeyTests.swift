@testable import BurnAppSupport
import BurnCore
import Carbon
import Testing

@Suite("The global shortcut")
struct HotKeyTests {
    @Test func modifiersAreTheOnesMacOSRegisters() throws {
        #expect(HotKeyCode.modifiers(.standard) == UInt32(cmdKey))
        let all = try #require(Shortcut("ctrl+opt+shift+cmd+b"))
        #expect(HotKeyCode.modifiers(all) == UInt32(controlKey | optionKey | shiftKey | cmdKey))
    }

    @Test(arguments: [("ctrl+shift+escape", 53), ("ctrl+opt+f13", 105), ("ctrl+f20", 90), ("ctrl+opt+forwarddelete", 117),
                      ("ctrl+opt+left", 123), ("cmd+8", 28)])
    @MainActor func aKeyIsTheOneMacOSCallsThat(_ text: String, _ code: UInt32) throws {
        #expect(HotKeyCode.key(try #require(Shortcut(text))) == code)
    }

    @Test @MainActor func everyKeyTheSettingTakesHasAPlace() throws {
        let codes = try Shortcut.keys.map { key in
            let shortcut = try #require(Shortcut("ctrl+cmd+\(key)"))
            return try #require(HotKeyCode.key(shortcut), "\(key)")
        }
        #expect(Set(codes).count == Shortcut.keys.count)
    }
}
