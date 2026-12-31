import BurnCore
import BurnLogic
import Foundation
import os

/// `Accounts` over today's services. The services keep how a login is written, journalled and rolled back; this
/// adds the checks every automatic act makes and turns their answers into readings and results.
public final class LiveAccounts: Accounts {
    private let store: ConfigurationStore
    private let claude: any ClaudeAccountServicing
    private let claudeSwitcher: any ClaudeSwitching
    private let codex: any CodexAccountServicing
    private let blockNotes: ClaudeBlockNotesFile, switchLog: ClaudeSwitchLog
    /// There while a Claude switch is unfinished (`ClaudeUnfinishedSwitch`); only its presence counts.
    private let unfinishedMarker: URL
    private let credits: CreditSender
    /// The Antigravity command line at the configured path, looked up on each poll; nil when there is none.
    private let antigravity: AntigravityUsageLocator
    /// The owner's hold, asked right before every live write. False writes nothing.
    private let mayWriteLive: @Sendable (Tool) -> Bool
    private let clock: @Sendable () -> Date
    private struct State {
        var generation = 0, enrolled: Set<String>?, last = LastRead(), stopped = false
        /// When `last` was asked for.
        var claudeAt = Date.distantPast, codexAt = Date.distantPast
        /// Claude's as of `claudeAt`.
        var refills = ClaudeRefills()
        /// Claude limit notes ended by an answer asked for after they were written.
        var ended: Set<ClaudeBlockNote> = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let antigravityGroups = OSAllocatedUnfairLock(initialState: [AntigravityGroup]())
    private var journal: URL { credits.directory.appending(path: ResetJournal.file) }

    public init(store: ConfigurationStore, claude: any ClaudeAccountServicing, claudeSwitcher: any ClaudeSwitching,
                codex: any CodexAccountServicing, blockNotes: ClaudeBlockNotesFile, switchLog: ClaudeSwitchLog,
                unfinishedMarker: URL, credits: CreditSender, antigravity: @escaping AntigravityUsageLocator = { _ in nil },
                mayWriteLive: @escaping @Sendable (Tool) -> Bool,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.claude = claude
        self.claudeSwitcher = claudeSwitcher
        self.codex = codex
        self.blockNotes = blockNotes
        self.switchLog = switchLog
        self.unfinishedMarker = unfinishedMarker
        self.credits = credits
        self.antigravity = antigravity
        self.mayWriteLive = mayWriteLive
        self.clock = clock
    }

    public var generation: Int { state.withLock { $0.generation } }

    /// Takes in the accounts enrolled now, so the next poll doesn't find the same change again.
    public func signInSaved() {
        let configuration = try? store.load()
        state.withLock {
            if let configuration { $0.enrolled = Self.enrolled(configuration) }
            $0.generation += 1
        }
    }

    public func stop() { state.withLock { $0.stopped = true } }
    public var lastRead: LastRead { state.withLock { $0.last } }

    // MARK: Reading

    public func poll(_ tool: Tool) async -> Poll? {
        if tool == .claude { await claudeSwitcher.tellSessionsIfPending() }
        return await read(tool, accounts: nil)
    }

