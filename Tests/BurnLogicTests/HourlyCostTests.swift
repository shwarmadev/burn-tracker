import BurnLogic
import Testing

struct HourlyCostTests {
    /// A quarter of the hours cost less than the range and a quarter cost more, so one odd hour moves neither end.
    @Test(arguments: [
        ([4, 1, 3, 2], 2.0, 3.0),
        ([1, 2, 3, 4, 5, 6, 7, 900], 3, 6),
        ([10, 10, 10, 10, 10], 10, 10),
    ]) func theMiddleHalfOfTheHours(prices: [Double], low: Double, high: Double) throws {
        let cost = try #require(HourlyCost(prices))
        #expect(cost.low == low && cost.high == high)
    }

    @Test func fewerThanFourHoursWorkedSayNothing() {
        #expect(HourlyCost([]) == nil)
        #expect(HourlyCost([5, 6, 7]) == nil)
        #expect(HourlyCost([5, 6, 7, 0, 0]) == nil)
    }
}
