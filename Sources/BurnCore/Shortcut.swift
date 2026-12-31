/// A global keyboard shortcut that opens Burn, such as `cmd+8`.
public struct Shortcut: Equatable, Sendable {
    public enum Modifier: String, CaseIterable, Sendable {
        case ctrl, opt, shift, cmd

        var symbol: String {
            switch self {
            case .ctrl: "⌃"
            case .opt: "⌥"
            case .shift: "⇧"
            case .cmd: "⌘"
            }
        }
    }

    /// Cmd+8, what `on` means.
    public static let standard = Shortcut(modifiers: [.cmd], key: "8")

    /// In the order macOS writes them.
    public let modifiers: [Modifier]
    /// What the key types with nothing held, or its name, in lower case.
    public let key: String

    /// `cmd+shift+b`, in any order and case. Nil for one that would get in the way of typing or of every app's own
    /// shortcuts: it needs Cmd or Ctrl, and any key but a digit or an F key needs another modifier too (Cmd+C is copy
    /// everywhere, Cmd+Left the start of the line).
    public init?(_ text: String) {
        var parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.popLast(), Self.keys.contains(key) else { return nil }
        let modifiers = Modifier.allCases.filter { parts.contains($0.rawValue) }
        guard modifiers.count == parts.count, modifiers.contains(.cmd) || modifiers.contains(.ctrl) else { return nil }
        guard modifiers.count > 1 || Self.alone.contains(key) else { return nil }
        self.init(modifiers: modifiers, key: key)
    }

    private init(modifiers: [Modifier], key: String) {
        (self.modifiers, self.key) = (modifiers, key)
    }

    /// As a setting names it: `shift+cmd+b`.
    public var text: String { (modifiers.map(\.rawValue) + [key]).joined(separator: "+") }

    /// As macOS menus show it: `⇧⌘B`.
    public var label: String {
        modifiers.map(\.symbol).joined() + (Self.named[key] ?? key.uppercased())
    }

    /// Every key a shortcut can end in.
    public static let keys = alone.union(named.keys).union("abcdefghijklmnopqrstuvwxyz`-=[]\\;',./".map(String.init))
    /// The ones that take Cmd or Ctrl by itself.
    private static let alone = Set((0...9).map(String.init) + (1...20).map { "f\($0)" })
    private static let named = ["space": "Space", "left": "←", "right": "→", "up": "↑", "down": "↓", "return": "↩",
                                "tab": "⇥", "delete": "⌫", "forwarddelete": "⌦",
                                "escape": "⎋", "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟"]
}

/// The setting as the report carries it: the text to register and the label to show.
extension Shortcut: Codable {
    private enum CodingKeys: CodingKey { case text, label }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        guard let shortcut = Shortcut(try keys.decode(String.self, forKey: .text)) else {
            throw DecodingError.dataCorruptedError(forKey: .text, in: keys, debugDescription: "not a shortcut")
        }
        self = shortcut
    }

    public func encode(to encoder: any Encoder) throws {
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(text, forKey: .text)
        try keys.encode(label, forKey: .label)
    }
}
