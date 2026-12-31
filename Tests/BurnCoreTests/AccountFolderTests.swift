// AccountFolder, with real folders and links in a scratch home.
import Foundation
import Testing

@testable import BurnProfile

struct AccountFolderTests {
    let home: URL
    var folder: URL { AccountFolder.folder(home: home) }
    var burn: URL { folder.deletingLastPathComponent() }
    let fm = FileManager.default

    init() throws {
        home = fm.temporaryDirectory.appending(path: "account-folder-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: burn, withIntermediateDirectories: true)
    }

    func make(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    func link(_ url: URL, to target: URL) throws { try fm.createSymbolicLink(at: url, withDestinationURL: target) }

    @Test func itIsBurnAccounts() throws {
        #expect(folder.path == home.path + "/Library/Application Support/Burn/accounts")
        try make(folder)
        #expect(AccountFolder.resolve(home: home) == .ready(folder))
    }

    @Test func resolvingCreatesNothing() throws {
        #expect(AccountFolder.resolve(home: home) == .ready(folder))
        #expect(!fm.fileExists(atPath: folder.path))
    }

    @Test func createMakesTheFolder0700() throws {
        try fm.removeItem(at: burn)
        #expect(try AccountFolder.create(home: home) == folder)
        #expect(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func createLeavesAnExistingFolderAlone() throws {
        try make(folder)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(try AccountFolder.create(home: home) == folder)
        #expect(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o755)
    }

    @Test func aLinkRefusesAndNothingIsWrittenThroughIt() throws {
        let elsewhere = home.appending(path: "elsewhere")
        try make(elsewhere)
        try link(folder, to: elsewhere)
        #expect(AccountFolder.resolve(home: home).refusal == "The account folder must not be a link: \(folder.path).")
        #expect(throws: AccountFolderRefused.self) { try AccountFolder.create(home: home) }
        #expect(try fm.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test func aFileRefuses() throws {
        #expect(fm.createFile(atPath: folder.path, contents: Data()))
        #expect(AccountFolder.resolve(home: home).refusal == "The account folder is not a folder: \(folder.path).")
    }

    @Test func aFolderThatCannotBeCheckedRefusesNeverReadsAsAbsent() throws {
        try make(folder)
        // No search permission: lstat fails with EACCES, which must not read as "absent".
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: burn.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: burn.path) }
        #expect(AccountFolder.resolve(home: home).refusal == "The account folder could not be checked: \(folder.path).")
    }

    @Test func aFileWhereAParentFolderShouldBeRefuses() throws {
        try fm.removeItem(at: burn)
        #expect(fm.createFile(atPath: burn.path, contents: Data()))
        // ENOTDIR for Burn/accounts.
        #expect(AccountFolder.resolve(home: home).refusal == "The account folder could not be checked: \(folder.path).")
    }

    @Test func aLinkedBurnFolderRefuses() throws {
        try fm.removeItem(at: burn)
        try link(burn, to: home)
        #expect(AccountFolder.resolve(home: home).refusal == "The Burn folder must not be a link: \(burn.path).")
    }

    @Test func onlyAFolderThatExistsIsCached() throws {
        let cache = ReadyFolderCache()
        #expect(cache.get { .resolve(home: home) } == .ready(folder))
        try link(folder, to: home)
        #expect(cache.get { .resolve(home: home) }.refusal != nil, "a new install is looked at again")
        try fm.removeItem(at: folder)
        try make(folder)
        #expect(cache.get { .resolve(home: home) } == .ready(folder), "looked again after the refusal")
        try fm.removeItem(at: folder)
        try link(folder, to: home)
        #expect(cache.get { .resolve(home: home) } == .ready(folder), "a ready folder is kept for the process")
    }
}
