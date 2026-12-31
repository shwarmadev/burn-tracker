// An alert for another computer, both ends: the ssh relay to `other_computers`, and the strict
// `burn-control notify` input that takes it there. A fake ssh and scratch folders; nothing is sent for real.
import BurnCore
import Foundation
import Testing
@testable import BurnControl

struct RelayedAlertTests {
    static func data(_ json: String) -> Data { Data(json.utf8) }

    @Test func acceptsWhatBurnSends() throws {
        let alert = try #require(RelayedAlert.parse(Self.data(#"{"id":"00000000-0000-4000-8000-00000000000c","kind":"signIn","tool":"codex"}"#)))
        #expect(alert.tool == .codex)
        #expect(alert.controlAlert.title == "Codex sign-in needed")
        #expect(alert.controlAlert.body == "An account needs signing in on another of your computers.")
        #expect(alert.controlAlert.remote == true)
        #expect(alert.controlAlert.account == nil)
    }

    @Test(arguments: [
        "", "not json", "[]", "{}",
        #"{"id":"alert-0001","kind":"out","tool":"claude"}"#,
        #"{"id":"alert-0001","kind":"signIn","tool":"gemini"}"#,
        #"{"id":"alert-0001","kind":"signIn","tool":"antigravity"}"#,
        #"{"id":"short","kind":"signIn","tool":"claude"}"#,
        #"{"id":"ALERT-0001","kind":"signIn","tool":"claude"}"#,
        #"{"id":"../../evil01","kind":"signIn","tool":"claude"}"#,
        #"{"id":"alert 0001","kind":"signIn","tool":"claude"}"#,
        #"{"id":"alert-0001;rm","kind":"signIn","tool":"claude"}"#,
    ])
    func rejectsAnythingElse(_ json: String) {
        #expect(RelayedAlert.parse(Self.data(json)) == nil)
    }

    @Test func computerNameRules() {
        #expect(RelayedAlert.computerName("Studio") == "Studio")
        #expect(RelayedAlert.computerName("Sam's MacBook Pro") == "Sam's MacBook Pro")
        for bad in ["", " lead", "trail ", "a\nb", "x;y", "$(x)", "a\"b", String(repeating: "m", count: 64)] {
            #expect(RelayedAlert.computerName(bad) == nil, "\(bad)")
        }
        #expect(RelayedAlert.parse(Self.data(#"{"id":"alert-0001","kind":"signIn","tool":"claude","from":"x\"; do shell"}"#)) == nil)
    }

    @Test func rejectsLongInput() {
        let id = String(repeating: "a", count: 65)
        #expect(RelayedAlert.parse(Self.data(#"{"id":"\#(id)","kind":"signIn","tool":"claude"}"#)) == nil)
        let padded = #"{"id":"alert-0001","kind":"signIn","tool":"claude","pad":"\#(String(repeating: "x", count: 1100))"}"#
        #expect(RelayedAlert.parse(Self.data(padded)) == nil)
    }
}

@MainActor
struct AlertRelayTests {
    /// The other computers: what each was sent, and which of them answer.
    private actor Others {
        private(set) var sent: [String: [String]] = [:]
        private(set) var payloads: [Data] = []
        private var away: Set<String>
        init(away: Set<String> = []) { self.away = away }
        func take(_ host: String, _ payload: Data) -> Bool {
            payloads.append(payload)
            sent[host, default: []] += [RelayedAlert.parse(payload)?.id ?? "not an alert"]
            return !away.contains(host)
        }
        func set(away: Set<String>) { self.away = away }
        func ids(_ host: String) -> [String] { sent[host] ?? [] }
    }

    private static let studio = "studio.example.com", mini = "mini.example.com"
    private let file = FileManager.default.temporaryDirectory.appending(path: "burn-relay-\(UUID().uuidString).json")
    private let start = Date(timeIntervalSince1970: 1_780_000_000)

    private func relay(_ others: Others, name: String? = nil) -> AlertRelay {
        AlertRelay(send: { await others.take($0, $1) }, from: { name }, file: file)
    }

    private func add(_ relay: AlertRelay, _ ids: String..., tool: Tool = .claude) {
        for id in ids { relay.enqueue(RelayedAlert(id: id, kind: "signIn", tool: tool), account: "Account-\(id)", now: start) }
    }

    /// One poll, and the sends it started.
    private func poll(_ relay: AlertRelay, _ hosts: [String] = [studio], after minutes: Double = 0) async {
        relay.poll(hosts: hosts, now: start + minutes * 60)
        for task in relay.sending.values { await task.value }
    }

