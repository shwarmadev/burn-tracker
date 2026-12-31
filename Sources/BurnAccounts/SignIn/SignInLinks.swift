import Foundation

extension AccountProvider {
    /// The one list of hosts each provider's sign-in links may use. Burn shows or returns a sign-in
    /// link only when it passes `signInURL`, so an unrelated URL a CLI prints is never handed on.
    public var hosts: Set<String> {
        switch self {
        case .claude: ["claude.ai", "claude.com", "platform.claude.com", "console.anthropic.com"]
        case .codex: ["auth.openai.com", "chatgpt.com"]
        }
    }

    /// `text` as a URL when it is https on one of `hosts`. The literal authority must match too,
    /// which rules out user details, ports and encoded hosts.
    public func signInURL(_ text: String) -> URL? {
        guard let url = URL(string: text, encodingInvalidCharacters: false),
              url.scheme == "https", let host = url.host, hosts.contains(host),
              text.hasPrefix("https://" + host + "/") else { return nil }
        return url
    }
}

/// The code Claude's sign-in page gives a person to paste back.
public enum SignInCode {
    /// What a pasted code may be at all: 1 to 512 bytes, no whitespace or control characters.
    public static func valid(_ code: String) -> Bool {
        (1...512).contains(code.utf8.count)
            && code.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    /// A valid code with nothing missing: `first#second`, exactly one `#`. A double-click selects only up to the `#`.
    public static func whole(_ code: String) -> Bool {
        let halves = code.split(separator: "#", omittingEmptySubsequences: false)
        return valid(code) && halves.count == 2 && halves.allSatisfy { !$0.isEmpty }
    }
}
