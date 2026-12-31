import BurnAccounts
import BurnCore
import Foundation

/// An account's saved login is refused. Told once per refusal, and again only after a poll has shown the login working. A poll that can't tell, such as a network blip, changes nothing.
struct SignInAlerts: Codable, Equatable {
    /// What one poll says of an account's login.
    enum Login { case works, refused, unclear }
    typealias Polled = (account: String, email: String, login: Login)

    /// The accounts told, lowercased, by tool.
    private var told: [String: Set<String>] = [:]

    mutating func check(_ tool: Tool, _ polled: [Polled]) -> [ControlAlert] {
        var told = told[tool.rawValue, default: []].intersection(polled.map { $0.account.lowercased() })
        defer { self.told[tool.rawValue] = told }
        return polled.filter { polled in
            switch polled.login {
            case .works: told.remove(polled.account.lowercased()); return false
            case .refused: return told.insert(polled.account.lowercased()).inserted
            case .unclear: return false
            }
        }.map { Self.alert(tool, email: $0.email, account: $0.account) }
    }

    /// The accounts told and not seen working since, lowercased.
    func waiting(_ tool: Tool) -> Set<String> { told[tool.rawValue, default: []] }

    /// The email goes in the body only, never the title.
    static func alert(_ tool: Tool, email: String, account: String) -> ControlAlert {
        ControlAlert(kind: .signIn, tool: tool, account: account, title: "\(tool.name) sign-in needed",
                     body: "Sign in to \(email) again in Burn.")
    }

    static func login(_ account: ClaudeAccountUsage) -> Login {
        account.needsSignIn ? .refused : account.freshness == .fresh ? .works : .unclear
    }

    static func login(_ account: CodexAccountUsage) -> Login {
        account.needsSignIn ? .refused : account.freshness == .fresh ? .works : .unclear
    }
}