    private func read(_ tool: Tool, accounts wanted: Set<String>?) async -> Poll? {
        let now = clock()
        guard let configuration = try? store.load() else { return nil }
        state.withLock { Self.note(configuration, in: &$0) }
        func keep(_ id: String) -> Bool { wanted?.contains(id.lowercased()) ?? true }
        switch tool {
        case .claude:
            let noted = blockNotes.notes()
            let all = await claude.accounts(configuration: configuration, now: now)
            // After the read: this answer may be the first since a refill.
            let refills = ClaudeRefills(directory: credits.directory, now: now) { id in
                all.first { Self.same($0.accountUUID, id) }.flatMap { CreditListing($0, at: now) }
            }
            state.withLock {
                ($0.last.claude, $0.claudeAt, $0.refills) = (all, now, refills)
                $0.ended = $0.ended.filter { $0.resetsAt > now }.union(noted.filter { Self.showsRoom(all, for: $0) })
            }
            let blocks = standing(now)
            let active = all.first(where: \.isActive)?.accountUUID
            let usage = refills.unknownUntilRead(Self.once(all.filter { keep($0.accountUUID) }, \.accountUUID))
            return Poll(at: now, readings: usage.map { usage in
                let credits = usage.freshness == .fresh ? usage.resetGrants?.compactMap(ResetCredit.init) : nil
                return Self.reading(usage, blocks: blocks, budget: configuration.paidBudget, now: now,
                                    credits: Self.facts(.claude, usage.accountUUID.lowercased(), credits,
                                                        except: wanted == nil ? tried(usage) : [],
                                                        full: Self.refusesWeek(usage, blocks)))
            }, active: active?.lowercased(), settling: settling(.claude, usage.map { $0.accountUUID.lowercased() }, now))
        case .codex:
            let all = await codex.accounts(configuration: configuration, now: now)
            state.withLock { ($0.last.codex, $0.codexAt) = (all, now) }
            let usage = Self.once(all.filter { keep($0.accountID) }, \.accountID)
            return Poll(at: now, readings: usage.map { usage in
                let credits = usage.freshness == .fresh ? Self.codexCredits(usage) : nil
                return Self.reading(usage, now: now, credits: Self.facts(.codex, usage.accountID, credits))
            }, active: all.first { $0.isActive && !$0.needsSignIn }?.accountID,
               isLoginUnknown: codex.isLoginUnknown(among: configuration.codexProfiles),
               settling: settling(.codex, usage.map(\.accountID), now))
        case .antigravity:
            guard let reader = antigravity(configuration.antigravityCLIPath) else {
                antigravityGroups.withLock { $0 = [] }
                return Poll(at: now, readings: [], active: nil)
            }
            let groups = try? await reader.read()
            if let groups { antigravityGroups.withLock { $0 = groups } }
            // A failed read names the last groups, none of them fresh, as a failed account read does.
            return Poll(at: now, readings: antigravityGroups.withLock { $0 }.map {
                Self.reading($0, at: groups == nil ? .distantPast : now)
            }, active: nil)
        }
    }

    /// The Claude limit notes that still hold. A refill since, a person's choice of the account since, or Claude showing
    /// room in that limit since ends one for good. Nothing has to be cleared, so no lost write brings a note back.
    private func standing(_ now: Date) -> [ClaudeAccountBlock] {
        let (refills, ended) = state.withLock { ($0.refills, $0.ended) }
        return ClaudeBlockNotesFile.blocks(from: blockNotes.notes().filter { !ended.contains($0) }, now: now).filter {
            !refills.void($0) && !switchLog.chosenByHand($0.accountUUID, since: $0.observedAt)
        }
    }

    /// Whether a fresh answer shows the limit a note names well short of full. A refill can come from another computer,
    /// from Claude itself or as a gift, and the answer is all Burn sees of it. Claude's figure can stop just short of 100
    /// while it turns work away, never as far as 90. A guessed limit can be any of them, and the answer leaves out the
    /// other limits a note can name, so nothing here ends those.
    private static func showsRoom(_ accounts: [ClaudeAccountUsage], for note: ClaudeBlockNote) -> Bool {
        guard note.resetsAtSource == .transcript, let account = accounts.first(where: { same($0.accountUUID, note.accountUUID) }),
              account.freshness == .fresh else { return false }
        let window = switch note.limitType {
        case .fiveHour: account.fiveHour
        case .sevenDay: account.weekly
        default: UsageWindow?.none
        }
        return window.map { $0.utilization < 90 } ?? false
    }

    private static func reading(_ group: AntigravityGroup, at: Date) -> Reading {
        let windows = [(Window.fiveHour, 300, group.fiveHour), (Window.week, 10_080, group.weekly)].compactMap { name, minutes, window in
            window.flatMap { seen in
                seen.resetsAt.map { Window(name: name, minutes: minutes, used: seen.utilization, ends: $0) }
            }
        }
        return Reading(account: group.name, email: nil, at: at, windows: windows, login: .ok, bills: false,
                       paid: nil, refusal: nil, credits: nil)
    }

