// `burn setup`: installs, upgrades and removes ~/Applications/Burn.app and its LaunchAgents, for a person, an `owner`
// build's `--app` and self-update alike. One transaction: `look()` reads everything first and every refusal it can know
// comes from it; the plan is saved before anything stops; `stop()` is the one gate; the swap is two renames through
// Burn's own folder, so Applications only ever holds a whole Burn.app; `pending` lets the next run finish or put back a
// killed one.
import BurnAccounts
import BurnCore
import BurnProfile
import Darwin
import Foundation

public struct SetupResult: Equatable, Sendable {
    public enum Kind: String, Sendable { case installed, upgraded, upToDate }
    public let kind: Kind
    public let build: Build
    /// What only a person can do next, each with its command.
    public let left: [String]
}

public struct Removal: Equatable, Sendable {
    public let warning: String?
    /// What could not be removed, or could not be proven gone.
    public let stayed: [String]
}

/// Everything a run decides from, read before it changes anything.
struct Situation {
    var record: SetupRecord
    /// The app in Applications, where anything not Burn's was refused, and the one a run set aside. Nil when absent.
    var installed: Build?, previous: Build?
    /// The jobs loaded, and the jobs with a file, whatever it holds: setup only ever writes its own definition.
    var loaded: [String], files: [String]
    /// A menu app opened by hand, not by its job.
    var menuOpen: Bool
    var config: URL, configPresent: Bool, configReadable: Bool

    /// An `owner` build is installed, previous, or on either side of an unfinished run.
    var owner: Bool {
        [installed, previous, record.pending?.build].contains { $0?.owner == true }
    }
}

public struct Setup: Sendable {
    public static let serviceLabel = "dev.burn.control"
    public static let appLabel = "dev.burn.app"
    public static let updateLabel = "dev.burn.setup"
    static let jobs = [serviceLabel, appLabel]
    /// In seconds: launchd kills a service that takes longer than this to stop, and setup waits longer still.
    static let exitTimeOut = 60, patience = 75

    let home: URL
    let paths: BurnPaths
    /// The build `burn setup` installs when no `--app` is given: the bundle the command runs from.
    let candidate: URL
    let launchd: any Launchd
    let machine: any SetupMachine
    /// The bundle identifier compiled into this program: its own builds carry it.
    let identifier = BuildProfile.bundleIdentifier

    public init(home: URL, candidate: URL, launchd: any Launchd, machine: any SetupMachine) {
        (self.home, self.candidate, self.launchd, self.machine) = (home, candidate, launchd, machine)
        paths = BurnPaths(home: home)
    }

    var applications: URL { home.appending(path: "Applications", directoryHint: .isDirectory) }
    public var installed: URL { applications.appending(path: "Burn.app", directoryHint: .isDirectory) }
    /// Burn's own folder for whatever is half-done: a copy being made, the app set aside, one being thrown away.
    var work: URL { paths.data.appending(path: "setup", directoryHint: .isDirectory) }
    var incoming: URL { work.appending(path: "new", directoryHint: .isDirectory) }
    var previous: URL { work.appending(path: "previous", directoryHint: .isDirectory) }
    var service: URL { installed.appending(path: "Contents/MacOS/burn-control") }
    var menu: URL { installed.appending(path: "Contents/MacOS/BurnApp") }
    var staged: URL { paths.staging.appending(path: "Burn.app", directoryHint: .isDirectory) }
    var recordFile: URL { paths.data.appending(path: "setup.json") }
    var setupLock: URL { paths.data.appending(path: "setup.lock") }
    func plist(_ label: String) -> URL { home.appending(path: "Library/LaunchAgents/\(label).plist") }

