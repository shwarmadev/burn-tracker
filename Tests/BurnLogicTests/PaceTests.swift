import Testing
@testable import BurnLogic

@Suite("Rule 2: pace now")
struct PaceNowTests {
    /// Each reading's percent, when its week ends and, from 0, the hour it was read.
    private func used(_ readings: [(Double, Double)], at hours: [Double]? = nil, spread: Double = 0) -> [Double?] {
        var meter = Meter(spread: spread)
        return zip(readings, hours ?? readings.map { _ in 0 }).map { meter.read($0.0, ends: $0.1, at: $1) }
    }

    @Test func onlyARiseAboveTheLastHighCounts() {
        #expect(used([(10, 50), (12, 50), (11, 50), (12, 50), (13, 50)]) == [0, 2, 0, 0, 1])
    }

    @Test func aNewWeekCountsAllOfIt() {
        #expect(used([(90, 50), (3, 218), (5, 218)]) == [0, 3, 2])
    }

    @Test func aRefillInPlaceNeedsASecondReading() {
        #expect(used([(90, 50), (0, 50), (0, 50), (4, 50)]) == [0, 0, 0, 4])
        // What was used between the two counts, and so does what the next one adds.
        #expect(used([(98, 50), (0, 50), (4, 50), (7, 50)]) == [0, 0, 4, 3])
        #expect(used([(98, 50), (4, 50), (2, 50), (3, 50)]) == [0, 0, 0, 1])
    }

    /// Asleep over the end, awake to a meter as high as before or higher: it is all the new week's.
    @Test func aWeekThatEndedCountsAllOfTheNextHoweverHigh() {
        #expect(used([(5, 50), (5, 218), (7, 218)], at: [49, 51, 52]) == [0, 5, 2])
        #expect(used([(5, 50), (9, 218)], at: [49, 51]) == [0, 9])
        #expect(used([(0, 50), (0, 218)], at: [49, 51]) == [0, 0])
    }

    /// The provider moved the end and nothing else: the week goes on.
    @Test func anEndMovedBeforeItCameIsTheSameWeek() {
        #expect(used([(60, 50), (60, 74), (61, 74)], at: [10, 11, 12]) == [0, 0, 1])
        #expect(used([(60, 50), (62, 74)], at: [10, 11]) == [0, 2])
    }

    /// Each reading names the end a hair apart.
    @Test func anEndThatWobblesIsTheSameEnd() {
        #expect(used([(5, 50), (5, 50.001), (6, 49.999)], at: [50, 50, 50]) == [0, 0, 1])
    }

    /// Another computer whose clock is behind reads the old week after the new one began.
    @Test func aReadingOfTheWeekBeforeSaysNothing() {
        #expect(used([(90, 50), (1, 218), (91, 50), (2, 218), (92, 50), (3, 218)]) == [0, 1, nil, 1, nil, 1])
    }

    @Test func aWeekThatNeverEndedCarriesOnFromItsHigh() {
        #expect(used([(60, 50), (1, 218), (61, 50), (63, 50), (64, 50)]) == [0, 1, nil, 3, 1])
        // And the new one from its own, when it comes after all.
        #expect(used([(60, 50), (1, 218), (61, 50), (63, 50), (3, 218)]) == [0, 1, nil, 3, 2])
    }

    /// Refilled, and read before the provider named an end again: a week not begun ends a whole one from now at most.
    @Test func aWeekNotBegunIsNotAnotherWeek() {
        #expect(used([(100, 50), (0, 178), (1, 50), (3, 50), (5, 50)], at: [10, 10, 10, 10, 10]) == [0, 0, 1, 2, 2])
        #expect(used([(100, 50), (0, 178), (0, 178.1), (1, 50), (3, 50)], at: [10, 10, 10.1, 10.2, 10.3]) == [0, 0, 0, 1, 2])
        // A new week begins with its first use, whether the last one had ended or not.
        for now in [10.0, 60] {
            #expect(used([(90, 50), (0, now + 168), (2, now + 168), (3, now + 168)], at: [now, now, now, now]) == [0, 0, 2, 1])
        }
    }

