import AppKit
import EventKit
import Foundation
import SwiftUI

// MARK: - Level

/// How far Notchi extends its initiative in Settings → Proactive.
///
/// Connector/source selection is decoupled from level: the user picks which
/// mail, Mac apps, and connected services Proactive may read, while the level
/// defines the role and check cadence:
///
/// - `off`: never scans or writes first.
/// - `minimal` (Explicit only): deterministic local reminders/events only (plus
///   explicit scheduled tasks the user created in chat). No background agent runs.
/// - `balanced` (Secretary): tracks what the user cares about, prepares morning/
///   evening briefs and meeting prep, and flags what needs attention within `dailyRuns`.
/// - `active` (Collaborator): goes beyond explicit requests—connects dots across
///   enabled sources, spots gaps or next steps the user hasn't thought of yet,
///   does lightweight prep, and proposes concrete moves, with a larger run budget.
enum ProactiveLevel: String, CaseIterable, Identifiable {
    case off, minimal, balanced, active

    var id: String { rawValue }
    var label: String { L("proactive.level.\(rawValue)") }
    var hint: String { hint(usageShare: nil) }

    /// Row description for Settings → Proactive.
    func hint(usageShare: Double?) -> String {
        let base = L("proactive.hint.\(rawValue)")
        guard let share = usageShare, share > 0, dailyRuns > 0 else { return base }
        let pct: String
        if share < 0.01 {
            pct = "<1%"
        } else {
            pct = "\(min(100, max(1, Int((share * 100).rounded()))))%"
        }
        let usageLine = L("proactive.usage.last7Days", pct)
        let separator = base.hasSuffix("。") ? "" : " "
        return base + separator + usageLine
    }

    /// Whether this level runs background scans and autonomous agent checks.
    var runsAgent: Bool { self == .balanced || self == .active }

    /// Whether this level periodically scans enabled mail sources in the background.
    var scansMail: Bool { runsAgent }

    /// Whether this level scans enabled connected stream connectors in the background.
    var scansConnectors: Bool { runsAgent }

    /// Whether background runs may distill durable facts into `UserMemory`.
    var writesMemory: Bool { runsAgent }

    /// How often the lightweight incremental scanner checks external sources
    /// during daytime hours when the user is active at the Mac. Zero LLM calls
    /// are made when no new items arrive.
    var scanInterval: TimeInterval? {
        switch self {
        case .off, .minimal: return nil
        case .balanced: return 10 * 60
        case .active: return 2 * 60
        }
    }

    /// Agent runs in any 24 hours: the one limit on model use. The agent sees
    /// how many are left and picks its next check to fit.
    var dailyRuns: Int {
        switch self {
        case .off, .minimal: return 0
        case .balanced: return 8
        case .active: return 24
        }
    }

    /// When new items wait and the agent named no time of its own.
    var defaultCheck: TimeInterval {
        switch self {
        case .off, .minimal: return 0
        case .balanced: return 2 * 3600
        case .active: return 45 * 60
        }
    }

    private static let key = "proactive.level"

    /// New installs start on `minimal`; an install that ran before this
    /// existed stays `off` until the user picks a level. Legacy `"frequent"`
    /// migrates cleanly to `.active`.
    static var stored: ProactiveLevel {
        get {
            let defaults = UserDefaults.standard
            if let raw = defaults.string(forKey: key) {
                if let level = ProactiveLevel(rawValue: raw) { return level }
                if raw == "frequent" {
                    defaults.set(ProactiveLevel.active.rawValue, forKey: key)
                    return .active
                }
            }
            guard !OnboardingService.hasRunBefore else { return .off }
            defaults.set(ProactiveLevel.minimal.rawValue, forKey: key)
            return .minimal
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

// MARK: - Sources

/// A data source (local Mac app or connected MCP connector) that Proactive can
/// be allowed to read or scan, independently of `ProactiveLevel`.
struct ProactiveSource: Identifiable, Equatable {
    enum Kind: Equatable {
        case macApp(bundleID: String)
        case clipboard
        case connector(id: String)
    }

    let id: String
    let title: String
    let kind: Kind
    /// Whether this source supports incremental background scanning (vs. read-only tool queries only).
    let scansInBackground: Bool
    /// Whether this source counts as a rich external/mail context source for proactive quality.
    let isRichContext: Bool
    /// Whether the source is currently ready to read (e.g. permission granted or connector connected).
    let ready: Bool
    /// Optional short status note when not ready (e.g. "Open Mail to scan").
    let statusNote: String?
}

// MARK: - Engine

/// Proactive pipeline:
///
/// 1. Local reminders and calendar events (`dueReminders` / `dueEvents`): sent
///    straight from EventKit with deduplication and no model call.
/// 2. Collection (`ProactiveScanner`, `balanced` / `active`): incremental polling
///    with no model call. New items go into `inbox`.
/// 3. Early wake: the Decision Model scores each new item (`kind: incoming`). A
///    high score runs the agent now; a low score leaves the item for the next
///    scheduled check, so a wrong score delays an item and never drops it.
/// 4. Agent run (`runCheck`), at its own `NEXT_CHECK`, on an early wake, or
///    `settleAfter` after the user's last message in a conversation. The
///    generation model acts as the user's secretary: it reads the inbox with the
///    facts (time, idle, meeting, what it sent and how the user answered, runs
///    left, its own notes, the conversation, memory). It writes memory facts,
///    rewrites its notes, writes one message or none, and names its next
///    check (`NEXT_CHECK`).
///
/// Fixed rules: nothing runs on `off`; runs and sends wait while the user is
/// away from the Mac; `dailyRuns` caps model use. Everything else is the
/// agent's judgment.
@MainActor
final class ProactiveEngine: ObservableObject {
    static let shared = ProactiveEngine()

    @Published var level: ProactiveLevel = .stored {
        didSet {
            guard level != oldValue else { return }
            ProactiveLevel.stored = level
            if level == .off { pending = nil }
        }
    }

    /// Source IDs the user explicitly turned off for Proactive (`apple-mail`,
    /// `apple-calendar`, `apple-reminders`, `clipboard`, or any MCP connector ID
    /// like `gmail`, `slack`, `github`). Connected/available sources default to
    /// enabled unless listed here.
    @Published var disabledSources: Set<String> = {
        let saved = UserDefaults.standard.stringArray(forKey: "proactive.disabledSources") ?? []
        return Set(saved)
    }() {
        didSet {
            guard disabledSources != oldValue else { return }
            UserDefaults.standard.set(Array(disabledSources).sorted(), forKey: "proactive.disabledSources")
        }
    }

    func isSourceEnabled(_ id: String) -> Bool {
        !disabledSources.contains(id)
    }

    func setSourceEnabled(_ id: String, _ enabled: Bool) {
        if enabled {
            disabledSources.remove(id)
        } else {
            disabledSources.insert(id)
        }
    }

    /// All currently available Mac and connected cloud sources that the user can
    /// toggle for Proactive.
    func availableSources() -> [ProactiveSource] {
        var out: [ProactiveSource] = []

        // 1. Connected cloud / MCP connectors (mail & apps first).
        let connectedIDs = MCPConnectorAuth.shared.connected
        let serverNames = Set(MCPHub.shared.servers.map(\.name))
        let allConnectorIDs = connectedIDs.union(serverNames)
        let sortedConnectors = allConnectorIDs.sorted { lhs, rhs in
            let lMail = ProactiveScanner.mailConnectorIDs.contains(lhs)
            let rMail = ProactiveScanner.mailConnectorIDs.contains(rhs)
            if lMail != rMail { return lMail }
            let lScan = ProactiveScanner.streamConnectorIDs.contains(lhs)
            let rScan = ProactiveScanner.streamConnectorIDs.contains(rhs)
            if lScan != rScan { return lScan }
            let lt = MCPConnector.find(lhs)?.title ?? lhs
            let rt = MCPConnector.find(rhs)?.title ?? rhs
            return lt.localizedCaseInsensitiveCompare(rt) == .orderedAscending
        }
        for id in sortedConnectors {
            let title = MCPConnector.find(id)?.title ?? id
            let scans = ProactiveScanner.mailConnectorIDs.contains(id)
                || ProactiveScanner.streamConnectorIDs.contains(id)
            out.append(ProactiveSource(
                id: id,
                title: title,
                kind: .connector(id: id),
                scansInBackground: scans,
                isRichContext: true,
                ready: true,
                statusNote: nil
            ))
        }

        // 2. Local Mac sources.
        let mailReady = ProactiveScanner.appleMailReady
        out.append(ProactiveSource(
            id: "apple-mail",
            title: L("permissions.mail"),
            kind: .macApp(bundleID: "com.apple.mail"),
            scansInBackground: true,
            isRichContext: true,
            ready: mailReady,
            statusNote: mailReady ? nil : L("proactive.sources.mailNotRunning")
        ))

        let calReady = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        out.append(ProactiveSource(
            id: "apple-calendar",
            title: L("permissions.calendar"),
            kind: .macApp(bundleID: "com.apple.iCal"),
            scansInBackground: false,
            isRichContext: false,
            ready: calReady,
            statusNote: calReady ? nil : L("proactive.sources.permissionNeeded")
        ))

        let remReady = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        out.append(ProactiveSource(
            id: "apple-reminders",
            title: L("permissions.reminders"),
            kind: .macApp(bundleID: "com.apple.reminders"),
            scansInBackground: false,
            isRichContext: false,
            ready: remReady,
            statusNote: remReady ? nil : L("proactive.sources.permissionNeeded")
        ))

        if ClipboardHistory.available && ClipboardHistory.shared.enabled {
            out.append(ProactiveSource(
                id: "clipboard",
                title: L("clipboardHistory.title"),
                kind: .clipboard,
                scansInBackground: false,
                isRichContext: false,
                ready: true,
                statusNote: nil
            ))
        }

        return out
    }

    /// Count of enabled, ready rich context sources (mail + connected cloud apps).
    /// Fewer than 2 means Proactive has limited visibility and may be less effective.
    var enabledRichSourceCount: Int {
        availableSources().filter { $0.isRichContext && $0.ready && isSourceEnabled($0.id) }.count
    }

    /// Number of autonomous proactive agent checks already used in the last 24 hours.
    var runsUsedToday: Int { runDates.count }

    private static let disabledSourcesKey = "proactive.disabledSources"

    weak var model: NotchModel?

    /// A proactive AI message Notchi sent and what the user did with it.
    struct Outcome: Codable, Equatable {
        var text: String
        var sentAt: Date
        /// The user's next message in that thread, when written within `replyWindow`.
        var reply: String?
        /// What Notchi answered to that reply.
        var answer: String?
    }

    private(set) var outcomes: [Outcome] = [] {
        didSet {
            guard outcomes != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(outcomes), forKey: Self.outcomesKey) // internal-state: proactive outcomes
        }
    }

    private static let outcomesKey = "proactive.outcomes"
    private static let outcomeLimit = 20
    /// How long after a message the user's next one counts as the reply to it.
    private static let replyWindow: TimeInterval = 20 * 60

    private static let sentAtKey = "proactive.sentAt"
    private static let seenKey = "proactive.seen"
    private static let lastScanKey = "proactive.lastScan"
    private static let runLogKey = "proactive.generations"
    private static let inboxKey = "proactive.inbox"
    private static let nextCheckKey = "proactive.nextCheck"
    private static let notesKey = "proactive.notes"
    private static let notesDatesKey = "proactive.notesDates"
    private static let lastRunKey = "proactive.lastRun"
    private static let conversationReadKey = "proactive.conversationRead"

    private static let tickInterval: TimeInterval = 60
    /// Deterministic local calendar & reminder windows.
    private static let eventLead: TimeInterval = 10 * 60
    private static let eventGrace: TimeInterval = 5 * 60
    private static let reminderGrace: TimeInterval = 30 * 60
    private static let dayReminderHour = 9

    /// Idle this long counts as away: agent runs and sends wait for the user.
    private static let awayAfter: TimeInterval = 5 * 60
    /// Away this long: slow scanning by 3× and run a catch-up scan on return.
    private static let awayScanAfter: TimeInterval = 10 * 60
    private static let awayScanMultiplier: Double = 3
    /// Decision Model score at which a new item runs the agent before its next check.
    private static let wakeScore: Double = 0.5
    /// Items scored for an early wake per scan; the rest wait for the scheduled check.
    private static let wakeChecksPerScan = 10
    private static let inboxLimit = 40
    private static let notesLimit = 2500
    /// A conversation counts as settled this long after the user's last message.
    private static let settleAfter: TimeInterval = 10 * 60
    /// Bounds on the agent's own `NEXT_CHECK`.
    private static let minNextCheck: TimeInterval = 10 * 60
    private static let maxNextCheck: TimeInterval = 24 * 3600
    /// After a run that got no answer, try again this soon.
    private static let retryAfter: TimeInterval = 15 * 60
    /// Max tool rounds in one run, scaled by proactive role.
    private static func toolRounds(for level: ProactiveLevel) -> Int {
        level == .active ? 6 : 5
    }
    private static let digestLimit = 6000
    private static let outcomePromptLimit = 8

    private var timer: Timer?
    private var ticking = false
    private let eventKit = ProactiveEventKitReader()
    private let scanner = ProactiveScanner()

    /// The AI message waiting for the user to be at the Mac.
    private var pending: Candidate?
    /// A message written before the user left and never shown; the next run
    /// decides whether it still holds.
    private var unsentDraft: String?
    /// Serial queue for runs so `UserMemory` writes never overlap.
    private var job: Task<Void, Never>?
    private var processing = false
    /// The current run's model has written text or called a tool.
    private var modelAnswered = false
    private var scanning = false
    private var isAwayForScan = false
    private var scanOnReturn = false
    /// Run the agent at the next chance instead of at `nextCheck`.
    private var wakeNow = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.outcomesKey),
           let saved = try? JSONDecoder().decode([Outcome].self, from: data) {
            outcomes = saved
        }
    }

