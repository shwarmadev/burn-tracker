/// What Burn's menu bar item shows beside each company's logo.
public enum MenuBarStyle: String, Codable, CaseIterable, Sendable {
    /// The last hour's burn in %/h.
    case numbers
    /// A speed dial.
    case dials
}