    /// First setup or reinstall (no app or no config.json): watch-only, then start, then the logins found are added.
    /// Otherwise an upgrade that leaves powers alone, and accounts too once a first setup has added every login found.
    /// `automatic` is the self-update job.
    public func run(app: URL? = nil, automatic: Bool = false) throws -> SetupResult {
        let lock = try holdSetupLock()
        defer { lock.release() }
        let seen = try look()
        let source = (app ?? candidate).resolvingSymlinksInPath()
        guard let build = Build.read(source), build.stamped, build.identifier == identifier else {
            throw Refusals.notABuild(source)
        }
        try mayAct(seen, as: build)
        if !seen.configReadable { throw Refusals.configUnreadable }
        machine.interruptible(false)
        defer { machine.interruptible(true) }
        let now = try recover(seen)
        if automatic {
            guard now.record.failed != build else { throw Refusals.failedBefore }
            let brew = now.record.brewCopy.flatMap { Build.read(URL(fileURLWithPath: $0)) }
            guard brew == build else { throw Refusals.stale }
        }
        // The person's last choice: brew's build, or with `--app` one that brew's never replaces by itself. The update
        // job and the installed app's own setup choose nothing.
        let chooses = app != nil || (!automatic && source.path != installed.resolvingSymlinksInPath().path)
        let brewCopy = !chooses ? now.record.brewCopy : app == nil && build.channel == "brew" ? candidate.path : nil
        let current = now.installed
        let first = current == nil || !now.configPresent
        var record = now.record
        // Decided once, before anything changes: this run writes config.json, so the next can't tell from that.
        if first, record.adding != true {
            record.adding = true
            try save(record)
        }
        // Only a run by hand adds logins: by the time of an update, the login on the Mac may be another account's.
        let adding = record.adding == true && !automatic
        if current == build, !first, upToDate() {
            record.brewCopy = brewCopy
            if record != now.record { try save(record) }
            if adding { try addFound(record) }
            return SetupResult(kind: .upToDate, build: build, left: adding ? left() : [])
        }
        try stage(source, as: build, over: current, record: record)
        record.pending = Pending(build: build, hadApp: current != nil, files: now.files, loaded: now.loaded,
                                 menuOpen: now.menuOpen)
        try save(record)
        let done = SetupRecord(brewCopy: brewCopy, adding: record.adding)
        let mustRead = current != nil && !cannotRead()
        let reserved: [ApplicationLock]
        do { reserved = try stop(lenient: false) } catch {
            throw Refusals.step(error).now((try? settle(record))
                ?? "The app was not replaced, but what ran before could not be started: rerun burn setup.")
        }
        do {
            do {
                defer { reserved.forEach { $0.release() } }
                if first { try writeWatchOnly(now.config) }
                if current != nil { try rename(installed, to: previous) }
                try rename(incoming, to: installed)
            }
            for label in Self.jobs { try write(job(label), to: plist(label)) }
            let before = notes()
            for label in Self.jobs { try load(plist(label)) }
            guard healthy(report: true, menu: true, settings: mustRead, since: before) else { throw Refusals.unhealthy }
            try save(done)
        } catch {
            throw rollBack(record, after: error)
        }
        try? clearWork()
        if adding { try addFound(done) }
        return SetupResult(kind: first ? .installed : .upgraded, build: build, left: adding ? left() : [])
    }

    /// The service's own look at what brew brought. Copies a new build to staging, checks the copy and starts its
    /// `setup --automatic` as a job of its own, so stopping the service never stops its installer. The job's plist stays
    /// in staging, so no login replays it. False when there is nothing to start, or setup is running: setup works only
    /// under setup.lock, so while this holds it an earlier update job can be removed without cutting its work short.
    /// Throws when the copy could not be made or fails its check, so the service logs why.
    public func update() throws -> Bool {
        guard let lock = try? holdSetupLock() else { return false }
        defer { lock.release() }
        let seen = try look()
        guard seen.record.pending == nil, let copy = seen.record.brewCopy.map({ URL(fileURLWithPath: $0) }),
              let build = Build.read(copy), build.stamped, let current = seen.installed, build != current,
              seen.record.failed != build, (try? mayAct(seen, as: build)) != nil else { return false }
        try unload(Self.updateLabel)
        try discard(staged)
        try stage(copy, as: build, over: current, record: seen.record)
        try FileManager.default.createDirectory(at: paths.staging, withIntermediateDirectories: true)
        try rename(incoming, to: staged)
        let file = paths.staging.appending(path: "\(Self.updateLabel).plist")
        try write(job(Self.updateLabel), to: file)
        lock.release()
        try load(file)
        return true
    }