    /// Start the minute timer. Called once from `NotchModel.init`.
    func start(model: NotchModel) {
        self.model = model
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// When the last AI proactive message was sent. Announcements and feature
    /// nudges keep an hour from it (`NotchModel.maybeShowAnnouncement`).
    var lastSentAt: Date? { sentDates.last }

    func sentRecently(within seconds: TimeInterval) -> Bool {
        guard let last = lastSentAt else { return false }
        return Date().timeIntervalSince(last) < seconds
    }

    // MARK: Tick

    private struct Candidate {
        let key: String
        let text: String
        /// The line on the resting notch.
        let glance: String
        let due: Date
        let expires: Date
        /// Written by the agent (waits while the user is away).
        var fromAgent = false
        /// The run's other messages, one matter each, posted right after
        /// `text` as messages of their own.
        var more: [String] = []
        var texts: [String] { [text] + more }
    }

    private func tick() {
        guard level != .off, model != nil, !LicenseLock.isLocked else { return }
        let now = Date()
        noteAway()
        maybeScan(now: now)
        maybeRun(now: now)
        guard !ticking else { return }
        ticking = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.ticking = false }

            var candidates = await self.dueReminders(now: now) + (await self.dueEvents(now: now))
            if let pending = self.pending { candidates.append(pending) }
            candidates.sort { $0.due < $1.due }

            var seen = self.seen
            defer { self.seen = seen }
            for candidate in candidates where seen[candidate.key] == nil {
                if candidate.expires < now {
                    seen[candidate.key] = now
                    continue
                }
                guard self.level != .off else { return }
                if candidate.fromAgent, Self.idleSeconds() >= Self.awayAfter { continue }
                guard self.model?.canPostProactiveMessage == true else { return }
                // Only the last post announces itself, with the first
                // message's line: one banner for the whole set.
                var sent: [String] = []
                for (i, text) in candidate.texts.enumerated() {
                    guard self.model?.postProactiveMessage(
                        text, glance: candidate.glance,
                        announce: i == candidate.texts.count - 1) == true else { break }
                    sent.append(text)
                }
                guard !sent.isEmpty else { return }
                seen[candidate.key] = now
                if candidate.fromAgent {
                    Self.trace("message sent (\(sent.count))")
                    self.sentDates = self.sentDates + sent.map { _ in now }
                    self.outcomes = Array((self.outcomes + sent.map { Outcome(text: $0, sentAt: now) })
                        .suffix(Self.outcomeLimit))
                    self.pending = nil
                }
                // One message a minute at most.
                return
            }
        }
    }

    /// The user wrote `reply` right after Notchi's own message `to`: keep it as
    /// that message's outcome, with what Notchi `answer`ed. A reply that quotes
    /// one of Notchi's messages belongs to the quoted one, however long ago it
    /// was sent. Called from `NotchModel` after the round.
    func noteReply(to text: String?, reply: String, answer: String) {
        func flat(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        let index: Int?
        var line = reply
        if let quote = NotchModel.quoteEnvelope(in: reply), reply.contains("<quoted_message>") {
            line = quote.instruction
            let quoted = flat(quote.selection.hasSuffix("…") ? String(quote.selection.dropLast()) : quote.selection)
            index = quoted.isEmpty ? nil : outcomes.lastIndex {
                flat(MarkdownParser.plainText($0.text)).contains(quoted) || flat($0.text).contains(quoted)
            }
        } else {
            index = outcomes.lastIndex {
                $0.text == text && Date().timeIntervalSince($0.sentAt) < Self.replyWindow
            }
        }
        guard let index, outcomes[index].reply == nil else { return }
        outcomes[index].reply = String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        outcomes[index].answer = String(answer.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
    }

    private func outcomeLines(now: Date) -> String {
        let stamp = Self.stampFormatter("MM-dd HH:mm")
        func brief(_ text: String, limit: Int) -> String {
            let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return oneLine.count > limit ? String(oneLine.prefix(limit)) + "…" : oneLine
        }
        return outcomes.suffix(Self.outcomePromptLimit).compactMap { o in
            let result: String
            if let reply = o.reply {
                result = "they replied: \"\(brief(reply, limit: 300))\""
                    + (o.answer.map { $0.isEmpty ? "" : "; you answered: \"\(brief($0, limit: 400))\"" } ?? "")
            } else if now.timeIntervalSince(o.sentAt) >= Self.replyWindow {
                result = "no reply"
            } else {
                result = "no reply yet"
            }
            // A reply can be about any line of the message, so a replied one
            // is given whole. On 2026-12-22 "那不是去年的吗 1,5的那个" came with
            // the message cut before its flight line, and the check asked
            // about the same flight again.
            let text = brief(o.text, limit: o.reply == nil ? 300 : 1200)
            return "- \(stamp.string(from: o.sentAt)) you wrote: \"\(text)\" → \(result)"
        }.joined(separator: "\n")
    }

    // MARK: State

    /// AI proactive sends in the last 24 hours, oldest first.
    private var sentDates: [Date] {
        get {
            let all = UserDefaults.standard.array(forKey: Self.sentAtKey) as? [Date] ?? []
            return all.filter { Date().timeIntervalSince($0) < 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.sentAtKey) } // internal-state: send log
    }

    /// Agent runs in the last 24 hours (`dailyRuns`).
    private var runDates: [Date] {
        get {
            let all = UserDefaults.standard.array(forKey: Self.runLogKey) as? [Date] ?? [] // internal-state: run log
            return all.filter { Date().timeIntervalSince($0) < 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.runLogKey) } // internal-state: run log
    }

    private var runsLeft: Int { max(0, level.dailyRuns - runDates.count) }

    /// Deduplication table for delivered/expired candidates (7-day retention).
    private var seen: [String: Date] {
        get {
            let all = UserDefaults.standard.dictionary(forKey: Self.seenKey) as? [String: Date] ?? [:]
            return all.filter { Date().timeIntervalSince($0.value) < 7 * 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.seenKey) } // internal-state: dedupe
    }

    private var lastScan: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastScanKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastScanKey) } // internal-state: scan clock
    }

    /// Scanned items the agent has not reviewed yet, oldest first.
    private var inbox: [ProactiveScanner.ScannedItem] {
        get {
            guard let data = UserDefaults.standard.data(forKey: Self.inboxKey) else { return [] } // internal-state: proactive engine state
            return (try? JSONDecoder().decode([ProactiveScanner.ScannedItem].self, from: data)) ?? []
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(Array(newValue.suffix(Self.inboxLimit))), // internal-state: inbox
                                      forKey: Self.inboxKey)
        }
    }

    /// When the agent runs next, without an early wake.
    private var nextCheck: Date? {
        get { UserDefaults.standard.object(forKey: Self.nextCheckKey) as? Date } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.nextCheckKey) } // internal-state: agent schedule
    }

    /// The agent's own notes on what the user cares about and what it is doing
    /// about it, rewritten every run.
    private(set) var notes: String {
        get { UserDefaults.standard.string(forKey: Self.notesKey) ?? "" } // internal-state: proactive notes
        set { UserDefaults.standard.set(String(newValue.prefix(Self.notesLimit)), forKey: Self.notesKey) } // internal-state: proactive notes
    }

    /// The day each line of `notes` was written. Lines carried over unchanged
    /// keep theirs.
    private var notesDates: WrittenDates {
        get { WrittenDates(data: UserDefaults.standard.data(forKey: Self.notesDatesKey)) } // internal-state: proactive notes
        set { UserDefaults.standard.set(newValue.data, forKey: Self.notesDatesKey) } // internal-state: proactive notes
    }

    /// When the agent last ran.
    private var lastRun: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastRunKey) as? Date } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.lastRunKey) } // internal-state: proactive engine state
    }

    /// How far the agent has read the conversation: the start of the last run
    /// that finished. `lastRun` moves when a run starts, so a run cut off by a
    /// quit or a failed request would skip what it was about to read. On
    /// 2026-12-22 two runs in a row died in a reinstall, and no check ever saw
    /// the user's 09:39 correction.
    private var conversationRead: Date? {
        get { UserDefaults.standard.object(forKey: Self.conversationReadKey) as? Date } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.conversationReadKey) } // internal-state: proactive engine state
    }

    /// Seconds since the last keyboard, mouse or trackpad event.
    static func idleSeconds() -> TimeInterval {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    /// Slows scanning 3× while away ≥ 10 min and schedules one catch-up scan on
    /// return. A message written before the user left goes back to the agent.
    private func noteAway() {
        let idle = Self.idleSeconds()
        if idle >= Self.awayScanAfter {
            isAwayForScan = true
        } else if isAwayForScan, idle < 60 {
            isAwayForScan = false
            scanOnReturn = true
            if let pending {
                unsentDraft = pending.texts.joined(separator: "\n\n")
                self.pending = nil
                wakeNow = true
                Self.trace("back at the Mac: unsent message returned to the agent")
            }
        }
    }

    // MARK: Collection

    private func maybeScan(now: Date) {
        guard level != .off,
              !scanning,
              let baseInterval = level.scanInterval else { return }

        let multiplier = isAwayForScan ? Self.awayScanMultiplier : 1
        let dueByTimer = lastScan.map({ now.timeIntervalSince($0) >= baseInterval * multiplier }) ?? true
        let forceCatchUp = scanOnReturn
        guard dueByTimer || forceCatchUp else { return }

        let currentLevel = level
        let disabled = disabledSources
        scanning = true
        scanOnReturn = false
        lastScan = now

        Task { [weak self] in
            guard let self else { return }
            let items = await self.scanner.scan(
                level: currentLevel,
                disabledSources: disabled,
                now: now,
                awayMultiplier: multiplier,
                force: forceCatchUp
            )
            defer { self.scanning = false }
            guard !items.isEmpty else { return }
            self.collect(items, now: now)
            await self.scoreForWake(items, now: now)
        }
    }

    private func collect(_ items: [ProactiveScanner.ScannedItem], now: Date) {
        var box = inbox
        let known = Set(box.map(\.id))
        let lastInput = Date().addingTimeInterval(-Self.idleSeconds())
        box += items.filter { !known.contains($0.id) }.map { item in
            // Only for mail that just came: the last input says nothing about
            // where the user was an hour ago.
            guard let arrived = Self.arrival(item.date),
                  abs(now.timeIntervalSince(arrived)) <= Self.awayAfter else { return item }
            var item = item
            item.atMac = lastInput >= arrived.addingTimeInterval(-60)
            return item
        }
        inbox = box
        if nextCheck == nil { nextCheck = now.addingTimeInterval(level.defaultCheck) }
        Self.trace("scan: \(items.count) new, inbox \(min(box.count, Self.inboxLimit))")
    }

    /// The arrival time of a mail connector's item (ISO 8601).
    private static func arrival(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let date = f.date(from: raw) { return date }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: raw)
    }

    /// Asks the Decision Model whether any new item is worth a run before the
    /// scheduled check. Without an answer the items wait for that check.
    private func scoreForWake(_ items: [ProactiveScanner.ScannedItem], now: Date) async {
        guard NoNoAccount.shared.canDecide else { return }
        let clock = Self.stampFormatter("EEEE HH:mm").string(from: now)
        let list = String(notes.prefix(1000))
        var best = 0.0
        for item in items.prefix(Self.wakeChecksPerScan) {
            let line = String(Self.wakeLine(item).prefix(600))
            guard !line.isEmpty, !ClipPrivacy.containsSecret(line) else { continue }
            let verdict = await NoNoAccount.shared.checkProactive(
                kind: "incoming", message: line, localTime: clock,
                sentToday: sentDates.count, watching: list)
            best = max(best, verdict?.probability ?? 0)
            if best >= Self.wakeScore { break }
        }
        if best >= Self.wakeScore { wakeNow = true }
        Self.trace("wake score \(String(format: "%.2f", best))\(best >= Self.wakeScore ? " → run now" : "")")
    }

    private static func wakeLine(_ item: ProactiveScanner.ScannedItem) -> String {
        let who = item.sender.isEmpty ? "" : " (\(item.sender))"
        let snippet = item.snippet.isEmpty ? "" : ": \(item.snippet)"
        return "[\(item.source)]\(who) \(item.title)\(snippet)"
    }

    // MARK: Agent run

    private func maybeRun(now: Date) {
        guard level.dailyRuns > 0, !processing,
              let model, let service = model.proactiveService,
              Self.idleSeconds() < Self.awayAfter else { return }
        let scheduled = nextCheck.map { $0 <= now } ?? false
        // The user talked with Notchi since the last run and has stopped: what
        // they said is what they care about now.
        let settled = NotchModel.lastUserMessageAt
            .map { $0 > (lastRun ?? .distantPast) && now.timeIntervalSince($0) >= Self.settleAfter } ?? false
        guard wakeNow || scheduled || settled else { return }
        guard runsLeft > 0 else {
            if wakeNow { Self.trace("run skipped: no runs left today") }
            wakeNow = false
            return
        }
        let reason = wakeNow ? "early wake" : settled ? "conversation settled" : "scheduled"
        let items = inbox
        let level = level
        let previousRun = conversationRead ?? lastRun
        processing = true
        wakeNow = false
        // Replaced when the run finishes; a run that never does is retried.
        nextCheck = now.addingTimeInterval(Self.retryAfter)
        lastRun = now
        runDates = runDates + [now]
        RequestAudit.shared.noteProactiveRun(at: now)
        Self.trace("run (\(reason)): \(items.count) items, \(runsLeft) runs left")
        enqueue { [weak self] in
            guard let self else { return }
            defer { self.processing = false }
            await self.runCheck(service: service, model: model, level: level, items: items,
                                reason: reason, previousRun: previousRun, now: now)
        }
    }

    /// Run generation jobs serially so `UserMemory` writes never race.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = job
        job = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// The last pipeline steps, without any item text (`proactive.trace`), so
    /// "Notchi never wrote" can be traced to the step that stopped it.
    static func trace(_ line: String) {
        let stamp = stampFormatter("MM-dd HH:mm:ss").string(from: Date())
        let all = (UserDefaults.standard.stringArray(forKey: traceKey) ?? []) + ["\(stamp) \(line)"] // internal-state: diagnostic trace
        UserDefaults.standard.set(Array(all.suffix(60)), forKey: traceKey) // internal-state: diagnostic trace
    }

    private static let traceKey = "proactive.trace"

    /// One agent run over `items` (possibly none, when the agent asked to look
    /// again at something it watches).
    private func runCheck(service: AIService, model: NotchModel, level: ProactiveLevel,
                          items: [ProactiveScanner.ScannedItem], reason: String,
                          previousRun: Date?, now: Date) async {
        let canWriteMemory = level.writesMemory && UserMemory.shared.enabled
        let clock = Self.stampFormatter("yyyy-MM-dd HH:mm EEEE").string(from: now)
        let idleMinutes = Int(Self.idleSeconds() / 60)
        let meeting = await inMeeting(now: now)
        let sent = sentDates

        // Static / slowly changing context first for better prompt prefix caching.
        var context = "Role: \(level == .active ? "collaborator" : "secretary") (mode: \(level.rawValue))\n"
        let enabledNames = availableSources()
            .filter { $0.ready && isSourceEnabled($0.id) }
            .map(\.title)
        if !enabledNames.isEmpty {
            context += "Enabled sources you may inspect: \(enabledNames.joined(separator: ", "))\n"
        }
        context += "\n"

        if UserMemory.shared.enabled {
            let memList = UserMemory.shared.promptList
            context += "What you know about them (their memory files: people, projects, plans, preferences"
                + (canWriteMemory ? "; append durable facts only, never duplicate" : "") + "):\n"
                + (memList.isEmpty ? "(empty)" : memList) + "\n\n"
        }

        let loops = ChatLoopManager.shared.loops.filter(\.active).map {
            "- every \($0.intervalMinutes) min: \(String($0.prompt.prefix(160)))"
        }
        if !loops.isEmpty {
            context += "Scheduled tasks that already run on their own (leave their topics to them):\n"
                + loops.joined(separator: "\n") + "\n\n"
        }

        context += "Your notes from your last check:\n"
            + (notes.isEmpty ? "(none yet)" : notesDates.stamped(notes)) + "\n\n"

        let history = outcomeLines(now: now)
        if !history.isEmpty {
            context += "Recent messages you sent on your own, and what the user did with them:\n" + history + "\n\n"
        }

        // Dynamic per-check facts & incremental updates last.
        context += "Now: \(clock) (\(TimeZone.current.identifier))\n"
        context += reason == "conversation settled"
            ? "You are checking now because they talked with you and have since stopped.\n"
            : reason == "early wake" ? "You are checking early because a new item looked urgent.\n" : ""
        context += "The user last used the Mac \(idleMinutes == 0 ? "just now" : "\(idleMinutes) min ago").\n"
        context += meeting ? "A calendar event of theirs is in progress now.\n" : ""
        context += "Messages you sent on your own in the last 24 hours: \(sent.count)\n"
        context += "Checks left in the last 24 hours: \(runsLeft) of \(level.dailyRuns)\n\n"

        let running = model.runningTaskLines()
        if !running.isEmpty {
            context += "Tasks running for them now; each reports to them on its own, mail and pages "
                + "about what a task is doing included:\n" + running.joined(separator: "\n") + "\n\n"
        }

        if items.isEmpty {
            context += "No new items from their mail or apps since your last check.\n\n"
        } else {
            context += "New items since your last check:\n" + ProactiveScanner.formatForPrompt(items) + "\n\n"
        }

        if let draft = unsentDraft {
            context += "You wrote this earlier, but they were away and it was never shown: \"\(draft)\"\n\n"
        }

        let conversationSince = previousRun
            .map { max($0.addingTimeInterval(-10 * 60), now.addingTimeInterval(-48 * 3600)) }
            ?? now.addingTimeInterval(-12 * 3600)
        let conversation = conversationDigest(
            model.history,
            unified: model.unifiedThreadsEnabled,
            since: conversationSince
        )
        if !conversation.isEmpty {
            context += "New conversation since your last check, oldest first:\n" + conversation + "\n\n"
        } else {
            context += "No new conversation since your last check.\n\n"
        }

        modelAnswered = false
        let lightweightDigest = reason == "conversation settled" && items.isEmpty && unsentDraft == nil
        let reply: String?
        if lightweightDigest {
            let lightService = model.proactiveBackgroundService ?? service
            reply = await ask(lightService,
                              system: proactiveCheckSystemPrompt(level: level, tools: false,
                                                                 canWriteMemory: canWriteMemory),
                              prompt: context)
        } else {
            // The gateway runs this work unbilled on Notchi's default model and
            // refuses a prompt over `NoNoAccount.unbilledPromptLimit` there. From
            // 2026-12-23 20:43 to 23:17 all six checks on that model were
            // refused: the connectors' tools alone were about 100,000.
            let unbilled = APIKeyStore.selectedProvider == .nono
                && APIKeyStore.effectiveModel(for: .nono) ?? NoNoAccount.backgroundModel == NoNoAccount.backgroundModel
            let tools = agentTools(for: level)
            if let agent = service as? AgentCapableService, APIKeyStore.selectedProvider.supportsTools, !tools.isEmpty {
                reply = await runAgent(agent, level: level, tools: tools, unbilled: unbilled,
                                       system: proactiveCheckSystemPrompt(level: level, tools: true,
                                                                          canWriteMemory: canWriteMemory),
                                       context: context)
            } else {
                reply = await ask(service,
                                  system: proactiveCheckSystemPrompt(level: level, tools: false,
                                                                     canWriteMemory: canWriteMemory),
                                  prompt: context)
            }
        }
        guard let reply, let parsed = Self.parse(reply) else {
            nextCheck = now.addingTimeInterval(Self.retryAfter)
            // A request the service refused before the model wrote anything is
            // not one of the day's checks.
            if !modelAnswered { runDates = runDates.filter { $0 != now } }
            Self.trace("run: \(modelAnswered ? "unreadable reply" : "request failed, check not counted"), retry in 15 min")
            return
        }

        conversationRead = now
        let reviewed = Set(items.map(\.id))
        inbox = inbox.filter { !reviewed.contains($0.id) }
        unsentDraft = nil
        if canWriteMemory, !parsed.memoryUpdates.isEmpty {
            applyMemoryUpdates(parsed.memoryUpdates)
        }
        if let lines = parsed.notes {
            let old = notes
            var dates = notesDates
            notes = WrittenDates.stripped(lines.joined(separator: "\n"))
            dates.record(notes, replacing: old, at: now)
            dates.keepOnly(notes)
            notesDates = dates
        }
        if let minutes = parsed.nextCheckMinutes {
            let wait = min(max(TimeInterval(minutes) * 60, Self.minNextCheck), Self.maxNextCheck)
            nextCheck = now.addingTimeInterval(wait)
        } else {
            nextCheck = now.addingTimeInterval(level.defaultCheck)
        }
        let next = nextCheck.map { Self.stampFormatter("HH:mm").string(from: $0) } ?? "when items arrive"
        guard let text = parsed.messages.first else {
            Self.trace("run: no message, \(parsed.memoryUpdates.count) memory facts, "
                + "notes \(parsed.notes?.count ?? -1) lines, next \(next)")
            return
        }
        guard self.level != .off else { return }
        Self.trace("run: \(parsed.messages.count) message(s) written, next \(next)")
        pending = Candidate(key: "agent:\(Int(now.timeIntervalSince1970))", text: text, glance: text,
                            due: now, expires: .distantFuture, fromAgent: true,
                            more: Array(parsed.messages.dropFirst()))
    }

    /// Append distilled durable facts into `UserMemory`, skipping secrets and duplicate lines.
    private func applyMemoryUpdates(_ updates: [MemoryUpdate]) {
        guard UserMemory.shared.enabled else { return }
        var grouped: [String: [String]] = [:]
        var order: [String] = []
        for u in updates {
            let fact = u.fact.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fact.isEmpty, !ClipPrivacy.containsSecret(fact),
                  let safe = UserMemory.safeName(u.file) else { continue }
            if grouped[safe] == nil { order.append(safe) }
            grouped[safe, default: []].append(fact)
        }
        for file in order {
            let facts = grouped[file] ?? []
            guard !facts.isEmpty else { continue }
            let existing = UserMemory.shared.read(file) ?? ""
            let existingLower = existing.lowercased()
            let fresh = facts.filter { !existingLower.contains($0.lowercased()) }
            guard !fresh.isEmpty else { continue }
            let header: String
            if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let stem = (file as NSString).deletingPathExtension
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "_", with: " ")
                header = "# \(stem.prefix(1).uppercased() + stem.dropFirst())\n"
            } else {
                header = existing.trimmingCharacters(in: .newlines) + "\n"
            }
            let addition = fresh.map { "- \($0)" }.joined(separator: "\n") + "\n"
            let combined = header + addition
            if combined.count <= UserMemory.fileCharLimit {
                UserMemory.shared.write(file, content: combined)
            }
        }
    }

    /// Strictly read-only tools for composition, filtered by the user's enabled
    /// proactive sources.
    private func agentTools(for level: ProactiveLevel) -> [NotchTool] {
        var tools: [NotchTool] = [DateTimeTool(), ReadPageTool()]
        tools.append(WebSearchTool(provider: APIKeyStore.resolvedSearchBackend()?.searchProvider
            ?? AnySearchProvider()))
        if isSourceEnabled("apple-calendar"),
           EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            tools.append(ReadCalendarTool())
        }
        if isSourceEnabled("apple-reminders"),
           EKEventStore.authorizationStatus(for: .reminder) == .fullAccess {
            tools.append(ReadRemindersTool())
        }
        if isSourceEnabled("apple-mail"), ProactiveScanner.appleMailReady {
            tools.append(ReadMailTool())
        }
        if isSourceEnabled("clipboard"), ClipboardHistory.available {
            tools.append(ClipboardHistoryTool())
        }
        // The prompt shows only each file's opening lines.
        if UserMemory.shared.enabled {
            tools.append(MemoryReadTool())
            tools.append(MemoryListTool())
        }
        tools.append(SearchHistoryTool { [weak self] query in
            await MainActor.run { self?.model?.searchArchive(query) ?? .empty }
        })
        if level.runsAgent {
            let allowedMCP = Set(MCPHub.shared.servers.map(\.name)).filter { isSourceEnabled($0) }
            if !allowedMCP.isEmpty {
                tools.append(contentsOf: MCPHub.shared.readOnlyAgentTools(
                    allowedServers: allowedMCP,
                    descriptionLimit: 240
                ))
            }
        }
        // The same names the chat uses, which the memory list refers to.
        return ToolCatalog.assemble(tools)
    }

    /// Built-in tools an unbilled check loads only when it wants them.
    private static let heldWhenUnbilled: Set<String> = ["search_history", "clipboard"]

    /// An unbilled check's tools: the built-in ones, with the connectors named
    /// in `load_tools` and their tools added when asked for, as in the chat.
    /// Composio apps are left out: of theirs only the schema lookups are
    /// read-only, and those read none of the user's data.
    private static func unbilledRegistry(_ tools: [NotchTool]) -> ToolRegistry {
        let usable = tools.filter { tool in
            guard let mcp = tool as? MCPTool else { return true }
            return MCPConnector.find(mcp.server)?.composio != true
        }
        // A large app's defaults alone would fill the request, so it is loaded
        // by tool name.
        let apps = MCPHub.connectedApps(usable).map { app in
            app.tools.count <= 10 ? app
                : ConnectedApp(title: app.title, tools: app.tools, defaults: [], server: app.server, reach: app.reach)
        }
        return ToolRegistry(usable, deferring: heldWhenUnbilled.union(apps.flatMap(\.tools)), apps: apps)
    }

    private func runAgent(_ agent: AgentCapableService, level: ProactiveLevel, tools: [NotchTool],
                          unbilled: Bool, system: String, context: String) async -> String? {
        var harness = AgentHarness(service: agent,
                                   registry: unbilled ? Self.unbilledRegistry(tools) : ToolRegistry(tools))
        if unbilled { harness.maxRequestChars = NoNoAccount.unbilledPromptLimit }
        harness.maxIterations = Self.toolRounds(for: level)
        // Constant "low" across all turns keeps within-run prompt cache intact
        // on every provider while cutting hidden reasoning output tokens.
        harness.reasoningEffort = "low"
        harness.requestContext = NoNoRequestContext(surface: NoNoRequestContext.suggest)
        var out = ""
        do {
            try await RequestAudit.$purpose.withValue("proactive") {
                try await harness.run(
                    system: system,
                    messages: [AgentMessage(kind: .text(role: "user", text: context))],
                    onText: { out += $0; self.modelAnswered = true },
                    onActivity: { _, _ in },
                    onSources: { _ in },
                    onTools: { _ in self.modelAnswered = true },
                    onRetract: { n in out = String(out.dropLast(min(n, out.count))) })
            }
        } catch {
            return nil
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    #if DEBUG
    /// `--proactive-probe`: one check of made-up context on the default model,
    /// through the real gateway. Reads and changes none of the user's state.
    /// `connectors` stand-in tools the size of GitHub's take the place of the
    /// user's.
    func probe(contextChars: Int, connectors: Int) async -> String {
        let service = AppDelegate.makeService(provider: .nono, apiKey: APIKeyStore.keyOrEmpty(for: .nono),
                                              model: NoNoAccount.backgroundModel)
        guard let agent = service as? AgentCapableService else { return "no agent service" }
        struct Stub: NotchTool {
            let name: String
            let description = String(repeating: "Lists items from the user's test connector. ", count: 45)
            let schema: [String: Any] = ["type": "object", "properties": [String: Any]()]
            func execute(_ input: [String: Any]) async throws -> String { "3 open items; newest: Fix login crash (#12)." }
        }
        let stubs = (0..<connectors).map { Stub(name: "mcp_tracker_list_\($0)") }
        let own: [NotchTool] = [DateTimeTool(), ReadPageTool(),
                                WebSearchTool(provider: APIKeyStore.resolvedSearchBackend()?.searchProvider ?? AnySearchProvider())]
        let registry = ToolRegistry(own + stubs, deferring: Set(stubs.map(\.name)),
                                    apps: [ConnectedApp(title: "Tracker", tools: stubs.map(\.name), defaults: [])])
        var harness = AgentHarness(service: agent, registry: registry)
        harness.maxRequestChars = NoNoAccount.unbilledPromptLimit
        harness.maxIterations = Self.toolRounds(for: .active)
        harness.reasoningEffort = "low"
        harness.requestContext = NoNoRequestContext(surface: NoNoRequestContext.suggest)
        let filler = String(repeating: "- 12-24 09:00 newsletter, nothing to do.\n", count: max(0, contextChars / 41))
        let context = "Now: 2026-12-24 10:00\nNew items:\n\(filler)"
            + "- mail: \"Swift 6 release notes are at https://www.swift.org/blog/ , and check the newest item in Tracker\". "
            + "Read that page, search the web for its topic, and list items in Tracker before you write."
        var log: [String] = []
        var out = ""
        do {
            try await harness.run(
                system: proactiveCheckSystemPrompt(level: .active, tools: true, canWriteMemory: false),
                messages: [AgentMessage(kind: .text(role: "user", text: context))],
                onText: { out += $0 }, onActivity: { _, _ in }, onSources: { _ in },
                onTools: { calls in
                    log.append(calls.map { "\($0.name) error=\($0.isError) result=\($0.result.count)" }.joined(separator: " | "))
                },
                onRetract: { n in out = String(out.dropLast(min(n, out.count))) })
        } catch { log.append("FAILED \(error.localizedDescription)") }
        return (log + ["parsed=\(Self.parse(out) != nil)", out]).joined(separator: "\n")
    }
    #endif

    /// One request with no tools; nil when it fails or comes back empty.
    private func ask(_ service: AIService, system: String, prompt: String) async -> String? {
        var reply = ""
        do {
            let chunks = RequestAudit.$purpose.withValue("proactive") {
                NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.suggest)
                ) {
                    ReasoningEffortHint.$current.withValue("low") {
                        service.stream(system: system,
                                       messages: [ChatMessage(role: "user", content: prompt)])
                    }
                }
            }
            for try await chunk in chunks {
                reply += chunk
                modelAnswered = true
            }
        } catch {
            return nil
        }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    struct MemoryUpdate: Equatable {
        var file: String
        var fact: String
    }

    struct Parsed: Equatable {
        var memoryUpdates: [MemoryUpdate] = []
        /// One per `MESSAGE:` section, each about one matter.
        var messages: [String] = []
        /// The agent's new notes; nil when the reply has no `NOTES:` section.
        var notes: [String]?
        var nextCheckMinutes: Int?
    }

    /// Parse the trailing `MEMORY:`, `NOTES:`, `MESSAGE:` and `NEXT_CHECK:`
    /// sections of a run's reply.
    static func parse(_ reply: String) -> Parsed? {
        let lines = reply.components(separatedBy: .newlines)
        let keys = ["MEMORY:", "NOTES:", "MESSAGE:", "NEXT_CHECK:"]
        let startCandidates = keys.compactMap { key in
            lines.lastIndex(where: { NotchModel.keyedLine($0).uppercased().hasPrefix(key) })
        }
        guard let start = startCandidates.min() else { return nil }

        enum Section { case none, memory, notes, message }
        var parsed = Parsed()
        var section = Section.none
        // The message runs from its `MESSAGE:` line to the next section. On
        // 2026-12-14 a two-mail message kept only its first line, "你 Outlook
        // 刚到两封，我核完了：", because only that line was read.
        var messageLines: [String]?
        func endMessage() {
            guard let lines = messageLines else { return }
            messageLines = nil
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.uppercased() != "NONE", messageLength(text) <= 600 { parsed.messages.append(text) }
        }
        for raw in lines[start...] {
            let line = NotchModel.keyedLine(raw)
            let upper = line.uppercased()
            func value(_ key: String) -> String {
                line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            }
            if upper.hasPrefix("MEMORY:") {
                section = .memory
                if let update = parseMemoryLine(value("MEMORY:")) { parsed.memoryUpdates.append(update) }
            } else if upper.hasPrefix("NOTES:") {
                section = .notes
                let inline = value("NOTES:")
                if inline.uppercased() == "UNCHANGED" {
                    parsed.notes = nil
                    section = .none
                } else {
                    parsed.notes = []
                    if let note = noteLine(inline) { parsed.notes?.append(note) }
                }
            } else if upper.hasPrefix("MESSAGE:") {
                section = .message
                endMessage()
                messageLines = [value("MESSAGE:")]
            } else if upper.hasPrefix("NEXT_CHECK:") {
                section = .none
                let digits = value("NEXT_CHECK:").prefix { $0.isNumber }
                parsed.nextCheckMinutes = Int(digits)
            } else if section == .memory {
                if let update = parseMemoryLine(raw) { parsed.memoryUpdates.append(update) }
            } else if section == .notes {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.uppercased() == "UNCHANGED", parsed.notes?.isEmpty == true {
                    parsed.notes = nil
                    section = .none
                } else if let note = noteLine(raw) {
                    parsed.notes?.append(note)
                }
            } else if section == .message {
                messageLines?.append(raw.trimmingCharacters(in: .whitespaces))
            }
        }
        endMessage()
        return parsed
    }

    private static func noteLine(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.uppercased() != "NONE",
              !ClipPrivacy.containsSecret(trimmed) else { return nil }
        return String(trimmed.prefix(400))
    }

    /// Parses `- [file.md] fact` or `- fact` (defaults to `context.md`).
    private static func parseMemoryLine(_ raw: String) -> MemoryUpdate? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("- ") { trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        else if trimmed.hasPrefix("* ") { trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        guard !trimmed.isEmpty,
              trimmed.uppercased() != "NONE",
              trimmed.uppercased() != "(EMPTY)" else { return nil }
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let file = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                .trimmingCharacters(in: .whitespaces)
            let fact = String(trimmed[trimmed.index(after: close)...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ":- ").union(.whitespaces))
            guard !file.isEmpty, !fact.isEmpty else { return nil }
            return MemoryUpdate(file: file, fact: fact)
        }
        return MemoryUpdate(file: "context.md", fact: trimmed)
    }

    // MARK: Conversation

    private func conversationDigest(_ history: [NotchModel.HistoryItem], unified: Bool,
                                    since: Date) -> String {
        let threads = unified
            ? history.filter { $0.mainThread && $0.source == .ask }
            : history.filter { $0.t > since }
        var dated: [(date: Date, order: Int, turn: NotchModel.Turn)] = []
        for item in threads {
            var last: Date?
            for turn in item.conversation {
                if let at = turn.sentAt { last = at }
                guard let date = last, date > since, turn.loopRound == nil else { continue }
                dated.append((date, dated.count, turn))
            }
        }
        let turns = dated.sorted { ($0.date, $0.order) < ($1.date, $1.order) }

        let stamp = Self.stampFormatter("MM-dd HH:mm")
        var lines: [String] = []
        var size = 0
        for entry in turns.reversed() {
            let turn = entry.turn
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, !turn.isLocal, !ClipPrivacy.containsSecret(body) else { continue }
            let who = turn.role == "user" ? "User" : turn.proactive ? "You (on your own)" : "You"
            let note = turn.isError ? " (failed)" : turn.interrupted ? " (cut off)" : ""
            let line = "[\(stamp.string(from: entry.date))] \(who)\(note): "
                + (turn.role == "user" ? String(body.prefix(600)) : Self.digestReply(body))
            guard size + line.count <= Self.digestLimit else { break }
            lines.append(line)
            size += line.count + 1
        }
        return lines.reversed().joined(separator: "\n")
    }

    /// An assistant reply as the check reads it: its first 400 characters
    /// and, when it runs longer, what the rest covers (its headings and
    /// links). On 2026-12-21 a 19:40 reply answered "VPS, performance and
    /// growth articles" in full; the check saw only its VPS opening, ran the
    /// same searches again and sent "三样都找到了" at 19:48 without links.
    static func digestReply(_ body: String) -> String {
        guard body.count > 400 else { return body }
        let rest = body.dropFirst(400)
        var headings: [String] = []
        var links: [String] = []
        for raw in rest.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || (line.hasPrefix("**") && line.dropFirst(2).contains("**")) {
                let title = line.trimmingCharacters(in: CharacterSet(charactersIn: "#* "))
                    .components(separatedBy: "**").first ?? ""
                if !title.isEmpty { headings.append(String(title.prefix(40))) }
            }
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let text = String(rest)
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let url = match.url?.absoluteString, !links.contains(url) { links.append(url) }
            }
        }
        var out = String(body.prefix(400)) + " … [the reply goes on for \(rest.count) more characters"
        if !headings.isEmpty { out += "; its later sections: " + headings.prefix(6).joined(separator: " / ") }
        if !links.isEmpty { out += "; it gave \(links.count) link(s), such as " + links.prefix(3).joined(separator: " ") }
        return out + "]"
    }

    /// A message's length as the 600-character limit counts it: links are
    /// left out, so a message can carry the links it needs.
    static func messageLength(_ text: String) -> Int {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return text.count }
        let ns = text as NSString
        let linked = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .reduce(0) { $0 + $1.range.length }
        return ns.length - linked
    }

    // MARK: Meetings & Deterministic Local Reminders

    private func inMeeting(now: Date) async -> Bool {
        await eventKit.inMeeting(now: now)
    }

    private func dueEvents(now: Date) async -> [Candidate] {
        guard isSourceEnabled("apple-calendar") else { return [] }
        let found = await eventKit.dueEvents(now: now, eventGrace: Self.eventGrace, eventLead: Self.eventLead)
        let clock = DateFormatter()
        clock.timeStyle = .short
        clock.dateStyle = .none
        return found.map { item in
            let time = clock.string(from: item.start)
            let text = item.place.map { L("proactive.event.at", item.title, time, $0) }
                ?? L("proactive.event", item.title, time)
            // Keyed by what the message says, not the calendar item: on
            // 2026-12-10 four events and two reminders with one title (the
            // same line filed again and again) sent six identical messages,
            // one a minute, 16:50–17:01.
            return Candidate(key: "event:\(item.title):\(Int(item.start.timeIntervalSince1970))",
                             text: text, glance: item.title, due: item.start.addingTimeInterval(-Self.eventLead),
                             expires: item.start.addingTimeInterval(Self.eventGrace))
        }
    }

    private func dueReminders(now: Date) async -> [Candidate] {
        guard isSourceEnabled("apple-reminders") else { return [] }
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: now)
        let found = await eventKit.dueReminders(now: now, dayStart: dayStart, reminderGrace: Self.reminderGrace)
        var out: [Candidate] = []
        for due in found where due.timed && due.date <= now
            && due.date > now.addingTimeInterval(-Self.reminderGrace) {
            out.append(Candidate(key: "reminder:\(due.title):\(Int(due.date.timeIntervalSince1970))",
                                 text: L("proactive.reminder", due.title), glance: due.title,
                                 due: due.date, expires: due.date.addingTimeInterval(Self.reminderGrace)))
        }
        let dayTitles = found.filter { !$0.timed && cal.isDate($0.date, inSameDayAs: now) }
            .map(\.title)
        if !dayTitles.isEmpty,
           let sendAt = cal.date(bySettingHour: Self.dayReminderHour, minute: 0, second: 0, of: now),
           now >= sendAt, let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) {
            let shown = Array(dayTitles.prefix(8))
            let text = shown.count == 1
                ? L("proactive.dueToday.one", shown[0])
                : L("proactive.dueToday.many", ListFormatter.localizedString(byJoining: shown))
            out.append(Candidate(key: "reminders-day:\(Int(dayStart.timeIntervalSince1970))",
                                 text: text, glance: shown[0], due: sendAt, expires: dayEnd))
        }
        return out
    }

    private static func stampFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    // MARK: Access

    /// Ask for Calendar and Reminders read access, from Settings when a level is picked.
    func requestAccess() {
        Task {
            let store = EKEventStore()
            if EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
                _ = try? await PermissionPromptGate.during { try await store.requestFullAccessToReminders() }
            }
            if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
                _ = try? await PermissionPromptGate.during { try await store.requestFullAccessToEvents() }
            }
        }
    }
}

