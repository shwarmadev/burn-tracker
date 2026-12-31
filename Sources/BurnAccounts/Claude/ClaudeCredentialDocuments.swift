import Foundation

public enum ClaudeCredentialDocuments {
    /// True when `saved` is a newer sign-in than `outgoing`: it ends more than 60 s later
    /// (`refreshTokenExpiresAt`, milliseconds; a renewal never moves it). An older Claude Code
    /// writes no such date. When either login lacks it, or both are the same sign-in, the one given out
    /// last counts as newer (`expiresAt`, moved on by every sign-in and renewal), so a live login renewed
    /// since still replaces its own old copy. Claude Code always writes `expiresAt`, so an `outgoing` with
    /// neither date is no fresh sign-in, and any dated copy is newer. False when `saved` has no
    /// date to compare, or does not parse.
    static func isNewerSignIn(_ saved: Data?, than outgoing: Data) -> Bool {
        guard let saved else { return false }
        let dates = ["refreshTokenExpiresAt", "expiresAt"]
        for key in dates {
            if let savedEnd = end(key, of: saved), let outgoingEnd = end(key, of: outgoing) {
                if savedEnd - outgoingEnd > 60_000 { return true }
                if outgoingEnd - savedEnd > 60_000 { return false }
            }
        }
        return dates.allSatisfy { end($0, of: outgoing) == nil } && dates.contains { end($0, of: saved) != nil }
    }

