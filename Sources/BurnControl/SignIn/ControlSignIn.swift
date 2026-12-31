// The sign-in bridge, which also works over SSH with nobody at the service's Mac: the service publishes Claude's sign-in URL as a file and makes a FIFO for the
// code; the command prints the URL and writes the pasted code into the FIFO. The code passes
// through kernel memory only and never lands in a file, so nothing outlives the sign-in, even
// a crash. All of it lives in `control/signin/` (0700), cleared when the action ends and on
// every start.
import BurnAccounts
import BurnCore
import Darwin
import Foundation

/// Paths for one request's sign-in. Both sides build it from the request id.
public struct ControlSignInFiles: Equatable, Sendable {
    public let directory: URL
    public let id: String

    /// Nil unless `id` is a UUID, so it can never name a path outside the folder.
    public init?(directory: URL, id: String) {
        guard UUID(uuidString: id) != nil else { return nil }
        self.directory = directory
        self.id = id
    }

    var url: URL { directory.appending(path: "\(id).url") }
    var code: URL { directory.appending(path: "\(id).code") }
    var cancel: URL { directory.appending(path: "\(id).cancel") }
    /// When the wait ends and, for Codex, the short code typed on the site. Written before the
    /// URL, so a command that sees the URL sees these too.
    var details: URL { directory.appending(path: "\(id).json") }

    /// The sign-in reads a code through its FIFO (Claude's paste sign-in). Never follows a link.
    static func hasFIFO(_ files: ControlSignInFiles) -> Bool {
        var status = stat()
        return lstat(files.code.path, &status) == 0 && status.st_mode & S_IFMT == S_IFIFO
    }

    /// Every sign-in open now: each one whose URL or details are published, and the one the
    /// agent note names (its answer may still be unread).
    static func open(in directory: URL) -> [ControlSignInFiles] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var ids = Set(names.filter { $0.hasSuffix(".url") }.map { String($0.dropLast(4)) })
        ids.formUnion(names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) })
        if let data = try? Data(contentsOf: agentFile(in: directory)) { ids.insert(String(decoding: data, as: UTF8.self)) }
        return ids.sorted().compactMap { ControlSignInFiles(directory: directory, id: $0) }
    }

    /// Holds the request id of the sign-in an agent started and has not read the answer of.
    /// An id only, nothing secret.
    static func agentFile(in directory: URL) -> URL { directory.appending(path: "agent") }

    func remove() {
        for file in [url, code, cancel, details] { unlink(file.path) }
    }
}

/// The service's side, for one sign-in. Not thread-safe; the login runner calls it from one task.
final class ControlSignInChannel: @unchecked Sendable {
    let files: ControlSignInFiles
    private var reader: Int32 = -1
    private var received: [UInt8] = []

    init(files: ControlSignInFiles) {
        self.files = files
    }

    deinit { close() }

    /// The login runner for this sign-in: Claude's URL goes out through `publish`, the code
    /// comes back through `pollCode`.
    var loginRunner: PasteCodeLoginRunner {
        PasteCodeLoginRunner(
            showURL: { try self.publish($0, endsAt: $1) },
            pollCode: { try self.pollCode() },
            checkCancelled: { try self.checkCancelled() }
        )
    }

    /// Throws once the command gave up (a cancel note), from the start of the sign-in on.
    func checkCancelled() throws {
        if FileManager.default.fileExists(atPath: files.cancel.path) { throw ControlSignInError.cancelled }
    }

