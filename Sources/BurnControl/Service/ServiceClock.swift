import Foundation

/// Wall time for data, and time gone for everything that falls due: it never jumps and runs on while the Mac sleeps.
public protocol ServiceClock: Sendable {
    var now: Date { get }
    var elapsed: Duration { get }
    func sleep(until elapsed: Duration) async throws
}

struct SystemClock: ServiceClock {
    private let start = ContinuousClock.now

    var now: Date { Date() }
    var elapsed: Duration { start.duration(to: .now) }
    func sleep(until elapsed: Duration) async throws {
        try await ContinuousClock().sleep(until: start.advanced(by: elapsed))
    }
}
