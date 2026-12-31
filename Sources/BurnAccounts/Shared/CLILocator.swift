import Foundation

/// Finds the Claude or Codex CLI. Only a path that passes `BinaryTrust` counts; an unsafe one is skipped.
public enum CLILocator: String, Sendable {
    case claude, codex

    public func locate(home: URL, environment: [String: String], trust: BinaryTrust = BinaryTrust()) -> URL? {
        search(home: home, environment: environment, trust: trust).found
    }

    public func search(home: URL, environment: [String: String], trust: BinaryTrust = BinaryTrust()) -> (found: URL?, refused: [BinaryTrust.Refusal]) {
        let onPath = BinaryTrust.inPath(environment, rawValue)
        let named = environment["\(rawValue.uppercased())_BIN"].map { $0.isEmpty ? [] : [$0] } ?? []
        let own = switch self {
        case .claude: onPath + [home.appending(path: ".local/bin/claude").path]
        // The copy Conductor installs comes before PATH's.
        case .codex: [home.appending(path: "Library/Application Support/com.conductor.app/bin/codex").path] + onPath
        }
        return trust.first(named + own + ["/opt/homebrew/bin/\(rawValue)", "/usr/local/bin/\(rawValue)"])
    }
}
