// Sign-in for agents and the app window: `add|reauth --json` returns at the link, `code` hands
// over the code and waits for the answer. A fake service claims from a scratch queue and
// answers through the real channel; nothing runs a real CLI or touches Burn's folders.
import Darwin
import Foundation
import Testing
@testable import BurnAccounts
@testable import BurnControl

@Suite("Agent sign-in")
@MainActor
struct ControlAgentSignInTests {
    nonisolated static let url = URL(string: "https://claude.ai/oauth/authorize?state=invented")!
    nonisolated static let code = "invented-code#invented-state"

    static func queue() throws -> ControlQueue {
        let queue = ControlQueue(directory: FileManager.default.temporaryDirectory.appending(path: "agent-signin-\(UUID().uuidString)"))
        try queue.prepare()
        return queue
    }

    /// The service's side: claims the one request and publishes its link.
    static func serve(_ queue: ControlQueue, userCode: String? = nil, link: URL = url) -> Task<(ControlRequest, ControlSignInChannel), any Error> {
        Task.detached {
            for _ in 0..<200 {
                if let request = queue.claim().first {
                    let channel = ControlSignInChannel(files: try #require(ControlSignInFiles(directory: queue.signIn, id: request.id)))
                    try channel.publish(link, endsAt: Date().addingTimeInterval(15 * 60), userCode: userCode)
                    return (request, channel)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ControlSignInError.unavailable
        }
    }

    /// A Claude sign-in whose link is out and whose code is still to come.
    static func waiting(_ request: ControlRequest = ControlRequest(action: .addClaude)) async throws -> (ControlQueue, ControlRequest, ControlSignInChannel) {
        let queue = try Self.queue(), service = serve(queue)
        _ = await ControlAgentSignIn.start(request, queue: queue)
        let (claimed, channel) = try await service.value
        return (queue, claimed, channel)
    }

    /// The service's side of a cancel: `answer`s once the note is there.
    static func onCancel(_ channel: ControlSignInChannel, _ answer: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        Task.detached {
            defer { channel.finish() }
            for _ in 0..<200 {
                do { try channel.checkCancelled() } catch { return try await answer() }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("the cancel note never came")
        }
    }

    static func everything(in queue: ControlQueue) -> String {
        let manager = FileManager.default
        let files = (manager.enumerator(atPath: queue.directory.path)?.allObjects as? [String]) ?? []
        return files.compactMap { name in
            var status = stat()
            let path = queue.directory.appending(path: name).path
            // Never open the FIFO: it would block.
            guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
            return try? String(contentsOfFile: path, encoding: .utf8)
        }.joined(separator: "\n")
    }

    @Test("add --json returns at the link while the service keeps waiting")
    func jsonAddReturnsLinkWithoutATerminal() async throws {
        let queue = try Self.queue()
        let service = Self.serve(queue)
        let answer = await ControlAgentSignIn.start(ControlRequest(action: .addClaude), queue: queue)
        let (request, channel) = try await service.value
        defer { channel.finish() }

        #expect(answer.ok && answer.code == "waiting_for_code" && answer.exitCode == 0)
        #expect(answer.data["url"] == .string(Self.url.absoluteString))
        // The end time the service published, as it published it.
        let published = try #require(ControlSignInFiles(directory: queue.signIn, id: request.id).flatMap(ControlSignInRelay.details))
        #expect(answer.data["signInEndsAt"] == .string(ISO8601DateFormatter().string(from: published.endsAt)))
        #expect(answer.data["userCode"] == nil)
        #expect(answer.text.contains(Self.url.absoluteString))
        #expect(answer.data["id"] == .string(request.id))
        #expect(answer.text.contains("burn code --id \(request.id)"))
        #expect(answer.text.contains("burn code --cancel --id \(request.id)"))
        #expect(try channel.checkCancelled() == (), "returning does not cancel the sign-in")
        #expect(try channel.pollCode() == nil, "still waiting for the code")
        #expect(ControlSignInFiles.open(in: queue.signIn).map(\.id) == [request.id])
    }

    @Test("a Codex sign-in goes through the bridge too and carries the short code")
    func codexCarriesUserCode() async throws {
        let queue = try Self.queue()
        let service = Self.serve(queue, userCode: "ABCD-1234", link: URL(string: "https://auth.openai.com/codex/device")!)
        let answer = await ControlAgentSignIn.start(ControlRequest(action: .addCodex), queue: queue)
        let (_, channel) = try await service.value
        defer { channel.finish() }
        #expect(answer.code == "waiting_for_code")
        #expect(answer.data["userCode"] == .string("ABCD-1234"))
        #expect(answer.message.contains("ABCD-1234"))
        // Plain text has the link, the code and the next command too.
        #expect(answer.text.contains("https://auth.openai.com/codex/device"))
        #expect(answer.text.contains("Code: ABCD-1234") && answer.text.contains("burn code"))
        #expect(!FileManager.default.fileExists(atPath: channel.files.code.path))
    }

    @Test("code sends through the FIFO and answers signed_in with the account, never the code")
    func codeCommandSendsThroughTheFifo() async throws {
        let (queue, request, channel) = try await Self.waiting()
        defer { channel.finish() }
        // The service reads the code, then answers.
        let finisher = Task.detached {
            for _ in 0..<200 {
                if let code = try channel.pollCode() {
                    try queue.answer(ControlAgentSignIn.response(request, ControlOutcome(
                        ok: true, message: "Added a@example.com as a standby account.",
                        signedIn: .signedIn("claude", email: "a@example.com", id: "uuid-a", active: false, alreadySaved: false)
                    )))
                    channel.finish()
                    return code
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ControlSignInError.unavailable
        }

        let answer = await ControlAgentSignIn.code(queue, input: { "  \(Self.code)\n" })

        #expect(try await finisher.value == Self.code)
        #expect(answer.ok && answer.code == "signed_in")
        #expect(answer.data["account"] == .signedIn("claude", email: "a@example.com", id: "uuid-a", active: false, alreadySaved: false))
        #expect(!answer.json.contains(Self.code) && !answer.text.contains(Self.code))
        #expect(!Self.everything(in: queue).contains(Self.code), "the code is in no file")
        #expect(ControlSignInFiles.open(in: queue.signIn).isEmpty, "the agent note is cleared")
        #expect(await ControlAgentSignIn.code(queue, input: { "" }).code == "not_waiting")
    }

    @Test("half a code answers partial, writes nothing, and the sign-in keeps waiting")
    func halfACodeAnswersPartialAndKeepsWaiting() async throws {
        let (queue, _, channel) = try await Self.waiting()
        defer { channel.finish() }

        let answer = await ControlAgentSignIn.code(queue, input: { "invented-code" })

        #expect(!answer.ok && answer.code == "partial" && answer.exitCode == 1)
        #expect(answer.message == ControlAgentSignIn.partialMessage)
        #expect(answer.fix != nil)
        #expect(try channel.pollCode() == nil, "nothing reached the FIFO")
        #expect(!Self.everything(in: queue).contains("invented-code"))
        #expect(ControlSignInFiles.open(in: queue.signIn).count == 1, "still waiting")
    }

    @Test("code --cancel ends the wait at once")
    func cancelEndsTheWait() async throws {
        let (queue, request, channel) = try await Self.waiting(ControlRequest(action: .reauthClaude, account: "a@example.com"))
        defer { channel.finish() }
        let finisher = Self.onCancel(channel) {
            try queue.answer(ControlAgentSignIn.response(request, ControlOutcome(ok: false, message: "Cancelled.", signInFailure: "cancelled")))
        }
        let answer = await ControlAgentSignIn.cancel(queue)
        try await finisher.value
        #expect(answer.ok && answer.code == "cancelled")
        #expect(ControlSignInFiles.open(in: queue.signIn).isEmpty)
    }

    @Test("a cancel after the code was taken waits for the save and answers signed_in, not cancelled")
    func cancelAfterApprovalReturnsTheSave() async throws {
        let (queue, request, channel) = try await Self.waiting()
        defer { channel.finish() }
        // The code was taken, so the service ignores the cancel note and finishes its save.
        let saver = Self.onCancel(channel) {
            try await Task.sleep(for: .milliseconds(300))
            try queue.answer(ControlAgentSignIn.response(request, ControlOutcome(
                ok: true, message: "Signed in.",
                signedIn: .signedIn("claude", email: "a@example.com", id: "uuid-a", active: false, alreadySaved: false)
            )))
        }
        let answer = await ControlAgentSignIn.cancel(queue)
        try await saver.value
        #expect(answer.ok && answer.code == "signed_in")
        #expect(answer.data["account"] == .signedIn("claude", email: "a@example.com", id: "uuid-a", active: false, alreadySaved: false))
    }

    @Test("a cancel with no answer in time does not claim nothing was saved")
    func cancelWithNoAnswerIsNotCancelled() async throws {
        let (queue, _, channel) = try await Self.waiting()
        defer { channel.finish() }
        var clock = Date()
        let answer = await ControlAgentSignIn.cancel(queue, now: {
            clock = clock.addingTimeInterval(60)
            return clock
        })
        #expect(!answer.ok && answer.code == "no_answer_yet" && answer.exitCode == 4)
    }

    @Test("a link off the provider's sign-in hosts is never returned, and the sign-in is cancelled",
          arguments: ["https://evil.example/oauth/authorize", "https://auth.openai.com/codex/device"])
    func foreignLinkIsRefused(link: String) async throws {
        let queue = try Self.queue()
        let service = Self.serve(queue, link: URL(string: link)!)
        let answer = await ControlAgentSignIn.start(ControlRequest(action: .addClaude), queue: queue)
        let (_, channel) = try await service.value
        defer { channel.finish() }
        #expect(!answer.ok && answer.code == "failed")
        #expect(!answer.json.contains(link) && !answer.text.contains(link))
        #expect(throws: ControlSignInError.cancelled) { try channel.checkCancelled() }
    }

    @Test("code and code --cancel at once: if code takes signed_in first, cancel still answers signed_in from the kept result")
    func cancelRacingCodeReadsTheKeptResult() async throws {
        let (queue, request, channel) = try await Self.waiting()
        defer { channel.finish() }
        let racer = Self.onCancel(channel) {
            // The service keeps the result, answers, and `code` takes the queue answer first.
            let response = ControlAgentSignIn.response(request, ControlOutcome(
                ok: true, message: "Signed in.",
                signedIn: .signedIn("claude", email: "a@example.com", id: "uuid-a", active: false, alreadySaved: false)
            ))
            ControlAgentSignIn.keepResult(response, in: queue.signIn)
            try queue.answer(response)
            #expect(queue.takeResponse(id: request.id)?.code == "signed_in")
        }
        let answer = await ControlAgentSignIn.cancel(queue)
        try await racer.value
        #expect(answer.ok && answer.code == "signed_in")
    }

    @Test("cancel with the answer taken and no kept record answers unknown with doctor, never cancelled")
    func cancelWithNoRecordIsUnknown() async throws {
        let (queue, request, channel) = try await Self.waiting()
        defer { channel.finish() }
        let racer = Self.onCancel(channel) {
            try queue.answer(ControlResponse(id: request.id, ok: true, message: "Signed in.", code: "signed_in"))
            _ = queue.takeResponse(id: request.id)
        }
        let answer = await ControlAgentSignIn.cancel(queue)
        try await racer.value
        #expect(!answer.ok && answer.code == "unknown")
        #expect(answer.fix?.contains("burn doctor") == true)
    }

    @Test("a kept result is 0600, readable by id, and gone after its time")
    func keptResultExpires() throws {
        let queue = try Self.queue()
        let id = UUID().uuidString
        let files = try #require(ControlSignInFiles(directory: queue.signIn, id: id))
        ControlAgentSignIn.keepResult(ControlResponse(id: id, ok: false, message: "Cancelled.", code: "cancelled"), in: queue.signIn)
        #expect(ControlAgentSignIn.keptResult(files)?.code == "cancelled")
        let path = queue.signIn.appending(path: "\(id).result").path
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) == 0o600)
        #expect(ControlAgentSignIn.keptResult(files, now: Date().addingTimeInterval(ControlAgentSignIn.resultKept + 5)) == nil)
    }

    @Test("--cancel with another sign-in's id cancels nothing and names the open one")
    func cancelRefusesAnotherId() async throws {
        let (queue, request, channel) = try await Self.waiting()
        defer { channel.finish() }
        let other = UUID().uuidString
        for answer in [await ControlAgentSignIn.cancel(queue, id: other), await ControlAgentSignIn.code(queue, id: other, input: { "" })] {
            #expect(!answer.ok && answer.code == "not_waiting")
            #expect(answer.message.contains(other) && answer.fix?.contains(request.id) == true)
        }
        #expect(throws: Never.self) { try channel.checkCancelled() }
    }

    @Test("with two sign-ins open and no id, code and --cancel name both and cancel nothing")
    func twoOpenNeedsAnId() async throws {
        let queue = try Self.queue()
        let first = try #require(ControlSignInFiles(directory: queue.signIn, id: UUID().uuidString))
        let second = try #require(ControlSignInFiles(directory: queue.signIn, id: UUID().uuidString))
        let channels = [ControlSignInChannel(files: first), ControlSignInChannel(files: second)]
        defer { channels.forEach { $0.finish() } }
        for channel in channels { try channel.publish(Self.url, endsAt: Date().addingTimeInterval(600), userCode: "ABCD-1234") }
        for answer in [await ControlAgentSignIn.cancel(queue), await ControlAgentSignIn.code(queue, input: { "" })] {
            #expect(!answer.ok && answer.code == "which_sign_in")
            #expect(answer.message.contains(first.id) && answer.message.contains(second.id))
        }
        for channel in channels { #expect(throws: Never.self) { try channel.checkCancelled() } }
        // Named, it acts on that one only.
        var clock = Date()
        _ = await ControlAgentSignIn.cancel(queue, id: first.id, now: {
            clock = clock.addingTimeInterval(60)
            return clock
        })
        #expect(throws: ControlSignInError.cancelled) { try channels[0].checkCancelled() }
        #expect(throws: Never.self) { try channels[1].checkCancelled() }
    }

    @Test("the sweep deletes expired results and keeps fresh ones")
    func sweepRemovesExpiredResults() throws {
        let queue = try Self.queue()
        let old = UUID().uuidString, fresh = UUID().uuidString
        let oldPath = queue.signIn.appending(path: "\(old).result").path
        ControlAgentSignIn.keepResult(ControlResponse(id: fresh, ok: true, message: "Signed in.", code: "signed_in"), in: queue.signIn)
        ControlAgentSignIn.keepResult(ControlResponse(id: old, ok: true, message: "Signed in.", code: "signed_in"), in: queue.signIn)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ControlAgentSignIn.resultKept - 60)], ofItemAtPath: oldPath)
        ControlAgentSignIn.removeExpiredResults(in: queue.signIn)
        #expect(!FileManager.default.fileExists(atPath: oldPath))
        #expect(FileManager.default.fileExists(atPath: queue.signIn.appending(path: "\(fresh).result").path))
    }

    @Test("with nothing waiting, code and code --cancel answer not_waiting with a fix")
    func notWaiting() async throws {
        let queue = try Self.queue()
        for answer in [await ControlAgentSignIn.code(queue, input: { Self.code }), await ControlAgentSignIn.cancel(queue)] {
            #expect(!answer.ok && answer.code == "not_waiting" && answer.exitCode == 1 && answer.fix != nil)
        }
    }

    @Test("a refused sign-in comes back at once with the service's answer")
    func refusedAtOnce() async throws {
        let queue = try Self.queue()
        let service = Task.detached {
            for _ in 0..<200 {
                if let request = queue.claim().first {
                    return try queue.answer(ControlResponse(id: request.id, ok: false, message: "A sign-in is waiting for its code.", code: "busy", fix: "Run `burn-control code --cancel` to end the waiting sign-in."))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let answer = await ControlAgentSignIn.start(ControlRequest(action: .addClaude), queue: queue)
        try await service.value
        #expect(answer.code == "busy" && answer.fix?.contains("code --cancel") == true)
        #expect(ControlSignInFiles.open(in: queue.signIn).isEmpty, "no agent note for a refused sign-in")
    }

    @Test("a sign-in returns at the link with --json or with no terminal, and nothing else does")
    func returnsAtLink() {
        let claude = ControlRequest(action: .addClaude, pasteCode: true)
        #expect(ControlAgentSignIn.returnsAtLink(claude, json: true, terminal: true))
        #expect(ControlAgentSignIn.returnsAtLink(claude, json: false, terminal: false))
        #expect(!ControlAgentSignIn.returnsAtLink(claude, json: false, terminal: true), "a terminal waits for the person")
        #expect(ControlAgentSignIn.returnsAtLink(ControlRequest(action: .reauthCodex, account: "x"), json: true, terminal: true))
        #expect(!ControlAgentSignIn.returnsAtLink(ControlRequest(action: .refresh), json: true, terminal: false))
    }

    @Test("failed sign-ins carry a fixed word")
    func failureWords() {
        #expect(ControlAgentSignIn.failureCode(ControlSignInError.cancelled) == "cancelled")
        #expect(ControlAgentSignIn.failureCode(ProviderAuthenticatorError.identityMismatch) == "wrong_account")
        #expect(ControlAgentSignIn.failureCode(ProviderAuthenticatorError.timedOut) == "sign_in_ended")
        #expect(ControlAgentSignIn.failureCode(ProviderAuthenticatorError.partialCode) == "wrong_code")
        #expect(ControlAgentSignIn.failureCode(ProviderAuthenticatorError.loginFailed) == nil)
        #expect(ControlAgentSignIn.failureCode(ClaudeSwitchError.signInNotLive) == "saved_unchecked")
        #expect(AccountMessages.failure(ClaudeSwitchError.signInNotLive).contains("is saved"))
        let wrong = ControlAgentSignIn.response(ControlRequest(action: .reauthClaude, account: "a"), ControlOutcome(ok: false, message: "No.", signInFailure: "wrong_account"))
        #expect(wrong.code == "wrong_account" && wrong.fix?.contains("private window") == true)
        let other = ControlAgentSignIn.response(ControlRequest(action: .refresh), ControlOutcome(ok: true, message: "Refreshed."))
        #expect(other.code == nil && other.data == nil, "other actions carry no code or data")
    }

    @Test("add <provider> <email> that ends on another account answers other_account with both, never signed_in")
    func addNamesTheAccountAsked() throws {
        let asked = try #require(ControlCommandLine.request(from: ["add", "codex", "a@example.com"]))
        #expect(asked.action == .addCodex && asked.account == "a@example.com")
        #expect(ControlCommandLine.request(from: ["add", "codex"])?.account == nil)
        #expect(ControlCommandLine.request(from: ["add", "codex", "not-an-email"]) == nil)

        let account = ControlJSON.signedIn("codex", email: "b@example.com", id: "acct-b", active: false, alreadySaved: false)
        let wrong = ControlAgentSignIn.response(asked, ControlOutcome(ok: true, message: "Added.", signedIn: account))
        #expect(!wrong.ok && wrong.code == "other_account")
        #expect(wrong.data?["account"] == account)
        #expect(wrong.data?["asked"] == .string("a@example.com"))
        #expect(wrong.message.contains("b@example.com") && wrong.fix?.contains("add codex a@example.com") == true)

        let same = ControlJSON.signedIn("codex", email: "A@Example.com", id: "acct-a", active: false, alreadySaved: false)
        let right = ControlAgentSignIn.response(asked, ControlOutcome(ok: true, message: "Added.", signedIn: same))
        #expect(right.ok && right.code == "signed_in" && right.data?["account"] == same, "case does not matter")
        let any = ControlAgentSignIn.response(ControlRequest(action: .addCodex), ControlOutcome(ok: true, message: "Added.", signedIn: account))
        #expect(any.code == "signed_in", "no email asked: whoever signed in is added")
        let reauth = ControlAgentSignIn.response(ControlRequest(action: .reauthCodex, account: "a@example.com"), ControlOutcome(ok: true, message: "Done.", signedIn: account))
        #expect(reauth.code == "signed_in", "reauth names its account by email or ID and checks identity itself")
    }

    @Test("asked for one account, another saved but unchecked: the answer names who was saved and says it is different")
    func savedUncheckedNamesTheAccount() {
        let asked = ControlRequest(action: .addClaude, account: "a@example.com")
        let saved = ControlJSON.signedIn("claude", email: "b@example.com", id: "acct-b", active: false, alreadySaved: false)
        let answer = ControlAgentSignIn.response(asked, ControlOutcome(ok: false, message: "No.", signedIn: saved, signInFailure: "saved_unchecked"))
        #expect(answer.code == "saved_unchecked" && answer.fix == "Run `burn doctor`.")
        #expect(answer.data?["account"] == saved && answer.data?["asked"] == .string("a@example.com"))
        #expect(answer.message.hasPrefix("This is a different account: signed in to b@example.com, not a@example.com."))
        let same = ControlAgentSignIn.response(ControlRequest(action: .addClaude), ControlOutcome(ok: false, message: "No.", signedIn: saved, signInFailure: "saved_unchecked"))
        #expect(same.data?["account"] == saved && same.data?["asked"] == nil)
        #expect(same.message == "No.")
    }

    @Test("an answer queued but not collected (say after a restart) is found by id, without reading stdin, and restart keeps kept results")
    func queuedAnswerFoundByID() async throws {
        let queue = try Self.queue()
        let id = UUID().uuidString
        let kept = UUID().uuidString
        ControlAgentSignIn.keepResult(ControlResponse(id: kept, ok: false, message: "Cancelled.", code: "cancelled"), in: queue.signIn)
        try queue.answer(ControlResponse(id: id, ok: false, message: "Interrupted.", code: "failed"))
        try Data("x".utf8).write(to: queue.signIn.appending(path: "agent"))
        queue.removeLeftovers(now: Date())
        #expect(!FileManager.default.fileExists(atPath: queue.signIn.appending(path: "agent").path), "leftovers still go")
        #expect(ControlAgentSignIn.keptResult(try #require(ControlSignInFiles(directory: queue.signIn, id: kept)))?.code == "cancelled")

        var read = false
        let answer = await ControlAgentSignIn.code(queue, id: id, input: { read = true; return Self.code })
        #expect(answer.code == "failed" && answer.message == "Interrupted.")
        #expect(!read, "a finished sign-in never reads stdin")
    }

    @Test("code for a waiting Codex sign-in never reads stdin")
    func codexNeverReadsStdin() async throws {
        let queue = try Self.queue()
        let service = Self.serve(queue, userCode: "ABCD-1234", link: URL(string: "https://auth.openai.com/codex/device")!)
        _ = await ControlAgentSignIn.start(ControlRequest(action: .addCodex), queue: queue)
        let (request, channel) = try await service.value
        defer { channel.finish() }
        Task.detached {
            try await Task.sleep(for: .milliseconds(300))
            try queue.answer(ControlResponse(id: request.id, ok: false, message: "Ended.", code: "sign_in_ended"))
        }
        var read = false
        let answer = await ControlAgentSignIn.code(queue, input: { read = true; return "" })
        #expect(answer.code == "sign_in_ended")
        #expect(!read)
    }

    @Test("the code goes only into a FIFO of this user's with mode 0600, checked on the open descriptor")
    func fifoMustBePrivate() throws {
        let files = try ControlSignInTests.files()
        defer { ControlSignInTests.remove(files) }
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try #require(mkfifo(files.code.path, 0o600) == 0)
        try #require(chmod(files.code.path, 0o644) == 0)
        let reader = Darwin.open(files.code.path, O_RDONLY | O_NONBLOCK)
        try #require(reader >= 0)
        defer { Darwin.close(reader) }
        #expect(throws: ControlSignInError.notWaiting) { try ControlSignInRelay.send(Self.code, to: files) }
        var buffer = [UInt8](repeating: 0, count: 64)
        #expect(Darwin.read(reader, &buffer, buffer.count) <= 0, "nothing written to a loose FIFO")
        try #require(chmod(files.code.path, 0o600) == 0)
        try ControlSignInRelay.send(Self.code, to: files)
    }

    @Test("alreadySaved is in signed_in, other_account and saved_unchecked, and the words match it; no fix says remove", arguments: [false, true])
    func alreadySavedWords(alreadySaved: Bool) {
        let asked = ControlRequest(action: .addCodex, account: "a@example.com")
        let account = ControlJSON.signedIn("codex", email: "b@example.com", id: "acct-b", active: false, alreadySaved: alreadySaved)
        let words = alreadySaved ? "b@example.com was already saved and is now refreshed" : "b@example.com was added"
        let other = ControlAgentSignIn.response(asked, ControlOutcome(ok: true, message: "Done.", signedIn: account))
        #expect(other.code == "other_account" && other.data?["account"] == account)
        #expect(other.message == "Signed in to b@example.com, not a@example.com. \(words); a@example.com was not added.")
        let unchecked = ControlAgentSignIn.response(asked, ControlOutcome(ok: false, message: "No.", signedIn: account, signInFailure: "saved_unchecked"))
        #expect(unchecked.data?["account"] == account)
        #expect(unchecked.message.contains(words + "."))
        let signedIn = ControlAgentSignIn.response(ControlRequest(action: .addCodex), ControlOutcome(ok: true, message: "Done.", signedIn: account))
        #expect(signedIn.code == "signed_in" && signedIn.data?["account"] == account)
        for answer in [other, unchecked, signedIn] {
            #expect(!(answer.fix ?? "").lowercased().contains("remove"), "never suggests removing a saved account")
        }
    }

    @Test("code parses --cancel and --id <uuid>, nothing else")
    func parsing() {
        let id = UUID().uuidString
        for good in [["code"], ["code", "--cancel"], ["code", "--json"], ["code", "--cancel", "--json"],
                     ["code", "--id", id], ["code", "--cancel", "--id", id], ["code", "--id", id, "--cancel", "--json"]] {
            guard case .command(.local, _) = ControlCommand.invocation(from: good) else {
                Issue.record("\(good)")
                continue
            }
        }
        for bad in [["code", "abc"], ["code", "--id"], ["code", "--id", "not-a-uuid"], ["code", "--id", id, "--id", id],
                    ["code", "--cancel", "--cancel"]] {
            guard case .badUsage = ControlCommand.invocation(from: bad) else {
                Issue.record("refused: \(bad)")
                continue
            }
        }
    }
}

@Suite("Early reauth")
struct EarlyReauthTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let day: TimeInterval = 24 * 60 * 60

    @Test("a working account may reauth in the last 7 days of its sign-in, not before")
    func earlyReauthOfAWorkingAccountIsAllowed() {
        // A healthy account: the card offers Switch (standby) or nothing (active).
        for offered in [AccountAction.switchAccount, nil] {
            #expect(!AccountRules.claudeReauthAllowed(offered: offered, signInEndsAt: Self.now + 8 * Self.day, now: Self.now), "8 days left")
            #expect(AccountRules.claudeReauthAllowed(offered: offered, signInEndsAt: Self.now + 7 * Self.day, now: Self.now), "7 days left")
            #expect(AccountRules.claudeReauthAllowed(offered: offered, signInEndsAt: Self.now - Self.day, now: Self.now), "already ended")
        }
    }

    @Test("a signed-out or rejected account may always reauth; unknown end and healthy is refused with the reason")
    func reauthWithoutEarlyStillRefused() {
        #expect(AccountRules.claudeReauthAllowed(offered: .reauthenticate, signInEndsAt: nil, now: Self.now), "rejected, no date")
        #expect(AccountRules.claudeReauthAllowed(offered: .reauthenticate, signInEndsAt: Self.now + 30 * Self.day, now: Self.now), "rejected, far end")
        #expect(!AccountRules.claudeReauthAllowed(offered: nil, signInEndsAt: nil, now: Self.now), "healthy, no date")
        let unknown = AccountRules.claudeReauthRefusal(offered: nil, isActive: true, usageOnly: false, signInEndsAt: nil)
        #expect(unknown.contains("sign-in still works") && unknown.contains("can't read when its sign-in ends"))
        let later = AccountRules.claudeReauthRefusal(offered: .switchAccount, isActive: false, usageOnly: false, signInEndsAt: Self.now + 20 * Self.day)
        #expect(later.contains("2027-02-04") && later.contains("7 days before"))
    }

    @Test("the end date is the saved login's refreshTokenExpiresAt")
    func signInEndIsRefreshTokenExpiry() {
        let login = Data(#"{"claude_ai_oauth":{"accessToken":"invented","refreshTokenExpiresAt":1800000000000,"expiresAt":1799990000000}}"#.utf8)
        #expect(ClaudeCredentialDocuments.signInEnd(of: login) == Self.now)
        #expect(ClaudeCredentialDocuments.signInEnd(of: Data(#"{"claude_ai_oauth":{"expiresAt":1799990000000}}"#.utf8)) == nil, "an older login without it")
        #expect(ClaudeCredentialDocuments.signInEnd(of: Data("not json".utf8)) == nil)
    }
}