    /// When a saved sign-in ends, which a renewal never moves. Nil when it says no date, or does not parse.
    public static func signInEnd(of login: Data) -> Date? {
        end("refreshTokenExpiresAt", of: login).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1_000) : nil }
    }

    /// A saved login's `key` date in milliseconds, nil when it has none or does not parse.
    static func end(_ key: String, of login: Data) -> Double? {
        (((try? object(login))?["claude_ai_oauth"] as? [String: Any])?[key] as? NSNumber)?.doubleValue
    }

    /// The plan a live or saved login names. Two logins with one name have the same limits.
    static func plan(of login: Data) -> String? {
        let document = try? object(login)
        let oauth = (document?["claude_ai_oauth"] ?? document?["claudeAiOauth"]) as? [String: Any]
        return oauth?["rateLimitTier"] as? String
    }

    static func profileOAuth(in data: Data) throws -> ClaudeOAuthCredential {
        try oauth(in: object(data), key: "claude_ai_oauth")
    }

    static func replacingProfileOAuth(
        in data: Data,
        with credential: ClaudeOAuthCredential
    ) throws -> Data {
        var document = try object(data)
        guard var oauth = document["claude_ai_oauth"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        oauth["accessToken"] = credential.accessToken
        oauth["refreshToken"] = credential.refreshToken
        if let expiration = credential.expiresAtMilliseconds { oauth["expiresAt"] = expiration }
        document["claude_ai_oauth"] = oauth
        return try jsonData(document)
    }

    static func activeAccountUUID(in state: Data) throws -> String {
        guard let accountUUID = try? liveAccountUUID(in: state) else { throw ClaudeSwitchError.invalidCredential }
        return accountUUID
    }

    static func sharedOAuth(in data: Data) throws -> ClaudeOAuthCredential {
        try oauth(in: object(data), key: "claudeAiOauth")
    }

    static func profileFromActive(
        shared: Data,
        state: Data,
        profiles: [ClaudeProfile]
    ) throws -> (accountUUID: String, data: Data) {
        let sharedDocument = try object(shared)
        let stateDocument = try object(state)
        guard
            let oauth = sharedDocument["claudeAiOauth"] as? [String: Any],
            let account = stateDocument["oauthAccount"] as? [String: Any],
            let accountUUID = account["accountUuid"] as? String,
            let profile = profiles.first(where: {
                $0.accountUUID.caseInsensitiveCompare(accountUUID) == .orderedSame
            })
        else {
            throw ClaudeSwitchError.activeAccountNotEnrolled
        }
        _ = try self.oauth(in: sharedDocument, key: "claudeAiOauth")
        let document: [String: Any] = [
            "schema_version": 1,
            "account_uuid": profile.accountUUID,
            "email": profile.email,
            "claude_ai_oauth": oauth,
            "oauth_account": account,
        ]
        return (profile.accountUUID, try jsonData(document))
    }

    /// The live login for a capture into a vault copy, read under the switch lock the caller
    /// holds: `.claude.json`, then the Keychain, then `.claude.json` again. A sign-in that lands
    /// between the reads would otherwise put its tokens under the old account's name. Both
    /// must name the same enrolled account, or it throws `liveIdentityUnverified`.
    static func liveCapture(
        shared: any ClaudeSharedCredentialStoring,
        state: any ClaudeStateStoring,
        profiles: [ClaudeProfile]
    ) async throws -> (accountUUID: String, data: Data) {
        let before = try await verifiedRead(state)
        let live = try await shared.read()
        let after = try await verifiedRead(state)
        // A Keychain payload that is not JSON refuses before `.claude.json` is parsed.
        _ = try object(live)
        let first = try enrolledAccountUUID(in: before, profiles: profiles)
        let second = try enrolledAccountUUID(in: after, profiles: profiles)
        guard let first, let second, first.caseInsensitiveCompare(second) == .orderedSame else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        return try profileFromActive(shared: live, state: after, profiles: profiles)
    }

    /// The live-login rule shared by the standby refresh and the switch: `copy` may be the live
    /// login unless the Keychain payload `live` holds a token and none of `copy`'s. Each token
    /// is compared on its own, so a partial Keychain document still protects its copy, and one
    /// holding no token at all says nothing about whose login is live.
    static func mayBeLiveLogin(_ copy: ClaudeOAuthCredential, live: Data) -> Bool {
        liveTokens(in: live).isEmpty || sharesToken(copy, live: live)
    }

    /// Whether the Keychain payload `live` holds one of `copy`'s tokens.
    static func sharesToken(_ copy: ClaudeOAuthCredential, live: Data) -> Bool {
        !liveTokens(in: live).isDisjoint(with: [copy.accessToken, copy.refreshToken])
    }

    /// The non-empty tokens in a Keychain payload's `claudeAiOauth`; empty when it has none or
    /// does not parse.
    static func liveTokens(in shared: Data) -> Set<String> { tokens(in: shared, key: "claudeAiOauth") }

    /// The same of a saved login.
    static func savedTokens(in login: Data) -> Set<String> { tokens(in: login, key: "claude_ai_oauth") }

    private static func tokens(in data: Data, key: String) -> Set<String> {
        guard let oauth = (try? object(data))?[key] as? [String: Any] else { return [] }
        return Set(["accessToken", "refreshToken"].compactMap { oauth[$0] as? String }.filter { !$0.isEmpty })
    }

    /// The switch's ownership check: `.claude.json`, read again after the Keychain, must still
    /// name `accountUUID`, or it throws `liveIdentityUnverified` and nothing is saved.
    static func requireStillLive(_ accountUUID: String, state: any ClaudeStateStoring) async throws {
        guard
            let named = try liveAccountUUID(in: try await verifiedRead(state)),
            named.caseInsensitiveCompare(accountUUID) == .orderedSame
        else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
    }

    /// An unreadable `.claude.json` (missing included) proves nothing either way.
    private static func verifiedRead(_ state: any ClaudeStateStoring) async throws -> Data {
        do {
            return try await state.read()
        } catch {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
    }

    /// The account a `.claude.json` names, or nil when it names none. A file that does not
    /// parse throws `liveIdentityUnverified`: a broken read is not "nothing to capture". An
    /// `oauthAccount` that is absent or has no `accountUuid` names no one.
    static func liveAccountUUID(in state: Data) throws -> String? {
        guard let document = try? object(state) else {
            throw ClaudeSwitchError.liveIdentityUnverified
        }
        guard
            let account = document["oauthAccount"] as? [String: Any],
            let uuid = account["accountUuid"] as? String,
            !uuid.isEmpty
        else {
            return nil
        }
        return uuid
    }

    /// The organisation a saved login names, which a credit is sent to. Nil when it names none.
    static func organizationUUID(in login: Data) -> UUID? {
        let account = (try? object(login))?["oauth_account"] as? [String: Any]
        return (account?["organizationUuid"] as? String).flatMap(UUID.init(uuidString:))
    }

    private static func enrolledAccountUUID(in state: Data, profiles: [ClaudeProfile]) throws -> String? {
        guard let uuid = try liveAccountUUID(in: state) else { return nil }
        return profiles.first { $0.accountUUID.caseInsensitiveCompare(uuid) == .orderedSame }?.accountUUID
    }

    static func replacingSharedOAuth(in shared: Data, with profile: Data) throws -> Data {
        var sharedDocument = try object(shared)
        let profileDocument = try object(profile)
        guard let oauth = profileDocument["claude_ai_oauth"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        sharedDocument["claudeAiOauth"] = oauth
        return try jsonData(sharedDocument)
    }

    static func replacingActiveAccount(in state: Data, with profile: Data) throws -> Data {
        var stateDocument = try object(state)
        let profileDocument = try object(profile)
        guard let account = profileDocument["oauth_account"] as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        stateDocument["oauthAccount"] = account
        return try jsonData(stateDocument)
    }

    private static func oauth(
        in document: [String: Any],
        key: String
    ) throws -> ClaudeOAuthCredential {
        guard
            let value = document[key] as? [String: Any],
            let accessToken = value["accessToken"] as? String,
            !accessToken.isEmpty,
            let refreshToken = value["refreshToken"] as? String,
            !refreshToken.isEmpty
        else {
            throw ClaudeSwitchError.invalidCredential
        }
        return ClaudeOAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMilliseconds: (value["expiresAt"] as? NSNumber)?.int64Value
        )
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeSwitchError.invalidCredential
        }
        return document
    }

    private static func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
