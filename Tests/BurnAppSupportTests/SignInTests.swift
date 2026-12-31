import BurnAccounts
import Foundation
import Testing
@testable import BurnAppSupport

@MainActor
struct SignInTests {
    let claude = SignInAccount(provider: .claude, id: "studio", email: "studio@example.com")
    let codex = SignInAccount(provider: .codex, id: "build", email: "build@example.com")
    let link = SignInReply(ok: true, code: "waiting_for_code", url: "https://claude.ai/oauth/authorize")

    @MainActor final class Fake {
        var arguments: [[String]] = []
        var inputMatches = false
        var replies: [SignInReply] = []

        func run(_ args: [String], _ input: String?) -> Task<SignInReply, Never> {
            arguments.append(args)
            inputMatches = input == "first#second"
            let answer = replies.isEmpty ? SignInReply(ok: false, code: "cancelled") : replies.removeFirst()
            return Task { answer }
        }
    }

    @Test func codeWaitsOutTheSignInWithOrWithoutAnID() {
        let id = "11111111-1111-1111-1111-111111111111"
        #expect(signInWait(["code", "--json"]) == .seconds(970))
        #expect(signInWait(["code", "--id", id, "--json"]) == .seconds(970))
        // A cancel waits up to two minutes for a code already taken to finish its save.
        #expect(signInWait(["code", "--cancel", "--json"]) == .seconds(150))
        #expect(signInWait(["code", "--cancel", "--id", id, "--json"]) == .seconds(150))
        #expect(signInWait(["reauth", "claude", "studio", "--json"]) == .seconds(30))
    }

    @Test func savedUncheckedKeepsItsExplanation() async {
        let fake = Fake()
        let message = "The new sign-in is saved and Claude Code may already be using it, but Burn could not check it."
        fake.replies = [link, .init(ok: false, code: "saved_unchecked", message: message)]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        flow.submit("first#second")
        await flow.result?.value
        #expect(flow.phase == .failed)
        #expect(flow.message == message)
    }

    @Test(arguments: ["failed", "workspace_taken", "account_folder", "config_unreadable", "no_such_account"])
    func aRefusalKeepsItsExplanation(code: String) async {
        let fake = Fake()
        fake.replies = [.init(ok: false, code: code, message: "Why.")]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        #expect(flow.phase == .failed && flow.message == "Why.")
    }

    @Test func codeAndCancelNameThisWindowsSignIn() async {
        // A is cancelled elsewhere and an agent starts B: A's paste must not reach B.
        let fake = Fake()
        let a = "11111111-1111-1111-1111-111111111111"
        fake.replies = [.init(ok: true, code: "waiting_for_code", url: "https://claude.ai/oauth/authorize", id: a),
                        .init(ok: false, code: "not_waiting")]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        flow.submit("first#second")
        await flow.result?.value
        #expect(fake.arguments.last == ["code", "--id", a, "--json"])
        #expect(flow.phase == .expired, "refused by id, never sent to another sign-in")
    }

