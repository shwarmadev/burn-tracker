// Turns `burn-control <command> ...` into a request for the service.
enum ControlCommandLine {
    /// The request a command line asks for. Nil for bad arguments, or a command that is not a request.
    static func request(from arguments: [String]) -> ControlRequest? {
        let request = plainRequest(from: arguments)
        guard let request, ControlAgentSignIn.signInActions.contains(request.action) else { return request }
        // A sign-in's link always comes back to the command, so it works over SSH too.
        return ControlRequest(id: request.id, action: request.action, account: request.account, createdAt: request.createdAt, pasteCode: true)
    }

    private static func plainRequest(from arguments: [String]) -> ControlRequest? {
        guard let command = arguments.first else { return nil }
        let rest = Array(arguments.dropFirst())
        func provider(_ claude: ControlAction, _ codex: ControlAction) -> ControlAction? {
            switch rest.first {
            case "claude": claude
            case "codex": codex
            default: nil
            }
        }
        switch command {
        case "switch", "reauth", "remove", "reset":
            // The raw values are these words. `reset-claude` is not one.
            guard rest.count == 2, !rest[1].isEmpty, ["claude", "codex"].contains(rest[0]),
                  let action = ControlAction(rawValue: "\(command)-\(rest[0])") else { return nil }
            return ControlRequest(action: action, account: rest[1])
        case "add" where rest.count == 3 && rest[1] == "--existing":
            guard !rest[2].isEmpty, let action = provider(.addExistingClaude, .addExistingCodex) else { return nil }
            return ControlRequest(action: action, account: rest[2])
        case "add":
            // An optional email: the account the person means to add. Another one signing in is
            // then said in the answer (`other_account`), never enrolled silently.
            guard rest.count == 1 || (rest.count == 2 && rest[1].contains("@")),
                  let action = provider(.addClaude, .addCodex) else { return nil }
            return ControlRequest(action: action, account: rest.count == 2 ? rest[1] : nil)
        default:
            // The argument-free verbs, spelled as their raw values.
            guard rest.isEmpty, let action = ControlAction(rawValue: command),
                  [.recheckCodexSessions, .refresh].contains(action) else { return nil }
            return ControlRequest(action: action)
        }
    }
}