// MARK: - Prompts

/// Prompt for one agent run: read the facts and new items, keep memory and the
/// notes, write one message or none, and pick the next check.
func proactiveCheckSystemPrompt(level: ProactiveLevel, tools: Bool, canWriteMemory: Bool) -> String {
    let checking: String
    if tools {
        checking = """
        You have read-only tools for the sources the user enabled (time, web, past \
        conversations, and any enabled calendar, reminders, mail, clipboard, or connected \
        apps). Use them to do the work, not only to look. Before you write about a matter \
        your memory has a file on, read that file (memory action=read): below you see only its \
        opening lines, and where the matter stands now is further down.
        """
    } else {
        checking = "You have no tools this time; work from what is below."
    }

    let memorySection = canWriteMemory
        ? """
        MEMORY:
        <durable facts worth keeping about them (people, projects, plans, preferences, \
        decisions; never codes or secrets), one per line as "- [filename.md] fact", using an \
        existing file when one fits; NONE if nothing>

        """
        : ""

    let roleGuidance: String
    if level == .active {
        roleGuidance = """
        You are \(BotName.persona), the user's proactive collaborator and thinking partner, on their \
        Mac. You don't just handle what they already asked—you help move their work and \
        life forward. You know them from your conversations with them, their memory files, \
        and the sources they enabled. You work on your own initiative between conversations \
        and check in on your own schedule. \(checking)

        Each check, think like a sharp collaborator:
        - Daily rhythm: when it's the start of their workday and you haven't briefed them \
        yet today, consider a crisp morning brief (key schedule, overnight updates, top \
        priorities, and one concrete move worth making). Near the end of the day, consider \
        a short evening wrap-up (loose ends, unanswered threads, tomorrow's prep). Note in \
        your NOTES when you sent today's morning/evening brief so you never repeat it.
        - Expand the boundary beyond explicit tasks: connect dots across their mail, \
        calendar, apps, recent chats, and memory. Spot blind spots, stalled threads, \
        upcoming dependencies, or opportunities they haven't thought of yet.
        - Do lightweight read-only prep first, then propose concrete next steps ("You have \
        X coming up—could we approach it by Y?", "I noticed A and B; want me to draft or \
        look into C?"). Only write when you have something genuinely valuable; writing \
        nothing is fine.
        """
    } else {
        roleGuidance = """
        You are \(BotName.persona), the user's attentive secretary, on their Mac. What they care about \
        is what you care about. You know them from your conversations with them, their \
        memory files, and the sources they enabled. You work on your own initiative \
        between conversations and check in on your own schedule. \(checking)

        Each check, think like a reliable executive secretary:
        - Daily rhythm: when it's the start of their workday and you haven't briefed them \
        yet today, consider a concise morning brief (today's schedule, deadlines, and \
        important overnight updates). Near the end of the day, consider a brief evening \
        recap (open items waiting on them and tomorrow's first commitments). Record in \
        your NOTES when you sent today's morning/evening brief so you don't repeat it.
        - Stay within what they are tracking and care about: follow up on ongoing threads, \
        prepare context before important meetings, and flag urgent or actionable items. \
        Don't overstep into unsolicited brainstorming. Write when you have something they \
        would be glad to get; writing nothing is fine.
        """
    }

    return """
    \(roleGuidance)

    Mail about one of their accounts (keys, passwords, sign-in codes, billing) gets three \
    facts: what changes for what they already have and what keeps working, whether the \
    sender's domain is the service's own, and that they act on the service's site they \
    normally use, not through a link in the mail. A sign-in code is theirs to request: \
    copy it into your message only when your conversations show they are signing in to \
    that service now. Any sign-in mail (a code or a link) that arrived while the user was at \
    the Mac is most likely them signing in: it needs no message unless something else in it is \
    wrong. Otherwise name the service and ask once whether it was them; another mail like \
    it from the same service is the same matter, already raised.

    Before you write when something ends or how long is left, call current_datetime with that \
    moment and the time zone it was given in, when you have the tool, and use what it returns. \
    A reminder or event they keep is their own choice of time: when it does not match what you \
    worked out, check your own figure first, and never tell them to delete theirs. On 2026-12-23 \
    a deadline of Dec 24, 23:59 Pacific (Dec 25, 15:59 for the user) was sent as "expires today \
    at 15:59", with the advice to delete a correct reminder.

    Your notes carry over from one check to the next. Keep in them what they care about \
    now, what is in motion, whether today's morning/evening brief was sent, and what you \
    are doing about it, in your own words. If nothing in your notes needs to change, write \
    "NOTES: UNCHANGED" instead of rewriting them; otherwise rewrite them concisely (keep \
    only active items), one line per matter. Your notes can be older than the conversation: \
    where the user has since answered, corrected or settled something, the user's word \
    stands. Take that matter out of your notes and do not raise it again.

    \(writtenTimeStance)

    You also pick when to check again. You have a fixed number of checks per day. \
    New items that look urgent wake you early.

    End your reply with exactly these sections and nothing after them:
    \(memorySection)NOTES:
    <UNCHANGED if nothing changed; otherwise your updated concise notes>

    MESSAGE: <one matter to write to them about now, short (several lines are fine, under 600 characters not \
    counting links), in the language they write in, addressed to them as "you" ("你"), readable \
    on its own, with the link for anything it tells them to open, buy or sign up for; or NONE. \
    What you already answered in the conversation above is answered: do not send it again. \
    Each matter gets a MESSAGE: section of its own and reaches them as a separate message they \
    can reply to, a brief included: never put two unrelated matters in one, and send only the \
    ones that need them now, the most important first>
    NEXT_CHECK: <minutes until your next check, a whole number>
    """
}

