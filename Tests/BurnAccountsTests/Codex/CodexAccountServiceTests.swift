import Foundation
import os
import Testing
@testable import BurnAccounts

@Suite("Codex account service")
struct CodexAccountServiceTests {
    @Test("polls inactive credentials in isolation and leaves the live credential unchanged")
    func pollsWithoutMutatingLiveHome() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: StubCodexAPI())

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.fresh, .fresh])
        #expect(accounts[0].isActive)
        #expect(accounts[1].weekly?.utilization == 25)
        #expect(accounts[0].resetCreditExpiries == StubCodexAPI.activeExpiries)
        #expect(accounts[1].resetCreditExpiries == nil)
        #expect(accounts.allSatisfy { $0.issue == nil })
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        // Both logins are saved back to their files.
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
    }

    @Test("a fresh reading has the plan Codex names, not the one saved at sign-in")
    func freshPlanIsTheLiveOne() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let saved = try String(contentsOf: fixture.configPath, encoding: .utf8)
        try Data(saved.replacingOccurrences(of: #""plan":"pro""#, with: #""plan":"plus""#).utf8).write(to: fixture.configPath)
        let configuration = try ConfigurationStore(path: fixture.configPath).load()
        let service = fixture.service(vault: vault, api: StubCodexAPI())

        let accounts = await service.accounts(configuration: configuration, now: fixture.now)

        #expect(configuration.codexProfiles.map(\.plan) == ["plus", "plus"])
        #expect(accounts.map(\.plan) == ["pro", "pro"])
        #expect(accounts.map { LiveAccounts.reading($0, now: fixture.now).plan } == ["pro", "pro"])
    }

    @Test("a sign-in saved while a standby check runs is kept, not overwritten by the check's older login")
    func signInDuringStandbyCheckWins() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let fresh = orderLogin("target", iat: 9, tag: "fresh-sign-in")
        // The check loaded the old login; the sign-in saves before Codex finishes and rotates it.
        let api = RotatingCodexAPI(duringCheck: { try await vault.save(accountID: "target", credential: fresh) })
        let service = fixture.service(vault: vault, api: api)

        _ = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(try await vault.load(accountID: "target") == fresh)
    }

    @Test("a standby save takes the check's copy only over the login the check started from")
    func standbySaveNeedsTheStartingLogin() throws {
        let started = Data(#"{"tokens":{"access_token":"t1","refresh_token":"r1"}}"#.utf8)
        let reformatted = Data(#"{"tokens":{"refresh_token":"r1","access_token":"t1"}}"#.utf8)
        let renewed = Data(#"{"tokens":{"access_token":"t2","refresh_token":"r2"}}"#.utf8)
        #expect(CodexAccountService.standbySave(renewed, over: started, startedFrom: started) == renewed)
        #expect(CodexAccountService.standbySave(renewed, over: reformatted, startedFrom: started) == renewed, "same tokens")
        // Another login saved meanwhile: kept.
        #expect(CodexAccountService.standbySave(started, over: renewed, startedFrom: started) == nil)
    }

    @Test("keeps the login each poll rotated in its file")
    func keepsRotatedLogin() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: RotatingCodexAPI())

        let first = await service.accounts(configuration: fixture.configuration, now: fixture.now)
        let second = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(first.map(\.freshness) == [.fresh, .fresh])
        #expect(second.map(\.freshness) == [.fresh, .fresh])
        // Each poll rotated the standby login; the newest one is in its file.
        #expect(try await vault.load(accountID: "target") == RotatingCodexAPI.rotated(fixture.targetCredential, times: 2))
        // The active account is saved from the live login.
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
    }

    @Test("never saves a live login from another account under the active account")
    func activeIdentityMismatchKeepsStoredLogin() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "active", credential: fixture.activeCredential)
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        // The live home now holds the other account's login (changed outside Burn). Not the
        // saved bytes, which would read as an interrupted switch to it.
        try Data(#"{"tokens":{"access_token":"target-token-outside"}}"#.utf8)
            .write(to: fixture.baseHome.appending(path: "auth.json"))
        let service = fixture.service(vault: vault, api: StubCodexAPI())

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts[0].issue == .identityMismatch)
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(try await vault.load(accountID: "target") == fixture.targetCredential)
    }

    @Test("never saves the live login when the file changed to another account after Codex answered")
    func activeLoginSwappedAfterReadIsNotSaved() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "active", credential: fixture.activeCredential)
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let authPath = fixture.baseHome.appending(path: "auth.json")
        let other = resetLogin(account: "target", expiresIn: 3600, from: fixture.now)
        let service = fixture.service(vault: vault, api: SwappingCodexAPI(authPath: authPath, replacement: other))

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts[0].issue == .identityMismatch)
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
    }

    @Test(
        "reports safe per-account failures",
        arguments: [
            (CodexAppServerError.timedOut, CodexUsageIssue.timedOut),
            (.signedOut, .signedOut),
            (.unsupportedAccount, .unsupportedAccount),
        ]
    )
    func reportsSafeRefreshFailures(error: CodexAppServerError, issue: CodexUsageIssue) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let service = fixture.service(vault: vault, api: FailingCodexAPI(error: error))

        let accounts = await service.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.unavailable, .unavailable])
        #expect(accounts.map(\.issue) == [issue, issue])
    }

    @Test("keeps credit expiries in the usage cache for stale reads")
    func cachesResetCreditExpiries() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        _ = await fixture.service(vault: vault, api: StubCodexAPI()).accounts(configuration: fixture.configuration, now: fixture.now)
        let stale = fixture.service(vault: vault, api: FailingCodexAPI())

        let accounts = await stale.accounts(configuration: fixture.configuration, now: fixture.now)

        #expect(accounts.map(\.freshness) == [.stale, .stale])
        #expect(accounts[0].resetCreditExpiries == StubCodexAPI.activeExpiries)
        #expect(accounts[1].resetCreditExpiries == nil)
    }

    @Test("switches the shared credential and records the active account")
    func switchesCredential() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        try await service.switchCodex(
            to: fixture.configuration.codexProfiles[1],
            configuration: fixture.configuration
        )

        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.targetCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "target")
        #expect(try await vault.load(accountID: "active") == fixture.activeCredential)
        #expect(await credentialChanges.operations == ["prepare", "commit"])
    }

    @Test("deny switching landing during the target check stops an automatic switch before the live write")
    func beforeLiveWriteStopsTheSwitch() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)
        let asked = OSAllocatedUnfairLock(initialState: 0)

        await #expect(throws: CodexAccountServiceError.switchingDenied) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration, beforeLiveWrite: {
                asked.withLock { $0 += 1 }
                return false
            })
        }
        #expect(asked.withLock { $0 } == 1)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try ConfigurationStore(path: fixture.configPath).load().activeCodexAccountID == "active")
        #expect(await credentialChanges.operations == ["prepare", "cancel"])
        // A switch asked for by command passes no check and goes through.
        try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.targetCredential)
    }

    @Test("aborts before mutation when the live credential cannot be read")
    func preservesUnreadableCredentialPath() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let authPath = fixture.baseHome.appending(path: "auth.json")
        try FileManager.default.removeItem(at: authPath)
        try FileManager.default.createDirectory(at: authPath, withIntermediateDirectories: false)
        let vault = fixture.vault()
        try await vault.save(accountID: "target", credential: fixture.targetCredential)
        let credentialChanges = RecordingCredentialChanges()
        let service = fixture.service(vault: vault, api: StubCodexAPI(), credentialChanges: credentialChanges)

        await #expect(throws: (any Error).self) {
            try await service.switchCodex(to: fixture.configuration.codexProfiles[1], configuration: fixture.configuration)
        }
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: authPath.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(await credentialChanges.operations.isEmpty)
    }

    @Test("a credit is spent from an access-token-only copy of the vaulted login, whichever account is live", arguments: [0, 1])
    func consumesFromCopy(index: Int) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let profile = fixture.configuration.codexProfiles[index]
        let stored = resetLogin(account: profile.accountID, expiresIn: 601, from: fixture.now)
        let vault = fixture.vault()
        try await vault.save(accountID: profile.accountID, credential: stored)
        let api = RecordingCodexAPI(outcome: .nothingToReset)

        let outcome = try await fixture.service(vault: vault, api: api)
            .consumeCredit(profile: profile, requestID: "stable") { _, _ in "credit-1" }

        #expect(outcome == .nothingToReset)
        #expect(await api.requests == ["stable credit-1"])
        let homes = await api.consumeHomes
        #expect(homes.count == 1 && homes.first != fixture.baseHome)
        #expect(homes.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(try await api.credentialsSeen.map(json) == [json(withRefresh(stored, ""))])
        // The live login is untouched, and the copy the API rewrote is never saved back.
        #expect(try Data(contentsOf: fixture.baseHome.appending(path: "auth.json")) == fixture.activeCredential)
        #expect(try await vault.load(accountID: profile.accountID) == stored)
    }

    /// Already expired, at the 10 minute margin, or no `exp` claim.
    @Test("a credit is refused before anything is sent when the access token expires too soon or is unreadable",
          arguments: [-1, 600, nil] as [TimeInterval?])
    func refusesExpiredAccessToken(expiresIn: TimeInterval?) async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let login = resetLogin(account: "active", expiresIn: expiresIn, from: fixture.now)
        let vault = fixture.vault()
        try await vault.save(accountID: "active", credential: login)
        let api = RecordingCodexAPI(outcome: .reset)
        let service = fixture.service(vault: vault, api: api)

        await #expect(throws: CodexResetError.accessTokenExpiresSoon) {
            try await notSentReason {
                _ = try await service.consumeCredit(profile: fixture.configuration.codexProfiles[0], requestID: "stable") { _, _ in nil }
            }
        }
        #expect(await api.consumeHomes.isEmpty)
        #expect(try await vault.load(accountID: "active") == login)
    }

    @Test("a credit is refused before anything is sent when the account has no vaulted login")
    func refusesWithoutCredential() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let api = RecordingCodexAPI(outcome: .reset)
        let service = fixture.service(vault: fixture.vault(), api: api)

        await #expect(throws: CodexAccountServiceError.credentialUnavailable) {
            try await notSentReason {
                _ = try await service.consumeCredit(profile: fixture.configuration.codexProfiles[1], requestID: "stable") { _, _ in nil }
            }
        }
        #expect(await api.consumeHomes.isEmpty)
    }

    @Test("a failure inside the session is not marked as unsent, since the request may have landed")
    func failureInSessionMayHaveSent() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        try await vault.save(accountID: "active", credential: resetLogin(account: "active", expiresIn: 86_400, from: fixture.now))
        let service = fixture.service(vault: vault, api: FailingCodexAPI())

        await #expect(throws: CodexAppServerError.timedOut) {
            _ = try await service.consumeCredit(profile: fixture.configuration.codexProfiles[0], requestID: "stable") { _, _ in nil }
        }
    }

    @Test("a credit is refused when the login's access token or account_id names another account, or none; the ID token is ignored")
    func consumeChecksBothTokens() async throws {
        let fixture = try CodexServiceFixture()
        defer { fixture.remove() }
        let vault = fixture.vault()
        let api = RecordingCodexAPI(outcome: .reset)
        let service = fixture.service(vault: vault, api: api)
        let profile = fixture.configuration.codexProfiles[0]
        for (access, accountID) in [("target", "target"), ("target", "active"), ("active", "target"), (nil, "active"), ("active", nil)]
            as [(String?, String?)] {
            try plantCodexSlot(fixture.vaultDirectory, "active",
                               splitLogin(id: "active", access: access, accountID: accountID, from: fixture.now))
            await #expect(throws: CodexAppServerError.unsupportedAccount) {
                try await notSentReason {
                    _ = try await service.consumeCredit(profile: profile, requestID: "stable") { _, _ in nil }
                }
            }
        }
        #expect(await api.consumeHomes.isEmpty)
        // A workspace switch inside Codex leaves the ID token naming the old workspace: still this account.
        try await vault.save(accountID: "active", credential: splitLogin(id: "target", access: "active", from: fixture.now))
        #expect(try await service.consumeCredit(profile: profile, requestID: "stable") { _, _ in nil } == .reset)
        #expect(await api.consumeHomes.count == 1)
    }
}
