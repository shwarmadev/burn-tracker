import Darwin
import Foundation
import Testing
import os
@testable import BurnAccounts

@Suite("Codex credential file vault")
struct CredentialVaultTests {
    @Test("round trips a login byte for byte in a 0600 file in a 0700 folder that names its account")
    func roundTripsCredential() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        // Key order and spacing are kept: the login comes back exactly as Codex wrote it.
        let access = fakeToken(#"{"chatgpt_account_id":"account-123"}"#)
        let credential = Data(#"{"tokens": {"refresh_token":"r","access_token":"\#(access)", "account_id":"account-123"}, "OPENAI_API_KEY": null}"#.utf8)

        try await vault.save(accountID: "account-123", credential: credential)

        #expect(try await vault.load(accountID: "account-123") == credential)
        let file = fixture.directory.appending(path: "account-123.json")
        #expect(permissions(at: fixture.directory) == 0o700)
        #expect(permissions(at: file) == 0o600)
        let document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(document["schema_version"] as? Int == 1)
        #expect(document["account_id"] as? String == "account-123")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["account-123.json"])
    }

    @Test("a conditional replace never touches a login that changed, and creates nothing")
    func replacesOnlyTheExpectedLogin() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        #expect(try await vault.replace(accountID: "a") { _ in login("renewed") } == false)
        #expect(try await vault.load(accountID: "a") == nil)

        try await vault.save(accountID: "a", credential: login("signed-in-later"))
        #expect(try await vault.replace(accountID: "a") { $0 == login("first") ? login("renewed") : nil } == false)
        #expect(try await vault.load(accountID: "a") == login("signed-in-later"))

        #expect(try await vault.replace(accountID: "a") { $0 == login("signed-in-later") ? login("renewed") : nil })
        #expect(try await vault.load(accountID: "a") == login("renewed"))
    }

