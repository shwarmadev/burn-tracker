import BurnCore
import Foundation

/// A marker file, there while a switch replaces the live login (the Keychain item, then
/// `.claude.json`). One left behind means a switch stopped half-way, so `.claude.json` may not
/// name the account whose login is live.
///
/// Only its existence counts, never its content. Older builds kept the outgoing login in it and
/// put that back, which could replace a login Claude Code had renewed since and sign it out. So
/// settling a switch never writes the Keychain: it finds whose login is live and makes
/// `.claude.json` agree.
struct ClaudeUnfinishedSwitch: Sendable {
    let path: URL
    let vault: any ClaudeCredentialVault
    let sharedCredentials: any ClaudeSharedCredentialStoring
    let state: any ClaudeStateStoring
    let sessionSignal: any ClaudeSessionSignaling

    var exists: Bool { FileManager.default.fileExists(atPath: path.path) }

    /// There from before a login write until running sessions are told about it. Blocks nothing.
    var noticePath: URL { Self.noticePath(besides: path) }

    static func noticePath(besides marker: URL) -> URL {
        marker.deletingLastPathComponent().appending(path: marker.lastPathComponent + "-notice")
    }

    func leaveNotice() throws { try PrivateAtomicFile.write(Data(), to: noticePath) }

    func begin() throws {
        try leaveNotice()
        try PrivateAtomicFile.write(Data(), to: path)
    }

    func notify() throws {
        try sessionSignal.credentialsChanged()
        try? FileManager.default.removeItem(at: noticePath)
    }

    func clear() throws {
        guard exists else { return }
        try FileManager.default.removeItem(at: path)
    }

    /// Settles a switch that stopped half-way, and does nothing when there is none. The caller
    /// holds the switch lock. The live login is the one enrolled account's whose saved copy shares
    /// a token with it: `.claude.json` is made to name that account, the marker goes, and running
    /// sessions are told, since the switch never got to.
    ///
    /// Throws, with the marker kept, when it can't tell: `liveIdentityUnverified` after a failed
    /// read or write, which may work next time, or when a saved copy exists but can't be read,
    /// which a sign-in to that copy's account fixes; `recoveryRequired` when nothing is live or
    /// no single copy matches (Claude Code renewed the login first). Then only a sign-in to the
    /// active account settles it.
    func resolve(enrolledProfiles: [ClaudeProfile]) async throws {
        guard exists else { return }
        let live: Data
        do {
            live = try await sharedCredentials.checkRead()
        } catch ClaudeSharedCredentialError.notFound, ClaudeSharedCredentialError.invalidCredential {
            throw ClaudeSwitchError.recoveryRequired
        } catch {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        var owners: [(accountUUID: String, copy: Data)] = []
        for profile in enrolledProfiles {
            // A missing copy is no match. One there but unreadable might be the owner, so Burn can't tell. Not
            // `recoveryRequired`: that lets a sign-in go live, which could overwrite the unreadable account's live
            // login.
            let copy: Data
            let login: ClaudeOAuthCredential
            do {
                guard let loaded = try await vault.load(accountUUID: profile.accountUUID) else { continue }
                copy = loaded
                login = try ClaudeCredentialDocuments.profileOAuth(in: copy)
            } catch {
                throw ClaudeSwitchError.liveIdentityUnverified
            }
            if ClaudeCredentialDocuments.sharesToken(login, live: live) {
                owners.append((profile.accountUUID, copy))
            }
        }
        guard owners.count == 1, let owner = owners.first else {
            throw ClaudeSwitchError.recoveryRequired
        }
        do {
            let named = try ClaudeCredentialDocuments.liveAccountUUID(in: try await state.read())
            // A sign-in that landed since the first read owns the name just read: it is never written over.
            try await requireStillLive(live)
            if named?.caseInsensitiveCompare(owner.accountUUID) != .orderedSame {
                try await state.setIdentity(from: owner.copy, over: named)
                try await requireStillLive(live)
            }
            try clear()
        } catch {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        try? notify()
    }

    private func requireStillLive(_ login: Data) async throws {
        guard try await sharedCredentials.checkRead() == login else { throw ClaudeSwitchError.liveIdentityUnverified }
    }
}