    /// Stops and removes both jobs, an update job, Burn's own Claude Code hook entry and the app. Never the data or
    /// account folder. Answers what could not be removed or proven gone. The app goes last, whole, and only when nothing
    /// else stayed: `burn uninstall` runs from it. After that only Burn's own folder is left, which brew's copy removes.
    public func uninstall() throws -> Removal {
        let lock = try holdSetupLock()
        defer { lock.release() }
        let seen = try look()
        try mayAct(seen, as: Build.read(candidate))
        guard try seen.installed != nil || !seen.files.isEmpty || present(work) || present(recordFile) else {
            throw Refusals.notInstalled
        }
        machine.interruptible(false)
        defer { machine.interruptible(true) }
        let now = try recover(seen)
        let reserved: [ApplicationLock]
        do { reserved = try stop(lenient: false) } catch {
            let runs = (try? start(now.loaded, menuOpen: now.menuOpen)) != nil
            throw Refusals.step(error).now(runs ? "Nothing was removed, and Burn is set up as it was."
                : "Nothing was removed, but Burn could not be started again: rerun burn setup.")
        }
        defer { reserved.forEach { $0.release() } }
        let updateEnded = (try? unload(Self.updateLabel)) != nil
        let helper = ClaudeHookInstallation.helper(in: installed)
        let settings = ClaudeHookInstallation.settingsFile(home: home)
        let warning: String? = switch try? ClaudeHookInstallation.edit(.remove, helper: helper, settings: settings) {
        case nil: "Burn's limit hook could not be removed from \(settings.path): remove the entry naming burn-claude."
        case .customised?: "Burn's limit hook in \(settings.path) was changed by hand, so it stays: remove it yourself."
        default: nil
        }
        let files = Self.jobs.map(plist) + [recordFile]
        // An update job that may still run keeps its program.
        if updateEnded { try? delete(paths.staging) }
        for file in files { try? unlink(file) }
        let jobs = (Self.jobs + [Self.updateLabel]).filter { (try? loaded($0)) != false }
        func stayed() -> [String] {
            (files + [paths.staging, work, installed]).filter { (try? present($0)) != false }.map(\.path) + jobs
        }
        if stayed() == [installed.path] {
            try? discard(installed)
            try? delete(work)
        }
        return Removal(warning: warning, stayed: stayed())
    }

    func holdSetupLock() throws -> ApplicationLock {
        do { return try ApplicationLock.acquire(at: setupLock) } catch is ApplicationLockError { throw Refusals.locked }
    }

    var accounts: AccountFolder { .resolve(home: home) }

    func accountFolder() throws -> URL {
        guard let url = accounts.url else { throw Refusals.accountFolder(accounts.refusal ?? "") }
        return url
    }

    /// Reads the record, the two bundles, the jobs and their files, and config.json, changing nothing.
    func look() throws -> Situation {
        let record = try SetupRecord.read(recordFile)
        if try kind(applications) == S_IFLNK { throw Refusals.notBurn(applications) }
        // Every swap is a rename, which works only within one volume, and a folder Burn can't write is known now.
        if nearest(applications).info.st_dev != nearest(work).info.st_dev { throw Refusals.otherVolume(applications) }
        for folder in [applications, plist(Self.appLabel).deletingLastPathComponent()]
        where access(nearest(folder).url.path, W_OK) != 0 { throw Refusals.notWritable(folder) }
        var loaded: [String] = [], files: [String] = []
        _ = try self.loaded(Self.updateLabel)
        for label in Self.jobs {
            if try self.loaded(label) { loaded.append(label) }
            guard let type = try kind(plist(label)) else { continue }
            guard type == S_IFREG else { throw Refusals.notAFile(plist(label)) }
            files.append(label)
        }
        let config = try accountFolder().appending(path: "config.json")
        let configPresent = try present(config)
        let app = Build.read(installed), burns = app?.stamped == true || app?.identifier == identifier
        if try present(installed), try kind(installed) != S_IFDIR || !burns { throw Refusals.notBurn(installed) }
        return Situation(record: record, installed: app, previous: Build.read(previous),
                         loaded: loaded, files: files, menuOpen: try !menusByHand().isEmpty, config: config,
                         configPresent: configPresent, configReadable: !configPresent || readPlainFile(config.resolvingSymlinksInPath().path) != nil)
    }

    /// Only an `owner` build acts where one is installed, set aside or part way through a run.
    func mayAct(_ seen: Situation, as program: Build?) throws {
        if seen.owner, program?.owner != true { throw Refusals.ownerBuild }
    }

