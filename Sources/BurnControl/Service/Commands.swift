import BurnAccounts
import BurnCore
import BurnLogic
import BurnProfile
import Foundation

/// What a person or their agent orders. Each command runs alone, off the loop's passes, and keeps every identity and
/// provider check; only the trial an automatic act needs is skipped.
extension BurnService {
    func handle(_ request: ControlRequest) async -> ControlResponse {
        switch request.action {
        case .refresh:
            let tools = [Tool.claude, .codex]
            defer { release(tools) }
            let free = await hold(tools)
            makeDue(Tool.allCases)
            // Never held: its own loop polls it.
            wake(.antigravity)
            guard free else { return stopping ? stoppingAnswer(request) : busy(request) }
            async let claude = pass(.claude), codex = pass(.codex)
            guard await (claude, codex) == (true, true) else { return stoppingAnswer(request) }
            guard settings != nil else { return request.answer(.configUnreadable) }
            return request.answer(true, await note() ?? "Refreshed.")
        case .recheckCodexSessions:
            guard let recheck = await ops.recheckCodexSessions else {
                return request.answer(false, "Codex session checks are not available here.")
            }
            guard let settings = readSettings() else { return request.answer(.configUnreadable) }
            guard settings.switching else { return request.answer(false, "Usage-only mode is on.") }
            Task { _ = await admitted(recheck) }
            return request.answer(true, "Rechecking Codex sessions.")
        case .addExistingClaude: return await addExisting(request, .claude)
        case .addExistingCodex: return await addExisting(request, .codex)
        case .removeClaude: return await remove(request, .claude)
        case .removeCodex: return await remove(request, .codex)
        case .switchClaude, .reauthClaude, .addClaude: return await change(request, .claude)
        case .switchCodex, .reauthCodex, .addCodex, .resetCodex: return await change(request, .codex)
        }
    }

    /// A poll and a pass of a held tool, so the answer, status.json and the report agree on what is in use now. False
    /// when an earlier pass outlasts the wait or the service is closing: the tool stays due, for its loop.
    @discardableResult
    private func passNow(_ tool: Tool, acts: Bool = true) async -> Bool {
        _ = await hold([tool])
        makeDue([tool])
        return await pass(tool, acts: acts)
    }

    // MARK: Switch, sign in, reset

    private func change(_ request: ControlRequest, _ tool: Tool) async -> ControlResponse {
        defer { release([tool]) }
        guard await hold([tool]) else { return stopping ? stoppingAnswer(request) : busy(request) }
        var done: ControlOutcome
        do {
            if request.action != .resetCodex, let refusal = folderRefusal() { throw CommandRefusal(.accountFolder(refusal)) }
            done = try await act(request)
        } catch let refusal as CommandRefusal {
            return request.answer(refusal.answer)
        } catch {
            done = ControlOutcome(ok: false, message: stopping && (error as? ControlSignInError) == .cancelled
                ? AccountMessages.stoppedSignIn : AccountMessages.failure(error),
                signInFailure: ControlAgentSignIn.failureCode(error))
        }
        // The accounts listed may have changed since the login came back.
        if done.signedIn != nil { accounts.signInSaved() }
        // The pass after a switch orders nothing new, so the answer is true when it comes.
        let switched = [.switchClaude, .switchCodex].contains(request.action)
        if done.ok {
            let read = await passNow(tool, acts: !switched), message = done.message
            if switched {
                let next = read ? nextSwitch(tool) : nil
                done = ControlOutcome(ok: true, message: "\(message) \(Self.rulesStillApply(next))")
            } else if read, request.action == .resetCodex {
                done = ControlOutcome(ok: true, message: "\(message) Limits refreshed.")
            }
        }
        // An unfinished switch stays visible after any command.
        if done.message != AccountMessages.recoveryRequired, await logins.claude.switchUnfinished() {
            done = ControlOutcome(ok: done.ok, message: "\(done.message) \(AccountMessages.recoveryRequired)",
                                  signedIn: done.signedIn, signInFailure: done.signInFailure)
        }
        return ControlAgentSignIn.response(request, done)
    }

