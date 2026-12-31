import BurnCore
import Foundation
import Testing

@Suite("The shortcut setting")
struct ShortcutTests {
    @Test(arguments: [
        ("cmd+8", "cmd+8", "⌘8"), ("Shift+Cmd+B", "shift+cmd+b", "⇧⌘B"), ("ctrl+opt+space", "ctrl+opt+space", "⌃⌥Space"),
        ("ctrl+f12", "ctrl+f12", "⌃F12"), ("ctrl+f13", "ctrl+f13", "⌃F13"), ("ctrl+shift+escape", "ctrl+shift+escape", "⌃⇧⎋"),
        ("ctrl+opt+right", "ctrl+opt+right", "⌃⌥→"), ("cmd+shift+/", "shift+cmd+/", "⇧⌘/"),
    ])
    func reads(_ text: String, _ saved: String, _ label: String) throws {
        let shortcut = try #require(Shortcut(text))
        #expect(shortcut.text == saved)
        #expect(shortcut.label == label)
        #expect(try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(shortcut)) == shortcut)
    }

    @Test("one that would get in the way of typing or of every app is refused", arguments: [
        "", "8", "b", "shift+b", "opt+8", "cmd+c", "ctrl+c", "cmd+left", "cmd+,", "cmd+space", "cmd", "cmd+", "+8", "cmd++8", "cmd+cmd+8",
        "cmd+f21", "cmd+escape", "cmd+é", "cmd+shift", "command+8", "cmd+8+shift", "cmd + 8",
    ])
    func refuses(_ text: String) {
        #expect(Shortcut(text) == nil)
    }
}
