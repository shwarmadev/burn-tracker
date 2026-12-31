// The readings computers on the same accounts tell each other, so each works its numbers out from all of them and they
// agree. One that names another in `other_computers` runs `burn share-readings` on it, a page at a time each way, until both
// hold the same. What was heard waits in one folder for the service, the only one that writes the store.
import BurnCore
import Foundation

/// What two computers say to each other, the same either way.
private struct ReadingTalk: Codable {
    var format = ReadingRows.format
    /// Who says it.
    let from: String
    /// The Antigravity weeks it read itself.
    var weeks: [QuotaWeek] = []
    /// What each hour of its readings comes to.
    var digests: [Int: String] = [:]
    /// Some the other lacks.
    var rows = ReadingRows()
    /// Asked: only hours before this one are wanted. Answered: where to go on from, with nothing left at 0.
    var before = 0
}

struct SharedReadings: Sendable {
    /// More pages than two computers that never met need. Full, it takes no more until the service has read some.
    static let mostWaiting = 64

    private struct Full: Error, CustomStringConvertible { let description = "too many wait to be read" }

    let paths: BurnPaths

    private var folder: URL { paths.control.appending(path: "readings", directoryHint: .isDirectory) }
    private var me: String { ComputerID.of(paths.control) }

    static func ask(_ computer: OtherComputer) -> OtherComputer.Ask { computer.asking("share-readings") }

    /// Tells `host` what it lacks and hears what this one lacks. False when something cut it short: the next time goes on
    /// from there.
    func exchange(with host: String, now: Date, through ask: OtherComputer.Ask) async -> Bool {
        guard let log = try? ReadingLog(paths, now: now) else { return false }
        var mine = ReadingTalk(from: me, weeks: log.weeks), wanted = Int.max, mayTell: Int? = .max
        func answer() async -> ReadingTalk? {
            guard let told = try? JSONEncoder().encode(mine), case .said(let data) = await ask(host, told),
                  let talk = Self.talk(data), talk.from != me else { return nil }
            return talk
        }
        guard let theirs = await answer() else { return false }
        let shared = log.shared(with: theirs.weeks)
        mine.digests = shared.digests
        guard mine.digests != theirs.digests else { return true }
        while wanted > 0 || mayTell != nil {
            let page = shared.page(lackedBy: theirs.digests, before: mayTell ?? 0)
            (mine.rows, mine.before) = (page.rows, wanted)
            guard let said = await answer() else { return false }
            // Always further back, so it ends.
            guard !Task.isCancelled, said.before < max(wanted, 1), (try? keep(said.rows)) != nil else { return false }
            (wanted, mayTell) = (max(0, said.before), page.before)
        }
        return true
    }

    /// `burn share-readings`: 0 taken and answered, 1 not this time. Never 2 (see `OtherComputer.asking`).
    func answer(stdin: FileHandle = .standardInput, stdout: FileHandle = .standardOutput, now: Date = .now) -> Int32 {
        func refuse(_ why: String) -> Int32 {
            FileHandle.standardError.write(Data("burn share-readings: \(why)\n".utf8))
            return 1
        }
        guard let data = try? stdin.read(upToCount: OtherComputer.maxBytes + 1), let theirs = Self.talk(data) else {
            return refuse("expected another computer's readings as JSON on stdin")
        }
        guard theirs.from != me else { return refuse("this is the same computer") }
        do {
            let log = try ReadingLog(paths, now: now), shared = log.shared(with: theirs.weeks)
            try keep(theirs.rows)
            let page = shared.page(lackedBy: theirs.digests, before: theirs.before)
            let mine = ReadingTalk(from: me, weeks: log.weeks, digests: shared.digests, rows: page.rows, before: page.before ?? 0)
            try stdout.write(contentsOf: JSONEncoder().encode(mine))
            return 0
        } catch { return refuse("\(error)") }
    }

    /// What was heard since the service last took any, and the files it is in. One that can't be read is let go of.
    func waiting() -> [(file: URL, rows: ReadingRows)] {
        files.compactMap { file in
            guard let rows = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(ReadingRows.self, from: $0) }) else {
                remove([file])
                return nil
            }
            return (file, rows)
        }
    }

    func remove(_ files: [URL]) { for file in files { try? FileManager.default.removeItem(at: file) } }

    private func keep(_ rows: ReadingRows) throws {
        guard !rows.isEmpty else { return }
        guard files.count < Self.mostWaiting else { throw Full() }
        // Named by what it says: the same page again takes no more room.
        try PrivateAtomicFile.write(JSONEncoder().encode(rows), to: folder.appending(path: "\(rows.digest).json"))
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    private static func talk(_ data: Data) -> ReadingTalk? {
        guard data.count <= OtherComputer.maxBytes, let talk = try? JSONDecoder().decode(ReadingTalk.self, from: data),
              talk.format == ReadingRows.format else { return nil }
        return talk
    }
}
