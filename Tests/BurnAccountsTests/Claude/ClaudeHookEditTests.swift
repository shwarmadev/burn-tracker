// `burn hook install|remove`: only Burn's exact entry changes, in a scratch HOME.
import Foundation
import Testing
@testable import BurnAccounts

@Suite struct ClaudeHookEditTests {
    final class Scratch {
        let home: URL
        let helper: URL
        var settings: URL { ClaudeHookInstallation.settingsFile(home: home) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        init() throws {
            home = FileManager.default.temporaryDirectory.appending(path: "hook-\(UUID().uuidString)", directoryHint: .isDirectory)
            helper = home.appending(path: "Applications/Burn.app/Contents/MacOS/burn-claude")
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        var command: String { ClaudeHookInstallation.command(helper: helper.path) }

        func write(_ text: String, mode: Int = 0o644) throws {
            try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: settings)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: settings.path)
        }

        func text() throws -> String { try String(contentsOf: settings, encoding: .utf8) }

        @discardableResult
        func run(_ edit: ClaudeHookEdit, now: Date? = nil) throws -> ClaudeHookEditResult {
            try ClaudeHookInstallation.edit(edit, helper: helper.path, settings: settings, now: now ?? self.now)
        }

        func backups(in folder: URL? = nil) throws -> [URL] {
            let folder = folder ?? settings.deletingLastPathComponent()
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains(".burn-backup-") }
        }

