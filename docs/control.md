# What the service does to your accounts

Burn's background service reads each account's usage and, with your permission, switches accounts, uses reset credits and
moves to paid usage. It runs from inside `Burn.app` as the LaunchAgent `dev.burn.control`. Below, **the account folder**
is `~/Library/Application Support/Burn/accounts`. A link in its place stops the service, with the reason in
`burn status`.

Which account and when is decided by the rules in [logic.md](logic.md). This page is about how it is done safely.

## Logins

- **Saved logins** are files only you can read (0600) in `credentials/` in the account folder. No login is ever copied
  off the Mac, logged, or shown in an answer.
- **Claude Code's own login** is read from the Keychain with macOS's `security` tool, which can ask you the first time.
  Burn never renews it: Claude Code does.
- **Standby Claude logins** are renewed when about to expire. Burn first checks that the login isn't the one Claude Code is
  using, since renewing that would sign Claude Code out. While it can't check, it renews none.
- **Codex logins** are read through Codex's own app-server, in a private folder for accounts not in use. Codex renews one
  with under 3 days left. Burn checks a standby account only when no other login shares its refresh token. Otherwise it
  shows the last reading, its age and why it was skipped.
- **Every login must name its account.** One that names another is refused, and never saved under the wrong account.
- When the Keychain fails or hangs, Burn leaves it alone for 5 minutes, then longer after each failure, up to an hour.

## Switching Claude

1. Read the settings again, under their lock. Stop if switching was turned off or the account in use changed.
2. Leave a marker file, `claude-switch-journal.json`.
3. Replace the login in the Keychain, then the account name in `~/.claude.json`, and read both back.
4. Remove the marker and tell running Claude Code sessions.

If the name can't be written, the old login goes back. If the switch is cut short, the marker stays and the next pass
settles it: the login in the Keychain says which account is live, and only `~/.claude.json` is corrected. If no saved
login matches, Burn changes nothing, stops switching and renewing, and asks you to sign in again.

A login longer than about 1,900 characters is handed to `security` as an argument, as Claude Code itself does, so another
program running as you could see it for that moment. A shorter one goes over standard input.

## Switching Codex

1. Save the outgoing login, then check the target's in a private folder.
2. Replace `~/.codex/auth.json` once, under Codex's own lock, and only if it still holds what Burn saved.

A sign-in you make in Codex meanwhile stays, and the switch stops. Other accounts kept in that file stay too. If a login
in it is newer than Burn's copy, Burn saves it first.

A signed-out Codex can be switched too. An API key, or an account you haven't added to Burn, is never replaced: until you
add that account or sign out, Burn switches nothing and uses no credit for Codex by itself. A credit you order still goes.

Burn switches Codex only when Codex keeps its login in a file. If your setup may use the Keychain, put
`cli_auth_credentials_store = "file"` in `~/.codex/config.toml` and run `codex login`.

## Reset credits

- **One at a time.** Each request is written to `automatic-reset-journal.json` before it is sent, and no other credit on
  that account goes while it may still land.
- **A lost answer** is settled by the next readings: its week shows clearly less use, or the list shows that credit used. For
  Claude, leaving the list is not enough, because a paused credit leaves it too. One refill is one use, so it counts for
  the last request alone. Nothing is sent again by itself. If
  neither shows within ten minutes, Burn decides afresh. It asks for a Claude credit under the same request ID, so it
  can't be spent twice, and at most twice in one week. After that it leaves that credit until the next week or your own
  order. An account's other credits can go once the ten minutes are over.
- **Before Burn uses one by itself**, it reads every account a second time, and goes on only if both readings want the
  same credit and the permission, the switch point, the week and the login still stand.
- **Never in the last minute of a week:** the answer could land on the new one.
- **One computer per set of accounts.** Allow `reset-credits` on one only. Two could each spend a credit for the same
  reason.
- `burn reset codex <email or ID>` uses one now, whatever the permissions say. While an earlier reset on
  that account may still land, only that same credit goes again, after a minute and under the same request ID. Anything
  else says so and sends nothing. It succeeds if no limit is exhausted, and keeps the credit; if no reset could be sent
  it fails and says why.

Claude lists reset credits only for a request that looks like its own command line tool. With `reset-credits` allowed,
Burn's Claude calls send that tool's headers. Without it they say `burn/<version>`, and Claude's credits aren't shown.

## Alerts

These, and no others. They go through the menu bar app, or from the service itself when the app is closed.

- **Claude sign-in needed** (or Codex): once per account, and again only after it worked and broke again.
- **Every account is out**, and until when. **It is back**, once one has room.
- **The plan is used up and paid usage is next**, when Burn may not use paid usage itself but the account in use has it
  turned on at Claude, so work goes on and is charged for. **The plan has room again**, once it does.
- **Paid budget reached:** once a month. It is a warning: nothing is stopped.

## Your other computers

Burn works on its own on each computer. To have several work together, name on each the others it reaches with `ssh`
without a password: `burn config set other_computers studio,mini`. Then:

- **Sign-in alerts show there too.** A computer that is asleep is tried again every half hour, for a day or until the
  account is signed in. Only the alert's ID, its kind, the tool and the sending computer's name are sent.
