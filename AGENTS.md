# Using Burn as an agent

Not installed yet: follow [INSTALL.md](INSTALL.md). Working on Burn's code: read [CONTRIBUTING.md](CONTRIBUTING.md).

The rules from INSTALL.md hold here too: never read or copy a login, token or Keychain item; never run `security`,
`claude auth login` or `codex login`; never edit Burn's files by hand; never copy anything between Macs. Every command
takes `--json` and answers with one JSON object on the last line (`ok`, `code`, `message`, `fix` when `ok` is false).
`burn help` lists every command.

## Look

| Command | Tells you |
| --- | --- |
| `burn status --json` | accounts, which is in use, the service's state, `found` logins not in Burn |
| `burn doctor --json` | health, one check per part, each failure with a `fix`. Works with the service stopped |
| `burn permissions --json` | which powers are on: `switching`, `reset-credits`, `paid-usage` |
| `burn budget --json` | the monthly paid-usage budget, if any |
| `burn config list --json` | the settings `config` changes |
| `burn paths --json` | Burn's folders and files |
| `burn version --json` | the installed version |

## Accounts

- Add one: follow INSTALL.md step 4 exactly, including its rules for `other_account`, the only place that says when an
  account may be removed. A login already on the Mac: `burn add claude|codex --existing <id> --json`
  (step 3). Ask first.
- Renew a sign-in: `burn reauth claude|codex <email or ID> --json`, then `code` the same way. `doctor`'s
  `sign_ins` check lists every account due; a Claude account may renew in the last 7 days of its sign-in, so do them
  all in one sitting.
- Switch by hand: `burn switch claude|codex <email or ID> --json`. Burn's rules still apply, so its next check may move
  to another account. Tell your person. To stay put: `burn deny switching`.
- Forget one, only when your person asks you to by name: `burn remove claude|codex <email or ID> --json`.
  Never as a fix for a sign-in that went wrong (that is step 4's call). Ask first. Burn never deletes a saved login:
  it moves its saved copy aside (the answer's `setAside` names the file; for a standby it may be the only copy) and
  keeps it in place when another account in Burn shares it. The login in use on the Mac is never touched. Tell your
  person where the file went; delete it only if they ask.

## Settings and powers

Ask your person before turning a power on. The powers question and its wording are in INSTALL.md step 5.

- `burn allow switching|reset-credits --json` and `burn deny switching|reset-credits|paid-usage --json`.
  Reset credits need switching. `deny switching` keeps the other two saved, but they do nothing until it is back on.
- Budget and paid usage: follow INSTALL.md step 5's paid usage steps exactly (`budget set` must answer `set`, with
  `needs_rate` handled there; `budget` must read back the amount and currency your person said; only then
  `allow paid-usage`). `burn budget clear --json` leaves paid usage as it was: only `deny paid-usage` turns it off.
- `burn config get [key]`, `config set <key> <value>` or `config unset <key>`. The keys: `threshold` (the one switch
  point, 95 to 99 percent used), `time_zone`, `hotkey` (the keys that show and hide the window: `on` for Cmd+8, `off`,
  or your person's own, like `cmd+shift+b`), `menu_bar` (`numbers`, each tool's %/h, or `dials`), `chart` (the chart the
  window starts with: `rate` or `room`), `theme` (the window's: `mac` follows the Mac, or `light` or `dark`), `page_keys`
  (the keys in the window that swap the chart, show the details and swap light and dark, in that order, like `c,d,l`),
  `other_computers` (ssh names of your person's other computers with Burn, like `studio,mini`: each also gets sign-in
  alerts, and all show the same numbers, as INSTALL.md step 8 sets up), `claude_cli_path`, `codex_cli_path`,
  `antigravity_cli_path`. A refused value changes nothing. A `*_cli_path` must be absolute, owned by you, root or an
  admin, in folders nobody else can change. The Claude and Codex ones need a service restart (INSTALL.md step 3).
- Any settings command may answer `config_unreadable`: an error, Burn's settings file could not be read and nothing
  changed. Tell your person what `fix` says; never edit the file yourself.
- `burn hook install|remove --json`: Burn's limit hook in Claude Code's settings. Ask before installing.

## Update

Ask first, then run `brew upgrade shwarmadev/burn-tracker/burn` and `burn setup --json`. Without the second, the service moves to
the new version by itself once it is idle. Powers, accounts and settings stay as they are. If setup refuses, the installed
version still runs: tell your person what `fix` says.

## Uninstall

Ask your person first, then:

```sh
burn uninstall --json
```

- **Done:** `uninstalled`. The answer names the folders that stay, so a reinstall carries on, with the three powers off
  until your person allows them again: `accountFolder` holds the saved logins and settings (`Burn/accounts`, inside
  `dataFolder`), and `dataFolder` holds history and status. Tell your person both hold or contain saved logins; delete them only if they ask, since saved standby
  logins are the only copies of those sign-ins.
- **`uninstalled` with a `warning`:** Burn is gone, but its limit hook could not be taken out of Claude Code's
  settings. Tell your person what the warning says; it names the entry to remove by hand.
- **`busy`:** refused while a switch or sign-in runs. Wait a minute and rerun.
- **`switch_unfinished`:** a Claude switch did not finish. Run `burn refresh --json`, wait until `status`
  shows none unfinished, then rerun.
- **`not_installed`:** there is nothing to uninstall. Do not install anything.
- **Otherwise** (`partly_removed`, `still_loaded` and the like): part of Burn is still there. Tell your person what
  `fix` says.

It removes both LaunchAgents, the app and Burn's limit hook. It never touches Claude Code's or Codex's own logins:
whichever account is in use stays signed in. Then run `brew uninstall shwarmadev/burn-tracker/burn`.
