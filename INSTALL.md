# Install Burn Tracker (for an agent)

You are an agent setting up Burn on the Mac you run on. Your person pasted one line, like this:

> Set up Burn Tracker on this Mac: read INSTALL.md in https://github.com/shwarmadev/burn-tracker and follow it.

Follow the steps in order. Each step gives the command, the answer that means done, and what to do otherwise.
Stop and ask your person only where a step says **Ask**. Anything else you can find out yourself, do.

## Rules

- Never read, print or copy a login, token or Keychain item. Never run `security`, `claude auth login` or
  `codex login` yourself.
- Never edit Burn's files by hand (its data folder, config, LaunchAgents). Use `burn`.
- Never copy anything between Macs. Each Mac is installed and signed in on its own.
- Never use `sudo`. Burn installs for this user only.
- Every `burn` command takes `--json` and prints one JSON object as the last line of stdout, with `ok`, `code`,
  `message`, and `fix` when `ok` is false. `needsPerson: true` means only your person can do the fix: tell them what
  the fix says and wait.
- Run one command at a time and read its answer before the next. Never chain commands (`&&`, `;`, a script).
- Never run `burn remove` except where step 4 allows it, and never `deny`, `allow`, `switch` or `budget set` unless a
  step here says to.

## 1. Requirements

```sh
sw_vers -productVersion
brew --version
```

- **Done:** macOS 15.6 or later, and brew prints a version.
- **An older macOS:** stop and tell your person: "Burn is built on your Mac, and that needs macOS 15.6 or later. Update
  macOS in Software Update, then ask me again."
- **No brew:** **Ask** your person to install Homebrew from https://brew.sh. It asks for their password, so they run it.

Someone must have logged in at this Mac's screen since it started: Burn's service runs only then.

## 2. Install and start

```sh
brew tap shwarmadev/burn-tracker https://github.com/shwarmadev/burn-tracker
brew trust shwarmadev/burn-tracker
brew install shwarmadev/burn-tracker/burn
```

- **Done:** exit 0. Brew builds Burn from its source, which takes a few minutes.
- **`Unknown command: brew trust`:** an older brew, which needs no trust. Go on.
- **Swift or the Command Line Tools are missing or too old:** **Ask** your person to update Apple's Command Line Tools
  (Software Update, or `xcode-select --install` if there are none), then run the same command again. If brew calls them
  too old and Software Update has nothing newer, brew's message gives the commands that replace them. They ask for a
  password, so your person runs them.

Tell your person first: "macOS may ask to let `security` read the Claude Code login. Choose Allow; once is enough.
Always Allow means macOS stops asking for that tool, which is your choice." Then:

```sh
burn setup --json
```

It puts the app in `~/Applications/Burn.app`, starts the service and the menu bar app, waits until they report healthy,
and adds the Claude and Codex logins already on this Mac. That can take a few minutes: let the command finish. If your
tool cuts it off, rerun it: it adds the logins it had not reached. Burn keeps its own saved copy of each. On a new
install every power is off, whatever an earlier one was allowed: Burn only watches.

- **Done:** `installed`. `left` lists what is still to do, each with its command.
- **`upToDate`** or **`upgraded`:** Burn was already here. Nothing changed but the version, so powers that were on stay on;
  go on with step 3.
- **`busy`:** Burn is mid-action. Wait a minute and rerun.
- **Otherwise:** the message says what is true now: nothing changed, or the previous Burn is back. Follow `fix`, then
  rerun.

macOS may show "Background Items Added". Tell your person that is Burn, and that switching it off there stops Burn.

## 3. Check

```sh
burn doctor --json
burn status --json
```

- **Done:** `doctor` has `"ok":true`, or fails only `sign_ins`; `status` lists every login your person uses here.
- **Any other failed check:** each entry in `checks` with `"ok":false` has a `fix`. Do the ones you can, and tell your
  person the ones with `needsPerson`. An entry with `starting` needs only time: wait 30 seconds and rerun.
