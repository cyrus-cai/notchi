import AppKit
import EventKit
import Foundation
import SwiftUI

// MARK: - Level

/// How deeply Notchi proactively gathers context and writes first (Settings → Chat).
///
/// Levels progress by perception scope rather than sheer interruption frequency:
/// - `off`: never wakes, scans, or writes first.
/// - `minimal`: only due reminders/events and explicit things the user asked
///   Notchi to track in its notebook. No background scanning.
/// - `balanced`: periodically scans connected mail sources (Apple Mail + Gmail /
///   Outlook connectors), distills durable facts into `UserMemory` and open loops
///   into the notebook, and messages only when warranted.
/// - `active`: high-frequency incremental scan across mail and all connected
///   stream connectors (Slack, GitHub, Linear, Calendar, Notion, Granola, etc.),
///   zero-LLM when nothing new arrived, distilling into `UserMemory` / notebook
///   and messaging when warranted.
enum ProactiveLevel: String, CaseIterable, Identifiable {
    case off, minimal, balanced, active

    var id: String { rawValue }
    var label: String { L("proactive.level.\(rawValue)") }
    var hint: String { L("proactive.hint.\(rawValue)") }

    /// Whether this level periodically scans mail in the background.
    var scansMail: Bool { self == .balanced || self == .active }

    /// Whether this level also scans connected stream connectors in the background.
    var scansConnectors: Bool { self == .active }

    /// Whether background digests may distill durable facts into `UserMemory`.
    var writesMemory: Bool { self == .balanced || self == .active }

    /// How often the lightweight incremental scanner checks external sources
    /// during daytime hours. Zero LLM calls are made when no new items arrive.
    var scanInterval: TimeInterval? {
        switch self {
        case .off, .minimal: return nil
        case .balanced: return 30 * 60
        case .active: return 5 * 60
        }
    }

    /// Messages in any 24 hours, every source counted. `active` has none:
    /// the user's replies set its pace (`ProactiveEngine.messageGap`).
    var dailyCap: Int {
        switch self {
        case .off: return 0
        case .minimal: return 6
        case .balanced: return 8
        case .active: return .max
        }
    }

    /// The gap an agent message keeps from the message before it. A due
    /// reminder or a starting event has a time of its own and is held to the
    /// cap only.
    var messageGap: TimeInterval {
        switch self {
        case .off, .minimal: return 30 * 60
        case .balanced: return 45 * 60
        case .active: return 15 * 60
        }
    }

    /// How long the agent goes without a notebook check in working hours.
    var wakeInterval: TimeInterval? {
        switch self {
        case .off: return nil
        case .minimal: return 4 * 3600
        case .balanced: return 2 * 3600
        case .active: return 3600
        }
    }

    /// Minimum spacing between two LLM wake digests.
    var wakeGap: TimeInterval {
        switch self {
        case .off, .minimal: return 30 * 60
        case .balanced: return 15 * 60
        case .active: return 5 * 60
        }
    }

    /// Maximum LLM wake digests per 24 hours.
    var wakesPerDay: Int {
        switch self {
        case .off, .minimal: return 24
        case .balanced: return 36
        case .active: return 96
        }
    }

