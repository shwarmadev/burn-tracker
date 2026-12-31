import Darwin
import Foundation
import Testing
@testable import BurnAccounts

/// `PasteCodeLoginRunner` against a fake `claude` shell script that prints the shape 2.1.332
/// prints (an OSC 8 link, then the paste prompt) and reads the code from stdin. Never the real
/// `claude auth login`.
@Suite("Paste-code sign-in runner")
struct PasteCodeLoginRunnerTests {
    static let code = "invented-code#invented-state"
    static let url = "https://claude.ai/oauth/authorize?code=true&state=invented"

    @Test("hands over the URL, writes the code to stdin, and keeps it out of argv and the environment")
    func signsIn() async throws {
        let fake = try FakeCLI.claude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        try await fake.runner(relay).run(executable: fake.script, arguments: ["auth", "login", "--claudeai"], environment: fake.environment)

        #expect(relay.shown == [URL(string: Self.url)])
        let record = try fake.record()
        #expect(record.contains("argv: auth login --claudeai"))
        #expect(record.contains("BROWSER=/usr/bin/true"), "nothing opens on the service's Mac")
        #expect(record.contains("stdin: ok"), "the code reached stdin")
        #expect(!record.contains(Self.code), "never in argv")
        #expect(!record.contains("env: has the code"), "never in the environment")
    }

    @Test("a wrong code: Claude exits nonzero and the runner says the sign-in failed")
    func wrongCode() async throws {
        let fake = try FakeCLI.claude(mode: "good")
        defer { fake.remove() }

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(Relay(code: "wrong#code")).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
    }

