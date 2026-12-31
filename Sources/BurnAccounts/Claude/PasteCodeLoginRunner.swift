// Runs `claude auth login` for a sign-in finished on another device, for
// `burn-control ... --paste-code` when nobody sits at the service's Mac. The sign-in URL Claude
// prints goes out through `showURL`; the code pasted on the other side comes back through
// `pollCode` and goes to the CLI's stdin. The code is never in argv, the environment or a log.
import Darwin
import Foundation
import ProcessExit

public struct PasteCodeLoginRunner: LoginCommandRunning {
    /// Hands the sign-in URL to whoever will open it, with the time the wait ends. Called once.
    let showURL: @Sendable (URL, Date) throws -> Void
    /// The pasted code once it has arrived, nil while still waiting. Must not block; throws
    /// when the person gave up.
    let pollCode: @Sendable () throws -> String?
    /// Throws when the person gave up. Checked every tick until the code is sent, so giving up
    /// before Claude prints a URL stops it too; after that, Claude is left to finish.
    let checkCancelled: @Sendable () throws -> Void
    /// Fifteen minutes over the whole run, as the command waits (ControlQueue).
    let timeout: Duration
    let tick: Duration

    public init(
        timeout: Duration = .seconds(900),
        tick: Duration = .milliseconds(50),
        showURL: @escaping @Sendable (URL, Date) throws -> Void,
        pollCode: @escaping @Sendable () throws -> String?,
        checkCancelled: @escaping @Sendable () throws -> Void = {}
    ) {
        self.timeout = timeout
        self.tick = tick
        self.showURL = showURL
        self.pollCode = pollCode
        self.checkCancelled = checkCancelled
    }

    public func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // Nothing opens on this Mac; the URL goes to where the person is instead.
        var setting = environment
        setting["BROWSER"] = "/usr/bin/true"
        process.environment = ChildEnvironment.make(for: executable, setting: setting)
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        // A CLI that exits before reading must not kill the service with SIGPIPE, and reads
        // must never block the loop.
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        _ = fcntl(reader, F_SETFL, fcntl(reader, F_GETFL) | O_NONBLOCK)
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }

        var scanner = LoginOutputScanner()
        var phase = Phase.waitingForURL
        let deadline = ContinuousClock.now + timeout
        let endsAt = Date().addingTimeInterval(Double(timeout.components.seconds))
        do {
            while true {
                drainPipe(reader) { scanner.append($0) }
                if !process.isRunning {
                    guard process.terminationStatus == 0 else { throw ProviderAuthenticatorError.loginFailed }
                    // No URL means no sign-in happened, whatever the exit status says. After the URL,
                    // a clean exit is success even with no code sent: a browser on this Mac can
                    // finish through Claude's local callback. The caller still checks the account.
                    guard scanner.url != nil else { throw ProviderAuthenticatorError.loginFailed }
                    return
                }
                // After the exit: a login finished as the stop landed is still a login.
                try Task.checkCancellation()
                switch phase {
                case .waitingForURL:
                    try checkCancelled()
                    if let url = scanner.url {
                        try showURL(url, endsAt)
                        phase = .waitingForCode
                    }
                case .waitingForCode:
                    try checkCancelled()
                    if let code = try pollCode() {
                        let line = Data((code + "\n").utf8)
                        let written = line.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
                        guard written == line.count else { throw ProviderAuthenticatorError.loginFailed }
                        try? input.fileHandleForWriting.close()
                        phase = .sent(prompts: scanner.prompts)
                    }
                case let .sent(prompts):
                    // Claude asks again when it refuses the code's format, and then waits on.
                    guard scanner.prompts <= prompts else { throw ProviderAuthenticatorError.loginFailed }
                    // Claude refuses half a code ("full code") and waits on without asking again.
                    guard !scanner.refusedPartialCode else { throw ProviderAuthenticatorError.partialCode }
                }
                guard ContinuousClock.now < deadline else { throw ProviderAuthenticatorError.timedOut }
                try? await Task.sleep(for: tick)
            }
        } catch {
            await process.stop()
            // Unchanged: the only errors here are this runner's own, task cancellation, and what
            // the callbacks threw (a cancel note, a bad code), which callers tell apart.
            throw error
        }
    }

    private enum Phase {
        case waitingForURL
        case waitingForCode
        case sent(prompts: Int)
    }
}

