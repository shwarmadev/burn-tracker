import BurnAccounts
import BurnCore
import Foundation

/// Builds the service on this Mac's real logins, files and tools, and runs it. The only place that names them.
@MainActor
public enum ServiceHost {
    private static var term: DispatchSourceSignal?

    /// The exit code. On a failure launchd starts it again a minute later.
    public static func run(composition: ControlComposition) async -> Int32 {
        let app = AppPaths(), folder = ControlFolder()
        if let refusal = ServiceAccountFolder.prepare(folder: folder) {
            return refuse(refusal)
        }
        let ops = composition.controlExtension(app)
        let environment = ProcessInfo.processInfo.environment, store = ConfigurationStore(path: app.configuration)
        let settings = try? store.load()
        let directories = AntigravityBinaryLocator.trustedDirectories(home: app.home)
        let antigravity = { @Sendable in AntigravityBinaryLocator.locate(configured: $0, directories: directories) }
        let codexCLI = ConfiguredBinary.locate(.codex, settings, home: app.home, environment: environment)
        let codexAPI = codexCLI.map { CodexAppServerClient(binary: $0) }
        let claudeCLI = ConfiguredBinary.locate(.claude, settings, home: app.home, environment: environment)
        let claudeAPI = ClaudeAPIClient(), credentials = SecurityCLIClaudeCredentialStore(account: NSUserName())
        let codexVault = CodexCredentialVault(directory: app.codexCredentials)
        let sleepHold = MacPower.hold()
        let logins = SavedLogins(
            app: app, credentials: credentials, claudeAPI: claudeAPI, codexVault: codexVault, codexAPI: codexAPI,
            tools: ["claude": claudeCLI, "codex": codexCLI, "antigravity": antigravity(settings?.antigravityCLIPath)]
                .compactMapValues(\.self),
            credentialChanges: ops.credentialChanges,
            processes: LiveCodexProcessReader(), sleepHold: sleepHold)
        let codex: any CodexAccountServicing = codexAPI.map {
            CodexAccountService(vault: codexVault, api: $0, configurationStore: store, baseHome: app.codexHome,
                                cachePath: app.nativeCodexCache,
                                credentialChanges: logins.switches.recorder(wrapping: ops.credentialChanges),
                                checkHomes: app.codexCheckHomes, sleepHold: sleepHold)
        } ?? MissingCodexService()
        let held = ops.codexSwitchHeld
        let claude = ClaudeAccountService(
            vault: logins.claudeVault, sharedCredentials: credentials, api: claudeAPI, statePath: app.claudeState,
            cachePath: app.nativeClaudeCache, lockPath: app.claudeSwitchLock, journalPath: app.claudeSwitchJournal,
            sessionSignal: ClaudeCredentialsFileSignal(configDirectory: app.claudeConfig), sleepHold: sleepHold)
        let accounts = LiveAccounts(
            store: store, claude: claude,
            claudeSwitcher: logins.claude, codex: codex, blockNotes: logins.blockNotes, switchLog: logins.switchLog,
            unfinishedMarker: app.claudeSwitchJournal,
            credits: .live(directory: app.support, claude: claude, codex: codex, store: store),
            antigravity: { antigravity($0).map { AntigravityCLIClient(binary: $0) } },
            mayWriteLive: { $0 != .codex || !held() })
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let other = OtherComputer(executable: executable.path, home: app.home.path), paths = BurnPaths(home: app.home)
        let alerts = ServiceAlerts(
            folder: folder, accounts: accounts,
            delivery: AlertDelivery(
                file: folder.alerts,
                // One it can't read is no app: osascript still reaches the person.
                appRunning: { (try? ApplicationLock.isHeld(at: paths.menuLock)) == true },
                appState: { AppAlertRecord.read(paths.appAlerts) },
                script: { await ControlNotification.post(title: $0.title, body: $0.body) }),
            relay: AlertRelay(send: AlertRelay.through(other), file: folder.relay))
        let service = BurnService(
            paths: paths, app: app, accounts: accounts, logins: logins,
            updater: SetupUpdater(setup: Setup(home: app.home, candidate: SetupCommand.bundle(of: executable),
                                               launchd: Launchctl(), machine: Mac())),
            folder: folder, ops: ops, clock: SystemClock(),
            logRoots: app.logs,
            askHours: SharedHours.ask(other), askReadings: SharedReadings.ask(other)
        ) { await alerts.check($0, $1, target: $2, settings: $3, now: Date()) }
        stopOnTerm(service, alerts)
        let beside: @Sendable () async -> Void = {
            let watcher = ClaudeBlockNoteWatcher(path: app.claudeBlockNotes) {
                await service.trigger(.claude)
            }
            await watcher.start()
            while !Task.isCancelled, await !service.stopping {
                await service.show(alerts.deliver())
                try? await Task.sleep(for: .seconds(1))
            }
        }
        do { try await service.run(beside: beside) } catch ApplicationLockError.alreadyRunning {
            return refuse("another Burn is running.")
        } catch {
            return refuse("\(app.applicationLock.path) could not be locked: \(error.localizedDescription).")
        }
        return 0
    }

    private static func refuse(_ why: String) -> Int32 {
        FileHandle.standardError.write(Data("Burn's service could not start: \(why)\n".utf8))
        return 1
    }

    /// launchd stops the service with SIGTERM. A second one waits on the same stop.
    private static func stopOnTerm(_ service: BurnService, _ alerts: ServiceAlerts) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Task { @MainActor in
                await service.stop()
                alerts.stop()
                exit(0)
            }
        }
        source.resume()
        term = source
    }
}
