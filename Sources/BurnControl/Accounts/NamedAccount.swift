import BurnAccounts

/// The enrolled account a person or agent named: by email, or by ID when two share an email.
enum NamedAccount {
    static func claude(_ account: String?, in profiles: [ClaudeProfile]) throws(CommandRefusal) -> ClaudeProfile {
        guard let account, !account.isEmpty else { throw CommandRefusal(.noSuchAccount("Name the Claude account by email or account UUID.")) }
        let matches = profiles.filter {
            $0.email.caseInsensitiveCompare(account) == .orderedSame || $0.accountUUID.caseInsensitiveCompare(account) == .orderedSame
        }
        guard let first = matches.first else { throw CommandRefusal(.noSuchAccount("No enrolled Claude account matches \(account).")) }
        guard matches.count == 1 else { throw CommandRefusal(.noSuchAccount("More than one Claude account matches \(account). Use its account UUID.")) }
        return first
    }

    static func codex(_ account: String?, in profiles: [CodexProfile]) throws(CommandRefusal) -> CodexProfile {
        guard let account, !account.isEmpty else { throw CommandRefusal(.noSuchAccount("Name the Codex account by email or account ID.")) }
        let byID = profiles.filter { $0.accountID == account }
        let matches = byID.isEmpty ? profiles.filter { $0.email.caseInsensitiveCompare(account) == .orderedSame } : byID
        guard let first = matches.first else { throw CommandRefusal(.noSuchAccount("No enrolled Codex account matches \(account).")) }
        // Two workspaces can share one email; the account ID tells them apart.
        guard matches.count == 1 else { throw CommandRefusal(.noSuchAccount("More than one Codex account uses \(account). Use its account ID.")) }
        return first
    }
}