    /// A copy that fails its check is recorded, so it is not tried again by itself. An `owner` build replaces another
    /// only when both carry the same signing requirement.
    func stage(_ source: URL, as build: Build, over current: Build?, record: SetupRecord) throws {
        try delete(incoming)
        for folder in [work, applications] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(at: source, to: incoming)
        let signed = Build.read(incoming) == build && (try? machine.verify(incoming)) != nil
        let same = current?.owner != true || machine.requirement(incoming) ?? "" == machine.requirement(installed)
        guard !signed || !same else { return }
        try? delete(incoming)
        guard !signed else { throw Refusals.requirement }
        var record = record
        record.failed = build
        try save(record)
        throw Refusals.unsigned
    }

    func menusByHand() throws -> [Int32] {
        let own = try loadedJob(Self.appLabel)?.pid
        return machine.processes(running: menu).filter { $0 != own }
    }

    /// The one gate. Refuses with nothing changed on what it can't tell, a process or lock with no job, a Claude switch
    /// or a service busy for `patience`. Then everything Burn runs is stopped, or, when that can't be finished, what ran
    /// is started again. No service can start until the caller releases the locks it answers. `lenient`: a status not
    /// yet written is idle.
    func stop(lenient: Bool) throws -> [ApplicationLock] {
        let ran = try Self.jobs.filter(loaded), menuOpen = try !menusByHand().isEmpty
        let folder = try accountFolder()
        let locks = [paths.lock, folder.appending(path: AppPaths.applicationLockName)]
        let marker = folder.appending(path: AppPaths.claudeSwitchJournalName)
        let job = try loadedJob(Self.serviceLabel)?.pid
        if let orphan = machine.processes(running: service).first(where: { $0 != job }) { throw Refusals.orphan(orphan) }
        if job == nil {
            for lock in locks {
                let held: Bool
                do { held = try ApplicationLock.isHeld(at: lock) } catch { throw Refusals.cantLock(lock, error) }
                if held { throw Refusals.lockHeld(lock) }
            }
        }
        if try present(marker) { throw Refusals.switchUnfinished }
        if let job, machine.alive(job), !waitFor({ lenient ? busy() != true : busy() == false }) { throw Refusals.busy }
        do {
            try unload(Self.serviceLabel)
            let reserved = try reserve(locks)
            do {
                // A switch that began meanwhile needs the service to finish it.
                if try present(marker) { throw Refusals.switchUnfinished }
                try stopMenu()
                return reserved
            } catch {
                reserved.forEach { $0.release() }
                throw error
            }
        } catch {
            try? start(ran, menuOpen: menuOpen)
            throw error
        }
    }

    /// Proves the stopped service gone by taking both its locks.
    func reserve(_ locks: [URL]) throws -> [ApplicationLock] {
        var reserved: [ApplicationLock] = [], refused: SetupRefusal?
        let gone = waitFor {
            guard machine.processes(running: service).isEmpty else { return false }
            reserved = []
            for lock in locks {
                do { reserved.append(try ApplicationLock.acquire(at: lock)) } catch {
                    reserved.forEach { $0.release() }
                    // Waiting only helps with a lock something holds.
                    if error as? ApplicationLockError != .alreadyRunning { refused = Refusals.cantLock(lock, error) }
                    return refused != nil
                }
            }
            return true
        }
        if let refused { throw refused }
        guard gone else {
            throw Refusals.stillRunning(machine.processes(running: service).map { "process \($0)" }
                                        + locks.filter { (try? ApplicationLock.isHeld(at: $0)) != false }.map(\.path))
        }
        return reserved
    }

    func stopMenu() throws {
        try unload(Self.appLabel)
        try menusByHand().forEach(machine.quit)
        var menus: [Int32]?
        let quit = waitFor {
            menus = try? menusByHand()
            return menus?.isEmpty == true
        }
        guard quit else { throw menus == nil ? Refusals.stopUnknown(Self.appLabel) : Refusals.menuAppStays }
    }

    func loaded(_ label: String) throws -> Bool { try loadedJob(label) != nil }

    /// This home's `label`, nil when it isn't loaded. launchd knows a job by its label alone, so one whose program is in
    /// neither this home's app nor its staged update is another copy's: refused, and never touched.
    func loadedJob(_ label: String) throws -> LaunchdJob? {
        guard let job = try launchd.job(label) else { return nil }
        guard [installed, staged].contains(where: { job.program.hasPrefix($0.path + "/") }) else {
            throw Refusals.anotherCopy(label, job.program)
        }
        return job
    }

