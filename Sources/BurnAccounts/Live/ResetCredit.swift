import Foundation

/// One reset credit (Codex) or grant (Claude) as an answer lists it.
public struct ResetCredit: Equatable, Sendable {
    /// No count is trusted past this, so adding a few up can't overflow.
    private static let most = 1_000_000

    public let id: String?
    public let expires: Date
    public let left: Int
    public let usableNow: Bool
    /// Claude grants that only work once the account is at 100.
    public let needsFull: Bool

    public init(id: String? = nil, expires: Date, left: Int = 1, usableNow: Bool = true, needsFull: Bool = false) {
        self.id = id
        self.expires = expires
        self.left = min(left, Self.most)
        self.usableNow = usableNow
        self.needsFull = needsFull
    }

    /// Nil without an expiry: nobody can plan such a grant.
    init?(_ grant: ClaudeResetGrant) {
        guard let expires = grant.expiresAt else { return nil }
        self.init(grant, expires: expires)
    }

    /// As the answer lists it, for an attempt that knows its own expiry: one that names none never ends here.
    init(listed grant: ClaudeResetGrant) { self.init(grant, expires: grant.expiresAt ?? .distantFuture) }

    private init(_ grant: ClaudeResetGrant, expires: Date) {
        self.init(id: grant.id, expires: expires, left: grant.resetsLeft, usableNow: grant.usableNow,
                  needsFull: grant.useRequiresLimit)
    }
}
