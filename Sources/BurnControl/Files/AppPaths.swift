import BurnAccounts
import BurnCore
import BurnProfile
import Foundation

/// The home is passed in so tests can use a scratch folder; `codexHome` follows CODEX_HOME first.
public struct AppPaths: Sendable {
    static let applicationLockName = "native-app.lock", claudeSwitchJournalName = "claude-switch-journal.json"
    public let home: URL
    /// Burn/accounts, or why it can't be used (AccountFolder).
    public let accountFolder: AccountFolder

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        accountFolder = home == FileManager.default.homeDirectoryForCurrentUser ? .current : .resolve(home: home)
    }

    /// The service refuses to start on a refused folder (ServiceAccountFolder), so only the `paths` answer can show
    /// this fallback.
    public var support: URL { accountFolder.url ?? AccountFolder.folder(home: home) }

    public var configuration: URL { support.appending(path: "config.json") }
    var applicationLock: URL { support.appending(path: Self.applicationLockName) }
    var nativeClaudeCache: URL { support.appending(path: "native-claude-cache.json") }
    var claudeCredentials: URL {
        support.appending(path: "credentials/claude", directoryHint: .isDirectory)
    }
    /// Saved Codex logins, one 0600 file per account (CodexCredentialVault).
    var codexCredentials: URL {
        support.appending(path: "credentials/codex", directoryHint: .isDirectory)
    }
    var claudeSwitchLock: URL { support.appending(path: "claude-switch.lock") }
    /// One 0700 scratch config folder per sign-in, Claude's or Codex's (ClaudeSignInScratch). Any left at
    /// service start are discarded.
    var signInScratch: URL { support.appending(path: "claude-sign-in", directoryHint: .isDirectory) }
    /// There while a Claude switch is unfinished (`ClaudeUnfinishedSwitch`). The name is an older build's.
    var claudeSwitchJournal: URL { support.appending(path: Self.claudeSwitchJournalName) }
    /// Every Claude swap on this machine: time, from, to, why, and the outcome.
    var claudeSwitchLog: URL { support.appending(path: "claude-switch-log.jsonl") }
    /// The hard limit errors the `StopFailure` hook reported (`burn-claude note-limit`), until they expire or the account is removed.
    var claudeBlockNotes: URL { support.appending(path: "claude-block-notes.jsonl") }
    /// Claude Code's config folder. Its `.credentials.json` is what running sessions watch.
    var claudeConfig: URL { home.appending(path: ".claude", directoryHint: .isDirectory) }
    var nativeCodexCache: URL { support.appending(path: "native-codex-cache.json") }
    /// One 0700 scratch CODEX_HOME per standby check, with the account beside its login. A crash
    /// can leave one holding the only working login; the service recovers them at start.
    var codexCheckHomes: URL { support.appending(path: "codex-checks", directoryHint: .isDirectory) }
    var claudeState: URL { home.appending(path: ".claude.json") }
    public var codexHome: URL { Self.codexHome(in: home, environment: ProcessInfo.processInfo.environment) }
    static func codexHome(in home: URL, environment: [String: String]) -> URL {
        guard let set = environment["CODEX_HOME"], !set.isEmpty else {
            return home.appending(path: ".codex", directoryHint: .isDirectory)
        }
        return URL(fileURLWithPath: set)
    }
    /// Where each tool logs its work. Codex moves a session's log into its archive when the session is archived.
    var logs: [Tool: [URL]] {
        [.claude: [claudeConfig.appending(path: "projects")],
         .codex: ["sessions", "archived_sessions"].map { codexHome.appending(path: $0) }]
    }
}