    /// The one way a job is stopped. False when it was not loaded.
    @discardableResult
    func unload(_ label: String) throws -> Bool {
        guard let job = try loadedJob(label) else { return false }
        try machine.willChange("remove \(label)")
        try launchd.remove(label)
        var stays: Bool?
        let gone = waitFor {
            stays = try? loaded(label)
            return stays == false && !(job.pid.map(machine.alive) ?? false)
        }
        guard gone else { throw stays == nil ? Refusals.stopUnknown(label) : Refusals.stillLoaded(label) }
        return true
    }

    /// Settles what is installed before anything is decided. An unfinished run is finished or put back. With no plan,
    /// an app set aside is the installed one when Applications has none, record or not, and the old one otherwise.
    func recover(_ seen: Situation) throws -> Situation {
        guard try seen.record.pending != nil || present(work) else { return seen }
        _ = try settle(seen.record)
        if try !present(installed), try present(previous) { try rename(previous, to: installed) }
        try clearWork()
        return try look()
    }

    /// Once nothing set aside is needed. An app at `previous` is put back whenever Applications has none, so it leaves
    /// that name whole.
    func clearWork() throws {
        try discard(previous)
        try delete(work)
    }

    /// A delete takes many steps, so the bundle is renamed into Burn's folder first: only there is anything partial.
    func discard(_ app: URL) throws {
        guard try present(app) else { return }
        try delete(incoming)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try rename(app, to: incoming)
        try delete(incoming)
    }

    func rollBack(_ record: SetupRecord, after error: Error) -> SetupRefusal {
        let reason = Refusals.step(error)
        do {
            let now = try settle(record)
            try? clearWork()
            return reason.now(now, code: "rolled_back")
        } catch {
            return Refusals.step(error).now("So the previous app is not back yet: the rerun puts it back first. "
                                            + "What failed before that: \(reason.message)", code: "stuck")
        }
    }

    /// Ends `record`'s unfinished run: the renames back when there were any, then the plan's jobs and their files. A kill
    /// anywhere here leaves the plan, so it runs again.
    func settle(_ record: SetupRecord) throws -> String {
        guard let pending = record.pending else { return "" }
        let renamed = try present(previous) || (!pending.hadApp && present(installed))
        var record = record
        if renamed {
            // A build swapped in and not committed is recorded failed, in the write that still holds the plan, before
            // anything is put back. So a kill, a full disk or a reboot from here all end alike: it is not retried by
            // itself, and `burn setup` by hand still tries it. A run refused before its swap marks nothing.
            record.failed = pending.build
            try save(record)
            let reserved = try stop(lenient: true)
            defer { reserved.forEach { $0.release() } }
            if try present(installed) { try rename(installed, to: incoming) }
            if try present(previous) { try rename(previous, to: installed) }
        }
        for label in Self.jobs where try !loaded(label) {
            if (pending.files + pending.loaded).contains(label) {
                try write(job(label), to: plist(label))
            } else {
                try unlink(plist(label))
            }
        }
        let before = notes()
        try start(pending.loaded, menuOpen: pending.menuOpen && pending.hadApp)
        record.pending = nil
        try save(record)
        guard renamed else { return "The app was not replaced, and Burn is set up as it was." }
        guard pending.hadApp else { return "Nothing is installed." }
        let service = !pending.loaded.contains(Self.serviceLabel) ? "; its service was not running before"
            : healthy(report: false, menu: false, since: before) ? " and running" : " but its service is not running"
        return "The previous app is back\(service)."
    }

    /// Loads each job of `labels` that is not loaded, as Burn writes it, and proves them all loaded; opens the menu app
    /// if it was open.
    func start(_ labels: [String], menuOpen: Bool) throws {
        for label in labels where try !loaded(label) {
            try write(job(label), to: plist(label))
            try load(plist(label))
        }
        if let label = try labels.first(where: { try !loaded($0) }) { throw Refusals.notRestarted(label) }
        if menuOpen, try menusByHand().isEmpty { machine.open(installed) }
    }

