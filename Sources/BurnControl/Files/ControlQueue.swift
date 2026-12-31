// How `burn-control` commands reach the running service: a command drops a request file and waits for
// the answer file. One process (the service) owns the account lock, so a person's changes and
// automatic ones can never overlap.
import Foundation

/// What a person can ask the service to do. The raw value is the spelling in queue files, and the CLI
/// verb for the ones that take no argument.
public enum ControlAction: String, Codable, Sendable, CaseIterable {
    case switchClaude = "switch-claude"
    case switchCodex = "switch-codex"
    case reauthClaude = "reauth-claude"
    case reauthCodex = "reauth-codex"
    case addClaude = "add-claude"
    case addCodex = "add-codex"
    case resetCodex = "reset-codex"
    case removeClaude = "remove-claude"
    case removeCodex = "remove-codex"
    /// `add claude|codex --existing <id>`. Their own verbs, so an older service answers
    /// "update needed" instead of starting a sign-in.
    case addExistingClaude = "add-existing-claude"
    case addExistingCodex = "add-existing-codex"
    case recheckCodexSessions = "recheck-codex-sessions"
    case refresh

    /// Sign-in waits on a person in a browser; everything else answers in seconds.
    public var answerTimeout: TimeInterval {
        ControlAgentSignIn.signInActions.contains(self) ? 15 * 60 : 5 * 60
    }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public internal(set) var id = UUID().uuidString
    public let action: ControlAction
    /// Email, account ID or account UUID, for actions that name an account.
    public internal(set) var account: String? = nil
    public internal(set) var createdAt = Date()
    /// The sign-in URL goes back to the command and the code comes from it (ControlSignIn). Only ever true; absent from the file otherwise.
    public internal(set) var pasteCode: Bool? = nil

    func answer(_ ok: Bool, _ message: String, _ code: String? = nil, fix: String? = nil,
                data: [String: ControlJSON]? = nil, needsPerson: Bool? = nil) -> ControlResponse {
        ControlResponse(id: id, ok: ok, message: message, code: code, fix: fix, needsPerson: needsPerson, data: data)
    }

    func answer(_ refusal: ControlAnswer) -> ControlResponse {
        answer(refusal.ok, refusal.message, refusal.code, fix: refusal.fix, needsPerson: refusal.needsPerson)
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public let id: String
    public let ok: Bool
    public let message: String
    /// The rest of the answer shape (ControlAnswer). All optional and absent when nil, so an
    /// older command reads a newer service's answer, and an older service's answer reads here.
    public var code: String? = nil
    public var fix: String? = nil
    public var needsPerson: Bool? = nil
    public var data: [String: ControlJSON]? = nil
}

/// Request and answer files under one folder. Writes go through a temporary file and a
/// rename, so neither side ever reads half a file.
public struct ControlQueue: Sendable {
    /// A request the service has not picked up in this long is stale: acting on it later
    /// (say after a restart) would surprise whoever asked, so it is answered, not run. The
    /// command takes its request back after 30 seconds, so nobody is still waiting by then.
    public static let requestLifetime: TimeInterval = 35

    public static func isExpired(_ request: ControlRequest, now: Date) -> Bool {
        now.timeIntervalSince(request.createdAt) > requestLifetime
    }

    public let directory: URL
    var requests: URL { directory.appending(path: "requests", directoryHint: .isDirectory) }
    var claimed: URL { directory.appending(path: "claimed", directoryHint: .isDirectory) }
    var responses: URL { directory.appending(path: "responses", directoryHint: .isDirectory) }
    /// The sign-in bridge's files, one set per request (ControlSignIn).
    var signIn: URL { directory.appending(path: "signin", directoryHint: .isDirectory) }