    /// The lowest score Jev may give a message for it to be sent
    /// (`NoNoAccount.checkProactive`).
    var floor: Double {
        switch self {
        case .off: return 1
        case .minimal: return 0.55
        case .balanced: return 0.45
        case .active: return 0.35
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

// MARK: - Engine

/// Decides when Notchi writes first, in three parts.
///
/// Wake: the agent wakes on the level's interval in working hours, at a time it
/// set for itself last time, and when the user comes back to the Mac. After
/// every Ask round it also updates its notebook, without writing to the user.
///
/// Think: one agent run (`think`) with read-only tools (time, calendar,
/// reminders, web, pages, mail, clipboard, the user's history here) and its
/// notebook (`notebook`, a Markdown file the user can open and edit). It
/// rewrites the notebook, picks its next wake, and may hand over one message.
///
/// Speak: every message passes the same gate (`allows`): quiet hours, not in a
/// meeting, the user at the Mac, the daily cap, the gap, and Jev's score. Due
/// reminders and starting events are found without the agent and pass the cap
/// and Jev only.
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

    weak var model: NotchModel?

    /// A message Notchi sent on its own and what the user did with it. The
    /// last `outcomeLimit` go to the agent, so what it writes next follows
    /// what the user answered and what they let pass.
    struct Outcome: Codable, Equatable {
        var text: String
        var sentAt: Date
        /// The user's next message in that thread, when they wrote one
        /// within `replyWindow`.
        var reply: String?
    }

    private(set) var outcomes: [Outcome] = [] {
        didSet {
            guard outcomes != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(outcomes), forKey: Self.outcomesKey)
        }
    }

    private static let outcomesKey = "proactive.outcomes"
    private static let outcomeLimit = 20
    /// How long after a message the user's next one counts as the reply to it.
    private static let replyWindow: TimeInterval = 6 * 3600

    private static let sentAtKey = "proactive.sentAt"
    private static let seenKey = "proactive.seen"
    private static let lastWakeKey = "proactive.lastWake"
    private static let nextWakeKey = "proactive.nextWake"
    private static let wakeLogKey = "proactive.wakes"
    /// Follow-ups stored before the agent existed; moved into the notebook once.
    private static let legacyFollowUpsKey = "proactive.followUps"

    private static let tickInterval: TimeInterval = 60
    /// How long before its start an event is announced.
    private static let eventLead: TimeInterval = 10 * 60
    /// How long after its time a message is still worth sending.
    private static let eventGrace: TimeInterval = 5 * 60
    private static let reminderGrace: TimeInterval = 30 * 60
    /// The hour reminders due today with no time are sent.
    private static let dayReminderHour = 9

    /// Weekdays, from `workStartHour` to `workEndHour` local time: when the
    /// agent wakes on its own interval.
    private static let workStartHour = 9
    private static let workEndHour = 19
    /// Any day, from `dayStartHour` to `dayEndHour`: when an agent message may
    /// be sent and a wake the agent set for itself may run.
    private static let dayStartHour = 8
    private static let dayEndHour = 22
    /// Away from the Mac this long: an agent message waits for the user.
    private static let awayAfter: TimeInterval = 5 * 60
    /// Away this long and back: the agent wakes.
    private static let returnAfter: TimeInterval = 10 * 60
    /// Tool rounds in one wake, and search rounds among them.
    private static let toolRounds = 4
    private static let searchRounds = 2
    /// How long an agent message waits for the gate before it is dropped.
    private static let messageGrace: TimeInterval = 2 * 3600
    private static let notebookLimit = 6000
    private static let digestLimit = 8000
    private static let lastScanKey = "proactive.lastScan"

    private var timer: Timer?
    private var ticking = false
    private let eventKit = ProactiveEventKitReader()
    private let scanner = ProactiveScanner()

    /// The message the last wake handed over, until it is sent or dropped.
    private var pending: Candidate?
    /// Agent runs and notebook updates, one after another, so two never
    /// write the notebook at once.
    private var job: Task<Void, Never>?
    private var thinking = false
    private var scanning = false
    private var wasAway = false
    private var cameBack = false

    /// The notebook's text, for Settings.
    @Published private(set) var notebook: String = ""

    /// Human-readable names of external sources currently scanned for `level`,
    /// for Settings transparency.
    func activeScanSources() -> [String] {
        scanner.activeSourceTitles(for: level)
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.outcomesKey),
           let saved = try? JSONDecoder().decode([Outcome].self, from: data) {
            outcomes = saved
        }
        notebook = (try? String(contentsOf: Self.notebookURL, encoding: .utf8)) ?? ""
        migrateFollowUps()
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

    /// When the last message was sent. Announcements and feature nudges keep
    /// an hour from it (`NotchModel.maybeShowAnnouncement`).
    var lastSentAt: Date? { sentDates.last }

    func sentRecently(within seconds: TimeInterval) -> Bool {
        guard let last = lastSentAt else { return false }
        return Date().timeIntervalSince(last) < seconds
    }

    // MARK: Notebook

    static var notebookURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Notch", isDirectory: true)
            .appendingPathComponent("proactive-notebook.md")
    }

    /// The notebook as the agent reads it: the file on disk, which the user
    /// may have edited.
    private func readNotebook() -> String {
        let text = (try? String(contentsOf: Self.notebookURL, encoding: .utf8)) ?? ""
        if text != notebook { notebook = text }
        return text
    }

