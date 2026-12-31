// The answer shape (`--json`), the local commands' answers, exit 3 with no service, and old
// and new readers of the queue and status files. Scratch folders only; no real home.
import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

struct ControlAnswerTests {
    /// The printed JSON as an object; fails the test if it is not exactly one line holding one.
    static func object(_ answer: ControlAnswer) throws -> [String: Any] {
        let line = answer.json
        #expect(!line.contains("\n"), "one line")
        let value = try JSONSerialization.jsonObject(with: Data(line.utf8))
        return try #require(value as? [String: Any])
    }

    static func status(checkedAt: Date?, message: String? = nil) -> ControlStatus {
        ControlStatus(
            state: "watching", message: message, usageOnly: true, busy: false,
            codexSessions: nil, polledAt: nil,
            claudeAccounts: [], codexAccounts: [], checkedAt: checkedAt
        )
    }

    static func write(_ status: ControlStatus, to folder: ControlFolder) throws {
        try FileManager.default.createDirectory(at: folder.directory, withIntermediateDirectories: true)
        try JSONEncoder.control.encode(status).write(to: folder.status)
    }

    // MARK: The shape

    @Test func answerShape() throws {
        let done = try Self.object(ControlAnswer(ok: true, code: "done", message: "Switched.", data: ["account": .string("a@example.com")]))
        #expect(done["ok"] as? Bool == true)
        #expect(done["code"] as? String == "done")
        #expect(done["message"] as? String == "Switched.")
        #expect(done["account"] as? String == "a@example.com", "data sits beside the fixed keys")
        #expect(done["fix"] == nil)
        #expect(done["needsPerson"] == nil)

        // `fix` is always there when ok is false, even for an older service's bare failure.
        let failed = try Self.object(ControlAnswer(ControlResponse(id: "a", ok: false, message: "No.")))
        #expect(failed["ok"] as? Bool == false)
        #expect(failed["code"] as? String == "failed")
        #expect((failed["fix"] as? String)?.isEmpty == false)

        // Data never overrides a fixed key.
        let clash = try Self.object(ControlAnswer(ok: false, code: "x", message: "m", fix: "f", data: ["ok": .bool(true), "code": .string("y"), "message": .string("z"), "fix": .string("g")]))
        #expect(clash["ok"] as? Bool == false)
        #expect(clash["code"] as? String == "x")
        #expect(clash["message"] as? String == "m")
        #expect(clash["fix"] as? String == "f")
    }

    @Test func textIsTheMessageThenTheFix() {
        // An older service's answer has no `fix`, so only its message prints.
        #expect(ControlAnswer(ControlResponse(id: "a", ok: false, message: "No.")).text == "No.")
        #expect(ControlAnswer(ControlResponse(id: "a", ok: true, message: "Done.")).text == "Done.")
        #expect(ControlAnswer(ok: false, code: "c", message: "No.", fix: "Run this.").text == "No.\nRun this.")
        // Answers go to stdout; usage and service problems to stderr.
        #expect(!ControlAnswer(ok: false, code: "c", message: "m").textGoesToStandardError)
        #expect(ControlAnswer.notRunning.textGoesToStandardError)
        #expect(ControlAnswer.badUsage().textGoesToStandardError)
    }

    @Test func serviceAnswerKeepsItsFields() {
        let response = ControlResponse(id: "a", ok: false, message: "Busy.", code: "busy", fix: "Wait a minute.", needsPerson: false, data: ["n": .number(2)])
        let answer = ControlAnswer(response)
        #expect(answer.code == "busy")
        #expect(answer.fix == "Wait a minute.")
        #expect(answer.data == ["n": .number(2)])
        #expect(answer.exitCode == 1)
    }

    // MARK: Old and new readers

