// `remove`: moves only Burn's saved copy aside and drops the config entry, never the live login, and a
// crash between the two writes is finished at the next start. Scratch folders and fakes only.
@testable import BurnAccounts
import BurnCore
import Foundation
import Testing
@testable import BurnControl

struct ControlAccountRemovalTests {
    static let claude = "11111111-1111-4111-8111-111111111111"

    struct Scratch {
        let root: URL
        let removal: ControlAccountRemoval
        let live: URL
        var claudeCopy: URL { root.appending(path: "claude/\(ControlAccountRemovalTests.claude).json") }
        var codexCopy: URL { root.appending(path: "codex/acct-one.json") }
        var config: URL { root.appending(path: "config.json") }
    }

    /// `liveCodex` is the live Codex home's auth.json; without it Codex is signed out.
    static func scratch(liveCodex: Data? = nil) async throws -> Scratch {
        let root = FileManager.default.temporaryDirectory.appending(path: "burn-remove-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config: [String: Any] = [
            "claude_profiles": [["account_uuid": claude, "email": "a@example.com"]],
            "codex": ["active_account_id": "acct-one", "profiles": [["account_id": "acct-one", "email": "one@example.com", "plan": "pro"]]],
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: root.appending(path: "config.json"))
        let claudeVault = FileClaudeCredentialVault(directory: root.appending(path: "claude"))
        let codexVault = CodexCredentialVault(directory: root.appending(path: "codex"))
        let claudeLogin: [String: Any] = [
            "schema_version": 1, "account_uuid": claude,
            "claude_ai_oauth": ["accessToken": "access-fake", "refreshToken": "refresh-fake"],
            "oauth_account": ["accountUuid": claude, "emailAddress": "a@example.com"],
        ]
        try await claudeVault.save(JSONSerialization.data(withJSONObject: claudeLogin), accountUUID: claude)
        let codexLogin = try ControlExistingLoginsTests.codexLogin("acct-one", "one@example.com")
        try await codexVault.save(accountID: "acct-one", credential: codexLogin)
        // Stands in for the live login; removal must never touch it.
        let live = root.appending(path: "live-auth.json")
        try codexLogin.write(to: live)
        let codexHome = root.appending(path: "codex-home")
        if let liveCodex {
            try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
            try liveCodex.write(to: codexHome.appending(path: "auth.json"))
        }
        return Scratch(root: root, removal: ControlAccountRemoval(
            configurationStore: ConfigurationStore(path: root.appending(path: "config.json")),
            claudeVault: claudeVault, codexVault: codexVault,
            lockPath: root.appending(path: "claude-switch.lock"), marker: root.appending(path: "removing-account.json"),
            codexHome: codexHome, resetJournal: root.appending(path: "automatic-reset-journal.json"),
            blockNotes: ClaudeBlockNotesFile(path: root.appending(path: "blocks.jsonl"))
        ), live: live)
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func removeMovesAsideOnlyThatSavedLoginAndDropsItsEntry() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let liveBefore = try Data(contentsOf: s.live)
        let copyBefore = try Data(contentsOf: s.codexCopy)
        // Never deleted: always moved aside, even when it is plainly this account's own login.
        try Self.expectSetAside(Self.setAside(try await s.removal.remove(.codex, id: "acct-one")), from: s.codexCopy, bytes: copyBefore)
        #expect(Self.exists(s.claudeCopy))
        #expect(try Data(contentsOf: s.live) == liveBefore)
        #expect(!Self.exists(s.removal.marker))
        let configuration = try s.removal.configurationStore.load()
        #expect(configuration.codexProfiles.isEmpty)
        #expect(configuration.activeCodexAccountID == nil)
        #expect(configuration.claudeProfiles.count == 1)
    }

