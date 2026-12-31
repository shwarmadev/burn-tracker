import Foundation
import Testing
@testable import BurnAccounts

@Suite("Provider reauthentication")
struct ProviderAuthenticatorTests {
    static let profile = ClaudeProfile(
        accountUUID: "aaaaaaaa-0000-4000-8000-000000000001",
        email: "pilot@example.com"
    )

    static func claudeAuthenticator(
        signInDirectory: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    ) -> ProviderAuthenticator {
        ProviderAuthenticator(
            codexBinary: nil,
            codexAPI: nil,
            codexVault: CodexCredentialVault(directory: signInDirectory.appending(path: "vault")),
            codexHome: FileManager.default.temporaryDirectory,
            claudeBinary: URL(filePath: "/test/claude"),
            signInDirectory: signInDirectory
        )
    }

    @Test("Claude sign-in runs in a fresh 0700 scratch config folder, reads the login back and removes the folder",
          arguments: [ScratchClaudeLogin.Mode.file, .keychain])
    func claudeSignInIsIsolated(mode: ScratchClaudeLogin.Mode) async throws {
        let keychain = ScratchKeychain()
        let runner = ScratchClaudeLogin(profile: Self.profile, mode: mode, keychain: keychain)
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }

        let signIn = try await Self.claudeAuthenticator(signInDirectory: parent).signInClaude(email: Self.profile.email, runner: runner, keychain: keychain)