    private func writeNotebook(_ text: String) {
        let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.notebookLimit))
        try? FileManager.default.createDirectory(at: Self.notebookURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? (trimmed.isEmpty ? "" : trimmed + "\n").write(to: Self.notebookURL, atomically: true, encoding: .utf8)
        notebook = trimmed
    }

    /// Open the notebook in the user's editor, from Settings.
    func openNotebook() {
        if !FileManager.default.fileExists(atPath: Self.notebookURL.path) { writeNotebook(notebook) }
        NSWorkspace.shared.open(Self.notebookURL)
    }

    /// Follow-ups stored before the agent existed become notebook lines, and
    /// the earliest one the next wake.
    private func migrateFollowUps() {
        struct FollowUp: Codable { var text: String; var fireAt: Date }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.legacyFollowUpsKey) else { return }
        defaults.removeObject(forKey: Self.legacyFollowUpsKey)
        guard let saved = try? JSONDecoder().decode([FollowUp].self, from: data), !saved.isEmpty else { return }
        let stamp = Self.stampFormatter("yyyy-MM-dd HH:mm")
        let lines = saved.map { "- Bring up at \(stamp.string(from: $0.fireAt)): \($0.text)" }
        writeNotebook((readNotebook() + "\n" + lines.joined(separator: "\n")))
        if let first = saved.map(\.fireAt).min(), first > Date() { nextWake = first }
    }

    // MARK: Tick

    private struct Candidate {
        let key: String
        let text: String
        /// The line on the resting notch.
        let glance: String
        let due: Date
        let expires: Date
        /// Written by the agent; passes the whole gate.
        var fromAgent = false

        /// `reminder`, `event` or `followup`: the key's own prefix, and what
        /// the gateway's `kind` takes.
        var kind: String {
            if fromAgent { return "followup" }
            return key.hasPrefix("event:") ? "event" : "reminder"
        }
    }

    private func tick() {
        guard level != .off, model != nil, !LicenseLock.isLocked else { return }
        let now = Date()
        noteAway(now: now)
        maybeScanAndWake(now: now)
        guard !ticking else { return }
        ticking = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.ticking = false }
            var candidates = await self.dueReminders(now: now) + (await self.dueEvents(now: now))
            if let pending = self.pending {
                if pending.expires < now { self.pending = nil } else { candidates.append(pending) }
            }
            candidates.sort { $0.due < $1.due }

            var seen = self.seen
            defer { self.seen = seen }
            for candidate in candidates where seen[candidate.key] == nil {
                if candidate.expires < now {
                    seen[candidate.key] = now
                    continue
                }
                guard self.level != .off, await self.allows(candidate, now: now) else { continue }
                // The main thread is taking a round: Jev is not asked for a
                // message that cannot be written yet.
                guard self.model?.canPostProactiveMessage == true else { return }
                if let score = await self.worth(candidate, now: now), score < self.level.floor {
                    seen[candidate.key] = now
                    if candidate.fromAgent { self.pending = nil }
                    continue
                }
                // A round is being written into the main thread: next minute.
                guard self.model?.postProactiveMessage(candidate.text, glance: candidate.glance) == true
                else { return }
                seen[candidate.key] = now
                self.sentDates = self.sentDates + [now]
                self.outcomes = Array((self.outcomes + [Outcome(text: candidate.text, sentAt: now)])
                    .suffix(Self.outcomeLimit))
                if candidate.fromAgent { self.pending = nil }
                // One message a minute at most.
                return
            }
        }
    }

    /// The gate. Every message: the daily cap. An agent message also: the
    /// hours of the day, not during a meeting, the user at the Mac, and the
    /// level's gap, doubled for each message in a row the user let pass.
    private func allows(_ candidate: Candidate, now: Date) async -> Bool {
        let sent = sentDates
        guard sent.count < level.dailyCap else { return false }
        guard candidate.fromAgent else { return true }
        let hour = Calendar.current.component(.hour, from: now)
        guard hour >= Self.dayStartHour, hour < Self.dayEndHour else { return false }
        guard Self.idleSeconds() < Self.awayAfter else { return false }
        if await inMeeting(now: now) { return false }
        if let last = sent.last, now.timeIntervalSince(last) < messageGap(now: now) { return false }
        return true
    }

    /// The level's gap, doubled for each message in a row the user let pass,
    /// up to eight hours. One reply brings it back.
    private func messageGap(now: Date) -> TimeInterval {
        var ignored = 0
        for outcome in outcomes.reversed() {
            if outcome.reply != nil { break }
            if now.timeIntervalSince(outcome.sentAt) >= Self.replyWindow { ignored += 1 }
        }
        return min(level.messageGap * pow(2, Double(min(ignored, 5))), 8 * 3600)
    }

    /// The user wrote `reply` right after Notchi's own message `to`: keep it as
    /// that message's outcome. Called from `NotchModel` after the round.
    func noteReply(to text: String, reply: String) {
        guard let i = outcomes.lastIndex(where: { $0.text == text }), outcomes[i].reply == nil,
              Date().timeIntervalSince(outcomes[i].sentAt) < Self.replyWindow else { return }
        outcomes[i].reply = String(reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
    }

    /// The outcomes as lines for the agent.
    private func outcomeLines(now: Date) -> String {
        let stamp = Self.stampFormatter("MM-dd HH:mm")
        return outcomes.compactMap { o in
            let result: String
            if let reply = o.reply {
                result = "they replied: \"\(reply)\""
            } else if now.timeIntervalSince(o.sentAt) >= Self.replyWindow {
                result = "no reply"
            } else {
                result = "no reply yet"
            }
            return "- \(stamp.string(from: o.sentAt)) you wrote: \"\(o.text)\" → \(result)"
        }.joined(separator: "\n")
    }

    /// Jev's score for sending `candidate` now, or nil when there is none: no
    /// account, a failed request, or text that looks like a credential, which
    /// is never sent to be judged.
    private func worth(_ candidate: Candidate, now: Date) async -> Double? {
        let message = String(candidate.text.prefix(600))
        guard !ClipPrivacy.containsSecret(message) else { return nil }
        let clock = Self.stampFormatter("EEEE HH:mm")
        return await NoNoAccount.shared.checkProactive(
            kind: candidate.kind, message: message,
            localTime: clock.string(from: now), sentToday: sentDates.count)?.probability
    }

    // MARK: Sent log

    /// The sends of the last 24 hours, oldest first.
    private var sentDates: [Date] {
        get {
            let all = UserDefaults.standard.array(forKey: Self.sentAtKey) as? [Date] ?? []
            return all.filter { Date().timeIntervalSince($0) < 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.sentAtKey) }
    }

    /// What has been sent or let go, by candidate key, so the same reminder or
    /// event is never written twice. Entries older than a week are dropped.
    private var seen: [String: Date] {
        get {
            let all = UserDefaults.standard.dictionary(forKey: Self.seenKey) as? [String: Date] ?? [:]
            return all.filter { Date().timeIntervalSince($0.value) < 7 * 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.seenKey) }
    }

    // MARK: Wake

    private var lastWake: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastWakeKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastWakeKey) }
    }

    /// The time the agent set for its next look, if any.
    private var nextWake: Date? {
        get { UserDefaults.standard.object(forKey: Self.nextWakeKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.nextWakeKey) }
    }

    /// The wakes of the last 24 hours.
    private var wakeDates: [Date] {
        get {
            let all = UserDefaults.standard.array(forKey: Self.wakeLogKey) as? [Date] ?? []
            return all.filter { Date().timeIntervalSince($0) < 24 * 3600 }
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.wakeLogKey) }
    }

    static func isWorkingHours(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard !calendar.isDateInWeekend(date) else { return false }
        let hour = calendar.component(.hour, from: date)
        return hour >= workStartHour && hour < workEndHour
    }

    private static func isDaytime(_ date: Date) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= dayStartHour && hour < dayEndHour
    }

    /// Seconds since the last keyboard, mouse or trackpad event.
    static func idleSeconds() -> TimeInterval {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    /// Notes a return to the Mac after `returnAfter` away, for `maybeWake`.
    private func noteAway(now: Date) {
        let idle = Self.idleSeconds()
        if idle >= Self.returnAfter {
            wasAway = true
        } else if wasAway, idle < 60 {
            wasAway = false
            cameBack = true
        }
    }

    private var lastScan: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastScanKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastScanKey) }
    }

    /// Coordinate incremental source scanning (for `balanced` / `active`) and
    /// notebook-driven wakes. Scanning costs zero LLM tokens when no new items
    /// arrive; an LLM digest runs only when new items arrive or a notebook wake
    /// is due.
    private func maybeScanAndWake(now: Date) {
        guard level != .off, !thinking, let model, let service = model.proactiveService else { return }

        if let scanInterval = level.scanInterval,
           !scanning,
           Self.isDaytime(now),
           lastScan.map({ now.timeIntervalSince($0) >= scanInterval }) ?? true {
            let currentLevel = level
            scanning = true
            lastScan = now
            Task { [weak self] in
                guard let self else { return }
                let items = await self.scanner.scan(level: currentLevel, now: now)
                self.scanning = false
                if !items.isEmpty {
                    self.startDigest(service: service, model: model,
                                     reason: "new items arrived from your connected sources",
                                     scanned: items, now: now)
                } else {
                    self.maybeWakeFromNotebook(service: service, model: model, now: now)
                }
            }
            return
        }

        maybeWakeFromNotebook(service: service, model: model, now: now)
    }

    /// Notebook-driven wake when no new scanned items triggered a digest.
    /// In `minimal`, only wakes when an explicit `nextWake` is due or the
    /// notebook has explicit items the user asked to track.
    private func maybeWakeFromNotebook(service: AIService, model: NotchModel, now: Date) {
        guard let interval = level.wakeInterval, !thinking, pending == nil else { return }
        let back = cameBack
        cameBack = false
        if let last = lastWake, now.timeIntervalSince(last) < level.wakeGap { return }
        guard wakeDates.count < level.wakesPerDay else { return }

        let notes = readNotebook()
        let reason: String
        if let at = nextWake, now >= at, Self.isDaytime(now) {
            reason = "the time you set for yourself last time"
        } else if Self.isWorkingHours(now), back {
            if level == .minimal, notes.isEmpty { return }
            reason = "the user just came back to the Mac"
        } else if Self.isWorkingHours(now), lastWake.map({ now.timeIntervalSince($0) >= interval }) ?? true {
            if level == .minimal, notes.isEmpty { return }
            reason = "your regular check"
        } else {
            return
        }

        let since = lastWake ?? now.addingTimeInterval(-24 * 3600)
        let conversation = conversationDigest(model.history, unified: model.unifiedThreadsEnabled,
                                              since: since, now: now)
        if level == .minimal {
            guard !notes.isEmpty else {
                lastWake = now
                return
            }
        } else {
            guard !notes.isEmpty || !conversation.isEmpty || !outcomes.isEmpty else {
                lastWake = now
                return
            }
        }
        startDigest(service: service, model: model, reason: reason, scanned: [], now: now,
                    precomputedNotes: notes, precomputedConversation: conversation)
    }

    private func startDigest(service: AIService, model: NotchModel, reason: String,
                             scanned: [ProactiveScanner.ScannedItem], now: Date,
                             precomputedNotes: String? = nil,
                             precomputedConversation: String? = nil) {
        guard !thinking else { return }
        if scanned.isEmpty, let last = lastWake, now.timeIntervalSince(last) < level.wakeGap { return }
        guard wakeDates.count < level.wakesPerDay else { return }

        let since = lastWake ?? now.addingTimeInterval(-24 * 3600)
        let notes = precomputedNotes ?? readNotebook()
        let conversation = precomputedConversation
            ?? conversationDigest(model.history, unified: model.unifiedThreadsEnabled, since: since, now: now)
        lastWake = now
        wakeDates = wakeDates + [now]
        if nextWake.map({ $0 <= now }) == true { nextWake = nil }
        thinking = true
        enqueue { [weak self] in
            guard let self else { return }
            defer { self.thinking = false }
            await self.think(service: service, reason: reason, notes: notes,
                             conversation: conversation, scanned: scanned, now: now)
        }
    }

    /// Run `work` after every earlier agent run and notebook update.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = job
        job = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    // MARK: Think

    /// One wake: the agent reads its notebook, any newly scanned items, and
    /// recent chat; distills durable facts into `UserMemory` (when enabled on
    /// `balanced`/`active`), rewrites the notebook, sets its next wake, and
    /// may hand over one message for the gate.
    private func think(service: AIService, reason: String, notes: String,
                       conversation: String, scanned: [ProactiveScanner.ScannedItem],
                       now: Date) async {
        let currentLevel = level
        let canWriteMemory = currentLevel.writesMemory && UserMemory.shared.enabled

        var context = "Now: \(Self.stampFormatter("yyyy-MM-dd HH:mm EEEE").string(from: now)) "
            + "(\(TimeZone.current.identifier))\nMode: \(currentLevel.rawValue)\nWhy you woke: \(reason)\n\n"
        if !scanned.isEmpty {
            context += "New items scanned since last check:\n"
                + ProactiveScanner.formatForPrompt(scanned) + "\n\n"
        }
        context += "Your notebook:\n" + (notes.isEmpty ? "(empty)" : notes) + "\n\n"
        if canWriteMemory {
            let memList = UserMemory.shared.promptList
            context += "Existing long-term memory files (append durable facts only, never duplicate):\n"
                + (memList.isEmpty ? "(empty)" : memList) + "\n\n"
        }
        context += "Conversation with the user since you last woke, oldest first:\n"
            + (conversation.isEmpty ? "(none)" : conversation) + "\n\n"
        let history = outcomeLines(now: now)
        if !history.isEmpty {
            context += "Messages you sent on your own, and what the user did with them:\n" + history + "\n\n"
        }
        let loops = ChatLoopManager.shared.loops.filter(\.active).map { "- every \($0.intervalMinutes) min: \(String($0.prompt.prefix(160)))" }
        if !loops.isEmpty {
            context += "Scheduled tasks that already run on their own (leave their topics to them):\n"
                + loops.joined(separator: "\n") + "\n\n"
        }

        let tools = agentTools(for: currentLevel)
        let system = proactiveWakeSystemPrompt(level: currentLevel, tools: !tools.isEmpty,
                                               canWriteMemory: canWriteMemory)
        let reply: String?
        if let agent = service as? AgentCapableService, APIKeyStore.selectedProvider.supportsTools, !tools.isEmpty {
            reply = await runAgent(agent, tools: tools, system: system, context: context)
        } else {
            reply = await ask(service, system: proactiveWakeSystemPrompt(level: currentLevel, tools: false,
                                                                         canWriteMemory: canWriteMemory),
                              prompt: context)
        }
        guard let reply, let parsed = Self.parse(reply, now: now) else { return }
        if canWriteMemory, !parsed.memoryUpdates.isEmpty {
            applyMemoryUpdates(parsed.memoryUpdates)
        }
        if let book = parsed.notebook { writeNotebook(book) }
        if let wake = parsed.wake {
            nextWake = wake
        } else if scanned.isEmpty {
            nextWake = nil
        }
        guard level != .off, pending == nil, let text = parsed.message else { return }
        pending = Candidate(key: "agent:\(Int(now.timeIntervalSince1970))", text: text, glance: text,
                            due: now, expires: now.addingTimeInterval(Self.messageGrace), fromAgent: true)
    }

    /// Append distilled durable facts into `UserMemory`, skipping secrets and
    /// duplicate lines.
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

    /// The agent's read-only tools. Scoped to the active level so `minimal`
    /// never reads external mail/connectors unless explicitly needed, while
    /// `active` also exposes strictly read-only connected MCP tools.
    private func agentTools(for level: ProactiveLevel) -> [NotchTool] {
        var tools: [NotchTool] = [DateTimeTool(), ReadPageTool()]
        tools.append(WebSearchTool(provider: APIKeyStore.resolvedSearchBackend()?.searchProvider
            ?? AnySearchProvider()))
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { tools.append(ReadCalendarTool()) }
        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess { tools.append(ReadRemindersTool()) }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty,
           !PermissionPromptGate.automationMayAsk("com.apple.mail") {
            tools.append(ReadMailTool())
        }
        if ClipboardHistory.available { tools.append(ClipboardHistoryTool()) }
        tools.append(SearchHistoryTool { [weak self] query in
            await MainActor.run { self?.model?.searchArchive(query) ?? .empty }
        })
        if level.scansConnectors {
            tools.append(contentsOf: MCPHub.shared.readOnlyAgentTools())
        }
        return tools
    }

    private func runAgent(_ agent: AgentCapableService, tools: [NotchTool], system: String,
                          context: String) async -> String? {
        var harness = AgentHarness(service: agent, registry: ToolRegistry(tools))
        harness.maxIterations = Self.toolRounds
        harness.maxSearchRounds = Self.searchRounds
        harness.requestContext = NoNoRequestContext(surface: NoNoRequestContext.suggest)
        var out = ""
        do {
            try await RequestAudit.$purpose.withValue("proactive") {
                try await harness.run(
                    system: system,
                    messages: [AgentMessage(kind: .text(role: "user", text: context))],
                    onText: { out += $0 },
                    onActivity: { _, _ in },
                    onSources: { _ in },
                    onRetract: { n in out = String(out.dropLast(min(n, out.count))) })
            }
        } catch {
            return nil
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// One request with no tools; nil when it fails or comes back empty.
    private func ask(_ service: AIService, system: String, prompt: String) async -> String? {
        var reply = ""
        do {
            let chunks = RequestAudit.$purpose.withValue("proactive") {
                NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.suggest)
                ) {
                    service.stream(system: system,
                                   messages: [ChatMessage(role: "user", content: prompt)])
                }
            }
            for try await chunk in chunks { reply += chunk }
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
        /// Durable facts to append to `UserMemory`.
        var memoryUpdates: [MemoryUpdate] = []
        /// Nil when the reply had no NOTEBOOK section: the notebook stays.
        var notebook: String?
        var wake: Date?
        var message: String?
    }

    /// The sections that end the agent's reply. Nil when there is no MEMORY,
    /// NOTEBOOK, or MESSAGE section: a reply off the format changes nothing.
    /// A wake is kept between five minutes and fourteen days out.
    static func parse(_ reply: String, now: Date) -> Parsed? {
        let lines = reply.components(separatedBy: .newlines)
        let startCandidates = [
            lines.lastIndex(where: { NotchModel.keyedLine($0).uppercased().hasPrefix("MEMORY:") }),
            lines.lastIndex(where: { NotchModel.keyedLine($0).uppercased().hasPrefix("NOTEBOOK:") }),
            lines.lastIndex(where: { NotchModel.keyedLine($0).uppercased().hasPrefix("MESSAGE:") }),
        ].compactMap { $0 }
        guard let start = startCandidates.min() else { return nil }

        enum Section { case none, memory, notebook }
        var parsed = Parsed()
        var section: Section = .none
        var book: [String]?
        let stamp = stampFormatter("yyyy-MM-dd HH:mm")
        for raw in lines[start...] {
            let line = NotchModel.keyedLine(raw)
            let upper = line.uppercased()
            func value(_ key: String) -> String {
                line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            }
            if upper.hasPrefix("MEMORY:") {
                if let lines = book { parsed.notebook = lines.joined(separator: "\n"); book = nil }
                section = .memory
                let rest = value("MEMORY:")
                if let update = parseMemoryLine(rest) { parsed.memoryUpdates.append(update) }
            } else if upper.hasPrefix("NOTEBOOK:") {
                section = .notebook
                let rest = value("NOTEBOOK:")
                book = rest.isEmpty ? [] : [rest]
            } else if upper.hasPrefix("WAKE:") {
                if let lines = book { parsed.notebook = lines.joined(separator: "\n"); book = nil }
                section = .none
                parsed.wake = stamp.date(from: value("WAKE:")).flatMap {
                    $0 > now.addingTimeInterval(5 * 60) && $0 < now.addingTimeInterval(14 * 24 * 3600) ? $0 : nil
                }
            } else if upper.hasPrefix("MESSAGE:") {
                if let lines = book { parsed.notebook = lines.joined(separator: "\n"); book = nil }
                section = .none
                let text = value("MESSAGE:")
                if !text.isEmpty, text.uppercased() != "NONE", text.count <= 400 { parsed.message = text }
            } else if upper.hasPrefix("BASIS:") {
                section = .none
                continue
            } else if section == .memory {
                if let update = parseMemoryLine(raw) { parsed.memoryUpdates.append(update) }
            } else if section == .notebook {
                book?.append(raw)
            }
        }
        if let lines = book { parsed.notebook = lines.joined(separator: "\n") }
        if let text = parsed.notebook, text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "(EMPTY)" {
            parsed.notebook = ""
        }
        return parsed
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

    // MARK: After a round

    /// After an Ask round: the agent updates its notebook from the exchange
    /// and may set its next wake. It writes nothing to the user here. One
    /// request with no tools, on the model that answers background questions.
    func roundEnded(question: String, answer: String, service: AIService) {
        guard level != .off, !(service is StubAIService), !LicenseLock.isLocked else { return }
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, !ClipPrivacy.containsSecret(asked) else { return }
        let now = Date()
        let isMinimal = level == .minimal
        enqueue { [weak self] in
            guard let self else { return }
            let notes = self.readNotebook()
            var prompt = "Now: \(Self.stampFormatter("yyyy-MM-dd HH:mm EEEE").string(from: now)) "
                + "(\(TimeZone.current.identifier))\n\n"
            prompt += "Your notebook:\n" + (notes.isEmpty ? "(empty)" : notes) + "\n\n"
            if let wake = self.nextWake {
                prompt += "Your next wake is set for \(Self.stampFormatter("yyyy-MM-dd HH:mm").string(from: wake)).\n\n"
            }
            prompt += "The exchange that just ended:\nUser: \(String(asked.prefix(1500)))\n\n"
                + "You: \(String(answer.prefix(1500)))"
            guard let reply = await self.ask(service, system: proactiveNoteSystemPrompt(minimal: isMinimal),
                                             prompt: prompt),
                  let parsed = Self.parse(reply, now: now) else { return }
            if let book = parsed.notebook { self.writeNotebook(book) }
            if let wake = parsed.wake, self.nextWake.map({ wake < $0 }) ?? true { self.nextWake = wake }
        }
    }

    // MARK: Conversation

    /// The conversation since `since` as text for the agent, the newest kept
    /// first up to `digestLimit`. With unified threads that is the main thread
    /// alone; otherwise every thread, merged by time. An answer has no
    /// `sentAt` of its own and takes the time of the message before it. Loop
    /// rounds and turns that look like a credential are left out.
    func conversationDigest(_ history: [NotchModel.HistoryItem], unified: Bool,
                            since: Date, now: Date) -> String {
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
                + String(body.prefix(turn.role == "user" ? 600 : 400))
            guard size + line.count <= Self.digestLimit else { break }
            lines.append(line)
            size += line.count + 1
        }
        return lines.reversed().joined(separator: "\n")
    }

    // MARK: Meetings

    /// An event with someone else in it is on now, and the user has not
    /// declined it. Runs off `@MainActor` so EventKit XPC never stalls the UI.
    private func inMeeting(now: Date) async -> Bool {
        await eventKit.inMeeting(now: now)
    }

    // MARK: Reminders and events

    /// Reads only with access already granted. The engine never raises a
    /// permission prompt; Settings asks when a level is picked
    /// (`requestAccess`).
    private func dueEvents(now: Date) async -> [Candidate] {
        let found = await eventKit.dueEvents(now: now, eventGrace: Self.eventGrace, eventLead: Self.eventLead)
        let clock = DateFormatter()
        clock.timeStyle = .short
        clock.dateStyle = .none
        return found.map { item in
            let time = clock.string(from: item.start)
            let text = item.place.map { L("proactive.event.at", item.title, time, $0) }
                ?? L("proactive.event", item.title, time)
            return Candidate(key: "event:\(item.id):\(Int(item.start.timeIntervalSince1970))",
                             text: text, glance: item.title, due: item.start.addingTimeInterval(-Self.eventLead),
                             expires: item.start.addingTimeInterval(Self.eventGrace))
        }
    }

    private func dueReminders(now: Date) async -> [Candidate] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: now)
        let found = await eventKit.dueReminders(now: now, dayStart: dayStart, reminderGrace: Self.reminderGrace)
        var out: [Candidate] = []
        for due in found where due.timed && due.date <= now
            && due.date > now.addingTimeInterval(-Self.reminderGrace) {
            out.append(Candidate(key: "reminder:\(due.id):\(Int(due.date.timeIntervalSince1970))",
                                 text: L("proactive.reminder", due.title), glance: due.title,
                                 due: due.date, expires: due.date.addingTimeInterval(Self.reminderGrace)))
        }
        // Reminders due today with no time: one message for all of them.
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

    private static func clean(_ text: String?) -> String? {
        let line = text?.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : line
    }

    private static func stampFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    // MARK: Access

    /// Ask for Calendar and Reminders read access, from Settings when a level
    /// is picked. Either one refused just leaves that source out.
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

