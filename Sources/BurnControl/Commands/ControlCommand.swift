// The `burn-control` command itself, kept in the library so every entry point (the public binary, or a private one)
// routes the same commands. Each main.swift only picks its ControlComposition and calls `ControlCommand.main`.
//
//   burn-claude           the Claude helper: the public binary under that name (ClaudeHelper)
//   burn-control setup    install or upgrade ~/Applications/Burn.app (SetupCommand), and uninstall
//   burn-control run      the service (the LaunchAgent runs this)
//   burn-control help     every other command (ControlCommandList); each takes --json
import BurnAccounts
import BurnCore
import Foundation

public enum ControlCommand {
    /// What a command line asks for. Kept apart from running it so the parsing is tested.
    enum Invocation {
        case run
        /// `notify`: a sign-in alert from another computer, as JSON on stdin (ControlNotify).
        case notify
        /// `share`: another computer's logged hours, as JSON on stdin, for this one's (SharedHours).
        case share
        /// `share-readings`: another computer's readings, as JSON on stdin, for this one's (SharedReadings).
        case shareReadings
        /// A command from ControlCommandList. `json`: `--json` was given somewhere after the name.
        case command(ControlCommandKind, json: Bool)
        /// Bad usage: exit 2. `json` as above, so even this answer can be JSON.
        case badUsage(json: Bool)
    }

    static let jsonFlag = "--json"
    /// What people type at any tool before they know its commands.
    private static let flags = ["--help": "help", "-h": "help", "--version": "version"]

    /// What the service and other computers run. Each takes nothing, not even `--json`.
    private static let plain: [String: Invocation] = ["run": .run, "notify": .notify, "share": .share, "share-readings": .shareReadings]

    static func invocation(from arguments: [String]) -> Invocation {
        if let first = arguments.first, let plain = plain[first] { return arguments.count == 1 ? plain : .badUsage(json: false) }
        let rest = arguments.dropFirst()
        let json = rest.contains(jsonFlag)
        guard let name = arguments.first,
              let entry = ControlCommandList.entry(named: name),
              let kind = entry.parse(rest.filter { $0 != jsonFlag }) else { return .badUsage(json: json) }
        return .command(kind, json: json)
    }

    /// Set once, before anything prints: answers (and `fail`) print JSON.
    nonisolated(unsafe) static var answersAsJSON = false

    /// The whole of an entry point: the program name and its arguments in, the exit code out. Some failures exit the
    /// process directly. `composition` is the entry point's choice of extension, only used for `run`. `setUp` answers
    /// `setup` and `uninstall`.
    @MainActor
    public static func main(
        _ commandLine: [String] = CommandLine.arguments, composition: ControlComposition,
        setUp: ([String], URL) -> ControlAnswer = SetupCommand.live
    ) async -> Int32 {
        let executable = URL(fileURLWithPath: commandLine[0]).absoluteURL
        let arguments = commandLine.dropFirst().prefix(1).map { flags[$0] ?? $0 } + commandLine.dropFirst(2)
        if executable.lastPathComponent == ClaudeHookInstallation.helperName { ClaudeHelper.run() }
        answersAsJSON = arguments.contains(jsonFlag)
        switch SetupCommand.route(arguments, executable: executable, home: FileManager.default.homeDirectoryForCurrentUser) {
        case .setup:
            return emit(setUp(arguments, executable))
        case .here where arguments.first == "uninstall":
            return emit(setUp(arguments, executable))
        case .here:
            return await run(arguments: arguments, composition: composition)
        case .installed(let binary):
            // Replaces this process, so it returns only when it failed.
            let argv = ([binary.path] + arguments).map { strdup($0) } + [nil]
            execv(binary.path, argv)
            return emit(SetupCommand.notSetUp)
        case .notSetUp:
            return emit(SetupCommand.notSetUp)
        }
    }

    /// Every command but `setup` and `uninstall`.
    @MainActor
    private static func run(arguments: [String], composition: ControlComposition) async -> Int32 {
        let folder = ControlFolder()
        switch invocation(from: arguments) {
        case .badUsage(let json):
            answersAsJSON = json
            return emit(ControlAnswer.badUsage().withText(ControlCommandList.help()))
        case .run:
            return await ServiceHost.run(composition: composition)
        case .notify:
            return ControlNotify.run(inbox: folder.inbox)
        case .share:
            let paths = AppPaths()
            let settings = paths.accountFolder.refusal == nil ? try? ConfigurationStore(path: paths.configuration).load() : nil
            return folder.hours.answer(hosts: settings?.hosts)
        case .shareReadings:
            return SharedReadings(paths: BurnPaths(home: FileManager.default.homeDirectoryForCurrentUser)).answer()
        case .command(.local(let answer), let json):
            return emit(await answer(ControlContext(folder: folder, json: json)))
        case .command(.request(let request), let json):
            // A sign-in with --json, or with no one to read the link and type, prints the link and returns (ControlAgentSignIn).
            let agentSignIn = ControlAgentSignIn.returnsAtLink(
                request, json: json, terminal: isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0
            )
            let queue = folder.queue
            let relay = request.pasteCode == true && !agentSignIn
                ? ControlSignInFiles(directory: queue.signIn, id: request.id).map {
                    ControlPasteRelay(files: $0, prompt: TerminalCodePrompt()) { text in
                        FileHandle.standardOutput.write(Data(text.utf8))
                    }
                }
                : nil
            // Before the status wait below (up to 20 seconds), so Ctrl-C there still answers.
            if !agentSignIn { withdrawOnInterrupt(request, from: queue, relay: relay) }
            // No status, or one the service stopped writing: answer at once, not after 30 seconds.
            if await ControlStatusRead.surelyDown(ControlContext(folder: folder, json: json)) {
                return emit(.notRunning)
            }
            if agentSignIn { return emit(await ControlAgentSignIn.start(request, queue: queue)) }
            return emit(await send(request, to: queue, relay: relay))
        }
    }

