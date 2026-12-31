// `burn remove claude|codex <account>`: forgets one account. Removes its config entry and
// moves Burn's saved copy of its login into the vault's private `set-aside/` folder; it never deletes
// a saved login (deleting it is the person's call) and never touches the live login.
//
// The order matters to a crash. Limit notes go first, so none counts against the account if its login is added back. Then
// a marker, the config entry and the saved copy: an entry without its saved copy would be an account Burn still switches to
// with nothing to switch to; a copy without an entry is inert (nothing reads it). The marker goes last. `repair()` at start
// finishes a removal the marker shows was cut short; if the entry is still there, nothing was changed and only the marker goes.
import BurnAccounts
import BurnCore
import Foundation

struct ControlAccountRemoval: Sendable {
    let configurationStore: ConfigurationStore
    let claudeVault: FileClaudeCredentialVault
    let codexVault: CodexCredentialVault
    /// The cross-process switch lock; the removal holds it throughout.
    let lockPath: URL
    let marker: URL
    /// The live Codex home: a Codex removal first records whose login is live, as the poll does.
    let codexHome: URL
    /// The reset journal: a removal is refused while a credit request for the account
    /// may still land.
    let resetJournal: URL
    let blockNotes: ClaudeBlockNotesFile

    struct Marker: Codable, Equatable {
        let provider: AccountProvider
        let id: String
    }

    enum Outcome: Equatable {
        /// Removed from Burn; it had no saved file.
        case removed
        /// Removed from Burn, but its saved file was left in place: another enrolled account's ID
        /// differs only by case, so the file is that account's too.
        case removedKeptFile
        /// Removed from Burn; its saved file was moved to this path (the vault's `set-aside/` folder).
        case removedSetAside(String)
        case noSuchAccount
        /// Another process holds the switch lock or the limit notes. Nothing changed.
        case busy
        /// Burn can't tell whose Codex login is live, so it can't tell who stays active. Nothing changed.
        case liveLoginUnclear
    }

    /// `id` is the account UUID or account ID, already resolved.
    func remove(_ provider: AccountProvider, id: String) async throws -> Outcome {
        guard let lock = try? ApplicationLock.acquire(at: lockPath) else { return .busy }
        defer { lock.release() }
        let tool: Tool = switch provider { case .claude: .claude; case .codex: .codex }
        if ResetJournal.attemptOpen(tool, account: id, journal: resetJournal) { return .busy }
        // Before anything changes, the live-owner record below included: a vault, its parent or
        // set-aside that is a link or a file would move the login out of Burn or fail halfway.
        switch provider {
        case .claude: try await claudeVault.checkSetAside()
        case .codex: try await codexVault.checkSetAside()
        }
        if provider == .codex {
            // After an interrupted switch config may name A while B is live; record B first, so
            // removing B never leaves A wrongly active.
            let configuration = try configurationStore.load()
            switch LiveLoginAdoption.codexLiveOwner(home: codexHome, enrolled: configuration.codexProfiles) {
            case .unknown: return .liveLoginUnclear
            case .enrolled(let live) where live != configuration.activeCodexAccountID:
                try configurationStore.update(.init(activeCodexAccountID: live))
            case .enrolled, .none: break
            }
        }
        if provider == .claude {
            do { try blockNotes.forget(account: id) } catch { return .busy }
        }
        try StateFile.write(Marker(provider: provider, id: id), to: marker)
        guard try configurationStore.removeAccount(provider, id: id) else {
            try? FileManager.default.removeItem(at: marker)
            return .noSuchAccount
        }
        let outcome = try await setAsideSavedCopy(provider, id: id)
        try FileManager.default.removeItem(at: marker)
        return outcome
    }

    /// Finishes a removal cut short. Run at start, before any request.
    func repair() async {
        guard let data = try? Data(contentsOf: marker) else { return }
        guard let pending = try? JSONDecoder.control.decode(Marker.self, from: data) else {
            // Unreadable: it names nothing we can act on.
            try? FileManager.default.removeItem(at: marker)
            return
        }
        guard let lock = try? ApplicationLock.acquire(at: lockPath) else { return }
        defer { lock.release() }
        // If config can't be read, keep the marker and try again next start.
        guard let configuration = try? configurationStore.load() else { return }
        let stillEnrolled = switch pending.provider {
        case .claude: configuration.claudeProfile(pending.id) != nil
        case .codex: configuration.codexProfiles.contains { $0.accountID == pending.id }
        }
        if !stillEnrolled {
            do { _ = try await setAsideSavedCopy(pending.provider, id: pending.id) } catch { return }
        }
        try? FileManager.default.removeItem(at: marker)
    }

    private func setAsideSavedCopy(_ provider: AccountProvider, id: String) async throws -> Outcome {
        let moved: String?
        switch provider {
        case .claude:
            moved = try await claudeVault.setAside(accountUUID: id)
        case .codex:
            let sharing = (try configurationStore.load()).codexProfiles.contains {
                $0.accountID != id && $0.accountID.caseInsensitiveCompare(id) == .orderedSame
            }
            if sharing { return .removedKeptFile }
            moved = try await codexVault.setAside(accountID: id)
        }
        return moved.map { .removedSetAside($0) } ?? .removed
    }
}
