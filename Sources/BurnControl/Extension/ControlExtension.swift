import BurnAccounts
import BurnCore

/// Work beyond usage tracking and account switching, which another package can add: an entry point's
/// ControlComposition picks the extension, and the public `burn-control` uses NoControlExtension. `start` and the
/// hooks after it run only while the service holds its application lock; `cancelTasks` may come without it.
@MainActor
public protocol ControlExtension: AnyObject, Sendable {
    /// Read once, when the service builds its Codex accounts.
    var credentialChanges: (any CodexCredentialChangeRecording)? { get }
    /// Asked before every write to the live Codex login: true keeps Burn off it.
    var codexSwitchHeld: @Sendable () -> Bool { get }
    /// Runs once, before the service's first pass and request.
    func start(usageOnly: Bool)
    /// Runs after each poll of `tool` taken, with the report just written and what Claude and Codex last answered.
    func didPoll(_ tool: Tool, _ report: Report, _ read: LastRead) async
    /// Runs when the watch-only setting in config.json changed.
    func usageOnlyChanged(_ usageOnly: Bool) async
    /// Runs last when the service stops.
    nonisolated func cancelTasks()
    /// Checks the running Codex sessions against the login in use. Nil when this extension has no such check.
    var recheckCodexSessions: (@Sendable () async -> Void)? { get }
    /// What status.json says of those sessions. Read each time the service builds it.
    var codexSessions: String? { get }
    /// Hosts whose Codex servers this extension restarts itself after a switch. The reopen line leaves their servers
    /// out.
    var codexRestartHosts: Set<Int32> { get }
}

/// An extension that adds nothing.
public final class NoControlExtension: ControlExtension {
    public init() {}

    public var credentialChanges: (any CodexCredentialChangeRecording)? { nil }
    public var codexSwitchHeld: @Sendable () -> Bool { { false } }
    public func start(usageOnly: Bool) {}
    public func didPoll(_ tool: Tool, _ report: Report, _ read: LastRead) async {}
    public func usageOnlyChanged(_ usageOnly: Bool) async {}
    public nonisolated func cancelTasks() {}
    public var recheckCodexSessions: (@Sendable () async -> Void)? { nil }
    public var codexSessions: String? { nil }
    public var codexRestartHosts: Set<Int32> { [] }
}