    /// An account added or removed raises the generation, as a sign-in does.
    private static func note(_ configuration: BurnConfiguration, in state: inout State) {
        let enrolled = enrolled(configuration)
        if let seen = state.enrolled, seen != enrolled { state.generation += 1 }
        state.enrolled = enrolled
    }

    private static func enrolled(_ configuration: BurnConfiguration) -> Set<String> {
        Set(configuration.claudeProfiles.map { "claude:" + $0.accountUUID.lowercased() }
            + configuration.codexProfiles.map { "codex:" + $0.accountID })
    }

    /// Asked right before each automatic live write and each credit, with config.json read under its lock: false once
    /// the service is closing or `basis` no longer holds; nil for a credit a person ordered, which rests on no pass.
    private func mayAct(on basis: Basis?) -> @Sendable (BurnConfiguration) -> Bool {
        let state = state, clock = clock
        return { current in
            state.withLock {
                Self.note(current, in: &$0)
                guard !$0.stopped else { return false }
                guard let basis else { return true }
                return basis.generation == $0.generation && basis.switchPoint == current.threshold
                    && basis.until ?? .distantFuture > clock()
            }
        }
    }

    /// Claude turns work away for the whole week, though its exact figure can stop just short of 100: a grant that needs a
    /// full week works.
    private static func refusesWeek(_ usage: ClaudeAccountUsage, _ blocks: [ClaudeAccountBlock]) -> Bool {
        (usage.weekly?.utilization ?? 0) > 99
            && blocks.contains { same($0.accountUUID, usage.accountUUID) && $0.limitType == .sevenDay }
    }

    /// Two enrolled profiles with one account id are one account.
    private static func once<T>(_ usage: [T], _ id: (T) -> String) -> [T] {
        var seen = Set<String>()
        return usage.filter { seen.insert(id($0).lowercased()).inserted }
    }

    /// A window with no reset time ends one length from now at the latest: a whole one not started yet, or a limit that
    /// still stops work. A week in use is left out instead, as a made-up end would plan it.
    private static func windows(_ windows: [(String, Int, UsageWindow?)], now: Date) -> [Window] {
        windows.compactMap { name, minutes, window in
            guard let window, let ends = window.resetsAt
                ?? (window.utilization == 0 || name != Window.week ? now.addingTimeInterval(Double(minutes) * 60) : nil)
            else { return nil }
            return Window(name: name, minutes: minutes, used: window.utilization, ends: ends)
        }
    }

    static func reading(_ usage: ClaudeAccountUsage, blocks: [ClaudeAccountBlock], budget: PaidBudget?, now: Date,
                        credits: [CreditFact]? = nil) -> Reading {
        let windows = windows([(Window.fiveHour, 300, usage.fiveHour), (Window.week, 10_080, usage.weekly),
                               ("fable", 10_080, usage.fable)], now: now)
        let note = blocks.filter { same($0.accountUUID, usage.accountUUID) }
            .max { $0.resetsAt < $1.resetsAt }
        // Only what this answer said: a spend kept from an older answer is not this one's, and "don't know" counts
        // as billing.
        let fresh = usage.freshness == .fresh
        let spend = usage.spend.flatMap { fresh && $0.readAt == now ? $0 : nil }
        let bills = fresh && (usage.spend == nil || spend != nil) ? usage.bills : nil
        // An answer that paid use is off is kept whatever its amount, which then may be no amount at all.
        let paid = spend.flatMap { spend in
            !spend.isValid ? nil : PaidBudget.usd(per: spend.currency, budget).map {
                Paid(spend.usedMinor / pow(10, Double(spend.decimals)), currency: spend.currency, usdPerUnit: $0)
            }
        }
        let needsTopUp = fresh && usage.paidUsageOffReason == ClaudeAccountUsage.outOfCredits && spend?.isAtLimit != true
        let limit = paid == nil ? nil : spend.flatMap { spend in
            spend.enabled || needsTopUp ? spend.limitMinor.map { $0 / pow(10, Double(spend.decimals)) } : nil
        }
        return Reading(account: usage.accountUUID.lowercased(), email: usage.email, at: fresh ? now : .distantPast,
                       windows: windows, login: usage.needsSignIn ? .rejected : .ok, bills: bills, paid: paid, limit: limit,
                       paidOffReason: fresh ? usage.paidUsageOffReason : nil,
                       needsTopUp: needsTopUp,
                       refusal: note.map { Refusal(source: .note, until: $0.resetsAt) }, credits: credits,
                       plan: usage.plan)
    }

