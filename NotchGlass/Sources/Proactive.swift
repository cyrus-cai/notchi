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
/// 4. Agent run (`runCheck`), at its own `NEXT_CHECK` or on an early wake; and
///    `settleAfter` after the user's last message in a conversation, then on
///    the conversation alone, without tools and outside `dailyRuns`. The
///    generation model acts as the user's secretary: it reads the inbox with the
///    facts (time, idle, meeting, what it sent and how the user answered, runs
///    left, its own notes, the conversation, memory). It writes memory facts,
///    rewrites its notes, writes one message or none, and names its next
///    check (`NEXT_CHECK`).
///
/// Fixed rules: nothing runs on `off`; `dailyRuns` caps the runs with tools.
/// While the user is away from the Mac, a scheduled check waits; an early wake
/// and a conversation still run when a chat channel (Telegram, Signal, Feishu)
/// carries the main thread to their phone, and wait when none does. Everything
/// else is the agent's judgment.
@MainActor
final class ProactiveEngine: ObservableObject {
    static let shared = ProactiveEngine()

    @Published var level: ProactiveLevel = .stored {
        didSet {
            guard level != oldValue else { return }
            ProactiveLevel.stored = level
            if level == .off { pending = nil; unsentDraft = nil }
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

    /// The line under a source whose looks have failed for an hour: when it was
    /// last read. Nil otherwise.
    func failureNote(_ id: String, now: Date = Date()) -> String? {
        guard level.scanInterval != nil, isSourceEnabled(id),
              let failure = scanner.failure(of: id, now: now) else { return nil }
        guard let last = failure.last else { return L("proactive.sources.neverRead") }
        let f = DateFormatter()
        f.locale = NotchModel.localeForInterfaceLanguage()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDate(last, inSameDayAs: now) ? "jmm" : "MMMdjmm")
        return L("proactive.sources.lastRead", f.string(from: last))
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
    /// The most items kept waiting. A check reads about twenty, so this is
    /// days of backlog; what passes it is counted (`inboxLeftOut`) and the
    /// agent is told.
    private static let inboxLimit = 200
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
    private var scanner = ProactiveScanner()

    /// The AI message waiting for the user to be at the Mac.
    private var pending: Candidate?
    /// A message written and not shown yet; the next run decides whether it
    /// still holds. Saved when it is written and cleared when it goes out: on
    /// 2026-12-26 a message written at 18:45:03 was lost to a restart at 18:45:05.
    private var unsentDraft: String? {
        get { UserDefaults.standard.string(forKey: Self.unsentDraftKey) } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.unsentDraftKey) } // internal-state: proactive engine state
    }
    private static let unsentDraftKey = "proactive.unsentDraft"

