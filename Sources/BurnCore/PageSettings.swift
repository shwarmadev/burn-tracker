/// What Burn's window opens on, and the keys that change it.
public struct PageSettings: Codable, Equatable, Sendable {
    public enum Chart: String, Codable, CaseIterable, Sendable {
        /// The burn in %/h.
        case rate
        /// The room left, last week and two weeks ahead.
        case room
    }

    public enum Theme: String, Codable, CaseIterable, Sendable {
        /// Light or dark as the Mac is.
        case mac
        case light, dark
    }

    public struct Keys: Codable, Equatable, Sendable {
        public static let standard = Keys(chart: "c", details: "d", theme: "l")

        /// Swaps the chart.
        public let chart: String
        /// Shows the details.
        public let details: String
        /// Swaps light and dark.
        public let theme: String

        /// `c,d,l`, in any case: three different letters or digits.
        public init?(_ text: String) {
            let keys = text.lowercased().split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard keys.count == 3, Set(keys).count == 3, keys.allSatisfy(Self.allowed.contains) else { return nil }
            self.init(chart: keys[0], details: keys[1], theme: keys[2])
        }

        private init(chart: String, details: String, theme: String) {
            (self.chart, self.details, self.theme) = (chart, details, theme)
        }

        /// As the setting holds it.
        public var text: String { "\(chart),\(details),\(theme)" }

        private static let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789".map(String.init))
    }

    public let chart: Chart
    public let theme: Theme
    public let keys: Keys

    public init(chart: Chart = .rate, theme: Theme = .mac, keys: Keys = .standard) {
        (self.chart, self.theme, self.keys) = (chart, theme, keys)
    }
}
