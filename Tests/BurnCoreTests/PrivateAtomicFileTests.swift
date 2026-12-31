import BurnCore
import Foundation
import Testing

/// PrivateAtomicFile writes ~/.claude.json and Burn's own small private files.
@Suite("Private atomic file")
struct PrivateAtomicFileTests {
    private func mode(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test("the temporary file is 0600 from creation and refuses an existing file or link")
    func createsPrivate() throws {
        let folder = scratchHome()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fresh = folder.appending(path: "fresh.tmp")
        try PrivateAtomicFile.create(Data("new".utf8), at: fresh)
        // With the usual 022 umask a plain write would make it 0644.
        #expect(try mode(fresh) == 0o600)

        #expect(throws: POSIXError.self) { try PrivateAtomicFile.create(Data(), at: fresh) }

        let target = folder.appending(path: "target")
        try Data("keep".utf8).write(to: target)
        let link = folder.appending(path: "link.tmp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: POSIXError.self) { try PrivateAtomicFile.create(Data(), at: link) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
    }

    @Test("a write replaces the file at 0600 as before and leaves no temporary file")
    func writeKeepsMode() throws {
        let folder = scratchHome()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: ".claude.json")
        try Data("{}".utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)

        try PrivateAtomicFile.write(Data(#"{"a":1}"#.utf8), to: path, ownFolder: false)

        #expect(try String(contentsOf: path, encoding: .utf8) == #"{"a":1}"#)
        #expect(try mode(path) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".claude.json"])
    }

    @Test("a write into a missing folder makes the folder 0700 and the file 0600")
    func writeMakesAPrivateFolder() throws {
        let folder = scratchHome()
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appending(path: "codex", directoryHint: .isDirectory), path = home.appending(path: "auth.json")

        try PrivateAtomicFile.write(Data("{}".utf8), to: path, ownFolder: false)

        #expect(try mode(home) == 0o700 && mode(path) == 0o600)
    }
}
