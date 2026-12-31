# Burn Tracker: design

Burn Tracker is a macOS menu bar app. It shows how fast your Claude, Codex and Antigravity plans are being used, and
whether they last until they refill. If you allow it, it also switches accounts, uses reset credits and moves to Claude's
paid extra usage once every plan is empty.

[docs/logic.md](docs/logic.md) holds the rules it decides by, in plain words. This document says how the code is laid out.
[docs/control.md](docs/control.md) says what the service does to your logins, and [docs/settings.md](docs/settings.md)
lists the settings.

## One loop

```
provider reading -> Store -> StateBuilder -> State -> BurnLogic -> Decision -> BurnService acts through Accounts
                                                                           -> report.json -> menu, window, `burn status`
```

- **`BurnLogic` decides.** It is a pure module: it takes a `State` and gives a `Decision`. It reads no clock, file or
  network, so every rule can be tested with numbers alone. Nothing else chooses an account or a credit.
- **`Accounts` carries it out.** It reads the providers and makes a switch or uses a credit safely. It may refuse. It never
  chooses.
- **`BurnService` joins them.** Each pass reads, builds the state, decides, checks again, acts at most once, and writes the
  report. It polls every 5 minutes and reads the settings every minute. When a session hits a limit, it polls as soon
  as a minute has passed since the last poll. A command runs at once.
- **The app only shows.** It reads `report.json` and draws it. It holds no account state and does no sums of its own.

| Module | Holds |
| --- | --- |
| `Sources/BurnLogic` | every rule: account, pace, ideal pace, credits, what 1% and an hour of paid use are worth, the forecast |
| `Sources/BurnAccounts` | logins, provider calls, safe switches and credits |
| `Sources/BurnCore` | the store, the token log reader, the report |
| `Sources/BurnControl` | the service, its commands, setup and doctor |
| `Sources/BurnApp`, `BurnAppSupport` | menu bar, window, sign-in window, alerts, hotkey |
| `Sources/BurnControlCommand` | the `burn` command, and `burn-claude` for the Claude Code limit hook |
| `Sources/BurnProfile` | where the account folder is, and the values a build carries |
| `Sources/ProcessExit` | bounded waits on a child process |
| `web/page` | the page inside the window and the drop-down |
| `web/app` | where the page starts in the app, and the sign-in window |
| `web/samples` | made-up reports the tests and pictures use; the Swift tests write the two JSON files |

## What it trusts

- **A reading counts for 10 minutes.** After that the account is unreadable: shown with its age, never switched to, and
  no reset credit is used on it. A refused login makes it unreadable too, and so does a limit the provider used to send
  and now leaves out. Unreadable never means empty.
- **Only a rise is use.** A meter that dips and comes back has not been used. A new high counts, and so does a confirmed
  refill.
- **A gap stays a gap.** When over 15 minutes pass with no reading, the rise across them is no part of the last hour or of
  what 1% is worth: those count from the first reading back, and the report says so. The last day and week count it, spread
  evenly over the gap. With another computer's work counted, an hour says what 1% is worth only if every account was read all
  through it.
- **Nothing is guessed.** Until Burn has seen enough to know a rate or a cost, it says so.

## Before it acts

1. It reads the accounts again, puts the fresh meters into the same state and decides again. It acts only if the answer is
   the same account in the same way, or the same credit.
2. A switch or credit that is certain to be refused marks that account and the pass decides once more. A passing fault, such
   as a busy lock, marks nothing and waits for the next pass.
3. While a switch is unfinished, nothing is counted, switched, renewed, set up or removed until it is settled.
4. A new sign-in, or a change of accounts, cancels any action decided before it.
5. A credit is written to a journal before it is sent. A lost answer is settled by the next readings and never sent again by
   itself: only a new decision asks, so one can't spend two.

Paid use needs `paid_usage_allowed` to be `true` and the paying account to be enrolled. The monthly budget is a target: it
raises the ideal pace and warns once when passed. It never stops work.

## What it keeps

Everything is on this Mac, in your own Library folder. No login leaves the Mac or reaches a log.

| File in `~/Library/Application Support/Burn/` | What |
| --- | --- |
| `burn.db` | readings, spend and hourly token counts, 35 days (SQLite, one writer) |
| `report.json` | all the menu, window and `burn status` show: one Swift type, version 3 |
| `control/status.json` | the service's heartbeat and the state of each login, for the commands, `doctor` and `setup` |
| `accounts/` | `config.json`, saved logins, the switch marker and the credit journal |

**Each Mac decides on its own.** Percentages come from the provider and cover all your Macs. What 1% is worth is learned
from the Claude Code and Codex logs, priced at list prices: this Mac's own, and the hourly token counts of the others when
`other_computers` names them. Those then share their readings too, so all show the same numbers, but a Mac switches only by
limits it read itself. Burn reads the model, time and token counts from the logs, and never keeps a message.

## Cost

One pass takes under 50 ms and the service stays under 80 MB. Token logs are read every 5 minutes at low
priority, newest first, 32 MB at a time with a rest between. The report is written before any log is read.

## What you see

- **Menu bar:** each tool's mark in its own colour and its last hour's burn in % per hour, in Claude, Codex, Antigravity
  order. The pace now against the ideal pace is one of six levels, idle, low, medium, ideal, over and way over. The
  number is white on green when ideal, on red, bold and ending in `!` when over or way over, and otherwise on grey, the
  same on any wallpaper. An old reading shows `–`, a signed-out tool "Sign in" on red, a tool with nothing left to burn
  when room returns, and one with no pace yet `…`, or one "Learning…" when that is every tool. `menu_bar` set to `dials`
  shows the level on a speed dial instead, with `…` for no reading and a lock for a signed-out tool.
- **Drop-down:** a line per tool with its last hour, what is just right and how this week ends, then only what needs you.
- **Window:** a row per tool, its rates in the left third, led by the last hour, and one chart in the rest. A key swaps
  every chart between the burn rate (% per hour, a 24-hour average, named where its line ends) and the room left, a week
  back and two weeks ahead at that average and at just right. Room left also marks each stretch that is out, in red, or
  on paid credits, striped, with when it starts and how long it lasts, and the row says the total over the two weeks.
  Another swaps the rates for the accounts, the monthly budget if set, reset credits and what an hour of paid use would cost. A third swaps
  light and dark, which otherwise follow the Mac. `config` sets the keys, the chart and the theme; a key's swap holds
  until its setting changes.
- **Alerts:** only those listed in [docs/control.md](docs/control.md#alerts).
- **Style:** no animation that repeats while idle, no blue but Antigravity's own, words only plain, green or red (white
  on those colours in the menu bar), no em dashes in copy.
