import Darwin
import Foundation
import Testing
@testable import BurnAccounts

/// `DeviceCodeLoginRunner` against a fake `codex` shell script. Never the real `codex login`.
@Suite("Codex device sign-in runner")
struct DeviceCodeLoginRunnerTests {
    static let url = "https://auth.openai.com/codex/device"
    static let userCode = "WXYZ-12345"
    static let arguments = ["login", "-c", #"cli_auth_credentials_store="file""#]

    @Test("the real CLI's prompt, colour codes and all, passes on the link and the code, with --device-auth right after login and the file override kept")
    func realPrompt() async throws {
        let fake = try FakeCLI.codex(mode: "real")
        defer { fake.remove() }
        let seen = Seen()

        try await fake.runner(seen).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)

        #expect(seen.published == [Published(url: URL(string: Self.url)!, code: Self.userCode)])
        #expect(seen.fallbacks == 0)
        #expect(try fake.runs() == [#"login --device-auth -c cli_auth_credentials_store="file""#])
    }

    @Test("a link and code split across two writes still parse")
    func splitWrites() async throws {
        let fake = try FakeCLI.codex(mode: "split")
        defer { fake.remove() }
        let seen = Seen()

        try await fake.runner(seen).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)

        #expect(seen.published == [Published(url: URL(string: Self.url)!, code: Self.userCode)])
    }

    @Test("a cancel stops the CLI and the cancel error comes back unchanged")
    func cancel() async throws {
        let fake = try FakeCLI.codex(mode: "wait")
        defer { fake.remove() }
        let seen = Seen()
        seen.cancelAfterPublish = true

        await #expect(throws: Cancelled.self) {
            try await fake.runner(seen).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)
        }
        #expect(fake.isGone)
    }

    @Test("a stop that lands after the CLI finished, before the runner looked again, is still a sign-in")
    func finishedBeforeTheStop() async throws {
        let fake = try FakeCLI.codex(mode: "good")
        defer { fake.remove() }
        let seen = Seen()
        // One look, then a sleep only the stop ends.
        let run = Task {
            try await fake.runner(seen, tick: .seconds(60))
                .run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)
        }
        for _ in 0..<500 where !fake.isGone { try await Task.sleep(for: .milliseconds(20)) }
        try #require(fake.isGone, "the fake finished")
        try await Task.sleep(for: .milliseconds(200))
        run.cancel()

        try await run.value
        #expect(seen.published == [Published(url: URL(string: Self.url)!, code: Self.userCode)])
    }

    @Test("a stopped task stops a CLI still waiting")
    func taskCancelled() async throws {
        let fake = try FakeCLI.codex(mode: "wait")
        defer { fake.remove() }
        let seen = Seen()
        let run = Task {
            try await fake.runner(seen).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)
        }
        for _ in 0..<500 where seen.published.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        run.cancel()

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(fake.isGone)
    }

    @Test("past the timeout the CLI is stopped")
    func timeout() async throws {
        let fake = try FakeCLI.codex(mode: "wait")
        defer { fake.remove() }

        // Long enough for macOS to check and start a script it has never run before.
        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fake.runner(Seen(), timeout: .seconds(4)).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)
        }
        #expect(fake.isGone)
    }

    @Test("device sign-in off: falls back to the browser login on this Mac, once, and says so", arguments: ["off-wait", "real-off"])
    func fallback(mode: String) async throws {
        let fake = try FakeCLI.codex(mode: mode)
        defer { fake.remove() }
        let seen = Seen()

        try await fake.runner(seen).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)

        #expect(seen.fallbacks == 1)
        #expect(seen.published.isEmpty)
        #expect(try fake.runs() == [
            #"login --device-auth -c cli_auth_credentials_store="file""#,
            #"login -c cli_auth_credentials_store="file""#,
        ])
    }

    @Test("a failed sign-in throws loginFailed, with no fallback", arguments: ["fail", "fail-after-link", "no-link"])
    func fails(mode: String) async throws {
        let fake = try FakeCLI.codex(mode: mode)
        defer { fake.remove() }

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(Seen()).run(executable: fake.script, arguments: Self.arguments, environment: fake.environment)
        }
        #expect(try fake.runs().count == 1, "no fallback for an ordinary failure")
    }

    @Test("an unrelated URL printed before the device link is skipped; only OpenAI's sign-in hosts count")
    func onlyProviderLinks() {
        var scanner = DeviceCodeOutputScanner()
        scanner.append(Array("See https://evil.example/codex/device and https://auth.openai.com.evil.example/x and https://auth.openai.com:8443/x first.\n".utf8))
        #expect(scanner.url == nil)
        scanner.append(Array("1. Open this link\n   https://auth.openai.com/codex/device\n".utf8))
        #expect(scanner.url == URL(string: "https://auth.openai.com/codex/device"))
    }

    @Test("a colour code cut off at the end of a write is dropped", arguments: ["\u{1B}", "\u{1B}[", "\u{1B}[94"])
    func cutOffColour(code: String) {
        var scanner = DeviceCodeOutputScanner()
        scanner.append(Array("Enter this one-time code\n   ABCD-12345\(code)".utf8))
        scanner.append(Array("\n".utf8))
        #expect(scanner.userCode == "ABCD-12345")
    }

    @Test("code shapes", arguments: [
        ("WXYZ-12345", true), ("ABCD1234", true), ("AB12", true), ("CODE", false), ("15", false),
        ("abcd-1234", false), ("A-B-C1", false), ("ABCDEFGHIJ123", false),
    ])
    func codeShapes(word: String, expected: Bool) {
        #expect(DeviceCodeOutputScanner.looksLikeCode(word) == expected)
    }
}

