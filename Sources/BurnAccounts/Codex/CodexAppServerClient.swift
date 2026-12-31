import Darwin
import Foundation
import ProcessExit

public struct CodexAppServerClient: CodexAccountAPI, Sendable {
    private let binary: URL
    private let timeout: TimeInterval
    /// The environment the app-server's env is filtered from (see `appServerEnvironment`).
    private let inheritedEnvironment: [String: String]
    /// Set by `forcingFileLogin()`, for scratch homes only.
    private var forcesFileLogin = false

    /// Makes `codex app-server` and `codex login` use the `auth.json` in `CODEX_HOME` whatever
    /// config.toml says. Both take `-c key=value`; the value is parsed as TOML, so `"file"` is
    /// the string file.
    static let fileLoginOverride = ["-c", #"cli_auth_credentials_store="file""#]

    public init(
        binary: URL,
        timeout: TimeInterval = 10,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.binary = binary
        self.timeout = timeout
        self.inheritedEnvironment = inheritedEnvironment
    }

    public func forcingFileLogin() -> any CodexAccountAPI {
        var client = self
        client.forcesFileLogin = true
        return client
    }

    public func read(home: URL) async throws -> CodexReadResult {
        try await Task.detached {
            try readSynchronously(home: home)
        }.value
    }

    /// One credit under `requestID`: the limits read in this session go to `choose`, which names the credit to send
    /// (nil lets Codex pick) or throws to send nothing. No policy here.
    public func consume(home: URL, requestID: String,
                        choose: @escaping @Sendable (CodexUsageSnapshot, Data) throws -> String?) async throws
        -> CodexResetCreditOutcome {
        try await Task.detached {
            try withSession(home: home) { session in
                let data = try JSONSerialization.data(withJSONObject: try session.request("account/rateLimits/read"))
                var params: [String: Any] = ["idempotencyKey": requestID]
                if let creditID = try choose(try CodexUsageSnapshot.decode(data), data) { params["creditId"] = creditID }
                let result = try session.request("account/rateLimitResetCredit/consume", params: params)
                guard let raw = result["outcome"] as? String, let outcome = CodexResetCreditOutcome(rawValue: raw)
                else { throw CodexAppServerError.requestFailed }
                return outcome
            }
        }.value
    }

    /// The env the app-server is spawned with (`ChildEnvironment`), with `CODEX_HOME` pointed at `home`.
    public static func appServerEnvironment(inherited: [String: String], home: URL, binary: URL) -> [String: String] {
        ChildEnvironment.make(for: binary, inherited: inherited, setting: ["CODEX_HOME": home.resolvingSymlinksInPath().path])
    }

    private func readSynchronously(home: URL) throws -> CodexReadResult {
        try withSession(home: home) { session in
            let credentialFile = home.appending(path: "auth.json")
            let refresh = (try? Data(contentsOf: credentialFile))
                .map { CodexRefreshPolicy.shouldRefresh(credential: $0, now: Date()) } ?? true
            let accountResult = try session.request("account/read", params: ["refreshToken": refresh])
            guard let account = accountResult["account"] as? [String: Any] else {
                throw CodexAppServerError.signedOut
            }
            guard
                account["type"] as? String == "chatgpt",
                let email = account["email"] as? String,
                !email.isEmpty
            else {
                throw CodexAppServerError.unsupportedAccount
            }
            let usageResult = try session.request("account/rateLimits/read")
            // Read after the request, since a refresh rewrites the file.
            let credential = try Data(contentsOf: credentialFile)
            let accountID = try CodexIdentity.accountID(fromCredential: credential)
            let usageData = try JSONSerialization.data(withJSONObject: usageResult)
            return CodexReadResult(
                identity: CodexProfile(
                    accountID: accountID,
                    email: email,
                    plan: account["planType"] as? String ?? "unknown"
                ),
                usage: try CodexUsageSnapshot.decode(usageData)
            )
        }
    }

    /// Spawns `codex app-server` against `home`, completes the initialize handshake, and
    /// hands the caller a session for follow-up requests. The process is torn down on return.
    private func withSession<T>(home: URL, _ body: (Session) throws -> T) throws -> T {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = binary
        process.arguments = ["app-server"] + (forcesFileLogin ? Self.fileLoginOverride : [])
        process.environment = Self.appServerEnvironment(inherited: inheritedEnvironment, home: home, binary: binary)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        // An app-server that dies between two requests must fail this read, not kill Burn with SIGPIPE.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let reader = LineReader(handle: output.fileHandleForReading)
        // Teardown never throws: the body's result is in hand, and a refresh may already have
        // rotated auth.json, which the caller must still save. A child that will not go is
        // killed; a lost exit costs at most stop's six seconds, never a hang.
        defer {
            try? writer.close()
            try? output.fileHandleForReading.close()
            process.stop()
        }

        let session = Session(writer: writer, reader: reader, timeout: timeout)
        _ = try session.request("initialize", params: [
            "clientInfo": [
                "name": "burn",
                "title": "Burn",
                "version": burnVersion,
            ],
        ])
        try session.notify("initialized")
        return try body(session)
    }

    private final class Session {
        private let writer: FileHandle
        private let reader: LineReader
        private let timeout: TimeInterval
        private var nextID = 0

        init(writer: FileHandle, reader: LineReader, timeout: TimeInterval) {
            self.writer = writer
            self.reader = reader
            self.timeout = timeout
        }

        func request(_ method: String, params: [String: Any]? = nil) throws -> [String: Any] {
            let id = nextID
            nextID += 1
            var message: [String: Any] = ["method": method, "id": id]
            if let params {
                message["params"] = params
            }
            try send(message)
            return try response(id: id)
        }

        func notify(_ method: String) throws {
            try send(["method": method, "params": [:]])
        }

        private func send(_ message: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(0x0A)
            try writer.write(contentsOf: data)
        }

        private func response(id: Int) throws -> [String: Any] {
            // Counts sleep too, and a changed clock can't stretch or cut it.
            let deadline = ContinuousClock.now + .seconds(timeout)
            while let line = try reader.readLine(deadline: deadline) {
                guard
                    let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                    (value["id"] as? NSNumber)?.intValue == id
                else {
                    continue
                }
                if value["error"] != nil {
                    throw CodexAppServerError.requestFailed
                }
                return value["result"] as? [String: Any] ?? [:]
            }
            throw CodexAppServerError.timedOut
        }
    }
}

public enum CodexAppServerError: Error, Equatable, Sendable {
    case requestFailed
    case timedOut
    case signedOut
    case unsupportedAccount
}

private final class LineReader {
    private let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    func readLine(deadline: ContinuousClock.Instant) throws -> Data? {
        var line = Data()
        while ContinuousClock.now < deadline {
            var descriptor = pollfd(
                fd: handle.fileDescriptor,
                events: Int16(POLLIN | POLLHUP),
                revents: 0
            )
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            let milliseconds = Int32(min(Double(Int32.max), ceil(remaining / .milliseconds(1))))
            let status = poll(&descriptor, 1, milliseconds)
            if status < 0 {
                if errno == EINTR {
                    continue
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if status == 0 {
                return nil
            }
            let byte = handle.readData(ofLength: 1)
            if byte.isEmpty {
                return line.isEmpty ? nil : line
            }
            if byte.first == 0x0A {
                return line
            }
            line.append(byte)
        }
        return nil
    }
}
