import Foundation
import Testing
@testable import BurnAccounts
import BurnCore

@Suite("Existing configuration compatibility")
struct ConfigurationTests {
    /// Read as no accounts, the next save would forget the ones in the file.
    @Test("refuses a file whose accounts it cannot read", arguments: [
        #"{"claude_profiles":5}"#,
        #"{"claude_profiles":[{"email":"a@example.com"}]}"#,
        #"{"codex":5}"#,
        #"{"codex":{"profiles":[7]}}"#,
        "[]",
        "not json",
    ])
    func refusesUnreadableAccounts(contents: String) {
        #expect(throws: (any Error).self) { try BurnConfiguration.decode(Data(contents.utf8)) }
    }

    @Test("loads enrolled Claude and Codex accounts from the existing format")
    func loadsExistingAccounts() throws {
        let data = Data(
            #"""
            {
              "threshold": 97,
              "five_hour_threshold": 96,
              "weekly_threshold": 94,
              "claude_paid_fallback_account_uuid": "claude-1",
              "claude_profiles": [
                {
                  "account_uuid": "claude-1",
                  "email": "claude@example.com"
                }
              ],
              "codex": {
                "active_account_id": "codex-1",
                "thresholds": {"short_window": 96, "weekly": 95},
                "profiles": [
                  {
                    "account_id": "codex-1",
                    "email": "codex@example.com",
                    "plan": "pro"
                  }
                ]
              }
            }
            """#.utf8
        )

        let configuration = try BurnConfiguration.decode(data)

        #expect(configuration.claudeProfiles.map(\.email) == ["claude@example.com"])
        #expect(configuration.claudePaidFallbackAccountUUID == "claude-1")
        #expect(configuration.codexProfiles.map(\.email) == ["codex@example.com"])
        #expect(configuration.activeCodexAccountID == "codex-1")
    }

    @Test("applies watcher defaults to a legacy configuration")
    func loadsLegacyDefaults() throws {
        let configuration = try BurnConfiguration.decode(
            Data(#"{"accounts":["one@example.com","two@example.com"]}"#.utf8)
        )

        #expect(configuration.claudeProfiles.isEmpty)
        #expect(configuration.claudePaidFallbackAccountUUID == nil)
        #expect(configuration.codexProfiles.isEmpty)
        // Nothing that acts on its own.
        #expect(configuration.usageOnly)
        #expect(!configuration.automaticResets)
        // No reset-credit call, so no Claude CLI headers, unless asked for.
        #expect(!configuration.trackResetCredits)
    }

    @Test("reads track_reset_credits; anything but true is off", arguments: [("true", true), ("false", false), ("\"true\"", false), ("1", false), ("null", false)])
    func readsTrackResetCredits(raw: String, expected: Bool) throws {
        #expect(try BurnConfiguration.decode(Data(#"{"track_reset_credits":\#(raw)}"#.utf8)).trackResetCredits == expected)
    }

    /// `private_sign_in` is gone (Claude sign-ins always use the code); an old config holding
    /// it, of any type, still loads.
    @Test("reads automatic_resets and ignores an old private_sign_in", arguments: ["true", "false", "\"yes\"", "null"])
    func readsResetsIgnoresPrivateSignIn(raw: String) throws {
        let configuration = try BurnConfiguration.decode(
            Data(#"{"automatic_resets":true,"private_sign_in":\#(raw)}"#.utf8)
        )
        #expect(configuration.automaticResets)
    }

    @Test("the shortcut is the keys saved, Cmd+8 for on, and none for anything else", arguments: [
        (#""on""#, "cmd+8"), ("true", "cmd+8"), (#""shift+cmd+b""#, "shift+cmd+b"), (#""off""#, nil), ("false", nil), (#""cmd+c""#, nil), ("8", nil),
        ("null", nil),
    ] as [(String, String?)])
    func shortcut(_ saved: String, keys: String?) throws {
        #expect(try BurnConfiguration.decode(Data(#"{"hotkey": \#(saved)}"#.utf8)).shortcut?.text == keys)
    }

    @Test("the menu bar shows numbers unless dials are asked for", arguments: [
        ("{}", .numbers), (#"{"menu_bar": "numbers"}"#, .numbers), (#"{"menu_bar": "dials"}"#, .dials),
        (#"{"menu_bar": "words"}"#, .numbers), (#"{"menu_bar": true}"#, .numbers),
    ] as [(String, MenuBarStyle)])
    func menuBar(_ saved: String, style: MenuBarStyle) throws {
        #expect(try BurnConfiguration.decode(Data(saved.utf8)).menuBar == style)
    }

    @Test("the page opens on the burn rate, as light or dark as the Mac, with C, D and L unless told otherwise", arguments: [
        ("{}", .rate, .mac, "c,d,l"),
        (#"{"chart": "room", "theme": "dark", "page_keys": "g,1,t"}"#, .room, .dark, "g,1,t"),
        (#"{"chart": "pie", "theme": "blue", "page_keys": "c,d,c"}"#, .rate, .mac, "c,d,l"),
        (#"{"chart": 1, "theme": true, "page_keys": ["c", "d", "l"]}"#, .rate, .mac, "c,d,l"),
    ] as [(String, PageSettings.Chart, PageSettings.Theme, String)])
    func page(_ saved: String, chart: PageSettings.Chart, theme: PageSettings.Theme, keys: String) throws {
        let page = try BurnConfiguration.decode(Data(saved.utf8)).page
        #expect(page.chart == chart && page.theme == theme && page.keys.text == keys)
    }

    @Test(
        "an unreadable threshold falls back to 98 and keeps the rest of the config",
        arguments: [#""NaN""#, #""high""#, "true", "null"]
    )
    func lenientThreshold(_ threshold: String) throws {
        let data = Data(
            #"{"threshold": \#(threshold), "codex": {"active_account_id": "codex-1", "profiles": [{"account_id": "codex-1", "email": "codex@example.com", "plan": "pro"}]}}"#.utf8
        )
        let configuration = try BurnConfiguration.decode(data)
        #expect(configuration.threshold == 98)
        #expect(configuration.activeCodexAccountID == "codex-1")
        #expect(configuration.codexProfiles.map(\.email) == ["codex@example.com"])
    }
}