    @Test("a code Claude asks for again fails at once instead of waiting out the timeout")
    func malformedCodeFailsFast() async throws {
        let fake = try FakeCLI.claude(mode: "reprompt")
        defer { fake.remove() }
        let start = ContinuousClock.now

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(Relay(code: "123456"), timeout: .seconds(300)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(ContinuousClock.now - start < promptly)
        #expect(fake.isGone)
    }

    @Test("half a code: Claude's \"full code\" answer fails at once, without waiting out the timeout")
    func partialCodeFailsFast() async throws {
        let fake = try FakeCLI.claude(mode: "partial")
        defer { fake.remove() }
        let start = ContinuousClock.now

        await #expect(throws: ProviderAuthenticatorError.partialCode) {
            try await fake.runner(Relay(code: "first"), timeout: .seconds(300)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(ContinuousClock.now - start < promptly)
        #expect(fake.isGone)
    }

    @Test("the person gets 15 minutes by default")
    func fifteenMinutes() {
        #expect(PasteCodeLoginRunner(showURL: { _, _ in }, pollCode: { nil }).timeout == .seconds(900))
    }

    @Test("Claude exiting before it prints a URL fails the sign-in, even with exit status 0", arguments: ["early-exit", "early-exit-ok"])
    func exitBeforeURL(mode: String) async throws {
        let fake = try FakeCLI.claude(mode: mode)
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        await #expect(throws: ProviderAuthenticatorError.loginFailed) {
            try await fake.runner(relay).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(relay.shown.isEmpty)
    }

    @Test("Claude exiting 0 right after its URL, with no code sent, is a sign-in: a browser on this Mac finished it")
    func exitAfterURL() async throws {
        let fake = try FakeCLI.claude(mode: "url-then-exit")
        defer { fake.remove() }
        // A tick far longer than the fake's run: the runner sees the URL and the exit together.
        let runner = PasteCodeLoginRunner(
            timeout: .seconds(60), tick: .seconds(1), showURL: { _, _ in }, pollCode: { nil }, checkCancelled: {}
        )
        try await runner.run(executable: fake.script, arguments: [], environment: fake.environment)
    }

    @Test("output before and after the URL is drained, so Claude never blocks on a full pipe")
    func drainsFlood() async throws {
        let fake = try FakeCLI.claude(mode: "flood")
        defer { fake.remove() }
        let relay = Relay(code: Self.code)

        try await fake.runner(relay, timeout: .seconds(300)).run(executable: fake.script, arguments: [], environment: fake.environment)

        #expect(relay.shown == [URL(string: Self.url)])
    }

    @Test("no code within the deadline: timed out, and Claude is stopped")
    func timesOut() async throws {
        let fake = try FakeCLI.claude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: nil)

        await #expect(throws: ProviderAuthenticatorError.timedOut) {
            try await fake.runner(relay, timeout: .seconds(3)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(relay.shown.count == 1)
        #expect(fake.isGone)
    }

    /// Cancelling the Task makes every Task.sleep return at once: the stop path must still give
    /// SIGTERM its grace, then SIGKILL and reap, and never hang.
    @Test("cancelling the task stops Claude ignoring SIGTERM, reaped within the grace and kill")
    func taskCancelledKillsStubbornProcess() async throws {
        let fake = try FakeCLI.claude(mode: "stubborn")
        defer { fake.remove() }
        let relay = Relay(code: nil)
        let run = Task {
            try await fake.runner(relay, timeout: .seconds(300)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        for _ in 0..<6000 where relay.shown.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(relay.shown.count == 1, "the fake printed its URL")
        let start = ContinuousClock.now
        run.cancel()

        await #expect(throws: CancellationError.self) { try await run.value }
        let took = ContinuousClock.now - start
        #expect(took >= .milliseconds(900), "SIGTERM got its grace before SIGKILL")
        #expect(took < promptly)
        #expect(fake.isGone)
    }

    @Test("giving up before Claude prints a URL stops it at once, not after the timeout")
    func cancelledBeforeURL() async throws {
        let fake = try FakeCLI.claude(mode: "silent")
        defer { fake.remove() }
        let relay = Relay(code: nil, started: fake.recordFile)
        let start = ContinuousClock.now

        // The cancel comes back as the callback threw it, never as loginFailed.
        await #expect(throws: GaveUp()) {
            try await fake.runner(relay, timeout: .seconds(300)).run(executable: fake.script, arguments: [], environment: fake.environment)
        }
        #expect(ContinuousClock.now - start < promptly)
        #expect(relay.shown.isEmpty)
        #expect(fake.isGone)
    }

    @Test("giving up after the code went leaves Claude to finish")
    func cancelAfterCodeIgnored() async throws {
        let fake = try FakeCLI.claude(mode: "good")
        defer { fake.remove() }
        let relay = Relay(code: Self.code, cancelAfterCode: true)

        try await fake.runner(relay).run(executable: fake.script, arguments: [], environment: fake.environment)
        #expect(try fake.record().contains("stdin: ok"))
    }

    @Test("the URL scanner skips any link not on Claude's sign-in hosts, even when printed first")
    func scannerTakesOnlyClaudeLinks() {
        var scanner = LoginOutputScanner()
        scanner.append(Array("see https://example.com/docs and https://claude.ai.example.com/x then ".utf8))
        #expect(scanner.url == nil)
        scanner.append(Array("visit: https://claude.ai/oauth/authorize?state=invented\nPaste code here".utf8))
        #expect(scanner.url == URL(string: "https://claude.ai/oauth/authorize?state=invented"))
    }

    @Test("a link the CLI broke over lines is joined; a following line of words is not")
    func scannerJoinsWrappedLinks() {
        var wrapped = LoginOutputScanner()
        wrapped.append(Array("visit:\nhttps://claude.ai/oauth/authorize?a=1&b=\r\n2&c=".utf8))
        #expect(wrapped.url == nil, "the next line hasn't ended")
        wrapped.append(Array("3\n\nPaste code here if prompted > ".utf8))
        #expect(wrapped.url == URL(string: "https://claude.ai/oauth/authorize?a=1&b=2&c=3"))
        #expect(wrapped.prompts == 1)

        var plain = LoginOutputScanner()
        plain.append(Array("https://claude.ai/abc\nPaste code here if prompted > ".utf8))
        #expect(plain.url == URL(string: "https://claude.ai/abc"))
        #expect(plain.prompts == 1)
    }

    @Test("the URL scanner waits for the end of a link, survives a flood, and counts split prompts")
    func scanner() {
        var scanner = LoginOutputScanner()
        scanner.append([UInt8](repeating: 0x78, count: 200 * 1_024))
        scanner.append(Array("visit: \u{1B}]8;;https://claude.ai/a".utf8))
        #expect(scanner.url == nil, "not ended yet")
        scanner.append(Array("bc\u{7}text\u{1B}]8;;\u{7}\nPaste code ".utf8))
        #expect(scanner.url == URL(string: "https://claude.ai/abc"))
        #expect(scanner.prompts == 0)
        scanner.append(Array("here if prompted > ".utf8))
        #expect(scanner.prompts == 1, "a prompt split across two writes")
        scanner.append(Array("https://claude.ai/later Paste code here".utf8))
        #expect(scanner.url == URL(string: "https://claude.ai/abc"), "the first URL is kept")
        #expect(scanner.prompts == 2)
    }
}

/// Stands in for the CLI on the other device: records the URL and hands back the code.
private final class Relay: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private let code: String?
    private let cancelAfterCode: Bool
    private var handedOver = false
    /// When set, gives up once the fake has recorded its pid here, so the test can check it was stopped.
    private let started: URL?

    init(code: String?, cancelAfterCode: Bool = false, started: URL? = nil) {
        self.code = code
        self.cancelAfterCode = cancelAfterCode
        self.started = started
    }

    private var gaveUp: Bool {
        guard let started else { return false }
        return (try? String(contentsOf: started, encoding: .utf8))?.contains("pid: ") == true
    }

    var shown: [URL] { lock.withLock { urls } }

    func show(_ url: URL) {
        lock.withLock { urls.append(url) }
    }

    func poll() throws -> String? {
        if gaveUp { throw GaveUp() }
        lock.withLock { handedOver = handedOver || code != nil }
        return code
    }

    func checkCancelled() throws {
        if gaveUp || lock.withLock({ cancelAfterCode && handedOver }) { throw GaveUp() }
    }
}

/// The relay's cancel note, as ControlSignInError.cancelled is in the service.
private struct GaveUp: Error, Equatable {}

private extension FakeCLI {
    static func claude(mode: String) throws -> FakeCLI {
        try FakeCLI(name: "claude", source: source, environment: [
            "FAKE_MODE": mode, "FAKE_URL": PasteCodeLoginRunnerTests.url, "FAKE_CODE": PasteCodeLoginRunnerTests.code, "BROWSER": "/test/private-browser",
        ])
    }

    /// The limit only stops a hung test. A wait is resumed behind every other test's work, so on a busy Mac seconds pass.
    func runner(_ relay: Relay, timeout: Duration = .seconds(60)) -> PasteCodeLoginRunner {
        PasteCodeLoginRunner(timeout: timeout, tick: .milliseconds(20), showURL: { url, _ in relay.show(url) }, pollCode: { try relay.poll() }, checkCancelled: { try relay.checkCancelled() })
    }

    // The expected code is read from FAKE_CODE so the comparison happens inside the fake; the
    // record only says whether it matched, so the test can check the code is nowhere in it.
    static let source = #"""
    #!/bin/bash
    # Only what the tests need: never the inherited environment, which may hold real secrets.
    { echo "pid: $$"; echo "argv: $*"; echo "BROWSER=$BROWSER"; } > "$FAKE_RECORD"
    expected="$FAKE_CODE"
    unset FAKE_CODE
    if env | grep -qF -- "$expected"; then echo "env: has the code" >> "$FAKE_RECORD"; fi
    link() { printf 'If the browser didn'"'"'t open, visit:\n\033]8;;%s\007%s\033]8;;\007\n' "$FAKE_URL" "$FAKE_URL"; }
    prompt() { printf 'Paste code here if prompted > '; }
    case "$FAKE_MODE" in
      early-exit) echo "Login failed"; exit 1 ;;
      early-exit-ok) echo "Nothing to do"; exit 0 ;;
      url-then-exit) link; echo "Login successful"; exit 0 ;;
      flood) head -c 204800 /dev/zero | tr '\0' 'x'; echo; link; prompt; head -c 204800 /dev/zero | tr '\0' 'y' ;;
      silent) exec sleep 300 ;;
      stubborn) trap '' TERM; link; prompt; while true; do sleep 1; done ;;
      *) printf 'Opening browser to sign in\n'; link; prompt ;;
    esac
    IFS= read -r line
    if [ "$FAKE_MODE" = reprompt ]; then printf '\nInvalid code\n'; prompt; sleep 300; exit 1; fi
    # What Claude prints for half a code: it waits on without asking again.
    if [ "$FAKE_MODE" = partial ]; then printf "\nThat doesn't look like the full code. Copy all of it, including the # in the middle.\n"; sleep 300; exit 1; fi
    if [ "$line" = "$expected" ]; then echo "stdin: ok" >> "$FAKE_RECORD"; exit 0; fi
    echo "stdin: wrong" >> "$FAKE_RECORD"
    exit 1
    """#
}
