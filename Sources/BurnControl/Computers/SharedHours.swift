// The hours computers on the same accounts tell each other, so what work costs counts all of it. One that names another in
// `other_computers` runs `burn share` on it: what it knows goes in and what the other knows comes out, so one of the two
// naming the other is enough, and computers that both know a third hear of its work through it.
import BurnCore
import CryptoKit
import Foundation

/// Which computer this is: the same after a restart, another on every computer, and nothing that names it.
enum ComputerID {
    /// Told by the hardware, not a saved file, since moving to a new Mac copies files. By folder too, as each user of one
    /// computer has their own Burn. No other Burn takes the word of one that can't tell who it is.
    static func of(_ folder: URL) -> String {
        var hardware = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 5, tv_nsec: 0)
        guard gethostuuid(&hardware, &wait) == 0 else { return "unknown" }
        return digest(Data(hardware) + Data(folder.path.utf8))
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

struct SharedHours: Sendable {
    /// A computer not heard from for this long is gone, and the others count without it.
    static let forgotten: TimeInterval = 7 * 86_400
    /// A running service writes its own every few minutes. Older ones are of one that stopped, and say nothing of today.
    static let current: TimeInterval = 86_400

    let folder: URL, me: String

    init(folder: URL) { (self.folder, me) = (folder, ComputerID.of(folder)) }

    /// This computer's own, as last written.
    var mine: URL { folder.appending(path: "hours.json") }
    /// What `host` answered. Each has its own file, so a host no longer named counts no more, however late it answers. Told
    /// by a digest, as a host can be too long for a file name.
    func answered(by host: String) -> URL { folder.appending(path: "hours-\(ComputerID.digest(Data(host.utf8))).json") }
    /// What a computer that asked this one left. One too old to say who it is shares a file with any other such.
    func told(by computer: String?) -> URL { folder.appending(path: "hours-told\(computer.map { "-\($0)" } ?? "").json") }

    static func ask(_ computer: OtherComputer) -> OtherComputer.Ask { computer.asking("share") { ToldHours($0) != nil } }

    /// `burn share`: 0 taken and answered, 1 not this time or not another Burn's hours. Never 2 (see `OtherComputer.asking`). `hosts` are
    /// those named here, nil when the settings can't be read.
    func answer(hosts: [String]?, stdin: FileHandle = .standardInput, stdout: FileHandle = .standardOutput, now: Date = .now) -> Int32 {
        func refuse(_ why: String) -> Int32 {
            FileHandle.standardError.write(Data("burn share: \(why)\n".utf8))
            return 1
        }
        guard let data = try? stdin.read(upToCount: OtherComputer.maxBytes + 1), let said = ToldHours(data) else {
            return refuse("expected another computer's logged hours as JSON on stdin")
        }
        guard said.from != me else { return refuse("this is the same computer") }
        do {
            // Kept even with nothing to answer: the service writes its own once it knows of another computer.
            try PrivateAtomicFile.write(data, to: told(by: said.from))
            guard let hosts else { return refuse("the settings can't be read") }
            guard case .known(let own)? = (try? Data(contentsOf: mine)).flatMap(ToldHours.init), let at = own.at,
                  now.timeIntervalSince(at) < Self.current else { return refuse("this computer's own aren't ready") }
            try stdout.write(contentsOf: JSONEncoder().encode(telling(said.from, own: own, hosts: hosts, now: now)))
            return 0
        } catch { return refuse("could not save them") }
    }

    /// What this computer tells `peer`: its own, and what every other told it. Not what `peer` said itself, so a computer
    /// neither names any more is let go of instead of passed back and forth.
    func telling(_ peer: String?, own: KnownHours, hosts: [String], now: Date) -> KnownHours {
        var known = own
        for said in heard(hosts, now: now) where peer == nil || said.told?.from != peer {
            if case .known(let other) = said.told { known.take(other, heard: said.at, oldest: now - Self.forgotten) } else { known.missesWork() }
        }
        return known
    }

    /// Who `host` said it is, when it last answered.
    func computer(at host: String) -> String? { (try? Data(contentsOf: answered(by: host))).flatMap(ToldHours.init)?.from }

    /// When `host` last answered. Nil when it never did, or not for so long that its answer was let go of.
    func lastAnswer(from host: String) -> Date? { written(answered(by: host)) }

    /// All the other computers' work, as last heard: from the hosts named here and from those that asked. Nil when none was
    /// heard, or not for too long.
    func others(hosts: [String], now: Date) -> OtherLogs? {
        let heard = heard(hosts, now: now)
        // Only to take the rest in: its own hours are asked of the store.
        var known = KnownHours(from: me, own: LoggedHours(), at: now)
        for said in heard {
            switch said.told {
            case .older: return .older
            case .newer: return .newer
            case .known(let other):
                known.take(other, heard: said.at, oldest: now - Self.forgotten)
            case nil: known.missesWork()
            }
        }
        return known.isWhole ? known.others.map(OtherLogs.hours) : .unreadable
    }

    /// The format each of the other computers shares readings in, by the newest word of those that told this one something.
    func readings(hosts: [String], now: Date) -> [Int] {
        heard(hosts, now: now).compactMap { if case .known(let said) = $0.told { said.readings } else { nil } }
    }

    /// The newest word of each computer that told this one something itself; nil for one that can't be read back.
    private func heard(_ hosts: [String], now: Date) -> [(told: ToldHours?, at: Date)] {
        let left = files.filter { $0.lastPathComponent.hasPrefix("hours-told") }
        let all: [(told: ToldHours?, at: Date)] = (hosts.map(answered) + left).compactMap { file in
            guard let at = written(file), now.timeIntervalSince(at) < Self.forgotten else { return nil }
            return ((try? Data(contentsOf: file)).flatMap(ToldHours.init), at)
        }
        return all.filter { said in
            guard let from = said.told?.from else { return true }
            return !all.contains { $0.told?.from == from && $0.at > said.at }
        }
    }

    /// Lets go of what nobody wrote for so long that it no longer counts, this computer's own included.
    func prune(now: Date) {
        for file in files {
            guard let at = written(file), now.timeIntervalSince(at) >= Self.forgotten else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("hours") && $0.pathExtension == "json" }
    }

    private func written(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }
}