- **All show the same numbers.** Twice an hour the two tell each other what the other lacks, so both work from one history:
  - The usage each read in the last 35 days: an account's ID, its plan, what it had used and paid, and when. What an
    account had last paid before this month goes too, however old, as the month is counted from it. Antigravity
    names no account, so its readings cross only for weeks both computers read themselves.
  - The tokens logged by hour, tool and model, so what paid use would cost is learned from the work of them all.

  Each passes on what it heard too. So it is enough that one of any two names the other, and two that can't reach each other
  share through a third that reaches both. Each computer has a made-up ID, which says nothing about it, so its work counts
  once however it is heard of. In between, each has its own newest readings, so two can be a reading or so apart. One that
  can't be reached is caught up the next time it can.

What a computer hears is history alone. It switches accounts only by limits it read itself. Nothing else crosses: no login,
email or content. Name only computers that use the same accounts, each signed in on its own.

They need not have the same version. When one can't read what another tells it, the page says which to update, and until
then each shows its own numbers, and may show no cost of paid use. Everything else goes on. A computer not heard from for a week no longer counts, so one you
stop using can count for up to a week more. `burn doctor` notes any that doesn't answer.

## Commands

`burn help` lists them. Every one but `run` takes `--json`, and then prints one JSON object as its last line:

```
{"ok":false,"code":"not_running","message":"Burn's service is not running.","fix":"..."}
```

- `ok`, `code` and `message` are always there. `fix` says what to do when `ok` is false, and `needsPerson: true` marks
  what only a person can do.
- Exit codes: 0 done, 1 failed, 2 bad usage or a setup problem named by `code`, 3 the service is not running or is too old, 4 no answer in time (it may still
  finish), 130 interrupted.
- Any command may answer `bad_usage`, `not_running`, `update_needed`, `no_answer_yet` or `interrupted`.
- `burn status` shows each account's reading. When the service hasn't been heard from for 2 minutes it exits 3 and still
  shows what was last known.
- `burn add claude|codex --existing <ID>` saves a login that is already on this Mac, listed under `found` in `status`.
  Codex can also keep its login in the Keychain, where Burn can't read it: `codexKeychain` then says why and what to do.
- `burn remove claude|codex <account>` moves Burn's saved copy into `set-aside/` and names it in `setAside`. The login in
  use is never touched.

Commands reach the service as files in `~/Library/Application Support/Burn/control`, one account change at a time.
`deny switching` writes the setting, which Burn checks again right before every switch and reset. Sign-ins still work.

## Signing in

`burn add` and `burn reauth` never touch the login in use while you sign in, and usage reading carries on.

1. Burn runs the tool's own sign-in in a private scratch folder and prints its link, never a link to any
   other site.
2. Open the link on any device and sign in. Claude gives you a code to bring back: `burn code --id <id>` reads it at a
   hidden prompt, so it never reaches your shell history or the process list. Codex shows a short code to type on the site.
3. Burn checks which account it was, saves the login, and deletes the scratch folder.

- In a terminal the command waits for you. With `--json`, or with no terminal, it answers at once with `url`, `id` and
  `signInEndsAt`, and `code` finishes it. A sign-in waits 15 minutes.
- For the account in use, or when nobody is signed in to Claude Code, the new login then goes live. For any other account
  nothing else changes.
- `reauth claude` for the account in use is refused while its sign-in still works, except in its last 7 days.
- Signing in to a different account than you named saves nothing on `reauth`. On `add` it adds that account and answers
  `other_account`.
- `code` answers `signed_in`, `partial` (half a code, still waiting), `wrong_code`, `wrong_account`, `other_account`,
  `sign_in_ended`, `not_waiting`, `which_sign_in`, `cancelled`, `workspace_taken` (Burn already holds someone else in that
  Codex workspace, and keeps one person per workspace), or `saved_unchecked` (saved, but Burn couldn't check it: run
  `burn doctor`).
- `burn code --cancel` ends a sign-in. If the code was already taken it finishes, and the answer says so.

## The Claude Code limit hook

`burn hook install` adds one entry to `~/.claude/settings.json`, so Claude Code tells Burn the moment a session hits a
limit. `burn hook remove` takes it out.

- Only Burn's entry under `hooks.StopFailure` changes. Every other key keeps its place and text. An entry you changed
  yourself is left alone.
- The file is saved first as `settings.json.burn-backup-<time>`, readable only by you. Burn never deletes these.
- The hook runs `burn-claude note-limit` from the installed app. It writes a note and nothing else.

## Installing and removing

[INSTALL.md](../INSTALL.md) is the full walk-through.

- `burn setup` puts the app in `~/Applications` and starts two LaunchAgents: `dev.burn.control` and `dev.burn.app`. A
  first setup turns every power off before the service starts.
- It checks that the old service has really stopped before it swaps the app, and puts the old one back if the new one
  isn't healthy. It refuses while Burn is mid-action.
- After `brew upgrade` the service sees the new build, finishes what it is doing and updates itself.
- It keeps to the build you chose last: `burn setup --app <Burn.app>` stays on yours, and plain `burn setup` goes back to
  brew's.
- A folder or a link where a LaunchAgent's file goes is never touched: setup and uninstall name it and stop.
- If `burn uninstall` is cut short, run it again.
