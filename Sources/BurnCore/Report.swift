import BurnLogic
import Foundation

/// Everything the menu, the page and `burn status` show, written by the service after each pass.
/// Readers draw it as given: the arithmetic on burn is all done before it is written.
public struct Report: Codable, Equatable, Sendable {
    public static let version = 3

    public struct ToolReport: Codable, Equatable, Sendable {
        public var tool: Tool
        /// The last good reading of this tool.
        public var readAt: Date?
        /// One account's percent per hour over the last 60 minutes, the last 24 hours and the last 7 days.
        public var pace: Double
        /// Hours the last-hour pace was read over, when readings were missing for part of the hour.
        public var covers: Double?
        public var day: Double?
        public var week: Double?
        /// The steadiest pace that uses everything and never runs out, in one account's percent per hour.
        public var ideal: Double
        /// The paces that count as just right. Nil with no such pace.
        public var zone: Zone?
        /// How the last-hour pace compares with the ideal, and how the last 24 hours do. Nil with no such pace, and
        /// `level` when nothing is left to burn: then `roomReturns` says when there will be.
        public var level: Level?
        public var dayLevel: Level?
        /// Nothing is left to burn until then.
        public var roomReturns: Date?
        /// Percent of every planned account's week together.
        public var left: Double?
        /// Percent of the pool the refills of the next seven days throw away at the last day's pace. Nil with none.
        public var unused: Double?
        /// The forecast's first refill; nil when none comes in the two weeks ahead.
        public var nextReset: Date?
        public var active: String?
        public var accounts: [Account]
        /// Nil when no account's credits could be read, empty when there are none.
        public var credits: [Credit]?
        public var target: Target?
        /// Nil until a point has a price, or when too few of the last day's hours used any.
        public var paidCost: PaidCost?
        /// Whether a point has no price because over a tenth of a plan's points came from use this Mac has no logs of.
        public var usedElsewhere: Bool?
        /// The payer's prepaid credit is used up: the paid use ahead happens only if the owner tops it up.
        public var needsTopUp: Bool?
        /// The past week of `day`, as it stood at the end of each hour.
        public var burn: [Burn]
        /// The past week of `left`, as it stood at the end of each hour. Nil with no usage read.
        public var room: [Room]?
        /// Nil with no usage read.
        public var forecast: Forecast?
        /// Apps, and terminal runs, still on the login from before the last change.
        public var reopen: [String]
        public var startAgain: [String]

        public init(tool: Tool, readAt: Date? = nil, pace: Double, day: Double? = nil, week: Double? = nil,
                    ideal: Double, zone: Zone? = nil, level: Level? = nil, dayLevel: Level? = nil, roomReturns: Date? = nil, left: Double?,
                    unused: Double? = nil, nextReset: Date? = nil, active: String? = nil,
                    accounts: [Account], credits: [Credit]? = [], target: Target? = nil, paidCost: PaidCost? = nil,
                    usedElsewhere: Bool? = nil, needsTopUp: Bool? = nil, burn: [Burn] = [], room: [Room]? = nil, forecast: Forecast?,
                    covers: Double? = nil, reopen: [String] = [],
                    startAgain: [String] = []) {
            (self.tool, self.readAt, self.pace, self.day, self.week, self.ideal) = (tool, readAt, pace, day, week, ideal)
            (self.level, self.dayLevel, self.roomReturns, self.left, self.active) = (level, dayLevel, roomReturns, left, active)
            (self.unused, self.nextReset) = (unused, nextReset)
            (self.accounts, self.credits, self.target) = (accounts, credits, target)
            (self.paidCost, self.usedElsewhere, self.needsTopUp) = (paidCost, usedElsewhere, needsTopUp)
            (self.zone, self.burn, self.room, self.forecast) = (zone, burn, room, forecast)
            (self.covers, self.reopen, self.startAgain) = (covers, reopen, startAgain)
        }

        /// Readers show no number and no forecast from an older reading: it is no longer true. Nor from one ahead of
        /// the clock, taken before the clock was put back.
        public static let freshFor: TimeInterval = 10 * 60
        public func isFresh(_ now: Date) -> Bool { readAt.map { (0...Self.freshFor).contains(now.timeIntervalSince($0)) } ?? false }

