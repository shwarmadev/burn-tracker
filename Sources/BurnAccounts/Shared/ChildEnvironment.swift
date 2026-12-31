import Foundation

/// The environment Burn gives the provider CLIs it starts. Everything not listed is dropped: API keys, access tokens,
/// cloud identity settings, URL overrides and `DYLD_*` injection could make a CLI act as someone other than the login
/// Burn pointed it at. Proxy and CA settings stay, so a Mac behind a proxy still works.
enum ChildEnvironment {
    static let allowed: Set<String> = [
        "PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
        // Version-manager shims (asdf, mise) on PATH find the real CLI through these.
        "ASDF_DATA_DIR", "MISE_DATA_DIR",
    ]

    /// `LC_*` is locale. Codex reads its own settings from `CODEX_*` (for example `CODEX_CA_CERTIFICATE`) and can exit
    /// without them, so a Codex child keeps those, but never its API key; no other child gets them.
    static func filtered(_ inherited: [String: String], codex: Bool) -> [String: String] {
        inherited.filter { key, _ in
            allowed.contains(key) || key.hasPrefix("LC_") || (codex && key.hasPrefix("CODEX_") && key != "CODEX_API_KEY")
        }
    }

    /// The allowed inherited variables, then `setting`, with a PATH that finds `executable`'s own interpreter. Every
    /// Codex child Burn starts is given its own `CODEX_HOME`; that is how one is told from a Claude child.
    static func make(for executable: URL, inherited: [String: String] = ProcessInfo.processInfo.environment,
                     setting: [String: String]) -> [String: String] {
        var environment = filtered(inherited, codex: setting["CODEX_HOME"] != nil).merging(setting) { _, set in set }
        environment["PATH"] = BinaryTrust().searchPath(for: executable, inherited: environment["PATH"])
        return environment
    }
}
