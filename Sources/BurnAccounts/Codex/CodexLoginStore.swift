import Foundation

/// Where the person's Codex keeps its login: `cli_auth_credentials_store`. Codex (checked with
/// codex-cli 0.180.0) defaults to "file"; "keyring" and "auto" use the Keychain on a Mac, so only
/// "file", or no setting, lets Burn's auth.json writes change the live account.
///
/// Fails closed instead of parsing TOML: every config layer Codex reads for this key (the user's
/// config.toml and profile `*.config.toml` files, /etc/codex/config.toml and managed_config.toml,
/// and the managed preference `com.openai.codex` `config_toml_base64`) may mention the key only
/// as the plain top-level line `cli_auth_credentials_store = "file"`, with an optional comment.
/// Anything else, including a quoted key or a file that can't be read, counts as not file.
/// Burn never passes `-c` to the live home.
public enum CodexLoginStore {
    public static let fix = #"set cli_auth_credentials_store = "file" at the top of ~/.codex/config.toml, then run `codex login`"#

    static func usesFile(
        home: URL,
        systemFolder: URL = URL(filePath: "/etc/codex", directoryHint: .isDirectory),
        managedConfig: () -> [String] = managedPreferenceConfigs
    ) -> Bool {
        let profiles = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let files = [home.appending(path: "config.toml")]
            + profiles.filter { $0.hasSuffix(".config.toml") }.sorted().map { home.appending(path: $0) }
            + ["config.toml", "managed_config.toml", "requirements.toml"].map { systemFolder.appending(path: $0) }
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            guard let text = try? String(contentsOf: file, encoding: .utf8), allowsFile(text) else { return false }
        }
        for managed in managedConfig() {
            guard
                let data = Data(base64Encoded: managed.trimmingCharacters(in: .whitespacesAndNewlines)),
                let text = String(data: data, encoding: .utf8),
                allowsFile(text)
            else { return false }
        }
        return true
    }

    /// False when the key appears anywhere except as the plain top-level file line, or a line opens
    /// with a quoted key holding an escape (which could spell the key without its text).
    static func allowsFile(_ text: String) -> Bool {
        var topLevel = true
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { continue }
            if line.hasPrefix("[") { topLevel = false }
            if line.hasPrefix("\""), line.contains("\\") { return false }
            guard line.contains("cli_auth_credentials_store") else { continue }
            guard topLevel, isPlainFileLine(line) else { return false }
        }
        return true
    }

    private static func isPlainFileLine(_ line: String) -> Bool {
        let code = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return code.split(separator: "=", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) } == ["cli_auth_credentials_store", #""file""#]
    }

    /// Gives a scratch `CODEX_HOME` the person's Codex settings, so Codex runs there as it does for them.
    static func copySettings(from home: URL, to scratch: URL) throws {
        for name in ["config.toml", "hooks.json"] {
            try CredentialFiles.copyPlainFile(home.appending(path: name), to: scratch.appending(path: name))
        }
    }

    /// The config and requirements Codex takes from managed preferences (MDM), each base64 TOML.
    static func managedPreferenceConfigs() -> [String] {
        ["config_toml_base64", "requirements_toml_base64"].compactMap {
            CFPreferencesCopyAppValue($0 as CFString, "com.openai.codex" as CFString) as? String
        }
    }
}
