// The service's first look at the account folder, and a refusal reaching status.json.
import BurnCore
import BurnProfile
import Foundation
import Testing

@testable import BurnControl

struct ServiceAccountFolderTests {
    let home: URL
    var accounts: URL { AccountFolder.folder(home: home) }
    let fm = FileManager.default

    init() throws {
        home = fm.temporaryDirectory.appending(path: "service-account-folder-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: home.appending(path: "Library/Application Support/Burn"), withIntermediateDirectories: true)
    }

    @Test func aNewInstallGetsTheFolderAndNoStatus() throws {
        let folder = ControlFolder(home: home)
        #expect(ServiceAccountFolder.prepare(home: home, folder: folder) == nil)
        #expect(AppPaths(home: home).support == accounts)
        #expect(try fm.attributesOfItem(atPath: accounts.path)[.posixPermissions] as? Int == 0o700)
        #expect(!fm.fileExists(atPath: folder.status.path))
    }

    @Test func aRefusalIsWrittenToStatusAndCreatesNothing() throws {
        let elsewhere = home.appending(path: "elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: accounts, withDestinationURL: elsewhere)
        let folder = ControlFolder(home: home)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reason = try #require(ServiceAccountFolder.prepare(home: home, folder: folder, now: now))
        #expect(reason == "The account folder must not be a link: \(accounts.path).")
        #expect(AppPaths(home: home).accountFolder.refusal == reason)
        let status = try JSONDecoder.control.decode(ControlStatus.self, from: Data(contentsOf: folder.status))
        #expect(status.state == "failed")
        #expect(status.message == reason)
        #expect(status.checkedAt == now)
        #expect(try fm.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }
}
