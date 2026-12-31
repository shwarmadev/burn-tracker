# Settings

Burn keeps its settings in `config.json`, beside your saved logins (`burn paths` names the folder). It reads them at launch
and every minute, so a change takes effect by itself. Change them with `burn` rather than by hand. Every command takes
`--json`.

```sh
burn config list                      # threshold, time_zone, hotkey, menu_bar, chart, theme, page_keys, other_computers and the three *_cli_path keys
burn config set threshold 97          # switch at 97 percent used
burn config set hotkey cmd+shift+b   # or on for Cmd+8, or off
burn config set menu_bar dials        # or numbers
burn config set chart room            # the window opens on the room left; or rate
burn config set theme dark            # the window opens dark; or light, or mac to follow the Mac
burn config set page_keys g,i,t       # G swaps the chart, I shows the details, T swaps light and dark
burn config unset time_zone
burn budget set 500 AUD --usd-per-unit 0.65    # monthly_budget, currency and usd_per_currency in one write
burn budget clear                              # leaves paid usage as it was
burn permissions                               # switching, reset-credits, paid-usage
burn allow switching                           # or deny; also reset-credits and paid-usage
burn allow paid-usage two@example.com          # names the Claude account that pays (email or ID)
```

| Key | Default | What it sets |
| --- | --- | --- |
| `threshold` | `98` | the percent used at which Burn switches, 95 to 99 (below) |
| `hotkey` | `off` | the keys that show and hide the window: `on` for Cmd+8, or your own, like `cmd+shift+b` (below) |
| `menu_bar` | `numbers` | what the menu bar shows for each tool: `numbers` for its burn in % of a week per hour, or `dials` for a speed dial. The app follows a change within two minutes |
| `chart` | `rate` | the chart the window opens on: `rate` for the burn in %/h, or `room` for the room left, last week and two weeks ahead |
| `theme` | `mac` | the window in `light` or `dark`, or as the Mac is with `mac`. The key in the window swaps it until this setting changes, as the chart's does |
| `page_keys` | `c,d,l` | three different letters or digits for the window: the first swaps the chart, the second shows the details, the third swaps light and dark |
| `time_zone` | the Mac's zone | IANA zone for the days and times shown. The budget month is Claude's own billing month: it starts at 00:00 UTC on the 1st, whatever this says |
| `currency` | `USD` | ISO 4217 code money is shown in. Paid use counts when Claude charges in this currency or in US$ |
| `usd_per_currency` | none | US$ per unit of `currency`; needed for any currency but US$ |
| `monthly_budget` | none | Claude paid extra usage a month, in `currency`; without one there is no budget card, and `allow paid-usage` asks for one first. Clearing it does not stop paid use that is already allowed: only `deny paid-usage` does. It is not a spending cap (README) |
| `other_computers` | none | the ssh names of your other computers with Burn, with commas between: each also gets this one's sign-in alerts, and all share their readings and work, so they show the same numbers ([control.md](control.md)) |
| `claude_cli_path`, `codex_cli_path`, `antigravity_cli_path` | found by itself | the exact tool to run (below) |

`currency`, `usd_per_currency` and `monthly_budget` are set together, with `burn budget set`.

`threshold` is the one switch point, for both Claude and Codex. The planned use
never goes above it. Burn ignores the older `five_hour_threshold`, `weekly_threshold` and `codex.thresholds`: they stay
in the file, and `doctor` names them.

`hotkey` takes Cmd or Ctrl with a digit or `f1` to `f20`. Any other key needs one more of `ctrl`, `opt`, `shift` and `cmd`,
so it never takes over a shortcut every app uses, such as Cmd+C. That is a letter, a sign as it is typed with nothing held
(quote it for the shell, as in `'cmd+shift+;'`), or `space`, `left`, `right`, `up`, `down`, `return`, `tab`, `delete`,
`forwarddelete`, `escape`, `home`, `end`, `pageup` or `pagedown`. The number pad has no names. The app follows a change within two minutes.
The menu names the keys beside Open. When it names none, another app holds them: choose others.

## How a change is written

- `config` works on its own list of keys only. It never prints another key, and `set` and `unset` leave every other byte
  of the file as it was.
- A value is checked before the file is written, all in one hold of the config lock. A refused value changes nothing.
- The file is always written 0600. A symlinked `config.json` is written through to its target.
- A key holding the wrong type shows as `(invalid)`, never its value, and Burn reads it as not set: a power is off.
- A file Burn cannot read is different: one that is not a plain UTF-8 JSON object, has a key twice or a number too large
  to hold, or whose account list is broken. Burn then does nothing at all, never changes the file, and every command that
  reads settings answers `config_unreadable`.
- Edits keep an editor's save made while they run: the file is compared as the last step before the rename, and a change
  starts the edit over (3 tries). A save in the instant between that compare and the rename is still replaced.

## Tool paths

A `*_cli_path` must be an absolute path to an executable file that you, root or an admin own, in folders nobody else can
change (never world-writable; group-writable only for group admin or wheel, as Homebrew's are). Burn looks for Claude
and Codex by the same rule and skips any that fails it. A path that fails these checks means no tool, never another one.
Claude and Codex paths take effect after a restart of Burn.

A tool installed with npm is a script that needs `node`. Burn looks for `node` in the folders of the `PATH` it
was started with (for the background service, the system folders), then the tool's own folder, then Homebrew's. It skips
any folder that someone else can change.

## The three powers

All three are off on a new install, and again on a reinstall. An upgrade keeps what you allowed.

| Power | Writes | Needs |
| --- | --- | --- |
| `switching` | `usage_only` false | |
| `reset-credits` | `automatic_resets` and `track_reset_credits` together | switching |
| `paid-usage` | `paid_usage_allowed`, and `claude_paid_fallback_account_uuid` for the account | switching and a budget (`budget set`) |

- **Turning paid usage off.** Only `deny paid-usage` does: it writes `paid_usage_allowed: false` and keeps the paid
  account's ID, so Burn still knows which account bills and leaves it as soon as a plan has room. With none, it stays
  put, says so, and starts no more paid use. Right before a paid switch the service reads `config.json` again under its
  lock, so turning it off during a check still stops it.
- **Who pays.** With no account named, `allow paid-usage` uses the saved one, or the only Claude account in Burn. With
  more than one it asks which (`needs_account`). A saved account that is no longer in Burn does nothing, and is never
  swapped for another unasked. `permissions` names the account that pays.
- **What a missing key means.** Only `paid_usage_allowed: true` allows paid use. Missing is off.
- **Turning switching off.** `deny switching` keeps the other two saved, but they do nothing until switching is allowed
  again. If it lands during an automatic switch, the switch stops right before the live login is written.
- **Taking a power away always works**, even when another setting is broken.