    private func act(_ request: ControlRequest) async throws -> ControlOutcome {
        let settings: BurnConfiguration
        do { settings = try configuration.load() } catch { throw CommandRefusal(.configUnreadable) }
        switch request.action {
        case .addClaude: return try await signInClaude(request, nil)
        case .addCodex: return try await signInCodex(request, nil)
        case .switchClaude, .reauthClaude:
            let profile = try NamedAccount.claude(request.account, in: settings.claudeProfiles)
            let account = try polled(accounts.lastRead.claude?.first {
                $0.accountUUID.caseInsensitiveCompare(profile.accountUUID) == .orderedSame
            }, profile.email)
            let reauth = request.action == .reauthClaude
            let usable = if !reauth { true }
                else if account.isActive { await logins.claude.liveLoginUsable(of: profile.accountUUID, now: clock.now) }
                else { !refusedClaude.contains(profile.accountUUID.lowercased()) }
            let offered = AccountRules.claude(account, usageOnly: settings.usageOnly, loginUsable: usable)
            if reauth {
                let ends = await logins.signInEnds(profile.accountUUID)
                guard AccountRules.claudeReauthAllowed(offered: offered, signInEndsAt: ends, now: clock.now) else {
                    throw CommandRefusal(message: AccountRules.claudeReauthRefusal(
                        offered: offered, isActive: account.isActive, usageOnly: settings.usageOnly, signInEndsAt: ends))
                }
                return try await signInClaude(request, profile)
            }
            try check(offered, is: .switchAccount, isActive: account.isActive, usageOnly: settings.usageOnly)
            do { try await accounts.manualSwitch(profile.accountUUID, tool: .claude) } catch {
                if (error as? ClaudeSwitchError)?.needsTargetSignIn == true {
                    refusedClaude.insert(profile.accountUUID.lowercased())
                }
                throw error
            }
            refusedClaude.remove(profile.accountUUID.lowercased())
            recordDone(.switchTo(profile.accountUUID, .plan), tool: .claude)
            return ControlOutcome(ok: true, message: "Claude switched to \(profile.email).")
        case .switchCodex, .reauthCodex, .resetCodex:
            let profile = try NamedAccount.codex(request.account, in: settings.codexProfiles)
            let account = try polled(accounts.lastRead.codex?.first { $0.accountID == profile.accountID }, profile.email)
            if request.action == .resetCodex {
                guard AccountRules.codexResetOffered(account) else {
                    throw CommandRefusal(
                        message: "Control offers a reset only for a signed-in account with a reset credit.")
                }
                return await reset(profile)
            }
            let reauth = request.action == .reauthCodex
            if !reauth || !AccountRules.codexReauthAllowed(account) {
                try check(AccountRules.codex(account, usageOnly: settings.usageOnly), is: reauth ? .reauthenticate : .switchAccount,
                          isActive: account.isActive, usageOnly: settings.usageOnly)
            }
            if reauth { return try await signInCodex(request, profile) }
            try await accounts.manualSwitch(profile.accountID, tool: .codex)
            recordDone(.switchTo(profile.accountID, .plan), tool: .codex)
            return ControlOutcome(ok: true, message: "Codex switched to \(profile.email).")
        default:
            preconditionFailure("\(request.action) is not an account change")
        }
    }

    /// A switch by hand is offered only while Burn may switch too, and its next check decides afresh: `next` is where
    /// it would go now.
    private static func rulesStillApply(_ next: String?) -> String {
        "Burn still follows its rules, so it may move to \(next ?? "another account") at its next check. "
            + "To stay on this one, run `\(burn) deny switching`."
    }

    private func polled<Account>(_ account: Account?, _ email: String) throws -> Account {
        guard let account else {
            throw CommandRefusal(message: "\(email) has not been polled yet. Try again in a minute.")
        }
        return account
    }

