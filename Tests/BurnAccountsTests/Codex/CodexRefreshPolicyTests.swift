import Foundation
import Testing
@testable import BurnAccounts

@Suite("Codex refresh policy")
struct CodexRefreshPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("refreshes a token expired or within three days of expiry, and leaves one with more alone",
          arguments: [(-86_400, true), (3 * 86_400, true), (3 * 86_400 + 1, false)] as [(TimeInterval, Bool)])
    func refreshesNearExpiry(left: TimeInterval, refreshes: Bool) {
        #expect(CodexRefreshPolicy.shouldRefresh(credential: credential(expiringAt: now + left), now: now) == refreshes)
    }

    @Test(
        "refreshes when the expiry cannot be read",
        arguments: [
            #"{"tokens":{"id_token":"header.claims.signature"}}"#,
            #"{"tokens":{"access_token":"not-a-jwt"}}"#,
            #"{"tokens":{"access_token":"header.bm90LWpzb24.signature"}}"#,
            #"{"tokens":{"access_token":"header.e30.signature"}}"#,
            "not json",
        ]
    )
    func refreshesWhenExpiryUnknown(document: String) {
        #expect(CodexRefreshPolicy.shouldRefresh(credential: Data(document.utf8), now: now))
    }

    @Test("never refreshes a copy whose refresh token was blanked, whatever its access token says")
    func leavesAnAccessOnlyCopyAlone() throws {
        let copy = try CodexAccountService.resetOnlyCredential(credential(expiringAt: now + 86_400), now: now)

        #expect(CodexRefreshPolicy.shouldRefresh(credential: copy, now: now) == false)
        let picked = codexDocument(credential(expiringAt: now + 86_400), others: [orderLogin("c", iat: 1)])
        let alone = try CodexAccountService.resetOnlyCredential(picked, now: now)
        #expect(CodexIdentity.refreshTokens(in: alone) == [], "nor does it hold another account's login")
        let unreadable = Data(#"{"tokens":{"access_token":"not-a-jwt","refresh_token":""}}"#.utf8)
        #expect(CodexRefreshPolicy.shouldRefresh(credential: unreadable, now: now) == false)
    }

    private func credential(expiringAt expiry: Date) -> Data {
        let token = fakeToken(#"{"exp":\#(Int(expiry.timeIntervalSince1970))}"#)
        return Data(#"{"tokens":{"access_token":"\#(token)"}}"#.utf8)
    }
}