    @Test func everyComputerNamedGetsTheAlertOnce() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(), relay = relay(others, name: "Laptop")
        add(relay, "alert-0001")
        await poll(relay, [Self.studio, Self.mini])
        #expect(await others.ids(Self.studio) == ["alert-0001"])
        #expect(await others.ids(Self.mini) == ["alert-0001"])
        let sent = try #require(await others.payloads.first.flatMap(RelayedAlert.parse))
        #expect(sent == RelayedAlert(id: "alert-0001", kind: "signIn", tool: .claude, from: "Laptop"))
        #expect(sent.controlAlert.body == "An account needs signing in on Laptop.")
        // The account stays here.
        #expect(await others.payloads.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("ccount") })
        await poll(relay, [Self.studio, Self.mini], after: 60)
        #expect(await others.payloads.count == 2 && relay.waiting.isEmpty)
    }

    /// One that is asleep is tried every half hour, and gets the alert once awake. It costs the other nothing.
    @Test func oneThatIsAwayGetsItOnceBack() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(away: [Self.studio]), relay = relay(others)
        add(relay, "alert-0001", "alert-0002")
        for minutes in stride(from: 0.0, through: 90, by: 5) { await poll(relay, [Self.studio, Self.mini], after: minutes) }
        // At 0, 30, 60 and 90 minutes, and no second alert to one that didn't take the first.
        #expect(await others.ids(Self.studio) == Array(repeating: "alert-0001", count: 4))
        #expect(await others.ids(Self.mini) == ["alert-0001", "alert-0002"])
        await others.set(away: [])
        await poll(relay, [Self.studio, Self.mini], after: 120)
        #expect(await others.ids(Self.studio).suffix(2) == ["alert-0001", "alert-0002"])
        #expect(await others.ids(Self.mini).count == 2 && relay.waiting.isEmpty)
    }

    @Test func aDayOldAlertIsLetGo() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(away: [Self.studio]), relay = relay(others)
        add(relay, "alert-0001")
        await poll(relay, after: 24 * 60 - 1)
        #expect(await others.ids(Self.studio).count == 1 && relay.waiting.count == 1)
        await poll(relay, after: 24 * 60)
        #expect(relay.waiting.isEmpty)
    }

    /// Signed in again before the other computer woke up: nothing to say any more.
    @Test func anAlertOfAnAccountThatWorksAgainIsLetGo() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(), relay = relay(others)
        add(relay, "alert-0001", "alert-0002")
        add(relay, "alert-0003", tool: .codex)
        relay.keep(.claude, only: ["account-alert-0002"])
        await poll(relay)
        #expect(await others.ids(Self.studio) == ["alert-0002", "alert-0003"])
    }

    @Test func itsAccountWorkingAgainStopsWhatIsStillToSend() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let gate = AsyncStream<Void>.makeStream(), others = Others()
        let relay = AlertRelay(send: { host, payload in
            for await _ in gate.stream { break }
            return await others.take(host, payload)
        }, from: { nil }, file: file)
        add(relay, "alert-0001", "alert-0002")
        relay.poll(hosts: [Self.studio], now: start)
        let sending = relay.sending[Self.studio]
        relay.keep(.claude, only: ["account-alert-0001"])
        gate.continuation.finish()
        await sending?.value
        #expect(await others.ids(Self.studio) == ["alert-0001"])
    }

    /// A restart forgets neither the alert nor who has it already.
    @Test func aRestartKeepsWhatWaitsAndForWhom() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(away: [Self.studio])
        let first = relay(others)
        add(first, "alert-0001")
        await poll(first, [Self.studio, Self.mini])
        await others.set(away: [])
        let second = relay(others)
        #expect(second.waiting == first.waiting && second.waiting.first?.sent == [Self.mini])
        second.keep(.claude, only: ["account-alert-0001"])
        await poll(second, [Self.studio, Self.mini], after: 1)
        #expect(await others.ids(Self.studio).count == 2)
        #expect(await others.ids(Self.mini).count == 1)
        #expect(relay(others).waiting.isEmpty)
    }

    /// Its account may have been signed in while Burn was off: nothing goes out until that tool was read again.
    @Test(arguments: [true, false]) func afterARestartEachToolIsReadBeforeItsAlertsGo(works: Bool) async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(), first = relay(others)
        add(first, "alert-0001")
        let second = relay(others)
        second.keep(.codex, only: [])
        await poll(second)
        #expect(await others.payloads.isEmpty && second.waiting.count == 1)
        second.keep(.claude, only: works ? [] : ["account-alert-0001"])
        await poll(second, after: 5)
        #expect(await others.ids(Self.studio) == (works ? [] : ["alert-0001"]) && second.waiting.isEmpty)
    }

    /// A slow computer holds up no poll and no other computer, and a stop or a crash meanwhile loses nothing.
    @Test(arguments: [true, false]) func aSlowComputerHoldsUpNothing(isStopped: Bool) async {
        defer { try? FileManager.default.removeItem(at: file) }
        let gate = AsyncStream<Void>.makeStream(), others = Others(), slow = Self.studio
        let relay = AlertRelay(send: { host, payload in
            if host == slow { for await _ in gate.stream { break } }
            return await others.take(host, payload)
        }, from: { nil }, file: file)
        add(relay, "alert-0001")
        relay.poll(hosts: [Self.studio, Self.mini], now: start)
        let sending = relay.sending[Self.studio]
        await relay.sending[Self.mini]?.value
        add(relay, "alert-0002")
        relay.poll(hosts: [Self.studio, Self.mini], now: start + 60)
        await relay.sending[Self.mini]?.value
        #expect(await others.ids(Self.mini) == ["alert-0001", "alert-0002"])
        if isStopped { relay.stop() }
        // What the next start finds, should this one end here.
        let next = self.relay(others)
        #expect(next.waiting.map(\.alert.id) == ["alert-0001", "alert-0002"] && next.waiting.allSatisfy { $0.sent == [Self.mini] })
        gate.continuation.finish()
        await sending?.value
        #expect(self.relay(others).waiting.count == (isStopped ? 2 : 1))
    }

    @Test func aStoppedRelaySendsNothingMore() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(), relay = relay(others)
        add(relay, "alert-0001")
        relay.stop()
        await poll(relay)
        #expect(await others.payloads.isEmpty && self.relay(others).waiting.count == 1)
    }

    /// Naming a computer later doesn't send it old alerts.
    @Test func withNoneNamedNothingWaits() async {
        defer { try? FileManager.default.removeItem(at: file) }
        let others = Others(), relay = relay(others)
        add(relay, "alert-0001")
        await poll(relay, [])
        await poll(relay)
        #expect(await others.payloads.isEmpty && relay.waiting.isEmpty)
    }

    @Test func onlyTheNewestAreKept() {
        defer { try? FileManager.default.removeItem(at: file) }
        let relay = relay(Others()), ids = (0...AlertRelay.keep).map { "alert-\(1000 + $0)" }
        for id in ids { add(relay, id) }
        #expect(relay.waiting.map(\.alert.id) == ids.suffix(AlertRelay.keep))
        #expect(self.relay(Others()).waiting == relay.waiting)
    }
}