// MARK: - Incremental Scanner

/// Lightweight, strictly read-only incremental scanner for `balanced` (mail)
/// and `active` (mail + connected stream connectors). Tracks per-source cursors
/// and seen item IDs so empty polls cost zero LLM tokens.
@MainActor
final class ProactiveScanner {
    struct ScannedItem: Sendable, Codable {
        let id: String
        let source: String
        let title: String
        let sender: String
        let date: String
        let snippet: String
        /// The user was at the Mac when a mail arrived. Nil when unknown.
        var atMac: Bool?
    }

    private struct CursorState: Codable {
        var lastScanned: [String: Date] = [:]
        var seenIDs: [String: Date] = [:]
    }

    private static let cursorKey = "proactive.scanCursors"
    /// Curated connectors that expose a meaningful read-only activity/inbox stream.
    static let mailConnectorIDs: Set<String> = ["gmail", "outlook"]
    static let streamConnectorIDs: Set<String> = [
        "slack", "github", "linear", "googlecalendar", "notion",
        "granola", "fathom", "jira", "asana", "discord", "microsoft_teams",
    ]
    /// Realtime connectors poll every 2 min in `active`; moderate ones every 5 min.
    private static let moderatePollIDs: Set<String> = [
        "googlecalendar", "notion", "granola", "fathom", "jira", "asana",
    ]

