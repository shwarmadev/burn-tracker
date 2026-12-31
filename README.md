# Burn Tracker

A free Mac menu bar app for people with one or more Claude, Codex or Antigravity plans. It shows how fast you are using
each plan and whether you will use it up before it resets.

If you allow it, it also switches the active Claude or Codex account when one runs low, uses reset credits when they get
you the most, and moves to Claude's paid extra usage once every Claude plan is empty. Antigravity is shown only, never
switched.

The monthly budget for paid usage is a target, not a cap. Burn paces your plans so that you use it, warns you once when
the month's spend reaches it, and never stops your sessions: Claude can bill past it. For a hard limit, set one with
Anthropic.

In the menu bar, each company's icon has the last hour's burn beside it, in % of a week per hour. Green is about the
rate that uses your whole plan without running out, and red with a "!" is too fast. Prefer a speed dial? Ask your agent,
or run `burn config set menu_bar dials`. Open it to see whether you stay afloat, or when you run out and for how long.

It runs on this Mac only: no server, no account, no tracking. Burn is built on your Mac, which needs macOS 15.6 or later
and [Homebrew](https://brew.sh).

## Install

Paste this to an agent on the Mac (Claude Code, Codex or similar):

> Set up Burn Tracker on this Mac: read INSTALL.md in https://github.com/shwarmadev/burn-tracker and follow it.

[INSTALL.md](INSTALL.md) is written for the agent. It installs Burn, adds your accounts by link and code, and asks you
before anything that is your choice.

By hand:

```sh
brew tap shwarmadev/burn-tracker https://github.com/shwarmadev/burn-tracker
brew trust shwarmadev/burn-tracker
brew install shwarmadev/burn-tracker/burn
burn setup
```

`burn setup` starts Burn, adds the Claude and Codex logins already on this Mac, and says what is left. Burn only watches
until you allow more. After a `brew upgrade` the service moves to the new version by itself, and goes back to the old one
if the new one isn't healthy.

Day to day, ask your agent: [AGENTS.md](AGENTS.md) tells it how to add an account, sign one in again, change a setting,
update and uninstall.

## What it stores, and where

| What | Where |
| --- | --- |
| The app, with the service inside it | `~/Applications/Burn.app` |
| Two LaunchAgents: the service, and the menu bar app at login | `~/Library/LaunchAgents/dev.burn.control.plist`, `dev.burn.app.plist` |
| Saved logins (one 0600 file per account, 0700 folders), settings (`config.json`), account caches and logs | `~/Library/Application Support/Burn/accounts` |
| Usage history (35 days of readings), the report, status, the install record | `~/Library/Application Support/Burn` |
| The service's log: each switch, command and fault | `~/Library/Application Support/Burn/service.log` |
| What the service prints, such as why it could not start | `~/Library/Logs/burn-control.log` |
| Burn's limit hook, only if you add it (`burn hook install`) | one entry in `~/.claude/settings.json`, after a backup |

## Security notes

- **Saved logins stay on this Mac.** Burn keeps its own copy of each account's login in private files in its data
  folder. It never sends a login or token anywhere but the provider's own servers, never logs one, and never copies a
  login between Macs: each Mac signs in on its own.
- **Where it connects.**
  - `api.anthropic.com`: Claude usage, and reset credits if you allow them.
  - `platform.claude.com`: renewing a saved Claude login (below).
  - Codex's own app-server, a local process that talks to OpenAI for Codex usage.
  - Sign-ins, run by Claude Code's and Codex's own sign-in. They open only `claude.ai`, `claude.com`,
    `platform.claude.com`, `console.anthropic.com`, `auth.openai.com` or `chatgpt.com`.
  - Antigravity's own command line tool, if you have it. It asks Google for your quota.
  - Nothing else, unless you set `other_computers` (next point).
- **Your other computers, only if you set them up.** After `burn config set other_computers <ssh names>`, three
  things cross to each over `ssh`. A sign-in alert: its ID, its kind, the tool (Claude or Codex) and this computer's name.
  And, both ways, so all show the same numbers: how many tokens each computer used by hour, tool and model, and the usage
  each read, which is an account's ID, its plan, what it had used and paid, and when. No login, email or content does.
- **Which tools it runs.** Burn runs Claude Code, Codex and Antigravity only from a full path whose file and folders
  belong to you, root or an admin and can't be changed by anyone else. A tool that is a script finds `node` only in
  folders that pass the same test.
- **The process list.** Burn writes the Claude Code login with macOS's `security` tool. A very long Claude login does
  not fit `security`'s input, so it is passed as an argument and is visible in the process list for a moment, as
  Claude Code itself does in the same case.
- **Keychain.** macOS may ask to let `security` read the Claude Code login. Allow once is enough. Always Allow means
  macOS stops asking for that tool; that choice is yours.
- **Powers are off on a new install.** OpenAI's and Anthropic's terms forbid getting around usage limits; read
  them before you turn a power on. Until you allow switching (`burn allow switching`), Burn never
  switches accounts, uses a reset credit or starts paid usage by itself. It still keeps every saved login working while it watches:
  - **Claude:** when a saved standby login (one not in use) is about to expire, Burn renews it with Anthropic and saves
    the new one in its data folder. It never renews the login Claude Code is using; Claude Code does that itself.
  - **Codex:** Burn reads usage through Codex's own app-server, which renews a login when it has under 3 days left.
    For the account in use that rewrites `~/.codex/auth.json`, as Codex itself would; for a standby, Burn's saved copy.
- **Files it changes outside its own folders.** On a switch: the Claude Code login in the Keychain and the account in
  `~/.claude.json`, or Codex's `~/.codex/auth.json`. Only if you ask: Burn's one limit hook entry in
  `~/.claude/settings.json` (`burn hook install`), after a backup beside it. Setup adds the app and the
  two LaunchAgents in the table above.
- **No password, no sudo.** Burn installs for your user only. macOS asks once whether Burn may send notifications. If
  the app isn't running, an alert is posted through `osascript` and shows under Script Editor's name.

## Settings

Ask your agent, or start with `burn config list`, `burn budget` and `burn permissions`.
[docs/settings.md](docs/settings.md) lists every key and power, and exactly what each command writes.

## Uninstall

```sh
burn uninstall
```

or ask your agent. It refuses while a switch or sign-in runs. It removes both LaunchAgents, the app and Burn's limit hook.
It never deletes the data folders above (saved logins, settings and history), so a reinstall carries on, with the
three powers off until you allow them again. The answer names them. Delete them yourself if you want those gone. Claude
Code's and Codex's own logins are never touched.

Then `brew uninstall shwarmadev/burn-tracker/burn`. If brew's copy went first, the installed one still answers:
`~/Applications/Burn.app/Contents/MacOS/burn-control uninstall`.

## How it works

- **One service** (Swift) reads every account every 5 minutes, works out the best thing to do now, does it if you allow
  it, and writes one report. The menu bar app only shows that report.
- **One module decides** ([Sources/BurnLogic](Sources/BurnLogic)): the pace, the run-out times, which account to use, when a
  reset credit is worth it. It is plain arithmetic on the readings, with no clock, files or network in it.
- **What it reads:** each provider's own usage numbers, and the Claude Code and Codex logs on this Mac
  (`~/.claude/projects`, `~/.codex/sessions`, `~/.codex/archived_sessions`) for how much work each hour held.
- **Percentages cover every Mac, work doesn't.** The provider counts use from all your Macs. The tokens come
  from this Mac's logs, and from your other computers' once you name them.
- **The pace in the menu bar** is about the last hour, so a burst shows within minutes and fades once it stops.

[SPEC.md](SPEC.md) has the full design.

## Build and test

[CONTRIBUTING.md](CONTRIBUTING.md) has the steps. A build takes its bundle identifiers from a build profile:
`BURN_PROFILE` (an absolute path) or `profile/public.json`, which uses `dev.burn.*`.

## License

MIT. See [LICENSE](LICENSE).
