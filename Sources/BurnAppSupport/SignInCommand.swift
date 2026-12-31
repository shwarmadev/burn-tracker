import BurnAccounts
import BurnCore
import Darwin
import Foundation
import ProcessExit

public struct SignInAccount: Codable, Equatable, Sendable {
    public let provider: AccountProvider
    public let id: String
    public let email: String?

    public init(provider: AccountProvider, id: String, email: String? = nil) {
        self.provider = provider
        self.id = id
        self.email = email
    }

    /// By ID: two accounts can share an email.
    var arguments: [String] { ["reauth", provider.rawValue, id, "--json"] }
}

extension SignInAccount {
    /// The accounts whose sign-in Burn can start, in the report's order.
    public static func needed(in report: Report?) -> [SignInAccount] {
        (report?.tools ?? []).flatMap { tool in
            AccountProvider(rawValue: tool.tool.rawValue).map { provider in
                tool.accounts.filter { $0.signIn == .signIn }
                    .map { SignInAccount(provider: provider, id: $0.id, email: $0.email) }
            } ?? []
        }
    }

    /// The sign-ins a click asks for, the account it names first. A click naming one that needs no sign-in (it was
    /// signed in since) asks for none, never for another account's.
    public static func queue(_ accounts: [SignInAccount], tool: String?, id: String?) -> [SignInAccount] {
        guard let id else { return accounts }
        guard let named = accounts.first(where: { $0.provider.rawValue == tool && $0.id == id }) else { return [] }
        return [named] + accounts.filter { $0 != named }
    }
}

struct SignInReply: Decodable, Sendable {
    let ok: Bool
    let code: String
    var message: String?
    var url: String?
    var userCode: String?
    var signInEndsAt: String?
    /// The sign-in's request id, on a waiting answer: every `code` after names it with `--id`.
    var id: String?
    var account: SignInAccount?

    var waiting: Bool { ok && (code == "waiting_for_code" || code == "waiting_for_browser") }

    static let unsupported = Self(ok: false, code: "unsupported")
    static let offline = Self(ok: false, code: "offline")
    static let failed = Self(ok: false, code: "failed")

    static func read(_ output: Data, exit: Int32) -> Self {
        guard let line = output.split(separator: 10).last,
              let answer = try? JSONDecoder().decode(Self.self, from: Data(line)) else {
            return output.isEmpty && (exit == 3 || exit == 4) ? .offline : .failed
        }
        guard answer.ok == (exit == 0) else { return .failed }
        return answer
    }
}

typealias SignInRunner = @MainActor ([String], String?) -> Task<SignInReply, Never>

/// How long the window waits for one `burn-control` call. A `code` waits out the whole sign-in (15 minutes, plus the
/// save), and its cancel up to two minutes for a save already begun, with or without `--id`; anything else is quick.
func signInWait(_ arguments: [String]) -> Duration {
    guard arguments.first == "code" else { return .seconds(30) }
    return arguments.contains("--cancel") ? .seconds(150) : .seconds(970)
}

/// Write the one short line before starting the task. Only the pipe crosses into the wait.
@MainActor
func runSignIn(_ arguments: [String], input: String?) -> Task<SignInReply, Never> {
    guard let executable = Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "burn-control"),
          FileManager.default.isExecutableFile(atPath: executable.path) else { return Task { .unsupported } }
    let stdin = Pipe()
    do {
        if let input {
            let writer = stdin.fileHandleForWriting.fileDescriptor
            let flags = fcntl(writer, F_GETFL)
            let line = Array((input + "\n").utf8)
            guard flags >= 0, fcntl(writer, F_SETFL, flags | O_NONBLOCK) >= 0,
                  Darwin.write(writer, line, line.count) == line.count else { return Task { .failed } }
        }
        try stdin.fileHandleForWriting.close()
    } catch { return Task { .failed } }

    return Task.detached {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdin.fileHandleForReading
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let drain = try PipeDrain(output, keep: 64 * 1024)
            defer { drain.stop() }
            try await withTaskCancellationHandler {
                try await process.finish(within: signInWait(arguments))
            } onCancel: {
                Task.detached { await process.stop() }
            }
            return try SignInReply.read(drain.read(within: .seconds(2)), exit: process.terminationStatus)
        } catch ProcessExitError.timedOut {
            return .offline
        } catch {
            await process.stop()
            return .failed
        }
    }
}
