// The fakes SetupTests runs Setup against: launchd, the Mac and a throwaway home. Nothing here touches the real ones.
import BurnCore
@testable import BurnControl
import Foundation
import os
import Testing

private let golden = try? Report.read(URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../../web/samples/report.json").standardized)

struct Killed: Error {}

/// launchd as it behaves: a job runs its plist's program; the service writes its files at start and each pause unless
/// its build is silent; a removed job leaves them; a login loads every RunAtLoad plist in LaunchAgents.
final class FakeLaunchd: Launchd {
    struct State {
        var programs: [String: String] = [:], pids: [String: Int32] = [:], next: Int32 = 100, loads: [String] = []
        var busy = false, silent: Set<String> = [], byHand: [String: [Int32]] = [:]
        /// Revisions whose report is of a shape this build can't read.
        var foreign: Set<String> = []
        /// Revisions whose service can't read config.json.
        var unreading: Set<String> = []
        /// Revisions whose menu app ends as soon as it starts.
        var crashing: Set<String> = []
        /// Revisions whose service launchd refuses, labels whose removal fails, a file written as the service stops.
        var refuse: Set<String> = [], stuck: Set<String> = [], marker: URL?
        /// A menu app opened by hand that won't quit, and the installed revision under which launchd can't tell.
        var stubborn = false, unknownIn: String?
        /// The label launchd can't tell about once it was asked to remove it, and how long each lookup takes.
        var unknownOnceRemoved: String?, lookup: Duration = .zero, elapsed: Duration = .zero
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let home: URL
    init(home: URL) { self.home = home }

    func values(_ file: URL) -> [String: Any] { NSDictionary(contentsOf: file) as? [String: Any] ?? [:] }
    func load(_ plist: URL) throws {
        let values = values(plist)
        let label = values["Label"] as? String ?? "", program = (values["ProgramArguments"] as? [String])?.first ?? ""
        let revision = Build.read(home.appending(path: "Applications/Burn.app"))?.revision ?? ""
        try state.withLock { s in
            let refused = label == Setup.serviceLabel && s.refuse.contains(revision)
            guard !label.isEmpty, s.programs[label] == nil, !refused else {
                throw CocoaError(.fileWriteFileExists)
            }
            (s.programs[label], s.next) = (program, s.next + 1)
            if label != Setup.appLabel || !s.crashing.contains(revision) { s.pids[label] = s.next }
            s.loads.append(label)
        }
        if label == Setup.serviceLabel { tick() }
    }
    func remove(_ label: String) throws {
        let marker = try state.withLock { s in
            if s.stuck.contains(label) { throw CocoaError(.fileWriteNoPermission) }
            if s.unknownOnceRemoved == label { s.unknownIn = Build.read(home.appending(path: "Applications/Burn.app"))?.revision }
            (s.programs[label], s.pids[label]) = (nil, nil)
            return label == Setup.serviceLabel ? s.marker : nil
        }
        try marker.map { try Data().write(to: $0) }
    }
    func job(_ label: String) throws -> LaunchdJob? {
        let revision = Build.read(home.appending(path: "Applications/Burn.app"))?.revision
        return try state.withLock { s in
            s.elapsed += s.lookup
            if s.unknownIn != nil, s.unknownIn == revision { throw Refusals.unknown(label) }
            return s.programs[label].map { LaunchdJob(program: $0, pid: s.pids[label]) }
        }
    }
    /// Quit from its own menu: launchd keeps the job.
    func quitMenu() { state.withLock { $0.pids[Setup.appLabel] = nil } }
    var menuRuns: Bool { state.withLock { $0.pids[Setup.appLabel] != nil } }
    var loads: [String] { state.withLock { $0.loads } }
    func busy(_ busy: Bool) {
        state.withLock { $0.busy = busy }
        tick()
    }
    func tick() {
        let paths = BurnPaths(home: home)
        let now = state.withLock { $0 }
        guard now.pids[Setup.serviceLabel] != nil, let build = Build.read(home.appending(path: "Applications/Burn.app")),
              !now.silent.contains(build.revision), var report = golden else { return }
        try? FileManager.default.createDirectory(atPath: paths.data.path + "/control", withIntermediateDirectories: true)
        let word = now.unreading.contains(build.revision) ? "failed" : "watching"
        try? Data(#"{"state":"\#(word)","busy":\#(now.busy)}"#.utf8).write(to: paths.status, options: .atomic)
        report.writtenAt = Date()
        if now.foreign.contains(build.revision) {
            try? Data(#"{"version": 9}"#.utf8).write(to: paths.report, options: .atomic)
        } else { try? report.write(paths.report) }
    }
    func logout() { state.withLock { s in (s.programs, s.pids) = ([:], [:]) } }
    func login() {
        let folder = home.appending(path: "Library/LaunchAgents")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where values(file)["RunAtLoad"] as? Bool == true { try? load(file) }
    }
}

/// The Mac around Setup. `processes` leaves out `me`, as the Mac's does. A kill refuses the `killAt`th change and every
/// one after it, so even a cleanup after it changes nothing.
final class FakeMachine: SetupMachine {
    struct State {
        var killAt = Int.max, killOn: String?, changes: [String] = [], opened = 0, adopted: [String] = []
        /// The `nth` change named `what` fails as a full disk would.
        var fail: (what: String, nth: ClosedRange<Int>)?, logins: [Tool: Logins]? = [:], refuseAdopt: Set<String> = []
        /// The pauses before the service has looked for logins, and what runs as the menu app is asked to quit.
        var looksAfter = 0, quitting: (@Sendable () -> Void)?
        /// The changes a signal could have ended the run at.
        var interruptible = true, exposed: [String] = []
        /// What runs before each change.
        var changing: (@Sendable () -> Void)?
    }
    static let me: Int32 = 7
    let state: OSAllocatedUnfairLock<State>
    let launchd: FakeLaunchd
    init(_ launchd: FakeLaunchd, _ initial: State) { (self.launchd, state) = (launchd, .init(initialState: initial)) }
    func processes(running program: URL) -> [Int32] {
        let jobs = launchd.state.withLock { s in s.pids.filter { s.programs[$0.key] == program.path }.map(\.value) }
        return (jobs + launchd.state.withLock { $0.byHand[program.path] ?? [] }).filter { $0 != Self.me }
    }
    func alive(_ pid: Int32) -> Bool {
        launchd.state.withLock { $0.pids.values.contains(pid) || $0.byHand.values.contains { $0.contains(pid) } }
    }
    func verify(_ app: URL) throws {
        if FileManager.default.fileExists(atPath: app.appending(path: "Contents/unsigned").path) { throw Refusals.unsigned }
    }
    func requirement(_ app: URL) -> String? {
        try? String(contentsOf: app.appending(path: "Contents/requirement"), encoding: .utf8)
    }
    func quit(_ pid: Int32) {
        state.withLock { $0.quitting }?()
        launchd.state.withLock { s in
            for key in s.byHand.keys where !s.stubborn { s.byHand[key]?.removeAll { $0 == pid } }
        }
    }
    func open(_ app: URL) {
        state.withLock { $0.opened += 1 }
        launchd.state.withLock { $0.byHand[app.appending(path: "Contents/MacOS/BurnApp").path] = [55] }
    }
    func pause(_ duration: Duration) {
        state.withLock { $0.looksAfter -= 1 }
        launchd.state.withLock { $0.elapsed += duration }
        launchd.tick()
    }
    var elapsed: Duration { launchd.state.withLock { $0.elapsed } }
    func interruptible(_ on: Bool) { state.withLock { $0.interruptible = on } }
    func logins(through service: URL) -> [Tool: Logins]? { state.withLock { $0.looksAfter > 0 ? nil : $0.logins } }
    func adopt(_ tool: Tool, id: String, through service: URL) -> Bool {
        state.withLock { s in
            s.adopted.append(id)
            guard !s.refuseAdopt.contains(id), let had = s.logins?[tool] else { return false }
            s.logins?[tool] = Logins(enrolled: true, found: had.found.filter { $0 != id })
            return true
        }
    }
    func willChange(_ what: String) throws {
        state.withLock { $0.changing }?()
        try state.withLock { s in
            s.changes.append(what)
            if s.interruptible { s.exposed.append(what) }
            if what == s.killOn, s.killAt == .max { s.killAt = s.changes.count }
            if s.changes.count >= s.killAt { throw Killed() }
            if let fail = s.fail, fail.what == what, fail.nth.contains(s.changes.filter({ $0 == what }).count) {
                throw POSIXError(.ENOSPC)
            }
        }
    }
    var changes: Int { state.withLock { $0.changes.count } }
}

struct Home {
    let root: URL, launchd: FakeLaunchd
    init() {
        let root = FileManager.default.temporaryDirectory.appending(path: "setup-\(UUID().uuidString)")
        (self.root, launchd) = (root, FakeLaunchd(home: root))
    }
    var paths: BurnPaths { BurnPaths(home: root) }
    var config: URL { root.appending(path: "Library/Application Support/Burn/accounts/config.json") }
    var installed: URL { root.appending(path: "Applications/Burn.app") }
    var brew: URL { root.appending(path: "brew/Burn.app") }
    var staged: URL { paths.staging.appending(path: "Burn.app") }
    var current: Build? { Build.read(installed) }
    var loaded: [String] {
        let programs = launchd.state.withLock { $0.programs }
        return (Setup.jobs + [Setup.updateLabel]).filter { programs[$0] != nil }
    }
    var menu: URL { installed.appending(path: "Contents/MacOS/BurnApp") }
    var menuOpen: Bool { !machine().processes(running: menu).isEmpty }
    var applications: [String]? { try? FileManager.default.contentsOfDirectory(atPath: root.path + "/Applications") }

    /// A Burn.app in the throwaway home, brew's copy unless `at` says; revision "" is an old unstamped owner install.
    @discardableResult
    func build(_ revision: String, channel: String = "brew", at place: URL? = nil, id: String = "dev.burn.app",
               requirement: String? = nil, unsigned: Bool = false) throws -> URL {
        let app = place ?? brew, contents = (place ?? brew).appending(path: "Contents")
        try? FileManager.default.removeItem(at: app)
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": id]
        if !revision.isEmpty { info.merge(["CFBundleShortVersionString": "1.0", "BurnRevision": revision, "BurnChannel": channel]) { $1 } }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try requirement?.write(to: contents.appending(path: "requirement"), atomically: true, encoding: .utf8)
        if unsigned { try Data().write(to: contents.appending(path: "unsigned")) }
        return app
    }
    func owner(_ revision: String, requirement: String = "R") throws -> URL {
        try build(revision, channel: "owner", at: root.appending(path: "owner/Burn.app"), requirement: requirement)
    }
    func machine(_ state: FakeMachine.State = .init()) -> FakeMachine { FakeMachine(launchd, state) }
    func setup(_ candidate: URL? = nil, _ machine: FakeMachine? = nil) -> Setup {
        Setup(home: root, candidate: candidate ?? brew, launchd: launchd, machine: machine ?? self.machine())
    }
    func record() throws -> SetupRecord { try SetupRecord.read(paths.data.appending(path: "setup.json")) }
    func config(_ object: [String: Any]) throws {
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: config)
    }
    func readConfig() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
    }
    func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    /// What an upgrade to brew's copy leaves when it is killed before its first rename.
    func pend() throws {
        let setup = setup()
        var record = try record()
        record.pending = Pending(build: try #require(Build.read(brew)), hadApp: true, files: Setup.jobs,
                                 loaded: Setup.jobs, menuOpen: false)
        try setup.save(record)
    }
}

func refusal(_ body: () throws -> Any) -> SetupRefusal? {
    do { _ = try body(); return nil } catch { return (error as? SetupRefusal) ?? Refusals.step(error) }
}