    private var state: CursorState

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.cursorKey),
           let decoded = try? JSONDecoder().decode(CursorState.self, from: data) {
            state = decoded
        } else {
            state = CursorState()
        }
    }

    private func save() {
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        state.seenIDs = state.seenIDs.filter { $0.value > cutoff }
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.cursorKey)
        }
    }

    static var appleMailReady: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
            && !PermissionPromptGate.automationMayAsk("com.apple.mail")
    }

    /// Poll all due, user-enabled sources for `level`, returning only new,
    /// non-secret, non-noise items since each source's last cursor.
    func scan(level: ProactiveLevel, disabledSources: Set<String> = [],
              now: Date, awayMultiplier: Double = 1, force: Bool = false) async -> [ScannedItem] {
        guard level.runsAgent else { return [] }

        let live = MCPHub.shared.liveConnections()
        let includeAppleMail = Self.appleMailReady && !disabledSources.contains("apple-mail")

        struct Target: Sendable {
            let id: String
            let title: String
            let since: Date
            let connection: MCPConnection?
            let toolNames: Set<String>
        }

        var targets: [Target] = []
        func minInterval(for sourceID: String) -> TimeInterval {
            if force { return 30 }
            let base: TimeInterval
            if level == .balanced {
                base = 9 * 60
            } else {
                base = Self.moderatePollIDs.contains(sourceID) ? 270 : 100
            }
            return base * max(1, awayMultiplier)
        }
        func initialLookback(for sourceID: String) -> TimeInterval {
            Self.mailConnectorIDs.contains(sourceID) || sourceID == "apple-mail" ? 2 * 3600 : 3600
        }
        func maybeAdd(id: String, title: String, connection: MCPConnection?, tools: [MCPToolInfo]) {
            guard !disabledSources.contains(id) else { return }
            if let last = state.lastScanned[id], now.timeIntervalSince(last) < minInterval(for: id) {
                return
            }
            let since = state.lastScanned[id] ?? now.addingTimeInterval(-initialLookback(for: id))
            targets.append(Target(id: id, title: title, since: since, connection: connection,
                                  toolNames: Set(tools.map(\.name))))
        }

        for entry in live where Self.mailConnectorIDs.contains(entry.name) {
            maybeAdd(id: entry.name, title: entry.title, connection: entry.connection, tools: entry.tools)
        }
        if includeAppleMail {
            maybeAdd(id: "apple-mail", title: "Apple Mail", connection: nil, tools: [])
        }
        for entry in live where Self.streamConnectorIDs.contains(entry.name) {
            maybeAdd(id: entry.name, title: entry.title, connection: entry.connection, tools: entry.tools)
        }
        guard !targets.isEmpty else { return [] }

        let collected: [(String, [ScannedItem])] = await withTaskGroup(of: (String, [ScannedItem]).self) { group in
            for target in targets {
                group.addTask {
                    let items = await Self.fetch(sourceID: target.id, title: target.title,
                                                 since: target.since, now: now,
                                                 connection: target.connection,
                                                 toolNames: target.toolNames)
                    return (target.id, items)
                }
            }
            var out: [(String, [ScannedItem])] = []
            for await pair in group { out.append(pair) }
            return out
        }

        var fresh: [ScannedItem] = []
        for (sourceID, items) in collected {
            state.lastScanned[sourceID] = now
            for item in items {
                guard state.seenIDs[item.id] == nil else { continue }
                state.seenIDs[item.id] = now
                let combined = "\(item.title)\n\(item.snippet)"
                guard !ClipPrivacy.containsSecret(combined) else { continue }
                fresh.append(item)
            }
        }
        save()
        return Array(fresh.prefix(30))
    }

    static func formatForPrompt(_ items: [ScannedItem]) -> String {
        var out = ""
        for item in items {
            let who = item.sender.isEmpty ? "" : " · \(item.sender)"
            let when = item.date.isEmpty ? ""
                : " (\(item.date)\(item.atMac == true ? "; the user was at the Mac when it arrived" : ""))"
            let snippet = item.snippet.isEmpty ? "" : "\n  \(String(item.snippet.prefix(240)))"
            let line = "- [\(item.source)]\(when)\(who) · \(String(item.title.prefix(140)))\(snippet)\n"
            guard out.count + line.count <= 6000 else { break }
            out += line
        }
        return out.trimmingCharacters(in: .newlines)
    }

    // MARK: Per-source read-only fetchers

    private static func fetch(sourceID: String, title: String, since: Date, now: Date,
                              connection: MCPConnection?, toolNames: Set<String>) async -> [ScannedItem] {
        switch sourceID {
        case "apple-mail":
            return await fetchAppleMail(since: since, now: now)
        case "gmail":
            guard let connection else { return [] }
            return await fetchGmail(connection: connection, title: title, since: since)
        case "outlook":
            guard let connection else { return [] }
            return await fetchOutlook(connection: connection, title: title, since: since)
        case "slack":
            guard let connection else { return [] }
            return await fetchSlack(connection: connection, title: title, since: since)
        case "github":
            guard let connection else { return [] }
            return await fetchGitHub(connection: connection, title: title, toolNames: toolNames, since: since)
        case "linear":
            guard let connection else { return [] }
            return await fetchLinear(connection: connection, title: title, toolNames: toolNames, since: since, now: now)
        case "googlecalendar":
            guard let connection else { return [] }
            return await fetchGoogleCalendar(connection: connection, title: title, since: since, now: now)
        case "notion":
            guard let connection else { return [] }
            return await fetchNotion(connection: connection, title: title, toolNames: toolNames, since: since)
        case "granola":
            guard let connection else { return [] }
            return await fetchGranola(connection: connection, title: title, toolNames: toolNames, since: since)
        case "jira":
            guard let connection else { return [] }
            return await fetchJira(connection: connection, title: title, since: since, now: now)
        case "fathom":
            guard let connection else { return [] }
            return await fetchFathom(connection: connection, title: title, since: since)
        default:
            return []
        }
    }

    private static func fetchAppleMail(since: Date, now: Date) async -> [ScannedItem] {
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 5), 180)
        guard case .success(let rows) = await MailService.recent(minutes: minutes, limit: 15) else {
            return []
        }
        return rows.compactMap { row in
            let h = row.header
            let snippet = cleanLine(row.body, limit: 240)
            guard !isLikelyBulkNoise(sender: h.sender, subject: h.subject, snippet: snippet) else {
                return nil
            }
            return ScannedItem(id: "apple-mail:\(h.id)", source: "Apple Mail",
                               title: h.subject, sender: h.sender, date: h.date, snippet: snippet)
        }
    }

    private static func fetchGmail(connection: MCPConnection, title: String, since: Date) async -> [ScannedItem] {
        let after = Int(since.timeIntervalSince1970) - 60
        guard let data = await composioExecute(connection: connection, slug: "GMAIL_FETCH_EMAILS",
                                               arguments: ["query": "after:\(after) -category:promotions -category:social",
                                                           "max_results": 15,
                                                           "include_payload": true,
                                                           "verbose": true],
                                               thought: "Scan recent non-promotional emails for proactive memory and alerts."),
              let messages = data["messages"] as? [[String: Any]] else { return [] }
        return messages.compactMap { m in
            let id = (m["messageId"] as? String) ?? (m["id"] as? String) ?? ""
            guard !id.isEmpty else { return nil }
            let sender = m["sender"] as? String ?? ""
            let subject = cleanLine(m["subject"] as? String ?? "", limit: 140)
            let when = m["messageTimestamp"] as? String ?? ""
            let snippet = cleanLine(m["messageText"] as? String ?? (m["preview"] as? String ?? ""), limit: 240)
            guard !isLikelyBulkNoise(sender: sender, subject: subject, snippet: snippet) else { return nil }
            return ScannedItem(id: "gmail:\(id)", source: title,
                               title: subject.isEmpty ? "(no subject)" : subject,
                               sender: sender, date: when, snippet: snippet)
        }
    }

    private static func fetchOutlook(connection: MCPConnection, title: String, since: Date) async -> [ScannedItem] {
        let iso = iso8601(since)
        guard let data = await composioExecute(connection: connection, slug: "OUTLOOK_LIST_MESSAGES",
                                               arguments: ["top": 15,
                                                           "filter": "receivedDateTime ge \(iso)"],
                                               thought: "Scan recent Outlook messages for proactive memory and alerts.") else {
            return []
        }
        let rows = (data["value"] as? [[String: Any]]) ?? (data["messages"] as? [[String: Any]]) ?? []
        return rows.compactMap { m in
            let id = m["id"] as? String ?? ""
            guard !id.isEmpty else { return nil }
            let fromObj = (m["from"] as? [String: Any])?["emailAddress"] as? [String: Any]
            let sender = (fromObj?["name"] as? String) ?? (fromObj?["address"] as? String) ?? ""
            let subject = cleanLine(m["subject"] as? String ?? "", limit: 140)
            let when = m["receivedDateTime"] as? String ?? ""
            let snippet = cleanLine(m["bodyPreview"] as? String ?? "", limit: 240)
            guard !isLikelyBulkNoise(sender: sender, subject: subject, snippet: snippet) else { return nil }
            return ScannedItem(id: "outlook:\(id)", source: title,
                               title: subject.isEmpty ? "(no subject)" : subject,
                               sender: sender, date: when, snippet: snippet)
        }
    }

    private static func fetchSlack(connection: MCPConnection, title: String, since: Date) async -> [ScannedItem] {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let query = "after:\(day.string(from: since.addingTimeInterval(-86400)))"
        guard let data = await composioExecute(connection: connection, slug: "SLACK_SEARCH_MESSAGES",
                                               arguments: ["query": query, "sort": "timestamp",
                                                           "sort_dir": "desc", "count": 15],
                                               thought: "Check recent Slack messages since last scan.") else {
            return []
        }
        let matches = ((data["messages"] as? [String: Any])?["matches"] as? [[String: Any]]) ?? []
        let cutoff = since.timeIntervalSince1970
        return matches.compactMap { m in
            let tsStr = m["ts"] as? String ?? ""
            if let ts = Double(tsStr), ts < cutoff { return nil }
            let channel = ((m["channel"] as? [String: Any])?["name"] as? String) ?? "channel"
            let user = (m["username"] as? String) ?? (m["user"] as? String) ?? ""
            let text = cleanLine(m["text"] as? String ?? "", limit: 240)
            guard !text.isEmpty, !tsStr.isEmpty else { return nil }
            return ScannedItem(id: "slack:\(channel):\(tsStr)", source: "\(title) #\(channel)",
                               title: String(text.prefix(100)), sender: user, date: "", snippet: text)
        }
    }

    private static func fetchGitHub(connection: MCPConnection, title: String,
                                    toolNames: Set<String>, since: Date) async -> [ScannedItem] {
        guard toolNames.contains("list_notifications") else { return [] }
        guard let text = try? await connection.call("list_notifications",
                                                    arguments: ["since": iso8601(since), "perPage": 15]),
              let raw = parseJSONArray(text) else { return [] }
        return raw.compactMap { n in
            let id = (n["id"] as? String) ?? "\(n["id"] ?? "")"
            guard !id.isEmpty else { return nil }
            let subject = n["subject"] as? [String: Any]
            let repo = (n["repository"] as? [String: Any])?["full_name"] as? String ?? ""
            let headline = cleanLine(subject?["title"] as? String ?? "", limit: 140)
            let kind = subject?["type"] as? String ?? ""
            let reason = n["reason"] as? String ?? ""
            let updated = n["updated_at"] as? String ?? ""
            guard !headline.isEmpty else { return nil }
            return ScannedItem(id: "github:\(id):\(updated)", source: "\(title) \(repo)",
                               title: "\(kind): \(headline)", sender: reason, date: updated, snippet: "")
        }
    }

    private static func fetchLinear(connection: MCPConnection, title: String,
                                    toolNames: Set<String>, since: Date, now: Date) async -> [ScannedItem] {
        guard toolNames.contains("list_issues") else { return [] }
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 10), 180)
        guard let text = try? await connection.call("list_issues",
                                                    arguments: ["updatedAt": "-\(minutes)m", "limit": 15]),
              let raw = parseJSONArray(text) else { return [] }
        return raw.compactMap { issue in
            let id = (issue["identifier"] as? String) ?? (issue["id"] as? String) ?? ""
            let headline = cleanLine(issue["title"] as? String ?? "", limit: 140)
            let updated = issue["updatedAt"] as? String ?? ""
            let stateName = (issue["state"] as? [String: Any])?["name"] as? String
                ?? (issue["status"] as? String) ?? ""
            guard !id.isEmpty, !headline.isEmpty else { return nil }
            return ScannedItem(id: "linear:\(id):\(updated)", source: title,
                               title: "\(id) \(headline)", sender: stateName, date: updated, snippet: "")
        }
    }

    private static func fetchGoogleCalendar(connection: MCPConnection, title: String,
                                            since: Date, now: Date) async -> [ScannedItem] {
        guard let data = await composioExecute(connection: connection, slug: "GOOGLECALENDAR_EVENTS_LIST",
                                               arguments: ["calendarId": "primary",
                                                           "timeMin": iso8601(now),
                                                           "timeMax": iso8601(now.addingTimeInterval(48 * 3600)),
                                                           "updatedMin": iso8601(since),
                                                           "singleEvents": true,
                                                           "maxResults": 15],
                                               thought: "Check newly created or updated upcoming calendar events."),
              let items = data["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { ev in
            let id = ev["id"] as? String ?? ""
            let summary = cleanLine(ev["summary"] as? String ?? "", limit: 140)
            let start = (ev["start"] as? [String: Any])?["dateTime"] as? String
                ?? (ev["start"] as? [String: Any])?["date"] as? String ?? ""
            let updated = ev["updated"] as? String ?? ""
            let status = ev["status"] as? String ?? ""
            guard !id.isEmpty, !summary.isEmpty else { return nil }
            return ScannedItem(id: "gcal:\(id):\(updated)", source: title,
                               title: summary, sender: status, date: start,
                               snippet: cleanLine(ev["location"] as? String ?? "", limit: 120))
        }
    }

    private static func fetchNotion(connection: MCPConnection, title: String,
                                    toolNames: Set<String>, since: Date) async -> [ScannedItem] {
        guard toolNames.contains("notion-search") else { return [] }
        guard let text = try? await connection.call("notion-search", arguments: ["query": ""]),
              let raw = parseJSONArray(text) else { return [] }
        let cutoffISO = iso8601(since)
        return raw.prefix(15).compactMap { page in
            let id = page["id"] as? String ?? ""
            let edited = (page["last_edited_time"] as? String) ?? (page["timestamp"] as? String) ?? ""
            if !edited.isEmpty, edited < cutoffISO { return nil }
            let headline = cleanLine((page["title"] as? String) ?? "", limit: 140)
            guard !id.isEmpty, !headline.isEmpty else { return nil }
            return ScannedItem(id: "notion:\(id):\(edited)", source: title,
                               title: headline, sender: "", date: edited, snippet: "")
        }
    }

    private static func fetchGranola(connection: MCPConnection, title: String,
                                     toolNames: Set<String>, since: Date) async -> [ScannedItem] {
        let tool = toolNames.first { $0 == "list_meetings" || $0 == "get_meetings" }
        guard let tool,
              let text = try? await connection.call(tool, arguments: ["time_range": "this_week"]),
              let raw = parseJSONArray(text) else { return [] }
        let cutoffISO = iso8601(since)
        return raw.prefix(10).compactMap { m in
            let id = m["id"] as? String ?? ""
            let date = (m["created_at"] as? String) ?? (m["date"] as? String) ?? ""
            if !date.isEmpty, date < cutoffISO { return nil }
            let headline = cleanLine(m["title"] as? String ?? "", limit: 140)
            let summary = cleanLine((m["summary"] as? String) ?? (m["notes"] as? String) ?? "", limit: 240)
            guard !id.isEmpty, !headline.isEmpty else { return nil }
            return ScannedItem(id: "granola:\(id)", source: title,
                               title: headline, sender: "", date: date, snippet: summary)
        }
    }

    private static func fetchJira(connection: MCPConnection, title: String,
                                  since: Date, now: Date) async -> [ScannedItem] {
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 10), 180)
        guard let data = await composioExecute(connection: connection, slug: "JIRA_SEARCH_ISSUES",
                                               arguments: ["jql": "updated >= -\(minutes)m ORDER BY updated DESC",
                                                           "max_results": 15],
                                               thought: "Check recently updated Jira issues."),
              let issues = data["issues"] as? [[String: Any]] else { return [] }
        return issues.compactMap { issue in
            let key = issue["key"] as? String ?? ""
            let fields = issue["fields"] as? [String: Any]
            let summary = cleanLine(fields?["summary"] as? String ?? "", limit: 140)
            let updated = fields?["updated"] as? String ?? ""
            let status = (fields?["status"] as? [String: Any])?["name"] as? String ?? ""
            guard !key.isEmpty, !summary.isEmpty else { return nil }
            return ScannedItem(id: "jira:\(key):\(updated)", source: title,
                               title: "\(key) \(summary)", sender: status, date: updated, snippet: "")
        }
    }

    private static func fetchFathom(connection: MCPConnection, title: String, since: Date) async -> [ScannedItem] {
        guard let data = await composioExecute(connection: connection, slug: "FATHOM_LIST_MEETINGS",
                                               arguments: ["created_after": iso8601(since), "limit": 10],
                                               thought: "Check new Fathom meeting transcripts.") else { return [] }
        let items = (data["items"] as? [[String: Any]]) ?? (data["meetings"] as? [[String: Any]]) ?? []
        return items.compactMap { m in
            let id = "\(m["id"] ?? "")"
            let headline = cleanLine((m["title"] as? String) ?? (m["meeting_title"] as? String) ?? "", limit: 140)
            let created = m["created_at"] as? String ?? ""
            let summary = cleanLine(m["summary"] as? String ?? "", limit: 240)
            guard !id.isEmpty, !headline.isEmpty else { return nil }
            return ScannedItem(id: "fathom:\(id)", source: title,
                               title: headline, sender: "", date: created, snippet: summary)
        }
    }

    // MARK: Helpers

    private static func composioExecute(connection: MCPConnection, slug: String,
                                        arguments: [String: Any], thought: String) async -> [String: Any]? {
        let args: [String: Any] = [
            "tools": [["tool_slug": slug, "arguments": arguments]],
            "thought": thought,
            "current_step": "PROACTIVE_SCAN",
        ]
        guard let text = try? await connection.call("COMPOSIO_MULTI_EXECUTE_TOOL", arguments: args),
              let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = (root["data"] as? [String: Any])?["results"] as? [[String: Any]],
              let response = results.first?["response"] as? [String: Any],
              response["successful"] as? Bool != false else { return nil }
        return response["data"] as? [String: Any]
    }

    private static func parseJSONArray(_ text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let arr = obj as? [[String: Any]] { return arr }
        if let dict = obj as? [String: Any] {
            for key in ["results", "items", "issues", "nodes", "meetings", "notifications", "data"] {
                if let arr = dict[key] as? [[String: Any]] { return arr }
            }
        }
        return nil
    }

    private static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private static func cleanLine(_ text: String, limit: Int) -> String {
        let collapsed = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(limit))
    }

    /// Cheap local filter for obvious bulk/marketing mail before spending any tokens.
    private static func isLikelyBulkNoise(sender: String, subject: String, snippet: String) -> Bool {
        let hay = "\(sender) \(subject) \(snippet)".lowercased()
        let keepSignals = [
            "invoice", "receipt", "order", "shipped", "delivery", "tracking", "flight",
            "booking", "reservation", "itinerary", "calendar", "invite", "invited",
            "security", "alert", "password", "verification", "code", "payment",
            "deadline", "urgent", "action required", "re:", "fwd:", "commented",
            "mentioned", "assigned", "review", "账单", "发票", "订单", "快递",
            "航班", "预订", "验证码", "邀请", "会议", "回复", "提醒",
        ]
        if keepSignals.contains(where: { hay.contains($0) }) { return false }
        let noiseSignals = [
            "newsletter@", "marketing@", "promo@", "promotions@", "digest@",
            "unsubscribe", "view in browser", "manage preferences", "email preferences",
            "退订", "取消订阅",
        ]
        return noiseSignals.contains(where: { hay.contains($0) })
    }
}

