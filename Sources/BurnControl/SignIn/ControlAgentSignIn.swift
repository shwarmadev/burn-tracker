// Sign-in with nothing held open, for agents and the Mac app's sign-in window:
// `add|reauth claude|codex ... --json` prints the link and returns while the service waits;
// `code` hands the pasted code to the waiting sign-in and waits for the result. This is the
// command's side; the service's answer is in Service/SignInAnswer.swift.
//
// A caller that goes away never blocks the next sign-in for long: the service stops waiting
// at `signInEndsAt` (15 minutes, PasteCodeLoginRunner), and `code --cancel` ends it at once.
// The code is checked whole before it is written anywhere, and then only into the service's
// FIFO. No answer holds a code or a login.
import BurnAccounts
import BurnCore
import Darwin
import Foundation

enum ControlAgentSignIn {
    /// How long `add` waits for the service to publish the link. The app window gives up
    /// after 30 seconds.
    static let linkWait: TimeInterval = 25

    static let signInActions: Set<ControlAction> = [.addClaude, .addCodex, .reauthClaude, .reauthCodex]

    /// True when `add` or `reauth` should print the link and return: `--json`, or no terminal.
    /// In a terminal without `--json` the command waits for the person (ControlPasteRelay).
    static func returnsAtLink(_ request: ControlRequest, json: Bool, terminal: Bool) -> Bool {
        signInActions.contains(request.action) && (json || !terminal)
    }

    static let browserOpened = "Device sign-in is off for this Codex account, so Codex opened its sign-in in the browser on this Mac."

    // MARK: - add | reauth

    /// Whose sign-in site a link for `action` must be on.
    static func signInProvider(_ action: ControlAction) -> AccountProvider? {
        switch action {
        case .addClaude, .reauthClaude: .claude
        case .addCodex, .reauthCodex: .codex
        default: nil
        }
    }