/// A wake's system prompt. `tools` is false for a backend that runs no tools
/// (a CLI, a provider without tool calls): it works from what it is given.
func proactiveWakeSystemPrompt(level: ProactiveLevel, tools: Bool, canWriteMemory: Bool) -> String {
    let checking: String
    if tools {
        let extra = level.scansConnectors ? ", and read-only tools from connected apps" : ""
        checking = """
        Use your tools only if a scanned item or your notebook genuinely needs \
        more detail (the time, calendar, reminders, mail, web/pages, clipboard, \
        history\(extra)). Do not re-scan what is already provided below, and \
        check each thing at most once.
        """
    } else {
        checking = "Work from what is below; you cannot check anything else."
    }

    let modeRule: String
    switch level {
    case .off, .minimal:
        modeRule = """
        Mode is MINIMAL: only act on things the user explicitly asked you to \
        track, watch, or follow up on. Never invent unsolicited topics.
        """
    case .balanced:
        modeRule = """
        Mode is BALANCED: you receive newly scanned mail items. Most new mail \
        should only be silently distilled into long-term memory (durable facts) \
        or your notebook (open loops / waiting on a reply or deadline). Message \
        the user only when something genuinely deserves their attention now.
        """
    case .active:
        modeRule = """
        Mode is ACTIVE: you receive high-frequency incremental updates from mail \
        and connected apps. Silently distill durable facts into long-term memory \
        and open loops into your notebook. Keep messaging selective — high-frequency \
        scanning is for awareness and memory, not for interrupting on routine noise.
        """
    }

    let memorySection = canWriteMemory
        ? """
        MEMORY:
        <0 to 5 durable facts worth keeping in long-term memory (people, ongoing \
        projects, bookings/travel, preferences, key decisions — NOT transient \
        notifications, OTPs, or secrets). Format each line as:
        - [filename.md] concise durable fact
        Pick an existing filename when it fits, or a short topical one like \
        travel.md / projects.md / contacts.md. Write NONE if nothing is worth \
        storing long-term.>
        """
        : ""

    return """
    You are Notchi, a Mac assistant. This is not a chat turn: you woke up on \
    your own to digest updates and decide whether to write to the user \
    unprompted. Nobody is waiting for a reply.

    \(modeRule)

    You keep a notebook of short-term things you are following for the user. \
    It is below, with any newly scanned items and recent conversation. \(checking)

    Write to the user only when one thing is worth their attention now and \
    they would be glad you said it unprompted: an urgent or important incoming \
    message/update, something they are waiting on changed, something they \
    explicitly asked to be reminded about is due, or a time-sensitive deadline \
    approaches. Not: newsletters, promotions, automated build noise, small talk, \
    anything they already know, anything you already wrote about that they did \
    not take up, anything a scheduled task below already covers, or anything \
    they turned down. Write more of the kinds they replied to and fewer of the \
    kinds they let pass. When in doubt, write nothing (MESSAGE: NONE).

    End your reply with exactly these sections and nothing after them:
    \(memorySection)NOTEBOOK:
    <the whole notebook, rewritten: one "- " line per short-term open item you \
    follow, saying what it is, why, when and how to check it next, and what you \
    found last. Add new open loops from scanned items or conversation. Drop what \
    is settled, no longer wanted, or out of date. At most 30 lines. (empty) when \
    there is nothing.>
    WAKE: <yyyy-MM-dd HH:mm local time, the next time something here needs a \
    look, or NONE>
    MESSAGE: <one or two short sentences to send now, in the language the user \
    writes in, addressed to them as "you" ("你"), naming the thing so it reads \
    clearly on its own, no greeting; or NONE>
    BASIS: <what the message rests on: the source, conversation line, or URL; empty with NONE>
    """
}