        /// Every account of the tool needs a sign-in.
        public var signedOut: Bool { !accounts.isEmpty && accounts.allSatisfy { $0.signIn != .ok } }
    }

    public enum SignIn: String, Codable, Sendable {
        case ok
        /// Burn can start the sign-in.
        case signIn
        /// The sign-in happens inside the tool's own app.
        case ownApp
    }

    public struct Account: Codable, Equatable, Sendable {
        public var id: String
        public var email: String?
        public var left: Double?
        /// The provider's own date for the week's end.
        public var resets: Date?
        public var signIn: SignIn
        /// Why it is left out, in a few words, such as "Not read lately".
        public var note: String?

        public init(id: String, email: String? = nil, left: Double? = nil, resets: Date? = nil, signIn: SignIn = .ok,
                    note: String? = nil) {
            (self.id, self.email, self.left, self.resets) = (id, email, left, resets)
            (self.signIn, self.note) = (signIn, note)
        }
    }

    public struct Credit: Codable, Equatable, Sendable {
        public var expires: Date

        public init(expires: Date) { self.expires = expires }
    }

    /// The paid target for this billing month. Burn aims for it and never stops work at it.
    public struct Target: Codable, Equatable, Sendable {
        public var currency: String
        public var amount: Double
        /// Nil until every paying account's spend has been read this billing month, as `behind` and `balance` are.
        public var spent: Double?
        public var ends: Date
        /// Spent less than the share of the month gone by.
        public var behind: Bool?
        /// Amount less spent: below zero once past the target.
        public var balance: Double?

        public init(currency: String, amount: Double, spent: Double?, ends: Date, behind: Bool?) {
            (self.currency, self.amount, self.spent, self.ends, self.behind) = (currency, amount, spent, ends, behind)
            balance = spent.map { amount - $0 }
        }
    }

    /// US$ an hour of work like the last day's would cost as paid usage, from `low` to `high`.
    public struct PaidCost: Codable, Equatable, Sendable {
        public var low: Double
        public var high: Double

        public init(low: Double, high: Double) { (self.low, self.high) = (low, high) }
    }

    public struct Burn: Codable, Equatable, Sendable {
        public var at: Date
        /// Nil after an hour nothing is known of, where the line breaks.
        public var pace: Double?

        public init(at: Date, pace: Double?) { (self.at, self.pace) = (at, pace) }
    }

    public struct Zone: Codable, Equatable, Sendable {
        public var low: Double
        public var high: Double

        public init(low: Double, high: Double) { (self.low, self.high) = (low, high) }
    }

    /// `left` at one time.
    public struct Room: Codable, Equatable, Sendable {
        public var at: Date
        /// Nil after an hour with no readings, where the line breaks.
        public var left: Double?

        public init(at: Date, left: Double?) { (self.at, self.left) = (at, left) }
    }

    public struct Span: Codable, Equatable, Sendable {
        public var from: Date
        /// Nil when it lasts past the two weeks ahead.
        public var to: Date?
        /// What its paid use would come to, as far ahead as the two weeks go. Nil with no price to go by, and while work waits.
        public var cost: Cost?

        public init(from: Date, to: Date?, cost: Cost? = nil) { (self.from, self.to, self.cost) = (from, to, cost) }
    }

    /// An amount in the currency the account is charged in.
    public struct Cost: Codable, Equatable, Sendable {
        public var amount: Double
        public var currency: String

        public init(amount: Double, currency: String) { (self.amount, self.currency) = (amount, currency) }
    }

    /// The two weeks ahead at the last 24 hours' pace.
    public struct Forecast: Codable, Equatable, Sendable {
        /// Every plan empty and work waiting.
        public var dry: [Span]
        /// Every plan empty and work going on as paid use.
        public var paid: [Span]
        public var refills: [Date]
        /// When the planned credits are used.
        public var credits: [Date]
        /// `left` ahead, straight from each time to the next; two at one time is a refill. Nil with no pace to go by.
        public var room: [Room]?
        /// The same at the ideal pace.
        public var idealRoom: [Room]?

        public init(dry: [Span] = [], paid: [Span] = [], refills: [Date] = [], credits: [Date] = [], room: [Room]? = nil,
                    idealRoom: [Room]? = nil) {
            (self.dry, self.paid, self.refills, self.credits) = (dry, paid, refills, credits)
            (self.room, self.idealRoom) = (room, idealRoom)
        }
    }