    /// Sends the sign-in request and returns once the link is published (`waiting_for_code`),
    /// or with the service's answer if it refused. The service keeps waiting after this exits.
    @MainActor
    static func start(_ request: ControlRequest, queue: ControlQueue, now: () -> Date = Date.init) async -> ControlAnswer {
        guard let files = ControlSignInFiles(directory: queue.signIn, id: request.id) else { return .badUsage() }
        do {
            try queue.submit(request)
        } catch {
            return .notSent
        }
        // The id only, so `code` finds this sign-in's answer once the link is gone.
        func noteStarted() {
            try? PrivateAtomicFile.replace(ControlSignInFiles.agentFile(in: queue.signIn), with: Data(request.id.utf8))
        }
        let start = now()
        while true {
            if let response = queue.takeResponse(id: request.id) { return ControlAnswer(response) }
            if queue.wasDropped(id: request.id) { return answerGone(request.id, queue: queue) }
            if let url = ControlSignInRelay.url(files) {
                guard signInProvider(request.action)?.signInURL(url.absoluteString) != nil else {
                    ControlSignInRelay.cancel(files)
                    return ControlAnswer(
                        ok: false, code: "failed",
                        message: "The sign-in link was not on the provider's own sign-in site, so Burn did not show it and cancelled the sign-in.",
                        fix: "Try again. If it keeps happening, update the provider's CLI."
                    )
                }
                noteStarted()
                return waiting(url: url, details: ControlSignInRelay.details(files), id: request.id)
            }
            if let details = ControlSignInRelay.details(files), details.browserOnThisMac == true {
                noteStarted()
                return ControlAnswer(
                    ok: true, code: "waiting_for_browser",
                    message: "\(browserOpened) Finish it there, then run `\(next(request.id))` to wait for the result.",
                    fix: "To end it: `\(next(request.id, cancel: true))`.",
                    needsPerson: true, data: ["signInEndsAt": .string(ISO8601DateFormatter().string(from: details.endsAt)), "id": .string(request.id)]
                )
            }
            if now().timeIntervalSince(start) > linkWait {
                if queue.withdraw(id: request.id) { return .takenBack }
                // Taken but no link: end it so it does not block the next sign-in.
                ControlSignInRelay.cancel(files)
                return ControlAnswer(
                    ok: false, code: "no_answer_yet",
                    message: "The sign-in link did not appear in time, so the sign-in was cancelled.",
                    fix: "Try again. If it keeps happening, check `\(burn) status`.", exitCode: 4
                )
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// The command that reads (or with `cancel`, ends) this sign-in, naming it by id.
    static func next(_ id: String, cancel: Bool = false) -> String {
        "\(burn) code\(cancel ? " --cancel" : "") --id \(id)"
    }

    static func waiting(url: URL, details: ControlSignInDetails?, id: String) -> ControlAnswer {
        var data: [String: ControlJSON] = ["url": .string(url.absoluteString), "id": .string(id)]
        if let endsAt = details?.endsAt { data["signInEndsAt"] = .string(ISO8601DateFormatter().string(from: endsAt)) }
        let message: String
        if let userCode = details?.userCode {
            data["userCode"] = .string(userCode)
            message = "Open the link on any device, sign in, and enter the code \(userCode). Then run `\(next(id))` to wait for the result."
        } else {
            message = "Open the link on any device, sign in, and paste the code back with `\(next(id))`."
        }
        var answer = ControlAnswer(ok: true, code: "waiting_for_code", message: message, needsPerson: true, data: data)
        // Plain text carries the same facts as JSON: the link, the code to type, the next command.
        var lines = [message, "Link: \(url.absoluteString)"]
        if case let .string(userCode)? = data["userCode"] { lines.append("Code: \(userCode)") }
        lines.append("Next: `\(next(id))`")
        lines.append("To end it: `\(next(id, cancel: true))`")
        answer.textOverride = lines.joined(separator: "\n")
        return answer
    }

    // MARK: - code

    static let entry = ControlCommandEntry(name: "code", usage: ["code [--cancel] [--id <id>]"]) { arguments in
        guard let (cancelling, id) = parse(arguments) else { return nil }
        return cancelling
            ? .local { context in await cancel(context.folder.queue, id: id) }
            : .local { context in await code(context.folder.queue, id: id, input: { readInput() }) }
    }

    /// `--cancel` and `--id <uuid>`, each at most once, in any order. Nil for anything else.
    static func parse(_ arguments: [String]) -> (cancel: Bool, id: String?)? {
        var cancelling = false
        var id: String?
        var rest = arguments[...]
        while let word = rest.popFirst() {
            switch word {
            case "--cancel" where !cancelling: cancelling = true
            case "--id" where id == nil:
                guard let value = rest.popFirst(), UUID(uuidString: value) != nil else { return nil }
                id = value
            default: return nil
            }
        }
        return (cancelling, id)
    }

    enum Pick {
        case found(ControlSignInFiles)
        case refused(ControlAnswer)
    }

    /// The sign-in `code` acts on: the one `id` names, else the only one open. Never guesses:
    /// with several open and no id, or an id that is not open, the answer says which are open.
    static func pick(_ queue: ControlQueue, id: String?, now: Date = Date()) -> Pick {
        let open = ControlSignInFiles.open(in: queue.signIn)
        let list = open.map(\.id).sorted().joined(separator: ", ")
        if let id {
            guard let files = ControlSignInFiles(directory: queue.signIn, id: id) else { return .refused(ControlAnswer.badUsage()) }
            // Finished too: its answer still queued (say, after a service restart) or kept.
            if open.contains(files) || queue.hasResponse(id: id) || keptResult(files, now: now) != nil { return .found(files) }
            var answer = notWaiting
            answer.message = "Sign-in \(id) is not open, so nothing was done."
            if !open.isEmpty { answer.fix = "Open now: \(list). Run `\(burn) code --id <id>` with one of these." }
            return .refused(answer)
        }
        guard open.count <= 1 else {
            return .refused(ControlAnswer(
                ok: false, code: "which_sign_in",
                message: "More than one sign-in is open (\(list)), so nothing was done.",
                fix: "Name one: `\(burn) code --id <id>` or `\(burn) code --cancel --id <id>`.",
                data: ["open": .array(open.map { .string($0.id) })]
            ))
        }
        guard let only = open.first else { return .refused(notWaiting) }
        return .found(only)
    }

    static let partialMessage = "That's only part of the code. Copy all of it, including the # in the middle."

    static let notWaiting = ControlAnswer(
        ok: false, code: "not_waiting",
        message: "No sign-in is waiting for a code.",
        fix: "Start one with `\(burn) add claude --json` or `\(burn) add codex --json`. For an account already in Burn, use `\(burn) reauth claude <email or ID> --json` or `\(burn) reauth codex <email or ID> --json`."
    )

    /// Hands over the code from `input` (empty for Codex, or to just wait) and waits for the
    /// sign-in's answer. Half a code answers `partial` and the sign-in keeps waiting.
    @MainActor
    static func code(_ queue: ControlQueue, id: String? = nil, input: @MainActor () -> String, now: () -> Date = Date.init) async -> ControlAnswer {
        let files: ControlSignInFiles
        switch pick(queue, id: id, now: now()) {
        case let .found(found): files = found
        case let .refused(answer): return answer
        }
        // Already finished: its answer at once, without reading stdin.
        if queue.hasResponse(id: files.id) || keptResult(files, now: now()) != nil {
            return await answer(files, queue: queue, until: now().addingTimeInterval(5), now: now) ?? notWaiting
        }
        let details = ControlSignInRelay.details(files)
        // Only Claude's sign-in reads a code, through its FIFO. Codex (device or browser) takes
        // nothing back, so stdin is never read for it.
        let takesCode = details?.userCode == nil && details?.browserOnThisMac != true && ControlSignInFiles.hasFIFO(files)
        let pasted = takesCode ? input().trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if !pasted.isEmpty {
            guard SignInCode.whole(pasted) else {
                return ControlAnswer(ok: false, code: "partial", message: partialMessage, fix: "Paste the whole code with `\(burn) code`.", needsPerson: true)
            }
            do {
                try ControlSignInRelay.send(pasted, to: files)
            } catch {
                return await answer(files, queue: queue, until: now().addingTimeInterval(5), now: now) ?? notWaiting
            }
        }
        // The service stops at signInEndsAt; a little more for the save and the closing poll.
        let until = (details?.endsAt ?? now().addingTimeInterval(15 * 60)).addingTimeInterval(60)
        return await answer(files, queue: queue, until: until, now: now) ?? ControlAnswer(
            ok: false, code: "no_answer_yet",
            message: "The sign-in has not answered yet.",
            fix: "Run `\(burn) code` again, or `\(burn) code --cancel` to end it.", exitCode: 4
        )
    }

    /// How long `--cancel` waits for the sign-in's answer. A sign-in still waiting stops within a
    /// moment; one whose code was already taken finishes its save first and answers that.
    static let cancelWait: TimeInterval = 120

    /// Ends the waiting sign-in and returns what really happened: `cancelled` only when nothing
    /// was saved. Once the code was taken the sign-in saves anyway, and its own answer
    /// (`signed_in` or the failure) comes back instead.
    @MainActor
    static func cancel(_ queue: ControlQueue, id: String? = nil, now: () -> Date = Date.init) async -> ControlAnswer {
        let files: ControlSignInFiles
        switch pick(queue, id: id, now: now()) {
        case let .found(found): files = found
        case let .refused(answer): return answer
        }
        ControlSignInRelay.cancel(files)
        // `cancelled` only from the service's own record that the sign-in stopped before saving.
        if let answer = await answer(files, queue: queue, until: now().addingTimeInterval(cancelWait), now: now) {
            return answer.code == "cancelled"
                ? ControlAnswer(ok: true, code: "cancelled", message: "The sign-in was cancelled. Nothing was saved.")
                : answer
        }
        // Gone with no record of how it ended: it may have saved a login.
        if queue.wasDropped(id: files.id) {
            return ControlAnswer(
                ok: false, code: "unknown",
                message: "Burn could not tell how the sign-in ended. It may have saved a login.",
                fix: "Run `\(burn) doctor`."
            )
        }
        return ControlAnswer(
            ok: false, code: "no_answer_yet",
            message: "The cancel was sent, but the sign-in has not answered. It may still be saving a login.",
            fix: "Run `\(burn) code` to see how it ended.", exitCode: 4
        )
    }

    /// The sign-in's answer once it comes, nil at `until` or if it is gone unanswered. Clears
    /// the agent note once its answer is read.
    @MainActor
    private static func answer(_ files: ControlSignInFiles, queue: ControlQueue, until: Date, now: () -> Date) async -> ControlAnswer? {
        let agentFile = ControlSignInFiles.agentFile(in: queue.signIn)
        func clearNote() {
            if (try? Data(contentsOf: agentFile)).map({ String(decoding: $0, as: UTF8.self) }) == files.id { unlink(agentFile.path) }
        }
        while now() < until {
            // The kept copy too: another `code` or `--cancel` may have taken the answer first.
            if let response = queue.takeResponse(id: files.id) ?? keptResult(files, now: now()) {
                clearNote()
                return ControlAnswer(response)
            }
            if queue.wasDropped(id: files.id) {
                clearNote()
                return nil
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    /// What to say of a request that left the queue with no answer to take: a sign-in's kept answer, when `code --cancel`
    /// elsewhere took it first. Otherwise an older service claimed a verb it does not know (ControlQueue.claim).
    static func answerGone(_ id: String, queue: ControlQueue) -> ControlAnswer {
        ControlSignInFiles(directory: queue.signIn, id: id).flatMap { keptResult($0) }.map { ControlAnswer($0) } ?? .updateNeeded
    }

    /// How long a sign-in's final answer stays readable after someone took it from the queue.
    static let resultKept: TimeInterval = 10 * 60

    static func resultFile(_ files: ControlSignInFiles) -> URL {
        files.directory.appending(path: "\(files.id).result")
    }

    /// The kept final answer of this sign-in, nil when none or older than `resultKept`.
    static func keptResult(_ files: ControlSignInFiles, now: Date = Date()) -> ControlResponse? {
        let file = resultFile(files)
        guard
            let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
            now.timeIntervalSince(modified) <= resultKept
        else { return nil }
        return StateFile.read(file)
    }

    /// One line from stdin. A terminal does not show what is typed.
    @MainActor
    static func readInput() -> String {
        let prompt = TerminalCodePrompt()
        if isatty(STDIN_FILENO) != 0 {
            FileHandle.standardError.write(Data("Paste the code (or press Return to just wait): ".utf8))
            prompt.start()
        }
        defer { prompt.restore() }
        return readLine(strippingNewline: true).map { String($0.prefix(4_096)) } ?? ""
    }
}