    /// The last week over, the unused one is another, and a late reading of the last says nothing.
    @Test func aLateReadingAfterAnUnusedWeekSaysNothing() {
        #expect(used([(90, 50), (0, 218), (0, 218.1), (89, 50), (1, 218.2)], at: [49, 50.1, 50.2, 50.3, 50.4]) == [0, 0, 0, nil, 1])
        // Nor when the clock that read the unused one was behind, so it still showed the last week.
        #expect(used([(90, 50), (0, 218), (89, 50), (1, 218)], at: [49.8, 49.9, 50, 50.1]) == [0, 0, nil, 1])
        #expect(used([(90, 50), (0, 218), (0, 218.1), (89, 50), (1, 218.2)], at: [49.7, 49.8, 49.9, 50, 50.1]) == [0, 0, 0, nil, 1])
    }

    @Test func anEndCorrectedToSoonerLosesNoUse() {
        #expect(used([(60, 74), (61, 50), (63, 50), (64, 50)]) == [0, 1, 2, 1])
    }

    @Test func aRefillThatJumpsStraightBackNeverHappened() {
        #expect(used([(90, 50), (0, 50), (0, 50), (91, 50)]) == [0, 0, 0, 1])
    }

    /// Google's servers disagree by about a point, and two computers name the same figure to different decimals.
    @Test func serversThatDisagreeAreNoUse() {
        let long = [40.97466516494751, 40.00758576393127], short = [40.974665, 40.007586]
        for (here, there) in [(long, short), (short, long)] {
            let (high, low) = (here[0], here[1])
            let readings = [high, low, there[1], there[0], there[1], low, high, there[0], low, low, there[1], high]
            #expect(used(readings.map { ($0, 50) }, spread: 2).allSatisfy { $0! < 1e-5 }, "\(readings)")
        }
    }