    static func reading(_ usage: CodexAccountUsage, now: Date, credits: [CreditFact]? = nil) -> Reading {
        // A short limit of another length is its own window: a full 15 minutes stops work as surely as five hours.
        let short = usage.shortMinutes.map { $0 == 300 ? Window.fiveHour : "short" } ?? Window.fiveHour
        let windows = windows([(short, usage.shortMinutes ?? 300, usage.shortWindow), (Window.week, 10_080, usage.weekly)],
                              now: now)
        // One kept from an earlier answer that isn't before now was stamped before the clock was put back.
        let at = usage.freshness == .fresh ? now : usage.readAt.flatMap { $0 < now ? $0 : nil } ?? .distantPast
        // A saved plan may be out of date: only the one Codex named with this reading counts.
        let plan = usage.freshness == .fresh && usage.plan != "unknown" ? usage.plan : nil
        // Codex plans stop at their limit: nothing past them is charged.
        return Reading(account: usage.accountID, email: usage.email, at: at, windows: windows,
                       login: usage.needsSignIn ? .rejected : .ok, bills: false,
                       paid: nil, refusal: nil, credits: credits, plan: plan)
    }

    /// More uses than this on one account can't be used up before they expire, whatever a provider says it gave.
    private static let mostCredits = 50

    /// One account's credits, one fact per use, the soonest to expire first. Nil when its answer named none: omitted
    /// proves nothing, unlike empty.
    private static func facts(_ tool: Tool, _ account: String, _ credits: [ResetCredit]?,
                              except tried: [String?] = [], full: Bool = false) -> [CreditFact]? {
        guard let credits else { return nil }
        // Counted apart, so uses that can't go now never crowd out one that can.
        func uses(usable: Bool) -> [CreditFact] {
            let mine = credits.filter { $0.left > 0 && ($0.usableNow && !tried.contains($0.id)) == usable }
            return Array(mine.sorted { $0.expires < $1.expires }.lazy.flatMap { credit in
                (1...credit.left).lazy.map { use in
                    CreditFact(id: CreditFact.id(account, grant: credit.id, expires: credit.expires, use: use),
                               account: account, grant: credit.id, kind: tool == .claude ? .refill : .newWeek,
                               expires: credit.expires, needsFull: credit.needsFull && !full, usable: usable)
                }
            }.prefix(mostCredits))
        }
        return (uses(usable: true) + uses(usable: false)).sorted { ($0.expires, $0.id) < ($1.expires, $1.id) }
    }

    private func settling(_ tool: Tool, _ accounts: [String], _ now: Date) -> Set<String> {
        Set(accounts.filter {
            ResetJournal.attemptOpen(tool, account: $0, journal: journal, now: now)
        })
    }

    /// Codex names a count and one expiry per credit; credits sharing an expiry are one with more left.
    private static func codexCredits(_ account: CodexAccountUsage) -> [ResetCredit]? {
        guard let count = account.availableResetCredits else { return nil }
        guard count > 0 else { return [] }
        guard let expiries = account.resetCreditExpiries, expiries.count == count else { return nil }
        return Dictionary(grouping: expiries) { $0 }.sorted { $0.key < $1.key }.map { expires, same in
            ResetCredit(expires: expires, left: same.count)
        }
    }

    /// Grants asked for twice this week with no clear answer: the loop goes on without them until the next, a person
    /// need not.
    private func tried(_ usage: ClaudeAccountUsage) -> [String?] {
        guard let journal = try? ResetJournal.load(journal) else { return [] }
        return CreditAttempt.unresolved(in: journal, .claude, usage.accountUUID).map(\.entry).filter {
            $0.lastAttempt > $0.started && $0.decided(onWeekEnding: usage.weekly?.resetsAt)
        }.map(\.creditID)
    }

    // MARK: Switching

