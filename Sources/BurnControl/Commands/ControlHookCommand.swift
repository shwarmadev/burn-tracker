// `burn hook install|remove`: adds or removes Burn's limit hook in Claude Code's
// settings.json (ClaudeHookInstallation.edit). An agent asks the person before installing it.
import BurnAccounts
import Foundation

extension ControlCommandEntry {
    static let hook = ControlCommandEntry(name: "hook", usage: ["hook install|remove"]) { arguments in
        guard arguments.count == 1 else { return nil }
        let edit: ClaudeHookEdit
        switch arguments[0] {
        case "install": edit = .install
        case "remove": edit = .remove
        default: return nil
        }
        return .local { context in
            ControlHook.answer(edit, helper: ControlHook.helper(), settings: ClaudeHookInstallation.settingsFile(home: context.home), now: context.now)
        }
    }
}

private extension ClaudeHookEdit {
    var command: String { "\(burn) hook \(self == .install ? "install" : "remove")" }
}

enum ControlHook {
    /// `burn-claude` beside this `burn-control` in Burn.app. Nil outside an app.
    static func helper() -> String? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        return ClaudeHookInstallation.helper(in: bundle)
    }

    static func enableHooks(_ settings: URL) -> String {
        "Ask the person whether Claude Code may run hooks. If so, take `disableAllHooks` out of \(settings.path)."
    }

    static func answer(_ edit: ClaudeHookEdit, helper: String?, settings: URL, now: Date) -> ControlAnswer {
        guard let helper else {
            return ControlAnswer(ok: false, code: "not_in_app", message: "This `\(burn)` is not inside Burn.app, so there is no helper for the hook.", fix: "Run the burn-control inside ~/Applications/Burn.app.", exitCode: 2)
        }
        var data: [String: ControlJSON] = ["settings": .string(settings.path)]
        do throws(ClaudeHookEditError) {
            let result = try ClaudeHookInstallation.edit(edit, helper: helper, settings: settings, now: now)
            if case .changed(let backup?) = result { data["backup"] = .string(backup.path) }
            if edit == .install, result != .customised,
               case .disabled = ClaudeHookInstallation.status(settings: try? Data(contentsOf: settings)) {
                return ControlAnswer(ok: false, code: "hooks_disabled", message: "Burn's limit hook is in Claude Code's settings, but they turn every hook off, so it never runs.", fix: enableHooks(settings), needsPerson: true, data: data)
            }
            switch result {
            case .already:
                let message = edit == .install ? "Burn's limit hook is already installed." : "Burn's limit hook is not installed."
                return ControlAnswer(ok: true, code: "already", message: message, data: data)
            case .customised:
                return ControlAnswer(ok: false, code: "customised", message: "A hook in Claude Code's settings runs Burn's helper but someone changed it, so Burn left it alone.", fix: "Ask the person whether to keep their changed hook or remove it by hand, then run `\(edit.command)` again.", needsPerson: true, data: data)
            case .changed:
                return edit == .install
                    ? ControlAnswer(ok: true, code: "installed", message: "Installed Burn's limit hook in Claude Code's settings.", data: data)
                    : ControlAnswer(ok: true, code: "removed", message: "Removed Burn's limit hook from Claude Code's settings.", data: data)
            }
        } catch {
            return failure(error, edit: edit, settings: settings, data: data)
        }
    }

    static func failure(_ error: ClaudeHookEditError, edit: ClaudeHookEdit, settings: URL, data: [String: ControlJSON]) -> ControlAnswer {
        switch error {
        case .settingsUnreadable:
            return ControlAnswer(ok: false, code: "settings_unreadable", message: "Claude Code's settings file is not valid JSON, so Burn left it alone.", fix: "Fix \(settings.path) by hand (or ask the person), then run `\(edit.command)` again.", needsPerson: true, data: data)
        case .badHelper:
            return ControlAnswer(ok: false, code: "bad_helper", message: "Burn's helper is missing or its path cannot be used in the hook.", fix: "Run `\(burn) setup`.", data: data)
        case .settingsBusy:
            return ControlAnswer(ok: false, code: "settings_busy", message: "Claude Code's settings kept changing, so Burn left them alone.", fix: "Run `\(edit.command)` again.", data: data)
        case .readFailed(let reason):
            return ControlAnswer(ok: false, code: "settings_not_readable", message: "Claude Code's settings could not be read (\(reason)), so Burn changed nothing.", fix: "Check \(settings.path) is yours and readable, then try again.", needsPerson: true, data: data)
        case .writeFailed(let reason):
            return ControlAnswer(ok: false, code: "write_failed", message: "Claude Code's settings could not be written: \(reason).", fix: "Check the folder \(settings.deletingLastPathComponent().path) is yours, then try again.", data: data)
        }
    }
}