    /// Work read from the server that is behind shows once the other is read again, and only once.
    @Test func workOnAServerThatIsBehindCountsOnce() {
        #expect(used([(12, 50), (11, 50), (11.25, 50), (11.5, 50), (12.5, 50), (11.5, 50), (11.5, 50), (12.5, 50)], spread: 2)
            == [0, 0, 0, 0, 0.5, 0, 0, 0])
        #expect(used([(12, 50), (11, 50), (11, 50), (14, 50)], spread: 2) == [0, 0, 0, 2])
    }

    /// With servers that disagree, nothing used is a refill from any height, unless the meter goes back to where it was.
    @Test func aRefillCountsWhenServersDisagree() {
        #expect(used([(90, 50), (0, 50), (4, 50), (7, 50)], spread: 2) == [0, 0, 4, 3])
        #expect(used([(3, 50), (0, 50), (1, 50), (2, 50), (3, 50)], spread: 2) == [0, 0, 1, 1, 1])
        #expect(used([(1.5, 50), (0, 50), (0, 50), (0.25, 50), (1.5, 50)], spread: 2) == [0, 0, 0, 0.25, 1.25])
        #expect(used([(1.5, 50), (0, 50), (0, 50), (1.5, 50), (1.75, 50)], spread: 2) == [0, 0, 0, 0, 0.25])
        // Back on a server that is behind, after one low reading or two.
        #expect(used([(3, 50), (0, 50), (2.25, 50), (3, 50)], spread: 2) == [0, 0, 0, 0])
        #expect(used([(3, 50), (0, 50), (0, 50), (2.25, 50), (3, 50), (3.5, 50)], spread: 2) == [0, 0, 0, 0, 0, 0.5])
    }

    /// Nor is the server that is behind another week when the provider moves the end, or the meter comes back to this one.
    @Test func aServerThatIsBehindIsInTheSameWeek() {
        #expect(used([(60, 50), (59, 50), (59, 74), (60, 74), (61, 74)], at: [10, 11, 12, 13, 14], spread: 2) == [0, 0, 0, 0, 1])
        #expect(used([(60, 50), (1, 218), (59, 50), (59, 50), (60, 50), (61, 50)], spread: 2) == [0, 1, nil, 0, 0, 1])
        #expect(used([(60, 50), (3, 218), (4, 218)], at: [10, 11, 12], spread: 2) == [0, 3, 1])
    }

    /// Where servers agree, any fall read twice is a refill, however much was used before the next reading.
    @Test func aRefillCountsInFullWhenServersAgree() {
        #expect(used([(98, 50), (0, 50), (0, 50), (97, 50), (98, 50)]) == [0, 0, 0, 97, 1])
        #expect(used([(5, 50), (4, 50), (4, 50), (4.5, 50)]) == [0, 0, 0, 0.5])
    }

    @Test func aMeterWithoutAnEndStillWorks() {
        var meter = Meter()
        #expect([10, 12, 11, 13].map { meter.read($0, ends: nil, at: 0) } == [0, 2, 0, 1])
    }

    @Test func itIsTheLastSixtyMinutesPlusPaidUse() {
        let hour = LastHour([.init(from: -1.2, to: -0.9, points: 9)] + (0..<5).map {
            .init(from: -1 + Double($0) / 5, to: -0.8 + Double($0) / 5, points: 0.6)
        } + [.init(from: -0.5, to: 0, points: 0.5)])
        #expect(abs(hour.points - 3.5) < 1e-9)
        #expect(hour.covers == nil)
    }

    @Test func aGapSaysHowMuchItCovers() {
        #expect(LastHour([.init(from: -9, to: -0.25, points: 30), .init(from: -0.25, to: 0, points: 1)]).covers == 0.25)
        #expect(LastHour([]).covers == 0)
        // Paid use with no price yet: unknown while it is in the hour that counts, and gone with it once the Mac slept.
        let unpriced = LastHour.Stretch(from: -0.9, to: -0.8, points: nil)
        #expect(LastHour([unpriced, .init(from: -0.8, to: -0.6, points: 1)]) == LastHour([]))
        let woke = LastHour([unpriced, .init(from: -0.3, to: -0.3, points: 0), .init(from: -0.3, to: -0.1, points: 3)])
        #expect(woke.points == 3 && woke.covers == 0.3)
        #expect(LastHour([.init(from: -0.02, to: -0.02, points: 0)]).covers == 0)
        let slept = LastHour([.init(from: -1, to: -0.9, points: 1), .init(from: -0.9, to: -0.1, points: 12),
                              .init(from: -0.1, to: 0, points: 2)])
        #expect(slept.points == 2)
        #expect(slept.covers == 0.1)
    }

    @Test func anAccountReadLessOftenIsNotAGap() {
        let often = (0..<10).map { LastHour.Stretch(from: -1 + Double($0) / 10, to: -0.9 + Double($0) / 10, points: 0.1) }
        #expect(abs(LastHour(often + [.init(from: -0.9, to: -0.1, points: 4)]).points - 5) < 1e-9)
    }
}

@Suite("Rule 3: ideal pace")
struct IdealPaceTests {
    private func ideal(_ room: Room, hour: Double? = 15, day: Double? = nil) -> Double {
        IdealPace.ideal(room, fastestHour: hour, fastestDay: day)
    }

    @Test func aFullWeekIsBurnedByItsEnd() {
        #expect(abs(ideal(Room(accounts: [.init(left: 98, ends: 168, full: 98)])) - 98 / 168) < 1e-9)
    }

    @Test func roomAboutToDieIsBurnedFirst() {
        #expect(abs(ideal(Room(accounts: [.init(left: 40, ends: 10, full: 98)])) - 4) < 1e-9)
    }

    @Test func anEmptyAccountMeansWaiting() {
        #expect(ideal(Room(accounts: [.init(left: 0, ends: 30, full: 98)])) == 0)
    }

