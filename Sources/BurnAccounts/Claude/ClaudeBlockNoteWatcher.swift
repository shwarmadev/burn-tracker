import Darwin
import Foundation

/// Reacts to new block notes within one tick, in the notes file or waiting beside it.
///
/// Deliberately `stat`-polled rather than kqueue-backed: a kqueue on the file dies silently
/// when it is compacted and needs a second watcher on the directory plus re-arm logic, which
/// is more failure modes than a cheap `stat` every few seconds is worth.
public actor ClaudeBlockNoteWatcher {
    private let path: URL
    private let interval: Duration
    private let react: @Sendable () async -> Void
    private var task: Task<Void, Never>?
    /// Size, inode and modification time of the notes file and of the folder of waiting ones, each nil when missing.
    /// Nil before the first tick.
    private var signature: [[Int]?]?

    public init(
        path: URL,
        interval: Duration = .seconds(5),
        react: @escaping @Sendable () async -> Void
    ) {
        self.path = path
        self.interval = interval
        self.react = react
    }

    public func start() {
        guard task == nil else { return }
        let interval = interval
        task = Task { [weak self] in
            while !Task.isCancelled {
                // The owner is gone; nothing left to poll for.
                guard let self else { return }
                await self.tick()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    /// The first tick fires when the file already exists: a block written while the app was
    /// down must still be honoured, which is exactly the restart case this feature exists
    /// for. With no file there is nothing to honour, so launch costs no extra refresh.
    private func tick() async {
        let current = read()
        let changed = signature.map { $0 != current } ?? current.contains { $0 != nil }
        signature = current
        if changed { await react() }
    }

    private func read() -> [[Int]?] {
        [path, ClaudeBlockNotesFile(path: path).waiting].map { path in
            var info = stat()
            guard stat(path.path, &info) == 0 else { return nil }
            return [Int(info.st_size), Int(truncatingIfNeeded: info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
    }
}