private struct Cancelled: Error {}

private struct Published: Equatable {
    let url: URL
    let code: String?
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var _published: [Published] = []
    private var _fallbacks = 0
    var cancelAfterPublish = false

    var published: [Published] { lock.withLock { _published } }
    var fallbacks: Int { lock.withLock { _fallbacks } }

    func publish(_ url: URL, _ code: String?) { lock.withLock { _published.append(Published(url: url, code: code)) } }
    func fallback() { lock.withLock { _fallbacks += 1 } }
    func checkCancelled() throws {
        if cancelAfterPublish, !published.isEmpty { throw Cancelled() }
    }
}

private extension FakeCLI {
    static func codex(mode: String) throws -> FakeCLI {
        try FakeCLI(name: "codex", source: source, environment: [
            "FAKE_MODE": mode, "FAKE_URL": DeviceCodeLoginRunnerTests.url, "FAKE_USER_CODE": DeviceCodeLoginRunnerTests.userCode,
        ])
    }

    /// The limit only stops a hung test. A wait is resumed behind every other test's work, so on a busy Mac seconds pass.
    func runner(_ seen: Seen, timeout: Duration = .seconds(60), tick: Duration = .milliseconds(20)) -> DeviceCodeLoginRunner {
        DeviceCodeLoginRunner(
            timeout: timeout,
            tick: tick,
            publish: { seen.publish($0, $1) },
            onBrowserFallback: { seen.fallback() },
            checkCancelled: { try seen.checkCancelled() }
        )
    }

    /// The argv of each run, in order.
    func runs() throws -> [String] {
        try record().split(separator: "\n").filter { $0.hasPrefix("argv: ") }.map { String($0.dropFirst(6)) }
    }

    static let source = #"""
    #!/bin/bash
    { echo "pid: $$"; echo "argv: $*"; } >> "$FAKE_RECORD"
    device=no
    [ "$2" = "--device-auth" ] && device=yes
    steps() {
      printf 'Follow these steps to sign in with ChatGPT using device code authorization:\n\n'
      printf '1. Open this link in your browser and sign in to your account\n   %s\n\n' "$FAKE_URL"
      printf '2. Enter this one-time code (expires in 15 minutes)\n   %s\n\n' "$FAKE_USER_CODE"
    }
    if [ "$device" = no ]; then echo "Starting local login server"; sleep 0.2; echo "Successfully logged in"; exit 0; fi
    case "$FAKE_MODE" in
      good) steps; sleep 0.3; echo "Successfully logged in"; exit 0 ;;
      split) printf 'Open this link\n   %s' "${FAKE_URL:0:15}"; sleep 0.3; printf '%s\n\nEnter this one-time code\n   %s' "${FAKE_URL:15}" "${FAKE_USER_CODE:0:4}"; sleep 0.3; printf '%s\n' "${FAKE_USER_CODE:4}"; sleep 0.3; exit 0 ;;
      wait) steps; exec sleep 60 ;;
      off-wait) echo "device code login is not enabled for this account" >&2; exec sleep 60 ;;
      fail) echo "Error logging in" >&2; exit 1 ;;
      fail-after-link) steps; sleep 0.2; echo "Error: login failed" >&2; exit 1 ;;
      no-link) echo "Nothing to do"; exit 0 ;;
      # Byte for byte as openai/codex rust-v0.180.0 prints them: device_code_prompt in
      # codex-rs/login/src/device_code_auth.rs (println, stdout), then finish_login in
      # codex-rs/cli/src/login.rs (stderr).
      real) printf '\nWelcome to Codex [v\033[90m0.180.0\033[0m]\n\033[90mOpenAI\047s command-line coding agent\033[0m\n\nFollow these steps to sign in with ChatGPT using device code authorization:\n\n1. Open this link in your browser and sign in to your account\n   \033[94m%s\033[0m\n\n2. Enter this one-time code \033[90m(expires in 15 minutes)\033[0m\n   \033[94m%s\033[0m\n\n\033[90mContinue only if you started this login in Codex. If a website or another person gave you this code, cancel.\033[0m\n\n' "$FAKE_URL" "$FAKE_USER_CODE"; sleep 0.3; echo "Successfully logged in" >&2; exit 0 ;;
      real-off) echo "Error logging in: device code login is not enabled for this Codex server. Use the browser login or verify the server URL." >&2; exit 1 ;;
    esac
    """#
}