    @Test func itNeverAsksForMoreThanYourFastestHour() {
        let room = Room(accounts: [.init(left: 98, ends: 2, full: 98)])
        #expect(ideal(room, hour: 6) == 6)
        #expect(abs(ideal(room, hour: nil) - 98 / 168) < 1e-9)
    }

    @Test func aTargetRaisesIt() {
        let plain = Room(accounts: [.init(left: 60, ends: 100, full: 98)])
        var paid = plain
        paid.target = .init(left: 100, ends: 400, monthly: 200)
        #expect(ideal(paid) > ideal(plain))
    }

    /// Paid use turned off at the provider, or its own limit reached: the target can't be spent, so it asks for nothing.
    @Test(arguments: [true, false]) func aTargetCountsOnlyWhileItsPayerCanPay(bills: Bool) {
        func pace(_ target: Room.Month?) -> Double {
            let payer = State.Account(id: "a", week: .init(used: 0, ends: 168), bills: bills)
            return Decision(State(accounts: [payer], active: "a", payer: "a", target: target,
                                  history: History(hours: Array(repeating: 1, count: 48)), lastHour: LastHour([]))).ideal
        }
        #expect((pace(.init(left: 200, ends: 400, monthly: 200)) > pace(nil)) == bills)
    }

    @Test func aTargetStartsAgainWithTheMonth() {
        var walk = Walk(Room(accounts: [.init(left: 0, ends: 100, full: 98)], target: .init(left: 100, ends: 1, monthly: 730)), planned: [])
        while walk.now < 5 { _ = walk.step(at: 1.8, until: 5) }
        #expect(walk.accounts[0].left == 0)
        #expect(abs(walk.ahead.target!.left - 722.8) < 1e-9 && abs(walk.ahead.target!.ends - 726) < 1e-9)
    }

    @Test func theIdealWeekAheadIsWorkedOutAgainWhenTheMonthEnds() {
        let room = Room(accounts: [.init(left: 98, ends: 100, full: 98)], target: .init(left: 0, ends: 1, monthly: 730))
        let left = Forecast(room, ids: [], usual: 1, ideal: { ideal($0, hour: 5) }).left
        func pace(_ i: Int) -> Double { (left[i].points - left[i + 1].points) / (left[i + 1].at - left[i].at) }
        #expect(abs(left[1].at - 1) < 1e-9)
        #expect(pace(1) < 0.9 * pace(0))
    }

    @Test func aCreditRaisesIt() {
        let plain = Room(accounts: [.init(left: 98, ends: 168, full: 98)])
        var credited = plain
        credited.credits = [.init(account: 0, kind: .refill, expires: 100)]
        #expect(ideal(credited) > 1.5 * ideal(plain))
    }

    @Test func aCreditThatNeedsAnEmptyAccountCountsOnlyIfItCanBeEmptiedInTime() {
        func pace(_ expires: Double, tail: Double = 0) -> Double {
            ideal(Room(accounts: [.init(left: 48, ends: 120, full: 98, tail: tail)],
                       credits: [.init(account: 0, kind: .refill, expires: expires, needsEmpty: true)]), hour: 3)
        }
        #expect(pace(1) == ideal(Room(accounts: [.init(left: 48, ends: 120, full: 98)]), hour: 3))
        #expect(pace(17) > pace(1))
        #expect(pace(17, tail: 2) > pace(1))
        #expect(pace(17, tail: 4) == pace(1))
    }

    /// A week is planned for such a credit only if it can be burned to 100% in it, wherever the expiry falls.
    @Test func aCreditThatNeedsAnEmptyAccountNeverDropsOut() {
        func pace(_ credits: [Room.Credit]) -> Double {
            ideal(Room(accounts: [.init(left: 0, ends: 60, full: 98, fullTail: 2), .init(left: 98, ends: 168, full: 98, tail: 2)],
                       credits: credits), hour: 2)
        }
        for expires in stride(from: 100, through: 120, by: 0.5) {
            let credit = Room.Credit(account: 0, kind: .refill, expires: expires, needsEmpty: true)
            #expect(pace([credit]) > pace([]) + 0.1, "\(expires)")
        }
    }