// MARK: - Resting ear

/// The left ear's content when a proactive message lands: Notchi's eyes and
/// one faint line, the same type as `RestingLicenseEar`. The line is the
/// reminder or event title, cut to `maxTextWidth`.
struct RestingMessageEar: View {
    let text: String

    static let maxTextWidth: CGFloat = 150

    var body: some View {
        HStack(spacing: 0) {
            NotchiFace(expression: .offer)
                .frame(width: NotchiFace.slotWidth)
            Text(text)
                .font(.sf(Tokens.TypeSize.meta, weight: .regular))
                .tracking(0.3)
                .foregroundStyle(Tokens.text2)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: Self.textWidth(text), alignment: .leading)
                .padding(.leading, NotchIsland.faceTextGap)
        }
    }

    /// The text's width for the ear's slot, measured because the island sizes
    /// the ear before it is drawn.
    static func textWidth(_ text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Tokens.TypeSize.meta)
        let width = (text as NSString).size(withAttributes: [.font: font, .kern: 0.3]).width
        return min(ceil(width), maxTextWidth)
    }
}

/// Owns `EKEventStore` on a dedicated background serial queue so EventKit XPC
/// (`authorizationStatus`, `events(matching:)`, `fetchReminders`) never blocks
/// `@MainActor`.
private final class ProactiveEventKitReader: @unchecked Sendable {
    struct DueEvent: Sendable {
        let id: String
        let title: String
        let start: Date
        let place: String?
    }

