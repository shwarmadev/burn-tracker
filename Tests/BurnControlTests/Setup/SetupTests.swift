// Setup against a fake Mac.
import BurnAccounts
import BurnCore
@testable import BurnControl
import BurnProfile
import Foundation
import os
import Testing

enum Scenario: CaseIterable { case first, upgrade, failedUpgrade }

/// The scenario up to its last run, then that run with its `k`th change killed. Answers how many changes it tried.
func killed(_ scenario: Scenario, at k: Int) throws -> (home: Home, changes: Int) {
    let home = Home()
    if scenario != .first {
        _ = try home.setup(home.build("a")).run()
        home.launchd.state.withLock { $0.byHand[home.menu.path] = [55] }
    }
    try home.build("b")
    if scenario == .failedUpgrade { home.launchd.state.withLock { $0.silent = ["b"] } }
    let machine = home.machine(.init(killAt: k))
    _ = try? home.setup(nil, machine).run()
    return (home, machine.changes)
}

@Suite struct SetupTests {
    /// `burn setup` and `burn version` name one version: the bundle's own.
    @Test func aBuildsReleaseIsItsBundlesVersion() throws {
        #expect(try Build.read(Home().build("a"))?.release == "1.0")
    }

    /// Killed at each change, then the recovery killed at each of its own: one whole build or none, as recorded.
    @Test(.serialized, arguments: Scenario.allCases) func aKillAnywhereIsPutRightByTheNextRun(scenario: Scenario) throws {
        let total = try killed(scenario, at: .max).changes
        #expect(total > 6)
        let allowed: [String?] = switch scenario { case .first: [nil, "b"]; case .upgrade: ["a", "b"]; default: ["a"] }
        for k in 1...total + 1 {
            for j in 1... {
                let home = try killed(scenario, at: k).home
                let recovery = home.machine(.init(killAt: j))
                let recovering = home.setup(nil, recovery)
                _ = try? recovering.recover(recovering.look())
                let finished = recovery.changes < j
                if !finished { _ = try home.setup().recover(home.setup().look()) }
                let at = "\(scenario) killed at \(k), recovery at \(j)"
                #expect(try home.record().pending == nil, "\(at)")
                // What ran before runs again from the recovery alone.
                #expect(scenario == .first || (home.loaded == Setup.jobs && home.menuOpen), "\(at)")
                #expect(allowed.contains(home.current?.revision) && !home.exists(home.setup().incoming), "\(at)")
                #expect(home.applications ?? [] == (home.current == nil ? [] : ["Burn.app"]), "\(at)")
                let rerun = refusal { try home.setup().run() }
                #expect(rerun?.code == (scenario == .failedUpgrade ? "rolled_back" : nil), "\(at)")
                #expect(home.current?.revision == (scenario == .failedUpgrade ? "a" : "b"), "\(at)")
                #expect(home.loaded == Setup.jobs && home.menuOpen, "\(at)")
                if finished { break }
            }
        }
    }