    @Test func roomThatIsBlockedCountsFromWhenItOpens() {
        // Two points to last until the other account opens.
        let blocked = Room.Account(left: 98, ends: 168, full: 98, opens: 4)
        #expect(abs(ideal(Room(accounts: [.init(left: 2, ends: 100, full: 98), blocked])) - 0.5) < 1e-9)
    }

    @Test func onlyANewWeekCreditRaisesItToYourFastestDay() {
        func pace(_ kind: Room.Credit.Kind) -> Double {
            ideal(Room(accounts: [.init(left: 98, ends: 168, full: 98)], credits: [.init(account: 0, kind: kind, expires: 300)]),
                  day: 3)
        }
        #expect(pace(.newWeek) == 3)
        #expect(pace(.refill) < 3)
    }

    /// The fastest day would empty the only open account hours before the next one opens, credit or not.
    @Test func aNewWeekCreditNeverRunsYouDryBeforeABlockedAccountOpens() {
        let blocked = Room.Account(left: 98, ends: 168, full: 98, opens: 4)
        func pace(_ accounts: [Room.Account], credit account: Int) -> Double {
            ideal(Room(accounts: accounts, credits: [.init(account: account, kind: .newWeek, expires: 160)]), day: 3)
        }
        #expect(abs(pace([.init(left: 2, ends: 100, full: 98), blocked], credit: 1) - 0.5) < 1e-9)
        #expect(pace([blocked], credit: 0) == 0)
        // The open account refills before then, but its two points must last until it does.
        #expect(abs(pace([.init(left: 2, ends: 3, full: 98), .init(left: 50, ends: 160, full: 98, opens: 4)], credit: 1) - 2.0 / 3) < 1e-9)
        // Enough to last until it opens: in the open account, or from its credit.
        #expect(pace([.init(left: 50, ends: 100, full: 98), blocked], credit: 1) == 3)
        #expect(pace([.init(left: 2, ends: 160, full: 98), blocked], credit: 0) == 3)
    }

    @Test func nothingMakesItRunAway() {
        var random = Seeded(2)
        for _ in 0..<500 {
            var room = Room.seeded(&random, accounts: 1...5, credits: 0...4)
            room.target = .init(left: random.hours(0...5_000), ends: random.hours(0...730), monthly: 5_000)
            let pace = ideal(room, hour: 12, day: 4)
            #expect(pace >= 0 && pace <= 12)
        }
    }

    /// Follow it for six weeks: it never runs dry, and no plan room is lost.
    @Test func followingItNeverRunsDryAndLosesNothing() {
        var random = Seeded(3)
        for seed in 0..<12 {
            var play = Play(.seeded(&random, accounts: 1...4))
            while play.now < 1_008 { play.burn(ideal(play.room, hour: 200), order: play.order()) }
            #expect(play.dry < 0.5, "pool \(seed)")
            #expect(play.lost < 1, "pool \(seed)")
        }
    }

    /// The Goldilocks zone is safe to its edges, as the ideal pace moves with what is left: six weeks along the bottom one
    /// lose under half a percent, and along the top one are dry for under an hour.
    @Test(arguments: [\Range<Double>.lowerBound, \.upperBound]) func stayingAtTheZonesEdgeIsFine(edge: KeyPath<Range<Double>, Double> & Sendable) {
        var random = Seeded(3)
        for seed in 0..<12 {
            var play = Play(.seeded(&random, accounts: 1...4))
            while play.now < 1_008 {
                let pace = Level.zone(ideal: ideal(play.room, hour: 200))?[keyPath: edge] ?? 0
                play.burn(pace, order: play.order())
            }
            #expect(play.dry < 1, "pool \(seed)")
            #expect(play.lost < 0.005 * play.work, "pool \(seed)")
        }
    }
}

