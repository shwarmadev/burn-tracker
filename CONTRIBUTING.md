# Contributing

Pull requests are welcome, from people and their agents. [SPEC.md](SPEC.md) says how Burn works and which folder holds
what. Read it first.

## Set up

You need macOS 15.6 or later, Swift 6.2 (Command Line Tools 26) and Node 24.

```sh
(cd web && npm ci --ignore-scripts)
swift build
```

`scripts/build-app.sh` builds `build/Burn.app`, and `burn setup --app build/Burn.app` installs it in place of brew's.
Running `burn setup` again goes back.

## Before you open a pull request

```sh
swift test
(cd web && npm run typecheck && npm test && npm run build)
scripts/public-scan.sh
```

- **One change per pull request**, small enough to read in one sitting. Say what was wrong, then what you changed.
- **Fix the cause.** Write the test that fails first. A retry, delay or guard that hides a bad state is not a fix.
- **Anything people see** needs before and after pictures, in light and dark: `npm run build && npm run shots`
  in `web` draws every state (once: `npx playwright-core install webkit`).
- **Titles** follow `fix(page): ...`, `feat(alerts): ...`, `docs: ...`.

## Rules the code keeps

- **`BurnLogic` decides, and nothing else does.** It has no clock, files or network. A new rule goes there, with tests.
- **The app and the page only show** what is in the service's report.
- **A login is never lost.** Save the new copy before the old one goes, never delete a saved login, and never print one:
  not in a log, an error or a test. Changes to sign-in, switching, saved logins or reset credits get the closest review.
- **Nothing is done without permission.** Switching, reset credits and paid usage each stay off until the person says yes.
- **Test data is made up.** Emails end in `@example.com`. No real account, computer or usage figure goes in a commit.
- **After a logic change,** `UPDATE_GOLDEN=1 swift test --filter PageStatesTests` writes the page's sample reports again.
  Check the difference is the one you meant.

Found a way Burn could lose or leak a login? Report it privately, from the repository's Security tab, not in an issue.
