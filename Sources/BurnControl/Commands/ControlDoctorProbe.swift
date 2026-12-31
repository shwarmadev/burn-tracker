import BurnAccounts
import Darwin
import Foundation

/// What doctor reads from the Mac besides plain files.
struct ControlDoctorProbe: Sendable {
    /// A launchd job in this user's GUI session, as `Launchd.job` answers.
    var job: @Sendable (_ label: String) async throws -> LaunchdJob?
    /// When a process started. Nil when it is gone.
    var processStart: @Sendable (_ pid: Int32) -> Date?
    /// `codesign --verify --deep --strict` passes on the app.
    var signatureVerifies: @Sendable (_ app: URL) async -> Bool
    /// Some process runs from the app's main executable.
    var appRunning: @Sendable (_ app: URL) -> Bool
    var read: @Sendable (_ file: URL) -> Data? = { try? Data(contentsOf: $0) }
    /// A `claude` or `codex` the CLI search here refused, when it found no safe one.
    var refusedCLI: @Sendable (_ provider: String, _ home: URL) -> BinaryTrust.Refusal? = { _, _ in nil }
}

extension ControlDoctorProbe {
    /// The real Mac, by the same tools setup uses, sysctl for start times, and the CLI search.
    static let live = ControlDoctorProbe(
        job: { label in try await blocking { try Launchctl(limit: patience).job(label) } },
        processStart: { pid in
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
            let start = info.kp_proc.p_un.__p_starttime
            return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        },
        signatureVerifies: { app in (try? await blocking { try Mac(limit: patience).verify(app) }) != nil },
        appRunning: { app in
            guard let program = Bundle(url: app)?.executableURL?.resolvingSymlinksInPath() else { return false }
            return !Mac().processes(running: program).isEmpty
        },
        refusedCLI: { provider, home in
            guard let search = CLILocator(rawValue: provider)?.search(home: home, environment: ProcessInfo.processInfo.environment),
                  search.found == nil else { return nil }
            // An absolute path is the likelier culprit than a relative PATH entry.
            return search.refused.first { $0.path.hasPrefix("/") } ?? search.refused.first
        }
    )

    /// How long doctor waits for one tool: someone is waiting for its answer.
    private static let patience: Duration = .seconds(10)
}