    public func unfinishedSwitch(_ tool: Tool) -> Bool {
        tool == .claude && FileManager.default.fileExists(atPath: unfinishedMarker.path)
    }

    public func recover(_ tool: Tool) async {
        guard tool == .claude, unfinishedSwitch(.claude), let configuration = try? store.load() else { return }
        try? await claudeSwitcher.recover(enrolledProfiles: configuration.claudeProfiles)
    }

    public func switchTo(_ account: String, tool: Tool, mode: Mode, expectActive: String?,
                         basis: Basis) async -> ActResult {
        guard basis.generation == generation else { return .notNow("a sign-in or enrolment changed since the readings") }
        guard !unfinishedSwitch(tool) else { return .notNow("a switch is unfinished") }
        guard let configuration = try? store.load() else { return .notNow("config.json can't be read") }
        guard !configuration.usageOnly else { return .notNow("switching is off") }
        let result: ActResult
        switch tool {
        case .claude:
            if mode == .paid, Self.claudeCreditOpen(configuration, journal: journal, now: clock()) {
                return .notNow("a credit attempt is settling")
            }
            result = await switchClaude(account, mode: mode, expectActive: expectActive, configuration: configuration,
                                        mayAct: mayAct(on: basis))
        case .codex:
            result = await switchCodex(account, expectActive: expectActive, configuration: configuration,
                                       mayAct: mayAct(on: basis))
        case .antigravity:
            return .notNow("Antigravity has no accounts to switch")
        }
        if result == .done { switched(to: account, tool) }
        return result
    }

    /// The last read names the account now in use in the same step the generation moves.
    private func switched(to account: String, _ tool: Tool) {
        state.withLock {
            $0.generation += 1
            for index in ($0.last.claude ?? []).indices where tool == .claude {
                $0.last.claude![index].isActive = Self.same($0.last.claude![index].accountUUID, account)
            }
            for index in ($0.last.codex ?? []).indices where tool == .codex {
                $0.last.codex![index].isActive = $0.last.codex![index].accountID == account
            }
        }
    }

    private func switchClaude(_ account: String, mode: Mode, expectActive: String?, configuration: BurnConfiguration,
                              mayAct: @escaping @Sendable (BurnConfiguration) -> Bool) async -> ActResult {
        guard let target = configuration.claudeProfiles.first(where: { Self.same($0.accountUUID, account) }) else {
            return .notNow("not enrolled")
        }
        let store = store, mayWriteLive = mayWriteLive, payer = configuration.claudePaidFallbackAccountUUID
        let journal = journal, clock = clock
        let known = lastRead.claude?.first { Self.same($0.accountUUID, target.accountUUID) }
        // The service asks this last, with no await before the live write: config.json read under its lock, the limit
        // notes and the clock as they are then, and the target's answer this switch read.
        let check: @Sendable (ClaudeUsageSnapshot?) -> Bool = { [self] answer in
            guard mayWriteLive(.claude), let current = try? store.loadLocked(), mayAct(current), !current.usageOnly,
                  Self.same(current.claudePaidFallbackAccountUUID ?? "", payer ?? "") else { return false }
            let now = clock(), isPayer = Self.same(payer ?? "", target.accountUUID)
            return Self.mayGoLive(mode, payer: isPayer, mayPay: current.paidUsageAllowed,
                                  billingOff: answer?.bills == false,
                                  planAllows: ClaudePlanRoom.allows(answer, known: known, target: target.accountUUID,
                                                                    blocks: standing(now), at: now),
                                  creditOpen: Self.claudeCreditOpen(current, journal: journal, now: now))
        }
        do {
            _ = try await claudeSwitcher.switchAccount(to: target, enrolledProfiles: configuration.claudeProfiles,
                                                       reason: .automatic, now: clock(), activationCheck: check,
                                                       expectedActive: expectActive)
            return .done
        } catch let error as ClaudeSwitchError {
            return Self.result(error)
        } catch {
            return .notNow("the switch failed")
        }
    }