- **`tools` has no `claude` or `codex`, and your person uses it:** if `command -v claude` finds it, run
  `burn config set claude_cli_path "$(command -v claude)" --json` (or `codex_cli_path` and `codex`), then
  `launchctl kill TERM gui/$(id -u)/dev.burn.control` once `status` shows `"busy":false`. If it is not on the Mac, **Ask**
  before installing it, with the command from the vendor's own install page.
- **`found` still lists a login:** setup could not add it. Run `burn add claude --existing <id> --json` (or `codex`) and
  tell your person what `fix` says if that fails too.

Antigravity has no accounts in Burn: if its command line tool is signed in, Burn shows its quota on its own.

## 4. More accounts, by link and code

**Ask**: "Which other Claude or Codex accounts should Burn watch?" None: go to step 5.

What happens to a new account differs by provider. Tell your person before the sign-in:

- **Claude:** if Claude Code is signed out on this Mac, the new account can become the one in use, and Claude Code is
  then signed in to it. Otherwise it is a standby.
- **Codex:** the new account is a standby, even when Codex is signed out on this Mac. Codex stays as it is.

For each account, one at a time:

**Ask** for the account's email, and always pass it, so Burn can tell whether the right account signed in:

```sh
burn add claude '<email>' --json     # or codex
```

- **Done (for now):** `"code":"waiting_for_code"` with a `url`. Send your person the link and say: "Open this link on
  any device and sign in to <the account>. Use a private window, or sign out of other accounts first, because the
  site signs in whichever account the browser already holds." The sign-in waits until `signInEndsAt` (15 minutes).
- **Claude:** the site shows a code. **Ask** your person to paste the whole code back to you, then:

  ```sh
  printf '%s\n' '<the code>' | burn code --json
  ```

- **Codex:** the answer also has `userCode`. Give it to your person to type on the site, then wait for the result:

  ```sh
  burn code --json < /dev/null
  ```

`code` waits until your person finishes, up to 16 minutes. If your tool cuts it off, or it answers `no_answer_yet`, run
the same `code` command again. Never run `add` again while a sign-in waits.

- **`waiting_for_browser`** (Codex): device sign-in is off for that account, so Codex opened its sign-in in the browser
  on this Mac. Tell your person to finish it there, then run `burn code --json < /dev/null`.
- **`busy`** (from `add`): not a failure. If another sign-in is still waiting, finish it or end it with
  `burn code --cancel --json`. It answers `cancelled` only if nothing was saved; read any other answer as an
  answer from `code`, below. If no sign-in is waiting, a switch is running: wait a minute and run `add` again.

Answers from `code`. Each one that saved a login has `account` (`provider`, `email`, `id`, `active`,
`alreadySaved`). Decide only from the fields in that answer, never from `status` or from memory: `status` can lag
behind a sign-in, so a saved account may not show there yet. A missing `alreadySaved` or `active` counts as `true`.

- **Done:** `"code":"signed_in"`. `account.active` `true` means it is now the account in use and Claude Code on this
  Mac is signed in to it; `false` means it is a standby and the account in use was not touched. `account.alreadySaved`
  `true` means Burn already had it and its sign-in was refreshed. Tell your person which.
- **`saved_unchecked`** (`"ok":false`) and `account.email` is the one you asked for: the login was saved, but Burn could
  not check it yet. Keep it, do not add it again, and run `burn doctor --json`.