        #expect(signIn.profile == Self.profile)
        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["auth", "login", "--claudeai", "--email", Self.profile.email])
        let folder = try #require(call.environment["CLAUDE_CONFIG_DIR"])
        #expect(call.environment.keys.sorted() == ["CLAUDE_CONFIG_DIR"], "no BROWSER: the link goes to the person")
        #expect(await runner.permissions == 0o700)
        #expect(URL(filePath: folder).deletingLastPathComponent().path == parent.path, "in Burn's own scratch folder")
        let parentPermissions = try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber
        #expect(parentPermissions?.intValue == 0o700)
        #expect(!FileManager.default.fileExists(atPath: folder), "scratch folder gone")
        let service = ClaudeSignIn.keychainService(configDirectory: folder)
        #expect(await keychain.deleted == [service], "only the scratch item is deleted")
        #expect(await keychain.items.isEmpty, "scratch Keychain item gone")
    }

    @Test("a scratch Keychain item that can't be deleted never costs the finished sign-in, and its emptied folder stays as a reminder")
    func failedCleanUpKeepsTheSignIn() async throws {
        let keychain = ScratchKeychain(deleteFails: true)
        let runner = ScratchClaudeLogin(profile: Self.profile, mode: .file, keychain: keychain)

        let signIn = try await Self.claudeAuthenticator().signInClaude(email: Self.profile.email, runner: runner, keychain: keychain)

        #expect(signIn.profile == Self.profile)
        #expect(await keychain.deleted.count == 1)
        let folder = try #require(await runner.calls.first?.environment["CLAUDE_CONFIG_DIR"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty, "the login files are gone")
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// A crash skips the normal clean-up. The service start finds the folder and its item.
    @Test("a scratch sign-in left behind is discarded at start; kept while its item can't be deleted, then removed on the next try")
    func leftoverScratchIsDiscardedAtStart() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try ClaudeSignInScratch.make(in: parent)
        try Data("{}".utf8).write(to: URL(filePath: folder).appending(path: ".claude.json"))
        let service = ClaudeSignIn.keychainService(configDirectory: folder)
        let failing = ScratchKeychain(deleteFails: true)
        await failing.store(Data("login".utf8), service: service)

        await ClaudeSignInScratch.discardLeftovers(in: parent, keychain: failing)
        #expect(await failing.deleted == [service])
        #expect(FileManager.default.fileExists(atPath: folder), "kept as the reminder")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)

        let keychain = ScratchKeychain()
        await keychain.store(Data("login".utf8), service: service)
        await ClaudeSignInScratch.discardLeftovers(in: parent, keychain: keychain)
        #expect(await keychain.deleted == [service], "the same item name both times")
        #expect(await keychain.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    @Test("leftovers are discarded at the same time, so a Keychain that hangs delays the start once")
    func leftoversAreDiscardedTogether() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        for _ in 0..<3 { _ = try ClaudeSignInScratch.make(in: parent) }
        let keychain = SlowKeychain()

        await ClaudeSignInScratch.discardLeftovers(in: parent, keychain: keychain)
        #expect(await keychain.most > 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test("with no scratch folder at all, start-up discards nothing")
    func noLeftoverScratch() async {
        let keychain = ScratchKeychain()
        await ClaudeSignInScratch.discardLeftovers(
            in: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            keychain: keychain
        )
        #expect(await keychain.deleted.isEmpty)
    }

    @Test("the scratch Keychain item is named as the CLI names it: the base name plus 8 hex of the path's SHA-256")
    func scratchKeychainServiceName() {
        // printf %s /tmp/x | shasum -a 256 | cut -c1-8
        #expect(ClaudeSignIn.keychainService(configDirectory: "/tmp/x") == "Claude Code-credentials-2e56aa36")
    }

    @Test("a sign-in that fails, times out or is cancelled still removes the scratch folder and Keychain item",
          arguments: [ProviderAuthenticatorError.loginFailed, .timedOut, .partialCode])
    func failedClaudeSignInCleansUp(error: ProviderAuthenticatorError) async throws {
        let keychain = ScratchKeychain()
        let runner = ScratchClaudeLogin(profile: Self.profile, mode: .keychain, keychain: keychain, failure: error)

        await #expect(throws: error) {
            _ = try await Self.claudeAuthenticator().signInClaude(email: nil, runner: runner, keychain: keychain)
        }

        let folder = try #require(await runner.calls.first?.environment["CLAUDE_CONFIG_DIR"])
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(await keychain.items.isEmpty)
    }

    @Test("a sign-in that leaves no login or no account fails with nothing changed, and cleans up",
          arguments: [ScratchClaudeLogin.Mode.none, .noAccount])
    func claudeSignInWithoutLoginFails(mode: ScratchClaudeLogin.Mode) async throws {
        let keychain = ScratchKeychain()
        let runner = ScratchClaudeLogin(profile: Self.profile, mode: mode, keychain: keychain)

        await #expect(throws: ProviderAuthenticatorError.credentialUnavailable) {
            _ = try await Self.claudeAuthenticator().signInClaude(email: nil, runner: runner, keychain: keychain)
        }
        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["auth", "login", "--claudeai"])
        #expect(!FileManager.default.fileExists(atPath: try #require(call.environment["CLAUDE_CONFIG_DIR"])))
        #expect(await keychain.items.isEmpty)
    }

    @Test("Codex enrolment signs in to a scratch home, saves the vault copy, and returns the identity")
    func enrolsCodexAccount() async throws {
        let liveCredential = Data(#"{"tokens":{"access_token":"live-token"}}"#.utf8)
        let home = try CodexReauthHome(live: liveCredential, active: nil)
        defer { home.remove() }
        let runner = CodexLoginRunner()

        let profile = try await home.authenticator().enrollCodex(runner: runner)

        #expect(profile == CodexProfile(accountID: "new-id", email: "new@example.com", plan: "plus"))
        let call = try #require(await runner.calls.first)
        #expect(call.arguments == ["login", "-c", #"cli_auth_credentials_store="file""#])
        let scratch = try #require(call.environment["CODEX_HOME"])
        // The next start empties this folder, so a kill leaves no login behind.
        #expect(URL(filePath: scratch).deletingLastPathComponent().standardizedFileURL.path
            == home.root.appending(path: "sign-in").standardizedFileURL.path)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
        #expect(try home.live() == liveCredential)
    }

    @Test("with a keychain-configured Codex home, codex login and the scratch read are forced to the file login and the config is copied verbatim")
    func codexLoginForcesFileLogin() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }
        let liveConfig = Data("cli_auth_credentials_store = \"keyring\"\r\nmodel = \"o3\"\r\n".utf8)
        try liveConfig.write(to: home.codexHome.appending(path: "config.toml"))
        let runner = CodexLoginRunner()
        // EnrolmentCodexAPI answers only through `forcingFileLogin()`.
        let authenticator = home.authenticator()

        _ = try await authenticator.enrollCodex(runner: runner)
        _ = try await authenticator.reauthenticateCodex(Self.codexProfile, runner: runner, configurationStore: home.store)

        let calls = await runner.calls
        #expect(calls.count == 2)
        for call in calls {
            #expect(call.arguments == ["login", "-c", #"cli_auth_credentials_store="file""#])
            #expect(call.config == liveConfig)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.root.appending(path: "sign-in").path).isEmpty,
                "no login stays behind in a sign-in folder")
    }

    @Test("a Codex add saves only its own login: a slot never holds other accounts, even one saved during the sign-in")
    func codexAddKeepsOtherSessionsSavedDuringTheSignIn() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }
        // The slot before the sign-in has no other accounts; a switch during it saves C there.
        try await home.vault.save(accountID: "new-id", credential: orderLogin("new-id", iat: 1))
        let duringSwitch = codexDocument(orderLogin("new-id", iat: 1), others: [orderLogin("c-id", iat: 1)])

        _ = try await home.authenticator().enrollCodex(runner: SlotChangingRunner(vault: home.vault, accountID: "new-id", saves: duringSwitch))

        let saved = try #require(try await home.vault.load(accountID: "new-id"))
        #expect(CodexIdentity.sameLogin(saved, CodexLoginRunner.newLogin), "the new sign-in's login fields")
        #expect(CodexIdentity.sessionLogins(saved).isEmpty, "C stays in the live file, never in a slot")
    }

    @Test("Codex enrolment saves nothing when the check after the browser refuses")
    func codexEnrolmentRefusedBeforeSave() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }
        struct Refused: Error {}
        await #expect(throws: Refused.self) {
            try await home.authenticator().enrollCodex(runner: CodexLoginRunner(), beforeSave: { throw Refused() })
        }
        #expect(!FileManager.default.fileExists(atPath: home.root.appending(path: "vault").path))
    }

    @Test("Codex enrolment saves nothing when the identity cannot be read")
    func codexEnrolmentFailsSafely() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }

        await #expect(throws: CodexAppServerError.unsupportedAccount) {
            try await home.authenticator(api: FailingEnrolmentCodexAPI()).enrollCodex(runner: CodexLoginRunner())
        }
        #expect(!FileManager.default.fileExists(atPath: home.root.appending(path: "vault").path))
    }

    @Test("an active Codex reauth refused after the browser leaves the saved and live logins unchanged")
    func codexReauthRefusedBeforeSave() async throws {
        let old = orderLogin("new-id", iat: nil)
        let home = try CodexReauthHome(live: old, active: "new-id")
        defer { home.remove() }
        try await home.vault.save(accountID: "new-id", credential: old)
        let changes = RecordingCredentialChanges()
        struct Refused: Error {}
        await #expect(throws: Refused.self) {
            _ = try await home.authenticator(changes).reauthenticateCodex(
                Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store, beforeSave: { throw Refused() })
        }
        #expect(try home.live() == old)
        #expect(try await home.vault.load(accountID: "new-id") == old)
        #expect(await changes.operations.isEmpty)
    }

    @Test("Codex reauthentication of the live account saves the login, replaces the live file and records the change")
    func activeCodexReauthenticationRefreshesSessions() async throws {
        let home = try CodexReauthHome(live: orderLogin("new-id", iat: nil), active: "new-id")
        defer { home.remove() }
        // The live login is Burn's own copy, so the reauth may replace it.
        try await home.vault.save(accountID: "new-id", credential: home.live())
        let changes = RecordingCredentialChanges()

        let changed = try await home.authenticator(changes).reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(changed)
        #expect(try home.live() == CodexLoginRunner.newLogin)
        #expect(await changes.operations == ["prepare", "commit"])
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    @Test("failed live write cancels the pending session refresh")
    func activeCodexWriteFailureCancelsRefresh() async throws {
        let home = try CodexReauthHome(live: orderLogin("new-id", iat: nil), active: "new-id")
        defer { home.remove() }
        try await home.vault.save(accountID: "new-id", credential: home.live())
        // The live folder refuses new files, so the atomic write fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.codexHome.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.codexHome.path) }
        let changes = RecordingCredentialChanges()

        await #expect(throws: (any Error).self) {
            _ = try await home.authenticator(changes).reauthenticateCodex(
                Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)
        }

        #expect(await changes.operations == ["prepare", "cancel"])
    }

    @Test("a live file that can't be read any more right before the write is left alone: no error, and the change is cancelled")
    func unreadableAtTheWrite() async throws {
        let home = try CodexReauthHome(live: orderLogin("new-id", iat: nil), active: "new-id")
        defer { home.remove() }
        let path = home.codexHome.appending(path: "auth.json")
        let changes = RecordingCredentialChanges(onPrepare: {
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        })

        let changed = try await home.authenticator(changes).reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(!changed)
        #expect(await changes.operations == ["prepare", "cancel"])
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    /// The account's card said active when the sign-in started, but a switch finished while the
    /// person signed in. The new login must not replace the other account's live login.
    @Test("a switch during a Codex sign-in keeps the other account live and renews only the saved copy")
    func switchDuringSignInKeepsTheOtherAccountLive() async throws {
        let other = orderLogin("other-id", iat: nil)
        let home = try CodexReauthHome(live: orderLogin("new-id", iat: nil), active: "new-id")
        defer { home.remove() }
        let switched: @Sendable () throws -> Void = {
            try other.write(to: home.codexHome.appending(path: "auth.json"))
            try home.setActive("other-id")
        }
        let changes = RecordingCredentialChanges()

        let changed = try await home.authenticator(changes).reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(during: switched), configurationStore: home.store)

        #expect(!changed)
        #expect(try home.live() == other)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
        // The other account's live login is saved under it, in case Burn had no copy.
        #expect(try await home.vault.load(accountID: "other-id") == other)
        #expect(await changes.operations.isEmpty)
    }

    /// A crash between a switch's live write and its configuration save leaves the configuration
    /// naming this account while another account's login is live: the live file decides.
    @Test("a live file naming another account is never replaced, even while the configuration names this one")
    func liveFileNamingAnotherAccountWins() async throws {
        let other = orderLogin("other-id", iat: nil)
        let home = try CodexReauthHome(live: other, active: "new-id")
        defer { home.remove() }

        let changed = try await home.authenticator().reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(!changed)
        #expect(try home.live() == other)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    @Test("with no live file the new login goes live only while this account is still the active one",
          arguments: [("new-id", true), ("other-id", false), (nil, false)] as [(String?, Bool)])
    func missingLiveFileFollowsTheActiveAccount(active: String?, goesLive: Bool) async throws {
        let home = try CodexReauthHome(live: nil, active: active)
        defer { home.remove() }

        let changed = try await home.authenticator().reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(changed == goesLive)
        #expect((try? home.live()) == (goesLive ? CodexLoginRunner.newLogin : nil))
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    @Test("a live file whose account can't be read, or that holds an API key, is never replaced",
          arguments: [Data("not json".utf8), Data(#"{"tokens":{"access_token":"no-claims"}}"#.utf8),
                      Data(#"{"OPENAI_API_KEY":"key","tokens":null}"#.utf8)])
    func unreadableLiveFileIsKept(live: Data) async throws {
        let home = try CodexReauthHome(live: live, active: "new-id")
        defer { home.remove() }
        let changes = RecordingCredentialChanges()

        let changed = try await home.authenticator(changes).reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(!changed)
        #expect(try home.live() == live)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
        #expect(await changes.operations.isEmpty)
    }

    @Test("with a keychain-configured Codex home the new login never goes live: the active account is refused, a standby renews quietly",
          arguments: [("new-id", true), ("other-id", false)])
    func keychainLiveHomeNeverGoesLive(active: String, refused: Bool) async throws {
        let live = orderLogin("new-id", iat: nil)
        let home = try CodexReauthHome(live: live, active: active)
        defer { home.remove() }
        try Data(#"cli_auth_credentials_store = "keyring""#.utf8).write(to: home.codexHome.appending(path: "config.toml"))
        let changes = RecordingCredentialChanges()

        if refused {
            await #expect(throws: ProviderAuthenticatorError.liveLoginNotInFile) {
                _ = try await home.authenticator(changes).reauthenticateCodex(
                    Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)
            }
        } else {
            let changed = try await home.authenticator(changes).reauthenticateCodex(
                Self.codexProfile, runner: CodexLoginRunner(), configurationStore: home.store)
            #expect(!changed)
        }

        #expect(try home.live() == live)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
        #expect(await changes.operations.isEmpty)
    }

    @Test("a Codex reauth that signs in to another person in the same workspace saves nothing")
    func codexReauthChecksTheEmailAskedFor() async throws {
        let old = orderLogin("new-id", iat: nil)
        let home = try CodexReauthHome(live: old, active: "new-id")
        defer { home.remove() }
        try await home.vault.save(accountID: "new-id", credential: old)
        let teammate = CodexProfile(accountID: "new-id", email: "Teammate@example.com", plan: "plus")

        await #expect(throws: ProviderAuthenticatorError.identityMismatch) {
            _ = try await home.authenticator().reauthenticateCodex(teammate, runner: CodexLoginRunner(), configurationStore: home.store)
        }
        #expect(try home.live() == old)
        #expect(try await home.vault.load(accountID: "new-id") == old)
    }

    @Test("a teammate who signs in live to the same workspace during a reauth stays live, and is never saved as this account")
    func teammateSignedInDuringTheReauthStaysLive() async throws {
        let teammate = codexLogin(account: "new-id", email: "teammate@example.com")
        let home = try CodexReauthHome(live: codexLogin(account: "new-id", email: "new@example.com"), active: "new-id")
        defer { home.remove() }
        let signsIn: @Sendable () throws -> Void = { try teammate.write(to: home.codexHome.appending(path: "auth.json")) }

        let changed = try await home.authenticator().reauthenticateCodex(
            Self.codexProfile, runner: CodexLoginRunner(during: signsIn), configurationStore: home.store)

        #expect(!changed)
        #expect(try home.live() == teammate)
        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    @Test("adding a second person of a workspace Burn already holds is refused, and changes nothing")
    func secondPersonOfAWorkspaceIsRefused() async throws {
        let home = try CodexReauthHome(live: nil, active: nil, email: "teammate@example.com")
        defer { home.remove() }
        let teammate = codexLogin(account: "new-id", email: "teammate@example.com")
        try await home.vault.save(accountID: "new-id", credential: teammate)
        let before = try home.store.data()

        await #expect(throws: ProviderAuthenticatorError.workspaceTaken(by: "teammate@example.com")) {
            _ = try await home.authenticator().enrollCodex(runner: CodexLoginRunner(), configurationStore: home.store)
        }

        #expect(try await home.vault.load(accountID: "new-id") == teammate)
        #expect(try home.store.data() == before)
    }

    @Test("an entry with no email is whoever its saved login names, and nobody when that names no one either",
          arguments: [("New@example.com", true), ("teammate@example.com", false), (nil, false)] as [(String?, Bool)])
    func entryWithNoEmailGoesByItsSavedLogin(saved: String?, renews: Bool) async throws {
        let home = try CodexReauthHome(live: nil, active: nil, email: "")
        defer { home.remove() }
        let old = codexLogin(account: "new-id", email: saved)
        try await home.vault.save(accountID: "new-id", credential: old)
        let entry = try #require(try home.store.load().codexProfiles.first)
        func reauthenticate() async throws {
            _ = try await home.authenticator().reauthenticateCodex(entry, runner: CodexLoginRunner(), configurationStore: home.store)
        }

        if renews { try await reauthenticate() } else {
            await #expect(throws: ProviderAuthenticatorError.identityMismatch) { try await reauthenticate() }
        }

        #expect(try await home.vault.load(accountID: "new-id") == (renews ? CodexLoginRunner.newLogin : old))
    }

    @Test("a Codex reauth accepts the email it asked for in any letter case")
    func codexReauthEmailIgnoresCase() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }
        let shouted = CodexProfile(accountID: "new-id", email: "NEW@example.com", plan: "plus")

        _ = try await home.authenticator().reauthenticateCodex(shouted, runner: CodexLoginRunner(), configurationStore: home.store)

        #expect(try await home.vault.load(accountID: "new-id") == CodexLoginRunner.newLogin)
    }

    @Test("a linked config.toml or hooks.json is never followed into a scratch home, nor its target's mode changed")
    func codexSeedSkipsLinks() async throws {
        let home = try CodexReauthHome(live: nil, active: nil)
        defer { home.remove() }
        let elsewhere = home.root.appending(path: "elsewhere.toml")
        try Data("model = \"o3\"\n".utf8).write(to: elsewhere)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: elsewhere.path)
        for name in ["config.toml", "hooks.json"] {
            try FileManager.default.createSymbolicLink(at: home.codexHome.appending(path: name), withDestinationURL: elsewhere)
        }
        let runner = CodexLoginRunner()

        _ = try await home.authenticator().enrollCodex(runner: runner)

        let call = try #require(await runner.calls.first)
        #expect(call.config == nil)
        #expect(call.hooks == nil)
        let mode = try FileManager.default.attributesOfItem(atPath: elsewhere.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o644)
    }

    @Test("a sign-in child gets only the environment it needs: keys and tokens stay behind")
    func signInEnvironmentIsFiltered() {
        let inherited = [
            "CODEX_API_KEY": "sk-invented", "HOME": "/Users/example", "LANG": "en_AU.UTF-8", "LC_ALL": "en_AU.UTF-8", "HTTPS_PROXY": "http://proxy.example.com",
            "OPENAI_API_KEY": "sk-invented", "ANTHROPIC_API_KEY": "sk-invented", "CLAUDE_CODE_OAUTH_TOKEN": "invented",
            "CODEX_HOME": "/Users/example/.codex", "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib", "PATH": "/usr/bin:/bin",
        ]

        let environment = ChildEnvironment.make(for: URL(filePath: "/usr/bin/true"), inherited: inherited,
                                                setting: ["CODEX_HOME": "/tmp/scratch"])

        #expect(environment["HOME"] == "/Users/example")
        #expect(environment["LC_ALL"] == "en_AU.UTF-8")
        #expect(environment["HTTPS_PROXY"] == "http://proxy.example.com")
        #expect(environment["CODEX_HOME"] == "/tmp/scratch")
        #expect(environment["PATH"] != nil)
        for key in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "DYLD_INSERT_LIBRARIES", "CODEX_API_KEY"] {
            #expect(environment[key] == nil)
        }
    }

    @Test("Codex settings and keys never reach a Claude child")
    func claudeChildGetsNoCodexSettings() {
        let inherited = ["CODEX_API_KEY": "sk-invented", "CODEX_CA_CERTIFICATE": "/tmp/ca.pem", "LANG": "en_AU.UTF-8"]

        let environment = ChildEnvironment.make(for: URL(filePath: "/usr/bin/true"), inherited: inherited,
                                                setting: ["BROWSER": "/usr/bin/true"])

        #expect(environment["CODEX_API_KEY"] == nil && environment["CODEX_CA_CERTIFICATE"] == nil)
        #expect(environment["LANG"] == "en_AU.UTF-8")
    }

    static let codexProfile = CodexProfile(accountID: "new-id", email: "new@example.com", plan: "plus")
}

