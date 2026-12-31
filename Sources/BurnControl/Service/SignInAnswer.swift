// The service's side of a sign-in: how Codex's link reaches the command, what the service answers once it ends, and how
// long that answer is kept for `code` to read.
import BurnAccounts
import Foundation

extension ControlAgentSignIn {
    /// The service keeps each sign-in's final answer (account email and ID at most, never a code
    /// or token) by request id for `resultKept`, so `code` and `code --cancel` racing for the one
    /// queue answer both learn how it ended. Written before the queue answer.
    static func keepResult(_ response: ControlResponse, in directory: URL) {
        guard let files = ControlSignInFiles(directory: directory, id: response.id) else { return }
        try? StateFile.write(response, to: resultFile(files))
    }

    /// Deletes kept answers older than `resultKept`.
    static func removeExpiredResults(in directory: URL) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".result") {
            let path = directory.appending(path: name).path
            if let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
               Date().timeIntervalSince(modified) > resultKept {
                unlink(path)
            }
        }
    }

    /// The service's answer to an account action. A sign-in carries its `code` word, and the
    /// account it ended on.
    static func response(_ request: ControlRequest, _ outcome: ControlOutcome) -> ControlResponse {
        guard signInActions.contains(request.action) else { return request.answer(outcome.ok, outcome.message) }
        guard outcome.ok else {
            let code = outcome.signInFailure ?? "failed"
            // The login was saved before the check failed: say so, never "nothing changed".
            if code == "saved_unchecked" {
                // Who was saved, and whether that is the account asked for.
                var data: [String: ControlJSON]? = outcome.signedIn.map { ["account": $0] }
                var message = outcome.message
                if let other = otherAccount(request, outcome.signedIn), let asked = request.account {
                    data = other.data
                    if case let .object(account)? = outcome.signedIn, case let .string(email)? = account["email"] {
                        message = "This is a different account: signed in to \(email), not \(asked). \(savedWords(email, account)). " + message
                    }
                }
                return request.answer(false, message, code, fix: "Run `\(burn) doctor`.", data: data)
            }
            return request.answer(false, outcome.message, code, fix: fix(code))
        }
        if let wrong = otherAccount(request, outcome.signedIn) { return wrong }
        return request.answer(true, outcome.message, "signed_in", data: outcome.signedIn.map { ["account": $0] })
    }

    /// "<email> was already saved and is now refreshed" or "<email> was added", from `alreadySaved`.
    static func savedWords(_ email: String, _ account: [String: ControlJSON]) -> String {
        account["alreadySaved"] == .bool(true) ? "\(email) was already saved and is now refreshed" : "\(email) was added"
    }

    /// `add <provider> <email>` that ended on another account: that account was added (the sign-in
    /// was saved), but not the one asked for, so the answer says so instead of `signed_in`.
    static func otherAccount(_ request: ControlRequest, _ signedIn: ControlJSON?) -> ControlResponse? {
        guard
            [.addClaude, .addCodex].contains(request.action), let asked = request.account,
            case let .object(account)? = signedIn, case let .string(email)? = account["email"],
            email.caseInsensitiveCompare(asked) != .orderedSame
        else { return nil }
        let provider = request.action == .addClaude ? "claude" : "codex"
        return request.answer(
            false, "Signed in to \(email), not \(asked). \(savedWords(email, account)); \(asked) was not added.", "other_account",
            fix: "Sign out of \(email) in the browser, or open the link in a private window, then run `\(burn) add \(provider) \(asked)` again.",
            data: ["account": .object(account), "asked": .string(asked)]
        )
    }

    /// What to do about a failure, by its fixed word.
    static func fix(_ code: String) -> String {
        switch code {
        case "wrong_account":
            "Sign out of the other account in the browser, or open the link in a private window, then try again."
        case "workspace_taken":
            "To add another Codex account, sign in to a workspace Burn doesn't hold yet."
        default: "Check `\(burn) status`, then try again."
        }
    }

    /// The fixed word for a failed sign-in.
    static func failureCode(_ error: any Error) -> String? {
        switch error {
        case ClaudeSwitchError.signInNotLive: "saved_unchecked"
        case ControlSignInError.cancelled: "cancelled"
        case ControlSignInError.invalidCode, ProviderAuthenticatorError.partialCode: "wrong_code"
        case ProviderAuthenticatorError.timedOut: "sign_in_ended"
        case ProviderAuthenticatorError.identityMismatch: "wrong_account"
        case ProviderAuthenticatorError.workspaceTaken: "workspace_taken"
        default: nil
        }
    }
}

extension ControlJSON {
    /// The account a sign-in ended on, as `code` prints it. Email and ID only.
    /// `alreadySaved`: the account was enrolled before this sign-in saved it (refreshed, not added).
    /// `active`: the tool on this Mac is signed in to it; left out when Burn could not tell.
    static func signedIn(_ provider: String, email: String, id: String, active: Bool?, alreadySaved: Bool) -> ControlJSON {
        var account: [String: ControlJSON] = ["provider": .string(provider), "email": .string(email), "id": .string(id),
                                              "alreadySaved": .bool(alreadySaved)]
        account["active"] = active.map(ControlJSON.bool)
        return .object(account)
    }
}

/// Codex's device sign-in, published through the bridge files: the link and the short code to
/// type on the site. Nothing comes back through the FIFO. The files go when it ends.
struct CodexBridgeLoginRunner: LoginCommandRunning {
    let files: ControlSignInFiles
    private let timeout: Duration = .seconds(900)

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        let channel = ControlSignInChannel(files: files)
        defer { channel.finish() }
        let endsAt = Date().addingTimeInterval(Double(timeout.components.seconds))
        try await DeviceCodeLoginRunner(
            timeout: timeout,
            publish: { url, userCode in try channel.publish(url, endsAt: endsAt, userCode: userCode) },
            onBrowserFallback: { try? channel.publishBrowserFallback(endsAt: endsAt) },
            checkCancelled: { try channel.checkCancelled() }
        ).run(executable: executable, arguments: arguments, environment: environment)
    }
}

/// What an account action a person ordered ended with.
struct ControlOutcome: Sendable {
    let ok: Bool
    let message: String
    var signedIn: ControlJSON? = nil
    var signInFailure: String? = nil
}
