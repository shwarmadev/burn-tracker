// Control's Claude calls (the usage poll, token refresh, a reset) keep nothing on disk: URLSession.shared would cache
// the request, Bearer token included.
import Foundation
import Testing
@testable import BurnAccounts


@Suite struct NoStoreTests {
    @Test func `the Claude session has no cache, cookies or credential store`() {
        let c = noStoreSession.configuration
        #expect(c.urlCache == nil)
        #expect(c.httpCookieStorage == nil)
        #expect(c.urlCredentialStorage == nil)
        #expect(!c.httpShouldSetCookies)
        #expect(c.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
    }
}