- **`other_account`**, or **`saved_unchecked`** with another email than you asked for (`"ok":false`): the wrong account
  was saved. `account` is who signed in, `asked` is the email you passed. Never carry on without saying so. Then:
  - **Only if this answer has `"alreadySaved":false` and `"active":false`:** say "That signed in <account.email>, not
    <asked>, and Burn added it as a standby." **Ask** whether to keep it. Only on a clear no:
    `burn remove claude|codex <account.id> --json`.
  - **Any other case** (`alreadySaved` true or missing, or `active` true or missing): never offer to remove it. Leave
    it, and tell your person: "That signed in <account.email>, which Burn already had or which is now in use. Its
    sign-in was refreshed and nothing was removed."
  - **If `active` is `true`** (Claude, first login on a signed-out Mac): also say plainly "Claude Code itself is now
    signed in as <account.email>. Removing it from Burn would not change that." The fix is to add <asked>, then
    switch to it, but Burn refuses every switch while switching is off. So note it and come back in step 5: only if
    your person allows switching there, run `burn switch claude <asked> --json` after `allow switching`
    answered `allowed` or `already`. If they do not, tell them Claude Code stays signed in as <account.email> until
    they sign it in to <asked> themselves.

  Then follow `fix` and start <asked> again with `add`, in a private window.
- **`partial`:** only part of the code arrived. Tell your person: "That is only part of the code. Copy all of it,
  including the # in the middle." The sign-in keeps waiting; run `code` again with the whole code.
- **`sign_in_ended`, `cancelled`, `wrong_code` or `not_waiting`:** nothing changed. Start that account again with `add`.
- **`wrong_account`** (only from `reauth`): another account signed in and nothing was saved. Run `reauth` again, in a
  private window.
- **`which_sign_in`:** more than one is open. Rerun with `--id <the id from your add answer>`.
- **Anything else:** tell your person what `fix` says, and run `burn doctor --json`.

Check: `burn status --json` lists every account.

## 5. Powers

If step 2 answered `installed`, Burn only watches: no switches, resets or paid usage. It still renews saved logins that are
about to expire, as README.md's security notes say. Ask these first, then turn on only what got a yes.

If Burn was already here, `burn permissions --json` says which powers are on. Tell your person, ask only about those that
are off, and turn one off (`burn deny`) only if they say so.

If switching is off but reset credits or paid usage says `allowed`, that yes was saved earlier and would come back on
with switching. Once your person says yes to switching, `burn deny` each of those first, then ask its question below as
if it were new.

1. **Ask** in these words:

   > "May Burn switch accounts for you when one runs low? OpenAI's and Anthropic's terms forbid getting around usage
   > limits, and switching accounts to keep working past a limit can break those terms. Until you say yes, Burn only
   > watches (it still renews saved logins so they keep working)."

   **No, unsure, or no answer:** do not ask 2 or 3. Tell your person: "Reset credits and paid usage both work through
   switching, so they stay off too." Go to step 6.
2. **Ask**: "May Burn also use your reset credits by itself, when one gets you the most? Its background service decides,
   and a used credit can't be taken back." With the same accounts on more than one Mac, **Ask** which one Mac may do
   this, and leave it off on the others, so two Macs never spend a credit each.
3. **Ask**: "Burn can also use paid extra usage on a Claude account when every Claude plan is empty. You choose a monthly
   budget. It is a target, not a cap: Burn warns once when it is reached and stops nothing, so Claude can bill past it.
   For a hard limit, set one with Anthropic. Do you want that? If so, how much a month, in which currency?"

### Turn on what got a yes

Switching first, since the other two need it:

```sh
burn allow switching --json
```

Reset credits, only if question 2 was yes:

```sh
burn allow reset-credits --json
```

Each `allow` must answer `allowed` or `already`. Anything else: stop, follow `fix`, and do not run the next one.

Paid usage, only if question 3 was yes. Three commands, each only after the one before answered as shown:

1. `burn budget set <amount> <CUR> --json` must answer `set`. A reinstall may still have an old budget, and
   any other answer leaves that old budget in place, so never go on without `set`:
   - **`needs_rate` or `bad_rate`:** look up today's rate yourself (US dollars per one unit of the currency), a
     number above 0, rerun with `--usd-per-unit <rate>`, and tell your person which rate you used.
   - **`bad_amount` or `bad_currency`:** ask again for a number above 0 and a three letter currency code.
   - **Otherwise:** follow `fix`; paid usage stays off.
