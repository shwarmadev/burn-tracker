// Runs `codex login --device-auth` for a sign-in finished on any device: Codex prints a link
// and a short one-time code, which go out through `publish`; the person types the code on the
// site and Codex finishes on its own. Nothing is typed back here. When the site has device
// sign-in turned off for the account, it falls back to `codex login` in the browser on this
// Mac and says so through `onBrowserFallback`. The output is scanned as it arrives and never
// kept or logged.
import Darwin
import Foundation
import ProcessExit

public struct DeviceCodeLoginRunner: LoginCommandRunning {
    /// The link and the one-time code, once both are printed. Called at most once.
    let publish: @Sendable (URL, String) throws -> Void
    /// Called once, before the browser sign-in starts, when device sign-in is off.
    let onBrowserFallback: @Sendable () -> Void
    /// Throws when the person gave up; the error comes back unchanged.
    let checkCancelled: @Sendable () throws -> Void
    /// Fifteen minutes over both runs, as the command waits.
    let timeout: Duration
    let tick: Duration

    public init(
        timeout: Duration,
        tick: Duration = .milliseconds(50),
        publish: @escaping @Sendable (URL, String) throws -> Void,
        onBrowserFallback: @escaping @Sendable () -> Void = {},
        checkCancelled: @escaping @Sendable () throws -> Void = {}
    ) {
        self.timeout = timeout
        self.tick = tick
        self.publish = publish
        self.onBrowserFallback = onBrowserFallback
        self.checkCancelled = checkCancelled
    }

    public func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        let deadline = ContinuousClock.now + timeout
        // Right after `login`, so the file-login override that follows stays in place.
        var device = arguments
        device.insert("--device-auth", at: 1)
        var deviceEnvironment = environment
        // Nothing opens on this Mac in device mode.
        deviceEnvironment["BROWSER"] = "/usr/bin/true"
        switch try await runOnce(executable: executable, arguments: device, environment: deviceEnvironment, device: true, deadline: deadline) {
        case .done:
            return
        case .deviceOff:
            onBrowserFallback()
            _ = try await runOnce(executable: executable, arguments: arguments, environment: environment, device: false, deadline: deadline)
        }
    }

    private enum Outcome {
        case done
        case deviceOff
    }

    private func runOnce(executable: URL, arguments: [String], environment: [String: String], device: Bool, deadline: ContinuousClock.Instant) async throws -> Outcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ChildEnvironment.make(for: executable, setting: environment)
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let reader = output.fileHandleForReading.fileDescriptor
        _ = fcntl(reader, F_SETFL, fcntl(reader, F_GETFL) | O_NONBLOCK)
        try process.run()
        try? output.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }

        var scanner = DeviceCodeOutputScanner()
        var published = false
        // Before the exit check too: a CLI that prints and exits at once still signed in.
        func publishOnce() throws {
            if device, !published, let url = scanner.url, let code = scanner.userCode {
                try publish(url, code)
                published = true
            }
        }
        do {
            while true {
                // Read in browser mode too, so the pipe never fills.
                drainPipe(reader) { if device { scanner.append($0) } }
                if device, scanner.deviceAuthOff {
                    await process.stop()
                    return .deviceOff
                }
                if !process.isRunning {
                    if device { drainPipe(reader) { scanner.append($0) } }
                    if device, scanner.deviceAuthOff, !published { return .deviceOff }
                    try publishOnce()
                    guard process.terminationStatus == 0 else { throw ProviderAuthenticatorError.loginFailed }
                    // In device mode no link means no sign-in happened.
                    guard !device || published else { throw ProviderAuthenticatorError.loginFailed }
                    return .done
                }
                // After the exit: a login finished as the stop landed is still a login.
                try Task.checkCancellation()
                try checkCancelled()
                try publishOnce()
                guard ContinuousClock.now < deadline else { throw ProviderAuthenticatorError.timedOut }
                try? await Task.sleep(for: tick)
            }
        } catch {
            await process.stop()
            throw error
        }
    }
}

/// Finds the device link, the one-time code and a "device sign-in is off" notice in what
/// `codex login --device-auth` prints. Keeps only a bounded tail of the output. Wording from
/// openai/codex rust-v0.180.0, codex-rs/login/src/device_code_auth.rs (device_code_prompt,
/// request_user_code) and codex-rs/cli/src/login.rs (finish_login).
struct DeviceCodeOutputScanner {
    private(set) var url: URL?
    private(set) var userCode: String?
    private(set) var deviceAuthOff = false
    private var text = ""
    static let tailLimit = 8 * 1_024

    mutating func append(_ chunk: some Sequence<UInt8>) {
        text += String(decoding: Array(chunk), as: UTF8.self)
        text = Self.strippingEscapes(text)
        // The CLI's answer to a 404 from the user code endpoint, printed after "Error logging in: ".
        if text.lowercased().contains("device code login is not enabled") {
            deviceAuthOff = true
        }
        let words = Self.completeWords(text)
        // Only a link on OpenAI's own sign-in hosts; any other URL printed before it is skipped.
        if url == nil, let found = words.lazy.compactMap(AccountProvider.codex.signInURL).first {
            url = found
        }
        // "2. Enter this one-time code (expires in 15 minutes)", then the code on the next line.
        if userCode == nil, let index = words.indices.dropLast().first(where: {
            words[$0].lowercased() == "one-time" && words[$0 + 1].lowercased() == "code"
        }) {
            userCode = words[(index + 2)...].first(where: Self.looksLikeCode)
        }
        if text.count > Self.tailLimit { text.removeFirst(text.count - Self.tailLimit) }
    }

    /// Words followed by whitespace, so a word cut off at the end of a write is never used.
    private static func completeWords(_ text: String) -> [String] {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if let last = text.last, !last.isWhitespace, !words.isEmpty { words.removeLast() }
        return words
    }

    /// 4 to 12 uppercase letters or digits, with at most one dash in the middle, and at least
    /// one digit or dash (so a shouted word is not taken for a code).
    static func looksLikeCode(_ word: String) -> Bool {
        let parts = word.split(separator: "-", omittingEmptySubsequences: false)
        let letters = word.replacingOccurrences(of: "-", with: "")
        return parts.count <= 2
            && parts.allSatisfy { !$0.isEmpty }
            && (4...12).contains(letters.count)
            && letters.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
            && (parts.count == 2 || letters.contains(where: \.isNumber))
    }

    /// Drops terminal colour codes (ESC [ ... letter), and one cut off at the end.
    private static func strippingEscapes(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}(?:\\[[^@-~]*[@-~]?|[^\\[])?", with: "", options: .regularExpression)
    }
}