    private func check(_ offered: AccountAction?, is asked: AccountAction, isActive: Bool, usageOnly: Bool) throws {
        guard offered != asked else { return }
        throw CommandRefusal(message: AccountRules.refusal(asked: asked, offered: offered, isActive: isActive,
                                                                     usageOnly: usageOnly))
    }

    private func reset(_ profile: CodexProfile) async -> ControlOutcome {
        switch await accounts.manualReset(profile.accountID, tool: .codex) {
        case .done:
            addActivity(Report.Activity(tool: .codex, action: .credit, account: profile.accountID, at: clock.now))
            return ControlOutcome(ok: true, message: "Reset applied for \(profile.email).")
        case .unsure:
            return ControlOutcome(ok: false, message:
                "Burn tried to reset \(profile.email), but Codex has not confirmed it, so a credit may be used. "
                    + "Burn keeps checking. Look at the account's limits before you reset again: that may use another credit.")
        case .kept(let reason, _):
            return ControlOutcome(ok: reason == .nothingToReset, message: Self.kept(reason, profile.email))
        }
    }

    /// Why no credit was spent, in words for the command line.
    static func kept(_ reason: CreditAnswer.Reason, _ email: String) -> String {
        switch reason {
        case .nothingToReset: "Nothing to reset for \(email). No limit is exhausted, so the credit was kept."
        case .noCredit: "\(email) has no reset credits available."
        case .signedOut: "\(email) needs a new sign-in, so no reset was sent. Run `\(burn) reauth codex \(email)`."
        case .tokenExpiring:
            "That Codex account's access token expires within \(Int(CodexAccountService.resetTokenMargin / 60)) minutes, so no reset was sent. Burn's next poll renews it. Try again in a few minutes."
        case .held: "An agent run is using Codex, so no reset was sent for \(email). Try again when it ends."
        case .settling:
            "No reset was sent for \(email): an earlier reset is still being confirmed. Try again in a few minutes."
        case .turnedDown:
            "Codex turned down a reset for \(email) a few minutes ago, so none was sent. Try again in ten minutes."
        case .unread: "\(email) could not be read, so no reset was sent. Try again in a minute."
        case .busy: "Another reset is running, so none was sent for \(email). Try again in a minute."
        case .noJournal: "No reset was sent for \(email): Burn can't read its record of earlier resets."
        case .notNow: "No reset was sent for \(email): the credit can't be used right now. Try again in a minute."
        }
    }

    /// The person's part of a sign-in, all that a stop cancels: passes carry on meanwhile. Once it returns a login no
    /// pass starts and one still running acts on nothing, so the caller saves the login at once, a stop or not.
    private func whileThePersonSignsIn<T: Sendable>(
        _ tool: Tool, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard !stopping else { throw ControlSignInError.cancelled }
        let person = Task { try await body() }
        cancelSignIn = { person.cancel() }
        release([tool])
        defer {
            cancelSignIn = nil
            keepOff([tool])
        }
        do {
            let login = try await person.value
            accounts.signInSaved()
            return login
        } catch {
            // However the command line put it, a sign-in the stop cut short was cancelled.
            throw stopping ? ControlSignInError.cancelled : error
        }
    }