    @Test func oldResponseFilesStillRead() throws {
        let old = #"{"id":"a","ok":true,"message":"Done."}"#
        let response = try JSONDecoder.control.decode(ControlResponse.self, from: Data(old.utf8))
        #expect(response == ControlResponse(id: "a", ok: true, message: "Done."))
        #expect(ControlAnswer(response).code == "done")
        // A plain answer writes no new keys, so its file is what an older build wrote.
        let written = try JSONSerialization.jsonObject(with: JSONEncoder.control.encode(response)) as? [String: Any]
        #expect(Set(written?.keys ?? [:].keys) == ["id", "ok", "message"])
    }

    @Test func aFullAnswerReadsBackWhole() throws {
        let full = ControlResponse(id: "a", ok: false, message: "Busy.", code: "busy", fix: "Wait.", needsPerson: true, data: ["list": .array([.string("x"), .null])])
        #expect(try JSONDecoder.control.decode(ControlResponse.self, from: JSONEncoder.control.encode(full)) == full)
    }

    // MARK: No service

    @MainActor
    @Test func statusWithNoServiceExitsThree() async throws {
        let folder = ControlFolder(home: try scratch())
        let sleeps = Counter()
        let context = ControlContext(folder: folder, home: folder.directory, sleep: { _ in sleeps.add() })
        let answer = await ControlStatusRead.answer(context)
        #expect(answer.exitCode == 3)
        #expect(answer.code == "not_running")
        #expect(try Self.object(answer)["fix"] != nil)
        #expect(await ControlStatusRead.surelyDown(context))
        #expect(sleeps.value == 0, "no status file: no wait")
    }

    @Test func staleStatusExitsThreeAndKeepsTheLastState() async throws {
        let folder = ControlFolder(home: try scratch())
        let now = Date()
        try Self.write(Self.status(checkedAt: now.addingTimeInterval(-600)), to: folder)
        let sleeps = Counter()
        let context = ControlContext(folder: folder, home: folder.directory, clock: { now }, sleep: { _ in sleeps.add() })
        let answer = await ControlStatusRead.answer(context)
        #expect(answer.exitCode == 3)
        #expect(answer.code == "not_running")
        #expect(try Self.object(answer)["state"] as? String == "watching")
        #expect(sleeps.value == 20, "waited the full 20 seconds for a heartbeat first")
        #expect(answer.text.hasPrefix("Burn's service has not answered since "))
        #expect(answer.text.contains("\n"), "the last known state follows")
        #expect(await ControlStatusRead.surelyDown(context))
    }

