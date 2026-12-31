// Byte-for-byte pins on what other tools read from burn-control: status.json, the status text, the command line and the
// action names.
@testable import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

@Suite struct ControlGoldenTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func status(codexSessions: String?, busy: Bool) -> ControlStatus {
        ControlStatus(
            state: "watching", message: "Refreshed.", usageOnly: true, busy: busy, codexSessions: codexSessions,
            polledAt: now.addingTimeInterval(-180),
            claudeAccounts: [
                ClaudeAccountUsage(accountUUID: "u1", email: "one@example.com", isActive: true, freshness: .fresh,
                                   fiveHour: UsageWindow(utilization: 42.4, resetsAt: nil), weekly: UsageWindow(utilization: 80, resetsAt: nil), fable: nil),
                ClaudeAccountUsage(accountUUID: "u2", email: "two@example.com", isActive: false, freshness: .stale,
                                   fiveHour: nil, weekly: UsageWindow(utilization: 100, resetsAt: nil), fable: nil),
            ],
            codexAccounts: [
                CodexAccountUsage(accountID: "acct-a", email: "c@example.com", isActive: true, freshness: .fresh,
                                  shortWindow: UsageWindow(utilization: 5, resetsAt: nil), weekly: UsageWindow(utilization: 10, resetsAt: nil),
                                  availableResetCredits: 2, issue: nil),
            ]
        )
    }

    /// `status()`'s accounts as text when there is no report to use.
    static let accountRows = """

        Claude:
        * one@example.com [u1]  20% left
          two@example.com [u2]  0% left

        Codex:
        * c@example.com [acct-a]  90% left
        """

    static func json(_ status: ControlStatus) throws -> String {
        try #require(String(data: JSONEncoder.control.encode(status), encoding: .utf8))
    }

    /// Everything after the account arrays, which are core and pinned by their own tests.
    static func tail(_ json: String) throws -> String {
        let marker = try #require(json.range(of: "  \"codexSessions\"") ?? json.range(of: "  \"message\""))
        return String(json[marker.lowerBound...])
    }

    @Test func statusJSONWithOps() throws {
        let json = try Self.json(Self.status(codexSessions: "2 sessions need attention.", busy: true))
        #expect(json.hasPrefix("{\n  \"busy\" : true,\n  \"claudeAccounts\" : ["))
        #expect(try Self.tail(json) == """
              "codexSessions" : "2 sessions need attention.",
              "message" : "Refreshed.",
              "polledAt" : "2027-01-15T07:57:00Z",
              "state" : "watching",
              "usageOnly" : true
            }
            """)
    }

    @Test func statusJSONWithoutOps() throws {
        var status = Self.status(codexSessions: nil, busy: false)
        status.checkedAt = Self.now
        let json = try Self.json(status)
        #expect(json.hasPrefix("{\n  \"busy\" : false,\n  \"checkedAt\" : \"2027-01-15T08:00:00Z\",\n  \"claudeAccounts\" : ["))
        #expect(try JSONDecoder.control.decode(ControlStatus.self, from: Data(json.utf8)) == status)
        #expect(!json.contains("codexSessions"))
        #expect(try Self.tail(json) == """
              "message" : "Refreshed.",
              "polledAt" : "2027-01-15T07:57:00Z",
              "state" : "watching",
              "usageOnly" : true
            }
            """)
    }

    static let report = Report(writtenAt: now, zone: "Australia/Melbourne", tools: [
        Report.ToolReport(
            tool: .claude, readAt: now.addingTimeInterval(-180), pace: 2, ideal: 1.5, level: .over, left: 40.4,
            nextReset: now.addingTimeInterval(28 * 3600), active: "u1",
            accounts: [
                .init(id: "u1", email: "one@example.com", left: 80, resets: now.addingTimeInterval(28 * 3600)),
                .init(id: "u2", email: "two@example.com", signIn: .signIn, note: "Not read lately"),
            ],
            target: .init(currency: "AUD", amount: 100, spent: 12.5, ends: now.addingTimeInterval(86_400), behind: false),
            forecast: .init(), reopen: ["Claude"], startAgain: ["2 terminal runs"]
        ),
        Report.ToolReport(
            tool: .codex, readAt: now, pace: 0, ideal: 0, roomReturns: now.addingTimeInterval(90 * 60), left: 0,
            accounts: [.init(id: "acct-a", left: 0)],
            credits: [.init(expires: now.addingTimeInterval(3 * 86_400))],
            forecast: .init()
        ),
        Report.ToolReport(
            tool: .antigravity, readAt: now.addingTimeInterval(-20 * 60), pace: 1, ideal: 1, level: .ideal, left: 70,
            accounts: [.init(id: "ag", left: 70)], credits: nil, forecast: .init()
        ),
    ], notices: ["Codex was not read."])

    @Test func statusText() {
        let status = Self.status(codexSessions: "2 sessions need attention.", busy: true)
        #expect(StatusText.render(status, report: Self.report, now: Self.now) == """
            State: watching (usage-only)
            Message: Refreshed.
            Codex sessions: 2 sessions need attention.
            Notice: Codex was not read.

            Claude: 2.00%/h (over), just right is 1.50%/h, 40% left, read 3m ago
            * one@example.com [u1]  80% left  resets in 1d 4h
              two@example.com [u2]  ? left  needs a sign-in  Not read lately
              Paid: 12.50 of 100 AUD this month
              Reopen: Claude
              Start again: 2 terminal runs

            Codex: nothing left to burn, room returns in 1h 30m, 0% left, read 0m ago
              acct-a  0% left
              Reset credits: 1, the first expires in 3d 0h

            Antigravity: no reading, last read 20m ago
              ag  ? left
            """)
    }

    /// The same minutes the menu and the page have: a time that has passed is never shown as still ahead.
    @Test func statusTextWhenTheResetHasPassed() {
        let text = StatusText.render(Self.status(codexSessions: nil, busy: false),
                                     report: .init(writtenAt: Self.now, zone: "Australia/Melbourne", tools: [
                                         .init(tool: .codex, readAt: Self.now, pace: 0, ideal: 0, roomReturns: Self.now, left: 0,
                                               nextReset: Self.now, accounts: [], forecast: nil),
                                     ]), now: Self.now)
        #expect(text.hasSuffix("Codex: nothing left to burn, room returns any minute, read 0m ago"))
    }

    @Test func statusTextWithNoReport() {
        let text = StatusText.render(Self.status(codexSessions: nil, busy: false), report: nil, now: Self.now)
        #expect(text == """
            State: watching (usage-only)
            Message: Refreshed.
            No report yet.
            \(Self.accountRows)
            """)
    }

    /// Yesterday's figures are never shown as today's: the accounts come from status.json instead.
    @Test func statusTextWithAnOldReport() {
        let later = Self.now.addingTimeInterval(47 * 60)
        let text = StatusText.render(Self.status(codexSessions: nil, busy: false), report: Self.report, now: later)
        #expect(text.hasSuffix("""
            The report is 47m old, so this is what the service last read.
            \(Self.accountRows)
            """))
        #expect(!text.contains("%/h"))
    }

    /// The help list (ControlCommandList), which is also the usage text. Hidden commands
    /// still run but are not listed.
    @Test func usageString() {
        #expect(ControlCommandList.help() == """
            usage: burn <command> [--json]

              burn help [--json]
              burn status [--json]
              burn switch claude|codex <email or ID> [--json]
              burn add claude|codex [<email>] [--json]
              burn add claude|codex --existing <ID from status found> [--json]
              burn remove claude|codex <email or ID> [--json]
              burn reauth claude|codex <email or ID> [--json]
              burn code [--cancel] [--id <id>] [--json]
              burn reset codex <email or ID> [--json]
              burn refresh [--json]
              burn permissions [--json]
              burn allow switching|reset-credits [--json]
              burn allow paid-usage [<claude email or ID>] [--json]
              burn deny switching|reset-credits|paid-usage [--json]
              burn budget [--json]
              burn budget set <amount> <CUR> [--usd-per-unit <rate>] [--json]
              burn budget clear [--json]
              burn config list [--json]
              burn config get [key] [--json]
              burn config set <key> <value> [--json]
              burn config unset <key> [--json]
              burn doctor [--json]
              burn hook install|remove [--json]
              burn paths [--json]
              burn version [--json]
              burn setup [--json]
              burn setup --app <Burn.app> [--json]
              burn uninstall [--json]

            --json prints one JSON object as the last line: ok, code, message, fix when something is left to do, and the command's own fields.
            Exit codes: 0 done, 1 the action failed, 2 bad usage, 3 the service is not running or is too old, 4 no answer in time, 130 interrupted.
            """)
    }

    /// Every action, its wire name, the command line that sends it, and its queue rules.
    @Test func actionTable() throws {
        let table: [(ControlAction, String, String, TimeInterval, Bool)] = [
            (.switchClaude, "switch-claude", "switch claude a@b.c", 300, true),
            (.switchCodex, "switch-codex", "switch codex a@b.c", 300, true),
            (.reauthClaude, "reauth-claude", "reauth claude a@b.c", 900, true),
            (.reauthCodex, "reauth-codex", "reauth codex a@b.c", 900, true),
            (.addClaude, "add-claude", "add claude", 900, false),
            (.addCodex, "add-codex", "add codex", 900, false),
            (.resetCodex, "reset-codex", "reset codex a@b.c", 300, true),
            (.removeClaude, "remove-claude", "remove claude a@b.c", 300, true),
            (.removeCodex, "remove-codex", "remove codex a@b.c", 300, true),
            (.addExistingClaude, "add-existing-claude", "add claude --existing a@b.c", 300, true),
            (.addExistingCodex, "add-existing-codex", "add codex --existing a@b.c", 300, true),
            (.recheckCodexSessions, "recheck-codex-sessions", "recheck-codex-sessions", 300, false),
            (.refresh, "refresh", "refresh", 300, false),
        ]
        #expect(ControlAction.allCases == table.map(\.0))
        for (action, name, line, timeout, needsAccount) in table {
            #expect(action.rawValue == name)
            let wire = try JSONEncoder.control.encode(ControlRequest(id: "r", action: action, createdAt: Date(timeIntervalSince1970: 0)))
            #expect(String(decoding: wire, as: UTF8.self).contains(#""action" : "\#(name)""#))
            let request = ControlCommandLine.request(from: line.split(separator: " ").map(String.init))
            #expect(request?.action == action)
            #expect(request?.account == (needsAccount ? "a@b.c" : nil))
            #expect(action.answerTimeout == timeout)
        }
    }
}
