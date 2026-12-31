/// How a pace compares with the ideal one: the only grading of burn there is, so every surface says the same.
public enum Level: String, Codable, CaseIterable, Sendable {
    case idle, low, medium, ideal, over, wayOver

    /// Close enough to the ideal to be just right, as a share of it.
    private static let band = 0.85..<1.15

    /// The paces that are just right, nil when there is nothing to burn.
    public static func zone(ideal: Double) -> Range<Double>? {
        ideal > Room.dust ? band.lowerBound * ideal..<band.upperBound * ideal : nil
    }

    /// Nil when there is nothing to burn, so no pace is right or wrong.
    public init?(pace: Double, ideal: Double) {
        guard ideal > Room.dust else { return nil }
        self = switch pace / ideal {
        case _ where pace <= Room.dust: .idle
        case ..<0.5: .low
        case ..<Self.band.lowerBound: .medium
        case ..<Self.band.upperBound: .ideal
        case ..<1.5: .over
        default: .wayOver
        }
    }

    public var words: String { self == .wayOver ? "way over" : rawValue }
}