/// After an Ask round: update the notebook only.
func proactiveNoteSystemPrompt(minimal: Bool) -> String {
    let criteria = minimal
        ? """
        Mode is MINIMAL. ONLY add a line when the user EXPLICITLY instructed \
        you to watch, track, check back on, or remind them about something \
        (e.g. "let me know when…", "follow up on…", "remind me later", \
        "帮我盯着…", "有回复告诉我"). Do NOT infer follow-ups from ordinary \
        questions, casual chat, or tasks you already answered.
        """
        : """
        Worth a line: something the user is waiting on that may change (a \
        release, a price, a reply, a result, an order); something they said they \
        would do, with its time; a question you asked them that you cannot go on \
        without; something you said you would do or could not finish; how \
        something they are working on turned out, when that is worth asking \
        about later. Not worth a line: small talk, a question fully answered, \
        anything they turned down or you refused, anything a reminder or event \
        was just set for.
        """
    return """
    You are Notchi, a Mac assistant that also writes to the user on its own at \
    times you choose. You keep a notebook of what you are following for the user. \
    An exchange with the user just ended. Update the notebook from it; you do not \
    write to the user now.

    \(criteria) Settle lines this exchange answered or the user no longer wants. \
    Change nothing when there is nothing.

    Reply with exactly these sections and nothing else:
    NOTEBOOK:
    <the whole notebook, rewritten: one "- " line per thing, saying what it is, \
    why, when and how to check it next. At most 30 lines. (empty) when there is \
    nothing.>
    WAKE: <yyyy-MM-dd HH:mm local time, when something here first needs a look, \
    or NONE>
    """
}

