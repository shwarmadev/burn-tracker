import Foundation
import Testing
@testable import BurnAccounts

@Suite("Claude sign-in scratch folders")
struct ClaudeSignInScratchTests {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func folder(_ path: URL) throws -> URL {
        try files.createDirectory(at: path, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: path.appending(path: "keep.txt"))
        return path
    }

    @Test("start-up discards only real folders with a UUID name", arguments: [true, false])
    func leavesEverythingElse(keychainFails: Bool) async throws {
        defer { try? files.removeItem(at: root) }
        let parent = root.appending(path: "scratch")
        let leftover = try ClaudeSignInScratch.make(in: parent)
        let outside = try folder(root.appending(path: "outside"))
        let named = try folder(parent.appending(path: "notes"))
        let link = parent.appending(path: UUID().uuidString)
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        let file = parent.appending(path: UUID().uuidString)
        try Data("keep".utf8).write(to: file)
        let keychain = ScratchKeychain(deleteFails: keychainFails)

        await ClaudeSignInScratch.discardLeftovers(in: parent, keychain: keychain)

        #expect(await keychain.deleted == [ClaudeSignIn.keychainService(configDirectory: leftover)])
        #expect(files.fileExists(atPath: leftover) == keychainFails)
        #expect(files.fileExists(atPath: file.path))
        #expect(files.fileExists(atPath: named.appending(path: "keep.txt").path))
        #expect(try files.destinationOfSymbolicLink(atPath: link.path) == outside.path)
        #expect(files.fileExists(atPath: outside.appending(path: "keep.txt").path))
    }

    @Test("a scratch folder that is a link is never followed, to make a folder or to discard one")
    func refusesALinkedParent() async throws {
        defer { try? files.removeItem(at: root) }
        let outside = try folder(root.appending(path: "outside"))
        let inside = try folder(outside.appending(path: UUID().uuidString))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
        let parent = root.appending(path: "scratch")
        try files.createSymbolicLink(at: parent, withDestinationURL: outside)
        let keychain = ScratchKeychain()

        #expect(throws: CredentialVaultError.unsafePath) { try ClaudeSignInScratch.make(in: parent) }
        await ClaudeSignInScratch.discardLeftovers(in: parent, keychain: keychain)

        #expect(try files.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int == 0o755)
        #expect(files.fileExists(atPath: inside.appending(path: "keep.txt").path))
        #expect(await keychain.deleted.isEmpty)
    }
}
