// `burn setup [--app <path>] [--json]`, `burn uninstall`, and the hand-off from a brew copy to the installed app.
import BurnCore
import Foundation

public enum SetupCommand {
    /// Where a command goes: setup runs here; anything else runs in the installed app, so the hook and doctor name it
    /// and never a keg. A brew copy with no installed app only finishes an uninstall, and says what it is. A build in
    /// no app bundle is a developer's: it runs.
    public enum Route: Equatable { case here, setup, installed(URL), notSetUp }

    public static func route(_ arguments: [String], executable: URL, home: URL) -> Route {
        if arguments.first == "setup" { return .setup }
        guard bundle(of: executable).pathExtension == "app" else { return .here }
        let installed = home.appending(path: "Applications/Burn.app/Contents/MacOS/burn-control")
        if executable.resolvingSymlinksInPath().path == installed.resolvingSymlinksInPath().path { return .here }
        if FileManager.default.isExecutableFile(atPath: installed.path) { return .installed(installed) }
        return ["uninstall", "help", "version"].contains(arguments.first) ? .here : .notSetUp
    }

    /// The bundle a command runs from, by the path it was started as: brew starts it through `opt`, which the next
    /// upgrade keeps.
    public static func bundle(of executable: URL) -> URL {
        executable.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// `setup` or `uninstall` on this Mac, from the bundle `executable` is in.
    public static func live(_ arguments: [String], executable: URL) -> ControlAnswer {
        let setup = Setup(home: FileManager.default.homeDirectoryForCurrentUser, candidate: bundle(of: executable),
                          launchd: Launchctl(), machine: Mac())
        return arguments.first == "setup" ? Self.setup(arguments, setup) : uninstall(arguments, setup)
    }

    public static func setup(_ arguments: [String], _ setup: Setup) -> ControlAnswer {
        let rest = arguments.dropFirst().filter { $0 != "--json" }
        let app: URL?
        switch (rest.first, rest.count) {
        case (nil, _): app = nil
        case ("--app", 2): app = URL(fileURLWithPath: rest[rest.startIndex + 1]).standardizedFileURL
        case ("--automatic", 1): return answer { try setup.run(automatic: true) }
        default: return .badUsage()
        }
        return answer { try setup.run(app: app) }
    }

    /// Only `--json` may follow, checked before anything is locked or put back.
    public static func uninstall(_ arguments: [String], _ setup: Setup) -> ControlAnswer {
        guard arguments.filter({ $0 != "--json" }) == ["uninstall"] else { return .badUsage() }
        do {
            let removal = try setup.uninstall()
            let folder = setup.accounts.url
            let history = setup.paths.data.path
            let kept = folder.map { "Your saved logins and settings stay in \($0.path), history in \(history)." }
                ?? "Your saved logins, settings and history stay in \(history)."
            let warning = removal.warning.map { " Warning: \($0)" } ?? ""
            var data: [String: ControlJSON] = ["dataFolder": .string(setup.paths.data.path)]
            if let folder { data["accountFolder"] = .string(folder.path) }
            if let text = removal.warning { data["warning"] = .string(text) }
            guard removal.stayed.isEmpty else {
                data["stayed"] = .array(removal.stayed.map(ControlJSON.string))
                return ControlAnswer(ok: false, code: "partly_removed", message: "Burn is stopped, but these stayed: "
                                     + removal.stayed.joined(separator: ", ") + ". \(kept)\(warning)",
                                     fix: "If a file is named, give yourself write permission on it; if a job is, log "
                                         + "out and in. Then rerun burn uninstall.",
                                     data: data)
            }
            return ControlAnswer(ok: true, code: "uninstalled", message: "Burn is uninstalled. \(kept)\(warning)",
                                 data: data)
        } catch {
            return refused(error)
        }
    }

    /// For `help`: setup and uninstall are answered before the command table, which only lists them.
    static let entry = ControlCommandEntry(name: "setup", usage: ["setup", "setup --app <Burn.app>"]) { _ in nil }
    static let uninstallEntry = ControlCommandEntry(name: "uninstall", usage: ["uninstall"]) { _ in nil }

    public static let notSetUp = ControlAnswer(ok: false, code: "not_set_up", message: "Burn is not set up yet.",
                                               fix: "Run burn setup.")

    static func answer(_ body: () throws -> SetupResult) -> ControlAnswer {
        do {
            let result = try body()
            let message = switch result.kind {
            case .installed: "Burn is installed, healthy and watch-only."
            case .upgraded: "Burn is upgraded and healthy. Powers are as they were."
            case .upToDate: "Burn is up to date and healthy."
            }
            let left = result.left.isEmpty ? "" : " Left for you: " + result.left.joined(separator: "; ") + "."
            return ControlAnswer(ok: true, code: result.kind.rawValue, message: message + left, data: [
                "release": .string(result.build.release), "left": .array(result.left.map(ControlJSON.string)),
            ])
        } catch {
            return refused(error)
        }
    }

    static func refused(_ error: Error) -> ControlAnswer {
        let refusal = Refusals.step(error)
        return ControlAnswer(ok: false, code: refusal.code, message: refusal.message, fix: refusal.fix,
                             needsPerson: refusal.needsPerson ? true : nil)
    }
}

public struct SetupRefusal: Error, Equatable, Sendable {
    public private(set) var code: String
    public private(set) var message: String
    public let fix: String
    /// Only someone at the Mac can do what `fix` says.
    public var needsPerson = false

