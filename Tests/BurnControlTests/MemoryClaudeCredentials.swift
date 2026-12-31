import BurnAccounts
import Foundation

/// The live Claude login in memory, so a test never reaches the real Keychain.
actor MemoryClaudeCredentials: ClaudeSharedCredentialStoring {
    private(set) var stored: Data?
    private var readsFail = false
    private var renewsEachRead = false
    private var reads = 0
    struct ReadFailed: Error {}

    init(_ stored: Data? = nil) {
        self.stored = stored
    }

    func read() throws -> Data {
        if readsFail { throw ReadFailed() }
        guard let stored else { throw ClaudeSharedCredentialError.notFound }
        reads += 1
        guard renewsEachRead, var object = try? JSONSerialization.jsonObject(with: stored) as? [String: Any],
              var oauth = object["claudeAiOauth"] as? [String: Any] else { return stored }
        oauth["accessToken"] = "renewed-\(reads)"
        object["claudeAiOauth"] = oauth
        return (try? JSONSerialization.data(withJSONObject: object)) ?? stored
    }

    func checkRead() throws -> Data { try read() }

    func write(_ data: Data) {
        stored = data
    }

    func retryReads() {}

    /// Every read fails, as when the Keychain refuses or its prompt is denied.
    func failReads() { readsFail = true }

    /// Every read returns a new access token, as when Claude renews the login meanwhile.
    func renewEachRead() { renewsEachRead = true }
}

/// Claude's API with no network, so a test's poll never calls the real one.
struct OfflineClaudeAPI: ClaudeUsageAPI {
    func usage(accessToken: String, resetCredits: Bool) async throws -> ClaudeUsageSnapshot {
        throw URLError(.notConnectedToInternet)
    }

    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential {
        throw URLError(.notConnectedToInternet)
    }
}
