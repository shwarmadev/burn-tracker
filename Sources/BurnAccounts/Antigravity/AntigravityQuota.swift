// Antigravity (Google) quota for the one account its CLI is signed in to, read with
// `antigravity usage --json`. Read-only by design: no switching, no vault, no token. The CLI
// handles its own Google login, so Burn never sees a credential.
import Darwin
import Foundation
import ProcessExit

/// One window of a group: % used (0-100, from the CLI's remaining fraction) and its reset.
public struct AntigravityWindow: Codable, Equatable, Sendable {
    public let utilization: Double
    /// Nil when the CLI gives none, which it does for a full bucket.
    public let resetsAt: Date?
}

/// One group of models sharing a weekly and a 5-hour limit. A window the CLI did not report is nil.
public struct AntigravityGroup: Codable, Equatable, Sendable {
    public let name: String
    public let fiveHour: AntigravityWindow?
    public let weekly: AntigravityWindow?
}

public enum AntigravityUsageError: Error, Equatable, Sendable {
    /// `status` other than SUCCESS, bad JSON, or no groups.
    case badOutput
    case exited(Int32)
    case timedOut
}

enum AntigravityUsageParser {
    /// Parses `antigravity usage --json`. Buckets with an unknown window are ignored, groups with
    /// neither known window are dropped, and anything else unexpected is `badOutput`.
    public static func parse(_ data: Data) throws(AntigravityUsageError) -> [AntigravityGroup] {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            root["status"] as? String == "SUCCESS",
            let command = root["command"] as? [String: Any],
            let payload = command["data"] as? [String: Any],
            let rawGroups = payload["groups"] as? [[String: Any]]
        else { throw .badOutput }
        let groups = rawGroups.compactMap { group -> AntigravityGroup? in
            guard let name = group["name"] as? String, !name.isEmpty else { return nil }
            var fiveHour: AntigravityWindow?
            var weekly: AntigravityWindow?
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let window = window(bucket) else { continue }
                switch bucket["window"] as? String {
                case "5h": fiveHour = window
                case "weekly": weekly = window
                default: continue
                }
            }
            guard fiveHour != nil || weekly != nil else { return nil }
            return AntigravityGroup(name: name, fiveHour: fiveHour, weekly: weekly)
        }
        guard !groups.isEmpty else { throw .badOutput }
        return groups
    }

    private static func window(_ bucket: [String: Any]) -> AntigravityWindow? {
        // JSON true/false bridge to NSNumber 1/0 too, so a boolean must be ruled out by its type.
        guard let number = bucket["remaining_fraction"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let remaining = number.doubleValue
        guard remaining.isFinite else { return nil }
        let used = (1 - min(max(remaining, 0), 1)) * 100
        let resetsAt = (bucket["reset_time"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
        return AntigravityWindow(utilization: used, resetsAt: resetsAt)
    }
}

/// Finds the Antigravity CLI with a few stat calls, never a folder walk, so it is cheap enough
/// to run on every poll. Only a file that passes `BinaryTrust` is run (`trusted`).
public enum AntigravityBinaryLocator {
    static let names = ["agy", "antigravity"]

    /// The only folders searched, in order. Not the service's PATH: that can name any folder.
    public static func trustedDirectories(home: URL) -> [URL] {
        [
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
            home.appending(path: ".local/bin"),
            home.appending(path: "bin"),
        ]
    }

    /// 1. config `antigravity_cli_path` (absolute); 2. `agy`, then `antigravity`, in each of `directories`. Returns the
    /// resolved path. Nil when none is trusted: then Burn shows no Antigravity section. A configured path that fails
    /// means none, never a fallback to another binary.
    public static func locate(configured: String?, directories: [URL], trust: BinaryTrust = BinaryTrust()) -> URL? {
        if let configured, !configured.isEmpty { return trusted(configured, trust: trust) }
        for dir in directories {
            for name in names {
                if let url = trusted(dir.appending(path: name).path, trust: trust) { return url }
            }
        }
        return nil
    }

    /// The real path of `path` when it passes `BinaryTrust`. The resolved path is what runs, so
    /// swapping a link later changes nothing.
    static func trusted(_ path: String, trust: BinaryTrust) -> URL? {
        guard case .success = trust.check(path), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }
}

public protocol AntigravityUsageReading: Sendable {
    func read() async throws -> [AntigravityGroup]
}

/// Runs `<binary> usage --json` with a stripped env and a short timeout, in its own process group.
public struct AntigravityCLIClient: AntigravityUsageReading {
    private let binary: URL
    private let timeout: Duration
    private let inheritedEnvironment: [String: String]

    public init(
        binary: URL,
        timeout: Duration = .seconds(20),
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.binary = binary
        self.timeout = timeout
        self.inheritedEnvironment = inheritedEnvironment
    }

    public func read() async throws -> [AntigravityGroup] {
        let output = Pipe()
        // Its own process group: a timeout stops whatever the CLI started too (GroupChild).
        let child = try GroupChild.spawn(
            executable: binary,
            arguments: ["usage", "--json"],
            environment: ChildEnvironment.make(for: binary, inherited: inheritedEnvironment, setting: [:]),
            stdout: output
        )
        let deadline = ContinuousClock.now + timeout
        let drain: PipeDrain
        do { drain = try PipeDrain(output, keep: 1 << 20) } catch {
            await child.finish()
            throw error
        }
        defer { drain.stop() }
        // The leader can exit while something it started still holds stdout: then the drain runs
        // out its deadline, and that is a timeout too.
        let exited = await child.exited(within: timeout)
        let data = exited ? try? drain.read(until: max(deadline, .now + .seconds(1))) : nil
        // Every outcome ends the whole group (TERM, KILL, then reap), so nothing it started lives on.
        let status = await child.finish()
        guard let data else { throw AntigravityUsageError.timedOut }
        guard status == 0 else { throw AntigravityUsageError.exited(status ?? -1) }
        return try AntigravityUsageParser.parse(data)
    }
}

/// Finds the CLI for the configured path (config `antigravity_cli_path`), or nil for none.
public typealias AntigravityUsageLocator = @Sendable (_ configuredPath: String?) -> (any AntigravityUsageReading)?

/// The Claude or Codex CLI the service runs: `claude_cli_path` or `codex_cli_path` when set, else the usual search. A set
/// path must pass `BinaryTrust`, else there is no binary, never a fallback to another one, and it runs as set, not
/// resolved: Claude Code updates itself by moving a link.
public enum ConfiguredBinary {
    public static func locate(_ cli: CLILocator, _ configuration: BurnConfiguration?, home: URL, environment: [String: String]) -> URL? {
        let configured = cli == .claude ? configuration?.claudeCLIPath : configuration?.codexCLIPath
        if let configured, !configured.isEmpty { return try? BinaryTrust().check(configured).get() }
        return cli.locate(home: home, environment: environment)
    }
}