    /// `profile`: the account a reauth names; nil adds whichever account signs in.
    private func signInClaude(_ request: ControlRequest, _ profile: ClaudeProfile?) async throws -> ControlOutcome {
        let channel = ControlSignInChannel(files: try signInFiles(request)), logins = logins
        defer { channel.finish() }
        // Both before the person signs in: a login that could not be saved is refused now, not once it is done.
        let enrolled = try configuration.load().claudeProfiles
        do { try await logins.claudeVault.checkSave(accountUUID: profile?.accountUUID) } catch {
            append("a Claude sign-in could not be saved: \(error)")
            throw ControlSignInError.cannotSave
        }
        let signIn = try await whileThePersonSignsIn(.claude) {
            try await logins.signInClaude(email: profile?.email, runner: channel.loginRunner)
        }
        if let refusal = folderRefusal() { throw AccountFolderRefused(message: refusal) }
        let person = signIn.profile
        // Settings that broke during the sign-in fall back to the ones before it, so the login is still saved.
        let already = ((try? configuration.load().claudeProfiles) ?? enrolled).contains {
            $0.accountUUID.caseInsensitiveCompare(person.accountUUID) == .orderedSame
        }
        let live: Bool
        do { live = try await logins.save(signIn, expected: profile?.accountUUID, enrolled: enrolled, now: clock.now) }
        catch let error as ClaudeSwitchError where error == .signInNotLive {
            // Saved all the same, so the answer names who was. Claude Code may be using it: `active` is left out.
            refusedClaude.remove(person.accountUUID.lowercased())
            return ControlOutcome(ok: false, message: AccountMessages.failure(error), signedIn: .signedIn(
                "claude", email: person.email, id: person.accountUUID, active: nil, alreadySaved: already),
                signInFailure: ControlAgentSignIn.failureCode(error))
        }
        refusedClaude.remove(person.accountUUID.lowercased())
        let message = if let profile {
            live ? "Claude reauthenticated \(profile.email) and signed Claude Code on this Mac in to it."
                : "Claude reauthenticated \(profile.email). The active account and running sessions were not changed."
        } else if already {
            "That Claude account was already enrolled. Its saved sign-in was refreshed."
        } else {
            live ? "Added \(person.email). Claude Code on this Mac is now signed in to it."
                : "Added \(person.email) as a standby account. The active account was not changed."
        }
        return ControlOutcome(ok: true, message: message, signedIn: .signedIn(
            "claude", email: person.email, id: person.accountUUID, active: live, alreadySaved: already))
    }

    /// Where a sign-in's link goes back to the command.
    private func signInFiles(_ request: ControlRequest) throws -> ControlSignInFiles {
        guard request.pasteCode == true,
              let files = ControlSignInFiles(directory: folder.queue.signIn, id: request.id) else {
            throw CommandRefusal(message: "Update \(burn): a sign-in now shows its link in the command.")
        }
        return files
    }

    private func signInCodex(_ request: ControlRequest, _ profile: CodexProfile?) async throws -> ControlOutcome {
        let runner = PersonLoginRunner(base: CodexBridgeLoginRunner(files: try signInFiles(request))) { login in
            try await self.whileThePersonSignsIn(.codex, login)
        }
        let beforeSave: @Sendable () async throws -> Void = {
            if let refusal = await self.folderRefusal() { throw AccountFolderRefused(message: refusal) }
        }
        if let profile {
            let live = try await logins.authenticator.reauthenticateCodex(
                profile, runner: runner, configurationStore: configuration, beforeSave: beforeSave)
            return ControlOutcome(ok: true, message: live ? "Codex reauthenticated."
                                      : "Codex reauthenticated \(profile.email). The active account was not changed.",
                                  signedIn: .signedIn("codex", email: profile.email, id: profile.accountID, active: live,
                                                      alreadySaved: true))
        }
        let added = try await logins.authenticator.enrollCodex(
            runner: runner, configurationStore: configuration, beforeSave: beforeSave)
        let before = try configuration.load()
        let already = before.codexProfiles.contains { $0.accountID == added.accountID }
        let active = added.accountID == before.activeCodexAccountID
        try configuration.update(.init(enrollCodexProfile: added))
        let message = if !already {
            "Added \(added.email) as standby. Use Switch to make it active."
        } else if active {
            "\(added.email) is already the active Codex account. "
                + "Run `\(burn) reauth codex \(added.email)` to refresh the live session."
        } else {
            "\(added.email) was already enrolled. Its credential was refreshed."
        }
        return ControlOutcome(ok: true, message: message, signedIn: .signedIn(
            "codex", email: added.email, id: added.accountID, active: active, alreadySaved: already))
    }

