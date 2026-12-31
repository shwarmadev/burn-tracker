import BurnLogic
import Testing

@Suite("Six levels")
struct LevelTests {
    /// Each level's first pace against an ideal of 2 an hour, and the last pace before it.
    @Test(arguments: [(1e-5, Level.low, 1e-7, Level.idle), (1, .medium, 0.999, .low), (1.7, .ideal, 1.699, .medium),
                      (2.3, .over, 2.299, .ideal), (3, .wayOver, 2.999, .over)])
    func eachStartsWhereTheOneBeforeEnds(_ first: Double, _ level: Level, _ last: Double, _ before: Level) {
        #expect(Level(pace: first, ideal: 2) == level)
        #expect(Level(pace: last, ideal: 2) == before)
    }

    /// The page draws the zone the dial goes by.
    @Test func theZoneIsWhereTheLevelIsIdeal() throws {
        let zone = try #require(Level.zone(ideal: 2))
        #expect(Level(pace: zone.lowerBound, ideal: 2) == .ideal && Level(pace: zone.lowerBound - 1e-9, ideal: 2) == .medium)
        #expect(Level(pace: zone.upperBound - 1e-9, ideal: 2) == .ideal && Level(pace: zone.upperBound, ideal: 2) == .over)
        #expect(Level.zone(ideal: 0) == nil)
    }

    @Test func withNoIdealThereIsNoLevel() {
        #expect(Level(pace: 5, ideal: 0) == nil && Level(pace: 0, ideal: 0) == nil)
    }

    @Test func theWordsAreWhatAPersonSays() {
        #expect(Level.allCases.map(\.words) == ["idle", "low", "medium", "ideal", "over", "way over"])
    }
}

@Suite("The last day, hour by hour")
struct PacesTests {
    @Test func eachHourHoldsTheAverageAsItStoodThen() {
        #expect(History(hours: [4, 0, 2]).paces(overLast: 2) == [4, 2, 1])
        #expect(History(hours: []).paces(overLast: 24).isEmpty)
    }

    /// An hour nobody read says nothing: the line breaks there, and hours like it alone give no pace.
    @Test func anHourWithNoReadingsHasNoAverage() {
        #expect(History(hours: [4, nil, 2]).paces(overLast: 3) == [4, nil, 2])
        #expect(History(hours: [4, nil, nil]).pace(overLast: 2) == nil)
        #expect(History(hours: [4, 0, 0]).pace(overLast: 2) == 0)
        #expect(History(hours: [1]).pace(overLast: 0) == nil)
    }

    @Test func anUnpricedHourLeavesEveryPaceOverItUnknown() {
        let history = History(hours: [4, 2, 0, 2], unpriced: [1])
        #expect(history.paces(overLast: 2) == [4, nil, nil, 1])
        #expect(history.pace(overLast: 2) == 1 && history.pace(overLast: 3) == nil)
    }
}
