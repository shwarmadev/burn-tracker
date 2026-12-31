import BurnAccounts
import Foundation

public enum SignInPhase: String, Encodable {
    case starting, link, browser, partial, checking, done
    case expired, wrongAccount, wrongCode, busy, offline, failed, unsupported
}

/// One window owns at most one waiting sign-in. Never cancel somebody else's busy command.
@MainActor
public final class SignInSession {
    private var accounts: [SignInAccount]
    private let run: SignInRunner
    private var closed = false
    private var waiting = false
    /// The id of the sign-in this window started. Its code and cancel name it with `--id`, so
    /// they never reach another sign-in (say an agent's) started after this one ended.
    private var signInID: String?
    /// The start, or the cancel of an expiry, still being answered.
    private var starting: Task<SignInReply, Never>?
    private var expiry: Task<Void, Never>?
    private(set) var result: Task<Void, Never>?
    public var changed: () -> Void = {}
    public private(set) var number = 1
    public var total: Int { accounts.count }
    public var current: SignInAccount { accounts[number - 1] }
    /// By ID, as a sign-in's answer may spell the email its own way.
    public func isFor(_ account: SignInAccount) -> Bool { account.provider == current.provider && account.id == current.id }
    public var next: SignInAccount? { number < total ? accounts[number] : nil }
    public private(set) var url: URL?
    public private(set) var userCode: String?
    public private(set) var message: String?
    public private(set) var phase: SignInPhase = .starting {
        didSet { if !closed { changed() } }
    }

    public convenience init(accounts: [SignInAccount]) {
        self.init(accounts: accounts, run: runSignIn)
    }

    init(accounts: [SignInAccount], run: @escaping SignInRunner) {
        precondition(!accounts.isEmpty)
        self.accounts = accounts
        self.run = run
    }

    public func start() async {
        guard !closed, starting == nil, !waiting, phase != .done else { return }
        message = nil
        phase = .starting
        let task = run(current.arguments, nil)
        starting = task
        let reply = await task.value
        starting = nil
        guard !closed else { return }
        guard reply.waiting else { finish(reply); return }
        signInID = reply.id
        let browser = reply.code == "waiting_for_browser" && current.provider == .codex
        if !browser {
            guard let address = reply.url.flatMap(current.provider.signInURL) else {
                _ = await run(codeArguments(cancel: true), nil).value
                phase = .failed
                return
            }
            url = address
            userCode = reply.userCode
        }
        waiting = true
        if let end = reply.signInEndsAt.flatMap({ ISO8601DateFormatter().date(from: $0) }) {
            let delay = end.timeIntervalSinceNow
            guard delay > 0 else { await expire(); return }
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                await self.expire()
            }
        }
        phase = browser ? .browser : .link
        if current.provider == .codex { waitForResult(nil) }
    }

    public func submit(_ text: String) {
        guard !closed, current.provider == .claude, phase == .link || phase == .partial else { return }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SignInCode.whole(input) else { phase = .partial; return }
        phase = .checking
        waitForResult(input)
    }

    private func waitForResult(_ input: String?) {
        let task = run(codeArguments(cancel: false), input)
        result = Task { [weak self] in
            let answer = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled, let self, !closed else { return }
            clear()
            finish(answer)
        }
    }

    private func finish(_ answer: SignInReply) {
        switch answer.code {
        case "signed_in" where answer.ok:
            if let account = answer.account { accounts[number - 1] = account }
            phase = .done
        case "unsupported": phase = .unsupported
        case "busy": phase = .busy
        case "wrong_account": phase = .wrongAccount
        case "wrong_code": phase = .wrongCode
        case "not_waiting", "sign_in_ended", "cancelled": phase = .expired
        case "offline", "not_running", "no_answer_yet": phase = .offline
        // The service's own explanation: a login saved but not checked, or why it did not start or save one.
        case "failed", "unknown", "saved_unchecked", "workspace_taken", "account_folder", "config_unreadable", "no_such_account":
            message = answer.message
            phase = .failed
        default: phase = .failed
        }
    }

    public func advance() async {
        guard !closed, next != nil, phase == .done else { return }
        number += 1
        phase = .starting
        await start()
    }

    /// `code` or `code --cancel` for this window's sign-in. The service refuses an id that is no
    /// longer open, never falling through to whatever else waits.
    private func codeArguments(cancel: Bool) -> [String] {
        ["code"] + (cancel ? ["--cancel"] : []) + (signInID.map { ["--id", $0] } ?? []) + ["--json"]
    }

    private func clear() {
        waiting = false
        signInID = nil
        expiry?.cancel()
        expiry = nil
        result?.cancel()
        url = nil
        userCode = nil
    }

    func expire() async {
        guard !closed, waiting else { return }
        // Release the single command slot before offering another attempt.
        let arguments = codeArguments(cancel: true)
        clear()
        phase = .starting
        // Held as a start is, so a close waits for it.
        let cancel = run(arguments, nil)
        starting = cancel
        let reply = await cancel.value
        starting = nil
        guard !closed else { return }
        // A code taken just before the end finishes its save, and the cancel answers how, or that it can't tell.
        finish(reply)
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        let wasWaiting = waiting
        let arguments = codeArguments(cancel: true)
        clear()
        // A close during launch or an expiry must wait for ownership before cancelling the single shared slot.
        let reply = await starting?.value
        if wasWaiting {
            _ = await run(arguments, nil).value
        } else if let reply, reply.waiting {
            signInID = reply.id
            _ = await run(codeArguments(cancel: true), nil).value
        }
    }
}