    // MARK: Add a login already on this Mac, remove an account

    /// Refused at once, never queued behind a poll: neither may touch a login something else is reading. Nil when
    /// the work may go on.
    private func refusal(_ request: ControlRequest) -> ControlResponse? {
        guard !Self.signIns.contains(where: isPassing) else { return accountBusy(request) }
        if let refusal = folderRefusal() {
            return request.answer(.accountFolder(refusal))
        }
        return nil
    }

    private static let signIns = [Tool.claude, .codex]

    private func unfinished(_ request: ControlRequest) -> ControlResponse {
        request.answer(false, "A switch was left unfinished. Burn settles it on the next poll.", "busy",
                       fix: "Check `\(burn) status`, then try again.")
    }

    private func addExisting(_ request: ControlRequest, _ provider: AccountProvider) async -> ControlResponse {
        func account(_ login: FoundLogin) -> ControlJSON { json(login.provider, email: login.email, id: login.id) }
        if let refusal = refusal(request) { return refusal }
        _ = await hold(Self.signIns)
        defer { release(Self.signIns) }
        do { _ = try configuration.load() } catch { return request.answer(.configUnreadable) }
        if await logins.claude.switchUnfinished() { return unfinished(request) }
        let id = request.account ?? "", tool = provider.rawValue
        do {
            switch try await logins.existing.add(provider, id: id) {
            case .added(let login):
                accounts.signInSaved()
                await passNow(provider == .claude ? .claude : .codex)
                return request.answer(true, "Added \(login.email) as the active \(tool) account. "
                                      + "Burn keeps its own copy of the login.",
                                      "added", data: ["account": account(login)])
            case .alreadyAdded(let email):
                return request.answer(true, "\(email) is already in Burn.", "already_added")
            case .wrongAccount(let live):
                let named = live.map { "\($0.email) (\($0.id))" } ?? "another account"
                return request.answer(false, "The \(tool) login on this Mac is now \(named), not \(id). Nothing changed.",
                                      "wrong_account",
                                      fix: "Run `\(burn) status --json` and ask before adding the account it finds.",
                                      data: live.map { ["found": account($0)] })
            case .codexInKeychain:
                return request.answer(false, LiveLoginAdoption.codexKeychainReason, "login_in_keychain",
                                      fix: CodexLoginStore.fix, needsPerson: true)
            case .unclear:
                return request.answer(false, "Burn can't tell whether its saved copy or the live login is newer, "
                                      + "so nothing changed.",
                                      "unclear", fix: "Run `\(burn) add \(tool) --json` to sign in again.")
            case .refreshing:
                return request.answer(false, "The login was being refreshed. Try again.", "refreshing",
                                      fix: "Run the same command again.")
            case .couldNotRead(let reason):
                return request.answer(false, reason, "could_not_read", fix: provider == .claude
                    ? "Allow the Keychain prompt if one shows, then run the same command again."
                    : "Run `codex login` again, then run the same command again.", needsPerson: true)
            case .nothingFound:
                return request.answer(false, "No \(tool) login is signed in on this Mac.", "nothing_found",
                                      fix: "Run `\(burn) add \(tool) --json` to sign in.")
            case .busy:
                return accountBusy(request)
            }
        } catch {
            let code = ControlAgentSignIn.failureCode(error) ?? "failed"
            return request.answer(false, "The account could not be added: \(AccountMessages.failure(error))", code,
                                  fix: ControlAgentSignIn.fix(code))
        }
    }

