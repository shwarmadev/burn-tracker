import Foundation
import Testing
@testable import BurnCore

private let a = "aaaaaaaaaaaaaaaa", b = "bbbbbbbbbbbbbbbb", c = "cccccccccccccccc"
private func time(_ hour: Double) -> Date { Date(timeIntervalSince1970: hour * 3_600) }
private let now = time(500_010), old = time(499_900)

struct LoggedHoursTests {
    static func hours(read: [String: Set<Int>] = ["claude": [500_000, 500_001]], input: Double = 1_000) -> LoggedHours {
        var hours = LoggedHours()
        hours.read = read
        hours.rows = [.init(hour: 500_000, tool: "claude", model: "claude-opus-5-5", input: input, output: 2, cacheRead: 3,
                            cacheWrite: 4, cacheWriteHour: 5)]
        return hours
    }

    static func known(_ computer: String = a, _ hours: LoggedHours = hours(), at: Date = time(500_002)) -> KnownHours {
        KnownHours(from: computer, own: hours, at: at)
    }

    @Test func whatOneComputerSaysAnotherReads() throws {
        let said = try JSONEncoder().encode(Self.known())
        #expect(ToldHours(said) == .known(Self.known()))
        // Nothing else crosses.
        let keys = try #require(try JSONSerialization.jsonObject(with: said) as? [String: Any])
        #expect(Set(keys.keys) == ["format", "from", "readings", "computers"])
        let entry = try #require((keys["computers"] as? [String: [String: Any]])?[a])
        #expect(Set(entry.keys) == ["at", "hours", "isWhole"])
        let hours = try #require(entry["hours"] as? [String: Any])
        #expect(Set(hours.keys) == ["read", "rows"])
        let row = try #require((hours["rows"] as? [[String: Any]])?.first)
        #expect(Set(row.keys) == ["hour", "tool", "model", "input", "output", "cacheRead", "cacheWrite", "cacheWriteHour"])
    }

    /// Whatever else a newer Burn says, its number and who it is are still read.
    @Test func anotherFormatIsKnownForWhatItIs() {
        #expect(ToldHours(ToldHours.nothing) == .older(from: nil))
        #expect(ToldHours(Data(#"{"format":1,"read":{},"rows":[]}"#.utf8)) == .older(from: nil))
        #expect(ToldHours(Data(#"{"format":3,"from":"\#(b)","days":[]}"#.utf8)) == .newer(from: b))
        #expect(ToldHours(Data(#"{"format":3,"from":"../../evil"}"#.utf8)) == .newer(from: nil))
    }

    @Test(arguments: ["", "{}", "[]", "Welcome to example.com", #"{"format":2}"#,
                      #"{"format":2,"from":"\#(a)","computers":{"\#(a)":{"at":1,"isWhole":true,"hours":{"read":{},"rows":[{"hour":1}]}}}}"#,
                      #"{"format":2,"from":"../x","computers":{}}"#,
                      #"{"format":2,"from":"\#(a)","computers":{"../x":{"at":1,"isWhole":true,"hours":{"read":{},"rows":[]}}}}"#])
    func anythingElseIsNoAnswer(_ said: String) { #expect(ToldHours(Data(said.utf8)) == nil) }

    @Test(arguments: [-1, 1e16]) func aCountNoLogCouldHoldIsNoAnswer(_ input: Double) throws {
        #expect(ToldHours(try JSONEncoder().encode(Self.known(a, Self.hours(input: input)))) == nil)
    }

    @Test func tooLongAnAnswerIsNone() throws {
        let said = try JSONEncoder().encode(Self.known())
        let padding = Data(repeating: UInt8(ascii: " "), count: KnownHours.maxBytes - said.count)
        #expect(ToldHours(said + padding) != nil && ToldHours(said + padding + Data(" ".utf8)) == nil)
    }

    /// Any number of computers: all their work, and only the hours every one of them read.
    @Test func theOthersWorkIsTakenTogether() {
        var mine = Self.known(a)
        #expect(mine.others == nil)
        mine.take(Self.known(b), heard: now, oldest: old)
        #expect(mine.others == Self.hours())
        mine.take(Self.known(c, Self.hours(read: ["claude": [500_001], "codex": [500_001]], input: 7)), heard: now, oldest: old)
        let both = mine.others
        #expect(both?.read["claude"] == [500_001] && both?.read["codex"] ?? [] == [])
        #expect(both?.rows.map(\.input).sorted() == [7, 1_000])
    }

    /// Told by two computers, a third counts once, as it last said, whichever is heard first.
    @Test func aComputerHeardOfTwiceCountsOnceAsItLastSaid() {
        var viaB = Self.known(b), viaD = Self.known("dddddddddddddddd")
        viaB.take(Self.known(c, Self.hours(input: 1), at: time(500_002)), heard: now, oldest: old)
        viaD.take(Self.known(c, Self.hours(input: 2), at: time(500_003)), heard: now, oldest: old)
        for order in [[viaB, viaD], [viaD, viaB]] {
            var mine = Self.known(a)
            for told in order { mine.take(told, heard: now, oldest: old) }
            #expect(mine.others?.rows.map(\.input).sorted() == [2, 1_000, 1_000])
        }
    }

    /// What comes back of its own is never counted.
    @Test func aComputerNeverCountsItself() {
        var back = Self.known(b)
        back.take(Self.known(a, at: now), heard: now, oldest: old)
        var mine = Self.known(a, at: time(500_002))
        mine.take(back, heard: now, oldest: old)
        #expect(mine.others?.rows.count == 1 && mine.at == time(500_002))
    }

    @Test func whatWasSaidTooLongAgoIsLeftOut() {
        var mine = Self.known(a)
        mine.take(Self.known(b, at: old), heard: now, oldest: old)
        #expect(mine.others == nil)
    }

    /// Its clock may run ahead: an hour not over when it was heard can't have been read to its end, and its word is no
    /// newer than that.
    @Test func aClockThatRunsAheadIsNotBelieved() {
        var mine = Self.known(a)
        mine.take(Self.known(b, Self.hours(read: ["claude": [500_008, 500_009, 500_010, 500_015]]), at: time(500_020)),
                  heard: time(500_010.5), oldest: old)
        #expect(mine.others?.read == ["claude": [500_008, 500_009]])
        mine.take(Self.known(b, Self.hours(input: 9), at: time(500_011)), heard: time(500_011), oldest: old)
        #expect(mine.others?.rows.map(\.input) == [9])
    }
}