    /// A notification for the app to post once.
    public struct Alert: Codable, Equatable, Sendable {
        public var id: String
        public var tool: Tool
        public var title: String
        public var body: String
        /// The account whose sign-in a click opens; nil opens Burn's window.
        public var signIn: String?

        public init(id: String, tool: Tool, title: String, body: String, signIn: String? = nil) {
            (self.id, self.tool, self.title, self.body, self.signIn) = (id, tool, title, body, signIn)
        }
    }

    public struct Activity: Codable, Equatable, Sendable {
        public enum Action: String, Codable, Sendable { case `switch`, credit }
        public var tool: Tool
        public var action: Action
        public var account: String
        public var at: Date

        public init(tool: Tool, action: Action, account: String, at: Date) {
            (self.tool, self.action, self.account, self.at) = (tool, action, account, at)
        }
    }

    public var version: Int
    /// Only says whether the service is still answering; each tool's `readAt` says how fresh its figures are.
    public var writtenAt: Date
    /// The Mac's time zone, so the page prints its times.
    public var zone: String
    /// Percent used at which Burn moves on from an account.
    public var switchPoint: Double
    public var tools: [ToolReport]
    public var activity: [Activity]
    public var notices: [String]
    public var alerts: [Alert]
    /// The keys that open Burn. Nil: none.
    public var shortcut: Shortcut?
    /// Nil: numbers.
    public var menuBar: MenuBarStyle?
    /// Nil: the standard ones.
    public var page: PageSettings?

    public init(version: Int = Report.version, writtenAt: Date, zone: String, switchPoint: Double = 98,
                tools: [ToolReport], activity: [Activity] = [], notices: [String] = [], alerts: [Alert] = [],
                shortcut: Shortcut? = nil, menuBar: MenuBarStyle? = nil, page: PageSettings? = nil) {
        (self.version, self.writtenAt, self.zone, self.switchPoint) = (version, writtenAt, zone, switchPoint)
        (self.tools, self.activity, self.notices, self.alerts) = (tools, activity, notices, alerts)
        (self.shortcut, self.menuBar, self.page) = (shortcut, menuBar, page)
    }

    public enum ReadError: Error, Equatable {
        case missing, notPlain, notOwned, version(Int?), malformed
    }

    public static func read(_ url: URL) throws -> Report {
        let data = try contents(url), version = try writtenVersion(data)
        guard version == Self.version else { throw ReadError.version(version) }
        do { return try decoder.decode(Report.self, from: data) } catch { throw ReadError.malformed }
    }

    /// Whether a Burn of any version wrote this: another build's report may hold what this one can't read.
    public static func isWritten(_ url: URL) -> Bool { (try? writtenVersion(contents(url))) != nil }

    private static func writtenVersion(_ data: Data) throws -> Int? {
        struct Version: Decodable { let version: Int? }
        guard let version = try? decoder.decode(Version.self, from: data) else { throw ReadError.malformed }
        return version.version
    }

    /// The feed alone, from a report of any version: the report is its only copy, so an update must not lose it.
    public static func activity(_ url: URL) -> [Activity] {
        struct Feed: Decodable { let activity: [Activity] }
        return (try? decoder.decode(Feed.self, from: contents(url)))?.activity ?? []
    }

    /// Only a plain file the user owns: a link or a second name could hand the app someone else's file.
    private static func contents(_ url: URL) throws -> Data {
        let fd: Int32
        do { fd = try openPlainFile(url.path, mine: true) } catch {
            throw switch error {
            case .missing: ReadError.missing
            case .notPlain: ReadError.notPlain
            case .notOwned: ReadError.notOwned
            }
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: true).readToEnd() ?? Data()
    }

    /// Atomic, readable only by the user.
    public func write(_ url: URL) throws {
        try PrivateAtomicFile.replace(url, with: Self.encoder.encode(self))
    }

    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { from in
            let ms = try from.singleValueContainer().decode(Double.self)
            // JavaScript holds no date past 8.64e15, and the page draws the days around each one.
            guard abs(ms) < 8.6e15 else {
                throw DecodingError.dataCorrupted(.init(codingPath: from.codingPath, debugDescription: "not a date: \(ms)"))
            }
            return Date(timeIntervalSince1970: ms / 1_000)
        }
        return decoder
    }()

    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
