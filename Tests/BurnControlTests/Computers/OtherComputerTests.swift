// Another computer over ssh: how its Burn is run, and the hours computers tell each other. A fake ssh and scratch
// folders; nothing is sent for real.
import Foundation
import Testing
@testable import BurnControl
@testable import BurnCore

/// A scratch folder with a fake ssh in it.
private struct FakeComputer {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burn-ssh-\(UUID().uuidString)", directoryHint: .isDirectory)
    var ssh: URL { directory.appending(path: "ssh") }
    var other: OtherComputer {
        var other = OtherComputer(executable: "/Users/example/.local/bin/burn-control", home: "/Users/example")
        other.ssh = ssh
        return other
    }
    var hours: SharedHours { SharedHours(folder: directory) }

    init(_ script: String = "") throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "#!/bin/sh\n\(script)\n".write(to: ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
    }

    func text(_ name: String) throws -> String { try String(contentsOf: directory.appending(path: name), encoding: .utf8) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

struct OtherComputerTests {
    @Test func hostRules() {
        #expect(OtherComputer.validHost("studio.example.com") == "studio.example.com")
        #expect(OtherComputer.validHost("me@laptop") == "me@laptop")
        for bad in ["", "-oProxyCommand=x", "-p", "two words", "host;rm", "host$(x)", "host`x`", "a\nb", "h'q", String(repeating: "a", count: 254)] {
            #expect(OtherComputer.validHost(bad) == nil, "\(bad)")
        }
    }

    @Test func aListNamesEachComputerOnce() {
        #expect(OtherComputer.hosts("studio.local") == ["studio.local"])
        #expect(OtherComputer.hosts("studio.local,me@mini,mini.example.com") == ["studio.local", "me@mini", "mini.example.com"])
        for bad in ["", ",", "studio,", "studio, mini", "studio,studio", "studio,-oProxyCommand=x"] {
            #expect(OtherComputer.hosts(bad) == nil, "\(bad)")
        }
    }

    @Test(arguments: [("/Users/example/.local/bin/burn-control", "'.local/bin/burn-control'"),
                      ("/opt/burn/burn-control", "'/opt/burn/burn-control'"), ("/tmp/it's/burn-control", "burn")])
    func itsBurnIsHomeRelativeAndQuoted(executable: String, burn: String) {
        for home in ["/Users/example", "/Users/example/"] {
            #expect(OtherComputer(executable: executable, home: home).burn == burn)
        }
    }

    @Test func aCommandRunsWithFixedArgumentsAndItsInputAndOutput() async throws {
        let fake = try FakeComputer(#"cd "$(dirname "$0")"; printf '%s\n' "$@" > args; cat > stdin; echo yes; exit 3"#)
        defer { fake.remove() }
        // More than a pipe holds.
        let input = Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
        let done = try #require(await fake.other.run("notify", on: "studio.example.com", input: input))
        #expect(done.status == 3 && done.output == Data("yes\n".utf8))
        #expect(try fake.text("args").split(separator: "\n")
                == ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "ClearAllForwardings=yes", "-o", "PermitLocalCommand=no", "--", "studio.example.com", "'.local/bin/burn-control' notify"])
        #expect(try Data(contentsOf: fake.directory.appending(path: "stdin")) == input)
    }

    @Test func aHostThatIsNoneOrNoSshRunsNothing() async throws {
        let fake = try FakeComputer(#"touch "$(dirname "$0")/ran""#)
        defer { fake.remove() }
        #expect(await fake.other.run("notify", on: "-oProxyCommand=x", input: Data()) == nil)
        #expect((try? fake.text("ran")) == nil)
        try FileManager.default.removeItem(at: fake.ssh)
        #expect(await fake.other.run("notify", on: "studio.example.com", input: Data()) == nil)
    }

    @Test func aCancelledTaskRunsNothing() async throws {
        let fake = try FakeComputer(#"touch "$(dirname "$0")/ran""#)
        defer { fake.remove() }
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await fake.other.run("notify", on: "studio.example.com", input: Data())
        }
        task.cancel()
        #expect(await task.value == nil)
        #expect((try? fake.text("ran")) == nil)
    }

    /// Only an alert the other Burn took is done with; any other is sent again.
    @Test(arguments: [("exit 0", true), ("exit 1", false), ("exit 255", false), (nil, false)])
    func anAlertIsSentOnceTheOtherBurnTookIt(script: String?, sent: Bool) async throws {
        let fake = try FakeComputer(script ?? "")
        defer { fake.remove() }
        if script == nil { try FileManager.default.removeItem(at: fake.ssh) }
        #expect(await AlertRelay.through(fake.other)("studio.example.com", Data("{}".utf8)) == sent)
    }

    /// Even one that won't end when asked to: the service is gone long before the command's own limit.
    @Test(.timeLimit(.minutes(1))) func aCancelledCommandIsKilledAtOnce() async throws {
        let fake = try FakeComputer(#"trap '' TERM; echo $$ > "$(dirname "$0")/pid.new"; mv "$(dirname "$0")/pid.new" "$(dirname "$0")/pid"; while :; do sleep 0.1; done"#)
        defer { fake.remove() }
        let running = Task { await fake.other.run("share", on: "studio.example.com", input: Data()) == nil }
        while (try? fake.text("pid")) == nil { try await Task.sleep(for: .milliseconds(5)) }
        let pid = try #require(pid_t(try fake.text("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
        let cancelled = ContinuousClock.now
        running.cancel()
        #expect(await running.value)
        #expect(cancelled.duration(to: .now) < .seconds(5) && kill(pid, 0) != 0)
    }
}

struct SharedHoursTests {
    private static let studio = "00000000000000aa", mini = "00000000000000bb", old = "00000000000000cc"
    private static let now = Date(timeIntervalSince1970: 500_000 * 3_600), hour = 500_000

    /// What `computer` tells: hours it has read to the end, itself and any others it knows of.
    private static func hours(_ read: Int...) -> LoggedHours {
        var hours = LoggedHours()
        hours.read = ["claude": Set(read)]
        return hours
    }

    private static func known(_ computer: String, _ own: LoggedHours = hours(1), at time: Date = now, and others: [KnownHours] = []) -> KnownHours {
        var known = KnownHours(from: computer, own: own, at: time)
        for other in others { known.take(other, heard: time, oldest: .distantPast) }
        return known
    }

    private func save(_ known: KnownHours, to file: URL, at time: Date = now) throws { try save(JSONEncoder().encode(known), to: file, at: time) }

    private func save(_ data: Data, to file: URL, at time: Date = now) throws {
        try PrivateAtomicFile.write(data, to: file)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
    }

    private func read(_ logs: OtherLogs?) -> Set<Int>? {
        guard case .hours(let hours)? = logs else { return nil }
        return hours.read["claude"]
    }

    /// What a Burn ends with, and what an older one, a missing one and ssh itself do.
    @Test(arguments: [("echo '{\"format\":9}'", OtherComputer.Answer.said(Data("{\"format\":9}\n".utf8))),
                      ("echo '{\"format\":1,\"read\":{},\"rows\":[]}'", .said(Data("{\"format\":1,\"read\":{},\"rows\":[]}\n".utf8))),
                      ("exit 2", .unknown), ("echo Welcome", .failed), ("exit 1", .failed), ("exit 127", .failed), ("exit 255", .failed)])
    func whatAskingComesTo(script: String, answer: OtherComputer.Answer) async throws {
        let fake = try FakeComputer(script)
        defer { fake.remove() }
        #expect(await SharedHours.ask(fake.other)("studio.example.com", Data("{}".utf8)) == answer)
    }

    private func answer(_ hours: SharedHours, to said: Data, hosts: [String]? = [], now: Date = now) throws -> (code: Int32, told: KnownHours?) {
        let (input, output) = (Pipe(), Pipe())
        try input.fileHandleForWriting.write(contentsOf: said)
        try input.fileHandleForWriting.close()
        let code = hours.answer(hosts: hosts, stdin: input.fileHandleForReading, stdout: output.fileHandleForWriting, now: now)
        try output.fileHandleForWriting.close()
        let told = try output.fileHandleForReading.readToEnd().flatMap(ToldHours.init)
        guard case .known(let known)? = told else { return (code, nil) }
        return (code, known)
    }

    @Test func thisComputerIsTheSameEachTimeAndAnotherPerFolder() throws {
        let fake = try FakeComputer(), another = try FakeComputer()
        defer { fake.remove(); another.remove() }
        #expect(fake.hours.me == SharedHours(folder: fake.directory).me && KnownHours.isComputer(fake.hours.me))
        #expect(fake.hours.me != another.hours.me)
    }

    @Test func anothersHoursAreKeptAndThisOnesAnswered() throws {
        let fake = try FakeComputer(), hours = fake.hours, theirs = try JSONEncoder().encode(Self.known(Self.studio))
        defer { fake.remove() }
        #expect(hours.others(hosts: [], now: Self.now) == nil)
        // Asked for the first time, it has nothing to say yet, and keeps what it was told.
        #expect(try answer(hours, to: theirs) == (1, nil))
        #expect(try Data(contentsOf: hours.told(by: Self.studio)) == theirs)
        let mine = Self.known(hours.me, Self.hours(2))
        try save(mine, to: hours.mine)
        // Nothing of what the asker said itself.
        #expect(try answer(hours, to: theirs) == (0, mine))
        // Without its settings it can't tell all it knows.
        #expect(try answer(hours, to: theirs, hosts: nil) == (1, nil))
    }

    /// An older Burn has no name. A newer one's is kept too: the service says which computer to update.
    @Test func aBurnOfAnotherVersionIsKeptAndSaid() throws {
        let fake = try FakeComputer(), hours = fake.hours, now = Date.now
        defer { fake.remove() }
        try save(Self.known(hours.me, at: now), to: hours.mine, at: now)
        let older = Data(#"{"format":1,"read":{},"rows":[]}"#.utf8)
        #expect(try answer(hours, to: older, now: now).code == 0)
        #expect(hours.others(hosts: [], now: now) == .older)
        // What it did is work this computer can't tell a third of.
        #expect(!hours.telling(Self.mini, own: Self.known(hours.me), hosts: [], now: now).isWhole)
        // Nothing tells whether one that says who it is was the one that didn't, so that one's word stands until it is too old.
        #expect(try answer(hours, to: JSONEncoder().encode(Self.known(Self.studio, at: now)), now: now).code == 0)
        #expect(hours.others(hosts: [], now: now) == .older)
        try FileManager.default.removeItem(at: hours.told(by: nil))
        #expect(read(hours.others(hosts: [], now: now)) != nil)
        #expect(try answer(hours, to: Data(#"{"format":9,"from":"\#(Self.studio)"}"#.utf8), now: now).code == 0)
        #expect(hours.others(hosts: [], now: now) == .newer)
    }

    /// One not heard of before has no name yet, no more than an older Burn has: that isn't the same computer.
    @Test func oneNotHeardOfYetIsToldThatWorkIsMissing() throws {
        let fake = try FakeComputer(), hours = fake.hours, host = "studio.example.com"
        defer { fake.remove() }
        try save(ToldHours.nothing, to: hours.answered(by: host))
        #expect(!hours.telling(hours.computer(at: "mini.example.com"), own: Self.known(hours.me), hosts: [host], now: Self.now).isWhole)
    }

    /// Three computers of which the one in the middle knows both others: each counts all three, and each once.
    @Test func whatOneToldIsPassedOnToAThird() throws {
        let fake = try FakeComputer(), hours = fake.hours, mini = "mini.example.com"
        defer { fake.remove() }
        let own = Self.known(hours.me, Self.hours(1, 2, 3))
        try save(Self.known(Self.studio, Self.hours(1, 2)), to: hours.told(by: Self.studio))
        try save(Self.known(Self.mini, Self.hours(2, 3)), to: hours.answered(by: mini))
        #expect(hours.computer(at: mini) == Self.mini)
        let toMini = hours.telling(Self.mini, own: own, hosts: [mini], now: Self.now)
        #expect(Set(toMini.computers.keys) == [hours.me, Self.studio] && toMini.isWhole)
        #expect(Set(hours.telling(Self.studio, own: own, hosts: [mini], now: Self.now).computers.keys) == [hours.me, Self.mini])
        #expect(read(hours.others(hosts: [mini], now: Self.now)) == [2])
        // No longer named, it counts no more, though another may still tell of it.
        #expect(read(hours.others(hosts: [], now: Self.now)) == [1, 2])
    }

    /// Two computers that name each other tell it both ways, and a third tells of both.
    @Test func aComputerHeardOfInMoreThanOneWayCountsOnceAsLastSaid() throws {
        let fake = try FakeComputer(), hours = fake.hours, host = "studio.example.com"
        defer { fake.remove() }
        let own = Self.known(hours.me)
        try save(Self.known(Self.studio, Self.hours(1), at: Self.now - 600), to: hours.answered(by: host), at: Self.now - 600)
        try save(Self.known(Self.studio, Self.hours(1, 2)), to: hours.told(by: Self.studio))
        try save(Self.known(Self.mini, Self.hours(1, 2, 3), and: [Self.known(Self.studio, Self.hours(), at: Self.now - 900), own]),
                 to: hours.told(by: Self.mini))
        guard case .hours(let all) = hours.others(hosts: [host], now: Self.now) else { Issue.record("not hours"); return }
        #expect(all.read["claude"] == [1, 2])
    }

    /// Its own word was replaced by a newer one of another version: the older of the two isn't read for it.
    @Test func onlyTheNewestWordOfAComputerCounts() throws {
        let fake = try FakeComputer(), hours = fake.hours, host = "studio.example.com"
        defer { fake.remove() }
        let newer = Data(#"{"format":9,"from":"\#(Self.studio)"}"#.utf8)
        for (newerAt, isNewer) in [(0.0, true), (-600, false)] {
            try save(Self.known(Self.studio, at: Self.now - 300), to: hours.answered(by: host), at: Self.now - 300)
            try save(newer, to: hours.told(by: Self.studio), at: Self.now + newerAt)
            #expect((hours.others(hosts: [host], now: Self.now) == .newer) == isNewer)
        }
    }

    /// The one in the middle can't read a third's: there is work nobody here can count.
    @Test func whatTheOtherCouldNotReadIsNotTakenForNone() throws {
        let fake = try FakeComputer(), hours = fake.hours
        defer { fake.remove() }
        var known = Self.known(Self.studio, at: Self.now - 600)
        known.missesWork()
        try save(known, to: hours.told(by: Self.studio))
        #expect(hours.others(hosts: [], now: Self.now) == .unreadable)
        // Passed on for as long as the one it is of says so, however many computers away.
        let toMini = hours.telling(Self.mini, own: Self.known(hours.me), hosts: [], now: Self.now)
        #expect(!toMini.isWhole && toMini.computers[Self.studio]?.isWhole == false && toMini.computers[hours.me]?.isWhole == true)
        // It can read it now, and one that hasn't heard so still tells the old.
        try save(Self.known(Self.studio), to: hours.told(by: Self.studio))
        try save(Self.known(Self.mini, and: [known]), to: hours.told(by: Self.mini))
        #expect(read(hours.others(hosts: [], now: Self.now)) == [1])
        #expect(hours.telling(Self.old, own: Self.known(hours.me), hosts: [], now: Self.now).isWhole)
    }

    /// Its service stopped, so its own hours have stood still: no answer, rather than one that says it did nothing since.
    @Test func aComputerWhoseServiceStoppedAnswersNothing() throws {
        let fake = try FakeComputer(), hours = fake.hours, theirs = try JSONEncoder().encode(Self.known(Self.studio))
        defer { fake.remove() }
        try save(Self.known(hours.me), to: hours.mine)
        #expect(try answer(hours, to: theirs, now: Self.now + SharedHours.current - 60).code == 0)
        #expect(try answer(hours, to: theirs, now: Self.now + SharedHours.current + 60) == (1, nil))
    }

    @Test func aComputerNeverCountsItselfAndNothingElseIsKept() throws {
        let fake = try FakeComputer(), hours = fake.hours
        defer { fake.remove() }
        let mine = Self.known(hours.me)
        try save(mine, to: hours.mine)
        for said in [try JSONEncoder().encode(mine), Data("{}".utf8), Data()] { #expect(try answer(hours, to: said) == (1, nil)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fake.directory.path).filter { $0.hasPrefix("hours-") }.isEmpty)
    }

    @Test func aComputerNotHeardFromForAWeekIsForgotten() throws {
        let fake = try FakeComputer(), hours = fake.hours
        defer { fake.remove() }
        // One of them only through the other, which last heard from it a day earlier.
        try save(Self.known(Self.studio, Self.hours(1, 2), and: [Self.known(Self.mini, Self.hours(1), at: Self.now - 86_400)]),
                 to: hours.told(by: Self.studio))
        #expect(read(hours.others(hosts: [], now: Self.now)) == [1])
        #expect(read(hours.others(hosts: [], now: Self.now + SharedHours.forgotten - 60)) == [1, 2])
        #expect(hours.others(hosts: [], now: Self.now + SharedHours.forgotten + 60) == nil)
    }

    @Test func theLongestHostsAnswerIsSaved() throws {
        let fake = try FakeComputer(), hours = fake.hours, host = try #require(OtherComputer.validHost(String(repeating: "a", count: 253)))
        defer { fake.remove() }
        try save(Self.known(Self.studio), to: hours.answered(by: host))
        #expect(hours.others(hosts: [host], now: Self.now) != nil)
    }

    @Test func whatNobodyWroteForAWeekIsLetGo() throws {
        let fake = try FakeComputer(), hours = fake.hours, settings = fake.directory.appending(path: "config.json")
        defer { fake.remove() }
        let old = [hours.mine, hours.told(by: nil), hours.told(by: Self.old), hours.answered(by: "old.example.com"), settings]
        for file in old { try save(Data("{}".utf8), to: file, at: Self.now - SharedHours.forgotten - 60) }
        try save(Data("{}".utf8), to: hours.answered(by: "new.example.com"))
        hours.prune(now: Self.now)
        #expect((old + [hours.answered(by: "new.example.com")]).map { FileManager.default.fileExists(atPath: $0.path) }
                == [false, false, false, false, true, true])
    }

    /// Its clock may run ahead: an hour not over here when it was heard can't have been read to its end.
    @Test func anHourNotOverWhenHeardIsNotRead() throws {
        let fake = try FakeComputer(), hours = fake.hours, hour = Self.hour, heard = Self.now + 60
        defer { fake.remove() }
        try save(Self.known(Self.studio, Self.hours(hour - 2, hour - 1, hour, hour + 5), at: heard + 6 * 3_600), to: hours.told(by: Self.studio), at: heard)
        // Nor does it become read by waiting.
        for now in [heard, heard + 86_400] { #expect(read(hours.others(hosts: [], now: now)) == [hour - 2, hour - 1]) }
    }

    @Test func aSavedAnswerThatCantBeReadIsNotTakenForNone() throws {
        let fake = try FakeComputer(), hours = fake.hours
        defer { fake.remove() }
        try save(Data("{".utf8), to: hours.told(by: nil))
        #expect(hours.others(hosts: [], now: Self.now) == .unreadable)
    }
}