// MARK: - Incremental Scanner

/// Lightweight, strictly read-only incremental scanner for `balanced` (mail)
/// and `active` (mail + connected stream connectors). Tracks per-source cursors
/// and seen item IDs so empty polls cost zero LLM tokens.
@MainActor
final class ProactiveScanner {
    struct ScannedItem: Sendable {
        let id: String
        let source: String
        let title: String
        let sender: String
        let date: String
        let snippet: String
    }

    private struct CursorState: Codable {
        var lastScanned: [String: Date] = [:]
        var seenIDs: [String: Date] = [:]
    }

    private static let cursorKey = "proactive.scanCursors"
    /// Curated connectors that expose a meaningful read-only activity/inbox stream.
    private static let mailConnectorIDs: Set<String> = ["gmail", "outlook"]
    private static let streamConnectorIDs: Set<String> = [
        "slack", "github", "linear", "googlecalendar", "notion",
        "granola", "fathom", "jira", "asana", "discord", "microsoft_teams",
    ]
    /// Realtime connectors poll every 5 min in `active`; moderate ones every 15 min.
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

    private static var appleMailReady: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
            && !PermissionPromptGate.automationMayAsk("com.apple.mail")
    }

    /// Display names of sources that will be scanned for `level` right now.
    func activeSourceTitles(for level: ProactiveLevel) -> [String] {
        guard level.scansMail else { return [] }
        var titles: [String] = []
        let live = MCPHub.shared.liveConnections()
        for entry in live where Self.mailConnectorIDs.contains(entry.name) {
            titles.append(entry.title)
        }
        if Self.appleMailReady {
            titles.append("Apple Mail")
        }
        if level.scansConnectors {
            for entry in live where Self.streamConnectorIDs.contains(entry.name) {
                titles.append(entry.title)
            }
        }
        return titles
    }

    /// Poll all due sources for `level`, returning only new, non-secret,
    /// non-noise items since each source's last cursor.
    func scan(level: ProactiveLevel, now: Date) async -> [ScannedItem] {
        guard level.scansMail else { return [] }

        let live = MCPHub.shared.liveConnections()
        let includeAppleMail = Self.appleMailReady

        struct Target: Sendable {
            let id: String
            let title: String
            let since: Date
            let connection: MCPConnection?
            let toolNames: Set<String>
        }

        var targets: [Target] = []
        func minInterval(for sourceID: String) -> TimeInterval {
            if level == .balanced { return 25 * 60 }
            return Self.moderatePollIDs.contains(sourceID) ? 14 * 60 : 4 * 60
        }
        func initialLookback(for sourceID: String) -> TimeInterval {
            Self.mailConnectorIDs.contains(sourceID) || sourceID == "apple-mail" ? 2 * 3600 : 3600
        }
        func maybeAdd(id: String, title: String, connection: MCPConnection?, tools: [MCPToolInfo]) {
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
        if level.scansConnectors {
            for entry in live where Self.streamConnectorIDs.contains(entry.name) {
                maybeAdd(id: entry.name, title: entry.title, connection: entry.connection, tools: entry.tools)
            }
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
            let when = item.date.isEmpty ? "" : " (\(item.date))"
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