    /// Prints an answer as JSON (one line, stdout) or as text, and returns its exit code.
    @discardableResult
    static func emit(_ answer: ControlAnswer) -> Int32 {
        if answersAsJSON {
            print(answer.json)
        } else if answer.textGoesToStandardError {
            FileHandle.standardError.write(Data((answer.text + "\n").utf8))
        } else {
            print(answer.text)
        }
        return answer.exitCode
    }

    /// Prints a failure and exits at once, for a command that can't return its answer.
    static func fail(_ message: String, word: String, code: Int32) -> Never {
        emit(ControlAnswer(ok: false, code: word, message: message, exitCode: code))
        exit(code)
    }

    /// Ctrl-C while a request still waits to be picked up takes it back, so it can never run
    /// later by surprise. Once picked up it runs to the end, except
    /// that a sign-in is told to stop waiting for a code (`relay`), and a lost
    /// SSH session (SIGHUP) counts as an interrupt there.
    @MainActor private static var interruptSources: [DispatchSourceSignal] = []
    @MainActor private static func withdrawOnInterrupt(_ request: ControlRequest, from queue: ControlQueue, relay: ControlPasteRelay?) {
        for code in interruptSignals(pasteCode: relay != nil) {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler {
                fail(interrupted(request, queue: queue, relay: relay, submitted: submitted), word: "interrupted", code: 130)
            }
            source.resume()
            interruptSources.append(source)
        }
    }

    static func interruptSignals(pasteCode: Bool) -> [Int32] {
        pasteCode ? [SIGINT, SIGTERM, SIGHUP] : [SIGINT, SIGTERM]
    }

    /// Set once the request file is written. An interrupt before that has nothing to take back.
    @MainActor private static var submitted = false

    /// What an interrupt does before the command exits; returns the message to print.
    @MainActor static func interrupted(_ request: ControlRequest, queue: ControlQueue, relay: ControlPasteRelay?, submitted: Bool) -> String {
        guard submitted else {
            relay?.finish()
            return "Cancelled; the request was not sent."
        }
        let withdrawn = queue.withdraw(id: request.id)
        // A request taken back never started a sign-in: nothing to tell the service.
        if withdrawn { relay?.finish() } else { relay?.cancel() }
        return withdrawn
            ? "Cancelled; the request was not run."
            : "Interrupted, but the service already took the request. Check `\(burn) status`."
    }

    /// The interrupt handlers are already installed (`withdrawOnInterrupt`).
    @MainActor static func send(_ request: ControlRequest, to queue: ControlQueue, relay: ControlPasteRelay?) async -> ControlAnswer {
        do {
            try queue.submit(request)
            // Handlers run on the main queue, so none runs between the write and this line.
            submitted = true
        } catch {
            return .notSent
        }
        let start = Date()
        var claimed = false
        while true {
            if let response = queue.takeResponse(id: request.id) {
                relay?.finish()
                return ControlAnswer(response)
            }
            if queue.wasDropped(id: request.id) {
                relay?.finish()
                return ControlAgentSignIn.answerGone(request.id, queue: queue)
            }
            relay?.tick()
            // Input ended and the service was told to stop: its answer is due at once.
            if let gaveUpAt = relay?.gaveUpAt, Date().timeIntervalSince(gaveUpAt) > 15 {
                fail("The service has not answered. Check `\(burn) status`.", word: "no_answer_yet", code: 4)
            }
            let waited = Date().timeIntervalSince(start)
            // Unclaimed after half a minute: the service is down or stuck. Take the request back
            // so it can never run later by surprise.
            if !claimed, waited > 30 {
                if queue.withdraw(id: request.id) {
                    relay?.finish()
                    return .takenBack
                }
                claimed = true
            }
            // The service may wait up to two minutes for a running refresh before starting.
            if waited > request.action.answerTimeout + 180 {
                relay?.cancel()
                fail("No answer yet. Check `\(burn) status`; the action may still finish.", word: "no_answer_yet", code: 4)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