/// A temp Codex home, vault and configuration for reauthentication tests.
private final class CodexReauthHome: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var codexHome: URL { root.appending(path: "codex", directoryHint: .isDirectory) }
    var vault: CodexCredentialVault { CodexCredentialVault(directory: root.appending(path: "vault")) }
    var store: ConfigurationStore { ConfigurationStore(path: root.appending(path: "config.json")) }

    /// `new-id`'s in the configuration.
    let email: String

    init(live: Data?, active: String?, email: String = "new@example.com") throws {
        self.email = email
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        if let live { try live.write(to: codexHome.appending(path: "auth.json")) }
        try setActive(active)
    }

    func setActive(_ active: String?) throws {
        let activeField = active.map { #""active_account_id":"\#($0)","# } ?? ""
        try Data(#"""
        {"codex":{\#(activeField)"profiles":[{"account_id":"new-id","email":"\#(email)","plan":"plus"},{"account_id":"other-id","email":"other@example.com","plan":"plus"}]}}
        """#.utf8).write(to: root.appending(path: "config.json"))
    }

    func live() throws -> Data { try Data(contentsOf: codexHome.appending(path: "auth.json")) }

    func authenticator(_ changes: RecordingCredentialChanges? = nil, api: any CodexAccountAPI = EnrolmentCodexAPI()) -> ProviderAuthenticator {
        ProviderAuthenticator(codexBinary: URL(filePath: "/test/codex"), codexAPI: api,
                              codexVault: vault, codexHome: codexHome, credentialChanges: changes,
                              signInDirectory: root.appending(path: "sign-in"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// A fake Codex login whose token claims name `account`, and `email` when given, in both tokens.
private func codexLogin(account: String, email: String? = nil) -> Data {
    let person = email.map { #","email":"\#($0)""# } ?? ""
    let token = fakeToken(#"{"chatgpt_account_id":"\#(account)"\#(person)}"#)
    return Data(#"{"tokens":{"id_token":"\#(token)","access_token":"\#(token)","refresh_token":"refresh-\#(account)","account_id":"\#(account)"}}"#.utf8)
}

/// Stands in for `claude auth login` with `CLAUDE_CONFIG_DIR`: writes the scratch `.claude.json`
/// and the login to `.credentials.json` or to the scratch Keychain item, as the CLI would.
actor ScratchClaudeLogin: LoginCommandRunning {
    enum Mode: Sendable { case file, keychain, none, noAccount }
    struct Call: Sendable {
        let arguments: [String]
        let environment: [String: String]
    }

    private let profile: ClaudeProfile
    private let mode: Mode
    private let failure: ProviderAuthenticatorError?
    private(set) var calls: [Call] = []
    private(set) var permissions: Int?
    private let keychain: ScratchKeychain

    init(profile: ClaudeProfile, mode: Mode, keychain: ScratchKeychain, failure: ProviderAuthenticatorError? = nil) {
        self.profile = profile
        self.mode = mode
        self.keychain = keychain
        self.failure = failure
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        calls.append(Call(arguments: arguments, environment: environment))
        let folder = try #require(environment["CLAUDE_CONFIG_DIR"])
        permissions = (try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? NSNumber)?.intValue
        let login = Data(#"{"claudeAiOauth":{"accessToken":"scratch-access","refreshToken":"scratch-refresh","expiresAt":1900000000000}}"#.utf8)
        let account = mode == .noAccount
            ? #"{"oauthAccount":{}}"#
            : #"{"oauthAccount":{"accountUuid":"\#(profile.accountUUID)","emailAddress":"\#(profile.email)"}}"#
        try Data(account.utf8).write(to: URL(filePath: folder).appending(path: ".claude.json"))
        switch mode {
        case .file, .noAccount:
            try login.write(to: URL(filePath: folder).appending(path: ".credentials.json"))
        case .keychain:
            await keychain.store(login, service: ClaudeSignIn.keychainService(configDirectory: folder))
        case .none:
            break
        }
        if let failure { throw failure }
    }
}

/// The repo's Keychain stand-in for a scratch sign-in: never the real Keychain.
actor ScratchKeychain: ClaudeScratchKeychain {
    private(set) var items: [String: Data] = [:]
    private(set) var deleted: [String] = []
    private let deleteFails: Bool

    init(deleteFails: Bool = false) { self.deleteFails = deleteFails }

    func store(_ data: Data, service: String) { items[service] = data }
    func read(service: String) -> Data? { items[service] }
    func delete(service: String) throws {
        deleted.append(service)
        if deleteFails { throw ProviderAuthenticatorError.credentialUnavailable }
        items[service] = nil
    }
}

/// Simulates `codex login` by writing a fresh credential into the requested `CODEX_HOME`.
private actor CodexLoginRunner: LoginCommandRunning {
    struct Call: Sendable {
        let arguments: [String]
        let environment: [String: String]
        /// The scratch home's `config.toml` and `hooks.json` when `codex login` ran.
        let config: Data?
        let hooks: Data?
    }

    /// A fresh sign-in, strictly new-id's (access token claim and account_id); "new-token" marks it.
    static let newLogin: Data = {
        let token = fakeToken(#"{"chatgpt_account_id":"new-id"}"#, signature: "new-token")
        return Data(#"{"tokens":{"access_token":"\#(token)","account_id":"new-id"}}"#.utf8)
    }()

    private(set) var calls: [Call] = []
    /// Runs while the person would be signing in, say a switch.
    private let during: (@Sendable () throws -> Void)?

    init(during: (@Sendable () throws -> Void)? = nil) {
        self.during = during
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) throws {
        let home = URL(filePath: environment["CODEX_HOME"] ?? "/nonexistent")
        calls.append(Call(arguments: arguments, environment: environment,
                          config: try? Data(contentsOf: home.appending(path: "config.toml")),
                          hooks: try? Data(contentsOf: home.appending(path: "hooks.json"))))
        try during?()
        try Self.newLogin.write(to: home.appending(path: "auth.json"))
    }
}

/// `codex login` during which a switch saves `saves` into the slot, then the new login is written.
private struct SlotChangingRunner: LoginCommandRunning {
    let vault: CodexCredentialVault
    let accountID: String
    let saves: Data

    func run(executable: URL, arguments: [String], environment: [String: String]) async throws {
        try await vault.save(accountID: accountID, credential: saves)
        try CodexLoginRunner.newLogin.write(to: URL(filePath: environment["CODEX_HOME"] ?? "/nonexistent").appending(path: "auth.json"))
    }
}

private struct EnrolmentCodexAPI: CodexAccountAPI {
    /// Burn reads a scratch home only through `forcingFileLogin()`; anything else fails.
    var forced = false

    func forcingFileLogin() -> any CodexAccountAPI { EnrolmentCodexAPI(forced: true) }

    func read(home: URL) async throws -> CodexReadResult {
        guard forced else { throw CodexAppServerError.requestFailed }
        let credential = try Data(contentsOf: home.appending(path: "auth.json"))
        guard String(decoding: credential, as: UTF8.self).contains("new-token") else {
            throw CodexAppServerError.unsupportedAccount
        }
        return CodexReadResult(
            identity: .init(accountID: "new-id", email: "new@example.com", plan: "plus"),
            usage: .init(
                shortWindow: nil,
                weekly: .init(utilization: 10, resetsAt: nil),
                availableResetCredits: 0
            )
        )
    }
}

private struct FailingEnrolmentCodexAPI: CodexAccountAPI {
    func read(home: URL) async throws -> CodexReadResult {
        throw CodexAppServerError.unsupportedAccount
    }
}

/// Counts how many deletes run at the same time; each takes a while.
private actor SlowKeychain: ClaudeScratchKeychain {
    private var running = 0
    private(set) var most = 0

    func read(service: String) async throws -> Data? { nil }

    func delete(service: String) async throws {
        running += 1
        most = max(most, running)
        try await Task.sleep(for: .milliseconds(500))
        running -= 1
    }
}
