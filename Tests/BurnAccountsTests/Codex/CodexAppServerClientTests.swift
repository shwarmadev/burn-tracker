import Foundation
import Testing
@testable import BurnAccounts

@Suite("Codex app-server client")
struct CodexAppServerClientTests {
    @Test("reads identity and rate limits through the supported protocol")
    func readsAccountAndUsage() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"account":{"type":"chatgpt","email":"codex@example.com","planType":"pro"}}}'
        read fourth
        print -r -- '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":11,"windowDurationMins":300},"secondary":{"usedPercent":22,"windowDurationMins":10080}}}}'
        """)
        try idTokenOnly("account-123").write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        let result = try await client.read(home: directory)

        #expect(result.identity == .init(accountID: "account-123", email: "codex@example.com", plan: "pro"))
        #expect(result.usage.shortWindow?.utilization == 11)
        #expect(result.usage.weekly?.utilization == 22)
    }

    @Test(
        "only asks the app-server to rotate the token when it is close to expiry",
        arguments: [(9, false), (2, true)]
    )
    func choosesRefreshFromExpiry(daysLeft: Int, expectsRefresh: Bool) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let requestLog = directory.appending(path: "requests.log")
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- "$third" >> '\(requestLog.path)'
        print -r -- '{"id":1,"result":{"account":{"type":"chatgpt","email":"codex@example.com","planType":"pro"}}}'
        read fourth
        print -r -- '{"id":2,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        """)
        let expiry = Date().addingTimeInterval(TimeInterval(daysLeft) * 86_400)
        try orderLogin("account-123", iat: nil, exp: Int(expiry.timeIntervalSince1970)).write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        _ = try await client.read(home: directory)

        let request = try JSONSerialization.jsonObject(
            with: Data(contentsOf: requestLog)
        ) as? [String: Any]
        #expect(request?["method"] as? String == "account/read")
        let params = request?["params"] as? [String: Any]
        #expect(params?["refreshToken"] as? Bool == expectsRefresh)
    }

    @Test("the spawned app-server only gets allowlisted env vars")
    func allowlistsSpawnedEnvironment() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let allowed = [
            "PATH": "/usr/bin:/bin", "HOME": "/Users/user", "TMPDIR": "/tmp/tester/",
            "USER": "tester", "LOGNAME": "tester", "LANG": "en_AU.UTF-8",
            "LC_ALL": "en_AU.UTF-8", "LC_CTYPE": "UTF-8",
            "HTTP_PROXY": "http://proxy:3128", "HTTPS_PROXY": "http://proxy:3128",
            "ALL_PROXY": "socks5://proxy:1080", "NO_PROXY": "localhost",
            "http_proxy": "http://proxy:3128", "https_proxy": "http://proxy:3128",
            "all_proxy": "socks5://proxy:1080", "no_proxy": "localhost",
            "SSL_CERT_FILE": "/etc/ca.pem", "SSL_CERT_DIR": "/etc/certs",
            "CODEX_CA_CERTIFICATE": "/etc/codex-ca.pem",
            "ASDF_DATA_DIR": "/Users/user/.asdf-data", "MISE_DATA_DIR": "/Users/user/.mise",
            "CODEX_SQLITE_HOME": "/Users/user/codex-sqlite", "CODEX_SOME_FUTURE_SETTING": "on",
        ]
        // Each of these could make Codex act as someone other than the login in CODEX_HOME,
        // point it at another backend, or inject code into it. A foreign CODEX_HOME is replaced.
        // DYLD_* is checked in `filtersDyldBeforeSpawn`, since SIP strips it from /bin/sh.
        let denied = [
            "CODEX_HOME": "/somewhere/else",
            "OPENAI_API_KEY": "x", "OPENAI_BASE_URL": "https://evil.example",
            "AWS_ROLE_ARN": "x", "AWS_WEB_IDENTITY_TOKEN_FILE": "x", "AZURE_FEDERATED_TOKEN_FILE": "x",
            "GOOGLE_APPLICATION_CREDENTIALS": "x", "NODE_OPTIONS": "--require /tmp/x.js", "RUST_LOG": "trace",
        ]
        let environment = try await spawnedEnvironment(
            in: directory,
            inherited: allowed.merging(denied) { first, _ in first }
        )

        // PATH also gains the tool's folder (`npmScriptFindsNode`).
        #expect(environment["PATH"] == toolPath(in: directory, inherited: allowed["PATH"]))
        for (key, value) in allowed where key != "PATH" {
            #expect(environment[key] == value, "\(key) should reach the app-server")
        }
        #expect(environment["CODEX_HOME"] == directory.resolvingSymlinksInPath().path)
        for key in denied.keys where key != "CODEX_HOME" {
            #expect(environment[key] == nil, "\(key) leaked into the app-server")
        }
        // Nothing else either, apart from what /bin/sh adds itself.
        let shellAdded: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]
        let unexpected = Set(environment.keys).subtracting(allowed.keys).subtracting(shellAdded)
            .subtracting(["CODEX_HOME"])
        #expect(unexpected.isEmpty, "unexpected env vars: \(unexpected.sorted())")
    }

    @Test("only the scratch-home client passes the file-login override to codex app-server")
    func fileLoginOverrideOnlyForScratchHomes() async throws {
        let cases: [(Bool, String)] = [
            (false, "app-server\n"),
            (true, "app-server\n-c\ncli_auth_credentials_store=\"file\"\n"),
        ]
        for (forced, expected) in cases {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = try writeFakeCodex(into: directory, source: """
            #!/bin/sh
            printf '%s\\n' "$@" > "$CODEX_HOME/args.txt"
            read first
            """)
            let client = CodexAppServerClient(binary: script, timeout: 10)
            let api: any CodexAccountAPI = forced ? client.forcingFileLogin() : client
            _ = try? await api.read(home: directory)
            #expect(try String(contentsOf: directory.appending(path: "args.txt"), encoding: .utf8) == expected)
        }
    }

    @Test("by default the allowlist filters this process's own env")
    func defaultsToProcessEnvironment() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A denied var in this process's env. Left set: unsetting could race other tests'
        // spawns, and nothing reads it.
        setenv("BURN_TEST_SECRET", "must-not-reach-codex", 1)
        try #require(ProcessInfo.processInfo.environment["BURN_TEST_SECRET"] != nil)

        // Only these keys are dumped: the real env can hold secrets, such as proxy credentials,
        // that must never be written to disk.
        let environment = try await spawnedEnvironment(
            in: directory, inherited: nil, only: ["BURN_TEST_SECRET", "PATH", "CODEX_HOME"]
        )

        #expect(environment["BURN_TEST_SECRET"] == nil, "the default client leaked the parent env")
        #expect(environment["PATH"] == toolPath(in: directory, inherited: ProcessInfo.processInfo.environment["PATH"]))
        #expect(environment["CODEX_HOME"] == directory.resolvingSymlinksInPath().path)
    }

    @Test("DYLD_* is filtered from the env Burn builds before spawning")
    func filtersDyldBeforeSpawn() {
        // Checked on the built env, not in the child: SIP strips DYLD_* from /bin/sh, which
        // would hide a leak there.
        let inherited = [
            "PATH": "/usr/bin:/bin",
            "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib", "DYLD_LIBRARY_PATH": "/tmp",
            "DYLD_FRAMEWORK_PATH": "/tmp", "DYLD_FALLBACK_LIBRARY_PATH": "/tmp",
        ]

        let environment = CodexAppServerClient.appServerEnvironment(
            inherited: inherited,
            home: URL(filePath: "/tmp/codex-home", directoryHint: .isDirectory),
            binary: URL(filePath: "/tmp/tool/codex")
        )

        #expect(environment.keys.filter { $0.hasPrefix("DYLD_") }.isEmpty)
        #expect(environment["PATH"] == BinaryTrust().searchPath(for: URL(filePath: "/tmp/tool/codex"), inherited: "/usr/bin:/bin"))
    }

    @Test("an npm-installed Codex, a script run by the node beside it, starts under launchd's PATH, and a signed-out home is reported as signed out")
    func npmScriptFindsNode() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: "#!/usr/bin/env burn-test-node\n")
        // Stands in for node: answers the signed-out handshake.
        let node = directory.appending(path: "burn-test-node")
        try Data("""
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"account":null}}'
        read fourth
        print -r -- '{"id":2,"error":{"code":-32000,"message":"unauthorized"}}'
        """.utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
        try Data(#"{"tokens":{}}"#.utf8).write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, inheritedEnvironment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])

        await #expect(throws: CodexAppServerError.signedOut) { try await client.read(home: directory) }
    }

    /// The next write to it finds nobody reading: that fails the one check, and never ends Burn (SIGPIPE).
    @Test("an app-server that dies between two requests fails its own read only")
    func deadAppServerFailsOneRead() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        exec 0<&-
        print -r -- '{"id":0,"result":{}}'
        """)
        try Data("{}".utf8).write(to: directory.appending(path: "auth.json"))
        let client = CodexAppServerClient(binary: script, timeout: 10)

        await #expect(throws: (any Error).self) { try await client.read(home: directory) }
    }

    @Test("spends the credit the chooser names on the session's own reading, and decodes every backend outcome",
          arguments: [("reset", CodexResetCreditOutcome.reset), ("nothingToReset", .nothingToReset),
                      ("noCredit", .noCredit), ("alreadyRedeemed", .alreadyRedeemed)])
    func consumesResetCredit(payload: String, expected: CodexResetCreditOutcome) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: "requests.log")
        let client = CodexAppServerClient(binary: try resettingCodex(in: directory, log: log, outcome: payload), timeout: 10)

        let outcome = try await client.consume(home: directory, requestID: "stable") { usage, data in
            #expect(usage.weekly?.utilization == 99)
            #expect(String(decoding: data, as: UTF8.self).contains("sooner"))
            return "sooner"
        }

        #expect(outcome == expected)
        let sent = try sentParameters(log)
        #expect(sent["idempotencyKey"] as? String == "stable")
        #expect(sent["creditId"] as? String == "sooner")
    }

    @Test("nothing is sent when the chooser refuses; naming no credit lets the backend pick", arguments: [true, false])
    func chooserDecides(refuses: Bool) async throws {
        struct Refused: Error {}
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appending(path: "requests.log")
        let client = CodexAppServerClient(binary: try resettingCodex(in: directory, log: log), timeout: 10)

        if refuses {
            await #expect(throws: Refused.self) {
                try await client.consume(home: directory, requestID: "stable") { _, _ in throw Refused() }
            }
            #expect(!FileManager.default.fileExists(atPath: log.path))
        } else {
            #expect(try await client.consume(home: directory, requestID: "stable") { _, _ in nil } == .reset)
            #expect(try sentParameters(log)["creditId"] == nil)
        }
    }

    @Test("an unknown reset outcome and a backend error are both a failed request",
          arguments: [#""result":{"outcome":"somethingNew"}"#, #""error":{"code":-32000,"message":"nope"}"#])
    func rejectsFailedReset(reply: String) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        read fourth
        print -r -- '{"id":2,\(reply)}'
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        await #expect(throws: CodexAppServerError.requestFailed) {
            try await client.consume(home: directory, requestID: "stable") { _, _ in nil }
        }
    }

    // macOS scans freshly written scripts on first exec (serialised, ~0.3s each), so the
    // parallel cases above use a generous timeout; it only matters on failure.

    /// A login only its ID token names the account of, as an older Codex wrote it.
    private func idTokenOnly(_ account: String) -> Data {
        Data(#"{"tokens":{"id_token":"\#(fakeToken(#"{"chatgpt_account_id":"\#(account)"}"#))"}}"#.utf8)
    }

    /// A Codex that reports a nearly full week and two credits, logs the reset request and answers `outcome`.
    private func resettingCodex(in directory: URL, log: URL, outcome: String = "reset") throws -> URL {
        try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '{"id":1,"result":{"rateLimits":{"primary":null,"secondary":{"usedPercent":99,"windowDurationMins":10080,"resetsAt":1800604800}},"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"later","status":"available","expiresAt":1800200000},{"id":"sooner","status":"available","expiresAt":1800100000}]}}}'
        if read fourth; then
          print -r -- "$fourth" >> '\(log.path)'
          print -r -- '{"id":2,"result":{"outcome":"\(outcome)"}}'
        fi
        """)
    }

    private func sentParameters(_ log: URL) throws -> [String: Any] {
        let request = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: log)) as? [String: Any])
        #expect(request["method"] as? String == "account/rateLimitResetCredit/consume")
        return try #require(request["params"] as? [String: Any])
    }

    /// Runs the client against a fake app-server that dumps the env it was spawned with,
    /// then exits without answering, and returns that env. With `only`, just those keys are
    /// dumped (set ones only), so a run against the real env never writes its secrets.
    private func spawnedEnvironment(
        in directory: URL,
        inherited: [String: String]?,
        only keys: [String]? = nil
    ) async throws -> [String: String] {
        let probe = keys.map { keys in
            keys.map { #"[ -n "${\#($0)+x}" ] && printf '%s=%s\n' \#($0) "$\#($0)""# }
                .joined(separator: "\n")
        } ?? "/usr/bin/env"
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/sh
        umask 077
        { \(probe); } > "$CODEX_HOME/env.txt"
        read first
        """)
        let client = inherited.map { CodexAppServerClient(binary: script, timeout: 10, inheritedEnvironment: $0) }
            ?? CodexAppServerClient(binary: script, timeout: 10)
        _ = try? await client.read(home: directory)
        let dump = try String(decoding: Data(contentsOf: directory.appending(path: "env.txt")), as: UTF8.self)
        return Dictionary(dump.split(separator: "\n").compactMap { line -> (String, String)? in
            guard let equals = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<equals]), String(line[line.index(after: equals)...]))
        }, uniquingKeysWith: { first, _ in first })
    }

    @Test("an app-server that never exits is killed at teardown, and the rotated login it wrote is still read")
    func hungAppServerKeepsRotatedLogin() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func credential(_ account: String) -> String { String(decoding: idTokenOnly(account), as: UTF8.self) }
        let auth = directory.appending(path: "auth.json")
        try Data(credential("account-old").utf8).write(to: auth)
        // Answers, rotates auth.json as a refresh would, then ignores SIGTERM and stdin's end.
        let script = try writeFakeCodex(into: directory, source: """
        #!/bin/zsh
        trap '' TERM
        read first
        print -r -- '{"id":0,"result":{}}'
        read second
        read third
        print -r -- '\(credential("account-rotated"))' > '\(auth.path)'
        print -r -- '{"id":1,"result":{"account":{"type":"chatgpt","email":"codex@example.com","planType":"pro"}}}'
        read fourth
        print -r -- $$ > '\(directory.appending(path: "pid").path)'
        print -r -- '{"id":2,"result":{"rateLimits":{"primary":null,"secondary":null}}}'
        for i in {1..300}; do sleep 1; done
        """)
        let client = CodexAppServerClient(binary: script, timeout: 10)

        let start = ContinuousClock.now
        let result = try await client.read(home: directory)

        // Teardown: SIGTERM, 1 s grace, SIGKILL.
        #expect(ContinuousClock.now - start < promptly)
        #expect(result.identity.accountID == "account-rotated")
        #expect(try Data(contentsOf: auth) == Data((credential("account-rotated") + "\n").utf8))
        // Killed and reaped, not abandoned.
        let pidText = try String(contentsOf: directory.appending(path: "pid"), encoding: .utf8)
        let pid = try #require(Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    /// The PATH a fake Codex in `directory` is started with.
    private func toolPath(in directory: URL, inherited: String?) -> String {
        BinaryTrust().searchPath(for: directory.appending(path: "fake-codex"), inherited: inherited)
    }

    private func writeFakeCodex(into directory: URL, source: String) throws -> URL {
        let script = directory.appending(path: "fake-codex")
        try Data(source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}
