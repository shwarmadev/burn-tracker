import Foundation

/// What a Codex login says about whose it is.
public enum CodexIdentity {
    /// The account a login acts as: the access token's claim, which Codex sends with every request,
    /// else the ID token's (which keeps the old workspace after a switch inside Codex).
    public static func accountID(fromCredential data: Data) throws -> String {
        let credential = try JSONDecoder().decode(CodexCredentialDocument.self, from: data)
        for token in [credential.tokens.accessToken, credential.tokens.idToken].compactMap({ $0 }) {
            guard let claims = CodexCredentialDocument.claims(fromJWT: token) else {
                continue
            }
            if let accountID = CodexCredentialDocument.accountID(in: claims) { return accountID }
        }
        throw CodexIdentityError.accountIDUnavailable
    }

    /// The account, email and plan a live login acts as, for `found` and `add --existing`: the access token's account,
    /// which `tokens.account_id` must name too (`isLogin`). Nil when they disagree or either is missing. The ID token
    /// never decides the account here; it only fills in the email. Claims only: no network, nothing printed.
    public static func fromCredential(_ data: Data) -> CodexProfile? {
        guard
            let tokens = try? JSONDecoder().decode(CodexCredentialDocument.self, from: data).tokens,
            let access = tokens.accessToken.flatMap(CodexCredentialDocument.claims(fromJWT:))
        else { return nil }
        guard let accountID = CodexCredentialDocument.accountID(in: access), !accountID.isEmpty, isLogin(data, of: accountID),
              let email = email(of: data) else { return nil }
        let auth = access["https://api.openai.com/auth"] as? [String: Any]
        return CodexProfile(accountID: accountID, email: email, plan: auth?["chatgpt_plan_type"] as? String ?? "unknown")
    }

    /// The person a login is: the email its access token names, else its ID token's. Nil when neither does.
    static func email(of login: Data) -> String? {
        guard let tokens = try? JSONDecoder().decode(CodexCredentialDocument.self, from: login).tokens else { return nil }
        return [tokens.accessToken, tokens.idToken].lazy.compactMap { token -> String? in
            guard let claims = token.flatMap(CodexCredentialDocument.claims(fromJWT:)) else { return nil }
            return claims["email"] as? String ?? (claims["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String
        }.first { !$0.isEmpty }
    }

    /// True when both emails are known and name different people: the members of a workspace share its ID.
    public static func differ(_ first: String?, _ second: String?) -> Bool {
        guard let first, let second, !first.isEmpty, !second.isEmpty else { return false }
        return first.caseInsensitiveCompare(second) != .orderedSame
    }

    /// `isLogin` for the person too: false for another member of `profile`'s workspace.
    static func isLogin(_ data: Data, of profile: CodexProfile) -> Bool {
        isLogin(data, of: profile.accountID) && !differ(email(of: data), profile.email)
    }

    /// `accessTokenNames` for the person too: false for another member of `profile`'s workspace.
    static func accessTokenNames(_ profile: CodexProfile, credential data: Data) -> Bool {
        accessTokenNames(profile.accountID, credential: data) && !differ(email(of: data), profile.email)
    }

    /// The account of `profiles` that `live`, the login in auth.json, names (`accessTokenNames`): the one Codex runs as.
    static func account(in live: Data?, among profiles: [CodexProfile]) -> CodexProfile? {
        live.flatMap { live in profiles.first { accessTokenNames($0, credential: live) } }
    }

    /// True when the access token names `accountID`, and so does `tokens.account_id` when present: what Codex sends
    /// requests with. The ID token is ignored.
    static func accessTokenNames(_ accountID: String, credential data: Data) -> Bool {
        guard CodexCredentialDocument.accessClaims(data).flatMap(CodexCredentialDocument.accountID(in:)) == accountID else { return false }
        guard let named = tokens(data)?["account_id"] else { return true }
        return named as? String == accountID
    }

    /// The strict check for any request Burn sends with a login (usage, switch, reset): the access
    /// token and `tokens.account_id`, both required, name `accountID`.
    static func isLogin(_ data: Data, of accountID: String) -> Bool {
        accessTokenNames(accountID, credential: data) && tokens(data)?["account_id"] is String
    }

    /// True when both hold the same decoded tokens, however the files are formatted.
    static func sameLogin(_ first: Data, _ second: Data) -> Bool {
        guard let a = tokens(first), let b = tokens(second), !a.isEmpty else { return false }
        return NSDictionary(dictionary: a).isEqual(to: b)
    }

    /// The only builder of a live auth.json: `accountID`'s own `login` plus the current live file's
    /// other accounts (`other_sessions`). A saved slot is only its account's own login, so `login`'s own
    /// `other_sessions` (an old slot file) are never read. Live's entries are kept as they are, except
    /// the ones `dropped` names and exact repeats, whether or not anyone is signed in there. A missing or
    /// unreadable live file has none to keep; an unknown shape is kept as it is. `login`'s own bytes when
    /// that leaves its `other_sessions` as they were. Callers first save any newer one of the dropped (`adoptNewer`).
    /// `enrolled` names the person behind a login that doesn't say.
    static func liveDocument(_ login: Data, live: Data?, accountID: String, enrolled: [CodexProfile]) throws -> Data {
        guard var merged = root(login) else { throw CredentialVaultError.invalidCredential }
        let original = merged["other_sessions"]
        merged["other_sessions"] = nil
        if let live, let liveRoot = root(live) {
            if let raw = liveRoot["other_sessions"], !(raw is [[String: Any]]) {
                merged["other_sessions"] = raw
            } else {
                let replaced = replacedSessions(login, outgoing: live, accountID: accountID, enrolled: enrolled)
                let entries = unique(liveEntries(liveRoot).filter { entry in !replaced.contains { $0.isSession(entry) } })
                if !entries.isEmpty { merged["other_sessions"] = entries }
            }
        }
        let result = merged["other_sessions"].map { [$0] as NSArray } ?? []
        if result.isEqual(original.map { [$0] as NSArray } ?? []) { return login }
        return try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])
    }