    /// Makes the FIFO and opens it for reading, then publishes the URL, so the command never
    /// sees a URL without a reader waiting behind it.
    /// `userCode`: Codex's device sign-in, where the person types a short code on the site and
    /// nothing is pasted back, so no FIFO is made.
    func publish(_ url: URL, endsAt: Date, userCode: String? = nil) throws {
        if userCode == nil {
            unlink(files.code.path)
            guard mkfifo(files.code.path, 0o600) == 0 else { throw ControlSignInError.unavailable }
            reader = open(files.code.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            guard reader >= 0 else { throw ControlSignInError.unavailable }
        }
        try writeDetails(ControlSignInDetails(endsAt: endsAt, userCode: userCode))
        try write(Data(url.absoluteString.utf8), to: files.url)
    }

    /// Codex fell back to the browser on this Mac: says so, with no URL.
    func publishBrowserFallback(endsAt: Date) throws {
        try writeDetails(ControlSignInDetails(endsAt: endsAt, browserOnThisMac: true))
    }

    private func writeDetails(_ details: ControlSignInDetails) throws {
        try write(JSONEncoder.control.encode(details), to: files.details)
    }

    /// Owner only, like the FIFO.
    private func write(_ data: Data, to file: URL) throws {
        do { try PrivateAtomicFile.replace(file, with: data) } catch { throw ControlSignInError.unavailable }
    }

    /// The code once a whole line has arrived; nil while waiting. Throws when the command gave
    /// up (a cancel note) or the code is not one Burn passes on. The FIFO is gone once a line
    /// is read, so nothing more can be written.
    func pollCode() throws -> String? {
        try checkCancelled()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while reader >= 0 {
            let count = Darwin.read(reader, &buffer, buffer.count)
            guard count > 0 else { break }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count <= 1_024 else { throw ControlSignInError.invalidCode }
        }
        guard let newline = received.firstIndex(of: 0x0A) else { return nil }
        let code = String(decoding: received[..<newline], as: UTF8.self)
        received = []
        close()
        unlink(files.code.path)
        guard SignInCode.valid(code) else { throw ControlSignInError.invalidCode }
        return code
    }

    /// When the action ends, however it ends.
    func finish() {
        close()
        files.remove()
    }

    private func close() {
        if reader >= 0 { Darwin.close(reader) }
        reader = -1
    }
}

/// The command's side of the files.
enum ControlSignInRelay {
    /// The URL the service published, once it is there.
    static func url(_ files: ControlSignInFiles) -> URL? {
        guard
            let data = try? Data(contentsOf: files.url),
            let url = URL(string: String(decoding: data, as: UTF8.self)),
            url.scheme == "https"
        else { return nil }
        return url
    }

    static func details(_ files: ControlSignInFiles) -> ControlSignInDetails? {
        StateFile.read(files.details)
    }

    /// Writes the code into the service's FIFO. Only ever opens an existing FIFO with a reader
    /// behind it, never creates a file, so a late paste writes nothing anywhere.
    static func send(_ code: String, to files: ControlSignInFiles) throws {
        let writer = open(files.code.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW)
        guard writer >= 0 else { throw ControlSignInError.notWaiting }
        defer { Darwin.close(writer) }
        // The service may close its end between the open and the write: EPIPE, not a SIGPIPE
        // that kills the command.
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        var status = stat()
        // The service's own FIFO only: this user's, 0600, checked on the opened descriptor.
        guard fstat(writer, &status) == 0, status.st_mode & S_IFMT == S_IFIFO,
              status.st_uid == getuid(), status.st_mode & 0o777 == 0o600 else { throw ControlSignInError.notWaiting }
        let line = Array((code + "\n").utf8)
        guard Darwin.write(writer, line, line.count) == line.count else { throw ControlSignInError.notWaiting }
    }

    /// Tells the service to stop waiting for a code. Holds nothing.
    static func cancel(_ files: ControlSignInFiles) {
        FileManager.default.createFile(atPath: files.cancel.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
}

/// What the service publishes beside the URL.
struct ControlSignInDetails: Codable, Equatable {
    let endsAt: Date
    var userCode: String? = nil
    /// Codex's site has device sign-in off for this account, so `codex login` opened the
    /// browser on the service's Mac instead. No URL is published.
    var browserOnThisMac: Bool? = nil
}

enum ControlSignInError: Error, Equatable {
    case unavailable
    case cancelled
    case invalidCode
    case notWaiting
    /// The login could not be saved, so the person is never asked to sign in.
    case cannotSave
}

/// Where the command reads the pasted code from. Never blocks: polled from the answer loop.
protocol CodePrompt: AnyObject {
    /// Hides what is typed.
    func start()
    /// A whole line once typed, `.eof` when input ended, nil while waiting.
    func poll() -> CodePromptInput?
    /// Shows what is typed again and drops anything typed but not yet read, so half a code
    /// never reaches the shell. Safe to call more than once.
    func restore()
}

enum CodePromptInput: Equatable {
    case line(String)
    case eof
}

/// The terminal: echo off, canonical mode kept so a line arrives whole.
final class TerminalCodePrompt: CodePrompt {
    private let descriptor: Int32
    private var saved: termios?
    private var pending: [UInt8] = []

    init(descriptor: Int32 = STDIN_FILENO) {
        self.descriptor = descriptor
    }

    func start() {
        var settings = termios()
        guard saved == nil, tcgetattr(descriptor, &settings) == 0 else { return }
        saved = settings
        settings.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(descriptor, TCSANOW, &settings)
    }

    func poll() -> CodePromptInput? {
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&ready, 1, 0) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 1_024)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0 { return errno == EAGAIN || errno == EINTR ? nil : .eof }
        if count == 0 { return .eof }
        pending.append(contentsOf: buffer.prefix(count))
        // A line far longer than any code is handed over as it is, for the caller to refuse.
        guard let newline = pending.firstIndex(of: 0x0A) ?? (pending.count > 4_096 ? pending.endIndex : nil) else { return nil }
        let line = String(decoding: pending[..<newline], as: UTF8.self)
        pending.removeSubrange(..<min(newline + 1, pending.endIndex))
        return .line(line)
    }

