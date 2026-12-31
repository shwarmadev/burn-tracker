// Each order a person can give the running service.
import BurnCore
import BurnLogic
import BurnProfile
import Foundation
import Testing
@testable import BurnAccounts
@testable import BurnControl

/// What a person or their agent orders of the service, on a scratch home with fake accounts and no provider.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CODEX_HOME"] == nil))
struct ServiceCommandTests {
    static let one = "11111111-1111-4111-8111-111111111111", two = "22222222-2222-4222-8222-222222222222"
    static let added = "33333333-3333-4333-8333-333333333333"

    /// Two accounts of each tool, the first in use. `usage_only` and a key Burn doesn't know are there to be kept.
    static let config = """
    {"usage_only": false, "kept": 7,
     "claude_profiles": [
      {"account_uuid": "\(one)", "email": "one@example.com"},
      {"account_uuid": "\(two)", "email": "two@example.com"}],
     "codex": {"active_account_id": "acct-one", "profiles": [
      {"account_id": "acct-one", "email": "one@example.com", "plan": "pro"},
      {"account_id": "acct-two", "email": "two@example.com", "plan": "pro"}]}}
    """

    /// The second Claude account, its saved login refused.
    static let rejected = ClaudeAccountUsage(accountUUID: two, email: "two@example.com", isActive: false,
                                             freshness: .rejected, fiveHour: nil, weekly: nil, fable: nil)

    private func harness() async throws -> Harness {
        let harness = Harness(config: Self.config)
        harness.accounts.lastRead = LastRead(
            claude: [(Self.one, "one"), (Self.two, "two")].map {
                ClaudeAccountUsage(accountUUID: $0.0, email: "\($0.1)@example.com", isActive: $0.1 == "one",
                                   freshness: .fresh, fiveHour: nil, weekly: nil, fable: nil)
            },
            codex: ["one", "two"].map {
                CodexAccountUsage(accountID: "acct-\($0)", email: "\($0)@example.com", isActive: $0 == "one",
                                  freshness: .fresh, shortWindow: nil, weekly: nil, availableResetCredits: 1)
            })
        let vault = FileClaudeCredentialVault(directory: harness.app.claudeCredentials)
        for id in [Self.one, Self.two] { try await vault.save(Self.saved(id), accountUUID: id) }
        return harness
    }

    private static func login(_ token: String) -> Data {
        Data("""
        {"claudeAiOauth":{"accessToken":"\(token)-access","refreshToken":"\(token)-refresh","expiresAt":1900000000000}}
        """.utf8)
    }

    /// A login as Burn's vault keeps it.
    private static func saved(_ id: String) -> Data {
        Data("""
        {"schema_version":1,"account_uuid":"\(id)","oauth_account":{"accountUuid":"\(id)"},
        "claude_ai_oauth":{"accessToken":"saved-access","refreshToken":"saved-\(id)","expiresAt":1900000000000}}
        """.utf8)
    }