    /// The live entries `liveDocument` drops for the same arguments: those of `accountID` and of the
    /// account live right now (outgoing on a switch), by refresh token, or by account ID and person.
    static func dropped(_ login: Data, live: Data?, accountID: String, enrolled: [CodexProfile]) -> [Data] {
        guard let live, let liveRoot = root(live) else { return [] }
        let replaced = replacedSessions(login, outgoing: live, accountID: accountID, enrolled: enrolled)
        return liveEntries(liveRoot).filter { entry in replaced.contains { $0.isSession(entry) } }
            .compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }

    private static func root(_ document: Data?) -> [String: Any]? {
        document.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    private static func liveEntries(_ liveRoot: [String: Any]) -> [[String: Any]] {
        liveRoot["other_sessions"] as? [[String: Any]] ?? []
    }

    /// One person's sign-in to one workspace, as far as its login and Burn's own list tell.
    private struct Session {
        let accountID: String?
        let person: String?
        let login: Data

        func isSession(_ entry: [String: Any]) -> Bool {
            guard let entry = try? JSONSerialization.data(withJSONObject: entry) else { return false }
            if sameRefreshToken(entry, login) { return true }
            return accountID != nil && accountID == tokens(entry)?["account_id"] as? String && !differ(person, email(of: entry))
        }
    }

    /// The two sign-ins `liveDocument` replaces: the incoming `login`'s and the one live now.
    private static func replacedSessions(_ login: Data, outgoing: Data, accountID: String,
                                         enrolled: [CodexProfile]) -> [Session] {
        [(accountID, login), (tokens(outgoing)?["account_id"] as? String, outgoing)].map { id, login in
            Session(accountID: id, person: person(login, accountID: id, enrolled: enrolled), login: login)
        }
    }

    /// The person `accountID`'s `login` is: the email its own tokens name, else the enrolled account's.
    static func person(_ login: Data, accountID: String?, enrolled: [CodexProfile]) -> String? {
        email(of: login) ?? enrolled.first { $0.accountID == accountID }?.email
    }

    /// `document` with every `other_sessions` entry of `accountID` that still holds `old`'s refresh token
    /// replaced by `renewed`'s own login. nil when there is no such entry.
    static func renewingEntry(in document: Data, accountID: String, from old: Data, to renewed: Data) -> Data? {
        guard let token = refreshToken(old),
              var root = Self.root(document),
              let entries = root["other_sessions"] as? [[String: Any]],
              let own = Self.root(ownLogin(renewed))
        else { return nil }
        func matches(_ entry: [String: Any]) -> Bool {
            let tokens = entry["tokens"] as? [String: Any]
            return tokens?["account_id"] as? String == accountID && tokens?["refresh_token"] as? String == token
        }
        guard entries.contains(where: matches) else { return nil }
        root["other_sessions"] = entries.map { matches($0) ? own : $0 }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// `login` without `other_sessions`: what a slot holds. Its own bytes when it has none.
    static func ownLogin(_ login: Data) -> Data {
        guard var root = Self.root(login), root["other_sessions"] != nil else { return login }
        root["other_sessions"] = nil
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? login
    }

    /// Each `other_sessions` entry of `document`, the other accounts Codex 0.180+ keeps there, as a login of its own.
    static func sessionLogins(_ document: Data) -> [Data] {
        liveEntries(root(document) ?? [:]).compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }

    /// True when `document` holds a login: a `tokens` object (not missing or `null`).
    static func hasLogin(_ document: Data) -> Bool {
        tokens(document) != nil
    }

    /// True when `document` holds no login and nothing that could be one Burn doesn't know, such as an API key.
    static func isSignedOut(_ document: Data) -> Bool {
        guard let root = Self.root(document) else { return false }
        return root.allSatisfy { key, value in
            ["auth_mode", "last_refresh", "other_sessions"].contains(key) || value is NSNull || value as? String == ""
        }
    }

    /// `entries` without exact repeats, first copy kept.
    private static func unique(_ entries: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<NSDictionary>()
        return entries.filter { seen.insert($0 as NSDictionary).inserted }
    }

    /// True when both carry the same non-empty refresh token: a renewal from either voids the other.
    static func sameRefreshToken(_ first: Data, _ second: Data) -> Bool {
        guard let token = refreshToken(first) else { return false }
        return tokens(second)?["refresh_token"] as? String == token
    }

    /// The active login's refresh token, nil when missing or empty.
    static func refreshToken(_ login: Data) -> String? {
        guard let token = tokens(login)?["refresh_token"] as? String, !token.isEmpty else { return nil }
        return token
    }

    /// Every non-empty refresh token `document` holds: the active login's and each `other_sessions`
    /// entry's. nil when it isn't a JSON object of that shape, so a caller can't miss a copy.
    static func refreshTokens(in document: Data) -> Set<String>? {
        guard let root = Self.root(document) else { return nil }
        var logins = [root]
        if let others = root["other_sessions"] {
            guard let others = others as? [[String: Any]] else { return nil }
            logins += others
        }
        var found = Set<String>()
        for login in logins {
            // `null` is the same as absent: a signed-out login.
            guard let tokens = login["tokens"], !(tokens is NSNull) else { continue }
            guard let tokens = tokens as? [String: Any] else { return nil }
            guard let refresh = tokens["refresh_token"], !(refresh is NSNull) else { continue }
            guard let refresh = refresh as? String else { return nil }
            if !refresh.isEmpty { found.insert(refresh) }
        }
        return found
    }

    private static func tokens(_ data: Data) -> [String: Any]? {
        root(data)?["tokens"] as? [String: Any]
    }

    /// Whether `login` is newer than `saved`, both `accountID`'s: the later access-token issue time
    /// (`iat`) wins, and `last_refresh` breaks a tie. nil when it can't tell: either names another
    /// account or none (`accessTokenNames`), a time is unreadable, or both times tie.
    static func isNewer(_ login: Data, than saved: Data, accountID: String) -> Bool? {
        guard
            accessTokenNames(accountID, credential: login), accessTokenNames(accountID, credential: saved),
            let new = issued(login), let old = issued(saved)
        else { return nil }
        if new != old { return new > old }
        guard let newRefresh = lastRefresh(login), let oldRefresh = lastRefresh(saved), newRefresh != oldRefresh else {
            return nil
        }
        return newRefresh > oldRefresh
    }

    private static func issued(_ login: Data) -> Double? {
        (CodexCredentialDocument.accessClaims(login)?["iat"] as? NSNumber)?.doubleValue
    }

    private static func lastRefresh(_ login: Data) -> Date? {
        guard let text = root(login)?["last_refresh"] as? String else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}

/// Decides whether a poll should ask the app-server to rotate the refresh token. Rotation voids the previous token, so
/// only when the access token is close to expiry or its expiry can't be read. A copy whose refresh token was blanked
/// can't rotate, so it never asks.
public enum CodexRefreshPolicy {
    public static let leadTime: TimeInterval = 3 * 24 * 60 * 60

    public static func shouldRefresh(credential data: Data, now: Date) -> Bool {
        if CodexCredentialDocument.isAccessOnly(data) { return false }
        guard let expiry = accessTokenExpiry(credential: data) else {
            return true
        }
        return expiry.timeIntervalSince(now) <= leadTime
    }

    /// The access token's `exp`, or nil when the login has no readable access token.
    public static func accessTokenExpiry(credential data: Data) -> Date? {
        (CodexCredentialDocument.accessClaims(data)?["exp"] as? Double).map(Date.init(timeIntervalSince1970:))
    }
}

public enum CodexIdentityError: Error, Equatable, Sendable {
    case accountIDUnavailable
}

private struct CodexCredentialDocument: Decodable {
    let tokens: Tokens

    struct Tokens: Decodable {
        let idToken: String?
        let accessToken: String?
        let refreshToken: String?

        enum CodingKeys: String, CodingKey {
            case idToken = "id_token"
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }

    /// A copy made by `CodexAccountService.resetOnlyCredential`.
    static func isAccessOnly(_ login: Data) -> Bool {
        (try? JSONDecoder().decode(Self.self, from: login).tokens.refreshToken) == ""
    }

    /// What the login's access token claims, nil when it has no readable one.
    static func accessClaims(_ login: Data) -> [String: Any]? {
        guard let token = try? JSONDecoder().decode(Self.self, from: login).tokens.accessToken else { return nil }
        return claims(fromJWT: token)
    }

    /// The account a token's claims name. An unreadable one in OpenAI's own claim names no account, whatever the top level says.
    static func accountID(in claims: [String: Any]) -> String? {
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        return (auth?["chatgpt_account_id"] ?? claims["chatgpt_account_id"]) as? String
    }

    static func claims(fromJWT token: String) -> [String: Any]? {
        let components = token.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3 else {
            return nil
        }
        var encoded = String(components[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let claimsData = Data(base64Encoded: encoded) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: claimsData) as? [String: Any]
    }
}
