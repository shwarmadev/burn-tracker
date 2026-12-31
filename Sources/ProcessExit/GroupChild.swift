// A child started in its own process group, so a timeout stops everything it started.
//
// Foundation's `Process` keeps the child in Burn's group, so `stop()` reaches only the child: a
// grandchild that ignores SIGTERM outlives the timeout. `GroupChild` spawns with
// POSIX_SPAWN_SETPGROUP and signals the whole group. It reaps only its own pid (waitpid on that
// pid, never -1), so it never steals another child's exit, and only after the group's SIGKILL
// (`finish`), so the group id can't be reused while Burn still signals it. Every wait is bounded.
import Darwin
import Dispatch
import Foundation

public enum GroupChildError: Error, Equatable, Sendable {
    /// posix_spawn failed with this errno (say ENOENT for a missing binary).
    case spawnFailed(Int32)
}

public final class GroupChild: Sendable {
    /// The child's pid, which is also its process group id.
    public let pid: pid_t

    private init(pid: pid_t) { self.pid = pid }

    /// Spawns `executable` with exactly `arguments` and `environment`: stdin from /dev/null,
    /// stdout into `stdout`'s write end, stderr to /dev/null, no other descriptor inherited, and
    /// default signal handling. Hand `stdout` to `PipeDrain` next; it closes Burn's write end.
    public static func spawn(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        stdout: Pipe
    ) throws(GroupChildError) -> GroupChild {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Own group (pgid = its pid); only the descriptors named below cross over.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        guard result == 0, pid > 0 else { throw .spawnFailed(result) }
        return GroupChild(pid: pid)
    }

    /// True once the child (the group leader) has exited, without reaping it or holding a thread.
    /// The leader stays a zombie until `finish()`, so its pid, which is the group id, is not reused.
    public func exited(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !leaderExited() {
            guard ContinuousClock.now < deadline else { return false }
            await pollTick()
        }
        return true
    }

    /// Ends a run, whatever its outcome: SIGTERM to the group, up to `grace` for it to go, SIGKILL
    /// to the group, and only then reap the leader. Reaping last keeps the group id ours until the
    /// KILL is sent, so it can never reach an unrelated group that reused the id. Returns the
    /// leader's exit code (128 + signal for a death by signal), or nil if it could not be reaped
    /// within `reap`; then a background thread reaps it whenever it goes. Call once.
    @discardableResult
    public func finish(grace: Duration = .seconds(1), reap: Duration = .seconds(5)) async -> Int32? {
        guard pid > 1 else { return nil } // killpg(0 or 1, …) would reach Burn's own group or every process.
        killpg(pid, SIGTERM)
        let graceEnd = ContinuousClock.now + grace
        // Fails (ESRCH, or EPERM for a zombie-only group on Darwin) once nothing live is left.
        while killpg(pid, 0) == 0, ContinuousClock.now < graceEnd { await pollTick() }
        killpg(pid, SIGKILL)
        let reapEnd = ContinuousClock.now + reap
        while true {
            var raw: Int32 = 0
            let result = waitpid(pid, &raw, WNOHANG)
            if result == pid {
                let signal = raw & 0x7f
                return signal == 0 ? (raw >> 8) & 0xff : 128 + signal
            }
            if result < 0, errno != EINTR { return nil } // ECHILD: not ours to reap.
            guard ContinuousClock.now < reapEnd else {
                let pid = pid
                Thread.detachNewThread { var raw: Int32 = 0; _ = waitpid(pid, &raw, 0) }
                return nil
            }
            await pollTick()
        }
    }

    /// waitid with WNOWAIT: sees the exit but leaves the zombie in place.
    private func leaderExited() -> Bool {
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if result != 0 { return errno != EINTR } // ECHILD: gone already; nothing to wait for.
        return info.si_pid == pid
    }
}