    private static func state(_ id: String, _ email: String) -> Data {
        Data(#"{"oauthAccount":{"accountUuid":"\#(id)","emailAddress":"\#(email)"}}"#.utf8)
    }

    /// The live Claude login on this Mac.
    private static func live(_ harness: Harness, _ id: String, _ email: String) async throws {
        await harness.credentials.write(login("live"))
        try state(id, email).write(to: harness.app.claudeState)
    }

    private static func signIn(_ id: String, _ email: String) throws -> ClaudeSignIn {
        try #require(ClaudeSignIn(state: state(id, email), shared: login("new")))
    }

    private func send(_ request: ControlRequest, to harness: Harness) async throws -> ControlResponse {
        var answer: ControlResponse?
        try harness.folder.queue.submit(request)
        for _ in 0..<2_000 where answer == nil {
            answer = harness.folder.queue.takeResponse(id: request.id)
            if answer == nil {
                if harness.clock.isAwaitedWithinASecond { harness.clock.advance(1) }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        return try #require(answer)
    }

    private static func alreadySaved(_ answer: ControlResponse) -> Bool? {
        guard case .object(let account)? = answer.data?["account"], case .bool(let saved)? = account["alreadySaved"] else {
            return nil
        }
        return saved
    }

    // MARK: Each action

    @Test func aSwitchGoesToTheAccountNamedAndThePageShowsItAtOnce() async throws {
        let harness = try await harness(), service = await harness.service()
        _ = await service.handle(ControlRequest(action: .refresh))
        let generation = harness.accounts.generation
        let claude = await service.handle(ControlRequest(action: .switchClaude, account: "two@example.com"))
        #expect(claude.message == "Claude switched to two@example.com. "
                + "Burn still follows its rules, so it may move to another account at its next check. "
                + "To stay on this one, run `burn deny switching`.")
        let codex = await service.handle(ControlRequest(action: .switchCodex, account: "acct-two"))
        #expect(codex.message == "Codex switched to two@example.com. "
                + "Burn still follows its rules, so it may move to another account at its next check. "
                + "To stay on this one, run `burn deny switching`.")
        #expect(harness.accounts.generation == generation + 2)
        let orders = harness.accounts.calls.filter { $0.hasPrefix("order") }
        #expect(orders == ["order claude \(Self.two)", "order codex acct-two"])
        #expect(harness.accounts.calls.last == "poll codex")
        #expect(harness.report?.activity.map(\.account) == ["acct-two", Self.two])
    }

    /// Rule 1 always wants the week that ends soonest, so the next check may move on: said, never done unsaid.
    @Test func aSwitchRule1WouldUndoSaysSoAndLastsPastTheAnswer() async throws {
        let harness = try await harness(), service = await harness.service()
        _ = await service.handle(ControlRequest(action: .refresh))
        harness.accounts.set(.claude, poll(reading(Self.one, 50, days: 1), reading(Self.two, 50, days: 5), active: Self.two))
        let answer = await service.handle(ControlRequest(action: .switchClaude, account: Self.two))
        #expect(answer.ok && harness.accounts.acts.isEmpty)
        #expect(answer.message.hasSuffix("Burn still follows its rules, so it may move to \(Self.one)@example.com at its "
                                         + "next check. To stay on this one, run `burn deny switching`."))
        harness.clock.advance(60)
        await service.pass(.claude)
        #expect(harness.accounts.acts == ["switch claude \(Self.one) plan"])
    }

    @Test func aSwitchTheCardWouldNotOfferIsRefusedInWords() async throws {
        let harness = try await harness(), service = await harness.service()
        let active = await service.handle(ControlRequest(action: .switchCodex, account: "acct-one"))
        #expect((active.ok, active.message) == (false, "That account is already active."))
        let unknown = await service.handle(ControlRequest(action: .switchCodex, account: "nobody"))
        #expect((unknown.ok, unknown.code) == (false, "no_such_account"))
        #expect(!harness.accounts.calls.contains { $0.hasPrefix("order") })
    }

    @Test func aProviderErrorReachesThePersonWhoAsked() async throws {
        let harness = try await harness(), service = await harness.service()
        _ = await service.handle(ControlRequest(action: .refresh))
        harness.accounts.refuse(ClaudeSwitchError.activeAccountNotEnrolled)
        let answer = await service.handle(ControlRequest(action: .switchClaude, account: Self.two))
        #expect((answer.ok, answer.message) == (false, AccountMessages.failure(ClaudeSwitchError.activeAccountNotEnrolled)))
    }

    @Test(arguments: [(CreditAnswer.done, true), (.unsure, false)]
        + CreditAnswer.Reason.allCases.map { (.kept($0), $0 == .nothingToReset) })
    func aResetSaysWhatBecameOfTheCredit(result: CreditAnswer, ok: Bool) async throws {
        let harness = try await harness(), service = await harness.service()
        harness.accounts.answerReset(result)
        let answer = await service.handle(ControlRequest(action: .resetCodex, account: "acct-one"))
        #expect(answer.ok == ok)
        if case .kept(let reason, _) = result {
            #expect(answer.message == BurnService.kept(reason, "one@example.com") + (ok ? " Limits refreshed." : ""))
        }
        #expect(harness.accounts.count("order reset codex acct-one") == 1)
        #expect((harness.report?.activity.first?.action == .credit) == (result == .done))
    }

    @Test func eachReasonForNoResetHasItsOwnWords() {
        let words = CreditAnswer.Reason.allCases.map { BurnService.kept($0, "one@example.com") }
        #expect(Set(words).count == words.count)
    }

    /// A command only writes the file, so the service sees it within a second, whatever else it is doing.
    @Test func aPowerChangedInTheFileCountsWithinASecond() async throws {
        let harness = try await harness(), spy = SpyExtension()
        let service = await harness.service(ops: spy)
        let running = Task { try? await service.run() }
        await harness.until { harness.status?.usageOnly == false && harness.clock.isAwaitedWithinASecond }
        for usageOnly in [true, false] {
            harness.write(config: Self.config.replacingOccurrences(of: #""usage_only": false"#, with: #""usage_only": \#(usageOnly)"#))
            harness.clock.advance(1)
            await harness.until { harness.status?.usageOnly == usageOnly }
            #expect(harness.status?.usageOnly == usageOnly)
            // The extension hears at once, not on the next pass.
            for _ in 0..<500 where await spy.changes.last != usageOnly { try await Task.sleep(for: .milliseconds(2)) }
            #expect(await spy.changes.last == usageOnly)
        }
        await service.stop()
        await running.value
    }

    @Test func anAnswerIsOutOnlyOnceTheStatusShowsWhatItChanged() async throws {
        let harness = try await harness(), spy = SpyExtension(), queue = harness.folder.queue
        let service = await harness.service(ops: spy)
        try queue.prepare()
        let request = ControlRequest(action: .refresh, createdAt: serviceStart)
        await MainActor.run { spy.onStatus = { #expect(!queue.hasResponse(id: request.id)) } }
        await service.take(request)
        await harness.until { queue.hasResponse(id: request.id) }
        #expect(harness.status?.polledAt != nil)
        #expect(queue.takeResponse(id: request.id)?.ok == true)
    }

    @Test func aRefreshPollsClaudeAndCodexNow() async throws {
        let harness = try await harness(), service = await harness.service()
        _ = await service.handle(ControlRequest(action: .refresh))
        let answer = await service.handle(ControlRequest(action: .refresh))
        #expect((answer.ok, answer.message) == (true, "Refreshed."))
        #expect(harness.accounts.count("poll claude") == 2 && harness.accounts.count("poll codex") == 2)
    }

    @Test func aLoginAlreadyOnThisMacIsAddedAndAnAccountRemoved() async throws {
        let harness = try await harness(), service = await harness.service()
        try await Self.live(harness, Self.added, "new@example.com")
        let added = await service.handle(ControlRequest(action: .addExistingClaude, account: Self.added))
        #expect(added.code == "added", "\(added.message)")
        #expect(try harness.store.load().claudeProfiles.contains { $0.accountUUID == Self.added })
        let removed = await service.handle(ControlRequest(action: .removeClaude, account: "new@example.com"))
        #expect(removed.code == "removed", "\(removed.message)")
        #expect(harness.accounts.calls.filter { $0 == "stopAdding" }.count == 1)
        #expect(try harness.store.load().claudeProfiles.map(\.accountUUID) == [Self.one, Self.two])
        let codex = await service.handle(ControlRequest(action: .removeCodex, account: "acct-two"))
        #expect(codex.code == "removed", "\(codex.message)")
        #expect(harness.accounts.generation == 3)
    }

    @Test func anExistingCodexLoginThatIsNotThereIsSaidSo() async throws {
        let harness = try await harness(), service = await harness.service()
        let answer = await service.handle(ControlRequest(action: .addExistingCodex, account: "acct-new"))
        #expect(answer.code == "nothing_found", "\(answer.message)")
    }

    @Test func aTeammatesCodexLoginIsRefusedWhileBurnHoldsTheirWorkspace() async throws {
        let harness = try await harness(), service = await harness.service()
        try #require(harness.app.codexHome.path.hasPrefix(harness.home.path))
        try FileManager.default.createDirectory(at: harness.app.codexHome, withIntermediateDirectories: true)
        let auth = harness.app.codexHome.appending(path: "auth.json"), before = try harness.store.data()
        func add() async throws -> ControlResponse {
            await service.handle(ControlRequest(action: .addExistingCodex, account: "acct-two"))
        }

        try ControlExistingLoginsTests.codexLogin("acct-two", "teammate@example.com").write(to: auth)
        let refused = try await add()
        try ControlExistingLoginsTests.codexLogin("acct-two", "Two@example.com").write(to: auth)
        let same = try await add()

        #expect((refused.ok, refused.code) == (false, "workspace_taken"))
        #expect(refused.message.contains("two@example.com") && refused.fix?.contains("remove") == false)
        #expect((same.ok, same.code) == (true, "already_added"))
        #expect(try harness.store.data() == before)
    }

    @Test func aClaudeSignInIsSavedBeforeItsAccountIsListed() async throws {
        let harness = try await harness()
        let service = await harness.service(signIn: { _ in try Self.signIn(Self.added, "new@example.com") })
        try harness.folder.queue.prepare()
        let answer = await service.handle(ControlRequest(action: .addClaude, pasteCode: true))
        #expect(answer.ok, "\(answer.message)")
        #expect(Self.alreadySaved(answer) == false)
        #expect(try harness.store.load().claudeProfiles.last?.email == "new@example.com")
        let vault = FileClaudeCredentialVault(directory: harness.app.claudeCredentials)
        let saved = try await vault.load(accountUUID: Self.added)
        #expect(String(decoding: saved ?? Data(), as: UTF8.self).contains("new-access"))
        let again = await service.handle(ControlRequest(action: .addClaude, pasteCode: true))
        #expect(Self.alreadySaved(again) == true)
        #expect(try harness.store.load().claudeProfiles.count == 3)
    }

    /// A login that works is left alone: Burn may switch to it while the person signs in, and the sign-in would replace
    /// it. A switch can still refuse one the last reading called fine, and its answer names a reauth.
    @Test(arguments: [ClaudeSwitchError.targetUnavailable, .targetMayBeLiveLogin])
    func anAccountNotInUseThatReadsFineTakesANewSignInOnlyOnceASwitchRefusedIt(_ error: ClaudeSwitchError) async throws {
        let harness = try await harness()
        let service = await harness.service(signIn: { _ in try Self.signIn(Self.two, "two@example.com") })
        try harness.folder.queue.prepare()
        func send(_ action: ControlAction) async -> Bool {
            await service.handle(ControlRequest(action: action, account: Self.two, pasteCode: true)).ok
        }
        #expect(!(await send(.reauthClaude)))
        harness.accounts.refuse(ClaudeSwitchError.targetCheckFailed)
        #expect(!(await send(.switchClaude)))
        #expect(!(await send(.reauthClaude)), "an outage says nothing of the login")
        harness.accounts.refuse(error)
        #expect(!(await send(.switchClaude)))
        #expect(await send(.reauthClaude))
        #expect(!(await send(.reauthClaude)), "the new sign-in works")
    }

    enum AfterRefusal: CaseIterable { case failedSwitch, workingSwitch, addedAgain, removed }

    /// The refusal is that account's own: it lasts through anything that says nothing of its login, and no longer.
    @Test(arguments: AfterRefusal.allCases)
    func aRefusedLoginIsRememberedUntilItIsReplaced(_ after: AfterRefusal) async throws {
        let harness = try await harness()
        let service = await harness.service(signIn: { _ in try Self.signIn(Self.two, "two@example.com") })
        try harness.folder.queue.prepare()
        func send(_ action: ControlAction) async -> Bool {
            await service.handle(ControlRequest(action: action, account: Self.two, pasteCode: true)).ok
        }
        harness.accounts.refuse(ClaudeSwitchError.targetUnavailable)
        #expect(!(await send(.switchClaude)))
        switch after {
        case .failedSwitch:
            harness.accounts.refuse(ClaudeSwitchError.targetCheckFailed)
            #expect(!(await send(.switchClaude)))
        case .workingSwitch:
            #expect(await send(.switchClaude))
        case .addedAgain:
            #expect(await service.handle(ControlRequest(action: .addClaude, pasteCode: true)).ok)
        case .removed:
            #expect(await send(.removeClaude))
            try await Self.live(harness, Self.two, "two@example.com")
            #expect(await send(.addExistingClaude))
        }
        #expect(await send(.reauthClaude) == (after == .failedSwitch))
    }

    @Test func aReauthThatSignsInAnotherAccountChangesNothing() async throws {
        let harness = try await harness()
        harness.accounts.lastRead.claude = [Self.rejected]
        let service = await harness.service(signIn: { _ in try Self.signIn(Self.one, "one@example.com") })
        try harness.folder.queue.prepare()
        let answer = await service.handle(ControlRequest(action: .reauthClaude, account: Self.two, pasteCode: true))
        #expect(!answer.ok)
        let vault = FileClaudeCredentialVault(directory: harness.app.claudeCredentials)
        for id in [Self.one, Self.two] {
            let saved = try await vault.load(accountUUID: id) ?? Data()
            #expect(String(decoding: saved, as: UTF8.self).contains("saved-access"))
        }
    }

    @Test(arguments: [ControlAction.addCodex, .reauthCodex])
    func aCodexSignInWithNoCodexSaysSo(action: ControlAction) async throws {
        let harness = try await harness()
        harness.accounts.lastRead.codex = [CodexAccountUsage(
            accountID: "acct-two", email: "two@example.com", isActive: false, freshness: .rejected, shortWindow: nil,
            weekly: nil)]
        let service = await harness.service()
        let answer = await service.handle(ControlRequest(action: action, account: "acct-two", pasteCode: true))
        #expect((answer.ok, answer.message) == (false, AccountMessages.failure(ProviderAuthenticatorError.cliUnavailable)))
    }

    @Test(arguments: [ControlAction.addClaude, .addCodex])
    func aSignInFromACommandThatCannotShowTheLinkIsRefused(action: ControlAction) async throws {
        let answer = try await harness().service().handle(ControlRequest(action: action))
        #expect((answer.ok, answer.message) == (false, "Update burn: a sign-in now shows its link in the command."))
    }

    @Test func aCodexRecheckGoesToTheExtensionThatHasOne() async throws {
        let harness = try await harness(), spy = SpyExtension()
        let bare = await harness.service()
        #expect(await bare.handle(ControlRequest(action: .recheckCodexSessions)).ok == false)
        let service = await harness.service(ops: spy)
        let answer = await service.handle(ControlRequest(action: .recheckCodexSessions))
        #expect((answer.ok, answer.message) == (true, "Rechecking Codex sessions."))
        for _ in 0..<500 where await spy.rechecks == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await spy.rechecks == 1)
    }

    @Test func aBrokenSettingsFileRefusesASignInBeforeItAsksAndKeepsOneAlreadyDone() async throws {
        let harness = try await harness()
        harness.accounts.lastRead.claude = [Self.rejected]
        let service = await harness.service(signIn: { _ in
            harness.write(config: "{ not json")
            return try Self.signIn(Self.two, "two@example.com")
        })
        try harness.folder.queue.prepare()
        let request = ControlRequest(action: .reauthClaude, account: Self.two, pasteCode: true)
        let saved = await service.handle(request)
        #expect(saved.ok, "\(saved.message)")
        let vault = FileClaudeCredentialVault(directory: harness.app.claudeCredentials)
        #expect(String(decoding: try await vault.load(accountUUID: Self.two) ?? Data(), as: UTF8.self).contains("new-access"))
        let refused = await service.handle(request)
        #expect((refused.ok, refused.code) == (false, "config_unreadable"))
    }

    /// docs/settings.md: one code and one fix for settings Burn can't read, whichever command met them.
    @Test func everyCommandSaysTheSettingsCannotBeRead() async throws {
        let harness = try await harness(), service = await harness.service()
        harness.write(config: "{ not json")
        let settings = await ControlSettings(context: .init(folder: harness.folder, home: harness.app.home)).permissions()
        for action in [ControlAction.refresh, .switchClaude, .switchCodex, .resetCodex, .addCodex, .addExistingClaude,
                       .addExistingCodex, .removeClaude, .removeCodex] {
            let answer = await service.handle(ControlRequest(action: action, account: Self.two, pasteCode: true))
            #expect((answer.ok, answer.code, answer.fix, answer.needsPerson) == (false, "config_unreadable", settings.fix, true), "\(action)")
        }
    }

    @Test func everyAccountChangeSaysTheAccountFolderCannotBeUsed() async throws {
        let harness = try await harness(), service = await harness.service()
        let folder = AccountFolder.folder(home: harness.app.home), moved = harness.app.home.appending(path: "moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        let settings = await ControlSettings(context: .init(folder: harness.folder, home: harness.app.home)).permissions()
        #expect(settings.code == "account_folder")
        for action in [ControlAction.switchClaude, .switchCodex, .addCodex, .removeClaude, .addExistingClaude] {
            let answer = await service.handle(ControlRequest(action: action, account: Self.two, pasteCode: true))
            #expect(ControlAnswer(answer) == settings, "\(action)")
        }
    }

    /// INSTALL.md: a missing `active` counts as true, so nobody is offered to remove an account Claude Code may be using.
    @Test func aSignInSavedButNotCheckedDoesNotSayTheAccountIsAStandby() async throws {
        let harness = try await harness()
        let service = await harness.service(signIn: { _ in try Self.signIn(Self.added, "new@example.com") })
        try harness.folder.queue.prepare()
        // A switch cut short, with one saved copy that could be the live login's but can't be read.
        try await Self.live(harness, Self.one, "one@example.com")
        try Data().write(to: harness.app.claudeSwitchJournal)
        try Data("damaged".utf8).write(to: harness.app.claudeCredentials.appending(path: "\(Self.two).json"))
        let answer = await service.handle(ControlRequest(action: .addClaude, pasteCode: true))
        #expect((answer.ok, answer.code) == (false, "saved_unchecked"), "\(answer.message)")
        #expect(answer.data?["account"] == .object(["provider": .string("claude"), "email": .string("new@example.com"),
                                                    "id": .string(Self.added), "alreadySaved": .bool(false)]))
    }

    /// The new login is saved but a switch before it is still unsettled: the answer says both.
    @Test func aSignInSavedButNotCheckedStillSaysASwitchIsUnfinished() {
        let said = "\(AccountMessages.failure(ClaudeSwitchError.signInNotLive)) \(AccountMessages.recoveryRequired)"
        let answer = ControlAgentSignIn.response(ControlRequest(action: .addClaude), ControlOutcome(
            ok: false, message: said, signInFailure: ControlAgentSignIn.failureCode(ClaudeSwitchError.signInNotLive)))
        #expect((answer.code, answer.message) == ("saved_unchecked", said))
    }

    @Test(arguments: [AccountError.codexHeld as any Error, CodexAccountServiceError.switchingDenied])
    func aCodexSwitchAnAgentRunHoldsOffSaysSo(_ error: any Error) async throws {
        let harness = try await harness(), service = await harness.service()
        harness.accounts.refuse(error)
        let answer = await service.handle(ControlRequest(action: .switchCodex, account: "acct-two"))
        #expect((answer.ok, answer.message)
            == (false, "An agent run is using Codex, so Burn did not switch. Nothing changed. Try again when it ends."))
    }

    /// A poll the network failed says nothing about the sign-in: the switch may go, and so may a new sign-in.
    @Test func aCodexAccountTheLastPollMissedCanStillBeSwitchedTo() async throws {
        let harness = try await harness(), service = await harness.service()
        harness.accounts.lastRead.codex = ["one", "two"].map {
            CodexAccountUsage(accountID: "acct-\($0)", email: "\($0)@example.com", isActive: $0 == "one",
                              freshness: .stale, shortWindow: nil, weekly: nil, issue: .timedOut)
        }
        let answer = await service.handle(ControlRequest(action: .switchCodex, account: "acct-two"))
        #expect(answer.ok, "\(answer.message)")
    }

    @Test func aLoginThatCouldNotBeSavedIsRefusedBeforeThePersonSignsIn() async throws {
        let harness = try await harness(), asked = Gate()
        harness.accounts.lastRead.claude = [Self.rejected]
        let service = await harness.service(signIn: { _ in
            asked.open()
            return try Self.signIn(Self.two, "two@example.com")
        })
        try harness.folder.queue.prepare()
        let file = harness.app.claudeCredentials.appending(path: "\(Self.two).json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: harness.home.appending(path: "elsewhere"))
        let answer = await service.handle(ControlRequest(action: .reauthClaude, account: Self.two, pasteCode: true))
        #expect((answer.ok, answer.message) == (false, AccountMessages.failure(ControlSignInError.cannotSave)))
        #expect(!asked.opened)
    }

    /// A person signing in while a poll that began meanwhile is stuck.
    private func signIn(over stuck: Gate, _ person: Gate, _ harness: Harness, _ request: ControlRequest) async throws
        -> (service: BurnService, pass: Task<Void, Never>) {
        let service = await harness.service(signIn: { _ in
            await withTaskCancellationHandler { await person.wait() } onCancel: { person.open() }
            return try Self.signIn(Self.added, "new@example.com")
        })
        try harness.folder.queue.prepare()
        await service.take(request)
        await harness.until { person.isHolding }
        harness.accounts.during("poll claude") { await stuck.wait() }
        let pass = Task { _ = await service.pass(.claude) }
        await harness.until { stuck.isHolding }
        return (service, pass)
    }

    @Test(arguments: [false, true])
    func aFinishedSignInIsSavedBeforeAnyWaitAndThroughAStop(stopping: Bool) async throws {
        let harness = try await harness(), stuck = Gate(), person = Gate(), queue = harness.folder.queue
        let request = ControlRequest(action: .addClaude, createdAt: serviceStart, pasteCode: true)
        let (service, pass) = try await signIn(over: stuck, person, harness, request)
        let stop = Task { if stopping { await service.stop() } else { person.open() } }
        await harness.until { (try? harness.store.load().claudeProfiles.count) == 3 }
        #expect(try harness.store.load().claudeProfiles.count == 3)
        #expect(stuck.isHolding && harness.accounts.generation > 0)
        stuck.open()
        await harness.until { queue.hasResponse(id: request.id) }
        #expect(queue.takeResponse(id: request.id)?.ok == true)
        await pass.value
        await stop.value
    }

    @Test func aPassThatOutlastsTheWaitIsLeftToFinishAlone() async throws {
        let harness = try await harness(), stuck = Gate(), person = Gate(), queue = harness.folder.queue
        let request = ControlRequest(action: .addClaude, createdAt: serviceStart, pasteCode: true)
        let (service, pass) = try await signIn(over: stuck, person, harness, request)
        person.open()
        await harness.until {
            harness.clock.advance(1)
            return queue.hasResponse(id: request.id)
        }
        #expect(queue.takeResponse(id: request.id)?.ok == true)
        #expect(harness.accounts.count("poll claude") == 1)
        stuck.open()
        await pass.value
        _ = await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 2)
    }

    @Test func passesCarryOnWhileASignInWaits() async throws {
        let harness = try await harness(), waiting = Gate()
        let service = await harness.service(signIn: { _ in
            await waiting.wait()
            return try Self.signIn(Self.added, "new@example.com")
        })
        try harness.folder.queue.prepare()
        let signIn = Task { await service.handle(ControlRequest(action: .addClaude, pasteCode: true)) }
        await harness.until { waiting.isHolding }
        await service.makeDue([.claude])
        await service.pass(.claude)
        #expect(harness.accounts.count("poll claude") == 1)
        waiting.open()
        #expect(await signIn.value.ok)
    }

    @Test func anUnfinishedSwitchIsSaidInEveryAnswerUntilItSettles() async throws {
        let harness = try await harness()
        let service = await harness.service(signIn: { _ in throw ControlSignInError.invalidCode })
        try harness.folder.queue.prepare()
        try Data().write(to: harness.app.claudeSwitchJournal)
        let paused = await service.handle(ControlRequest(action: .addClaude, pasteCode: true))
        #expect(!paused.ok && paused.message.hasSuffix(AccountMessages.recoveryRequired), "\(paused.message)")
        try FileManager.default.removeItem(at: harness.app.claudeSwitchJournal)
        let settled = await service.handle(ControlRequest(action: .addClaude, pasteCode: true))
        #expect(!settled.message.contains(AccountMessages.recoveryRequired))
    }

    // MARK: The queue

    @Test func aCommandDuringAnActWaitsForItThenRunsAlone() async throws {
        let harness = try await harness(), service = await harness.service(), gate = Gate()
        _ = await service.handle(ControlRequest(action: .refresh))
        harness.accounts.during("poll claude") { await gate.wait() }
        await service.makeDue([.claude])
        let pass = Task { await service.pass(.claude) }
        await harness.until { gate.isHolding }
        let command = Task { await service.handle(ControlRequest(action: .switchClaude, account: Self.two)) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!harness.accounts.calls.contains { $0.hasPrefix("order") })
        gate.open()
        #expect(await command.value.ok)
        _ = await pass.value
        #expect(harness.accounts.calls.filter { $0.hasPrefix("order") } == ["order claude \(Self.two)"])
    }

    @Test func aSecondCommandDuringASignInIsBusyAndAStopAnswersTheSignInOnce() async throws {
        let harness = try await harness(), waiting = Gate()
        let service = await harness.service(signIn: { _ in
            await withTaskCancellationHandler { await waiting.wait() } onCancel: { waiting.open() }
            throw CancellationError()
        })
        let running = Task { try? await service.run() }
        let signIn = ControlRequest(action: .addClaude, createdAt: serviceStart, pasteCode: true)
        await harness.until { harness.status != nil }
        try harness.folder.queue.submit(signIn)
        await harness.until(every: 1) { waiting.isHolding }
        let second = try await send(ControlRequest(action: .refresh, createdAt: harness.clock.now), to: harness)
        #expect(second.code == "busy")
        #expect(second.message == "A sign-in is waiting for its code. Finish or cancel it first.")
        await service.stop()
        let answer = harness.folder.queue.takeResponse(id: signIn.id)
        #expect(answer?.message == AccountMessages.stoppedSignIn)
        #expect(harness.status?.busy == false)
        await running.value
        #expect(harness.folder.queue.takeResponse(id: signIn.id) == nil)
        #expect(try harness.store.load().claudeProfiles.count == 2)
    }

    @Test func aStopLetsAnOrderFinishAndStartsNoPassAfterIt() async throws {
        let harness = try await harness(), service = await harness.service(), gate = Gate(), queue = harness.folder.queue
        _ = await service.handle(ControlRequest(action: .refresh))
        try queue.prepare()
        harness.accounts.during("order claude \(Self.two)") { await gate.wait() }
        let request = ControlRequest(action: .switchClaude, account: Self.two, createdAt: serviceStart)
        await service.take(request)
        await harness.until { gate.isHolding }
        let stop = Task { await service.stop() }
        while await !service.stopping { await Task.yield() }
        gate.open()
        #expect(await stop.value)
        #expect(queue.takeResponse(id: request.id)?.ok == true)
        #expect(harness.accounts.calls.last == "order claude \(Self.two)")
    }

    @Test func aRestartKeepsEachAnswerGivenAndEachClaimUntilItIsAnswered() async throws {
        let harness = try await harness(), queue = harness.folder.queue
        let requests = (0..<2).map { _ in ControlRequest(action: .addClaude, createdAt: serviceStart, pasteCode: true) }
        for request in requests { try queue.submit(request) }
        #expect(queue.claim().count == 2)
        let (kept, blocked) = (requests[0], requests[1])
        ControlAgentSignIn.keepResult(ControlResponse(id: kept.id, ok: true, message: "Added."), in: queue.signIn)
        let obstacle = queue.responses.appending(path: "\(blocked.id).json")
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: false)
        for run in 1...2 {
            let service = await harness.service()
            await service.prepareRequests()
            if run == 1 { try FileManager.default.removeItem(at: obstacle) }
        }
        #expect(queue.takeResponse(id: kept.id)?.ok == true)
        #expect(queue.takeResponse(id: blocked.id)?.message.hasPrefix("The service stopped while this was running.") == true)
    }

    @Test func aRestartAnswersWhatTheLastRunLeftAndRunsNoneOfIt() async throws {
        let harness = try await harness(), queue = harness.folder.queue
        let orphan = ControlRequest(action: .switchCodex, account: "acct-two", createdAt: serviceStart)
        try queue.submit(orphan)
        #expect(queue.claim().count == 1)
        let waiting = [5, 60].map { ControlRequest(action: .switchCodex, account: "acct-two", createdAt: after(-$0)) }
        for request in waiting { try queue.submit(request) }
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { queue.hasResponse(id: orphan.id) && waiting.allSatisfy { queue.hasResponse(id: $0.id) } }
        #expect(queue.takeResponse(id: orphan.id)?.message.hasPrefix("The service stopped while this was running.") == true)
        for request in waiting {
            #expect(queue.takeResponse(id: request.id)?.message == "The service restarted before this ran. Send it again.")
        }
        #expect(!harness.accounts.calls.contains { $0.hasPrefix("order") })
        await service.stop()
        await running.value
    }

    // MARK: status.json, the settings file, the update

    @Test func theStatusBeatsWhileAProviderHangsAndNamesTheToolNotRead() async throws {
        let harness = try await harness(), service = await harness.service(), hung = Gate()
        harness.accounts.during("poll codex") { await hung.wait() }
        let running = Task { try? await service.run() }
        await harness.until(every: 1) { harness.status?.busy == true && hung.isHolding }
        #expect(try #require(harness.status).unread == nil)
        await harness.until(every: 30) { harness.status?.unread != nil }
        let late = try #require(harness.status)
        #expect(late.unread == ["codex": serviceStart])
        #expect(late.claudeAccounts.count == 2 && late.codexAccounts.count == 2)
        #expect(try #require(late.checkedAt) >= after(ControlStatus.unreadAfter))
        hung.open()
        await service.stop()
        await running.value
    }

    @Test func aMissingAccountFolderOrBrokenSettingsKeepTheServiceUp() async throws {
        let harness = Harness()
        try FileManager.default.removeItem(at: harness.app.support)
        let service = await harness.service()
        let running = Task { try? await service.run() }
        await harness.until { harness.status != nil }
        #expect(harness.status?.usageOnly == true)
        harness.write(config: "{ not json")
        let broken = try await send(ControlRequest(action: .refresh, createdAt: harness.clock.now), to: harness)
        #expect(broken.code == "config_unreadable")
        #expect(harness.report?.notices.contains(BurnService.unreadableConfig) == true)
        harness.write(config: #"{"usage_only": false, "threshold": 97}"#)
        #expect(try await send(ControlRequest(action: .refresh, createdAt: harness.clock.now), to: harness).ok)
        #expect(harness.status?.usageOnly == false)
        await service.stop()
        await running.value
    }
}