    /// After sleep the file looks old until the next heartbeat: a fresh one inside the grace
    /// means the service is alive.
    @Test func oldLookingStatusWaitsForTheNextHeartbeat() async throws {
        let folder = ControlFolder(home: try scratch())
        let now = Date()
        try Self.write(Self.status(checkedAt: now.addingTimeInterval(-180)), to: folder)
        let sleeps = Counter()
        let context = ControlContext(folder: folder, home: folder.directory, clock: { now }, sleep: { _ in
            sleeps.add()
            if sleeps.value == 3 { try? Self.write(Self.status(checkedAt: now), to: folder) }
        })
        let answer = await ControlStatusRead.answer(context)
        #expect(answer.exitCode == 0)
        #expect(answer.code == "status")
        #expect(sleeps.value == 3)
        // A fresh file never waits.
        let none = Counter()
        #expect(!(await ControlStatusRead.surelyDown(ControlContext(folder: folder, home: folder.directory, clock: { now }, sleep: { _ in none.add() }))))
        #expect(none.value == 0)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    @Test func liveStatusPrintsTheFileWithTheShape() async throws {
        let folder = ControlFolder(home: try scratch())
        let now = Date()
        try Self.write(Self.status(checkedAt: now.addingTimeInterval(-10)), to: folder)
        let answer = await ControlStatusRead.answer(ControlContext(folder: folder, home: folder.directory, clock: { now }))
        #expect(answer.exitCode == 0)
        let object = try Self.object(answer)
        #expect(object["ok"] as? Bool == true)
        #expect(object["code"] as? String == "status")
        #expect(object["state"] as? String == "watching", "older readers still find status.json's fields")
        #expect(!(await ControlStatusRead.surelyDown(ControlContext(folder: folder, home: folder.directory, clock: { now }))))
        // Without --json, the plain status text.
        #expect(answer.text == StatusText.render(Self.status(checkedAt: now.addingTimeInterval(-10)), report: nil, now: now)
            + "\nAdd an account: `burn add claude` or `burn add codex`.")
    }

    /// No heartbeat, so its age says nothing: a request is still sent.
    @Test func aStatusWithNoHeartbeatIsUnreadableNotDown() async throws {
        let folder = ControlFolder(home: try scratch())
        try Self.write(Self.status(checkedAt: nil, message: "Watching."), to: folder)
        let answer = await ControlStatusRead.answer(ControlContext(folder: folder, home: folder.directory))
        #expect(answer.code == "status_unreadable")
        #expect(!(await ControlStatusRead.surelyDown(ControlContext(folder: folder, home: folder.directory))))
    }

    // MARK: An older service and a command it does not know

    @Test func droppedRequestIsSeen() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        try queue.submit(request)
        #expect(!queue.wasDropped(id: request.id), "waiting")
        // An older build: claim() takes the file, cannot decode the verb, removes it.
        let unknown = ControlRequest(action: .refresh)
        try queue.submit(unknown)
        let file = queue.requests.appending(path: "\(unknown.id).json")
        let text = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"refresh\"", with: "\"remove-claude-from-the-future\"")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let taken = queue.claim()
        #expect(taken.map(\.id) == [request.id])
        #expect(!queue.wasDropped(id: request.id), "claimed and running")
        #expect(queue.wasDropped(id: unknown.id))
        // Answered: not dropped, until the answer is taken.
        try queue.answer(ControlResponse(id: request.id, ok: true, message: "Done."))
        #expect(!queue.wasDropped(id: request.id))
        #expect(queue.takeResponse(id: request.id)?.ok == true)
        #expect(ControlAnswer.updateNeeded.exitCode == 3)
    }

    // MARK: Interrupts, prompts and bad numbers

    /// Ctrl-C during the status wait, before the request is written: it answers `interrupted`
    /// and says nothing was sent, and no request file appears.
    @MainActor
    @Test func interruptBeforeTheRequestIsWritten() throws {
        let queue = ControlQueue(directory: try scratch())
        let request = ControlRequest(action: .refresh)
        #expect(ControlCommand.interrupted(request, queue: queue, relay: nil, submitted: false) == "Cancelled; the request was not sent.")
        #expect(queue.claim().isEmpty)
    }

    /// status.json is read from disk: a huge, infinite or NaN number prints, never traps.
    @Test func hugeNumbersNeverCrashTheStatusText() throws {
        for value in [1e20, -1e20, .infinity, -.infinity, .nan] { _ = StatusText.clampedInt(value) }
        #expect(StatusText.clampedInt(42.0) == 42)
        #expect(StatusText.clampedInt(.nan) == 0)
        #expect(StatusText.age(.distantPast, now: .distantFuture).hasSuffix("h"))
    }

    @Test func aMeasuredRateShowsWithNothingToCompareItTo() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func text(covers: Double?) -> String {
            let tool = Report.ToolReport(tool: .claude, readAt: now, pace: 1, ideal: 0, left: 1, accounts: [.init(id: "a")],
                                         forecast: nil, covers: covers)
            return StatusText.render(Self.status(checkedAt: now), report: Report(writtenAt: now, zone: "UTC", tools: [tool]), now: now)
        }
        #expect(text(covers: nil).contains("Claude: 1.00%/h, 1% left"))
        #expect(text(covers: 0).contains("Claude: no pace yet, 1% left"))
    }

    @Test func anAccountWhoseWeekHasEndedHasNoBalance() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = [Report.Account(id: "a", left: 40, resets: now - 60), Report.Account(id: "b", left: 30, resets: now + 60)]
        let tool = Report.ToolReport(tool: .codex, readAt: now - 120, pace: 1, ideal: 1, left: 35, accounts: accounts, forecast: nil)
        let text = StatusText.render(Self.status(checkedAt: now), report: Report(writtenAt: now, zone: "UTC", tools: [tool]), now: now)
        #expect(text.contains("a  ? left  resets any minute\n") && text.contains("b  30% left  resets in 1m"))
        // The same from the service's own status, while there is no report.
        func codex(_ id: String, left: Double, resets: Date) -> CodexAccountUsage {
            CodexAccountUsage(accountID: id, email: "\(id)@example.com", isActive: false, freshness: .fresh, shortWindow: nil,
                              weekly: .init(utilization: 100 - left, resetsAt: resets))
        }
        let status = ControlStatus(state: "watching", message: nil, usageOnly: true, busy: false,
                                   codexSessions: nil, polledAt: nil, claudeAccounts: [],
                                   codexAccounts: [codex("a", left: 40, resets: now - 60), codex("b", left: 30, resets: now + 60)],
                                   checkedAt: now)
        let fallback = StatusText.render(status, report: nil, now: now)
        #expect(fallback.contains("[a]  ? left") && fallback.contains("[b]  30% left"))
    }

    /// Time still ahead rounds up, as the page and the menu do; time gone rounds down.
    @Test func timeAheadRoundsUpAndIsNeverZero() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect([-60, 0, 30, 3_570, 3_600].map { StatusText.ahead(now.addingTimeInterval($0), now: now) }
            == [nil, nil, "in 1m", "in 1h 0m", "in 1h 0m"])
        #expect(StatusText.age(now - 119, now: now) == "1m")
    }

    // MARK: Local commands

    @MainActor
    @Test func localCommandsAnswerWithTheShape() async throws {
        let home = try scratch()
        let context = ControlContext(folder: ControlFolder(home: home), home: home)
        for entry in ControlCommandList.all {
            guard case .local(let run)? = entry.parse([]) else { continue }
            let answer = await run(context)
            let object = try Self.object(answer)
            #expect(object["ok"] is Bool, "\(entry.name)")
            #expect((object["code"] as? String)?.isEmpty == false, "\(entry.name)")
            #expect((object["message"] as? String)?.contains("\n") == false, "\(entry.name): one sentence")
            #expect(!answer.json.contains("—") && !answer.text.contains("—"), "\(entry.name): no em dashes")
        }
    }

    @Test func pathsNameBurnsFoldersUnderTheGivenHome() throws {
        // Built at run time: no literal home path in the repo.
        let home = try scratch()
        let paths = ControlPaths(home: home, folder: ControlFolder(home: home))
        let byKey = Dictionary(uniqueKeysWithValues: paths.lines.map { ($0.key, $0.value) })
        #expect(byKey["data"] == home.path + "/Library/Application Support/Burn")
        #expect(byKey["accounts"] == home.path + "/Library/Application Support/Burn/accounts")
        #expect(byKey["config"] == home.path + "/Library/Application Support/Burn/accounts/config.json")
        #expect(byKey["status"] == home.path + "/Library/Application Support/Burn/control/status.json")
        #expect(byKey["log"] == home.path + "/Library/Application Support/Burn/service.log")
        #expect(byKey["output"] == home.path + "/Library/Logs/burn-control.log")
    }

    @Test func versionNeverMadeUp() throws {
        let unknown = try Self.object(ControlVersion.answer(nil))
        #expect(unknown["version"] == nil)
        #expect(unknown["ok"] as? Bool == true)
        #expect(try Self.object(ControlVersion.answer("0.1.0"))["version"] as? String == "0.1.0")
    }
}