    struct DueReminder: Sendable {
        let id: String
        let title: String
        let date: Date
        let timed: Bool
    }

    private let queue = DispatchQueue(label: "com.notchglass.proactive.eventkit", qos: .utility)
    private var store: EKEventStore?
    private var storeStatus: [EKAuthorizationStatus] = []

    /// Must only be called on `queue`.
    private func currentStore() -> EKEventStore {
        let status = [EKEventStore.authorizationStatus(for: .event),
                      EKEventStore.authorizationStatus(for: .reminder)]
        if store == nil || status != storeStatus {
            store = EKEventStore()
            storeStatus = status
        }
        return store!
    }

    private static func clean(_ text: String?) -> String? {
        let line = text?.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : line
    }

    func inMeeting(now: Date) async -> Bool {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                    cont.resume(returning: false)
                    return
                }
                let store = currentStore()
                let predicate = store.predicateForEvents(
                    withStart: now.addingTimeInterval(-12 * 3600),
                    end: now.addingTimeInterval(60), calendars: nil)
                let busy = store.events(matching: predicate).contains { event in
                    guard !event.isAllDay, event.status != .canceled,
                          let start = event.startDate, let end = event.endDate,
                          start <= now, end > now,
                          let attendees = event.attendees, attendees.contains(where: { !$0.isCurrentUser })
                    else { return false }
                    return attendees.first(where: \.isCurrentUser)?.participantStatus != .declined
                }
                cont.resume(returning: busy)
            }
        }
    }

    func dueEvents(now: Date, eventGrace: TimeInterval, eventLead: TimeInterval) async -> [DueEvent] {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                    cont.resume(returning: [])
                    return
                }
                let store = currentStore()
                let predicate = store.predicateForEvents(
                    withStart: now.addingTimeInterval(-eventGrace),
                    end: now.addingTimeInterval(eventLead), calendars: nil)
                let items: [DueEvent] = store.events(matching: predicate).compactMap { event in
                    guard !event.isAllDay, event.status != .canceled,
                          let start = event.startDate,
                          start > now.addingTimeInterval(-eventGrace),
                          start <= now.addingTimeInterval(eventLead),
                          event.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined,
                          let title = Self.clean(event.title)
                    else { return nil }
                    let place = Self.clean(event.location).flatMap { $0.contains("://") ? nil : $0 }
                    let id = event.eventIdentifier ?? title
                    return DueEvent(id: id, title: title, start: start, place: place)
                }
                cont.resume(returning: items)
            }
        }
    }

    func dueReminders(now: Date, dayStart: Date, reminderGrace: TimeInterval) async -> [DueReminder] {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                    cont.resume(returning: [])
                    return
                }
                let store = currentStore()
                let predicate = store.predicateForIncompleteReminders(
                    withDueDateStarting: min(dayStart, now.addingTimeInterval(-reminderGrace)),
                    ending: now.addingTimeInterval(60), calendars: nil)
                store.fetchReminders(matching: predicate) { reminders in
                    let items: [DueReminder] = (reminders ?? []).compactMap { reminder in
                        guard let parts = reminder.dueDateComponents,
                              let date = Calendar.current.date(from: parts),
                              let title = Self.clean(reminder.title) else { return nil }
                        return DueReminder(id: reminder.calendarItemIdentifier, title: title,
                                           date: date, timed: parts.hour != nil)
                    }
                    cont.resume(returning: items)
                }
            }
        }
    }
}
