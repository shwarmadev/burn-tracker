import BurnAccounts
import BurnCore
import Foundation

/// The command queue: one request at a time, each answered once, whatever a stop or a crash cuts short.
extension BurnService {
    /// Before the first request: what the last run left half-done.
    func prepareRequests() async {
        do { try folder.queue.prepare() } catch { append("control folder could not be created: \(error)") }
        folder.queue.settleClaims(orphanAnswer)
        // Sent to the run before this one, for a Mac that may have moved on: answered, never run.
        for request in folder.queue.claim() {
            respond(request.answer(false, "The service restarted before this ran. Send it again."))
        }
        // By the Mac's own date, which dates the files.
        folder.queue.removeLeftovers(now: Date())
        await ClaudeSignInScratch.discardLeftovers(in: app.signInScratch)
        await logins.removal.repair()
        readSettings()
        usageOnlyTold = usageOnly
        await ops.start(usageOnly: usageOnlyTold)
    }

    /// Every second: new requests, a build brew brought, and status.json. No pass can hold it up.
    func serveRequests() async {
        while admits {
            folder.queue.claim().forEach(take)
            // `allow|deny switching` only writes config.json, the one place it is said: nothing here waits for who hears of it.
            readSettings()
            tellUsageOnly()
            lookForUpdate()
            ControlAgentSignIn.removeExpiredResults(in: folder.queue.signIn)
            await writeStatus()
            try? await clock.sleep(until: clock.elapsed + .seconds(1))
        }
    }

    func take(_ request: ControlRequest) {
        append("request \(request.action.rawValue)")
        guard !ControlQueue.isExpired(request, now: clock.now) else {
            return respond(request.answer(false, "That request waited too long and was not run. Send it again."))
        }
        // A sign-in can wait 15 minutes for its person, so a second command hears so at once.
        guard serving == nil else { return respond(busy(request)) }
        serving = request
        Task {
            let served: Void? = await admitted {
                let response = await handle(request)
                if request.pasteCode == true, ControlAgentSignIn.signInActions.contains(request.action) {
                    ControlAgentSignIn.keepResult(response, in: folder.queue.signIn)
                }
                // First, so whoever reads status.json on hearing the answer sees what the request changed.
                await writeStatus()
                finishServing(response)
            }
            if served == nil { finishServing(stoppingAnswer(request)) }
        }
    }

    private func finishServing(_ response: ControlResponse) {
        serving = nil
        respond(response)
    }

    private func respond(_ response: ControlResponse) {
        append("answer \(response.ok ? "done" : "failed"): \(response.message)")
        do { try folder.queue.answer(response) } catch { append("answer could not be written: \(error)") }
    }

    /// A stop ends a sign-in still waiting for its person; one that returned a login is saving, and is waited for.
    func cancelWaitingSignIn() {
        guard let cancelSignIn else { return }
        if let serving, let files = ControlSignInFiles(directory: folder.queue.signIn, id: serving.id) {
            ControlSignInRelay.cancel(files)
        }
        cancelSignIn()
    }

    /// A sign-in that ended before its answer went out keeps the result it left. A first add cut short leaves no
    /// account listed, so "check status" would not help.
    private func orphanAnswer(_ request: ControlRequest) -> ControlResponse {
        if let files = ControlSignInFiles(directory: folder.queue.signIn, id: request.id),
           let kept = ControlAgentSignIn.keptResult(files) { return kept }
        let saved = try? configuration.load()
        let tool: String? = switch request.action {
        case .addClaude where saved?.claudeProfiles.isEmpty == true: "claude"
        case .addCodex where saved?.codexProfiles.isEmpty == true: "codex"
        default: nil
        }
        return request.answer(false, tool.map {
            "The service stopped during this sign-in, so no account was added. Run `\(burn) add \($0)` again."
        } ?? "The service stopped while this was running. Check `\(burn) status` before retrying.")
    }

    // MARK: status.json

    /// What a person must know about the service itself, beside what each command answers.
    func note() async -> String? {
        if settings == nil { return Self.unreadableConfig }
        return await logins.claude.switchUnfinished() ? AccountMessages.recoveryRequired : nil
    }

    /// Written when it changed, and every `ControlStatus.heartbeat` all the same: its age shows the service is alive.
    func writeStatus() async {
        let status = currentStatus(note: await note(), codexSessions: await ops.codexSessions), now = clock.now
        if let written, written.status == status,
           abs(now.timeIntervalSince(written.at)) < ControlStatus.heartbeat { return }
        var dated = status
        dated.checkedAt = now
        do {
            try StateFile.write(dated, to: folder.status)
            if status.state != written?.status.state || status.message != written?.status.message {
                append("status \(status.state)\(status.message.map { ": \($0)" } ?? "")")
            }
            written = (status, now)
        } catch { append("status could not be written: \(error)") }
    }

    private func currentStatus(note: String?, codexSessions: String?) -> ControlStatus {
        let read = accounts.lastRead, claude = read.claude ?? [], codex = read.codex ?? []
        let polls = Tool.allCases.compactMap { lastPoll($0).poll?.at }
        var status = ControlStatus(
            state: settings == nil ? "failed" : polls.isEmpty ? "starting" : "watching", message: note,
            usageOnly: usageOnly, busy: inFlight > 0, codexSessions: codexSessions, polledAt: polls.max(),
            claudeAccounts: claude, codexAccounts: codex)
        status.version = ControlVersion.current
        status.tools = logins.tools
        (status.found, status.codexKeychain) = (host.found, host.codexKeychain)
        status.needsSignIn = ControlStatus.NeedsSignIn(read)
        let unread = Tool.allCases.map { ($0.rawValue, lastPoll($0).readAt ?? started) }
            .filter { clock.now.timeIntervalSince($0.1) >= ControlStatus.unreadAfter }
        status.unread = unread.isEmpty ? nil : Dictionary(uniqueKeysWithValues: unread)
        return status
    }
}
