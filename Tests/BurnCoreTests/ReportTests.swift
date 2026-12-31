import Foundation
import Testing

import BurnCore

/// The invented report the page tests read too, made by PageStatesTests.
private let golden = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../web/samples/report.json").standardized

@Suite struct ReportReadTests {
    @Test func goldenReportRoundTrips() throws {
        let report = try Report.read(golden)
        #expect(report.switchPoint == 98)
        #expect(report.tools.map(\.tool) == [.claude, .codex, .antigravity])
        #expect(report.tools[0].accounts.map(\.email) == ["personal@example.com", "work@example.com"])
        #expect(report.tools[0].credits?.map(\.expires) == [Date(timeIntervalSince1970: 1_798_308_000)])
        #expect(report.writtenAt == Date(timeIntervalSince1970: 1_798_092_000))

        let file = scratchHome().appending(path: "report.json")
        try report.write(file)
        #expect(try Report.read(file) == report)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aReadingAheadOfTheClockIsNotFresh() throws {
        let tool = try Report.read(golden).tools[0], read = try #require(tool.readAt)
        #expect([-1, 0, 600, 601].map { tool.isFresh(read.addingTimeInterval($0)) } == [false, true, true, false])
    }

    @Test func refusesAMissingFile() throws {
        #expect(throws: Report.ReadError.missing) { try Report.read(scratchHome().appending(path: "report.json")) }
    }

    @Test func refusesASymlink() throws {
        let link = scratchHome().appending(path: "report.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: golden)
        #expect(throws: Report.ReadError.notPlain) { try Report.read(link) }
    }

    @Test func refusesASecondName() throws {
        let dir = scratchHome()
        let file = dir.appending(path: "report.json")
        try Data(contentsOf: golden).write(to: file)
        try FileManager.default.linkItem(at: file, to: dir.appending(path: "other.json"))
        #expect(throws: Report.ReadError.notPlain) { try Report.read(file) }
    }

    /// The service renames each new report over the last one, often while the app is reading it.
    @Test func readsAReportReplacedMeanwhile() async throws {
        let file = scratchHome().appending(path: "report.json")
        let report = try Report.read(golden)
        try report.write(file)
        async let writes: Void = Task.detached { for _ in 0..<500 { try report.write(file) } }.value
        for _ in 0..<2_000 { #expect(try Report.read(file) == report) }
        try await writes
    }

    @Test func refusesAFileAnotherUserOwns() {
        #expect(throws: Report.ReadError.notOwned) { try Report.read(URL(filePath: "/private/etc/hosts")) }
    }

    /// The page's clock throws on a date past 8.64e15, and it draws the days around each one.
    @Test func refusesADateNoPageCanShow() throws {
        let file = scratchHome().appending(path: "report.json")
        for (ms, isRead) in [(8.59e15, true), (8.64e15, false), (1e25, false), (-1e25, false)] {
            var report = try Report.read(golden)
            report.tools[0].roomReturns = Date(timeIntervalSince1970: ms / 1_000)
            try report.write(file)
            #expect(((try? Report.read(file)) != nil) == isRead)
        }
    }

    @Test func refusesAnyOtherVersion() throws {
        let file = scratchHome().appending(path: "report.json")
        try Data(#"{"version": 1, "menu": []}"#.utf8).write(to: file)
        #expect(throws: Report.ReadError.version(1)) { try Report.read(file) }
    }

    /// An installer waits for the report of the Burn it installs, which may be of another shape than its own.
    @Test(arguments: [(#"{"version": 3, "tools": "of another shape"}"#, true), (#"{"version": 9}"#, true), ("half a repo", false)])
    func knowsAReportItCantRead(_ said: String, isWritten: Bool) throws {
        let file = scratchHome().appending(path: "report.json")
        #expect(!Report.isWritten(file))
        try Data(said.utf8).write(to: file)
        #expect(Report.isWritten(file) == isWritten && (try? Report.read(file)) == nil)
    }
}