    @Test func removeOfUnknownAccountChangesNothing() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let before = try Data(contentsOf: s.config)
        #expect(try await s.removal.remove(.codex, id: "acct-none") == .noSuchAccount)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(Self.exists(s.codexCopy))
        #expect(!Self.exists(s.removal.marker))
    }

    @Test func removeIsBusyWhileTheSwitchLockIsHeld() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let lock = try ApplicationLock.acquire(at: s.removal.lockPath)
        defer { lock.release() }
        let before = try Data(contentsOf: s.config)
        #expect(try await s.removal.remove(.claude, id: Self.claude) == .busy)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(Self.exists(s.claudeCopy))
    }

    @Test func crashAfterTheConfigWriteIsFinishedAtTheNextStart() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        // The copy can't be moved, so the removal stops right after the config write.
        let vault = s.claudeCopy.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: vault)
        await #expect(throws: (any Error).self) { try await s.removal.remove(.claude, id: Self.claude) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vault)
        // Cut short: the entry is gone, the copy is still there, the marker says so.
        #expect(try s.removal.configurationStore.load().claudeProfiles.isEmpty)
        #expect(Self.exists(s.claudeCopy))
        #expect(Self.exists(s.removal.marker))
        await s.removal.repair()
        #expect(!Self.exists(s.claudeCopy))
        #expect(!Self.exists(s.removal.marker))
        #expect(Self.exists(s.codexCopy))
    }

    @Test func crashBeforeTheConfigWriteKeepsTheAccount() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        // Only the marker landed.
        try JSONEncoder.control.encode(ControlAccountRemoval.Marker(provider: .codex, id: "acct-one")).write(to: s.removal.marker)
        await s.removal.repair()
        #expect(Self.exists(s.codexCopy))
        #expect(try s.removal.configurationStore.load().codexProfiles.count == 1)
        #expect(!Self.exists(s.removal.marker))
    }

    // On a case-insensitive disk `Acct-One` and `acct-one` share one saved file.
    @Test func removeLeavesAFileAnotherCaseOfTheIDShares() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.removal.configurationStore.update(.init(enrollCodexProfile: CodexProfile(accountID: "Acct-One", email: "other@example.com", plan: "pro")))
        let copyBefore = try Data(contentsOf: s.codexCopy)
        #expect(try await s.removal.remove(.codex, id: "acct-one") == .removedKeptFile)
        #expect(try Data(contentsOf: s.codexCopy) == copyBefore)
        #expect(try s.removal.configurationStore.load().codexProfiles.map(\.accountID) == ["Acct-One"])
    }

    static func setAside(_ outcome: ControlAccountRemoval.Outcome) -> URL? {
        if case .removedSetAside(let path) = outcome { URL(filePath: path) } else { nil }
    }

    /// A moved-aside file: inside the vault's `set-aside/` folder, 0600, the same bytes.
    static func expectSetAside(_ moved: URL?, from slot: URL, bytes: Data) throws {
        let moved = try #require(moved)
        #expect(moved.deletingLastPathComponent().lastPathComponent == "set-aside")
        #expect(moved.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == slot.deletingLastPathComponent().standardizedFileURL)
        #expect(try Data(contentsOf: moved) == bytes)
        let folder = moved.deletingLastPathComponent().path
        #expect(try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int == 0o700)
        #expect(!exists(slot))
    }

    // The vault never decides a file is safe to delete. Whatever is in it (its own
    // login, unreadable, empty) it is moved aside.
    @Test func vaultAlwaysMovesTheFileAside() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let vault = s.removal.codexVault
        #expect(try await vault.setAside(accountID: "acct-gone") == nil)
        var bytes = try Data(contentsOf: s.codexCopy)
        try Self.expectSetAside(try await vault.setAside(accountID: "acct-one").map { URL(filePath: $0) }, from: s.codexCopy, bytes: bytes)
        for raw in ["not json", ""] {
            bytes = Data(raw.utf8)
            try bytes.write(to: s.codexCopy)
            try Self.expectSetAside(try await vault.setAside(accountID: "acct-one").map { URL(filePath: $0) }, from: s.codexCopy, bytes: bytes)
        }
        // A link moves as it is, and the file it leads to is not touched. A folder moves with what it holds.
        let outside = s.root.appending(path: "outside.json")
        try Data("theirs".utf8).write(to: outside)
        #expect(chmod(outside.path, 0o644) == 0)
        for link in [FileManager.default.createSymbolicLink(at:withDestinationURL:),
                     { try FileManager.default.linkItem(at: $1, to: $0) }] {
            try link(s.codexCopy, outside)
            #expect(try await vault.setAside(accountID: "acct-one") != nil)
            #expect(try Data(contentsOf: outside) == Data("theirs".utf8))
            #expect(try FileManager.default.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int == 0o644)
        }
        try FileManager.default.createDirectory(at: s.codexCopy, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: s.codexCopy.appending(path: "file"))
        let folder = URL(filePath: try #require(try await vault.setAside(accountID: "acct-one")))
        #expect(try Data(contentsOf: folder.appending(path: "file")) == Data("inside".utf8) && !Self.exists(s.codexCopy))
    }

    @Test func claudeVaultAlwaysMovesTheFileAside() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let bytes = try Data(contentsOf: s.claudeCopy)
        try Self.expectSetAside(Self.setAside(try await s.removal.remove(.claude, id: Self.claude)), from: s.claudeCopy, bytes: bytes)
    }

    // An older Burn saved B's rotated login in A's file. Removing A must not
    // delete what may be B's only working copy: A leaves config, the file is moved aside.
    @Test func removeMovesAsideAFileHoldingAnotherAccountsLogin() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let other = try JSONSerialization.jsonObject(with: ControlExistingLoginsTests.codexLogin("acct-two", "two@example.com"))
        let document = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "account_id": "acct-one", "auth_json": String(decoding: try JSONSerialization.data(withJSONObject: other), as: UTF8.self)])
        try document.write(to: s.codexCopy)
        let outcome = try await s.removal.remove(.codex, id: "acct-one")
        try Self.expectSetAside(Self.setAside(outcome), from: s.codexCopy, bytes: document)
        #expect(try s.removal.configurationStore.load().codexProfiles.isEmpty)
        #expect(!Self.exists(s.removal.marker))
    }

    @Test func claudeRemoveMovesAsideACopyThatIsNotThisAccounts() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let bytes = Data("not json".utf8)
        try bytes.write(to: s.claudeCopy)
        let outcome = try await s.removal.remove(.claude, id: Self.claude)
        try Self.expectSetAside(Self.setAside(outcome), from: s.claudeCopy, bytes: bytes)
        #expect(try s.removal.configurationStore.load().claudeProfiles.isEmpty)
    }

    // An interrupted switch left config naming acct-one while acct-two is live.
    // Removing acct-two first records acct-two as active, so no stale account stays active.
    @Test func codexRemoveRecordsWhoseLoginIsLiveFirst() async throws {
        let s = try await Self.scratch(liveCodex: ControlExistingLoginsTests.codexLogin("acct-two", "two@example.com"))
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.removal.configurationStore.update(.init(enrollCodexProfile: CodexProfile(accountID: "acct-two", email: "two@example.com", plan: "pro")))
        #expect(try s.removal.configurationStore.load().activeCodexAccountID == "acct-one")
        #expect(try await s.removal.remove(.codex, id: "acct-two") == .removed)
        let configuration = try s.removal.configurationStore.load()
        #expect(configuration.activeCodexAccountID == nil)
        #expect(configuration.codexProfiles.map(\.accountID) == ["acct-one"])
    }

    @Test func codexRemoveChangesNothingWhenTheLiveLoginCantBeRead() async throws {
        let s = try await Self.scratch(liveCodex: Data("not json".utf8))
        defer { try? FileManager.default.removeItem(at: s.root) }
        let before = try Data(contentsOf: s.config)
        #expect(try await s.removal.remove(.codex, id: "acct-one") == .liveLoginUnclear)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(Self.exists(s.codexCopy))
        #expect(!Self.exists(s.removal.marker))
    }

    // An open attempt's request (`CreditAttempt.open`) may still land.
    @Test func removeIsBusyWhileACreditAttemptIsOpen() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let removal = s.removal, journal = removal.resetJournal
        // The journal's dates are seconds since 2001 (JSONEncoder's default).
        let now = Date().timeIntervalSinceReferenceDate
        func entry(_ state: String, lastTry: Double, extra: [String: Any] = [:]) -> [String: Any] {
            ["requestID": "r", "started": lastTry, "lastAttempt": lastTry, "state": state].merging(extra) { $1 }
        }
        func write(_ entries: [String: Any]) throws { try JSONSerialization.data(withJSONObject: entries).write(to: journal) }
        // One that can't be read may hold an open attempt.
        try Data("{".utf8).write(to: journal)
        #expect(try await removal.remove(.codex, id: "acct-one") == .busy)
        try write([
            "codex:acct-one:1900000000:1": entry("pending", lastTry: now - 30),
            "codex:acct-two:1900000000:1": entry("complete", lastTry: now - 30, extra: ["completed": now - 20]),
        ])
        let before = try Data(contentsOf: s.config)
        #expect(try await removal.remove(.codex, id: "acct-one") == .busy)
        #expect(try Data(contentsOf: s.config) == before)
        #expect(Self.exists(s.codexCopy))
        #expect(!Self.exists(removal.marker))
        // Closed only: a completed attempt, a finished hold (no completed date), and one with no answer ten minutes on.
        // The removal goes ahead.
        try write([
            "codex:acct-one:1900000000:1": entry("complete", lastTry: now - 30, extra: ["completed": now - 20]),
            "codex:acct-one:hold": entry("complete", lastTry: now - 30, extra: ["holdUntil": now + 600]),
            "codex:acct-one:1900000000:1:r": entry("pending", lastTry: now - 700, extra: ["creditID": "c1"]),
        ])
        #expect(try await removal.remove(.codex, id: "acct-one") != .busy)
    }

    @Test func claudeRemoveWaitsTenMinutesFromTheLastRequest() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let removal = s.removal, journal = removal.resetJournal
        let now = Date().timeIntervalSinceReferenceDate
        func write(lastTry: Double) throws {
            try JSONSerialization.data(withJSONObject: [
                "claude:\(Self.claude):1900000000:1": ["requestID": "r", "started": now - 9_000, "lastAttempt": lastTry,
                                                       "state": "pending", "creditID": "g1"],
            ]).write(to: journal)
        }
        try write(lastTry: now - 500)
        #expect(try await removal.remove(.claude, id: Self.claude) == .busy)
        try write(lastTry: now - 601)
        #expect(try await removal.remove(.claude, id: Self.claude) != .busy)
        #expect(try removal.configurationStore.load().claudeProfiles.isEmpty)
    }

    @Test func claudeRemoveDropsItsLimitNotesOrChangesNothing() async throws {
        let s = try await Self.scratch()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let removal = s.removal, notes = removal.blockNotes
        try notes.append(ClaudeBlockNote(time: Date() - 60, accountUUID: Self.claude, limitType: .sevenDay,
                                         resetsAt: Date() + 86_400, resetsAtSource: .transcript))
        let before = try Data(contentsOf: s.config)
        let lock = open(notes.path.path + ".lock", O_RDWR | O_CREAT, 0o600)
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(try await removal.remove(.claude, id: Self.claude) == .busy)
        #expect(try Data(contentsOf: s.config) == before && Self.exists(s.claudeCopy) && notes.notes().count == 1)
        flock(lock, LOCK_UN)
        close(lock)

        #expect(try await removal.remove(.claude, id: Self.claude) != .busy)
        #expect(notes.notes().isEmpty)
    }

    // A Codex auth.json of `{}` or null tokens is signed out, as the poll reads it.
    @Test func codexRemoveGoesAheadWhenTheLiveFileIsSignedOut() async throws {
        for raw in ["{}", #"{"tokens":null}"#, #"{"OPENAI_API_KEY":null,"tokens":null}"#] {
            let s = try await Self.scratch(liveCodex: Data(raw.utf8))
            defer { try? FileManager.default.removeItem(at: s.root) }
            let outcome = try await s.removal.remove(.codex, id: "acct-one")
            #expect(Self.setAside(outcome) != nil, "\(raw)")
            #expect(try s.removal.configurationStore.load().codexProfiles.isEmpty)
        }
    }

    // A linked `set-aside` folder, vault folder or vault parent could move the saved
    // login out of the vault. Refused before anything changes, naming the folder, in both vaults.
    @Test func removeRefusesALinkedSetAsideFolder() async throws {
        for provider in [AccountProvider.claude, .codex] {
            let s = try await Self.scratch()
            defer { try? FileManager.default.removeItem(at: s.root) }
            let copy = provider == .claude ? s.claudeCopy : s.codexCopy
            let id = provider == .claude ? Self.claude : "acct-one"
            let outside = s.root.appending(path: "outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let link = copy.deletingLastPathComponent().appending(path: "set-aside")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            let before = try Data(contentsOf: s.config)
            await #expect(throws: SetAsideRefused(folder: link.path)) { try await s.removal.remove(provider, id: id) }
            #expect(try Data(contentsOf: s.config) == before)
            #expect(Self.exists(copy))
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
            #expect(!Self.exists(s.removal.marker))
            // A plain file in its place is refused too.
            try FileManager.default.removeItem(at: link)
            try Data().write(to: link)
            await #expect(throws: SetAsideRefused(folder: link.path)) { try await s.removal.remove(provider, id: id) }
            #expect(Self.exists(copy))
        }
    }

    @Test func removeRefusesALinkedVaultFolder() async throws {
        for provider in [AccountProvider.claude, .codex] {
            let s = try await Self.scratch()
            defer { try? FileManager.default.removeItem(at: s.root) }
            let copy = provider == .claude ? s.claudeCopy : s.codexCopy
            let id = provider == .claude ? Self.claude : "acct-one"
            let folder = copy.deletingLastPathComponent()
            let real = s.root.appending(path: "real-\(provider.rawValue)")
            try FileManager.default.moveItem(at: folder, to: real)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: real)
            let before = try Data(contentsOf: s.config)
            await #expect(throws: SetAsideRefused(folder: folder.path)) { try await s.removal.remove(provider, id: id) }
            #expect(try Data(contentsOf: s.config) == before)
            #expect(Self.exists(real.appending(path: copy.lastPathComponent)))
            #expect(!Self.exists(s.removal.marker))
        }
    }

    // A vault folder that is a plain file is refused before config changes.
    @Test func removeRefusesAVaultThatIsAFile() async throws {
        for provider in [AccountProvider.claude, .codex] {
            let s = try await Self.scratch()
            defer { try? FileManager.default.removeItem(at: s.root) }
            let id = provider == .claude ? Self.claude : "acct-one"
            let folder = (provider == .claude ? s.claudeCopy : s.codexCopy).deletingLastPathComponent()
            try FileManager.default.removeItem(at: folder)
            try Data("x".utf8).write(to: folder)
            let before = try Data(contentsOf: s.config)
            await #expect(throws: SetAsideRefused(folder: folder.path)) { try await s.removal.remove(provider, id: id) }
            #expect(try Data(contentsOf: s.config) == before)
            #expect(!Self.exists(s.removal.marker))
        }
    }

    // The folder check runs before the live Codex owner is recorded as
    // active, so a refused removal changes nothing at all.
    @Test func refusedCodexRemoveDoesNotRecordTheLiveOwner() async throws {
        let s = try await Self.scratch(liveCodex: ControlExistingLoginsTests.codexLogin("acct-two", "two@example.com"))
        defer { try? FileManager.default.removeItem(at: s.root) }
        try s.removal.configurationStore.update(.init(enrollCodexProfile: CodexProfile(accountID: "acct-two", email: "two@example.com", plan: "pro")))
        let link = s.codexCopy.deletingLastPathComponent().appending(path: "set-aside")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: s.root)
        let before = try Data(contentsOf: s.config)
        await #expect(throws: SetAsideRefused(folder: link.path)) { try await s.removal.remove(.codex, id: "acct-two") }
        #expect(try Data(contentsOf: s.config) == before)
    }
}