struct ControlNotifyTests {
    let inbox = FileManager.default.temporaryDirectory.appending(path: "burn-inbox-\(UUID().uuidString)", directoryHint: .isDirectory)

    static func stdin(_ text: String) throws -> FileHandle {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try pipe.fileHandleForWriting.close()
        return pipe.fileHandleForReading
    }

    @Test func commandLine() {
        guard case .notify = ControlCommand.invocation(from: ["notify"]) else { Issue.record("notify"); return }
        for extra in [["notify", "--json"], ["notify", "x"]] {
            guard case .badUsage = ControlCommand.invocation(from: extra) else { Issue.record("\(extra)"); continue }
        }
    }

    @Test func validAlertLandsInTheInboxAndIsTakenOnce() throws {
        let code = ControlNotify.run(stdin: try Self.stdin(#"{"id":"alert-0001","kind":"signIn","tool":"claude"}"#), inbox: inbox)
        #expect(code == 0)
        #expect(ControlNotify.take(inbox: inbox, limit: 5) == [RelayedAlert(id: "alert-0001", kind: "signIn", tool: .claude)])
        #expect(ControlNotify.take(inbox: inbox, limit: 5).isEmpty)
        try FileManager.default.removeItem(at: inbox)
    }

    @Test func badInputIsRefusedAndNothingIsSaved() throws {
        let code = ControlNotify.run(stdin: try Self.stdin(#"{"id":"../escape-1","kind":"signIn","tool":"claude"}"#), inbox: inbox)
        #expect(code == 2)
        #expect(!FileManager.default.fileExists(atPath: inbox.path))
        #expect(ControlNotify.run(stdin: try Self.stdin(""), inbox: inbox) == 2)
    }

    /// A backlog drains a few per step, oldest first; anything over a day old is dropped unread.
    @Test func takeIsBoundedAndDropsOldAlerts() throws {
        let now = Date()
        for index in 0..<8 {
            #expect(ControlNotify.save(RelayedAlert(id: "alert-000\(index)", kind: "signIn", tool: .claude), inbox: inbox))
            let file = inbox.appending(path: "alert-000\(index).json")
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(TimeInterval(index * 60 - 3600))], ofItemAtPath: file.path)
        }
        let old = inbox.appending(path: "alert-0000.json")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-ControlNotify.maxAge - 60)], ofItemAtPath: old.path)
        #expect(ControlNotify.take(inbox: inbox, limit: 5, now: now).map(\.id) == ["alert-0001", "alert-0002", "alert-0003", "alert-0004", "alert-0005"])
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(ControlNotify.take(inbox: inbox, limit: 5, now: now).map(\.id) == ["alert-0006", "alert-0007"])
        #expect(ControlNotify.take(inbox: inbox, limit: 5, now: now).isEmpty)
        try FileManager.default.removeItem(at: inbox)
    }

    @Test func takeDropsInvalidFiles() throws {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: inbox.appending(path: "junk.json"))
        try Data(#"{"id":"x","kind":"signIn","tool":"claude"}"#.utf8).write(to: inbox.appending(path: "short.json"))
        #expect(ControlNotify.take(inbox: inbox, limit: 5).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
        try FileManager.default.removeItem(at: inbox)
    }
}