    private func switchCodex(_ account: String, expectActive: String?, configuration: BurnConfiguration,
                             mayAct: @escaping @Sendable (BurnConfiguration) -> Bool) async -> ActResult {
        do {
            try await writeCodex(account, expectActive: expectActive, configuration: configuration, mayAct: mayAct)
            return .done
        } catch AccountError.accountNotEnrolled {
            return .notNow("not enrolled")
        } catch let error as CodexAccountServiceError {
            return Self.result(error)
        } catch CodexAppServerError.signedOut {
            return .refused
        } catch {
            return .notNow("the switch failed")
        }
    }

    /// `mayAct` is asked of config.json as it is right before the live write.
    private func writeCodex(_ account: String, expectActive: String?, configuration: BurnConfiguration,
                            mayAct: @escaping @Sendable (BurnConfiguration) -> Bool) async throws {
        guard let target = configuration.codexProfiles.first(where: { $0.accountID == account }) else {
            throw AccountError.accountNotEnrolled
        }
        // The switch stops if Codex has moved off the account the pass judged.
        var decided = configuration
        if let expectActive { decided.activeCodexAccountID = expectActive }
        let store = store, mayWriteLive = mayWriteLive
        try await codex.switchCodex(to: target, configuration: decided, beforeLiveWrite: {
            guard mayWriteLive(.codex), let current = try? store.loadLocked() else { return false }
            return !current.usageOnly && mayAct(current)
        })
    }

    /// The last word before a Claude login goes live. A move for plan room needs that room, unless Claude can't charge
    /// past it; last points may run past it, so only the payer may be charged for them. Paid use is the payer's alone,
    /// while it may pay, Claude can charge it and no credit may yet refill a plan.
    static func mayGoLive(_ mode: Mode, payer: Bool, mayPay: Bool, billingOff: Bool, planAllows: Bool,
                          creditOpen: Bool) -> Bool {
        switch mode {
        case .plan: planAllows
        case .lastPoints: billingOff || (payer && mayPay && planAllows)
        case .paid: payer && mayPay && !billingOff && !creditOpen
        }
    }

    /// Any enrolled Claude account's credit attempt still open may yet refill a plan: paid use waits for it.
    private static func claudeCreditOpen(_ configuration: BurnConfiguration, journal: URL, now: Date) -> Bool {
        configuration.claudeProfiles.contains {
            ResetJournal.attemptOpen(.claude, account: $0.accountUUID, journal: journal, now: now)
        }
    }

    /// Certain refusals are about the target itself; the rest may pass by the next pass.
    static func result(_ error: ClaudeSwitchError) -> ActResult {
        switch error {
        case .targetUnavailable, .targetMayBeLiveLogin:
            .refused
        default:
            .notNow(error.code)
        }
    }

    static func result(_ error: CodexAccountServiceError) -> ActResult {
        switch error {
        case .credentialUnavailable, .identityMismatch: .refused
        default: .notNow(String(describing: error))
        }
    }

    // MARK: Manual verbs: no automatic permission, their own checks

    /// Switching denied while the switch runs still stops it, right before the live write.
    public func manualSwitch(_ account: String, tool: Tool) async throws {
        let configuration = try store.load()
        guard !configuration.usageOnly else { throw AccountError.switchingDisabled }
        do {
            switch tool {
            case .claude:
                guard let target = configuration.claudeProfiles.first(where: { Self.same($0.accountUUID, account) }) else {
                    throw AccountError.accountNotEnrolled
                }
                let store = store
                _ = try await claudeSwitcher.switchAccount(
                    to: target, enrolledProfiles: configuration.claudeProfiles, reason: .manual, now: clock(),
                    activationCheck: { _ in (try? store.loadLocked())?.usageOnly == false }, expectedActive: nil)
            case .codex:
                guard mayWriteLive(.codex) else { throw AccountError.codexHeld }
                try await writeCodex(account, expectActive: nil, configuration: configuration, mayAct: { _ in true })
            case .antigravity:
                throw AccountError.accountNotEnrolled
            }
        } catch {
            guard error as? ClaudeSwitchError == .targetCheckFailed || error as? CodexAccountServiceError == .switchingDenied,
                  try store.loadLocked().usageOnly else { throw error }
            throw AccountError.switchingDisabled
        }
        switched(to: account, tool)
    }