    func restore() {
        guard var settings = saved else { return }
        // Drop unread input: a partly typed code would otherwise echo and run as a shell
        // command once the command exits. Not TCSAFLUSH, which first waits for output to drain
        // and so can hang on a dead SSH session.
        tcflush(descriptor, TCIFLUSH)
        tcsetattr(descriptor, TCSANOW, &settings)
        saved = nil
        pending = []
    }
}

/// The command's half of the sign-in, ticked from the loop that waits for the answer: prints the URL once the service
/// publishes it, then for Claude reads the code and sends it. Codex's code is typed on the site.
@MainActor
final class ControlPasteRelay {
    enum State: Equatable {
        case waitingForURL
        case prompting
        /// Codex: the person finishes it on the site, or in the browser.
        case waitingForPerson
        /// The code went, or the person gave up: nothing more to do but wait for the answer.
        case done
    }

    let files: ControlSignInFiles
    private let prompt: any CodePrompt
    private let output: (String) -> Void
    private(set) var state = State.waitingForURL
    /// When input ended before a code: the service was told to stop, so its answer should
    /// come at once. The command stops waiting soon after even if it never does.
    private(set) var gaveUpAt: Date?

    init(files: ControlSignInFiles, prompt: any CodePrompt, output: @escaping (String) -> Void) {
        self.files = files
        self.prompt = prompt
        self.output = output
    }

    func tick() {
        switch state {
        case .waitingForURL:
            guard let url = ControlSignInRelay.url(files) else {
                guard ControlSignInRelay.details(files)?.browserOnThisMac == true else { return }
                output("\(ControlAgentSignIn.browserOpened) Finish it there.\n")
                state = .waitingForPerson
                return
            }
            output("Open this link on any device and sign in:\n\(url.absoluteString)\n\n")
            if let userCode = ControlSignInRelay.details(files)?.userCode {
                output("Then type this code there: \(userCode)\n")
                state = .waitingForPerson
            } else {
                output("Paste the code: ")
                prompt.start()
                state = .prompting
            }
        case .prompting:
            switch prompt.poll() {
            case nil:
                return
            case .eof:
                prompt.restore()
                ControlSignInRelay.cancel(files)
                output("\nInput ended before a code was pasted.\n")
                state = .done
                gaveUpAt = Date()
            case .line(let line):
                let code = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !code.isEmpty else {
                    output("\nPaste the code: ")
                    return
                }
                guard SignInCode.valid(code) else {
                    output("\nThat is not a sign-in code. Paste the code: ")
                    return
                }
                // A double-click selects only up to the `#`; Claude then waits on silently.
                guard SignInCode.whole(code) else {
                    output("\n\(ControlAgentSignIn.partialMessage)\nPaste the code: ")
                    return
                }
                prompt.restore()
                do {
                    try ControlSignInRelay.send(code, to: files)
                    output("\nCode sent. Finishing sign-in...\n")
                } catch {
                    output("\nThe service is no longer waiting for a code.\n")
                }
                state = .done
            }
        case .waitingForPerson, .done:
            return
        }
    }

    /// The answer came: shows typing again. The service has already stopped waiting.
    func finish() {
        prompt.restore()
        if state == .prompting { output("\n") }
        state = .done
    }

    /// Interrupted: shows typing again and tells the service to stop waiting for a code.
    func cancel() {
        prompt.restore()
        if state != .done { ControlSignInRelay.cancel(files) }
        state = .done
    }
}
