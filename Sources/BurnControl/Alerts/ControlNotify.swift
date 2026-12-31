// `burn-control notify`, the receiving end of AlertRelay. Reads one small JSON alert on stdin,
// checks every field, and drops it in the control folder's inbox. The service takes it from there and
// shows it the way it shows its own alerts (AlertDelivery), once per ID. Nothing from stdin is ever run
// or put into a script.
import BurnCore
import Foundation

enum ControlNotify {
    /// 0 taken, 2 refused (bad input), 1 could not be saved.
    static func run(stdin: FileHandle = .standardInput, inbox: URL) -> Int32 {
        guard let data = try? stdin.read(upToCount: RelayedAlert.maxBytes + 1), let alert = RelayedAlert.parse(data) else {
            FileHandle.standardError.write(Data("burn-control notify: expected one Burn sign-in alert as JSON on stdin\n".utf8))
            return 2
        }
        return save(alert, inbox: inbox) ? 0 : 1
    }

    static func save(_ alert: RelayedAlert, inbox: URL) -> Bool {
        do {
            // The ID passed `parse`, so it is safe as a file name.
            try PrivateAtomicFile.write(JSONEncoder().encode(alert), to: inbox.appending(path: "\(alert.id).json"))
            return true
        } catch {
            FileHandle.standardError.write(Data("burn-control notify: could not save the alert\n".utf8))
            return false
        }
    }

    /// The service's side: at most `limit` valid alerts per call, oldest first, each file removed once
    /// read; the rest wait for the next call. An invalid file, or one older than `maxAge`, is removed
    /// unread, so a backlog can neither flood the person nor grow without end.
    static let maxAge: TimeInterval = 86_400

    static func take(inbox: URL, limit: Int, now: Date = Date()) -> [RelayedAlert] {
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = files.filter { $0.pathExtension == "json" }.map { file in
            (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { ($0.1, $0.0.path) < ($1.1, $1.0.path) }
        var taken: [RelayedAlert] = []
        for (file, modified) in dated {
            if now.timeIntervalSince(modified) > maxAge {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard taken.count < limit else { continue }
            defer { try? FileManager.default.removeItem(at: file) }
            if let alert = (try? Data(contentsOf: file)).flatMap(RelayedAlert.parse) {
                taken.append(alert)
            }
        }
        return taken
    }
}
