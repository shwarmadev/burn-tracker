/// The tools Burn watches.
public enum Tool: String, Codable, Sendable, CaseIterable {
    case claude, codex, antigravity

    /// "Claude".
    public var name: String { rawValue.capitalized }
}