    /// Up to date only with both job files as Burn writes them, both jobs running (a missing one is started, and a menu
    /// app that was quit is opened again) and the service writing status and a report this build reads.
    func upToDate() -> Bool {
        guard Self.jobs.allSatisfy({ (try? Data(contentsOf: plist($0)) == job($0)) == true }),
              (try? start(Self.jobs, menuOpen: false)) != nil, (try? reopenMenu()) != nil else { return false }
        return healthy(report: false, menu: true, since: notes()) && (try? Report.read(paths.report)) != nil
    }

    /// "Quit Burn" leaves its job loaded with nothing running, and launchd starts one only as it loads.
    func reopenMenu() throws {
        guard try !menuRuns() else { return }
        try unload(Self.appLabel)
        try load(plist(Self.appLabel))
    }

    func menuRuns() throws -> Bool {
        try loadedJob(Self.appLabel)?.pid.map(machine.alive) == true || !menusByHand().isEmpty
    }

    /// Which files status.json and report.json name right now: inode and modified time, nil when absent.
    func notes() -> [[Int]?] {
        [paths.status, paths.report].map { file in
            var info = stat()
            guard stat(file.path, &info) == 0 else { return nil }
            return [Int(info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
    }

    /// Healthy: three checks in a row, a second apart, with one live service pid, after status.json (and with `report`,
    /// report.json) changed since `before`, which only this service writes now. A new pid starts over. With `menu`, the
    /// menu app runs too: the page and the alerts are its. With `settings`, the service can read config.json: the one
    /// before it could, so an update that can't would leave Burn doing nothing.
    func healthy(report: Bool, menu: Bool, settings: Bool = false, since before: [[Int]?]) -> Bool {
        var start = before, owner: Int32?, streak = 0
        let deadline = machine.elapsed + .seconds(90)
        repeat {
            let pid = (try? loadedJob(Self.serviceLabel))?.pid.flatMap { machine.alive($0) ? $0 : nil }
            if let pid, let owner, pid != owner { start = notes() }
            owner = pid ?? owner
            let now = notes()
            let changed = now[0] != start[0] && busy() != nil
                && (!report || (now[1] != start[1] && Report.isWritten(paths.report)))
            let reads = !settings || !cannotRead()
            let shown = !menu || (try? menuRuns()) == true
            streak = pid != nil && changed && reads && shown ? streak + 1 : 0
            if streak == 3 { return true }
            machine.pause(.seconds(1))
        } while machine.elapsed < deadline
        return false
    }

    /// status.json's `busy`; nil when it can't be read.
    func busy() -> Bool? { status()["busy"] as? Bool }

    /// The service says it can't read config.json.
    func cannotRead() -> Bool { status()["state"] as? String == "failed" }

    func status() -> [String: Any] {
        let data = FileManager.default.contents(atPath: paths.status.path) ?? Data()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// True once `done`, asked twice a second for `patience`, however long each answer takes.
    func waitFor(_ done: () -> Bool) -> Bool {
        let deadline = machine.elapsed + .seconds(Self.patience)
        repeat { if done() { return true } else { machine.pause(.milliseconds(500)) } } while machine.elapsed < deadline
        return false
    }

    /// Each login found on the Mac, once the service has looked, added through the installed command one at a time. One
    /// that fails stays in `left`, and `record` says so until every one is in: the next run tries it again.
    func addFound(_ record: SetupRecord) throws {
        machine.interruptible(true)
        var logins: [Tool: Logins]?
        _ = waitFor {
            logins = machine.logins(through: service)
            return logins != nil
        }
        guard let logins else { return }
        var allIn = true
        for tool in [Tool.claude, .codex] {
            for id in logins[tool]?.found ?? [] {
                try machine.willChange("add \(id)")
                if !machine.adopt(tool, id: id, through: service) { allIn = false }
            }
        }
        guard allIn else { return }
        var record = record
        record.adding = nil
        try? save(record)
    }

    /// Accounts are the person's from now on. A record that can't be read stops nothing here: setup itself refuses it.
    public func stopAdding() throws {
        guard (try? SetupRecord.read(recordFile))?.adding == true else { return }
        let lock = try holdSetupLock()
        defer { lock.release() }
        var record = try SetupRecord.read(recordFile)
        record.adding = nil
        try save(record)
    }

    /// Worked out from the service's status each time, never remembered.
    func left() -> [String] {
        let open = "Open Burn from the menu bar"
        guard let logins = machine.logins(through: service) else {
            return ["Burn has not said which logins are on this Mac, so the sign-ins still needed are unknown: "
                + "rerun burn setup", open]
        }
        // Only a tool on this Mac can be signed in to. With neither here, both lines say what Burn is for.
        let onlyInstalled = logins.values.contains { $0.installed || $0.enrolled }
        return [Tool.claude, .codex].flatMap { tool -> [String] in
            let name = tool == .claude ? "Claude Code" : "Codex"
            let found = logins[tool] ?? Logins(enrolled: false, found: [])
            if !found.enrolled, found.found.isEmpty {
                // Each line is joined into one sentence, so none ends in a full stop.
                if let hidden = found.hidden { return [String(hidden.dropLast())] }
                if onlyInstalled, !found.installed { return [] }
                return ["Sign in to \(name): burn add \(tool.rawValue)"]
            }
            return found.found.map { "Add the \(name) login on this Mac: burn add \(tool.rawValue) --existing \($0)" }
        } + [open]
    }

    /// Every power off, every other byte kept, through the configuration lock the service and burn-control take.
    func writeWatchOnly(_ config: URL) throws {
        try machine.willChange("write \(config.lastPathComponent)")
        _ = try AccountFolder.create(home: home)
        let edits = ControlPower.allCases.flatMap(\.off).sorted { $0.key < $1.key }
        do { try ConfigurationStore(path: config).editText { _ in (edits, ()) } } catch ConfigurationStoreError.invalidDocument {
            throw Refusals.configUnreadable
        }
    }

    /// The plist of one of Burn's jobs.
    func job(_ label: String) throws -> Data {
        var values: [String: Any] = ["Label": label, "RunAtLoad": true]
        switch label {
        case Self.serviceLabel:
            let log = paths.output.path
            values.merge([
                "ProgramArguments": [service.path, "run"], "KeepAlive": true,
                // A stop lets work in flight finish before SIGKILL; a failed start retries a minute later.
                "ExitTimeOut": Self.exitTimeOut, "ThrottleInterval": 60,
                // Sign-in opens a browser and notifications post in the login session.
                "LimitLoadToSessionType": "Aqua", "StandardOutPath": log, "StandardErrorPath": log,
            ]) { $1 }
        case Self.appLabel: values.merge(["ProgramArguments": [menu.path], "LimitLoadToSessionType": "Aqua"]) { $1 }
        default:
            let update = staged.appending(path: "Contents/MacOS/burn-control").path
            values["ProgramArguments"] = [update, "setup", "--automatic"]
        }
        return try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    /// Writes only what differs, so putting back what is already there needs no permission.
    func write(_ data: Data, to file: URL) throws {
        let old = try? Data(contentsOf: file)
        guard old != data else { return }
        try machine.willChange("write \(file.lastPathComponent)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // An atomic write keeps the old file's permissions, so one that can't be read goes first.
        if old == nil { try unlink(file) }
        try data.write(to: file, options: .atomic)
    }

    func save(_ record: SetupRecord) throws { try write(JSONEncoder().encode(record), to: recordFile) }

    func rename(_ old: URL, to new: URL) throws {
        try machine.willChange("rename \(old.lastPathComponent)")
        if Darwin.rename(old.path, new.path) != 0 { throw Refusals.step(POSIXError(.init(rawValue: errno) ?? .EIO)) }
    }

    /// For every file that is not in Burn's own folder: never removes a folder, whatever has taken the file's place.
    func unlink(_ file: URL) throws {
        guard try present(file) else { return }
        try machine.willChange("unlink \(file.lastPathComponent)")
        if Darwin.unlink(file.path) != 0 { throw Refusals.step(POSIXError(.init(rawValue: errno) ?? .EIO)) }
    }

    /// For Burn's own folder only: removes whatever is there, with all it holds.
    func delete(_ file: URL) throws {
        guard try present(file) else { return }
        try machine.willChange("delete \(file.lastPathComponent)")
        try FileManager.default.removeItem(at: file)
    }

    /// A refused bootstrap is the build's failure to start, recorded as such.
    func load(_ plist: URL) throws {
        try machine.willChange("load \(plist.lastPathComponent)")
        do { try launchd.load(plist) } catch { throw Refusals.notStarted(plist.deletingPathExtension().lastPathComponent) }
    }
}