    /// Only adding the logins found, once Burn runs, may be cut short: the next run adds the rest.
    @Test func aSignalWaitsForTheWholeSwapAndForAnUninstall() throws {
        let home = Home(), logins = [Tool.claude: Logins(enrolled: false, found: ["a-1"])]
        for revision in ["a", "b", "c"] {
            if revision == "c" { home.launchd.state.withLock { $0.silent = ["c"] } }
            let machine = home.machine(.init(logins: logins))
            _ = try? home.setup(home.build(revision), machine).run()
            #expect(machine.changes > 6)
            #expect(machine.state.withLock { $0.exposed } == (revision == "a" ? ["add a-1", "write setup.json"] : []), "\(revision)")
        }
        let machine = home.machine()
        _ = try home.setup(nil, machine).uninstall()
        #expect(machine.changes > 3 && machine.state.withLock { $0.exposed.isEmpty })

        // An install cut short as it adds logins, taken up again.
        let again = Home()
        #expect(throws: Killed.self) {
            try again.setup(again.build("a"), again.machine(.init(killOn: "add a-1", logins: logins))).run()
        }
        let resumed = again.machine(.init(logins: logins))
        #expect(try again.setup(nil, resumed).run().kind == .upToDate)
        #expect(resumed.state.withLock { $0.exposed } == ["add a-1", "write setup.json"])
    }

    /// While neither build is in place, in an update and in its rollback, no service or menu app can start.
    @Test func bothLocksAreHeldWhileNoAppIsInPlace() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        for revision in ["b", "c"] {
            if revision == "c" { home.launchd.state.withLock { $0.silent = ["c"] } }
            let held = OSAllocatedUnfairLock(initialState: [Bool]())
            let locks = [home.paths.lock, home.config.deletingLastPathComponent()
                .appending(path: AppPaths.applicationLockName)]
            let machine = home.machine(.init(changing: {
                guard !home.exists(home.installed) else { return }
                held.withLock { $0.append(locks.allSatisfy { (try? ApplicationLock.isHeld(at: $0)) == true }) }
            }))
            _ = try? home.setup(home.build(revision), machine).run()
            #expect(held.withLock { $0 } == (revision == "b" ? [true] : [true, true]), "\(revision)")
        }
        #expect(home.current?.revision == "b")
    }

    /// Read, never raised: a signal delivered late would end this process. `SIG_IGN` would reach the tools Setup runs.
    @Test func theMacHandlesSignalsWhileHeld() {
        func handled() -> [Bool] {
            [SIGINT, SIGTERM, SIGHUP].map { name in
                var action = sigaction()
                sigaction(name, nil, &action)
                return ![0, 1].contains(unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self))
            }
        }
        Mac().interruptible(false)
        #expect(handled() == [true, true, true])
        Mac().interruptible(true)
        #expect(handled() == [false, false, false])
    }

    /// Each lookup may take 20 seconds, which counts, and a job launchd can't tell about isn't one that stays.
    @Test func aStopThatCantBeSeenEndsOnTimeAndSaysSo() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        home.launchd.state.withLock { ($0.lookup, $0.unknownOnceRemoved) = (.seconds(20), Setup.serviceLabel) }
        let setup = home.setup(), before = setup.machine.elapsed
        let refused = refusal { try setup.unload(Setup.serviceLabel) }
        #expect(refused?.code == "unknown_state" && refused?.message.contains("whether dev.burn.control stopped") == true)
        #expect(setup.machine.elapsed - before < .seconds(Setup.patience + 2 * 20 + 1))
    }

    @Test func aMenuAppThatCantBeLookedAtIsNotOneThatStays() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let launchd = home.launchd
        launchd.state.withLock { $0.byHand[home.menu.path] = [55] }
        let machine = home.machine(.init(quitting: { launchd.state.withLock { $0.unknownIn = "a" } }))
        let refused = refusal { try home.setup(nil, machine).stop(lenient: false) }
        #expect(refused?.code == "unknown_state" && refused?.message.contains("whether dev.burn.app stopped") == true)
    }

    /// An unstamped bundle is an old owner install, upgraded keeping powers; with no config.json, watch-only.
    @Test func anOldOwnerInstallIsUpgradedAndItsSettingsKept() throws {
        let home = Home()
        try home.build("", at: home.installed, requirement: "R")
        try home.config(["usage_only": false, "automatic_resets": true, "paid_usage_allowed": true])
        let before = try Data(contentsOf: home.config), programs = home.root.path + "/Applications/Burn.app/Contents/MacOS/"
        home.launchd.state.withLock {
            $0.programs = [Setup.serviceLabel: programs + "burn-control", Setup.appLabel: programs + "BurnApp"]
        }
        #expect(try home.setup().run(app: home.owner("o1")).kind == .upgraded)
        #expect(try Data(contentsOf: home.config) == before && home.current?.revision == "o1")
        try FileManager.default.removeItem(at: home.config)
        #expect(try home.setup().run(app: home.owner("o1")).kind == .installed)
        #expect(try home.readConfig()["usage_only"] as? Bool == true)
        #expect(try home.readConfig()["paid_usage_allowed"] as? Bool == false)
    }

    /// Settings kept elsewhere, as a dotfiles folder does, are read and written through the link, which stays.
    @Test func aLinkedConfigIsUsedThroughItsLink() throws {
        let home = Home(), kept = home.root.appending(path: "kept.json")
        try home.config(["usage_only": false, "kept": 7])
        try FileManager.default.moveItem(at: home.config, to: kept)
        try FileManager.default.createSymbolicLink(at: home.config, withDestinationURL: kept)
        #expect(throws: Never.self) { try home.setup(home.build("a")).run() }
        let written = try home.readConfig()
        #expect(written["usage_only"] as? Bool == true && written["kept"] as? Int == 7)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: home.config.path) == kept.path)
    }

    /// The installed burn-control may uninstall itself; the Mac's process list never counts the caller.
    @Test func burnControlIsNotItsOwnOrphan() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        home.launchd.state.withLock { $0.byHand[home.setup().service.path] = [FakeMachine.me] }
        #expect(SetupCommand.uninstall(["uninstall", "--json"], home.setup()).code == "uninstalled")
        #expect(home.loaded.isEmpty && !home.exists(home.installed))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        #expect(proc_pidpath(getpid(), &path, UInt32(path.count)) > 0)
        #expect(!Mac().processes(running: URL(fileURLWithPath: String(cString: path))).contains(getpid()))
    }

    /// The owner rule is the incoming build's.
    @Test func onlyAnOwnerBuildSignedTheSameWayReplacesAnOwnerBuild() throws {
        let home = Home()
        _ = try home.setup().run(app: home.owner("o1"))
        let other = try home.build("b", at: home.root.appending(path: "elsewhere/Burn.app"))
        #expect(refusal { try home.setup().run(app: other) }?.code == "owner_build")
        #expect(refusal { try home.setup().run(app: home.owner("o2", requirement: "S")) }?.code == "requirement_differs")
        #expect(try home.setup().run(app: home.owner("o3")).kind == .upgraded)
        #expect(home.current?.revision == "o3")
    }

    /// Uninstall's arguments, a switch and a busy service all refuse before a recovery changes anything.
    @Test func aRecoveryThatMeetsASwitchOrABusyServiceLeavesItAllForTheNextRun() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        try home.pend()
        #expect(SetupCommand.uninstall(["uninstall", "--help", "--json"], home.setup()).code == "bad_usage")
        let marker = try #require(AccountFolder.resolve(home: home.root).url).appending(path: "claude-switch-journal.json")
        try Data().write(to: marker)
        let loads = home.launchd.loads
        #expect(refusal { try home.setup().run() }?.code == "switch_unfinished")
        try FileManager.default.removeItem(at: marker)
        home.launchd.busy(true)
        #expect(refusal { try home.setup().run() }?.code == "busy")
        #expect(try home.launchd.loads == loads && home.loaded == Setup.jobs && home.record().pending == nil)
        home.launchd.busy(false)
        #expect(try home.setup().run().kind == .upgraded && home.record().pending == nil)
    }

    /// A recovery that has to give up part way starts again what it stopped, and leaves its plan for the next run.
    @Test func aRecoveryThatGivesUpStartsWhatItStopped() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        let cut = home.machine(.init(killOn: "load \(Setup.appLabel).plist"))
        #expect(throws: (any Error).self) { try home.setup(nil, cut).run() }
        #expect(home.current?.revision == "b" && home.loaded == [Setup.serviceLabel])
        home.launchd.state.withLock { ($0.stubborn, $0.byHand[home.menu.path]) = (true, [55]) }
        #expect(refusal { try home.setup().run() }?.code == "menu_app_running")
        #expect(try home.loaded == [Setup.serviceLabel] && home.record().pending != nil)
        home.launchd.state.withLock { $0.stubborn = false }
        #expect(try home.setup().run().kind == .upgraded && home.record().pending == nil)
        #expect(home.current?.revision == "b" && home.loaded == Setup.jobs)
    }

    /// What a stop starts again is Burn's own job, whatever its file came to say while the job ran.
    @Test func aStopThatGivesUpNeverStartsAnotherCopy() throws {
        for uninstalls in [false, true] {
            let home = Home()
            _ = try home.setup(home.build("a")).run()
            try home.build("b")
            let file = home.setup().plist(Setup.serviceLabel), own = try Data(contentsOf: file)
            var values = try #require(PropertyListSerialization.propertyList(from: own, format: nil) as? [String: Any])
            values["ProgramArguments"] = ["/tmp/Burn.app/Contents/MacOS/burn-control", "run"]
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: file)
            home.launchd.state.withLock { ($0.stubborn, $0.byHand[home.menu.path]) = (true, [55]) }
            #expect(refusal { if uninstalls { _ = try home.setup().uninstall() } else { _ = try home.setup().run() } }?.code
                == "menu_app_running")
            #expect(try home.loaded == Setup.jobs && Data(contentsOf: file) == own)
            home.launchd.state.withLock { $0.stubborn = false }
            #expect(try home.setup().run().kind == .upgraded)
        }
    }

    /// With no service running, a lock Burn can't open is not one that something holds: the fix is another.
    @Test func aLockThatCantBeOpenedIsNotCalledHeld() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        home.launchd.logout()
        FileManager.default.createFile(atPath: home.paths.lock.path, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: home.paths.lock.path)
        #expect(refusal { try home.setup().run() }?.code == "not_writable")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.paths.lock.path)
        #expect(try home.setup().run().kind == .upgraded)
    }

    /// A busy service refuses the update, not marked failed; the job's plist stays in staging, and the next look starts
    /// it anew.
    @Test func aSelfUpdateRefusedByABusyServiceIsNotAFailure() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        #expect(try home.setup().update() == false && home.loaded == Setup.jobs)
        try home.build("b")
        #expect(try home.setup().update() && home.loaded.contains(Setup.updateLabel))
        #expect(home.exists(home.paths.staging.appending(path: "\(Setup.updateLabel).plist")))
        let agents = home.setup().plist(Setup.appLabel).deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: agents).count == Setup.jobs.count)
        home.launchd.busy(true)
        #expect(refusal { try home.setup(home.staged).run(automatic: true) }?.code == "busy")
        #expect(try home.record().failed == nil && home.current?.revision == "a")
        home.launchd.busy(false)
        #expect(try home.setup().update())
        #expect(home.launchd.loads.filter { $0 == Setup.updateLabel }.count == 2)
        #expect(try home.setup(home.staged).run(automatic: true).kind == .upgraded)
    }

    /// Setup works only under setup.lock, so an updater at work is never removed or staged over; nor is one launchd
    /// can't tell about, or another copy's.
    @Test func anUpdaterThatMayBeAtWorkIsLeftAlone() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        #expect(try home.setup().update())
        try home.build("c")
        let loads = home.launchd.loads
        let atWork = try ApplicationLock.acquire(at: home.setup().setupLock)
        #expect(try home.setup().update() == false)
        atWork.release()
        home.launchd.state.withLock { $0.unknownIn = "a" }
        #expect(refusal { try home.setup().update() }?.code == Refusals.unknown("").code)
        home.launchd.state.withLock {
            $0.unknownIn = nil
            $0.programs[Setup.updateLabel] = "/elsewhere/Burn.app/Contents/MacOS/burn-control"
        }
        #expect(refusal { try home.setup().update() }?.code == "another_copy")
        #expect(home.launchd.loads == loads && Build.read(home.staged)?.revision == "b")
        #expect(home.loaded.contains(Setup.updateLabel))
    }

    /// A service started by hand once the old one has gone can't run until the app is swapped.
    @Test func noServiceCanStartWhileTheAppIsReplacedOrRemoved() throws {
        for removes in [false, true] {
            let home = Home()
            _ = try home.setup(home.build("a")).run()
            try home.build("b")
            home.launchd.state.withLock { $0.byHand[home.menu.path] = [55] }
            let locks = [home.paths.lock, AppPaths(home: home.root).applicationLock]
            let machine = home.machine(), taken = OSAllocatedUnfairLock(initialState: [Bool]())
            machine.state.withLock { state in
                state.quitting = {
                    let answers = locks.map { (try? ApplicationLock.acquire(at: $0)) != nil }
                    taken.withLock { $0 += answers }
                }
            }
            if removes { _ = try home.setup(nil, machine).uninstall() } else { _ = try home.setup(nil, machine).run() }
            #expect(taken.withLock { $0 } == [false, false])
            #expect(locks.allSatisfy { (try? ApplicationLock.acquire(at: $0)) != nil })
        }
    }

    /// More hung tools than Swift has threads for its tasks hold none of them.
    @Test func workThatWaitsOnAToolHoldsNoSharedThread() async throws {
        let go = DispatchSemaphore(value: 0), count = ProcessInfo.processInfo.activeProcessorCount + 2
        try await withThrowingTaskGroup(of: DispatchTimeoutResult.self) { group in
            for _ in 0..<count { group.addTask { try await blocking { go.wait(timeout: .now() + 20) } } }
            group.addTask {
                for _ in 0..<count { go.signal() }
                return .success
            }
            for try await answer in group { #expect(answer == .success) }
        }
    }

    /// A lock held after the stop restarts what ran; an unreadable record refuses before any stop.
    @Test func aLockHeldAfterTheStopOrAnUnreadableRecordLeavesTheAppAsItWas() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let fd = open(home.paths.lock.path, O_RDWR | O_CREAT, 0o600)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        try home.build("b")
        let held = refusal { try home.setup().run() }
        #expect(held?.code == "still_running" && held?.message.hasSuffix("and Burn is set up as it was.") == true)
        #expect(try home.current?.revision == "a" && home.loaded == Setup.jobs && home.record().pending == nil)
        let record = home.paths.data.appending(path: "setup.json")
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
        let loads = home.launchd.loads
        let unreadable = refusal { try home.setup().run() }
        #expect(unreadable?.code == "record_unreadable" && unreadable?.needsPerson == true)
        #expect(home.current?.revision == "a" && home.launchd.loads == loads)
    }

    /// Old files are not health; a silent build is rolled back, said so, and not tried again by itself.
    @Test func aSilentBuildIsRolledBackDespiteTheOldFiles() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        #expect(home.exists(home.paths.status) && home.exists(home.paths.report))
        try home.build("b")
        home.launchd.state.withLock { $0.silent = ["b"] }
        let answer = refusal { try home.setup().run() }
        #expect(answer?.code == "rolled_back" && answer?.message.contains("The previous app is back and running.") == true)
        #expect(home.current?.revision == "a" && home.loaded == Setup.jobs)
        #expect(try home.record().failed?.revision == "b")
        #expect(refusal { try home.setup(home.build("b")).run(automatic: true) }?.code == "failed_before")
    }

    /// A build that can't read settings the last one could would leave Burn doing nothing.
    @Test func aBuildThatCannotReadTheSettingsIsRolledBack() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        home.launchd.state.withLock { $0.unreading = ["b"] }
        #expect(refusal { try home.setup().run() }?.code == "rolled_back")
        #expect(home.current?.revision == "a" && home.loaded == Setup.jobs)
    }

    /// Settings already broken say nothing about the new build, which may be the one that reads them.
    @Test func settingsAlreadyBrokenDoNotHoldBackAnUpdate() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        home.launchd.state.withLock { $0.unreading = ["a", "b"] }
        home.launchd.tick()
        #expect(try home.setup(home.build("b")).run().kind == .upgraded)
        #expect(home.current?.revision == "b")
    }

    /// The page and the alerts are the menu app's, so a build without one that stays up is not healthy.
    @Test func aBuildWhoseMenuAppEndsIsRolledBack() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        home.launchd.state.withLock { $0.crashing = ["b"] }
        #expect(refusal { try home.setup().run() }?.code == "rolled_back")
        #expect(home.current?.revision == "a" && home.launchd.menuRuns)
    }

    /// "Quit Burn" leaves the job loaded with nothing running. Setup opens it again, and leaves the service alone.
    @Test func aMenuAppThatWasQuitIsOpenedAgain() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let loads = home.launchd.loads
        home.launchd.quitMenu()
        #expect(try home.setup().run().kind == .upToDate)
        #expect(home.launchd.menuRuns && home.launchd.loads == loads + [Setup.appLabel])
        // One the person opened themselves is enough.
        home.launchd.quitMenu()
        home.machine().open(home.installed)
        #expect(try home.setup().run().kind == .upToDate)
        #expect(home.launchd.loads == loads + [Setup.appLabel])
    }

    /// A login never replays the update job over a later upgrade, and an old job run anyway is stale.
    @Test func aLoginAfterAnUpdateKeepsTheLaterBuild() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        #expect(try home.setup().update())
        #expect(try home.setup(home.staged).run(automatic: true).kind == .upgraded)
        _ = try home.setup(home.build("c")).run()
        home.launchd.logout()
        home.launchd.login()
        #expect(home.loaded == Setup.jobs && home.current?.revision == "c")
        #expect(refusal { try home.setup(home.staged).run(automatic: true) }?.code == "stale_update")
        #expect(home.current?.revision == "c" && home.launchd.loads.filter { $0 == Setup.updateLabel }.count == 1)
    }

    /// A copy that fails its check is recorded, and a run that fails it leaves the open menu app alone.
    @Test func aBuildThatFailsItsCheckIsRecordedAndTheMenuStays() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b", unsigned: true)
        #expect(refusal { try home.setup().update() }?.code == "verify_failed", "the service logs why")
        #expect(try home.record().failed?.revision == "b")
        #expect(try home.setup().update() == false)
        home.launchd.state.withLock { $0.byHand[home.menu.path] = [55] }
        let machine = home.machine()
        #expect(refusal { try home.setup(nil, machine).run() }?.code == "verify_failed")
        #expect(machine.processes(running: home.menu).contains(55))
        #expect(machine.state.withLock { $0.opened } == 0 && home.current?.revision == "a")
    }

    /// Whatever is in the way is refused before anything is copied or stopped.
    @Test func whatIsInTheWayIsRefusedAndLeftAlone() throws {
        let cases: [(String, (Home) throws -> Void)] = [
            ("not_burn", { home in
                try home.build("", at: home.installed, id: "com.example.other")
                try Data("mine".utf8).write(to: home.installed.appending(path: "Contents/sentinel"))
            }),
            ("not_burn", { home in
                try FileManager.default.createDirectory(at: home.root.appending(path: "Applications"),
                                                        withIntermediateDirectories: true)
                try Data("mine".utf8).write(to: home.installed)
            }),
            ("account_folder", { home in
                let folder = AccountFolder.folder(home: home.root)
                try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: home.root.appending(path: "elsewhere"))
            }),
            ("config_unreadable", { home in
                try home.config([:])
                try FileManager.default.removeItem(at: home.config)
                try FileManager.default.createSymbolicLink(at: home.config, withDestinationURL: home.root.appending(path: "gone.json"))
            }),
        ]
        for (code, prepare) in cases {
            let home = Home()
            try prepare(home)
            let applications = home.root.appending(path: "Applications").path
            let before = try? FileManager.default.contentsOfDirectory(atPath: applications)
            let refused = refusal { try home.setup(home.build("a")).run() }
            // Settings and saved logins are only the person's to move.
            #expect(refused?.code == code && refused?.needsPerson == (code != "not_burn"))
            #expect(home.launchd.loads.isEmpty)
            #expect((try? FileManager.default.contentsOfDirectory(atPath: applications)) == before, "\(code)")
        }
    }

    /// Uninstall names the folder it can't write before stopping anything, and a hook changed by hand stays.
    @Test func uninstallSaysWhatStayed() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let applications = home.root.appending(path: "Applications").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: applications)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: applications) }
        let answer = SetupCommand.uninstall(["uninstall", "--json"], home.setup())
        #expect(answer.code == "not_writable" && answer.message.contains(applications))
        #expect(answer.fix?.contains("write permission") == true && home.loaded == Setup.jobs)
        let hooked = Home()
        _ = try hooked.setup(hooked.build("a")).run()
        let helper = hooked.installed.appending(path: "Contents/MacOS/burn-claude").path
        let command = ClaudeHookInstallation.command(helper: helper)
        let settings = ClaudeHookInstallation.settingsFile(home: hooked.root)
        let entry = #"{"type":"command","command":"\#(command)","timeout":5}"#
        let text = #"{"hooks":{"StopFailure":[{"matcher":"rate_limit","hooks":["# + entry + "]}]}}"
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: settings)
        let removal = try hooked.setup().uninstall()
        #expect(removal.stayed.isEmpty && removal.warning?.contains("changed by hand") == true)
        #expect(try String(contentsOf: settings, encoding: .utf8) == text)
    }

    /// What is left comes from the service's status each time.
    @Test func whatIsLeftIsWorkedOutFromStatus() throws {
        let home = Home()
        let open = "Open Burn from the menu bar"
        let cases: [([Tool: Logins]?, [String])] = [
            ([.claude: Logins(enrolled: true, found: []), .codex: Logins(enrolled: false, found: ["c-1"])],
             ["Add the Codex login on this Mac: burn add codex --existing c-1", open]),
            ([:], ["Sign in to Claude Code: burn add claude", "Sign in to Codex: burn add codex", open]),
            // `burn add codex` would be refused, so it is not what is left to do.
            ([.claude: Logins(enrolled: true, found: []), .codex: Logins(enrolled: false, found: [], hidden: "Why and how.")],
             ["Why and how", open]),
            // Codex isn't on this Mac, so there is nothing to sign in to.
            ([.claude: Logins(enrolled: true, found: []), .codex: Logins(installed: false, enrolled: false, found: [])], [open]),
            ([.claude: Logins(installed: false, enrolled: false, found: []), .codex: Logins(installed: false, enrolled: false, found: [])],
             ["Sign in to Claude Code: burn add claude", "Sign in to Codex: burn add codex", open]),
            (nil, ["Burn has not said which logins are on this Mac, so the sign-ins still needed are unknown: "
                + "rerun burn setup", open]),
        ]
        for (logins, left) in cases { #expect(home.setup(nil, home.machine(.init(logins: logins))).left() == left) }
        let found = [Tool.claude: Logins(enrolled: false, found: ["a-1"]),
                     .codex: Logins(enrolled: false, found: ["c-1", "c-2"])]
        let adopting = home.machine(.init(logins: found, refuseAdopt: ["c-2"]))
        let first = try home.setup(home.build("a"), adopting).run()
        #expect(first.kind == .installed && adopting.state.withLock { $0.adopted } == ["a-1", "c-1", "c-2"])
        #expect(first.left == ["Add the Codex login on this Mac: burn add codex --existing c-2", open])
        // One that failed is still to do on the next run, which tries it again. Once it is in, a run adds none.
        let rerun = home.machine(.init(logins: adopting.state.withLock { $0.logins }, refuseAdopt: ["c-2"]))
        #expect(try home.setup(home.build("a"), rerun).run().left == first.left)
        // An update adds nothing: the login on the Mac may be another account's by then.
        let update = home.machine(.init(logins: rerun.state.withLock { $0.logins }))
        try home.build("b")
        #expect(try home.setup().update())
        #expect(try home.setup(home.staged, update).run(automatic: true).kind == .upgraded)
        #expect(update.state.withLock { $0.adopted }.isEmpty)
        let again = home.machine(.init(logins: rerun.state.withLock { $0.logins }))
        #expect(try home.setup(home.build("b"), again).run().left == [open])
        #expect(again.state.withLock { $0.adopted } == ["c-2"])
        let upgrade = home.machine(.init(logins: found))
        #expect(try home.setup(home.build("c"), upgrade).run().left.isEmpty)
        #expect(upgrade.state.withLock { $0.adopted }.isEmpty)
    }

    /// A first start that fails takes the app away again and keeps the settings watch-only.
    @Test func aFailedFirstStartLeavesNothingInstalledAndWatchOnly() throws {
        let home = Home()
        try home.config(["usage_only": false, "automatic_resets": true, "threshold": 97])
        home.launchd.state.withLock { $0.silent = ["a"] }
        let answer = refusal { try home.setup(home.build("a")).run() }
        #expect(answer?.code == "rolled_back" && answer?.message.contains("Nothing is installed.") == true)
        #expect(!home.exists(home.installed) && !home.exists(home.setup().incoming) && home.loaded.isEmpty)
        #expect(!home.exists(home.setup().plist(Setup.serviceLabel)))
        let config = try home.readConfig()
        #expect(config["automatic_resets"] as? Bool == false && config["threshold"] as? Int == 97)
    }

    /// Only a config.json that is no settings file is blamed: one that can't be written says why.
    @Test func settingsThatCantBeWrittenAreNotCalledUnreadable() throws {
        let home = Home()
        try home.config([:])
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: home.config.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: home.config.path) }
        let locked = refusal { try home.setup(home.build("a")).run() }
        #expect(locked?.message.contains("not permitted") == true && locked?.message.contains("config.json") == false, "\(locked?.message ?? "")")
        // Nor is a folder that takes no lock file one whose lock something holds.
        let closed = Home()
        try closed.config([:])
        let accounts = closed.config.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: accounts)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: accounts) }
        let unlocked = refusal { try closed.setup(closed.build("a")).run() }
        #expect(unlocked?.message.contains("native-app.lock could not be locked (Permission denied)") == true, "\(unlocked?.message ?? "")")
        let broken = Home()
        try broken.config([:])
        try Data("{".utf8).write(to: broken.config)
        #expect(refusal { try broken.setup(broken.build("a")).run() }?.message.contains("read as Burn's settings") == true)
    }

    /// The owner's build, installed, previous or pending, is replaced or put back only by an owner run.
    @Test(arguments: ["installed", "previous", "pending"]) func theOwnersBuildIsLeftToAnOwnerRun(place: String) throws {
        for ownerRun in [false, true] {
            let home = Home()
            if place != "pending" { _ = try home.setup().run(app: home.owner("o1")) }
            let kill = home.machine(.init(killOn: "rename new"))
            if place != "installed" { _ = try? home.setup(nil, kill).run(app: home.owner("o2")) }
            if place == "previous" { try FileManager.default.removeItem(at: home.paths.data.appending(path: "setup.json")) }
            let (before, loads) = (home.applications, home.launchd.loads)
            guard ownerRun else {
                #expect(refusal { try home.setup(home.build("b")).run() }?.code == "owner_build", "\(place)")
                #expect(SetupCommand.uninstall(["uninstall"], home.setup()).code == "owner_build", "\(place)")
                #expect(home.applications == before && home.launchd.loads == loads, "\(place)")
                continue
            }
            // A build set aside is the installed one, so a differently signed owner build is refused.
            try home.config(["usage_only": false])
            let powers = try Data(contentsOf: home.config)
            if place != "pending" {
                #expect(refusal { try home.setup().run(app: home.owner("s", requirement: "S")) }?.code
                        == "requirement_differs", "\(place)")
                #expect(try home.current?.revision == "o1" && Data(contentsOf: home.config) == powers, "\(place)")
            }
            let o3 = try home.setup().run(app: home.owner("o3"))
            #expect(o3.build.revision == "o3" && (place == "pending" || o3.kind == .upgraded), "\(place)")
            #expect(try place == "pending" || Data(contentsOf: home.config) == powers, "\(place)")
            #expect(home.current?.channel == "owner" && home.loaded == Setup.jobs, "\(place)")
        }
    }

    /// Nothing is deleted before the checks, and only this program's own builds are installed.
    @Test func whatIsNotBurnsIsNeverCleanedUp() throws {
        let home = Home(), elsewhere = home.root.appending(path: "Apps")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: elsewhere.appending(path: "mine"))
        let link = home.root.appending(path: "Applications").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: elsewhere.path)
        let answer = refusal { try home.setup(home.build("a")).run() }
        #expect(answer?.code == "not_burn" && answer?.fix.contains("another place") == false)
        #expect(home.exists(elsewhere.appending(path: "mine")))
        let other = Home()
        try other.build("x", at: other.installed, id: "com.example.other")
        #expect(refusal { try other.setup(other.build("y", id: "com.example.other")).run() }?.code == "not_a_build")
    }

    /// A copy or a delete killed halfway leaves a folder with no Info.plist. It never blocks a later run.
    @Test func aHalfCopiedAppNeverBlocksTheNextRun() throws {
        let home = Home(), half = home.setup().incoming.appending(path: "Contents/MacOS")
        func leaveHalf() throws { try FileManager.default.createDirectory(at: half, withIntermediateDirectories: true) }
        try leaveHalf()
        #expect(try home.setup(home.build("a")).run().kind == .installed)
        try leaveHalf()
        #expect(try home.setup(home.build("b")).run().kind == .upgraded)
        try leaveHalf()
        #expect(try home.setup().uninstall().stayed.isEmpty && home.applications == [])
    }

    /// Each leaves the old build running as it was, and a build that did not start is
    /// recorded as failed.
    @Test func anUpgradeThatCannotFinishLeavesTheOldBuildRunning() throws {
        let cases: [(String, String?, (Home) throws -> FakeMachine.State)] = [
            ("not_writable", nil, { home in
                let agents = home.setup().plist(Setup.appLabel).deletingLastPathComponent().path
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: agents)
                return .init()
            }),
            ("switch_unfinished", nil, { home in
                let folder = try #require(AccountFolder.resolve(home: home.root).url)
                let marker = folder.appending(path: "claude-switch-journal.json")
                home.launchd.state.withLock { $0.marker = marker }
                return .init()
            }),
            ("rolled_back", "b", { home in home.launchd.state.withLock { $0.refuse = ["b"] }; return .init() }),
            ("rolled_back", "b", { _ in .init(fail: ("write setup.json", 2...2)) }),
        ]
        for (code, failed, prepare) in cases {
            let home = Home()
            _ = try home.setup(home.build("a")).run()
            try home.build("b")
            let machine = try home.machine(prepare(home))
            #expect(refusal { try home.setup(nil, machine).run() }?.code == code)
            #expect(home.current?.revision == "a" && home.loaded == Setup.jobs, "\(code)")
            #expect(try home.record().pending == nil && home.record().failed?.revision == failed, "\(code)")
            let agents = home.setup().plist(Setup.appLabel).deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agents)
        }
    }

    /// A job file that can't start this app, or is gone while its job is loaded, is written again and stops nothing.
    @Test(arguments: ["empty", "unreadable", "gone", "no start"])
    func aDamagedJobFileIsWrittenAgain(how: String) throws {
        for act in ["same", "upgrade", "failed", "uninstall"] {
            let home = Home(), at: Comment = "\(how), \(act)"
            _ = try home.setup(home.build("a")).run()
            let file = home.setup().plist(Setup.serviceLabel), whole = try Data(contentsOf: file)
            switch how {
            case "empty": try Data().write(to: file)
            case "unreadable": try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            case "gone": try FileManager.default.removeItem(at: file)
            default:
                var values = home.launchd.values(file)
                (values["RunAtLoad"], values["KeepAlive"]) = (nil, nil)
                try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: file)
            }
            if act == "uninstall" {
                #expect(try home.setup().uninstall().stayed.isEmpty && home.loaded.isEmpty && !home.exists(file), at)
                continue
            }
            if act != "same" { try home.build("b") }
            if act == "failed" { home.launchd.state.withLock { $0.silent = ["b"] } }
            let answer = refusal { try home.setup().run() }
            #expect(answer?.code == (act == "failed" ? "rolled_back" : nil), at)
            #expect(try Data(contentsOf: file) == whole && home.loaded == Setup.jobs, at)
            #expect(home.current?.revision == (act == "upgrade" ? "b" : "a"), at)
        }
    }

    /// The app set aside is put back when Applications has none, so it is whole for as long as it has that name.
    @Test func aKillWhileTheOldAppIsThrownAwayLeavesNoHalfOfIt() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        _ = try? home.setup(nil, home.machine(.init(killOn: "delete new"))).run()
        #expect(try home.record().pending == nil && home.current?.revision == "b" && !home.exists(home.setup().previous))
        try FileManager.default.removeItem(at: home.installed)
        #expect(try home.setup().run().kind == .installed && home.current?.revision == "b")
    }

    /// A full disk while putting back keeps `failed` through the stuck answer and the recovery.
    @Test func aFailedBuildStaysFailedThroughAStuckRollBack() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        try home.build("b")
        home.launchd.state.withLock { $0.silent = ["b"] }
        let full = home.machine(.init(fail: ("rename previous", 1...1)))
        #expect(refusal { try home.setup(nil, full).run() }?.code == "stuck")
        #expect(try home.record().failed?.revision == "b")
        #expect(try home.setup().run(app: home.build("a", at: home.root.appending(path: "a/Burn.app"))).kind == .upToDate)
        #expect(try home.record().failed?.revision == "b" && home.current?.revision == "a" && home.loaded == Setup.jobs)
        #expect(refusal { try home.setup().run(automatic: true) }?.code == "failed_before")
        // Every write of setup.json fails from the commit on, then the disk has room again.
        let disk = Home()
        _ = try disk.setup(disk.build("a")).run()
        try disk.build("b")
        let fails = disk.machine(.init(fail: ("write setup.json", 2...Int.max)))
        #expect(refusal { try disk.setup(nil, fails).run() }?.code == "stuck")
        #expect(try disk.setup().update() == false)
        _ = try disk.setup().recover(disk.setup().look())
        #expect(try disk.record().failed?.revision == "b" && disk.current?.revision == "a" && disk.loaded == Setup.jobs)
        #expect(try disk.setup().update() == false)
    }

    /// Uninstall says uninstalled only when each thing is proven gone, and names a job that stayed.
    @Test func uninstallNeverGuessesThatSomethingIsGone() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let applications = home.root.appending(path: "Applications").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: applications)
        #expect(SetupCommand.uninstall(["uninstall"], home.setup()).code != "uninstalled")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: applications)
        try home.build("b")
        #expect(try home.setup().update())
        home.launchd.state.withLock { $0.stuck = [Setup.updateLabel] }
        let answer = SetupCommand.uninstall(["uninstall"], home.setup())
        #expect(answer.code == "partly_removed" && answer.message.contains(Setup.updateLabel))
        #expect(answer.fix?.contains("by hand") == false && answer.fix?.contains("write permission") == true)
        // The app stays with it, so the same command can finish, and so does the program it may still run.
        #expect(home.exists(home.installed) && home.exists(home.staged) && home.loaded == [Setup.updateLabel])
        home.launchd.state.withLock { $0.stuck = [] }
        #expect(SetupCommand.uninstall(["uninstall"], home.setup()).code == "uninstalled")
        #expect(home.loaded.isEmpty && !home.exists(home.installed))
    }

    /// An uninstall that stops part way says what is true now: Burn runs again, or it may not.
    @Test(arguments: [false, true]) func anUninstallThatStopsPartWaySaysWhatRuns(refused: Bool) throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let launchd = home.launchd
        launchd.state.withLock { ($0.stubborn, $0.byHand[home.menu.path]) = (true, [55]) }
        let machine = home.machine(.init(quitting: { launchd.state.withLock { $0.refuse = refused ? ["a"] : [] } }))
        let answer = SetupCommand.uninstall(["uninstall", "--json"], home.setup(nil, machine))
        #expect(answer.code == "menu_app_running" && answer.needsPerson == true)
        #expect(!answer.message.contains("Nothing was changed"))
        #expect(answer.message.contains(refused ? "rerun burn setup" : "Burn is set up as it was"), "\(answer.message)")
        #expect(home.loaded.contains(Setup.serviceLabel) == !refused)
    }

    /// `--app` given as a link installs the bundle it names, never the link.
    @Test func aLinkedAppIsInstalledAsTheAppItNames() throws {
        let home = Home(), alias = home.root.appending(path: "alias.app")
        let app = try home.build("a", at: home.root.appending(path: "elsewhere/Burn.app"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)
        #expect(try home.setup().run(app: alias).kind == .installed)
        #expect(try kind(home.installed) == S_IFDIR && home.current?.revision == "a")
        #expect(try home.setup().run(app: alias).kind == .upToDate)
        #expect(try home.setup().uninstall().stayed.isEmpty && home.exists(app))
    }

    @Test func brewKeepsItsPathAndUninstallStopsAnUpdateJob() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        #expect(try home.setup().run().kind == .upToDate)
        let own = try home.build("b", at: home.root.appending(path: "elsewhere/Burn.app"))
        _ = try home.setup().run(app: own)
        try home.build("c")
        #expect(try home.setup().update() == false, "a build chosen with --app is not replaced by brew's")
        _ = try home.setup(home.build("c")).run()
        try home.build("d")
        #expect(try home.record().brewCopy == home.brew.path && home.current?.revision == "c")
        let lock = try ApplicationLock.acquire(at: home.setup().setupLock), before = try home.record()
        #expect(try home.setup().update() == false && home.record() == before && !home.exists(home.staged))
        lock.release()
        #expect(try home.setup().update())
        #expect(SetupCommand.uninstall(["uninstall"], home.setup()).code == "uninstalled")
        #expect(home.loaded.isEmpty && !home.exists(home.paths.staging) && !home.exists(home.installed))
    }

    /// A folder or a link at a job's path is a person's own: named and refused before anything stops, by setup, by
    /// uninstall and by the run that puts an unfinished one right.
    @Test func whatIsNotAPlainFileAtAJobsPathIsRefusedAndKept() throws {
        for label in Setup.jobs {
            for unfinished in [false, true] {
                let home = Home(), at: Comment = "\(label), unfinished \(unfinished)"
                _ = try home.setup(home.build("a")).run()
                try home.build("b")
                if unfinished { try home.pend() }
                let file = home.setup().plist(label), kept = file.appending(path: "mine")
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                try Data("mine".utf8).write(to: kept)
                let loads = home.launchd.loads
                for answer in [refusal { try home.setup().run() }, refusal { try home.setup().uninstall() }] {
                    #expect(answer?.code == "not_a_file" && answer?.message.contains(file.path) == true && answer?.needsPerson == true, at)
                }
                #expect(home.exists(kept) && home.launchd.loads == loads && home.loaded == Setup.jobs, at)
                // One that appears after the check is not removed either.
                #expect(refusal { try home.setup().write(Data(), to: file) } != nil && home.exists(kept), at)
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: home.config)
                #expect(refusal { try home.setup().run() }?.code == "not_a_file", at)
            }
        }
    }

    /// The person's last choice counts even when the build it names already runs, and a build that failed stays failed.
    @Test func theLastChoiceOfBuildIsKeptWhenNothingElseChanges() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        let failed = Build(identifier: "dev.burn.app", release: "1.0", revision: "x", channel: "brew")
        try home.setup().save(SetupRecord(failed: failed, brewCopy: home.brew.path))
        let own = try home.build("a", at: home.root.appending(path: "elsewhere/Burn.app"))
        #expect(try home.setup().run(app: own).kind == .upToDate)
        #expect(try home.record() == SetupRecord(failed: failed))
        #expect(try home.setup().run().kind == .upToDate)
        #expect(try home.record() == SetupRecord(failed: failed, brewCopy: home.brew.path))
        // The installed app's own setup chooses nothing.
        #expect(try home.setup(home.installed).run().kind == .upToDate)
        #expect(try home.record().brewCopy == home.brew.path)
    }

    /// Stopped before each login, the next run adds the ones not reached, whichever build it installs, and then none.
    @Test func aFirstInstallCutShortAddsTheLoginsItHadNotReached() throws {
        let found = [Tool.claude: Logins(enrolled: false, found: ["a-1"]), .codex: Logins(enrolled: false, found: ["c-1"])]
        for stop in ["add a-1", "add c-1"] {
            for next in ["a", "b"] {
                let home = Home(), at: Comment = "\(stop), then \(next)"
                let cut = home.machine(.init(killOn: stop, logins: found))
                _ = try? home.setup(home.build("a"), cut).run()
                let had = cut.state.withLock { $0.adopted }
                #expect(home.current?.revision == "a" && had == (stop == "add a-1" ? [] : ["a-1"]), at)
                let rerun = home.machine(.init(logins: cut.state.withLock { $0.logins }))
                _ = try home.setup(home.build(next), rerun).run()
                #expect(had + rerun.state.withLock { $0.adopted } == ["a-1", "c-1"], at)
                let again = home.machine(.init(logins: found))
                _ = try home.setup(nil, again).run()
                #expect(again.state.withLock { $0.adopted }.isEmpty, at)
            }
        }
    }

    /// a-1 was added, the run was cut short and the person removed a-1: its login is on the Mac again, and stays out.
    @Test func aFirstInstallCutShortNeverAddsBackAnAccountRemovedSince() throws {
        let found = [Tool.claude: Logins(enrolled: false, found: ["a-1"]), .codex: Logins(enrolled: false, found: ["c-1"])]
        let home = Home()
        let cut = home.machine(.init(killOn: "add c-1", logins: found))
        _ = try? home.setup(home.build("a"), cut).run()
        #expect(try home.record().adding == true && cut.state.withLock { $0.adopted } == ["a-1"])
        let lock = try ApplicationLock.acquire(at: home.setup().setupLock)
        #expect(throws: Refusals.locked) { try home.setup().stopAdding() }
        lock.release()
        try home.setup().stopAdding()
        let rerun = home.machine(.init(logins: found))
        let left = try home.setup(nil, rerun).run().left
        #expect(rerun.state.withLock { $0.adopted }.isEmpty)
        // The person removed it, so it is not left to do either.
        #expect(left.isEmpty)
    }

    /// A reinstall over an app with no settings writes them on its way, so they can't tell the next run it was one.
    @Test func aReinstallCutShortAnywhereStillAddsTheLogins() throws {
        for k in 1... {
            let home = Home()
            _ = try home.setup(home.build("a")).run()
            try FileManager.default.removeItem(at: home.config)
            try home.build("b")
            let cut = home.machine(.init(killAt: k, logins: [.claude: Logins(enrolled: false, found: ["a-1"])]))
            _ = try? home.setup(nil, cut).run()
            let (had, logins) = cut.state.withLock { ($0.adopted, $0.logins) }
            let rerun = home.machine(.init(logins: logins))
            _ = try home.setup(nil, rerun).run()
            #expect(had + rerun.state.withLock { $0.adopted } == ["a-1"], "killed at \(k)")
            #expect(try home.record().adding == nil && home.current?.revision == "b", "killed at \(k)")
            if cut.changes < k { break }
        }
    }

    /// The Burn that installs may be older than the one it installs, whose report it then can't read.
    @Test func anUpgradeToABurnWithAnotherReportStands() throws {
        let home = Home()
        _ = try home.setup(home.build("a")).run()
        home.launchd.state.withLock { $0.foreign = ["b"] }
        #expect(try home.setup(home.build("b")).run().kind == .upgraded && home.current?.revision == "b")
    }

    /// The service can report healthy before it has looked for logins.
    @Test func aFirstInstallWaitsUntilTheLoginsWereLookedFor() throws {
        let home = Home()
        let slow = home.machine(.init(logins: [.claude: Logins(enrolled: false, found: ["a-1"])], looksAfter: 10))
        let left = try home.setup(home.build("a"), slow).run().left
        #expect(left == ["Sign in to Codex: burn add codex", "Open Burn from the menu bar"])
        #expect(try slow.state.withLock { $0.adopted } == ["a-1"] && home.record().adding == nil)
    }

    /// Without `found` the service has not looked yet; an empty one means it looked.
    @Test func aStatusWithoutFoundSaysNothingAboutLogins() throws {
        let none = Logins(enrolled: false, found: [])
        let hidden = Logins(enrolled: false, found: [], hidden: "Why.")
        let missing = Logins(installed: false, enrolled: false, found: [])
        for (found, logins) in [("", nil), (#","found":[]"#, [Tool.claude: none, .codex: none]),
                                (#","found":[],"tools":{"claude":"/bin/claude"}"#, [.claude: none, .codex: missing]),
                                (#","found":[],"codexKeychain":"Why.""#, [.claude: none, .codex: hidden])] {
            let command = FileManager.default.temporaryDirectory.appending(path: "status-\(UUID().uuidString)")
            let script = "#!/bin/sh\necho '{\"claudeAccounts\":[],\"codexAccounts\":[]\(found)}'\n"
            FileManager.default.createFile(atPath: command.path, contents: Data(script.utf8),
                                           attributes: [.posixPermissions: 0o755])
            defer { try? FileManager.default.removeItem(at: command) }
            #expect(Mac().logins(through: command) == logins)
        }
    }

    /// A refusal only a person can end says so whatever else the answer adds.
    @Test func aRefusalThatNeedsAPersonSaysSoThroughEveryWrapper() throws {
        for silent in [false, true] {
            let home = Home()
            _ = try home.setup(home.build("a")).run()
            try home.build("b")
            // The menu app won't quit before the swap, or launchd can't tell while the old app is put back.
            home.launchd.state.withLock { s in
                if silent { (s.silent, s.unknownIn) = (["b"], "b") } else { s.stubborn = true }
                if !silent { s.byHand[home.menu.path] = [55] }
            }
            let answer = SetupCommand.setup(["setup", "--json"], home.setup())
            #expect(answer.code == (silent ? "stuck" : "menu_app_running") && answer.needsPerson == true)
            #expect(answer.fix?.contains(silent ? "Log in at the Mac's screen" : "Quit Burn from its menu") == true)
            #expect(!answer.message.contains("Nothing was changed"), "\(answer.message)")
        }
    }

    /// launchd knows jobs by label alone, not by home, so another copy's is named and left alone whatever is left here.
    @Test(arguments: Setup.jobs + [Setup.updateLabel]) func anotherCopysJobIsNeverStopped(label: String) throws {
        for left in ["nothing", "a record", "an unfinished run"] {
            let home = Home(), at: Comment = "\(left)", program = "/elsewhere/Burn.app/Contents/MacOS/burn-control"
            try home.build("a")
            if left == "a record" { try home.setup().save(SetupRecord()) }
            if left == "an unfinished run" {
                _ = try home.setup().run()
                try home.build("b")
                try home.pend()
                home.launchd.logout()
            }
            home.launchd.state.withLock { $0.programs[label] = program }
            let machine = home.machine(), setup = home.setup(nil, machine)
            let answers = [refusal { try setup.run() }, refusal { try setup.uninstall() }]
            for answer in answers {
                #expect(answer?.code == "another_copy" && answer?.message.contains(program) == true, at)
            }
            #expect(home.loaded == [label] && machine.changes == 0, at)
        }
    }

    /// As `launchctl print` lays a job out: whose job it is rests on this line.
    @Test func aJobsProgramIsReadWholeFromLaunchctl() {
        let output = "gui/501/dev.burn.setup = {\n\tstate = running\n\n\tprogram = /a folder/a = b\n"
            + "\targuments = {\n\t\tsetup\n\t}\n\tpid = 42\n}\n"
        #expect(Launchctl().value("program", in: output) == "/a folder/a = b")
        #expect(Launchctl().value("pid", in: output) == "42" && Launchctl().value("runs", in: output) == nil)
    }

    /// `burn uninstall` through brew's command, stopped or refused at each change in turn, then run the same way again.
    @Test(arguments: [true, false]) func anUninstallCutShortAnywhereIsFinishedThroughBrew(killed: Bool) throws {
        func brewUninstall(_ home: Home, _ state: FakeMachine.State = .init()) throws -> (ControlAnswer, FakeMachine) {
            let keg = home.brew.appending(path: "Contents/MacOS/burn-control"), machine = home.machine(state)
            let candidate: URL? = switch SetupCommand.route(["uninstall"], executable: keg, home: home.root) {
            case .installed: home.installed
            case .here: home.brew
            default: nil
            }
            return (SetupCommand.uninstall(["uninstall"], home.setup(try #require(candidate), machine)), machine)
        }
        func ready() throws -> Home {
            let home = Home()
            try home.build("a")
            let command = home.brew.appending(path: "Contents/MacOS/burn-control").path
            FileManager.default.createFile(atPath: command, contents: Data(), attributes: [.posixPermissions: 0o755])
            _ = try home.setup().run()
            try home.build("b")
            _ = try home.setup().update()
            return home
        }
        let steps = try brewUninstall(ready()).1.state.withLock { $0.changes }
        #expect(steps.count > 6)
        for (k, step) in steps.enumerated() {
            let home = try ready(), at: Comment = "stopped at \(k), \(step)"
            let nth = steps[...k].filter { $0 == step }.count
            let first = try brewUninstall(home, killed ? .init(killAt: k + 1) : .init(fail: (step, nth...nth))).0
            #expect(!killed || first.code != "uninstalled", at)
            #expect(home.current != nil || home.applications == [], at)
            // One refused delete can be made good by a later step, and then the first answer is already the whole truth.
            if first.code != "uninstalled" { #expect(try brewUninstall(home).0.code == "uninstalled", at) }
            let left = [home.installed, home.paths.staging, home.setup().work, home.setup().recordFile]
                + Setup.jobs.map(home.setup().plist)
            #expect(home.loaded.isEmpty && !left.contains(where: home.exists), at)
            #expect(try brewUninstall(home).0.code == "not_installed", at)
        }
    }
}

@Suite struct InstalledCommandTests {
    @Test func aBrewCopyHandsEveryCommandButSetupToTheInstalledApp() throws {
        let home = Home()
        let keg = home.root.appending(path: "opt/burn/Burn.app/Contents/MacOS/burn-control")
        #expect(SetupCommand.route(["doctor"], executable: keg, home: home.root) == .notSetUp)
        #expect(SetupCommand.route(["help"], executable: keg, home: home.root) == .here)
        let installed = try home.build("a", at: home.installed).appending(path: "Contents/MacOS/burn-control")
        FileManager.default.createFile(atPath: installed.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        #expect(SetupCommand.route(["hook", "install"], executable: keg, home: home.root) == .installed(installed))
        #expect(SetupCommand.route(["setup"], executable: keg, home: home.root) == .setup)
        #expect(SetupCommand.route(["doctor"], executable: installed, home: home.root) == .here)
        #expect(SetupCommand.route(["doctor"], executable: URL(filePath: "/src/.build/debug/burn-control"), home: home.root) == .here)
    }
}