    @Test("a save replaces the saved login atomically")
    func replacesCredential() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "a", credential: login("first"))
        // A reader holding the old file keeps reading it whole: the new login arrives as a new
        // file renamed into place, never written over the old one.
        let reader = try FileHandle(forReadingFrom: fixture.directory.appending(path: "a.json"))
        defer { try? reader.close() }

        try await vault.save(accountID: "a", credential: login("second"))

        #expect(try await vault.load(accountID: "a") == login("second"))
        let held = try #require(try JSONSerialization.jsonObject(with: reader.readToEnd() ?? Data()) as? [String: Any])
        #expect(held["auth_json"] as? String == String(decoding: login("first"), as: UTF8.self))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["a.json"])
    }

    @Test("rejects account ids that are not plain file names", arguments: ["", "../escape", "a/b", ".hidden", "a b", String(repeating: "x", count: 129)])
    func rejectsUnsafeAccountIDs(accountID: String) async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()

        await #expect(throws: CredentialVaultError.invalidAccountID) {
            try await vault.save(accountID: accountID, credential: login("x"))
        }
        await #expect(throws: CredentialVaultError.invalidAccountID) {
            _ = try await vault.load(accountID: accountID)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    @Test("refuses to save something that is not a Codex login", arguments: ["not json", "[]", #"{"tokens":"x"}"#, #"{"other":{}}"#])
    func rejectsInvalidCredential(text: String) async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }

        await #expect(throws: CredentialVaultError.invalidCredential) {
            try await fixture.vault().save(accountID: "a", credential: Data(text.utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: "a.json").path))
    }

    @Test("a file is never read back for another account")
    func refusesAnotherAccountsFile() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "one", credential: login("one", account: "one"))
        try FileManager.default.copyItem(
            at: fixture.directory.appending(path: "one.json"),
            to: fixture.directory.appending(path: "two.json")
        )

        await #expect(throws: CredentialVaultError.invalidCredential) {
            _ = try await vault.load(accountID: "two")
        }
    }

    @Test("refuses symbolic-link credential files for reads and writes")
    func rejectsSymbolicLinks() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let outside = fixture.root.appending(path: "outside.json")
        try login("outside").write(to: outside)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fixture.directory.appending(path: "a.json"),
            withDestinationURL: outside
        )
        let vault = fixture.vault()

        await #expect(throws: CredentialVaultError.unsafePath) {
            _ = try await vault.load(accountID: "a")
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            try await vault.save(accountID: "a", credential: login("new"))
        }
        #expect(try Data(contentsOf: outside) == login("outside"))
    }

    @Test("a sign-in over another person's login in the same workspace moves that login aside first")
    func anotherPersonsLoginIsSetAside() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault(), mine = login("mine", email: "me@example.com")
        try await vault.save(accountID: "a", credential: login("theirs", email: "teammate@example.com"))
        let theirs = try Data(contentsOf: fixture.directory.appending(path: "a.json"))

        try await vault.save(accountID: "a", credential: mine)
        try await vault.save(accountID: "a", credential: login("renewed", email: "Me@example.com"))

        #expect(try await vault.load(accountID: "a") == login("renewed", email: "Me@example.com"))
        let folder = fixture.directory.appending(path: "set-aside")
        let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(try kept.map { try Data(contentsOf: $0) } == [theirs])
    }

    @Test("a FIFO where Codex's settings or a saved login should be never holds Burn up")
    func neverWaitsOnAFIFO() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let home = fixture.root.appending(path: "home"), scratch = fixture.root.appending(path: "scratch")
        for folder in [home, scratch, fixture.directory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let settings = try FIFO(at: home.appending(path: "hooks.json")), slot = try FIFO(at: fixture.directory.appending(path: "a.json"))
        defer { settings.stop(); slot.stop() }

        try CodexLoginStore.copySettings(from: home, to: scratch)
        await #expect(throws: CredentialVaultError.unsafePath) { _ = try await fixture.vault().load(accountID: "a") }

        #expect(!settings.wasWaitedOn && !slot.wasWaitedOn)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    @Test("refuses a vault folder that is a symbolic link, or sits in one", arguments: ["credentials/codex", "credentials"])
    func rejectsLinkedFolders(linked: String) async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let outside = fixture.root.appending(path: "synced", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = fixture.root.appending(path: linked)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let vault = fixture.vault()

        await #expect(throws: CredentialVaultError.unsafePath) {
            _ = try await vault.load(accountID: "a")
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            try await vault.save(accountID: "a", credential: login("new"))
        }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test("a file that cannot be read, or looked up, is an error for its account", arguments: [false, true])
    func unreadableFileIsAnError(lockFolder: Bool) async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "a", credential: login("saved"))
        // The file itself unreadable, or its folder without search permission.
        let locked = lockFolder ? fixture.directory : fixture.directory.appending(path: "a.json")
        let restore = lockFolder ? 0o700 : 0o600
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: restore], ofItemAtPath: locked.path) }

        await #expect(throws: (any Error).self) {
            _ = try await vault.load(accountID: "a")
        }
    }

    @Test("an account with no file has no login, and nothing is written")
    func missingFile() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()

        #expect(try await vault.load(accountID: "a") == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    @Test("a broken file is an error, and a load leaves it as it is")
    func brokenFileIsKept() async throws {
        let fixture = try CodexVaultFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: fixture.directory.appending(path: "a.json"))
        let vault = fixture.vault()

        await #expect(throws: CredentialVaultError.invalidCredential) {
            _ = try await vault.load(accountID: "a")
        }
        #expect(try Data(contentsOf: fixture.directory.appending(path: "a.json")) == Data("broken".utf8))
    }

}

/// A FIFO with no writer. A reader that waits on it is let go, and noted.
private final class FIFO: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (waitedOn: false, stopped: false))
    var wasWaitedOn: Bool { state.withLock { $0.waitedOn } }

    init(at path: URL) throws {
        try #require(mkfifo(path.path, 0o600) == 0)
        Thread.detachNewThread { [state] in
            while !state.withLock({ $0.stopped }) {
                // Opens only while a reader is waiting.
                let writer = open(path.path, O_WRONLY | O_NONBLOCK)
                if writer >= 0 {
                    state.withLock { $0.waitedOn = true }
                    close(writer)
                }
                usleep(20_000)
            }
        }
    }

    func stop() { state.withLock { $0.stopped = true } }
}

/// A login strictly `account`'s (access token claim and account_id), marked by `token`, naming `email` when given.
private func login(_ token: String, account: String = "a", email: String? = nil) -> Data {
    let person = email.map { #","email":"\#($0)""# } ?? ""
    let access = fakeToken(#"{"chatgpt_account_id":"\#(account)"\#(person)}"#, signature: token)
    return Data(#"{"tokens":{"access_token":"\#(access)","refresh_token":"refresh-\#(token)","account_id":"\#(account)"}}"#.utf8)
}

private final class CodexVaultFixture {
    let root: URL
    let directory: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        directory = root.appending(path: "credentials/codex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func vault() -> CodexCredentialVault { CodexCredentialVault(directory: directory) }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

func permissions(at path: URL) -> mode_t? {
    guard
        let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
        let number = attributes[.posixPermissions] as? NSNumber
    else {
        return nil
    }
    return mode_t(number.uint16Value)
}