    /// The run under way, saved until it ends in any way. One still here at
    /// launch was cut off by a quit (`resumeCutOffRun`).
    private struct OpenRun: Codable {
        let at: Date
        let early: Bool
        let conversationOnly: Bool
        let lastRunBefore: Date?
        let nextBefore: Date?
    }
    private var openRun: OpenRun? {
        get { UserDefaults.standard.data(forKey: Self.openRunKey).flatMap { try? JSONDecoder().decode(OpenRun.self, from: $0) } } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.openRunKey) } // internal-state: proactive engine state
    }
    private static let openRunKey = "proactive.openRun"

    /// An early check whose reply was lost is due again at `nextCheck`, also
    /// while the user is away.
    private var earlyRetry: Bool {
        get { UserDefaults.standard.bool(forKey: Self.earlyRetryKey) } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.earlyRetryKey) } // internal-state: proactive engine state
    }
    private static let earlyRetryKey = "proactive.earlyRetry"
    /// Serial queue for runs so `UserMemory` writes never overlap.
    private var job: Task<Void, Never>?
    private var processing = false
    /// The current run's model has written text or called a tool.
    private var modelAnswered = false
    private var scanning = false
    private var isAwayForScan = false
    private var scanOnReturn = false
    /// The last early check called for by an item of a catch-up.
    private var lastCatchUpWake: Date?
    /// Run the agent at the next chance instead of at `nextCheck`.
    /// Kept across a relaunch: the urgent item is still in the saved inbox.
    private var wakeNow: Bool {
        get { UserDefaults.standard.bool(forKey: Self.wakeKey) } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.wakeKey) } // internal-state: proactive engine state
    }
    private static let wakeKey = "proactive.wakeNow"
    /// A wake is waiting for a free run; its trace line is already written.
    private var wakeHeld = false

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
        resumeCutOffRun()
        let t = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Puts back what a quit interrupted. A run cut off is due again and
    /// still counts in `dailyRuns`, so a run that ends the app cannot repeat
    /// without end. A message written and not shown goes to the next check. On 2026-12-27 a check on a mail with a 02:41 deadline
    /// began at 01:50:05, the app restarted at 01:50:12, and nothing ran again.
    private func resumeCutOffRun() {
        if let run = openRun {
            openRun = nil
            lastRun = run.lastRunBefore
            if run.conversationOnly {
                nextCheck = run.nextBefore
            } else {
                nextCheck = Date()
                if run.early { wakeNow = true }
            }
            Self.trace("run cut off by a restart: due again")
        }
        if unsentDraft != nil {
            wakeNow = true
            Self.trace("restart: unsent message returned to the agent")
        }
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
        /// The event's meeting (`MeetingLink`).
        var join: MeetingJoin? = nil
        /// Written by the agent (waits while the user is away).
        var fromAgent = false
        /// The run's other messages, one matter each, posted right after
        /// `text` as messages of their own.
        var more: [String] = []
        /// What the run settles once its message is out: its notes and the
        /// items it read. A message that never goes out leaves both as they
        /// were, so the notes cannot say it was sent.
        var onSent: (@MainActor () -> Void)? = nil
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
            let before = seen
            defer { if seen != before { self.seen = seen } }
            for candidate in candidates where seen[candidate.key] == nil {
                if candidate.expires < now {
                    seen[candidate.key] = now
                    continue
                }
                guard self.level != .off else { return }
                if candidate.fromAgent, Self.idleSeconds() >= Self.awayAfter,
                   self.model?.phoneChannels.isEmpty != false { continue }
                guard self.model?.canPostProactiveMessage == true else { return }
                guard self.post(candidate, now: now) else { return }
                seen[candidate.key] = now
                // One message a minute at most.
                return
            }
        }
    }

    /// Writes `candidate` into the thread. Only the last post announces
    /// itself, with the first message's line: one banner for the whole set.
    private func post(_ candidate: Candidate, now: Date) -> Bool {
        var sent: [String] = []
        messages: for (i, text) in candidate.texts.enumerated() {
            let parts = candidate.fromAgent ? Self.parts(of: text) : [text]
            for (j, part) in parts.enumerated() {
                guard model?.postProactiveMessage(
                    part, glance: candidate.glance,
                    announce: i == candidate.texts.count - 1 && j == parts.count - 1,
                    join: candidate.join) == true else { break messages }
                if j == 0 { sent.append(text) }
            }
        }
        guard !sent.isEmpty else { return false }
        guard candidate.fromAgent else { return true }
        Self.trace("message sent (\(sent.count))")
        sentDates = sentDates + sent.map { _ in now }
        outcomes = Array((outcomes + sent.map { Outcome(text: $0, sentAt: now) }).suffix(Self.outcomeLimit))
        pending = nil
        unsentDraft = nil
        candidate.onSent?()
        return true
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
                ($0.text == text || Self.parts(of: $0.text).contains(text ?? "")) && Date().timeIntervalSince($0.sentAt) < Self.replyWindow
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
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), // internal-state: inbox
                                      forKey: Self.inboxKey)
        }
    }

    /// Items dropped because `inboxLimit` were already waiting, since the last
    /// check that was told.
    private var inboxLeftOut: Int {
        get { UserDefaults.standard.integer(forKey: Self.inboxLeftOutKey) } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.inboxLeftOutKey) } // internal-state: proactive engine state
    }
    private static let inboxLeftOutKey = "proactive.inboxLeftOut"

    /// The item that set `wakeNow`. The check it woke reads it first, however
    /// long the backlog is.
    private var wakeItem: String? {
        get { UserDefaults.standard.string(forKey: Self.wakeItemKey) } // internal-state: proactive engine state
        set { UserDefaults.standard.set(newValue, forKey: Self.wakeItemKey) } // internal-state: proactive engine state
    }
    private static let wakeItemKey = "proactive.wakeItem"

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
            self.tellExpired()
            guard !items.isEmpty else { return }
            self.collect(items, now: now)
            // Mail the user has read already calls for no early check, and a
            // catch-up for one an hour at most.
            let caughtUp = self.lastCatchUpWake.map { now.timeIntervalSince($0) < 3600 } ?? false
            await self.scoreForWake(items.filter { $0.read != true && !(caughtUp && $0.late == true) }, now: now)
        }
    }

    /// Takes a source whose sign-in expired off the connected list and writes
    /// one message with its Connect card. A thread that is busy gets it after
    /// a later look.
    private func tellExpired() {
        for id in scanner.expiredSources {
            guard level.scanInterval != nil, isSourceEnabled(id), let connector = MCPConnector.find(id) else { continue }
            let auth = MCPConnectorAuth.shared
            guard !auth.isWaiting(id) else { continue }
            // Already off the list: an answer that ran into it has said so.
            guard auth.connected.contains(id) else {
                scanner.markExpiryTold(id)
                continue
            }
            let line = L("connector.signInExpired", connector.title)
            let card = "```connector\n{\"type\":\"connector\",\"id\":\"\(id)\"}\n```"
            guard model?.postProactiveMessage(
                line + "\n\n" + card, glance: line,
                localizedParts: [.key("connector.signInExpired", .string(connector.title)), .raw(card)]) == true else { return }
            scanner.markExpiryTold(id)
            auth.markLost(connector)
            Self.trace("scan: \(id) has to be connected again, told")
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
        let over = max(0, box.count - Self.inboxLimit)
        if over > 0 {
            box.removeFirst(over)
            inboxLeftOut += over
        }
        inbox = box
        if nextCheck == nil { nextCheck = now.addingTimeInterval(level.defaultCheck) }
        Self.trace("scan: \(items.count) new, inbox \(box.count)\(over > 0 ? ", \(over) oldest left out" : "")")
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
        guard !items.isEmpty else { return }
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
            if best >= Self.wakeScore {
                wakeItem = item.id
                if item.late == true { lastCatchUpWake = now }
                break
            }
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
        // A message still waiting to be posted comes first: its notes and
        // items are settled when it goes out.
        guard level.dailyRuns > 0, !processing, pending == nil,
              let model, let service = model.proactiveService else { return }
        let away = Self.idleSeconds() >= Self.awayAfter
        // Away from the Mac is not out of reach: the main thread goes to their
        // phone. On 2026-12-25 the user was out from 17:13 on and wrote from
        // Telegram three times; seven urgent wakes in those nine hours ran nothing.
        if away, model.phoneChannels.isEmpty {
            if wakeNow, !wakeHeld { Self.trace("run held: away, no phone channel") }
            wakeHeld = wakeNow
            return
        }
        let scheduled = (!away || earlyRetry) && (nextCheck.map { $0 <= now } ?? false)
        // The user talked with Notchi since the last run and has stopped: what
        // they said is what they care about now.
        let settled = NotchModel.lastUserMessageAt
            .map { $0 > (lastRun ?? .distantPast) && now.timeIntervalSince($0) >= Self.settleAfter } ?? false
        guard wakeNow || scheduled || settled else { return }
        // After a conversation the check reads the conversation only: one short
        // request without tools, not counted in `dailyRuns`. The waiting items
        // scored low and keep their scheduled check. On 2026-12-24 such checks
        // read them with the full tools: one took the day's last run at 19:40,
        // and a bank's new-device mail at 19:52 waited until 20:44.
        let agentDue = runsLeft > 0 && (wakeNow || scheduled)
        let conversationOnly = !agentDue && settled && unsentDraft == nil
        guard conversationOnly || runsLeft > 0 else {
            // The wake stays set and runs once a run is free again.
            if wakeNow, !wakeHeld { Self.trace("run held: no runs left today") }
            wakeHeld = wakeNow
            return
        }
        let reason = conversationOnly || !(wakeNow || scheduled) ? "conversation settled"
            : wakeNow ? "early wake" : "scheduled"
        let nextBefore = nextCheck, lastRunBefore = lastRun
        var items = conversationOnly ? [] : inbox
        if !conversationOnly, let i = items.firstIndex(where: { $0.id == wakeItem }) {
            items.insert(items.remove(at: i), at: 0)
        }
        let plannedCheck = conversationOnly ? nextCheck : nil
        let level = level
        let previousRun = conversationRead ?? lastRun
        processing = true
        openRun = OpenRun(at: now, early: wakeNow || earlyRetry, conversationOnly: conversationOnly,
                          lastRunBefore: lastRunBefore, nextBefore: nextBefore)
        if !conversationOnly {
            earlyRetry = false
            wakeNow = false
            wakeHeld = false
            runDates = runDates + [now]
        }
        // Replaced when the run finishes; a run that never does is retried.
        nextCheck = now.addingTimeInterval(Self.retryAfter)
        lastRun = now
        RequestAudit.shared.noteProactiveRun(at: now)
        Self.trace("run (\(reason)): \(conversationOnly ? "conversation only" : "\(items.count) items"), \(runsLeft) runs left")
        enqueue { [weak self] in
            guard let self else { return }
            defer {
                self.processing = false
                self.openRun = nil
            }
            if !conversationOnly {
                items = await self.withReadState(items)
                // The mail that called for this check has been read since.
                if reason == "early wake", self.unsentDraft == nil,
                   let id = self.wakeItem, items.contains(where: { $0.id == id && $0.read == true }) {
                    self.wakeItem = nil
                    self.runDates = self.runDates.filter { $0 != now }
                    self.nextCheck = nextBefore
                    self.lastRun = lastRunBefore
                    Self.trace("run dropped: the urgent mail was read, check not counted")
                    return
                }
            }
            await self.runCheck(service: service, model: model, level: level, items: items,
                                reason: reason, previousRun: previousRun, now: now,
                                conversationOnly: conversationOnly)
            // The time the agent chose for its waiting items stands.
            if let plannedCheck, plannedCheck < self.nextCheck ?? .distantFuture {
                self.nextCheck = plannedCheck
            }
        }
    }

    /// The items with the mails read since they were found marked as read,
    /// here and in the inbox. One request per mail source, no model.
    private func withReadState(_ items: [ProactiveScanner.ScannedItem]) async -> [ProactiveScanner.ScannedItem] {
        let read = await scanner.readIDs(among: items)
        guard !read.isEmpty else { return items }
        func marked(_ list: [ProactiveScanner.ScannedItem]) -> [ProactiveScanner.ScannedItem] {
            list.map { item in
                guard read.contains(item.id) else { return item }
                var item = item
                item.read = true
                return item
            }
        }
        inbox = marked(inbox)
        return marked(items)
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
                          previousRun: Date?, now: Date, conversationOnly: Bool) async {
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
        // On 2026-12-26 the notes said "morning brief sent 10:06" about a brief
        // that never went out, and every later check took it as told.
        context += (history.isEmpty ? "None of your checks has sent the user a message yet. "
            : "These are the latest messages of your checks that reached the user, up to now. ")
            + "If your notes say a check sent or asked something since the first of them and it is not here, it "
            + "never reached the user: correct the note, and write it now if it still matters. Reports of "
            + "scheduled tasks and answers in the conversation are not listed here."
            + (history.isEmpty ? "" : " Where one of them left the user something to look up and shows no reply, do "
                + "not ask for it again: look it up with your own tools and write what you found, or leave it out.")
            + "\n\n"

        // Dynamic per-check facts & incremental updates last.
        context += "Now: \(clock) (\(TimeZone.current.identifier))\n"
        context += reason == "conversation settled"
            ? "You are checking now because they talked with you and have since stopped.\n"
            : reason == "early wake" ? "You are checking early because a new item looked urgent.\n" : ""
        context += "The user last used the Mac \(idleMinutes == 0 ? "just now" : "\(idleMinutes) min ago").\n"
        if Self.idleSeconds() >= Self.awayAfter {
            let channels = model.phoneChannels
            if !channels.isEmpty {
                context += "They are away from the Mac. A message you write now goes to their phone "
                    + "(\(channels.joined(separator: ", "))) at once, at whatever hour it is. Write what they would "
                    + "want to know before they are back; keep the rest in your notes for then.\n"
            }
        }
        context += meeting ? "A calendar event of theirs is in progress now.\n" : ""
        context += "Messages you sent on your own in the last 24 hours: \(sent.count)\n"
        context += "Checks left in the last 24 hours: \(runsLeft) of \(level.dailyRuns)\n\n"

        let running = model.runningTaskLines()
        if !running.isEmpty {
            context += "Tasks running for them now; each reports to them on its own, mail and pages "
                + "about what a task is doing included:\n" + running.joined(separator: "\n") + "\n\n"
        }

        // Only what fits in the request counts as read; the rest stays in the
        // inbox and comes first next time.
        let shown = ProactiveScanner.formatForPrompt(items)
        let leftOut = conversationOnly ? 0 : inboxLeftOut
        if conversationOnly, !inbox.isEmpty {
            context += "\(inbox.count) new items from their mail or apps wait for your next full check; "
                + "this one is about the conversation.\n\n"
        } else if items.isEmpty {
            context += "No new items from their mail or apps since your last check.\n\n"
        } else {
            context += "New items since your last check:\n" + shown.text + "\n"
            let listed = items.prefix(shown.count)
            if listed.contains(where: { $0.read == true }) {
                context += "Mail marked \"already read\" has been opened by the user in their mail app. Never write to "
                    + "them about it, and leave it out of a brief, unless something in it is due today and still open.\n"
            }
            if listed.contains(where: { $0.late == true }) {
                context += "Some of these came in while their source could not be read. If you write now, put "
                    + "everything into one MESSAGE.\n"
            }
            if shown.count < items.count {
                context += "\(items.count - shown.count) more items did not fit; your next full check starts with them.\n"
            }
            context += "\n"
        }
        if leftOut > 0 {
            context += "\(leftOut) older items were dropped unread because too many were waiting.\n\n"
        }

        if let draft = unsentDraft {
            context += "You wrote this earlier, but they were away or Notchi restarted, and it was never shown: \"\(draft)\"\n\n"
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
        let reply: String?
        if conversationOnly {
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
            earlyRetry = reason == "early wake"
            // A request the service refused before the model wrote anything is
            // not one of the day's checks.
            if !modelAnswered { runDates = runDates.filter { $0 != now } }
            Self.trace("run: \(modelAnswered ? "unreadable reply" : "request failed, check not counted"), retry in 15 min")
            return
        }

        let reviewed = Set(items.prefix(shown.count).map(\.id))
        let settle: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.conversationRead = now
            self.inbox = self.inbox.filter { !reviewed.contains($0.id) }
            self.inboxLeftOut = max(0, self.inboxLeftOut - leftOut)
            if let id = self.wakeItem, reviewed.contains(id) { self.wakeItem = nil }
            guard let lines = parsed.notes else { return }
            let old = self.notes
            var dates = self.notesDates
            self.notes = WrittenDates.stripped(lines.joined(separator: "\n"))
            dates.record(self.notes, replacing: old, at: now)
            dates.keepOnly(self.notes)
            self.notesDates = dates
        }
        unsentDraft = nil
        if canWriteMemory, !parsed.memoryUpdates.isEmpty {
            applyMemoryUpdates(parsed.memoryUpdates)
        }
        if let minutes = parsed.nextCheckMinutes {
            let wait = min(max(TimeInterval(minutes) * 60, Self.minNextCheck), Self.maxNextCheck)
            nextCheck = now.addingTimeInterval(wait)
        } else {
            nextCheck = now.addingTimeInterval(level.defaultCheck)
        }
        let next = nextCheck.map { Self.stampFormatter("HH:mm").string(from: $0) } ?? "when items arrive"
        // After a catch-up one message, however many the model wrote.
        let messages = items.prefix(shown.count).contains { $0.late == true } && parsed.messages.count > 1
            ? [parsed.messages.joined(separator: "\n\n")] : parsed.messages
        guard let text = messages.first else {
            settle()
            Self.trace("run: no message, \(parsed.memoryUpdates.count) memory facts, "
                + "notes \(parsed.notes?.count ?? -1) lines, next \(next)")
            return
        }
        guard self.level != .off else { return }
        Self.trace("run: \(messages.count) message(s) written, next \(next)")
        pending = Candidate(key: "agent:\(Int(now.timeIntervalSince1970))", text: text,
                            glance: Self.parts(of: text)[0],
                            due: now, expires: .distantFuture, fromAgent: true,
                            more: Array(messages.dropFirst()), onSent: settle)
        unsentDraft = messages.joined(separator: "\n\n")
    }

    /// Append distilled durable facts into `UserMemory`, skipping secrets and duplicate lines.
    /// The lines added are listed in the sidebar, one row per check.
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
        var added: [ApprovalLog.MemoryLine] = []
        defer { ApprovalLog.shared.record(memory: added) }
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
            let lines = fresh.map { "- \($0)" }
            let combined = header + lines.joined(separator: "\n") + "\n"
            if combined.count <= UserMemory.fileCharLimit,
               UserMemory.shared.write(file, content: combined) == nil {
                added += lines.map { ApprovalLog.MemoryLine(file: file, line: WrittenDates.id(ofLine: WrittenDates.stripped($0))) }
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
        harness.replyFormat = "the closing sections your instructions ask for (NOTES:, MESSAGE:, NEXT_CHECK:), "
            + "each starting on a line of its own"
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

    #if DEBUG
    /// Long messages, a full inbox and a message that never goes out, on
    /// canned replies. Only `FeatureSelfCheck` calls it, in a copy of the app
    /// with settings of its own.
    func selfCheck(_ model: NotchModel, _ check: (String, Bool, Any) -> Void) async {
        final class Canned: AIService, @unchecked Sendable {
            var reply = ""
            var prompts: [String] = []
            func stream(system: String, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
                prompts.append(messages.last?.content ?? "")
                let reply = reply
                return AsyncThrowingStream { $0.yield(reply); $0.finish() }
            }
        }
        self.model = model
        level = .active
        let service = Canned()
        func run(_ message: String, notes: String = "UNCHANGED") async {
            service.reply = "NOTES:\n\(notes)\n\nMESSAGE: \(message)\nNEXT_CHECK: 60"
            await runCheck(service: service, model: model, level: .active, items: inbox, reason: "scheduled",
                           previousRun: nil, now: Date(), conversationOnly: false)
        }
        func posted() -> [String] { model.history.first?.conversation.filter(\.proactive).map(\.text) ?? [] }
        func paragraph(_ mark: String, _ n: Int) -> String { mark + String(repeating: "字", count: n - 1) }
        func item(_ i: Int, long: Bool) -> ProactiveScanner.ScannedItem {
            .init(id: "sample-\(i)", source: "Mail", title: "Sample \(i)#", sender: "a@example.com",
                  date: "2026-12-26T08:00:00Z", snippet: String(repeating: "x", count: long ? 240 : 5))
        }

        // 900 characters.
        notes = "old note"
        inbox = [item(0, long: false)]
        let long = [paragraph("A", 300), paragraph("B", 298), paragraph("C", 298)].joined(separator: "\n\n")
        await run(long, notes: "morning brief sent")
        check("900: waits with old notes and its item", pending != nil && notes == "old note" && inbox.count == 1, notes)
        check("900: posted", pending.map { post($0, now: Date()) } == true, "")
        let two = posted()
        check("900: two parts at a paragraph end", two.count == 2 && two.first?.hasSuffix("字") == true
              && two.last?.hasPrefix("C") == true && two.joined(separator: "\n\n") == long, two.map(\.count))
        check("900: notes and item settled once sent", notes == "morning brief sent" && inbox.isEmpty, notes)
        check("900: counts as one message", sentDates.count == 1 && outcomes.count == 1, sentDates.count)
        noteReply(to: two.last, reply: "ok", answer: "fine")
        check("900: a reply to part 2 finds the message", outcomes.last?.reply == "ok", outcomes.last?.reply ?? "nil")

        // 599 characters.
        let short = paragraph("D", 599)
        await run(short)
        _ = pending.map { post($0, now: Date()) }
        check("599: one message, unchanged", posted().count == 3 && posted().last == short, posted().count)

        // More than three parts hold.
        let huge = (0..<10).map { paragraph("\($0)", 400) }.joined(separator: "\n\n")
        let three = Self.parts(of: huge)
        let kept = three.dropLast() + [three[2].components(separatedBy: "\n\n").dropLast().joined(separator: "\n\n")]
        let left = huge.count - kept.joined(separator: "\n\n").count - 2
        check("4000: three parts, the last counts the rest", three.count == 3 && three[2].hasSuffix(L("proactive.message.cut", left)),
              three[2].suffix(30))
        let one = Self.parts(of: String(repeating: "长", count: 2500))
        check("one long paragraph: every part fits", one.count == 3 && one.allSatisfy { Self.messageLength($0) <= 600 }, one.map(\.count))
        let link = "https://example.com/" + String(repeating: "a", count: 700)
        check("a long link is not cut", Self.parts(of: "看这里 " + link).count == 1, "")

        // Forty long items, and then sixty more in one scan.
        inbox = []
        service.prompts = []
        collect((100..<140).map { item($0, long: true) }, now: Date())
        check("40 items kept", inbox.count == 40, inbox.count)
        collect((140..<200).map { item($0, long: true) }, now: Date())
        check("100 items kept", inbox.count == 100, inbox.count)
        var rounds = 0
        while !inbox.isEmpty, rounds < 12 {
            await run("NONE")
            rounds += 1
        }
        let times = (100..<200).map { i in service.prompts.filter { $0.contains("Sample \(i)#") }.count }
        check("each item read once, in \(rounds) scheduled checks", inbox.isEmpty && times.allSatisfy { $0 == 1 }, Set(times))
        check("one request per check", service.prompts.count == rounds, service.prompts.count)
        let order = service.prompts.flatMap { p in (100..<200).filter { p.contains("Sample \($0)#") } }
        check("oldest first", order == Array(100..<200), "")
        check("the check is told what waits", service.prompts.first?.contains("did not fit") == true, "")
        collect((1000..<1230).map { item($0, long: false) }, now: Date())
        await run("NONE")
        check("over 200: the agent is told", service.prompts.last?.contains("30 older items were dropped") == true && inboxLeftOut == 0, inboxLeftOut)

        // Nothing sent.
        inbox = [item(1, long: false)]
        notes = "old note"
        let before = posted().count
        await run("Evening brief", notes: "evening brief sent")
        if let pending { unsentDraft = pending.texts.joined(separator: "\n\n") }
        pending = nil
        check("not sent: old notes and the item stay", notes == "old note" && inbox.count == 1 && posted().count == before, notes)
        await run("NONE", notes: "nothing new")
        check("not sent: the next check gets the draft", service.prompts.last?.contains("never shown: \"Evening brief\"") == true
              && notes == "nothing new" && inbox.isEmpty, notes)
        // A restart while a check runs, and one before its message is out.
        unsentDraft = nil
        wakeNow = false
        openRun = OpenRun(at: Date(), early: true, conversationOnly: false, lastRunBefore: nil, nextBefore: nil)
        resumeCutOffRun()
        check("restart: the early check is due again", wakeNow && openRun == nil, wakeNow)
        inbox = [item(3, long: false)]
        await run("Saved brief")
        wakeNow = false
        pending = nil
        resumeCutOffRun()
        check("restart: the unsent message goes to a check", wakeNow && unsentDraft == "Saved brief", unsentDraft ?? "nil")
        await run("Saved brief")
        _ = pending.map { post($0, now: Date()) }
        check("restart: sent once, then cleared", unsentDraft == nil && posted().last == "Saved brief", unsentDraft ?? "nil")
        await run("NONE")
        check("the check is told what reached the user", service.prompts.last?.contains("messages of your checks that reached the user") == true, "")
        wakeNow = false
        await checkSources(check)
        await checkExpired(model, check)
        await checkRemembered(check)

        // Three matters from a catch-up go out as one message.
        inbox = [item(2, long: false)]
        inbox[0].late = true
        service.reply = "NOTES:\nUNCHANGED\n\nMESSAGE: First matter.\nMESSAGE: Second matter.\nNEXT_CHECK: 60"
        pending = nil
        await runCheck(service: service, model: model, level: .active, items: inbox, reason: "scheduled",
                       previousRun: nil, now: Date(), conversationOnly: false)
        check("catch-up: one message", pending?.texts.count == 1 && pending?.texts[0].contains("First matter.") == true
              && pending?.texts[0].contains("Second matter.") == true, pending?.texts ?? [])
        pending = nil
        inbox = []
        level = .off
    }

    /// Mail sources on canned answers: failures, empty answers, pages, the
    /// 30 a check takes, a day's limit and the read state.
    private func checkSources(_ check: (String, Bool, Any) -> Void) async {
        final class Box: @unchecked Sendable {
            var fails = false
            var raw: String?
            /// Id number and arrival, newest first.
            var mails: [(n: Int, at: Date)] = []
            var read: Set<Int> = []
            var queries: [String] = []
            var pages = 0
            var pagesUntilFailure = Int.max
            func ask(_ arguments: [String: Any]) throws -> String {
                let call = ((arguments["tools"] as? [[String: Any]])?.first?["arguments"] as? [String: Any]) ?? [:]
                let query = call["query"] as? String ?? ""
                queries.append(query)
                if fails { throw URLError(.timedOut) }
                if let raw { return raw }
                let after = Double(query.components(separatedBy: "after:").last?.split(separator: " ").first ?? "") ?? 0
                let onlyRead = query.contains("is:read")
                if !onlyRead {
                    pages += 1
                    if pages > pagesUntilFailure { throw URLError(.networkConnectionLost) }
                }
                let size = call["max_results"] as? Int ?? 10
                let start = Int(call["page_token"] as? String ?? "") ?? 0
                let all = mails.filter { $0.at.timeIntervalSince1970 >= after && (!onlyRead || read.contains($0.n)) }
                let rows = all.dropFirst(start).prefix(size).map { mail -> [String: Any] in
                    ["messageId": "m\(mail.n)", "sender": "Sample <a\(mail.n)@example.com>", "subject": "Mail \(mail.n)",
                     "messageTimestamp": ISO8601DateFormatter().string(from: mail.at), "messageText": "Sample text",
                     "labelIds": read.contains(mail.n) ? ["INBOX"] : ["INBOX", "UNREAD"]]
                }
                let next = start + size < all.count ? String(start + size) : ""
                return Self.answer(["messages": Array(rows), "nextPageToken": next, "resultSizeEstimate": rows.count])
            }
            static func answer(_ data: [String: Any]) -> String {
                let root: [String: Any] = ["data": ["results": [["response": ["successful": true, "data": data]]]]]
                return String(decoding: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), as: UTF8.self)
            }
        }
        let box = Box()
        let real = scanner
        scanner = ProactiveScanner()
        defer { scanner = real }
        scanner.testSources = [("gmail", "Gmail", { _, arguments in try box.ask(arguments) })]
        let start = Date().addingTimeInterval(-40 * 3600)
        func look(_ minutes: Double) async -> [ProactiveScanner.ScannedItem] {
            await scanner.scan(level: .active, now: start.addingTimeInterval(minutes * 60), force: true)
        }
        func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }
        var got = await look(0)
        check("mail, nothing there: the time moves on", got.isEmpty && scanner.state.lastScanned["gmail"] == at(0)
              && scanner.state.failingSince["gmail"] == nil, scanner.state)
        box.fails = true
        got = await look(10)
        check("mail, failed look: the time stands still", scanner.state.lastScanned["gmail"].map { $0 <= at(0) } == true
              && scanner.state.failingSince["gmail"] == at(10), scanner.state)
        check("mail, failed for a few minutes: the row says nothing", scanner.failure(of: "gmail", now: at(50)) == nil, "")
        _ = await look(80)
        let failure = scanner.failure(of: "gmail", now: at(80))
        check("mail, failed for an hour: the row has the last time", failure?.last == at(0), failure as Any)
        box.fails = false
        box.mails = [(2, at(85)), (1, at(5))]
        got = await look(90)
        check("mail, back: what came during the failure is found", Set(got.map(\.id)) == ["gmail:m1", "gmail:m2"]
              && got.allSatisfy { $0.late == true } && scanner.failure(of: "gmail", now: at(400)) == nil, got.map(\.id))
        got = await look(95)
        check("mail: nothing comes twice", got.isEmpty, got.map(\.id))

        let shapes: [(String, [String: Any], Bool)] = [("messages: []", ["messages": [Any](), "resultSizeEstimate": 0], true),
                                                       ("no messages field", ["resultSizeEstimate": 0], true),
                                                       ("an empty answer", [:], true),
                                                       ("no list but a count", ["resultSizeEstimate": 4], false),
                                                       ("an error", ["error": "sample"], false)]
        for (i, (name, data, empty)) in shapes.enumerated() {
            box.raw = Box.answer(data)
            _ = await look(96 + Double(i))
            check("mail, \(name): \(empty ? "nothing new" : "a failure")",
                  (scanner.state.failingSince["gmail"] == nil) == empty, scanner.state.failingSince)
            scanner.state.failingSince = [:]
            scanner.state.attempted = [:]
        }
        box.raw = "not json"
        _ = await look(101)
        check("mail, an unreadable answer: a failure", scanner.state.failingSince["gmail"] != nil, "")
        box.raw = nil

        // 70 mails while it could not be read.
        box.mails = (100..<170).reversed().map { ($0, at(110 + Double($0 - 100))) }
        var takes: [[String]] = []
        for i in 0..<4 { takes.append(await look(200 + Double(i) * 5).map(\.id)) }
        check("mail, 70 waiting: 30, 30, 10, none", takes.map(\.count) == [30, 30, 10, 0], takes.map(\.count))
        check("mail, 70 waiting: each once", Set(takes.flatMap { $0 }).count == 70, "")
        check("mail, all read: the time moves on", scanner.state.lastScanned["gmail"] == at(215) && scanner.state.unfinished.isEmpty,
              scanner.state.unfinished)

        // The second page fails.
        box.mails = (200..<220).reversed().map { ($0, at(230 + Double($0 - 200) / 10)) }
        box.pagesUntilFailure = box.pages + 1
        got = await look(240)
        let first = got.count
        check("mail, a page fails: what came is kept, the time stands still", first == 15
              && scanner.state.failingSince["gmail"] != nil && scanner.state.lastScanned["gmail"].map { $0 <= at(215) } == true, first)
        box.pagesUntilFailure = .max
        got = await look(245)
        check("mail, a page failed: the rest comes next", got.count == 5, got.count)

        // Down for thirty hours.
        box.mails = [(301, at(2045)), (300, at(300))]
        box.queries = []
        got = await look(2050)
        check("mail, down for 30 hours: the last 24 only", got.map(\.id) == ["gmail:m301"], got.map(\.id))

        // Read since.
        let waiting = [401, 402].map { ProactiveScanner.ScannedItem(id: "gmail:m\($0)", source: "Gmail", title: "Mail \($0)", sender: "",
                                                                    date: "today", snippet: "", since: at(2060)) }
        box.mails = [(402, at(2062)), (401, at(2061))]
        box.read = [401]
        box.queries = []
        var ids = await scanner.readIDs(among: waiting)
        check("read state: the read one, in one request", ids == ["gmail:m401"] && box.queries.count == 1
              && box.queries[0].contains("is:read"), ids)
        box.fails = true
        ids = await scanner.readIDs(among: waiting)
        check("read state unknown: counts as unread", ids.isEmpty, ids)
        box.fails = false
        inbox = waiting
        let marked = await withReadState(waiting)
        check("read state: told to the check", marked.map(\.read) == [true, nil]
              && ProactiveScanner.formatForPrompt(marked).text.contains("; already read"),
              marked.map(\.read))
        inbox = []
        // A restart keeps the time and the failure.
        box.fails = true
        _ = await look(2070)
        let again = ProactiveScanner()
        check("mail: the time and the failure are kept over a restart", again.state.lastScanned == scanner.state.lastScanned
              && again.state.failingSince == scanner.state.failingSince, "")
    }

    /// Sources whose sign-in expired, with stand-ins for the services' answers.
    private func checkExpired(_ model: NotchModel, _ check: (String, Bool, Any) -> Void) async {
        final class Reply: @unchecked Sendable {
            private let lock = NSLock()
            private var next: Result<String, Error> = .success("")
            func set(_ reply: Result<String, Error>) { lock.withLock { next = reply } }
            func get() throws -> String { try lock.withLock { next }.get() }
        }
        let gmail = Reply(), linear = Reply()
        let auth = MCPConnectorAuth.shared
        let real = scanner, wasOff = disabledSources
        defer { scanner = real; disabledSources = wasOff; level = .active }
        disabledSources = []
        let empty = #"{"successful":true,"data":{"results":[{"response":{"successful":true,"data":{"messages":[],"resultSizeEstimate":0}}}]}}"#
        // As Composio answered on 2026-12-02, for another toolkit.
        func gone(_ kit: String) -> String {
            #"{"successful":false,"data":{"results":[{"error":"No active connection found for toolkit(s) '\#(kit)' in this session.","tool_slug":"SAMPLE","index":0}],"total_count":1,"success_count":0,"error_count":1}}"#
        }
        var minute = 0.0
        let start = Date().addingTimeInterval(-6 * 3600)
        func fresh() {
            scanner = ProactiveScanner()
            scanner.state = .init()
            scanner.testSources = [("gmail", "Gmail", { _, _ in try gmail.get() })]
            auth.checkConnect("gmail")
            auth.checkConnect("linear")
            gmail.set(.success(empty))
        }
        func look(_ times: Int = 1) async {
            for _ in 0..<times {
                minute += 5
                _ = await scanner.scan(level: .active, disabledSources: disabledSources, now: start.addingTimeInterval(minute * 60), force: true)
                tellExpired()
            }
        }
        func notices() -> [String] {
            (model.history.first?.conversation ?? []).filter { $0.proactive && $0.text.contains("```connector") }.map(\.text)
        }

        fresh()
        let before = notices().count
        await look()
        let read = scanner.state.lastScanned["gmail"]
        gmail.set(.failure(MCPError(gone("gmail"))))
        await look()
        check("expired sign-in: once is not enough", notices().count == before && auth.connected.contains("gmail"), notices())
        await look()
        let told = notices().last ?? ""
        check("expired sign-in: twice in a row gives one message with the card", notices().count == before + 1
              && told.hasPrefix(L("connector.signInExpired", "Gmail")) && told.contains(#""id":"gmail""#)
              && VisualSpecParser.parse(#"{"type":"connector","id":"gmail"}"#, language: "connector") != nil, told)
        check("expired sign-in: the app is off the connected list", !auth.connected.contains("gmail"), "")
        check("expired sign-in: the time stands still", (scanner.state.lastScanned["gmail"] ?? .distantFuture) <= (read ?? .distantPast), "")
        await look(5)
        check("expired sign-in: told once", notices().count == before + 1, notices().count)
        let kept = ProactiveScanner()
        check("expired sign-in: still told after a restart", kept.state.expiryTold == ["gmail"] && kept.expiredSources.isEmpty, kept.state.expiryTold)

        // The card's Connect does not send "continue my previous request".
        let turns = model.turns, line = model.text
        model.turns = model.history.first?.conversation ?? []
        let count = model.turns.count
        if let connector = MCPConnector.find("gmail") { model.continueAfterConnectorConnected(connector) }
        check("expired sign-in: connecting from the message asks the model nothing", model.turns.count == count && !model.turns.contains(where: \.streaming), model.turns.count)
        model.turns = turns
        model.text = line

        auth.checkConnect("gmail")
        let mail = #"{"successful":true,"data":{"results":[{"response":{"successful":true,"data":{"messages":[{"messageId":"back","sender":"a@example.com","subject":"No active connection found","messageTimestamp":"\#(ISO8601DateFormatter().string(from: start.addingTimeInterval((minute - 8) * 60)))","messageText":"No active connection found for toolkit(s) 'gmail'"}],"resultSizeEstimate":1}}}]}}"#
        gmail.set(.success(mail))
        minute += 5
        let back = await scanner.scan(level: .active, now: start.addingTimeInterval(minute * 60), force: true)
        tellExpired()
        check("expired sign-in: connected again, the scan goes on with what came meanwhile", back.map(\.id) == ["gmail:back"]
              && scanner.state.expiryTold.isEmpty && scanner.state.failingSince.isEmpty, "\(back.map(\.id)) \(scanner.state.expiryTold)")
        await look(3)
        check("expired sign-in: a mail that quotes the error is no expiry", notices().count == before + 1 && auth.connected.contains("gmail"), "")
        gmail.set(.failure(MCPError(gone("gmail"))))
        await look(2)
        check("expired sign-in: the next expiry is told again", notices().count == before + 2, notices().count)

        // Each of Composio's wordings, in the error field and anywhere else.
        for words in MCPTool.signInGoneErrors {
            func gone(_ answer: String) -> Bool { MCPTool.signInGone(server: "gmail", answer: answer) }
            let told = notices().count
            auth.checkConnect("gmail")
            gmail.set(.success(mail))
            await look(1)
            gmail.set(.failure(MCPError(#"{"successful":false,"data":{"results":[{"error":"\#(words)","index":0}]}}"#)))
            await look(1)
            check("expired sign-in, \(words): once is not enough", notices().count == told, notices().count)
            await look(1)
            check("expired sign-in, \(words): twice is told", notices().count == told + 1 && !auth.connected.contains("gmail"), notices().count)
            check("expired sign-in, \(words): at the top, or as a message",
                  gone(#"{"successful":false,"error":"\#(words)."}"#) && gone(#"{"successful":false,"error":{"message":"\#(words)"}}"#), "")
            check("expired sign-in, \(words): not in a mail, a success or the middle of an error",
                  !gone(#"{"successful":true,"data":{"results":[{"response":{"successful":true,"data":{"messages":[{"subject":"\#(words)","messageText":"\#(words)"}]}}}]}}"#)
                  && !gone(#"{"successful":false,"data":{"results":[{"error":"Server error","response":{"data":{"messageText":"\#(words)"}}}]}}"#)
                  && !gone(#"{"successful":true,"error":"\#(words)"}"#)
                  && !gone(#"{"successful":true,"data":{"results":[{"error":"\#(words)"}]}}"#)
                  && !gone(#"{"successful":false,"error":"Mail says: \#(words)"}"#) && !gone(words), "")
        }

        let passing: [(String, Error)] = [
            ("no network", URLError(.notConnectedToInternet)), ("a timeout", URLError(.timedOut)),
            ("a slow server", MCPError("tools/call took longer than 300s.")),
            ("a rate limit", MCPError(#"{"successful":false,"data":{"results":[{"error":"Rate limit exceeded (429)"}]}}"#)),
            ("a server error", MCPError("HTTP 502. Bad gateway")), ("a gateway 401", MCPError("HTTP 401. Check the Authorization header in mcp.json.")),
            ("missing rights", MCPError(#"{"successful":false,"data":{"results":[{"error":"Request had insufficient authentication scopes."}]}}"#)),
        ]
        for (name, error) in passing {
            fresh()
            await look()
            gmail.set(.failure(error))
            let had = notices().count
            await look(4)
            check("not an expiry: \(name)", notices().count == had && auth.connected.contains("gmail")
                  && scanner.state.failingSince["gmail"] != nil && scanner.state.expiredLooks.isEmpty, "\(notices().count) \(scanner.state.expiredLooks)")
        }
        fresh()
        var had = notices().count
        for _ in 0..<3 {
            gmail.set(.failure(MCPError(gone("gmail"))))
            await look()
            gmail.set(.failure(URLError(.timedOut)))
            await look()
        }
        check("expired sign-in: with other failures between, not in a row", notices().count == had, "")

        // Signs in by itself (OAuth): the second look finds no saved sign-in.
        fresh()
        scanner.testSources = [("linear", "Linear", { _, _ in try linear.get() })]
        linear.set(.failure(MCPError.signInExpired("Linear")))
        await look()
        linear.set(.failure(MCPError(MCPError.notConnectedText("Linear"))))
        await look()
        let list = MCPTool.signInGone(server: "linear", answer: "Could not refresh the Linear sign-in (HTTP 429).")
        check("expired sign-in, an app with its own sign-in: told", notices().count == had + 1 && notices().last?.contains(#""id":"linear""#) == true && !auth.connected.contains("linear"), notices().last ?? "")
        check("expired sign-in, a refresh that was put off: no expiry", !list, "")

        fresh()
        had = notices().count
        disabledSources = ["gmail"]
        gmail.set(.failure(MCPError(gone("gmail"))))
        await look(3)
        check("expired sign-in, the source is off: nothing", notices().count == had && auth.connected.contains("gmail"), "")
        disabledSources = []
        await look()
        level = .off
        await look(2)
        check("expired sign-in, messages are off: nothing", notices().count == had && auth.connected.contains("gmail"), "")
        level = .active

        fresh()
        had = notices().count
        gmail.set(.failure(MCPError(gone("gmail"))))
        auth.markLost(MCPConnector.find("gmail")!)
        await look(3)
        check("expired sign-in an answer has already told: no second message", notices().count == had, "")
    }

    /// What a check writes to memory, as the sidebar lists and deletes it.
    private func checkRemembered(_ check: (String, Bool, Any) -> Void) async {
        let memory = UserMemory.shared
        let file = "sample-check.md"
        memory.remove(file)
        let before = ApprovalLog.shared.entries.count
        applyMemoryUpdates([.init(file: file, fact: "Likes tea."), .init(file: file, fact: "Lives in Sampletown.")])
        let entry = ApprovalLog.shared.entries.first
        let lines = entry?.memory ?? []
        check("remembered: one row for the check", ApprovalLog.shared.entries.count == before + 1 && lines.count == 2, lines.count)
        check("remembered: the exact sentences", lines.compactMap { memory.line($0.line, in: $0.file) }.map { $0.hasSuffix("Likes tea.") || $0.hasSuffix("Lives in Sampletown.") } == [true, true],
              lines.map(\.file))
        let saved = entry.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check("remembered: the log has no copy of them", !saved.isEmpty && !saved.contains("tea") && !saved.contains("Sampletown"), saved)
        applyMemoryUpdates([.init(file: file, fact: "Likes tea.")])
        check("remembered: nothing new, no row", ApprovalLog.shared.entries.count == before + 1, "")
        guard lines.count == 2 else { return }
        check("remembered: one is deleted", memory.removeLine(lines[0].line, in: file)
              && memory.line(lines[0].line, in: file) == nil && memory.line(lines[1].line, in: file) != nil, memory.read(file) ?? "")
        let changed = (memory.read(file) ?? "").replacingOccurrences(of: "Sampletown", with: "Othertown")
        _ = memory.write(file, content: changed)
        check("remembered: a changed line is not deleted", !memory.removeLine(lines[1].line, in: file) && memory.read(file)?.contains("Othertown") == true,
              memory.read(file) ?? "")
        memory.remove(file)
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
            if !text.isEmpty, text.uppercased() != "NONE" { parsed.messages.append(text) }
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

    /// The length of one posted message, links not counted.
    static let partLimit = 600
    private static let partCount = 3

    /// A message as it is posted: whole when it fits `partLimit`, otherwise in
    /// up to three parts that end where a paragraph does. Until 2026-12-26 a
    /// longer message was dropped without a word. What three parts cannot hold
    /// is counted at the end of the last one.
    static func parts(of text: String) -> [String] {
        guard messageLength(text) > partLimit else { return [text] }
        var out: [String] = []
        var rest = text
        while !rest.isEmpty, out.count < partCount {
            if messageLength(rest) <= partLimit {
                out.append(rest)
                rest = ""
                break
            }
            let room = out.count == partCount - 1
                ? partLimit - L("proactive.message.cut", rest.count).count - 2 : partLimit
            let end = partEnd(in: rest, limit: room)
            out.append(String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = String(rest[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !rest.isEmpty { out[out.count - 1] += "\n\n" + L("proactive.message.cut", rest.count) }
        return out
    }

    /// Where a part of at most `limit` characters ends: after the last
    /// paragraph that fits, else the last line, sentence or word. An end in the
    /// first quarter is passed over, so a heading does not go out alone.
    private static func partEnd(in text: String, limit: Int) -> String.Index {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let links = detector?.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) } ?? []
        var hard = text.startIndex
        var used = 0
        while hard < text.endIndex {
            if let link = links.first(where: { $0.contains(hard) }) {
                hard = link.upperBound
                continue
            }
            used += text[hard].utf16.count
            if used > limit { break }
            hard = text.index(after: hard)
        }
        // The limit falls where a line ends anyway.
        if hard < text.endIndex, text[hard].isNewline { return hard }
        let head = text[..<hard]
        let least = text.index(text.startIndex, offsetBy: head.count / 4)
        func last(_ marks: [String]) -> String.Index? {
            marks.compactMap { head.range(of: $0, options: .backwards)?.upperBound }
                .filter { $0 > least }.max()
        }
        return last(["\n\n"]) ?? last(["\n"]) ?? last(["。", "！", "？", ". ", "! ", "? "]) ?? last([" "]) ?? hard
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
        // One event on two calendars is one message: the copy with the link.
        return (found.filter { $0.link != nil } + found.filter { $0.link == nil }).map { item in
            let time = clock.string(from: item.start)
            let text = item.place.map { L("proactive.event.at", item.title, time, $0) }
                ?? L("proactive.event", item.title, time)
            // Keyed by what the message says, not the calendar item: on
            // 2026-12-10 four events and two reminders with one title (the
            // same line filed again and again) sent six identical messages,
            // one a minute, 16:50–17:01.
            return Candidate(key: "event:\(item.title):\(Int(item.start.timeIntervalSince1970))",
                             text: text, glance: item.title, due: item.start.addingTimeInterval(-Self.eventLead),
                             expires: item.start.addingTimeInterval(Self.eventGrace),
                             join: item.link.map {
                                 MeetingJoin(url: $0, until: item.start.addingTimeInterval(MeetingJoin.grace))
                             })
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

    Do the looking yourself. Before a message sends the user to a page to find out what \
    happened or which part failed, open that page with read_page and write what it says; \
    send them there only for a step that needs them, or when you could not read it, and then \
    say so. On 2026-12-25 and again on 2026-12-27 the user was asked to open a public GitHub \
    run to see which job failed; the page named the job and its error.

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
    only active items), one line per matter. Write down that something was sent only when this \
    reply carries its MESSAGE. Your notes can be older than the conversation: \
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
        /// The user has read the mail in their mail app. Nil when unknown,
        /// which counts as unread.
        var read: Bool?
        /// Found on a catch-up: the source could not be read for a while, or
        /// had more than one check takes.
        var late: Bool?
        /// The start of the time the mail can have come in, for looking up its
        /// read state again (`readIDs`).
        var since: Date?
    }

    /// What one look at a source brought. Only `.done` moves the source's time
    /// on: until 2026-12-26 a failed look and an empty one were the same `[]`,
    /// and what came in during the failure was never read.
    struct Fetched: Sendable {
        enum Outcome: Sendable { case done, more, failed }
        var items: [ScannedItem] = []
        var outcome: Outcome
        /// The look failed because the saved sign-in no longer works.
        var signInGone = false
        static let failed = Fetched(outcome: .failed)
        static let nothing = Fetched(outcome: .done)
    }

    /// One answer of a source, newest first.
    struct Page: Sendable {
        var items: [ScannedItem]
        /// Ids of every row in the answer, those left out of `items` included.
        var rows: [String]
        var more: Bool
    }

    /// Calls a tool of a connector and gives its whole answer.
    typealias Ask = @Sendable (_ tool: String, _ arguments: [String: Any]) async throws -> String

    struct CursorState: Codable {
        /// Per source: everything up to here has been read.
        var lastScanned: [String: Date] = [:]
        var seenIDs: [String: Date] = [:]
        /// Per source: the last look, whatever came of it.
        var attempted: [String: Date] = [:]
        /// Per source: the last look that got an answer.
        var succeeded: [String: Date] = [:]
        /// Per source: the first failed look since one that got an answer.
        var failingSince: [String: Date] = [:]
        /// Sources with items still to fetch.
        var unfinished: Set<String> = []
        /// Per source: looks in a row that found the sign-in expired.
        var expiredLooks: [String: Int] = [:]
        /// Sources whose expired sign-in has been dealt with. Cleared by a
        /// look that gets an answer, so each expiry is told once.
        var expiryTold: Set<String> = []

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            lastScanned = (try? c.decode([String: Date].self, forKey: .lastScanned)) ?? [:]
            seenIDs = (try? c.decode([String: Date].self, forKey: .seenIDs)) ?? [:]
            attempted = (try? c.decode([String: Date].self, forKey: .attempted)) ?? [:]
            succeeded = (try? c.decode([String: Date].self, forKey: .succeeded)) ?? lastScanned
            failingSince = (try? c.decode([String: Date].self, forKey: .failingSince)) ?? [:]
            unfinished = (try? c.decode(Set<String>.self, forKey: .unfinished)) ?? []
            expiredLooks = (try? c.decode([String: Int].self, forKey: .expiredLooks)) ?? [:]
            expiryTold = (try? c.decode(Set<String>.self, forKey: .expiryTold)) ?? []
        }
    }

    /// Items one look takes from a source. The rest stay for the next look.
    nonisolated static let itemsPerLook = 30
    /// How far back a look goes after a failure or a break.
    nonisolated static let longestLookback: TimeInterval = 24 * 3600
    /// Rows asked for at once.
    nonisolated static let pageRows = 15
    /// Looks in a row that must find the sign-in expired before anything is
    /// done: on 2026-12-02 one call said so and the next ones worked.
    private static let expiredLooksNeeded = 2
    /// Failing this long, the source's row in Settings says when it was last read.
    private static let failureShownAfter: TimeInterval = 3600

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

    fileprivate(set) var state: CursorState

    /// For a source whose looks have failed for an hour: when the last one
    /// that worked was (`last` nil: never).
    func failure(of sourceID: String, now: Date = Date()) -> (since: Date, last: Date?)? {
        guard let since = state.failingSince[sourceID],
              now.timeIntervalSince(since) >= Self.failureShownAfter else { return nil }
        return (since, state.succeeded[sourceID])
    }

    /// Sources whose sign-in has expired and that the user has not been told
    /// about.
    var expiredSources: [String] {
        state.expiredLooks.filter { $0.value >= Self.expiredLooksNeeded && !state.expiryTold.contains($0.key) }.keys.sorted()
    }

    func markExpiryTold(_ id: String) {
        state.expiryTold.insert(id)
        save()
    }

    private func noteLook(_ id: String, signInGone: Bool) {
        state.expiredLooks[id] = signInGone ? state.expiredLooks[id, default: 0] + 1 : nil
    }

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

    private struct Target: Sendable {
        let id: String
        let title: String
        let since: Date
        let ask: Ask?
        let toolNames: Set<String>
    }

    #if DEBUG
    /// `FeatureSelfCheck`: these stand in for the connected apps, and Apple
    /// Mail is left alone.
    var testSources: [(id: String, title: String, ask: Ask)]?
    #endif

    /// Poll all due, user-enabled sources for `level`, returning only new,
    /// non-secret, non-noise items since each source's last cursor.
    func scan(level: ProactiveLevel, disabledSources: Set<String> = [],
              now: Date, awayMultiplier: Double = 1, force: Bool = false) async -> [ScannedItem] {
        guard level.runsAgent else { return [] }

        // A source switched off is not caught up when it comes back on.
        for id in disabledSources {
            state.lastScanned[id] = nil
            state.failingSince[id] = nil
            state.unfinished.remove(id)
            state.expiredLooks[id] = nil
        }

        var live = MCPHub.shared.liveConnections().map { entry -> (id: String, title: String, ask: Ask, tools: Set<String>) in
            let connection = entry.connection
            return (entry.name, entry.title,
                    { try await connection.call($0, arguments: $1, whole: true) },
                    Set(entry.tools.map(\.name)))
        }
        var includeAppleMail = Self.appleMailReady && !disabledSources.contains("apple-mail")
        // Connected apps that did not start: their time stands still like after
        // a failed look.
        var down = MCPHub.shared.servers.compactMap { server -> String? in
            guard case .failed = server.status else { return nil }
            return server.name
        }
        #if DEBUG
        if let testSources {
            live = testSources.map { ($0.id, $0.title, $0.ask, ["list_issues"]) }
            includeAppleMail = false
            down = []
        }
        #endif
        for id in down where !disabledSources.contains(id) && state.failingSince[id] == nil
            && (Self.mailConnectorIDs.contains(id) || Self.streamConnectorIDs.contains(id)) {
            state.failingSince[id] = now
        }
        // One that did not start because its sign-in expired. The first try
        // removed the saved sign-in, so the later looks check that it is gone.
        for server in MCPHub.shared.servers where down.contains(server.name) && !disabledSources.contains(server.name) {
            guard case .failed(let reason) = server.status else { continue }
            noteLook(server.name, signInGone: MCPTool.signInGone(server: server.name, answer: reason)
                     && MCPConnector.find(server.name)?.isConnected == false)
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
        func maybeAdd(id: String, title: String, ask: Ask?, tools: Set<String>) {
            guard !disabledSources.contains(id) else { return }
            if let last = state.attempted[id] ?? state.lastScanned[id],
               now.timeIntervalSince(last) < minInterval(for: id) {
                return
            }
            let since = max(state.lastScanned[id] ?? now.addingTimeInterval(-initialLookback(for: id)),
                            now.addingTimeInterval(-Self.longestLookback))
            targets.append(Target(id: id, title: title, since: since, ask: ask, toolNames: tools))
        }

        for entry in live where Self.mailConnectorIDs.contains(entry.id) {
            maybeAdd(id: entry.id, title: entry.title, ask: entry.ask, tools: entry.tools)
        }
        if includeAppleMail {
            maybeAdd(id: "apple-mail", title: "Apple Mail", ask: nil, tools: [])
        }
        for entry in live where Self.streamConnectorIDs.contains(entry.id) {
            maybeAdd(id: entry.id, title: entry.title, ask: entry.ask, tools: entry.tools)
        }
        guard !targets.isEmpty else { save(); return [] }

        let seen = Set(state.seenIDs.keys)
        let collected: [(Target, Fetched)] = await withTaskGroup(of: (Target, Fetched).self) { group in
            for target in targets {
                group.addTask {
                    (target, await Self.fetch(target, now: now, seen: seen))
                }
            }
            var out: [(Target, Fetched)] = []
            for await pair in group { out.append(pair) }
            return out
        }

        var fresh: [ScannedItem] = []
        for (target, fetched) in collected {
            let id = target.id
            // An hour without a look is a break; so are a failure and a backlog.
            let late = state.failingSince[id] != nil || state.unfinished.contains(id)
                || (state.lastScanned[id].map { now.timeIntervalSince($0) > 3600 } ?? false)
            state.attempted[id] = now
            switch fetched.outcome {
            case .done:
                state.lastScanned[id] = now
                state.unfinished.remove(id)
            case .more:
                state.lastScanned[id] = target.since
                state.unfinished.insert(id)
            case .failed:
                state.lastScanned[id] = target.since
            }
            noteLook(id, signInGone: fetched.signInGone)
            if case .failed = fetched.outcome {
                if state.failingSince[id] == nil {
                    state.failingSince[id] = now
                    ProactiveEngine.trace("scan: \(id) could not be read")
                }
            } else {
                if state.failingSince.removeValue(forKey: id) != nil {
                    ProactiveEngine.trace("scan: \(id) is read again")
                }
                state.succeeded[id] = now
                if state.expiryTold.remove(id) != nil, let connector = MCPConnector.find(id) {
                    MCPConnectorAuth.shared.markWorking(connector)
                }
            }
            for var item in fetched.items {
                guard state.seenIDs[item.id] == nil else { continue }
                state.seenIDs[item.id] = now
                let combined = "\(item.title)\n\(item.snippet)"
                guard !ClipPrivacy.containsSecret(combined) else { continue }
                if late { item.late = true }
                if item.since == nil { item.since = target.since }
                fresh.append(item)
            }
        }
        save()
        // All of them: these are marked as seen, so one left out here would
        // never be read.
        return fresh
    }

    // MARK: Read state

    /// The ids of the mails among `items` that the user has read since. One
    /// request per mail source; a source that does not answer leaves its mails
    /// unread. Nothing is changed in the mailbox.
    func readIDs(among items: [ScannedItem]) async -> Set<String> {
        var asks: [String: Ask] = [:]
        for entry in MCPHub.shared.liveMailConnections() {
            let connection = entry.connection
            asks[entry.name] = { try await connection.call($0, arguments: $1, whole: true) }
        }
        var appleMail = Self.appleMailReady
        #if DEBUG
        if let testSources {
            asks = Dictionary(testSources.map { ($0.id, $0.ask) }) { a, _ in a }
            appleMail = false
        }
        #endif
        func wanted(_ source: String) -> (ids: Set<String>, since: Date)? {
            let mine = items.filter { $0.id.hasPrefix(source + ":") && $0.read != true }
            guard !mine.isEmpty else { return nil }
            let since = mine.map { $0.since ?? Date().addingTimeInterval(-48 * 3600) }.min() ?? Date()
            return (Set(mine.map(\.id)), since)
        }
        var out = Set(items.filter { $0.read == true }.map(\.id))
        if let mine = wanted("gmail"), let ask = asks["gmail"] {
            // Only the read ones are asked for, so a cut answer leaves a mail unread.
            let after = Int(mine.since.timeIntervalSince1970) - 60
            if let data = await Self.composioExecute(
                ask: ask, slug: "GMAIL_FETCH_EMAILS",
                arguments: ["query": "is:read after:\(after) -category:promotions -category:social",
                            "max_results": 100, "include_payload": false, "verbose": false],
                thought: "Check which recent emails the user has already read."),
               let rows = Self.rows(data, "messages") {
                out.formUnion(rows.filter { !Self.isUnread($0) }
                    .compactMap { (($0["messageId"] ?? $0["id"]) as? String).map { "gmail:\($0)" } }
                    .filter(mine.ids.contains))
            }
        }
        if let mine = wanted("outlook"), let ask = asks["outlook"] {
            if let data = await Self.composioExecute(
                ask: ask, slug: "OUTLOOK_LIST_MESSAGES",
                arguments: ["top": 100, "filter": "receivedDateTime ge \(Self.iso8601(mine.since)) and isRead eq true"],
                thought: "Check which recent Outlook messages the user has already read."),
               let rows = Self.rows(data, "value", "messages") {
                out.formUnion(rows.filter { $0["isRead"] as? Bool == true }
                    .compactMap { ($0["id"] as? String).map { "outlook:\($0)" } }
                    .filter(mine.ids.contains))
            }
        }
        if appleMail, let mine = wanted("apple-mail") {
            let minutes = Int(ceil(Date().timeIntervalSince(mine.since) / 60)) + 2
            if case .success(let ids) = await MailService.readIDs(minutes: min(minutes, 2 * 1440)) {
                out.formUnion(ids.map { "apple-mail:\($0)" }.filter(mine.ids.contains))
            }
        }
        return out
    }

    private nonisolated static func isUnread(_ gmail: [String: Any]) -> Bool {
        (gmail["labelIds"] as? [String])?.contains("UNREAD") ?? false
    }

    /// The items as the check reads them, as many from the front as fit, and
    /// how many that is.
    static func formatForPrompt(_ items: [ScannedItem]) -> (text: String, count: Int) {
        var out = ""
        var count = 0
        for item in items {
            let who = item.sender.isEmpty ? "" : " · \(item.sender.prefix(140))"
            let when = item.date.isEmpty ? ""
                : " (\(item.date.prefix(60))\(item.atMac == true ? "; the user was at the Mac when it arrived" : "")\(item.read == true ? "; already read" : ""))"
            let snippet = item.snippet.isEmpty ? "" : "\n  \(String(item.snippet.prefix(240)))"
            let line = "- [\(item.source)]\(when)\(who) · \(String(item.title.prefix(140)))\(snippet)\n"
            guard out.count + line.count <= 6000 else { break }
            out += line
            count += 1
        }
        return (out.trimmingCharacters(in: .newlines), count)
    }

    // MARK: Per-source read-only fetchers

    /// Reads a source page by page until its end or until `itemsPerLook` items
    /// not in `seen` are found.
    nonisolated static func gather(seen: Set<String>, pages: Int,
                                   _ page: (Int) async -> Page?) async -> Fetched {
        var out = Fetched(outcome: .more)
        var ids = Set<String>()
        var rows = Set<String>()
        for n in 0..<pages {
            guard let answer = await page(n) else {
                out.outcome = .failed
                return out
            }
            for item in answer.items where ids.insert(item.id).inserted && !seen.contains(item.id) {
                guard out.items.count < itemsPerLook else { return out }
                out.items.append(item)
            }
            let before = rows.count
            rows.formUnion(answer.rows)
            guard answer.more else {
                out.outcome = .done
                return out
            }
            // The same rows again: the source does not page.
            guard rows.count > before else { return out }
        }
        return out
    }

    /// A source without pages is asked for more rows each time.
    private nonisolated static let growing = [pageRows, 50, 100]

    private nonisolated static func gather(seen: Set<String>, _ page: (Int) async -> Page?) async -> Fetched {
        await gather(seen: seen, pages: growing.count) { await page(growing[$0]) }
    }

    /// Remembers whether a call of one look said the sign-in is gone.
    private final class SignInWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var last = false
        var gone: Bool { lock.withLock { last } }
        func note(_ server: String, _ answer: String) {
            let gone = MCPTool.signInGone(server: server, answer: answer)
            lock.withLock { last = gone }
        }
    }

    private nonisolated static func fetch(_ target: Target, now: Date, seen: Set<String>) async -> Fetched {
        if target.id == "apple-mail" { return await fetchAppleMail(since: target.since, now: now, seen: seen) }
        guard let ask = target.ask else { return .failed }
        let watch = SignInWatch(), id = target.id
        var fetched = await fetch(target, now: now, seen: seen) { tool, arguments in
            do {
                let answer = try await ask(tool, arguments)
                watch.note(id, answer)
                return answer
            } catch {
                watch.note(id, error.localizedDescription)
                throw error
            }
        }
        if case .failed = fetched.outcome { fetched.signInGone = watch.gone }
        return fetched
    }

    private nonisolated static func fetch(_ target: Target, now: Date, seen: Set<String>, ask: @escaping Ask) async -> Fetched {
        let title = target.title, since = target.since, tools = target.toolNames
        switch target.id {
        case "gmail": return await fetchGmail(ask: ask, title: title, since: since, seen: seen)
        case "outlook": return await fetchOutlook(ask: ask, title: title, since: since, seen: seen)
        case "slack": return await fetchSlack(ask: ask, title: title, since: since, seen: seen)
        case "github": return await fetchGitHub(ask: ask, title: title, toolNames: tools, since: since, seen: seen)
        case "linear": return await fetchLinear(ask: ask, title: title, toolNames: tools, since: since, now: now, seen: seen)
        case "googlecalendar": return await fetchGoogleCalendar(ask: ask, title: title, since: since, now: now, seen: seen)
        case "notion": return await fetchNotion(ask: ask, title: title, toolNames: tools, since: since, seen: seen)
        case "granola": return await fetchGranola(ask: ask, title: title, toolNames: tools, since: since, seen: seen)
        case "jira": return await fetchJira(ask: ask, title: title, since: since, now: now, seen: seen)
        case "fathom": return await fetchFathom(ask: ask, title: title, since: since, seen: seen)
        default: return .nothing
        }
    }

    /// Fifteen messages at a time: Mail takes about 5 s for 35.
    private nonisolated static func fetchAppleMail(since: Date, now: Date, seen: Set<String>) async -> Fetched {
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 5), 1442)
        return await gather(seen: seen, pages: 20) { n in
            guard case .success(let rows) = await MailService.recent(minutes: minutes, limit: pageRows,
                                                                     skipping: n * pageRows) else { return nil }
            let items = rows.compactMap { row -> ScannedItem? in
                let h = row.header
                let snippet = cleanLine(row.body, limit: 240)
                guard !isLikelyBulkNoise(sender: h.sender, subject: h.subject, snippet: snippet) else { return nil }
                return ScannedItem(id: "apple-mail:\(h.id)", source: "Apple Mail", title: h.subject,
                                   sender: h.sender, date: h.date, snippet: snippet, read: row.read)
            }
            return Page(items: items, rows: rows.map(\.header.id), more: rows.count >= pageRows)
        }
    }

    private nonisolated static func fetchGmail(ask: @escaping Ask, title: String, since: Date, seen: Set<String>) async -> Fetched {
        let after = Int(since.timeIntervalSince1970) - 60
        var token = ""
        return await gather(seen: seen, pages: 20) { _ in
            var arguments: [String: Any] = ["query": "after:\(after) -category:promotions -category:social",
                                            "max_results": pageRows, "include_payload": true, "verbose": true]
            if !token.isEmpty { arguments["page_token"] = token }
            guard let data = await composioExecute(ask: ask, slug: "GMAIL_FETCH_EMAILS", arguments: arguments,
                                                   thought: "Scan recent non-promotional emails for proactive memory and alerts."),
                  let messages = rows(data, "messages") else { return nil }
            token = data["nextPageToken"] as? String ?? ""
            let items = messages.compactMap { m -> ScannedItem? in
                let id = (m["messageId"] as? String) ?? (m["id"] as? String) ?? ""
                guard !id.isEmpty else { return nil }
                let sender = m["sender"] as? String ?? ""
                let subject = cleanLine(m["subject"] as? String ?? "", limit: 140)
                let when = m["messageTimestamp"] as? String ?? ""
                let snippet = cleanLine(m["messageText"] as? String ?? (m["preview"] as? String ?? ""), limit: 240)
                guard !isLikelyBulkNoise(sender: sender, subject: subject, snippet: snippet) else { return nil }
                return ScannedItem(id: "gmail:\(id)", source: title,
                                   title: subject.isEmpty ? "(no subject)" : subject,
                                   sender: sender, date: when, snippet: snippet,
                                   read: (m["labelIds"] as? [String]).map { !$0.contains("UNREAD") })
            }
            return Page(items: items, rows: messages.compactMap { ($0["messageId"] ?? $0["id"]) as? String },
                        more: !token.isEmpty)
        }
    }

    private nonisolated static func fetchOutlook(ask: @escaping Ask, title: String, since: Date, seen: Set<String>) async -> Fetched {
        let iso = iso8601(since.addingTimeInterval(-60))
        return await gather(seen: seen) { limit in
            guard let data = await composioExecute(ask: ask, slug: "OUTLOOK_LIST_MESSAGES",
                                                   arguments: ["top": limit, "filter": "receivedDateTime ge \(iso)"],
                                                   thought: "Scan recent Outlook messages for proactive memory and alerts."),
                  let messages = rows(data, "value", "messages") else { return nil }
            let items = messages.compactMap { m -> ScannedItem? in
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
                                   sender: sender, date: when, snippet: snippet, read: m["isRead"] as? Bool)
            }
            return Page(items: items, rows: messages.compactMap { $0["id"] as? String }, more: messages.count >= limit)
        }
    }

    private nonisolated static func fetchSlack(ask: @escaping Ask, title: String, since: Date, seen: Set<String>) async -> Fetched {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let query = "after:\(day.string(from: since.addingTimeInterval(-86400)))"
        let cutoff = since.timeIntervalSince1970
        return await gather(seen: seen) { limit in
            guard let data = await composioExecute(ask: ask, slug: "SLACK_SEARCH_MESSAGES",
                                                   arguments: ["query": query, "sort": "timestamp",
                                                               "sort_dir": "desc", "count": limit],
                                                   thought: "Check recent Slack messages since last scan."),
                  let matches = rows((data["messages"] as? [String: Any]) ?? data, "matches") else { return nil }
            let recent = matches.filter { ($0["ts"] as? String).flatMap(Double.init).map { $0 >= cutoff } ?? true }
            let items = recent.compactMap { m -> ScannedItem? in
                let tsStr = m["ts"] as? String ?? ""
                let channel = ((m["channel"] as? [String: Any])?["name"] as? String) ?? "channel"
                let user = (m["username"] as? String) ?? (m["user"] as? String) ?? ""
                let text = cleanLine(m["text"] as? String ?? "", limit: 240)
                guard !text.isEmpty, !tsStr.isEmpty else { return nil }
                return ScannedItem(id: "slack:\(channel):\(tsStr)", source: "\(title) #\(channel)",
                                   title: String(text.prefix(100)), sender: user, date: "", snippet: text)
            }
            return Page(items: items, rows: matches.compactMap { $0["ts"] as? String }, more: recent.count >= limit)
        }
    }

    private nonisolated static func fetchGitHub(ask: @escaping Ask, title: String, toolNames: Set<String>,
                                                since: Date, seen: Set<String>) async -> Fetched {
        guard toolNames.contains("list_notifications") else { return .nothing }
        return await gather(seen: seen) { limit in
            guard let text = try? await ask("list_notifications", ["since": iso8601(since), "perPage": limit]),
                  let raw = parseJSONArray(text) else { return nil }
            let items = raw.compactMap { n -> ScannedItem? in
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
            return Page(items: items, rows: raw.map { "\($0["id"] ?? "")" }, more: raw.count >= limit)
        }
    }

    private nonisolated static func fetchLinear(ask: @escaping Ask, title: String, toolNames: Set<String>,
                                                since: Date, now: Date, seen: Set<String>) async -> Fetched {
        guard toolNames.contains("list_issues") else { return .nothing }
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 10), 1442)
        return await gather(seen: seen) { limit in
            guard let text = try? await ask("list_issues", ["updatedAt": "-\(minutes)m", "limit": limit]),
                  let raw = parseJSONArray(text) else { return nil }
            let items = raw.compactMap { issue -> ScannedItem? in
                let id = (issue["identifier"] as? String) ?? (issue["id"] as? String) ?? ""
                let headline = cleanLine(issue["title"] as? String ?? "", limit: 140)
                let updated = issue["updatedAt"] as? String ?? ""
                let stateName = (issue["state"] as? [String: Any])?["name"] as? String
                    ?? (issue["status"] as? String) ?? ""
                guard !id.isEmpty, !headline.isEmpty else { return nil }
                return ScannedItem(id: "linear:\(id):\(updated)", source: title,
                                   title: "\(id) \(headline)", sender: stateName, date: updated, snippet: "")
            }
            return Page(items: items, rows: raw.map { "\($0["id"] ?? "")" }, more: raw.count >= limit)
        }
    }

    private nonisolated static func fetchGoogleCalendar(ask: @escaping Ask, title: String,
                                                        since: Date, now: Date, seen: Set<String>) async -> Fetched {
        await gather(seen: seen) { limit in
            guard let data = await composioExecute(ask: ask, slug: "GOOGLECALENDAR_EVENTS_LIST",
                                                   arguments: ["calendarId": "primary",
                                                               "timeMin": iso8601(now),
                                                               "timeMax": iso8601(now.addingTimeInterval(48 * 3600)),
                                                               "updatedMin": iso8601(since),
                                                               "singleEvents": true,
                                                               "maxResults": limit],
                                                   thought: "Check newly created or updated upcoming calendar events."),
                  let events = rows(data, "items") else { return nil }
            let items = events.compactMap { ev -> ScannedItem? in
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
            return Page(items: items, rows: events.compactMap { $0["id"] as? String }, more: events.count >= limit)
        }
    }

    private nonisolated static func fetchNotion(ask: @escaping Ask, title: String, toolNames: Set<String>,
                                                since: Date, seen: Set<String>) async -> Fetched {
        guard toolNames.contains("notion-search") else { return .nothing }
        let cutoffISO = iso8601(since)
        return await gather(seen: seen, pages: 1) { _ in
            guard let text = try? await ask("notion-search", ["query": ""]),
                  let raw = parseJSONArray(text) else { return nil }
            let items = raw.compactMap { page -> ScannedItem? in
                let id = page["id"] as? String ?? ""
                let edited = (page["last_edited_time"] as? String) ?? (page["timestamp"] as? String) ?? ""
                if !edited.isEmpty, edited < cutoffISO { return nil }
                let headline = cleanLine((page["title"] as? String) ?? "", limit: 140)
                guard !id.isEmpty, !headline.isEmpty else { return nil }
                return ScannedItem(id: "notion:\(id):\(edited)", source: title,
                                   title: headline, sender: "", date: edited, snippet: "")
            }
            return Page(items: items, rows: [], more: false)
        }
    }

    private nonisolated static func fetchGranola(ask: @escaping Ask, title: String, toolNames: Set<String>,
                                                 since: Date, seen: Set<String>) async -> Fetched {
        guard let tool = toolNames.first(where: { $0 == "list_meetings" || $0 == "get_meetings" }) else { return .nothing }
        let cutoffISO = iso8601(since)
        return await gather(seen: seen, pages: 1) { _ in
            guard let text = try? await ask(tool, ["time_range": "this_week"]),
                  let raw = parseJSONArray(text) else { return nil }
            let items = raw.compactMap { m -> ScannedItem? in
                let id = m["id"] as? String ?? ""
                let date = (m["created_at"] as? String) ?? (m["date"] as? String) ?? ""
                if !date.isEmpty, date < cutoffISO { return nil }
                let headline = cleanLine(m["title"] as? String ?? "", limit: 140)
                let summary = cleanLine((m["summary"] as? String) ?? (m["notes"] as? String) ?? "", limit: 240)
                guard !id.isEmpty, !headline.isEmpty else { return nil }
                return ScannedItem(id: "granola:\(id)", source: title,
                                   title: headline, sender: "", date: date, snippet: summary)
            }
            return Page(items: items, rows: [], more: false)
        }
    }

    private nonisolated static func fetchJira(ask: @escaping Ask, title: String,
                                              since: Date, now: Date, seen: Set<String>) async -> Fetched {
        let minutes = min(max(Int(ceil(now.timeIntervalSince(since) / 60)) + 2, 10), 1442)
        return await gather(seen: seen) { limit in
            guard let data = await composioExecute(ask: ask, slug: "JIRA_SEARCH_ISSUES",
                                                   arguments: ["jql": "updated >= -\(minutes)m ORDER BY updated DESC",
                                                               "max_results": limit],
                                                   thought: "Check recently updated Jira issues."),
                  let issues = rows(data, "issues") else { return nil }
            let items = issues.compactMap { issue -> ScannedItem? in
                let key = issue["key"] as? String ?? ""
                let fields = issue["fields"] as? [String: Any]
                let summary = cleanLine(fields?["summary"] as? String ?? "", limit: 140)
                let updated = fields?["updated"] as? String ?? ""
                let status = (fields?["status"] as? [String: Any])?["name"] as? String ?? ""
                guard !key.isEmpty, !summary.isEmpty else { return nil }
                return ScannedItem(id: "jira:\(key):\(updated)", source: title,
                                   title: "\(key) \(summary)", sender: status, date: updated, snippet: "")
            }
            return Page(items: items, rows: issues.compactMap { $0["key"] as? String }, more: issues.count >= limit)
        }
    }

    private nonisolated static func fetchFathom(ask: @escaping Ask, title: String, since: Date, seen: Set<String>) async -> Fetched {
        await gather(seen: seen) { limit in
            guard let data = await composioExecute(ask: ask, slug: "FATHOM_LIST_MEETINGS",
                                                   arguments: ["created_after": iso8601(since), "limit": limit],
                                                   thought: "Check new Fathom meeting transcripts."),
                  let meetings = rows(data, "items", "meetings") else { return nil }
            let items = meetings.compactMap { m -> ScannedItem? in
                let id = "\(m["id"] ?? "")"
                let headline = cleanLine((m["title"] as? String) ?? (m["meeting_title"] as? String) ?? "", limit: 140)
                let created = m["created_at"] as? String ?? ""
                let summary = cleanLine(m["summary"] as? String ?? "", limit: 240)
                guard !id.isEmpty, !headline.isEmpty else { return nil }
                return ScannedItem(id: "fathom:\(id)", source: title,
                                   title: headline, sender: "", date: created, snippet: summary)
            }
            return Page(items: items, rows: meetings.map { "\($0["id"] ?? "")" }, more: meetings.count >= limit)
        }
    }

    // MARK: Helpers

    /// The answer's data; nil when the call failed.
    private nonisolated static func composioExecute(ask: Ask, slug: String,
                                                    arguments: [String: Any], thought: String) async -> [String: Any]? {
        let args: [String: Any] = [
            "tools": [["tool_slug": slug, "arguments": arguments]],
            "thought": thought,
            "current_step": "PROACTIVE_SCAN",
        ]
        guard let text = try? await ask("COMPOSIO_MULTI_EXECUTE_TOOL", args),
              let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = (root["data"] as? [String: Any])?["results"] as? [[String: Any]],
              let response = results.first?["response"] as? [String: Any],
              response["successful"] as? Bool != false else { return nil }
        // A long answer kept on Composio's side comes as a preview.
        guard response["data_preview"] == nil else { return nil }
        return (response["data"] as? [String: Any]) ?? [:]
    }

    /// The rows under the first of `keys` in a successful answer. In every
    /// answer kept from the Gmail connector (2026-12-26: 99 whole ones, 20 of
    /// them empty) "nothing found" is `messages: []` with
    /// `resultSizeEstimate: 0`. One without the list at all has not been seen;
    /// it counts as nothing found unless the answer says otherwise, so such a
    /// shape does not read as a failure on every look.
    nonisolated static func rows(_ data: [String: Any], _ keys: String...) -> [[String: Any]]? {
        for key in keys {
            if let list = data[key] as? [[String: Any]] { return list }
        }
        if (data["resultSizeEstimate"] as? NSNumber)?.intValue ?? 0 > 0 { return nil }
        if let error = data["error"], !(error is NSNull), (error as? String) != "" { return nil }
        if keys.contains(where: { data[$0] != nil && !(data[$0] is NSNull) }) { return nil }
        return []
    }

    private nonisolated static func parseJSONArray(_ text: String) -> [[String: Any]]? {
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

    private nonisolated static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private nonisolated static func cleanLine(_ text: String, limit: Int) -> String {
        let collapsed = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(limit))
    }

    /// Cheap local filter for obvious bulk/marketing mail before spending any tokens.
    private nonisolated static func isLikelyBulkNoise(sender: String, subject: String, snippet: String) -> Bool {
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
        /// The page that opens its meeting; nil without one certain link.
        let link: URL?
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

    /// A minute check reads what the last query returned. EventKit is asked
    /// again after a change to its database, a change of access, or `keepFor`,
    /// which also bounds how late a missed change is noticed.
    private static let keepFor: TimeInterval = 10 * 60
    private struct Kept<Item> {
        let items: [Item]
        let from: Date
        let to: Date
        let readAt: Date

        func covers(_ start: Date, _ end: Date, now: Date) -> Bool {
            let age = now.timeIntervalSince(readAt)
            return age >= 0 && age < ProactiveEventKitReader.keepFor && from <= start && end <= to
        }
    }
    private var keptEvents: Kept<DueEvent>?
    private var keptReminders: Kept<DueReminder>?
    /// Counts database changes: a query a change overtook is not kept.
    private var changes = 0
    private var changeObserver: NSObjectProtocol?

    /// Must only be called on `queue`.
    private func forget() {
        changes += 1
        keptEvents = nil
        keptReminders = nil
    }

    /// Must only be called on `queue`.
    private func currentStore() -> EKEventStore {
        let status = [EKEventStore.authorizationStatus(for: .event),
                      EKEventStore.authorizationStatus(for: .reminder)]
        if store == nil || status != storeStatus {
            if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
            let fresh = EKEventStore()
            store = fresh
            storeStatus = status
            forget()
            changeObserver = NotificationCenter.default.addObserver(
                forName: .EKEventStoreChanged, object: fresh, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.forget() }
            }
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
                    keptEvents = nil
                    cont.resume(returning: [])
                    return
                }
                let store = currentStore()
                let from = now.addingTimeInterval(-eventGrace), to = now.addingTimeInterval(eventLead)
                let kept: Kept<DueEvent>
                if let last = keptEvents, last.covers(from, to, now: now) {
                    kept = last
                } else {
                    let end = to.addingTimeInterval(Self.keepFor)
                    let predicate = store.predicateForEvents(withStart: from, end: end, calendars: nil)
                    let items: [DueEvent] = store.events(matching: predicate).compactMap { event in
                        guard !event.isAllDay, event.status != .canceled,
                              let start = event.startDate,
                              event.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined,
                              let title = Self.clean(event.title)
                        else { return nil }
                        let place = Self.clean(event.location).flatMap { $0.contains("://") ? nil : $0 }
                        let id = event.eventIdentifier ?? title
                        return DueEvent(id: id, title: title, start: start, place: place,
                                        link: MeetingLink.find(url: event.url, location: event.location,
                                                               notes: event.notes))
                    }
                    kept = Kept(items: items, from: from, to: end, readAt: now)
                    keptEvents = kept
                }
                cont.resume(returning: kept.items.filter { $0.start > from && $0.start <= to })
            }
        }
    }

    func dueReminders(now: Date, dayStart: Date, reminderGrace: TimeInterval) async -> [DueReminder] {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
                    keptReminders = nil
                    cont.resume(returning: [])
                    return
                }
                let store = currentStore()
                let from = min(dayStart, now.addingTimeInterval(-reminderGrace))
                let to = now.addingTimeInterval(60)
                if let last = keptReminders, last.covers(from, to, now: now) {
                    cont.resume(returning: last.items.filter { $0.date <= to })
                    return
                }
                let end = to.addingTimeInterval(Self.keepFor)
                let asked = changes
                let predicate = store.predicateForIncompleteReminders(
                    withDueDateStarting: from, ending: end, calendars: nil)
                store.fetchReminders(matching: predicate) { reminders in
                    let items: [DueReminder] = (reminders ?? []).compactMap { reminder in
                        guard let parts = reminder.dueDateComponents,
                              let date = Calendar.current.date(from: parts),
                              let title = Self.clean(reminder.title) else { return nil }
                        return DueReminder(id: reminder.calendarItemIdentifier, title: title,
                                           date: date, timed: parts.hour != nil)
                    }
                    self.queue.async {
                        // nil is a failed query, asked again next minute.
                        if reminders != nil, asked == self.changes {
                            self.keptReminders = Kept(items: items, from: from, to: end, readAt: now)
                        }
                        cont.resume(returning: items.filter { $0.date <= to })
                    }
                }
            }
        }
    }
}