/// Hands `take` everything a non-blocking pipe holds now.
func drainPipe(_ descriptor: Int32, _ take: (ArraySlice<UInt8>) -> Void) {
    var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
    while true {
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count > 0 else {
            if count < 0, errno == EINTR { continue }
            return
        }
        take(buffer.prefix(count))
    }
}

/// Finds the sign-in URL and counts the paste prompts in what `claude auth login` prints, as
/// it arrives. Keeps only a small unread tail (a URL or prompt split across two writes), never
/// the whole output, so a flood of output costs nothing and nothing is kept for a log.
struct LoginOutputScanner {
    private(set) var url: URL?
    /// How many times Claude has asked for the code.
    private(set) var prompts = 0
    private var tail: [UInt8] = []
    /// Longer than any sign-in URL; a "URL" that never ends within it is dropped.
    static let tailLimit = 8 * 1_024
    private static let scheme = Array("https://".utf8)
    private static let prompt = Array("Paste code here".utf8)
    private static let partial = Array("full code".utf8)
    /// Claude said the code it got was only part of one.
    private(set) var refusedPartialCode = false

    mutating func append(_ chunk: some Sequence<UInt8>) {
        tail.append(contentsOf: chunk)
        while url == nil, let start = tail.firstRange(of: Self.scheme) {
            // Complete only once followed by the BEL or ESC that closes an OSC 8 link, or by
            // whitespace, so a URL split across two writes is never cut short.
            guard var end = tail[start.lowerBound...].firstIndex(where: Self.endsURL) else {
                tail.removeSubrange(..<start.lowerBound)
                if tail.count > Self.tailLimit { tail.removeAll() }
                return
            }
            // A link the CLI broke over lines with a literal newline: the next line continues it when
            // it is nothing but URL characters up to its own newline. Waits for that line to end.
            var link = Array(tail[start.lowerBound..<end])
            while let next = Self.continuation(of: tail, at: end) {
                guard let line = next else {
                    tail.removeSubrange(..<start.lowerBound)
                    if tail.count > Self.tailLimit { tail.removeAll() }
                    return
                }
                link += tail[line]
                end = line.upperBound
            }
            // Only a link on Claude's own sign-in hosts; any other URL printed before it is skipped.
            url = AccountProvider.claude.signInURL(String(decoding: link, as: UTF8.self))
            tail.removeSubrange(..<end)
        }
        if tail.firstRange(of: Self.partial) != nil { refusedPartialCode = true }
        while let found = tail.firstRange(of: Self.prompt) {
            prompts += 1
            tail.removeSubrange(..<found.upperBound)
        }
        // Keep just enough to finish a scheme or prompt cut off at the end of this write.
        let keep = Self.prompt.count - 1
        if tail.count > keep { tail.removeFirst(tail.count - keep) }
    }

    /// After a link that ended at `end`: the next line's range when it continues the link, `.some(nil)`
    /// when it can't tell yet (the line hasn't ended), nil when it doesn't (the link ended at
    /// something other than a newline, or the next line is empty or holds anything but URL characters).
    private static func continuation(of tail: [UInt8], at end: Int) -> Range<Int>?? {
        var index = end
        if index < tail.count, tail[index] == 0x0D { index += 1 }
        guard index < tail.count else { return tail[end] == 0x0D ? .some(nil) : nil }
        guard tail[index] == 0x0A else { return nil }
        let from = index + 1
        var cursor = from
        while cursor < tail.count {
            let byte = tail[cursor]
            if byte == 0x0A || byte == 0x0D { return cursor > from ? .some(from..<cursor) : nil }
            guard byte > 0x20, byte < 0x7F else { return nil }
            cursor += 1
        }
        return .some(nil)
    }

    private static func endsURL(_ byte: UInt8) -> Bool {
        [0x07, 0x1B, 0x20, 0x09, 0x0A, 0x0D].contains(byte)
    }
}