    private func remove(_ request: ControlRequest, _ provider: AccountProvider) async -> ControlResponse {
        if let refusal = refusal(request) { return refusal }
        _ = await hold(Self.signIns)
        defer { release(Self.signIns) }
        let id: String, email: String
        do {
            let settings = try configuration.load()
            if provider == .claude {
                let profile = try NamedAccount.claude(request.account, in: settings.claudeProfiles)
                (id, email) = (profile.accountUUID, profile.email)
            } else {
                let profile = try NamedAccount.codex(request.account, in: settings.codexProfiles)
                (id, email) = (profile.accountID, profile.email)
            }
        } catch {
            return request.answer((error as? CommandRefusal)?.answer ?? .configUnreadable)
        }
        if await logins.claude.switchUnfinished() { return unfinished(request) }
        do { try await updater.stopAdding() } catch { return accountBusy(request) }
        let kept: String, setAside: String?
        do {
            switch try await logins.removal.remove(provider, id: id) {
            case .removed: (kept, setAside) = ("Burn had no saved login file for it.", nil)
            case .removedKeptFile:
                (kept, setAside) = ("Burn kept its saved login file, because another account in Burn shares it.", nil)
            case .removedSetAside(let path):
                (kept, setAside) = ("Burn moved its saved login file to \(path); Burn never deletes a saved login, "
                    + "so deleting that file is up to you.", path)
            case .liveLoginUnclear:
                return request.answer(false, "Burn can't tell whose Codex login is live, so nothing changed.", "busy",
                                      fix: "Run `codex login` again, then run the same command again.")
            case .noSuchAccount:
                return request.answer(.noSuchAccount("No enrolled account matches \(request.account ?? "")."))
            case .busy: return accountBusy(request)
            }
        } catch let refused as SetAsideRefused {
            return request.answer(false, "Nothing changed: \(refused.folder) is a link (or not a real folder), so Burn "
                + "would move the saved login out of its vault.", "failed", fix: "Make that folder a real folder inside Burn's "
                + "account folder, then run the same command again.", needsPerson: true)
        } catch {
            return request.answer(false, "The account could not be removed: \(AccountMessages.failure(error))", "failed",
                                  fix: "Restart Burn; it finishes a removal cut short when it starts.")
        }
        if provider == .claude { refusedClaude.remove(id.lowercased()) }
        accounts.signInSaved()
        await passNow(provider == .claude ? .claude : .codex)
        var data = ["account": json(provider, email: email, id: id)]
        if let setAside { data["setAside"] = .string(setAside) }
        return request.answer(true, "Removed \(email) from Burn. Its login on this Mac is untouched. \(kept)", "removed",
                      data: data)
    }

    private func json(_ provider: AccountProvider, email: String, id: String) -> ControlJSON {
        .object(["provider": .string(provider.rawValue), "email": .string(email), "id": .string(id)])
    }

    // MARK: Refusals

    func busy(_ request: ControlRequest) -> ControlResponse {
        let signingIn = cancelSignIn != nil
        return request.answer(false, signingIn
            ? "A sign-in is waiting for its code. Finish or cancel it first."
            : "Another refresh, account change or request is still running. Try again in a moment.", "busy",
            fix: signingIn ? "Run `\(burn) code --cancel` to end the waiting sign-in." : "Try again in a moment.")
    }

    private func accountBusy(_ request: ControlRequest) -> ControlResponse {
        request.answer(false, "A switch, sign-in or poll is running. Try again in a moment.", "busy",
                       fix: "Run the same command again in a minute.")
    }

    func stoppingAnswer(_ request: ControlRequest) -> ControlResponse {
        request.answer(false, "Burn is stopping, so this was not run. Send it again once the service is back.")
    }

    /// Why the account folder can no longer be used: nothing is saved into it then. Looks again each time, as
    /// `app.accountFolder` may keep an earlier answer.
    private func folderRefusal() -> String? { AccountFolder.resolve(home: app.home).refusal }
}

/// A login command run as the person's part of a sign-in.
private struct PersonLoginRunner: LoginCommandRunning {
    let base: any LoginCommandRunning
    let wait: @Sendable (@escaping @Sendable () async throws -> Void) async throws -> Void

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        try await wait { try await base.run(executable: executable, arguments: arguments, environment: environment) }
    }
}