    /// The same refusal, saying what is true now in place of "Nothing was changed."
    func now(_ words: String, code: String? = nil) -> SetupRefusal {
        var refusal = self
        refusal.message = message.replacing(" Nothing was changed.", with: "") + " " + words
        refusal.code = code ?? refusal.code
        return refusal
    }
}

enum Refusals {
    static let locked = refusal("locked", "Another burn setup is running. Nothing was changed.", "Wait for it, then rerun.")
    static let ownerBuild = refusal("owner_build", "This Mac has a build of Burn its person made and signed themselves, "
                                    + "installed or part way through a setup. Only such a build replaces it or puts it "
                                    + "back. Nothing was changed.",
                                    "Run setup from that build.")
    static let requirement = refusal("requirement_differs", "This build is signed differently from the one installed.",
                                     "Build it with the same certificate, then rerun.")
    static let failedBefore = refusal("failed_before", "This build failed before, so it is not tried again by itself.",
                                      "Run burn setup to try it once more.")
    static let stale = refusal("stale_update", "This build is no longer the one brew has. Nothing was changed.",
                               "Nothing to do: the service stages the new one.")
    static let busy = refusal("busy", "Burn stayed mid-action for \(Setup.patience) seconds, or its status could not be read. "
                              + "Nothing was changed.", "Rerun when burn status shows it idle. If its status stays "
                              + "unreadable, read ~/\(BurnPaths.outputName) and burn doctor.")
    static let switchUnfinished = refusal("switch_unfinished", "A Claude switch is unfinished. Nothing was changed.",
                                          "Run burn refresh, wait until burn status shows none unfinished, then rerun.")
    static let unsigned = refusal("verify_failed", "The app did not pass its signature check. Nothing was changed.",
                                  "Get it again (brew reinstall shwarmadev/burn-tracker/burn, or build it again), then rerun.")
    static let menuAppStays = refusal("menu_app_running", "Burn's menu app did not quit. Nothing was changed.",
                                      "Quit Burn from its menu, then rerun.", needsPerson: true)
    static let unhealthy = refusal("unhealthy", "Burn did not report healthy within 90 seconds.",
                                   "Read ~/\(BurnPaths.outputName), then rerun.")
    static let configUnreadable = refusal("config_unreadable", "config.json could not be read as Burn's settings.",
                                          "Make it one JSON file you own and can read, then rerun.", needsPerson: true)
    static func notABuild(_ app: URL) -> SetupRefusal {
        refusal("not_a_build", "\(app.path) is not a stamped Burn build. Nothing was changed.",
                "Get it again: brew reinstall shwarmadev/burn-tracker/burn, or scripts/build-app.sh.")
    }
    static func notBurn(_ path: URL) -> SetupRefusal {
        refusal("not_burn", "\(path.path) is not a Burn build, so it is left alone. Nothing was changed.",
                "If it is another build of Burn, run setup from that build.")
    }
    static func notAFile(_ file: URL) -> SetupRefusal {
        refusal("not_a_file", "\(file.path) is not a plain file, so it is left alone. Nothing was changed.",
                "Move it somewhere else, then rerun.", needsPerson: true)
    }
    static let notInstalled = refusal("not_installed", "Burn is not installed.", "Nothing to do.")
    static func accountFolder(_ why: String) -> SetupRefusal {
        refusal("account_folder", "\(why) Nothing was changed.", "Fix the account folder, then rerun.", needsPerson: true)
    }
    static func recordUnreadable(_ file: URL) -> SetupRefusal {
        refusal("record_unreadable", "\(file.path) could not be read, so what the last setup did is unknown. "
                + "Nothing was changed.",
                "Make it a file you own and can read and write (chown $(id -un) and chmod 600 on it), then rerun.",
                needsPerson: true)
    }
    static func unknown(_ label: String) -> SetupRefusal {
        refusal("unknown_state", "launchd could not tell whether \(label) is loaded. Nothing was changed.",
                "Log in at the Mac's screen, then rerun.", needsPerson: true)
    }
    static func anotherCopy(_ label: String, _ program: String) -> SetupRefusal {
        refusal("another_copy", "Another copy of Burn is loaded: \(label) runs \(program). Nothing was changed.",
                "Uninstall that copy, or log out and in if it is already gone, then rerun.")
    }
    static func orphan(_ pid: Int32) -> SetupRefusal {
        refusal("old_process", "A Burn process (pid \(pid)) runs with no job behind it. Nothing was changed.",
                "Stop it (kill \(pid)), then rerun.")
    }
    static func lockHeld(_ file: URL) -> SetupRefusal {
        refusal("old_process", "\(file.path) is held with no service behind it. Nothing was changed.",
                "Stop the process holding it, then rerun.")
    }
    static func cantLock(_ file: URL, _ error: Error) -> SetupRefusal {
        refusal("not_writable", "\(file.path) could not be locked (\(error.localizedDescription)).",
                "Make it and its folder yours and writable, then rerun.")
    }
    static func stillRunning(_ held: [String]) -> SetupRefusal {
        refusal("still_running", "Burn's service was stopped, but this is still held: \(held.joined(separator: ", ")).",
                "Stop that process, or the one holding that file, then rerun.")
    }
    static func stillLoaded(_ label: String) -> SetupRefusal {
        refusal("still_loaded", "\(label) did not stop within \(Setup.patience) seconds.", "Run launchctl bootout gui/$(id -u)/\(label).")
    }
    static func stopUnknown(_ label: String) -> SetupRefusal {
        refusal("unknown_state", "launchd could not tell within \(Setup.patience) seconds whether \(label) stopped.",
                "Log in at the Mac's screen, then rerun.", needsPerson: true)
    }
    static func cantTell(_ file: URL, _ error: Error) -> SetupRefusal {
        refusal("unknown_state", "Burn could not tell whether \(file.path) is there (\(error.localizedDescription)). "
                + "Nothing was changed.", "Make the folders on that path yours and readable, then rerun.")
    }
    static func notWritable(_ folder: URL) -> SetupRefusal {
        refusal("not_writable", "You can't write to \(folder.path), so Burn can't be set up or removed there. "
                + "Nothing was changed.", "Give yourself write permission on \(folder.path), then rerun.")
    }
    static func otherVolume(_ folder: URL) -> SetupRefusal {
        refusal("other_volume", "\(folder.path) is on another disk than your home folder's Library, and setup swaps the "
                + "app by renaming within one disk. Nothing was changed.",
                "Keep \(folder.path) on the same disk as your home folder, then rerun.")
    }
    static func notStarted(_ label: String) -> SetupRefusal {
        refusal("not_started", "launchd refused to start \(label).", "Read ~/\(BurnPaths.outputName), then rerun.")
    }
    static func notRestarted(_ label: String) -> SetupRefusal {
        refusal("not_restarted", "\(label) is not running again.", "Rerun burn setup: it starts what is missing.")
    }
    /// A refusal as it is; any other error as a step that failed.
    static func step(_ error: Error) -> SetupRefusal {
        (error as? SetupRefusal) ?? refusal("setup_failed", "Setup failed (\(error.localizedDescription)).",
                                            "Rerun the same command.")
    }
    private static func refusal(_ code: String, _ message: String, _ fix: String,
                                needsPerson: Bool = false) -> SetupRefusal {
        SetupRefusal(code: code, message: message, fix: fix, needsPerson: needsPerson)
    }
}