    @Test func oneAccountAtATime() async {
        let fake = Fake()
        fake.replies = [link, .init(ok: true, code: "signed_in", account: claude),
                        .init(ok: true, code: "waiting_for_code", url: "https://auth.openai.com/codex/device", userCode: "ABCD-1234"),
                        .init(ok: true, code: "signed_in", account: codex)]
        let flow = SignInSession(accounts: [claude, codex], run: fake.run)
        await flow.start()
        #expect(flow.phase == .link)
        #expect(fake.arguments == [["reauth", "claude", "studio", "--json"]])
        flow.submit("half")
        #expect(flow.phase == .partial)
        #expect(fake.arguments.count == 1)
        flow.submit("first#second")
        #expect(fake.inputMatches)
        flow.submit("duplicate#ignored")
        await flow.result?.value
        #expect(flow.phase == .done)
        #expect(flow.next == codex)
        #expect(flow.url == nil)
        await flow.advance()
        await flow.result?.value
        #expect(flow.phase == .done)
        #expect(flow.next == nil)
        #expect(!fake.inputMatches)
        await flow.close()
        #expect(Array(fake.arguments.dropFirst()) == [
            ["code", "--json"],
            ["reauth", "codex", "build", "--json"], ["code", "--json"]
        ])
    }

    @Test func cancelOnlyOurOwnSignIn() async {
        let fake = Fake(), id = "11111111-1111-1111-1111-111111111111"
        fake.replies = [.init(ok: true, code: "waiting_for_code", url: "https://claude.ai/oauth/authorize", id: id)]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        await flow.close()
        await flow.close()
        #expect(fake.arguments.last == ["code", "--cancel", "--id", id, "--json"])
        #expect(fake.arguments.count == 2)
        #expect(flow.url == nil)
    }

    @Test func codexInTheBrowserWaitsAndPicksUpTheResult() async {
        let fake = Fake()
        let browser = SignInReply(ok: true, code: "waiting_for_browser", signInEndsAt: "2099-01-01T00:00:00Z")
        fake.replies = [browser, .init(ok: true, code: "signed_in", account: codex)]
        let flow = SignInSession(accounts: [codex], run: fake.run)
        await flow.start()
        await flow.result?.value
        #expect(flow.phase == .done)
        #expect(fake.arguments == [["reauth", "codex", "build", "--json"], ["code", "--json"]])
    }

    @Test func startFailuresSayWhatHappened() async {
        for (reply, phase) in [
            (SignInReply.unsupported, SignInPhase.unsupported), (.offline, .offline),
            (.init(ok: false, code: "busy"), .busy), (.init(ok: false, code: "sign_in_ended"), .expired)
        ] {
            let fake = Fake()
            fake.replies = [reply]
            let flow = SignInSession(accounts: [claude], run: fake.run)
            await flow.start()
            #expect(flow.phase == phase)
            await flow.close()
            #expect(fake.arguments == [["reauth", "claude", "studio", "--json"]])
        }
    }

    @Test func wrongCodeOrDifferentIdentityNeverAdvances() async {
        for (reply, phase) in [
            (SignInReply(ok: false, code: "wrong_code"), SignInPhase.wrongCode),
            (.init(ok: false, code: "wrong_account"), .wrongAccount),
            (.init(ok: false, code: "not_waiting"), .expired)
        ] {
            let fake = Fake()
            fake.replies = [link, reply]
            let flow = SignInSession(accounts: [claude, codex], run: fake.run)
            await flow.start()
            flow.submit("first#second")
            await flow.result?.value
            #expect(flow.phase == phase)
            await flow.advance()
            #expect(flow.current == claude)
        }
    }

    @Test func onlyLastLineIsTheAnswer() {
        let data = Data("progress\n{\"ok\":false,\"code\":\"partial\"}\n".utf8)
        #expect(SignInReply.read(data, exit: 1).code == "partial")
        #expect(SignInReply.read(Data(), exit: 3).code == "offline")
    }

    @Test func rejectsUnsafeLinkAndExpiredCode() async {
        let fake = Fake()
        fake.replies = [.init(ok: true, code: "waiting_for_code", url: "file:///example")]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        #expect(flow.phase == .failed)
        #expect(flow.url == nil)
        #expect(fake.arguments.last == ["code", "--cancel", "--json"])
        var expired = link
        expired.signInEndsAt = "2000-01-01T01:02:03Z"
        fake.replies = [expired]
        await flow.start()
        flow.submit("first#second")
        #expect(flow.phase == .expired)
        #expect(flow.url == nil)
        await flow.close()
        #expect(fake.arguments.count == 4)
        #expect(fake.arguments.last == ["code", "--cancel", "--json"])
    }

    @Test func cancelStopsBrowserApproval() async {
        let fake = Fake()
        let reply = Data(#"{"ok":true,"code":"waiting_for_browser","message":"Finish in the browser."}"#.utf8)
        fake.replies = [.read(reply, exit: 0)]
        let wait = Task<SignInReply, Never> {
            try? await Task.sleep(for: .seconds(30))
            return .init(ok: false, code: "cancelled")
        }
        let flow = SignInSession(accounts: [codex]) { args, input in
            if args == ["code", "--json"] { return wait }
            return fake.run(args, input)
        }
        await flow.start()
        #expect(flow.phase == .browser)
        #expect(flow.url == nil)
        #expect(flow.userCode == nil)
        await flow.close()
        await flow.result?.value
        #expect(wait.isCancelled)
        #expect(fake.arguments.last == ["code", "--cancel", "--json"])
    }

    @Test func failedAnswerShowsItsMessageUntilRetry() async {
        let fake = Fake()
        let reply = Data(#"{"ok":false,"code":"failed","message":"The request could not be written."}"#.utf8)
        fake.replies = [link, .read(reply, exit: 1), link]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        await flow.start()
        flow.submit("first#second")
        await flow.result?.value
        #expect(flow.phase == .failed)
        #expect(flow.message == "The request could not be written.")
        await flow.start()
        #expect(flow.phase == .link)
        #expect(flow.message == nil)
        await flow.close()
    }

    @Test func onlyAnUnresponsiveServiceShowsOffline() async {
        for (code, exit, expected) in [
            ("not_running", 3, SignInPhase.offline), ("no_answer_yet", 4, .offline),
            ("update_needed", 3, .failed), ("future_error", 1, .failed),
            ("future_result", 0, .failed), ("future_setup", 2, .failed)
        ] {
            let fake = Fake()
            let reply = Data("""
            {"ok":\(exit == 0),"code":"\(code)","message":"Unknown detail."}
            """.utf8)
            fake.replies = [.read(reply, exit: Int32(exit))]
            let flow = SignInSession(accounts: [claude], run: fake.run)
            await flow.start()
            #expect(flow.phase == expected)
            #expect(flow.message == nil)
        }
    }

    @Test func expiryStopsTheCodexWaitAndClearsTheDeviceCode() async {
        let fake = Fake()
        fake.replies = [.init(ok: true, code: "waiting_for_code",
                              url: "https://auth.openai.com/codex/device", userCode: "ABCD-1234")]
        let wait = Task<SignInReply, Never> {
            try? await Task.sleep(for: .seconds(30))
            return .init(ok: false, code: "cancelled")
        }
        let flow = SignInSession(accounts: [codex]) { args, input in
            if args == ["code", "--json"] { return wait }
            return fake.run(args, input)
        }
        await flow.start()
        #expect(flow.userCode != nil)
        await flow.expire()
        await flow.result?.value
        #expect(wait.isCancelled)
        #expect(flow.phase == .expired)
        #expect(flow.url == nil)
        #expect(flow.userCode == nil)
        await flow.close()
        #expect(fake.arguments.filter { $0.contains("--cancel") }.count == 1)
    }

    /// The code was taken just before the time limit: the cancel answers how that sign-in ended.
    @Test func aSignInSavedAtItsTimeLimitIsNotCalledExpired() async {
        for (reply, phase, message) in [
            (SignInReply(ok: true, code: "signed_in", account: claude), SignInPhase.done, nil as String?),
            (.init(ok: false, code: "saved_unchecked", message: "Saved."), .failed, "Saved."),
            (.init(ok: false, code: "wrong_account"), .wrongAccount, nil),
            (.init(ok: true, code: "cancelled"), .expired, nil),
            // It may have been saved: never called expired, which says it wasn't.
            (.init(ok: false, code: "unknown", message: "Burn could not tell."), .failed, "Burn could not tell."),
            (.init(ok: false, code: "no_answer_yet"), .offline, nil), (.offline, .offline, nil), (.failed, .failed, nil),
        ] {
            let fake = Fake()
            fake.replies = [link, reply]
            let flow = SignInSession(accounts: [claude], run: fake.run)
            await flow.start()
            await flow.expire()
            #expect(flow.phase == phase && flow.message == message, "\(reply.code)")
        }
    }

    /// The next window signs in once this one has closed, so a close waits for the cancel its time limit began.
    @Test func closeWaitsForTheCancelOfAnExpiry() async {
        let fake = Fake(), (held, release) = AsyncStream<Void>.makeStream()
        fake.replies = [link]
        var answered = false
        let flow = SignInSession(accounts: [claude]) { args, input in
            guard args.contains("--cancel") else { return fake.run(args, input) }
            return Task { @MainActor in
                for await _ in held {}
                answered = true
                return .init(ok: true, code: "cancelled")
            }
        }
        await flow.start()
        let expiry = Task { await flow.expire() }
        while flow.phase != .starting { await Task.yield() }
        let closed = Task { await flow.close(); return answered }
        for _ in 0..<20 { await Task.yield() }
        release.finish()
        #expect(await closed.value)
        await expiry.value
    }

    /// A click naming another account closes this window for that one's.
    @Test func aWindowIsForTheAccountItShows() async {
        let fake = Fake()
        fake.replies = [link, .init(ok: true, code: "signed_in", account: .init(provider: .claude, id: "studio", email: "renamed@example.com"))]
        let flow = SignInSession(accounts: [claude, codex], run: fake.run)
        await flow.start()
        flow.submit("first#second")
        await flow.result?.value
        #expect(flow.phase == .done && flow.isFor(claude), "the ID says whose it is: an email can change")
        #expect(flow.current.email == "renamed@example.com")
        #expect(!flow.isFor(codex))
        await flow.advance()
        #expect(flow.isFor(codex) && !flow.isFor(claude))
    }

    @Test func closeDuringLaunchCancelsOnlyAfterLinkArrives() async {
        let fake = Fake()
        fake.replies = [link]
        let flow = SignInSession(accounts: [claude], run: fake.run)
        let launch = Task { await flow.start() }
        while fake.arguments.isEmpty { await Task.yield() }
        await flow.close()
        await launch.value
        #expect(flow.url == nil)
        #expect(fake.arguments.last == ["code", "--cancel", "--json"])
    }

    @Test func onlyExactProviderSites() throws {
        let links: [(AccountProvider, String)] = [
            (.claude, "https://claude.ai/oauth/authorize?client_id=example&response_type=code&scope=user%3Aprofile"),
            (.claude, "https://claude.com/cai/oauth/authorize?client_id=example&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback"),
            (.claude, "https://platform.claude.com/oauth/authorize?client_id=example&response_type=code"),
            (.claude, "https://console.anthropic.com/oauth/authorize?client_id=example&response_type=code"),
            (.codex, "https://auth.openai.com/codex/device"),
            (.codex, "https://chatgpt.com/codex/device"),
        ]
        for (provider, url) in links {
            #expect(provider.signInURL(url)?.absoluteString == url)
            let other: AccountProvider = provider == .claude ? .codex : .claude
            #expect(other.signInURL(url) == nil)
            let host = try #require(URL(string: url)?.host)
            for invalid in [
                "http://" + host + "/", "https://" + host + ".example.com/",
                "https://other." + host + "/", "https://user@" + host + "/",
                "https://" + host + "@example.com/", "https://" + host + ":443/",
                "https://" + host + ":8080/", "https://" + host + ":/",
                "https://" + host + "./", "https://example.com/" + host
            ] {
                #expect(provider.signInURL(invalid) == nil)
            }
        }
    }
}