@Suite("Rule 6: what 1% is worth")
struct WorthTests {
    /// Hours of these points, at these prices a point.
    private func learned(_ hours: [(points: Double, each: Double)]) -> Worth? {
        Worth(hours.map { Worth.Tick(points: $0.points, price: $0.points * $0.each) })
    }

    private func hours(_ count: Int, of points: Double, at each: Double) -> [(points: Double, each: Double)] {
        Array(repeating: (points, each), count: count)
    }

    @Test func itIsTheMiddleStretch() {
        #expect(learned([18, 25, 20, 19, 21].map { (5, $0) })?.price == 20)
        #expect(learned([5, 18, 22, 20, 19, 21].map { (5, $0) })?.price == 19.5)
    }

    /// Prices this far apart would still be learning, but for the few left out: one at each end of seven, six of twenty.
    @Test func theDearestAndCheapestAreLeftOut() {
        #expect(learned([5, 18, 22, 20, 19, 21, 45].map { (5, $0) })?.price == 20)
        #expect(learned(hours(14, of: 5, at: 20) + hours(6, of: 5, at: 41))?.price == 20)
        #expect(learned(hours(13, of: 5, at: 20) + hours(7, of: 5, at: 41)) == nil)
    }

    @Test func itFollowsANewPriceWithinSixtyPoints() {
        for points in [1.0, 2, 3, 4, 6] {
            let new = hours(Int(60 / points), of: points, at: 40)
            #expect(learned(hours(200, of: points, at: 20) + new)?.price == 40, "\(points) points an hour")
        }
    }

    /// Each stretch has one say, however many points it holds.
    @Test func aNewPriceNeedsMostOfTheStretches() {
        #expect(learned(hours(8, of: 5, at: 20) + hours(2, of: 30, at: 30))?.price == 20)
        #expect(learned(hours(6, of: 5, at: 20) + hours(7, of: 10, at: 30))?.price == 30)
    }

    @Test func onlyTheLastHundredPointsCount() {
        #expect(learned(hours(6, of: 10, at: 20) + hours(5, of: 20, at: 40)) == learned(hours(5, of: 20, at: 40)))
        #expect(learned(hours(5, of: 5, at: 20) + hours(2, of: 50, at: 30)) == nil)
        #expect(learned(hours(40, of: 5, at: 90) + hours(20, of: 5, at: 20)) == learned(hours(20, of: 5, at: 20)))
    }

    /// Work done where no log shows it moves the meter and costs nothing here.
    @Test func aStretchOfUnseenWorkDoesNotBendIt() {
        #expect(learned(hours(40, of: 2, at: 30) + hours(3, of: 5, at: 8))?.price == 30)
    }

    @Test func fewerThanFiveStretchesAreStillLearning() {
        #expect(learned([]) == nil)
        #expect(learned(hours(1, of: 100, at: 20)) == nil)
        #expect(learned(hours(24, of: 1, at: 20)) == nil)
        #expect(learned(hours(25, of: 1, at: 20))?.price == 20)
    }

    /// Meters with decimals: 10.2 less 5.2 is a hair under five.
    @Test func aHairUnderFivePointsIsAStretch() {
        let read = [0.2, 5.2, 10.2, 15.2, 20.2, 25.2]
        #expect(learned(zip(read.dropFirst(), read).map { ($0 - $1, 20) }) != nil)
        #expect(learned(hours(5, of: 4.9, at: 20)) == nil)
    }

    @Test func pricesTooFarApartAreStillLearning() {
        #expect(learned([2, 20, 20, 20, 39].map { (5, $0) }) != nil)
        #expect(learned([2, 20, 20, 20, 40].map { (5, $0) }) == nil)
        #expect(learned(hours(5, of: 5, at: 0)) == nil)
    }
}