    /// The account's soonest usable credit, through the same journal and lock as an automatic one, so a lost answer
    /// retries under the same request ID. Works in watch-only mode.
    public func manualReset(_ account: String, tool: Tool) async -> CreditAnswer {
        guard let configuration = try? store.load() else { return .kept(.unread) }
        guard Self.enrolled(account, tool, configuration) else { return .kept(.notNow) }
        guard mayWriteLive(tool) else { return .kept(.held) }
        guard let poll = await read(tool, accounts: [account.lowercased()]), let reading = poll.readings.first else {
            return .kept(.unread)
        }
        guard reading.login == .ok else { return .kept(.signedOut) }
        guard reading.at >= poll.at else { return .kept(.unread) }
        let week = reading.windows.first { $0.name == Window.week }
        let now = clock()
        let soonest = reading.credits?.filter { $0.usable && $0.expires > now }.min { $0.expires < $1.expires }
        if soonest == nil {
            // Codex with a count but no expiries: Codex picks.
            guard reading.credits == nil else {
                return .kept(poll.settling.contains(reading.account) ? .settling : .noCredit)
            }
            guard tool == .codex else { return .kept(.unread) }
        }
        return await credits.send(.init(tool: tool, account: reading.account, credit: soonest, week: week,
                                        allowed: .person), listing: listing(tool, reading.account), mayGo: mayGo)
    }

    // MARK: Credits

    /// Decided on the poll just taken: the sender stops if its answer for the account no longer shows this credit or
    /// this week.
    public func useCredit(_ credit: CreditFact, week: Window?, tool: Tool, basis: Basis) async -> ActResult {
        guard basis.generation == generation else { return .notNow("a sign-in or enrolment changed since the readings") }
        guard tool != .antigravity, mayWriteLive(tool) else { return .notNow("an agent run is using \(tool)") }
        guard credit.usable else { return .notNow("the credit can't go now") }
        return await credits.send(.init(tool: tool, account: credit.account, credit: credit, week: week,
                                        allowed: .automatic(basis)),
                                  listing: listing(tool, credit.account), mayGo: mayGo).act
    }

    public func settle(_ tool: Tool) async -> [CreditFact] {
        await credits.settle(tool) { [self] in listing(tool, $0) }
    }

    /// What the last poll's answer for the account shows of its credits. Nil when it can't be judged by.
    private func listing(_ tool: Tool, _ account: String) -> CreditListing? {
        let state = state.withLock { $0 }
        return switch tool {
        case .claude:
            state.last.claude?.first { Self.same($0.accountUUID, account) }
                .flatMap { CreditListing($0, at: state.claudeAt) }
        case .codex: state.last.codex?.first { $0.accountID == account }.flatMap { CreditListing($0, at: state.codexAt) }
        case .antigravity: nil
        }
    }

    /// Asked last before a credit goes: config.json read again and the hold; an automatic one also needs resets on,
    /// not watch-only, credit tracking on for Claude, a login in use that Burn can leave for Codex, and its basis; a
    /// person's only the account enrolled.
    /// A closing service or an unfinished Claude switch stops both.
    private var mayGo: CreditSender.MayGo {
        let store = store, mayWriteLive = mayWriteLive, marker = unfinishedMarker, codex = codex
        return { [self] tool, account, allowed in
            guard mayWriteLive(tool), let current = try? store.loadLocked(),
                  tool != .claude || !FileManager.default.fileExists(atPath: marker.path),
                  Self.enrolled(account, tool, current) else { return false }
            guard case .automatic(let basis) = allowed else { return mayAct(on: nil)(current) }
            return current.automaticResets && !current.usageOnly
                && (tool == .codex ? !codex.isLoginUnknown(among: current.codexProfiles) : current.trackResetCredits)
                && mayAct(on: basis)(current)
        }
    }

    private static func enrolled(_ account: String, _ tool: Tool, _ configuration: BurnConfiguration) -> Bool {
        switch tool {
        case .claude: configuration.claudeProfiles.contains { same($0.accountUUID, account) }
        case .codex: configuration.codexProfiles.contains { $0.accountID == account }
        case .antigravity: false
        }
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
}
