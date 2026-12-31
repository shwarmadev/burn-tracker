import Foundation
import Testing
@testable import BurnAccounts

@Suite("Codex app-server models")
struct CodexAPIModelsTests {
    @Test("maps app-server rate limits to the short and weekly windows")
    func decodesUsageWindows() throws {
        let data = Data(
            #"{"rateLimits":{"primary":{"usedPercent":41,"windowDurationMins":300,"resetsAt":1800003600},"secondary":{"usedPercent":34,"windowDurationMins":10080,"resetsAt":1800604800}},"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"credit-1","status":"available","expiresAt":1800010000}]}}"#.utf8
        )

        let usage = try CodexUsageSnapshot.decode(data)

        #expect(usage.shortWindow?.utilization == 41)
        #expect(usage.weekly?.utilization == 34)
        #expect(usage.availableResetCredits == 2)
        #expect(usage.resetCreditExpiries == [Date(timeIntervalSince1970: 1_800_010_000)])
    }

    @Test("work that ends past a limit reads as all of it")
    func nothingPastAll() throws {
        let usage = try CodexUsageSnapshot.decode(Data(
            #"{"rateLimits":{"primary":null,"secondary":{"usedPercent":104,"windowDurationMins":10080,"resetsAt":1800604800}}}"#.utf8
        ))

        #expect(usage.weekly?.utilization == 100)
    }

    @Test("a sub-week window of any length is the short one")
    func shortWindowKeepsItsLength() throws {
        let usage = try CodexUsageSnapshot.decode(Data(
            #"{"rateLimits":{"primary":{"usedPercent":60,"windowDurationMins":15,"resetsAt":1793307200},"secondary":null}}"#.utf8
        ))

        #expect(usage.shortWindow?.utilization == 60)
        #expect(usage.shortMinutes == 15)
    }

    @Test("keeps only available credits that expire, sorted by soonest expiry")
    func decodesResetCreditExpiries() throws {
        let data = Data(
            #"""
            {"rateLimits":{"primary":null,"secondary":null},"rateLimitResetCredits":{"availableCount":3,"credits":[
            {"id":"later","status":"available","expiresAt":1800200000},
            {"id":"spent","status":"redeemed","expiresAt":1800000000},
            {"id":"sooner","status":"available","expiresAt":1800100000},
            {"id":"forever","status":"available","expiresAt":null},
            {"id":"millis","status":"available","expiresAt":1800300000000},
            {"id":"untyped","expiresAt":1800050000}
            ]}}
            """#.utf8
        )

        let usage = try CodexUsageSnapshot.decode(data)

        #expect(usage.resetCreditExpiries == [
            Date(timeIntervalSince1970: 1_800_050_000),
            Date(timeIntervalSince1970: 1_800_100_000),
            Date(timeIntervalSince1970: 1_800_200_000),
            Date(timeIntervalSince1970: 1_800_300_000),
        ])
    }

    @Test("reports unknown expiries when the backend omits credit details")
    func decodesCountOnlyResetCredits() throws {
        let data = Data(
            #"{"rateLimits":{"primary":null,"secondary":null},"rateLimitResetCredits":{"availableCount":1,"credits":null}}"#.utf8
        )

        let usage = try CodexUsageSnapshot.decode(data)

        #expect(usage.availableResetCredits == 1)
        #expect(usage.resetCreditExpiries == nil)
    }

    @Test("accepts rate-limit windows without a duration")
    func acceptsMissingWindowDurations() throws {
        let data = Data(
            #"{"rateLimits":{"primary":{"usedPercent":11,"windowDurationMins":null},"secondary":{"usedPercent":22,"windowDurationMins":null}}}"#.utf8
        )

        let usage = try CodexUsageSnapshot.decode(data)

        #expect(usage.shortWindow?.utilization == 11)
        #expect(usage.weekly?.utilization == 22)
    }

    @Test("extracts the ChatGPT account ID from Codex auth tokens")
    func extractsAccountIdentity() throws {
        let token = fakeToken(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"account-123"}}"#)
        let auth = Data(#"{"tokens":{"id_token":"\#(token)"}}"#.utf8)

        #expect(try CodexIdentity.accountID(fromCredential: auth) == "account-123")
    }
}