    public func prepare() throws {
        for folder in [directory, requests, claimed, responses, signIn] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    public func submit(_ request: ControlRequest) throws {
        try prepare()
        try StateFile.write(request, to: requests.appending(path: "\(request.id).json"))
    }

    /// Takes every waiting request, oldest first. A request is moved to `claimed` before it
    /// is returned, so a caller withdrawing it at the same moment can tell it was taken.
    public func claim() -> [ControlRequest] {
        var taken: [ControlRequest] = []
        for file in Self.files(in: requests) where file.pathExtension == "json" {
            let target = claimed.appending(path: file.lastPathComponent)
            guard rename(file.path, target.path) == 0 else { continue }
            // Unreadable, an action this build does not know (say a verb an older build
            // spelled differently) or an id that is not its file's UUID: removed without running.
            guard let request = Self.request(in: target) else {
                try? FileManager.default.removeItem(at: target)
                continue
            }
            taken.append(request)
        }
        return taken.sorted { $0.createdAt < $1.createdAt }
    }

    /// The answer replaces the claim, then that one file moves to `responses`: a crash in between leaves the request
    /// answered, never both claimed and answered.
    public func answer(_ response: ControlResponse) throws {
        let claim = claimed.appending(path: "\(response.id).json")
        try StateFile.write(response, to: claim)
        try deliver(claim)
    }

    private func deliver(_ answered: URL) throws {
        guard rename(answered.path, responses.appending(path: answered.lastPathComponent).path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// At start: a request the last run answered keeps that answer, and `cutShort` answers the rest.
    func settleClaims(_ cutShort: (ControlRequest) -> ControlResponse) {
        for request in orphans() { try? answer(cutShort(request)) }
        for file in Self.files(in: claimed) where Self.isAnswer(file) { try? deliver(file) }
    }

    /// The answer, if there is one yet. Reading it removes it.
    public func takeResponse(id: String) -> ControlResponse? {
        let file = responses.appending(path: "\(id).json")
        guard let response = StateFile.read(file, as: ControlResponse.self) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return response
    }

    /// An answer is queued for `id`, not yet taken. Reads nothing.
    public func hasResponse(id: String) -> Bool {
        FileManager.default.fileExists(atPath: responses.appending(path: "\(id).json").path)
    }

    /// True when the service claimed the request and then removed it without an answer: an
    /// older build that does not know the action (see `claim`). Call after `takeResponse`
    /// found nothing. An answered claim moves to `responses`, so a request in neither folder
    /// with no answer was dropped.
    public func wasDropped(id: String) -> Bool {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: requests.appending(path: "\(id).json").path),
              !manager.fileExists(atPath: claimed.appending(path: "\(id).json").path) else { return false }
        return !manager.fileExists(atPath: responses.appending(path: "\(id).json").path)
    }

    /// Takes a request back if the service has not claimed it. False means it was claimed.
    public func withdraw(id: String) -> Bool {
        unlink(requests.appending(path: "\(id).json").path) == 0
    }

    /// Requests left in `claimed` by a service that stopped mid-action. They are answered as
    /// interrupted on the next start rather than run again.
    public func orphans() -> [ControlRequest] {
        Self.files(in: claimed).compactMap(Self.request(in:))
    }

    private static func files(in folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    private static func isAnswer(_ file: URL) -> Bool { StateFile.read(file, as: ControlResponse.self) != nil }

    /// The request a file holds, or nil when it can't be read or its `id` is not a UUID equal to
    /// the file's name. The answer's path is built from the `id`, so nothing else is trusted
    /// (`submit` always names the file `<id>.json`, and every id is a UUID).
    private static func request(in file: URL) -> ControlRequest? {
        guard let request = StateFile.read(file, as: ControlRequest.self),
              UUID(uuidString: request.id) != nil,
              file.lastPathComponent == "\(request.id).json" else { return nil }
        return request
    }

    /// On start, after `settleClaims`: clears files in `claimed` that can't be read, what a sign-in
    /// the last run never finished left in `signin`, and answers nobody took within a day. A claim
    /// whose answer could not be delivered waits for the next start, as long as an answer would.
    public func removeLeftovers(now: Date) {
        func expired(_ file: URL) -> Bool {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            return now.timeIntervalSince(modified) > 24 * 60 * 60
        }
        let unread = Self.files(in: claimed).filter { Self.request(in: $0) == nil && !Self.isAnswer($0) }
        // Kept sign-in answers stay: `code --id` may not have read them yet, and
        // `ControlAgentSignIn.removeExpiredResults` deletes them after their time.
        let unfinished = Self.files(in: signIn).filter { $0.pathExtension != "result" }
        let old = (Self.files(in: claimed) + Self.files(in: responses)).filter(expired)
        for file in unread + unfinished + old { try? FileManager.default.removeItem(at: file) }
    }
}