        func mode(_ url: URL) throws -> Int {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int
        }
    }

    /// Settings as Claude Code writes them, with keys in an order a sorted writer would change.
    static let busy = """
    {
      "zeta": 1.50,
      "model": "fable",
      "permissions": {
        "allow": [
          "Bash(ls:*)"
        ],
        "deny": []
      },
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              {
                "type": "command",
                "command": "echo \\u0041 \\/ caf\u{e9}"
              }
            ]
          }
        ]
      },
      "alpha": true
    }
    """

    @Test func installIntoNoFileCreatesAPrivateOne() throws {
        let scratch = try Scratch()
        #expect(try scratch.run(.install) == .changed(backup: nil))
        #expect(ClaudeHookInstallation.status(settings: try Data(contentsOf: scratch.settings)) == .installed)
        #expect(try scratch.mode(scratch.settings) == 0o600)
        #expect(try scratch.backups().isEmpty)
    }

    @Test func installKeepsEveryOtherKeyOrderAndText() throws {
        let scratch = try Scratch()
        try scratch.write(Self.busy + "\n")
        guard case .changed(let backup?) = try scratch.run(.install) else { Issue.record("no backup"); return }
        let text = try scratch.text()
        // Untouched values keep their exact text, escapes and number form included.
        #expect(text.contains(#""zeta": 1.50"#))
        #expect(text.contains(#""command": "echo \u0041 \/ café""#))
        let order = ["\"zeta\"", "\"model\"", "\"permissions\"", "\"hooks\"", "\"alpha\""].map { text.range(of: $0)!.lowerBound }
        #expect(order == order.sorted())
        #expect(text.range(of: "\"PreToolUse\"")!.lowerBound < text.range(of: "\"StopFailure\"")!.lowerBound)
        #expect(text.hasSuffix("}\n"))
        #expect(ClaudeHookInstallation.status(settings: Data(text.utf8)) == .installed)
        // The backup is the file as it was, private.
        #expect(try String(contentsOf: backup, encoding: .utf8) == Self.busy + "\n")
        #expect(try scratch.mode(backup) == 0o600)
        // The file keeps its own mode.
        #expect(try scratch.mode(scratch.settings) == 0o644)
    }

    @Test func installThenRemoveGivesBackTheSameFile() throws {
        let scratch = try Scratch()
        try scratch.write(Self.busy)
        try scratch.run(.install)
        try scratch.run(.remove, now: scratch.now.addingTimeInterval(1))
        #expect(try scratch.text() == Self.busy)
        #expect(try scratch.backups().count == 2)
    }

    @Test func twiceIsANoOp() throws {
        let scratch = try Scratch()
        try scratch.write("{}")
        try scratch.run(.install)
        let after = try scratch.text()
        #expect(try scratch.run(.install, now: scratch.now.addingTimeInterval(1)) == .already)
        #expect(try scratch.text() == after)
        try scratch.run(.remove, now: scratch.now.addingTimeInterval(2))
        #expect(try scratch.text() == "{}")
        #expect(try scratch.run(.remove, now: scratch.now.addingTimeInterval(3)) == .already)
        // A no-op writes no backup.
        #expect(try scratch.backups().count == 2)
    }

    @Test func removeTakesOnlyBurnsExactEntry() throws {
        let scratch = try Scratch()
        // Another rate_limit hook in the same entry, and a near miss with another helper path.
        let other = "'/opt/other/burn-claude' note-limit"
        try scratch.write("""
        {
          "hooks": {
            "StopFailure": [
              {
                "matcher": "rate_limit",
                "hooks": [
                  {
                    "type": "command",
                    "command": "notify-me"
                  }
                ]
              },
              {
                "matcher": "other",
                "hooks": [
                  {
                    "type": "command",
                    "command": "\(other)"
                  }
                ]
              }
            ]
          }
        }
        """)
        let before = try scratch.text()
        try scratch.run(.install)
        let installed = try scratch.text()
        // Joined the existing rate_limit entry, after the other hook.
        #expect(installed.range(of: "notify-me")!.lowerBound < installed.range(of: scratch.command)!.lowerBound)
        #expect(installed.components(separatedBy: "\"rate_limit\"").count == 2)
        try scratch.run(.remove, now: scratch.now.addingTimeInterval(1))
        #expect(try scratch.text() == before)
    }

    /// A rate_limit group someone gave another key keeps that key and an empty hooks list when
    /// Burn's hook comes out; only a group exactly as Burn adds it is dropped.
    @Test func removeKeepsAGroupWithOtherKeys() throws {
        let scratch = try Scratch()
        try scratch.write("""
        {
          "hooks": {
            "StopFailure": [
              {
                "matcher": "rate_limit",
                "note": "mine",
                "hooks": [
                  {
                    "type": "command",
                    "command": "\(scratch.command)"
                  }
                ]
              }
            ]
          }
        }

        """)
        #expect(try scratch.run(.remove) != .already)
        #expect(try scratch.text() == """
        {
          "hooks": {
            "StopFailure": [
              {
                "matcher": "rate_limit",
                "note": "mine",
                "hooks": []
              }
            ]
          }
        }

        """)
    }

    @Test func refusesInvalidJSONAndWritesNothing() throws {
        let scratch = try Scratch()
        for bad in ["{", "", "[1]", "{\"a\":1,}", "// note\n{}", "{\"hooks\": []}", "{\"hooks\": {\"StopFailure\": {}}}"] {
            try scratch.write(bad)
            #expect(throws: ClaudeHookEditError.settingsUnreadable, "\(bad)") { try scratch.run(.install) }
            #expect(throws: ClaudeHookEditError.settingsUnreadable, "\(bad)") { try scratch.run(.remove) }
            #expect(try scratch.text() == bad)
        }
        #expect(try scratch.backups().isEmpty)
    }

    @Test func followsASymlinkAndKeepsTheLink() throws {
        let scratch = try Scratch()
        let real = scratch.home.appending(path: "dotfiles/claude-settings.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"model\": \"fable\"}".utf8).write(to: real)
        try FileManager.default.createDirectory(at: scratch.settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: scratch.settings, withDestinationURL: real)

        try scratch.run(.install)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: scratch.settings.path) == real.path)
        #expect(ClaudeHookInstallation.status(settings: try Data(contentsOf: real)) == .installed)
        // The backup sits beside the real file.
        #expect(try scratch.backups(in: real.deletingLastPathComponent()).count == 1)
    }

    @Test func refusesAHelperTheCheckWouldNotAccept() throws {
        let scratch = try Scratch()
        try scratch.write("{}")
        #expect(throws: ClaudeHookEditError.badHelper) {
            try ClaudeHookInstallation.edit(.install, helper: scratch.home.appending(path: "missing/burn-claude").path, settings: scratch.settings)
        }
        #expect(throws: ClaudeHookEditError.badHelper) {
            try ClaudeHookInstallation.edit(.install, helper: "relative/burn-claude", settings: scratch.settings)
        }
        #expect(try scratch.text() == "{}")
    }

    @Test func anUnreadableFileIsNeverReplaced() throws {
        let scratch = try Scratch()
        try scratch.write("{\"model\": \"fable\"}", mode: 0o000)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scratch.settings.path) }
        for edit in [ClaudeHookEdit.install, .remove] {
            #expect { try scratch.run(edit) } throws: {
                if case ClaudeHookEditError.readFailed = $0 { true } else { false }
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scratch.settings.path)
        #expect(try scratch.text() == "{\"model\": \"fable\"}")
        #expect(try scratch.backups().isEmpty)
    }

    @Test func aSaveDuringTheEditStartsAgainAndKeepsIt() throws {
        let scratch = try Scratch()
        try scratch.write("{\n  \"model\": \"fable\"\n}")
        var attempts = 0
        let result = try ClaudeHookInstallation.edit(.install, helper: scratch.helper.path, settings: scratch.settings, now: scratch.now) {
            attempts += 1
            // Another program saves the file between the backup and the rename, once.
            if attempts == 1 { try? Data("{\n  \"model\": \"fable\",\n  \"theme\": \"dark\"\n}".utf8).write(to: scratch.settings) }
        }
        #expect(attempts == 2)
        guard case .changed(let backup?) = result else { Issue.record("\(result)"); return }
        let text = try scratch.text()
        #expect(text.contains("\"theme\": \"dark\""), "the other program's edit is kept")
        #expect(ClaudeHookInstallation.status(settings: Data(text.utf8)) == .installed)
        #expect(try String(contentsOf: backup, encoding: .utf8).contains("theme"))
        // The first attempt's backup and temp file are gone.
        #expect(try scratch.backups().count == 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.settings.deletingLastPathComponent().path).filter { $0.hasPrefix(".settings.json.burn-") }
        #expect(leftovers.isEmpty)
    }

    @Test func aFailedEditLeavesNothingBeside() throws {
        let scratch = try Scratch()
        try scratch.write("{}")
        #expect(throws: ClaudeHookEditError.self) {
            try ClaudeHookInstallation.edit(.install, helper: scratch.helper.path, settings: scratch.settings, now: scratch.now) {
                try? FileManager.default.removeItem(at: scratch.settings)
                try? FileManager.default.createDirectory(at: scratch.settings, withIntermediateDirectories: false)
            }
        }
        let folder = scratch.settings.deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["settings.json"])
    }

    @Test func aFileThatKeepsChangingIsRefused() throws {
        let scratch = try Scratch()
        try scratch.write("{}")
        var count = 0
        #expect(throws: ClaudeHookEditError.settingsBusy) {
            try ClaudeHookInstallation.edit(.install, helper: scratch.helper.path, settings: scratch.settings, now: scratch.now) {
                count += 1
                try? Data("{\"n\": \(count)}".utf8).write(to: scratch.settings)
            }
        }
        #expect(count == 3)
        #expect(try scratch.text() == "{\"n\": 3}")
        #expect(try scratch.backups().isEmpty)
    }

    @Test func aChangedCopyOfTheHookIsLeftAlone() throws {
        let scratch = try Scratch()
        for extra in [#""timeout": 30"#, #""if": "Bash(*)""#] {
            let custom = """
            {
              "hooks": {
                "StopFailure": [
                  {
                    "matcher": "rate_limit",
                    "hooks": [
                      {
                        "type": "command",
                        "command": "\(scratch.command)",
                        \(extra)
                      }
                    ]
                  }
                ]
              }
            }
            """
            try scratch.write(custom)
            #expect(try scratch.run(.install) == .customised, "\(extra)")
            #expect(try scratch.run(.remove) == .customised, "\(extra)")
            #expect(try scratch.text() == custom)
        }
        // Under another matcher it is someone's too.
        let other = "{\"hooks\": {\"StopFailure\": [{\"matcher\": \"other\", \"hooks\": [{\"type\": \"command\", \"command\": \"\(scratch.command.replacingOccurrences(of: "\"", with: "\\\""))\"}]}]}}"
        try scratch.write(other)
        #expect(try scratch.run(.install) == .customised)
        #expect(try scratch.text() == other)
        #expect(try scratch.backups().isEmpty)
    }

    @Test func removeTakesOursAndKeepsAChangedCopy() throws {
        let scratch = try Scratch()
        try scratch.write("{}")
        try scratch.run(.install)
        // Someone adds their own changed copy beside ours.
        var text = try scratch.text()
        let ours = "\"command\": \"\(scratch.command)\"\n"
        text = text.replacingOccurrences(of: "          }\n        ]", with: "          },\n          {\n            \"type\": \"command\",\n            \(ours.dropLast()),\n            \"timeout\": 5\n          }\n        ]")
        try scratch.write(text)
        #expect(try scratch.run(.install, now: scratch.now.addingTimeInterval(1)) == .already)
        guard case .changed = try scratch.run(.remove, now: scratch.now.addingTimeInterval(2)) else { Issue.record("not removed"); return }
        let after = try scratch.text()
        #expect(after.contains("\"timeout\": 5"))
        #expect(after.components(separatedBy: scratch.command).count == 2)
    }

    @Test func settingsFileIsClaudeCodesOwn() {
        let home = URL(filePath: "/tmp/scratch-home")
        #expect(ClaudeHookInstallation.settingsFile(home: home).path == "/tmp/scratch-home/.claude/settings.json")
    }
}
