// What a `burn-control` command line asks for. Nothing here starts a service, sends a request or touches a real home.
import BurnAccounts
import Foundation
import Testing
@testable import BurnControl

struct ControlCommandTests {
    typealias Invocation = ControlCommand.Invocation

    /// The request a command line asks for, or nil when it is not one.
    static func request(_ arguments: [String]) -> ControlRequest? {
        guard case .command(.request(let request), _) = ControlCommand.invocation(from: arguments) else { return nil }
        return request
    }

    static func isBadUsage(_ arguments: [String]) -> Bool {
        if case .badUsage = ControlCommand.invocation(from: arguments) { return true }
        return false
    }

    @Test func badUsage() {
        for arguments in [
            [], ["bogus"], ["--json"],
            ["run", "--json"], ["run", "now"], ["run", "--automatic-resets"], ["engine"],
            ["status", "--automatic-resets"], ["status", "all"],
            ["switch", "claude"], ["switch", "gemini", "a@example.com"], ["switch", "claude", ""], ["switch", "claude", "a", "b"],
            ["reauth", "codex"], ["add"], ["add", "claude", "extra"], ["add", "codex", "--existing"], ["reset", "codex"],
            ["reset", "claude", "a@example.com"], ["refresh", "now"], ["recheck-codex-sessions", "x"], ["update-host"],
            ["help", "me"], ["paths", "x"], ["version", "2"], ["doctor", "extra"],
        ] {
            #expect(Self.isBadUsage(arguments), "\(arguments)")
        }
        // Bad usage still answers as JSON when it was asked for.
        guard case .badUsage(json: true) = ControlCommand.invocation(from: ["bogus", "--json"]) else { Issue.record("bogus --json"); return }
    }

    /// `--json` changes how the answer prints, never the request, wherever it stands.
    @Test func aCommandNamesItsAccountInTheRequest() throws {
        let request = try #require(Self.request(["switch", "--json", "claude", "a@example.com"]))
        #expect((request.action, request.account, request.pasteCode) == (.switchClaude, "a@example.com", nil))
    }

    @Test func aSignInAlwaysShowsItsLinkInTheCommand() throws {
        for (arguments, action, account) in [
            (["reauth", "claude", "a@example.com"], ControlAction.reauthClaude, "a@example.com" as String?),
            (["add", "claude"], .addClaude, nil),
            (["reauth", "codex", "a@example.com"], .reauthCodex, "a@example.com"),
            (["add", "codex"], .addCodex, nil),
        ] {
            guard let request = Self.request(arguments) else {
                Issue.record("\(arguments) is not a request")
                continue
            }
            #expect(request.action == action)
            #expect(request.account == account)
            #expect(request.pasteCode == true)
            #expect(ControlSignInFiles(directory: URL(filePath: "/x"), id: request.id) != nil, "the id names the sign-in files")
        }
    }

    /// One working command line per entry in the list. A new command adds its line here, and
    /// this test fails until it does.
    static let sampleArguments: [String: [String]] = [
        "help": [], "status": [], "paths": [], "version": [],
        "switch": ["claude", "a@example.com"], "add": ["codex"], "reauth": ["codex", "a@example.com"],
        "reset": ["codex", "a@example.com"], "remove": ["codex", "a@example.com"], "refresh": [],
        "recheck-codex-sessions": [], "code": ["--cancel"],
        "uninstall": [], "setup": [],
        "permissions": [], "allow": ["switching"], "deny": ["paid-usage"], "budget": ["clear"], "config": ["list"],
        "doctor": [], "hook": ["install"],
    ]

    @Test func everyCommandAcceptsJSON() {
        let names = ControlCommandList.all.map(\.name)
        #expect(Set(names).count == names.count, "one entry per name")
        #expect(Set(names) == Set(Self.sampleArguments.keys), "every command has a sample line")
        // SetupCommand answers these two before the others (SetupTests).
        for name in names where !["setup", "uninstall"].contains(name) {
            let arguments = [name] + (Self.sampleArguments[name] ?? [])
            for (line, json) in [(arguments, false), (arguments + ["--json"], true)] {
                switch ControlCommand.invocation(from: line) {
                case .command(_, let parsedJSON): #expect(parsedJSON == json, "\(line)")
                default: Issue.record("\(line) does not parse")
                }
            }
        }
    }

    /// `remove` forgets one account and `uninstall` removes only the app: a slip in either is never the other.
    @Test(arguments: [
        ["remove"], ["remove", "claude"], ["remove", "codex"], ["remove", "a@example.com"], ["remove", "gemini", "a@example.com"],
        ["remove", "claude", ""], ["remove", "claude", "a@example.com", "b@example.com"], ["remove", "--all"],
        ["uninstall", "claude"], ["uninstall", "claude", "a@example.com"], ["uninstall", "--all"],
    ])
    func removeAndUninstallTakeExactlyTheirArguments(_ line: [String]) {
        for arguments in [line, line + ["--json"], ["--json"] + line] {
            guard case .badUsage = ControlCommand.invocation(from: arguments) else {
                Issue.record("\(arguments) should be bad usage")
                continue
            }
        }
    }
}
