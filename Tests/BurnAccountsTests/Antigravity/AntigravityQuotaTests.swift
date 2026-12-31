import Foundation
import Testing
@testable import BurnAccounts

/// Antigravity is read-only: parse `antigravity usage --json`, find the CLI, run it. Never runs
/// the real CLI: every binary here is a fake script.
@Suite("Antigravity quota")
struct AntigravityQuotaTests {
    /// Captured live (trimmed, no account details). The second group's buckets are full, so they
    /// carry no reset_time.
    static let captured = #"""
    {"status":"SUCCESS","response":"<tab text>","usage":{"input_tokens":0,"output_tokens":0},
     "command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.",
      "groups":[
       {"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
        "buckets":[
         {"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"x","window":"weekly","remaining_fraction":0.8365607261657715,"reset_time":"2026-12-20T11:17:42Z"},
         {"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"x","window":"5h","remaining_fraction":0.9981393218040466,"reset_time":"2026-12-17T15:31:42Z"}]},
       {"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
        "buckets":[
         {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},
         {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}
    """#

    // MARK: parser

    @Test("parses the captured output into used % and resets")
    func parsesCaptured() throws {
        let groups = try AntigravityUsageParser.parse(Data(Self.captured.utf8))
        #expect(groups.map(\.name) == ["Gemini Models", "Claude and GPT models"])
        let gemini = groups[0]
        #expect(abs((gemini.weekly?.utilization ?? -1) - 16.34392738342285) < 1e-9)
        #expect(abs((gemini.fiveHour?.utilization ?? -1) - 0.18606781959533691) < 1e-9)
        #expect(gemini.weekly?.resetsAt == Date(timeIntervalSince1970: 1_797_765_462))
        #expect(gemini.fiveHour?.resetsAt == Date(timeIntervalSince1970: 1_797_521_502))
        // Full buckets: no reset_time, 0% used.
        #expect(groups[1].weekly == AntigravityWindow(utilization: 0, resetsAt: nil))
        #expect(groups[1].fiveHour == AntigravityWindow(utilization: 0, resetsAt: nil))
    }

    @Test("ignores an unknown window and drops a group with no known window")
    func unknownWindow() throws {
        let json = #"""
        {"status":"SUCCESS","command":{"data":{"groups":[
          {"name":"A","buckets":[{"window":"monthly","remaining_fraction":0.5},{"window":"weekly","remaining_fraction":0.25}]},
          {"name":"B","buckets":[{"window":"daily","remaining_fraction":0.5}]},
          {"name":"C","buckets":[{"window":"5h","remaining_fraction":"lots"}]},
          {"buckets":[{"window":"5h","remaining_fraction":0.5}]}]}}}
        """#
        let groups = try AntigravityUsageParser.parse(Data(json.utf8))
        #expect(groups == [AntigravityGroup(name: "A", fiveHour: nil, weekly: AntigravityWindow(utilization: 75, resetsAt: nil))])
    }

    @Test("clamps a remaining fraction outside 0...1")
    func clamps() throws {
        let json = #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"A","buckets":[{"window":"5h","remaining_fraction":1.5},{"window":"weekly","remaining_fraction":-0.2}]}]}}}"#
        let group = try #require(try AntigravityUsageParser.parse(Data(json.utf8)).first)
        #expect(group.fiveHour?.utilization == 0)
        #expect(group.weekly?.utilization == 100)
    }

    @Test("a boolean remaining_fraction is no window, though JSON false bridges to 0")
    func booleanFraction() throws {
        let json = #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"A","buckets":[{"window":"5h","remaining_fraction":false},{"window":"weekly","remaining_fraction":true}]},{"name":"B","buckets":[{"window":"5h","remaining_fraction":0}]}]}}}"#
        let groups = try AntigravityUsageParser.parse(Data(json.utf8))
        // A is dropped (no valid window); B's numeric 0 is still 100% used.
        #expect(groups == [AntigravityGroup(name: "B", fiveHour: AntigravityWindow(utilization: 100, resetsAt: nil), weekly: nil)])
    }

    @Test("an error status, garbage or no groups is no reading", arguments: [
        #"{"status":"ERROR","command":{"data":{"groups":[{"name":"A","buckets":[{"window":"5h","remaining_fraction":1}]}]}}}"#,
        #"{"command":{"data":{"groups":[{"name":"A","buckets":[{"window":"5h","remaining_fraction":1}]}]}}}"#,
        #"{"status":"SUCCESS","command":{"data":{"groups":[]}}}"#,
        #"{"status":"SUCCESS"}"#,
        "not json at all",
        "",
        "[]",
    ])
    func badOutput(text: String) {
        #expect(throws: AntigravityUsageError.badOutput) { try AntigravityUsageParser.parse(Data(text.utf8)) }
    }

    // MARK: locator

    @Test("a configured absolute path wins; a missing or relative one means none")
    func locatorConfigured() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configured = try fakeBinary(dir.appending(path: "custom/antigravity"), script: "exit 0")
        let trusted = try fakeBinary(dir.appending(path: "bin/agy"), script: "exit 0")
        let dirs = [trusted.deletingLastPathComponent()]
        #expect(AntigravityBinaryLocator.locate(configured: configured.path, directories: dirs) == real(configured))
        #expect(AntigravityBinaryLocator.locate(configured: dir.appending(path: "nope").path, directories: dirs) == nil)
        #expect(AntigravityBinaryLocator.locate(configured: "custom/antigravity", directories: dirs) == nil)
        // Empty is unset: the trusted folders are searched.
        #expect(AntigravityBinaryLocator.locate(configured: "", directories: dirs) == real(trusted))
    }

    @Test("the trusted folders in order, agy before antigravity; the service's PATH is never read")
    func locatorDirectories() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try fakeBinary(dir.appending(path: "a/antigravity"), script: "exit 0")
        let agy = try fakeBinary(dir.appending(path: "b/agy"), script: "exit 0")
        _ = try fakeBinary(dir.appending(path: "b/antigravity"), script: "exit 0")
        let dirs = ["missing", "a", "b"].map { dir.appending(path: $0) }
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: dirs) == real(first))
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: Array(dirs.dropFirst(2))) == real(agy))
        let home = URL(fileURLWithPath: "/h")
        #expect(AntigravityBinaryLocator.trustedDirectories(home: home).map(\.path) == [
            "/opt/homebrew/bin", "/usr/local/bin", "/h/.local/bin", "/h/bin",
        ])
    }

    @Test("a root-owned binary in a root-owned folder is trusted")
    func locatorRootOwned() {
        #expect(AntigravityBinaryLocator.locate(configured: "/bin/sh", directories: []) == URL(fileURLWithPath: "/bin/sh"))
    }

    @Test("rejects a folder, a fifo, a non-executable file and a dangling link; follows a good link")
    func locatorNonRegular() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let folder = dir.appending(path: "f/agy")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(AntigravityBinaryLocator.locate(configured: folder.path, directories: []) == nil)
        let fifo = dir.appending(path: "fifo")
        #expect(mkfifo(fifo.path, 0o700) == 0)
        #expect(AntigravityBinaryLocator.locate(configured: fifo.path, directories: []) == nil)
        let plain = dir.appending(path: "plain")
        try Data("#!/bin/sh\n".utf8).write(to: plain)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
        #expect(AntigravityBinaryLocator.locate(configured: plain.path, directories: []) == nil)
        let dangling = dir.appending(path: "dangling")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: dir.appending(path: "gone").path)
        #expect(AntigravityBinaryLocator.locate(configured: dangling.path, directories: []) == nil)
        // A link to a trusted file resolves: the real path is what runs.
        let target = try fakeBinary(dir.appending(path: "cellar/antigravity"), script: "exit 0")
        let link = dir.appending(path: "bin/agy")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: [link.deletingLastPathComponent()]) == real(target))
        // A link into a world-writable folder is rejected, whatever the link's own folder.
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: target.deletingLastPathComponent().path)
        #expect(AntigravityBinaryLocator.locate(configured: link.path, directories: []) == nil)
        // The trust rule (BinaryTrustTests) holds for a searched folder too.
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: target.deletingLastPathComponent().path)
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: [target.deletingLastPathComponent()]) == nil)
    }

    @Test("an agy executable only by others cannot shadow an accessible binary")
    func locatorAccess() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocked = try fakeBinary(dir.appending(path: "agy"), script: "exit 0")
        try FileManager.default.setAttributes([.posixPermissions: 0o601], ofItemAtPath: blocked.path)
        let fallback = try fakeBinary(dir.appending(path: "antigravity"), script: "exit 0")
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: [dir]) == real(fallback))
    }

    @Test("none found is nil, not an error")
    func locatorNone() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AntigravityBinaryLocator.locate(configured: nil, directories: [dir, dir.appending(path: "missing")]) == nil)
    }

    // MARK: CLI client (fake script)

    @Test("runs `usage --json` with a stripped env and parses stdout")
    func clientReads() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appending(path: "out.json")
        try Data(Self.captured.utf8).write(to: output)
        let argsFile = dir.appending(path: "args")
        let binary = try fakeBinary(dir.appending(path: "antigravity"), script: """
        echo "$@ ${GOOGLE_API_KEY:-unset} ${HOME:-nohome}" > '\(argsFile.path)'
        cat '\(output.path)'
        """)
        let client = AntigravityCLIClient(binary: binary, inheritedEnvironment: ["GOOGLE_API_KEY": "sk-fake", "HOME": "/fake-home", "PATH": "/usr/bin:/bin"])
        let groups = try await client.read()
        #expect(groups.count == 2)
        #expect(try String(contentsOf: argsFile, encoding: .utf8) == "usage --json unset /fake-home\n")
    }

    @Test("a non-zero exit is no reading")
    func clientExit() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appending(path: "out.json")
        try Data(Self.captured.utf8).write(to: output)
        let binary = try fakeBinary(dir.appending(path: "antigravity"), script: "cat '\(output.path)'; exit 3")
        await #expect(throws: AntigravityUsageError.exited(3)) { try await AntigravityCLIClient(binary: binary).read() }
    }

    @Test("a timeout stops the CLI's whole process group, a child that ignores SIGTERM included")
    func clientTimeoutKillsGroup() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appending(path: "child.pid")
        // The wrapper starts a TERM-ignoring child (which gives up alone after 5 minutes, so a
        // failed test leaves nothing for long), waits for its pid, then hangs.
        let binary = try fakeBinary(dir.appending(path: "antigravity"), script: """
        /bin/sh -c 'trap "" TERM; echo $$ > "$1.tmp"; mv "$1.tmp" "$1"; i=0; while [ $i -lt 300 ]; do sleep 1; i=$((i+1)); done' sh '\(pidFile.path)' &
        while [ ! -s '\(pidFile.path)' ]; do sleep 0.05; done
        exec sleep 300
        """)
        let started = ContinuousClock.now
        await #expect(throws: AntigravityUsageError.timedOut) {
            try await AntigravityCLIClient(binary: binary, timeout: .seconds(2)).read()
        }
        #expect(ContinuousClock.now - started < promptly)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let child = try #require(pid_t(text))
        // Reparented to launchd once its parent died, so it is gone once launchd reaps it.
        let deadline = ContinuousClock.now + promptly
        while kill(child, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(child, 0) != 0 && errno == ESRCH, "child \(child) outlived the timeout")
    }

    @Test("a wrapper that exits at once while its TERM-ignoring child holds stdout times out, and the child is ended")
    func clientDrainTimeoutKillsGroup() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appending(path: "child.pid")
        // The child keeps the wrapper's stdout open and ignores TERM (and gives up alone after
        // 5 minutes, so a failed test leaves nothing for long). The wrapper exits 0 at once.
        let binary = try fakeBinary(dir.appending(path: "antigravity"), script: """
        /bin/sh -c 'trap "" TERM; echo $$ > "$1.tmp"; mv "$1.tmp" "$1"; i=0; while [ $i -lt 300 ]; do sleep 1; i=$((i+1)); done' sh '\(pidFile.path)' &
        while [ ! -s '\(pidFile.path)' ]; do sleep 0.05; done
        exit 0
        """)
        let started = ContinuousClock.now
        await #expect(throws: AntigravityUsageError.timedOut) {
            try await AntigravityCLIClient(binary: binary, timeout: .seconds(2)).read()
        }
        // Drain deadline, then 1 s of TERM grace, then KILL and reap: about 3.2 s alone.
        #expect(ContinuousClock.now - started < promptly)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let child = try #require(pid_t(text))
        // KILLed before read() returned; launchd reaps it moments later.
        let deadline = ContinuousClock.now + promptly
        while kill(child, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(child, 0) != 0 && errno == ESRCH, "child \(child) outlived the call")
    }

    @Test("config reads antigravity_cli_path, empty as unset")
    func configuration() throws {
        #expect(try BurnConfiguration.decode(Data(#"{"antigravity_cli_path":"/opt/x/antigravity"}"#.utf8)).antigravityCLIPath == "/opt/x/antigravity")
        #expect(try BurnConfiguration.decode(Data(#"{"antigravity_cli_path":""}"#.utf8)).antigravityCLIPath == nil)
        #expect(try BurnConfiguration.decode(Data("{}".utf8)).antigravityCLIPath == nil)
        #expect(try BurnConfiguration.decode(Data(#"{"antigravity_cli_path":null}"#.utf8)).antigravityCLIPath == nil)
    }

    @Test("a malformed antigravity_cli_path is ignored, never a failed config", arguments: [
        #"false"#, #"true"#, #"7"#, #"["/bin/agy"]"#, #"{"path":"/bin/agy"}"#,
    ])
    func configurationLenient(value: String) throws {
        let configuration = try BurnConfiguration.decode(Data(#"{"usage_only":false,"antigravity_cli_path":\#(value)}"#.utf8))
        #expect(configuration.antigravityCLIPath == nil)
        #expect(configuration.usageOnly == false)
    }

    // MARK: helpers

    /// The path the locator returns: symlinks resolved (/var is /private/var).
    private func real(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    private func fakeBinary(_ url: URL, script: String) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
