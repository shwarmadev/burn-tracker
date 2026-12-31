// How single settings values are read from config.json and written back.
import Foundation
import Testing
@testable import BurnAccounts

struct SettingsValueTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "settings-value-\(UUID().uuidString)", directoryHint: .isDirectory)
    var file: URL { directory.appending(path: "config.json") }

    /// Only a literal `true` allows paid usage; missing is off.
    @Test(arguments: [("", false), (#", "paid_usage_allowed": true"#, true), (#", "paid_usage_allowed": false"#, false),
                      (#", "paid_usage_allowed": null"#, false), (#", "paid_usage_allowed": "true""#, false), (#", "paid_usage_allowed": 1"#, false)])
    func paidPermissionIsOnlyTrue(extra: String, allowed: Bool) throws {
        let json = #"{"claude_paid_fallback_account_uuid": "AAAAAAAA-0000-0000-0000-000000000001""# + extra + "}"
        let decoded = try BurnConfiguration.decode(Data(json.utf8))
        #expect(decoded.paidUsageAllowed == allowed)
        // The paying account is read either way.
        #expect(decoded.claudePaidFallbackAccountUUID == "AAAAAAAA-0000-0000-0000-000000000001")
    }

    /// `claude_cli_path` is the Claude CLI the service runs, by the antigravity rule.
    @Test func claudeCLIPathIsUsed() throws {
        let set = try BurnConfiguration.decode(Data(#"{"claude_cli_path": "/bin/sh"}"#.utf8))
        #expect(set.claudeCLIPath == "/bin/sh")
        #expect(ConfiguredBinary.locate(.claude, set, home: directory, environment: [:])?.path == "/bin/sh")
        // Not absolute, or not trusted: no binary, never a fallback.
        for bad in [#"{"claude_cli_path": "sh"}"#, #"{"claude_cli_path": "/no/such/claude"}"#] {
            let configuration = try BurnConfiguration.decode(Data(bad.utf8))
            #expect(ConfiguredBinary.locate(.claude, configuration, home: directory, environment: ["PATH": "/bin"]) == nil)
        }
        // A wrong type is ignored, never a failed config.
        #expect(try BurnConfiguration.decode(Data(#"{"claude_cli_path": 1}"#.utf8)).claudeCLIPath == nil)
    }

    /// `codex_cli_path` is the Codex CLI the service runs, by the antigravity rule.
    @Test func codexCLIPathIsUsed() throws {
        let set = try BurnConfiguration.decode(Data(#"{"codex_cli_path": "/bin/sh"}"#.utf8))
        #expect(set.codexCLIPath == "/bin/sh")
        #expect(ConfiguredBinary.locate(.codex, set, home: directory, environment: [:])?.path == "/bin/sh")
        for bad in [#"{"codex_cli_path": "sh"}"#, #"{"codex_cli_path": "/no/such/codex"}"#] {
            let configuration = try BurnConfiguration.decode(Data(bad.utf8))
            #expect(ConfiguredBinary.locate(.codex, configuration, home: directory, environment: ["PATH": "/bin"]) == nil)
        }
    }

    /// The service's own writes (the active account, enrolling one after a switch) keep a
    /// symlinked config.json a symlink, write its target 0600 and keep every other key.
    @Test func serviceWritesKeepTheSymlink() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appending(path: "real.json")
        try Data(#"{"private": 1.5, "usage_only": false}"#.utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let store = ConfigurationStore(path: file)

        try store.update(.init(activeCodexAccountID: "acct-1"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
        #expect(try store.load().activeCodexAccountID == "acct-1")
        #expect(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o600)

        try store.update(.init(enrollClaudeProfile: ClaudeProfile(accountUUID: "AAAAAAAA-0000-0000-0000-000000000001", email: "a@example.com")))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
        #expect(try store.load().claudeProfiles.map(\.email) == ["a@example.com"])
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any]
        #expect(document?["private"] as? Double == 1.5)
    }
}
