import Darwin
import Foundation
import Testing
@testable import BurnAccounts

@Suite("File Claude credential vault")
struct FileClaudeCredentialVaultTests {
    @Test("round trips a validated profile with private permissions")
    func roundTripsCredential() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let credential = profileCredential(accountUUID: accountUUID)

        try await fixture.vault.save(credential, accountUUID: accountUUID)

        #expect(try await fixture.vault.load(accountUUID: accountUUID) == credential)
        #expect(permissions(at: fixture.directory) == 0o700)
        #expect(permissions(at: fixture.directory.appending(path: "\(accountUUID).json")) == 0o600)
    }

    @Test("rejects traversal and mismatched profile identities")
    func rejectsUnsafeIdentifiers() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"

        await #expect(throws: CredentialVaultError.invalidAccountID) {
            try await fixture.vault.save(profileCredential(accountUUID: "../escape"), accountUUID: "../escape")
        }
        await #expect(throws: CredentialVaultError.invalidAccountID) { _ = try await fixture.vault.load(accountUUID: "../escape") }
        await #expect(throws: CredentialVaultError.invalidAccountID) { _ = try await fixture.vault.setAside(accountUUID: "../escape") }
        await #expect(throws: CredentialVaultError.invalidCredential) {
            try await fixture.vault.save(profileCredential(accountUUID: accountUUID), accountUUID: "bbbbbbbb-0000-4000-8000-000000000002")
        }
    }

    @Test("rejects symbolic-link credential files")
    func rejectsSymbolicLinks() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let outside = fixture.root.appending(path: "outside.json")
        try profileCredential(accountUUID: accountUUID).write(to: outside)
        try FileManager.default.createDirectory(
            at: fixture.directory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: fixture.directory.appending(path: "\(accountUUID).json"),
            withDestinationURL: outside
        )

        await #expect(throws: CredentialVaultError.self) {
            _ = try await fixture.vault.load(accountUUID: accountUUID)
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            try await fixture.vault.checkSave(accountUUID: accountUUID)
        }
        try await fixture.vault.checkSave(accountUUID: "bbbbbbbb-0000-4000-8000-000000000002")
    }

    @Test("refuses a linked logins folder, or a linked folder holding it, like the Codex vault", arguments: [false, true])
    func rejectsLinkedFolders(parentLinked: Bool) async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let credential = profileCredential(accountUUID: accountUUID)
        // The real folder sits elsewhere, holding a valid saved login.
        let elsewhere = fixture.root.appending(path: "elsewhere/claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try credential.write(to: elsewhere.appending(path: "\(accountUUID).json"))
        if parentLinked {
            try FileManager.default.createSymbolicLink(
                at: fixture.directory.deletingLastPathComponent(),
                withDestinationURL: elsewhere.deletingLastPathComponent()
            )
        } else {
            try FileManager.default.createDirectory(at: fixture.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: fixture.directory, withDestinationURL: elsewhere)
        }

        await #expect(throws: CredentialVaultError.unsafePath) {
            _ = try await fixture.vault.load(accountUUID: accountUUID)
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            try await fixture.vault.save(profileCredential(accountUUID: accountUUID, access: "new"), accountUUID: accountUUID)
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            _ = try await fixture.vault.replace(credential, with: profileCredential(accountUUID: accountUUID, access: "new"), accountUUID: accountUUID)
        }
        await #expect(throws: CredentialVaultError.unsafePath) {
            try await fixture.vault.checkSave(accountUUID: nil)
        }
        #expect(try Data(contentsOf: elsewhere.appending(path: "\(accountUUID).json")) == credential)
    }

    @Test("checking a save changes no login and leaves nothing behind, and fails when the folder can't be written")
    func checksASave() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let credential = profileCredential(accountUUID: accountUUID)
        try await fixture.vault.save(credential, accountUUID: accountUUID)

        try await fixture.vault.checkSave(accountUUID: accountUUID)
        try await fixture.vault.checkSave(accountUUID: nil)
        #expect(try await fixture.vault.load(accountUUID: accountUUID) == credential)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["\(accountUUID).json"])

        // A folder where the login should be: a save could not replace it.
        let taken = "cccccccc-0000-4000-8000-000000000003"
        try FileManager.default.createDirectory(at: fixture.directory.appending(path: "\(taken).json"), withIntermediateDirectories: false)
        await #expect(throws: CredentialVaultError.unsafePath) { try await fixture.vault.checkSave(accountUUID: taken) }

        // A login locked in Finder: a save could not replace it either.
        let saved = fixture.directory.appending(path: "\(accountUUID).json").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: saved)
        await #expect(throws: (any Error).self) { try await fixture.vault.checkSave(accountUUID: accountUUID) }
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: saved)

        // A file where the folder should be, as when the data folder can't be made.
        let blocked = FileClaudeCredentialVault(directory: fixture.directory.appending(path: "\(accountUUID).json"))
        await #expect(throws: (any Error).self) { try await blocked.checkSave(accountUUID: accountUUID) }
    }

    @Test("a replace saves over the copy it was given, a missing one and an unreadable one, never over another")
    func replacesOnlyTheCopyItRead() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let old = profileCredential(accountUUID: accountUUID)
        let renewed = profileCredential(accountUUID: accountUUID, access: "renewed")
        let signIn = profileCredential(accountUUID: accountUUID, access: "signed-in")

        #expect(try await fixture.vault.replace(old, with: renewed, accountUUID: accountUUID))
        #expect(try await fixture.vault.replace(renewed, with: old, accountUUID: accountUUID))
        #expect(try await fixture.vault.load(accountUUID: accountUUID) == old)

        try await fixture.vault.save(signIn, accountUUID: accountUUID)
        #expect(try await !fixture.vault.replace(old, with: renewed, accountUUID: accountUUID))
        #expect(try await fixture.vault.load(accountUUID: accountUUID) == signIn)

        try Data("not json".utf8).write(to: fixture.directory.appending(path: "\(accountUUID).json"))
        #expect(try await fixture.vault.replace(old, with: renewed, accountUUID: accountUUID))
        #expect(try await fixture.vault.load(accountUUID: accountUUID) == renewed)
    }
}

private final class VaultFixture {
    let root: URL
    let directory: URL
    let vault: FileClaudeCredentialVault

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        directory = root.appending(path: "credentials/claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        vault = FileClaudeCredentialVault(directory: directory)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func profileCredential(accountUUID: String, access: String = "access") -> Data {
    Data(
        """
        {"schema_version":1,"account_uuid":"\(accountUUID)","email":"test@example.com","claude_ai_oauth":{"accessToken":"\(access)","refreshToken":"refresh"},"oauth_account":{"accountUuid":"\(accountUUID)","emailAddress":"test@example.com"}}
        """.utf8
    )
}