2. `burn budget --json` must read back the amount and currency your person said. If not, stop: tell your
   person, and leave paid usage off. For a currency other than USD, **Ask**: "Burn will treat the budget as
   US$<budget.usd> a month, at US$<budget.usdPerUnit> per <CUR>. Is that right?" On no, ask for the rate to use, rerun
   step 1 with it, and ask again. Never go on without a yes.
3. **Ask** which Claude account pays (from `status`), even if there is only one: that account is billed. Then
   `burn allow paid-usage '<email>' --json` must answer `allowed` or `already`.
   - **`needs_switching`:** switching is not on; paid usage stays off. Go back to `allow switching`.
   - **Otherwise:** follow `fix`; paid usage stays off.

- **Done:** `burn permissions --json` shows allowed exactly what got a yes, and nothing else.

## 6. Limit hook (optional)

Without it, Burn learns that a Claude account hit its limit only at its next poll. **Ask**: "May I add Burn's limit
hook to Claude Code's settings, so Burn hears at once when an account hits its limit? Burn backs up the settings
first and adds only its own entry." No: skip this step. Burn still works, and `doctor` shows the missing hook as an
optional note, not a failure. Yes:

```sh
burn hook install --json
```

- **Done:** `installed` or `already`.
- **`hooks_disabled`:** the hook was added, but Claude Code's settings turn every hook off, so it never runs. Tell your
  person what `fix` says; change that setting only if they say yes.
- **`settings_unreadable`:** Claude Code's settings file is not valid JSON. Tell your person; change nothing.
- **Otherwise:** the hook was not added. Tell your person what `fix` says, and carry on without it.

## 7. Keyboard shortcut

**Ask**: "Want a keyboard shortcut that opens Burn from anywhere? I'd use Cmd+8, or tell me the keys you'd like. You can
ask me to change it any time." No: skip this step.

```sh
burn config set hotkey on --json
```

For other keys, put them in place of `on`, like `cmd+shift+b`.

- **Done:** `set`. Within two minutes the keys show beside Open in Burn's menu. If they don't, another app holds them: ask
  your person for others.
- **`bad_value`:** those keys would get in the way of other apps. Tell your person what is allowed and ask again.

## 8. Other computers

**Ask**: "How many computers do you use these accounts on? Burn should be on each. Then they all
show the same numbers, and the one you're using tells you when an account needs a sign-in." Only this one: go to step 9.

**Install it on each of the others.** Tell your person to give the line they pasted to you to an agent on that Mac. Each
Mac needs its own sign-in to each account it should switch to: a login changes whenever it renews, so two Macs sharing one
would sign each other out. Burn runs only on Macs for now.

**Then link them.** **Ask** what `ssh` calls each of the others, and try each name:

```sh
ssh -o BatchMode=yes '<name>' true
```

- **Exit 0:** this Mac reaches it.
- **Otherwise:** it can't without a password. Leave that one out here, and do not change `ssh` or the network by
  yourself. Tell your person: "To show the same numbers it is enough that one of the two reaches the other. For sign-in alerts,
  each needs to reach the other." **Ask** whether they want a key set up.

Name all those it reaches, with commas between and no spaces:

```sh
burn config set other_computers '<name>,<name>' --json
```

Do the same on each of the others, or have the agent there do it.

- **Done:** `set`. They tell each other every half hour, and the first time one may have nothing to say yet, so go on to
  step 9. Once Burn has run on all of them for an hour, `burn doctor --json` has no `note` for `other_computers`. If it
  still has one, its `fix` says what to try.

## 9. Finish

```sh
burn doctor --json
```

- **Done:** `"ok":true`. Tell your person, in plain words: which accounts Burn watches, which powers are on and off, the
  budget if any, whether the hook is on, and that `brew upgrade` updates Burn. To look, click Burn in the menu bar,
  or press the shortcut from step 7.
- **Otherwise:** follow each `fix` as in step 3.

Day to day use is in [AGENTS.md](AGENTS.md).
