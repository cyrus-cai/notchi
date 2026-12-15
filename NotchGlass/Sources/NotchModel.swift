import SwiftUI
import Combine
import AppKit   // NSWorkspace — opening Notes/Reminders for a Recent capture
import Carbon.HIToolbox
import UniformTypeIdentifiers   // UTType — is a pasted file URL an image? (agent ⌘V)
import PDFKit   // the text of a PDF dropped on the island
import Vision   // the text of a screen area, for a model that cannot read images
import ScreenCaptureKit   // full-screen screenshot without subprocess TCC drift
import AudioToolbox   // MessageTone — system sounds
import os             // copyTiming — how long each step of a handled copy takes

/// Which surface (`Notch` vs. top-right `Menu bar` card) receives default
/// summons, global screenshots, and notifications when both modes are enabled.
enum PrimaryMode: String, CaseIterable, Identifiable {
    case notch
    case menuBar

    var id: String { rawValue }
    static var current: PrimaryMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: "primaryMode"),
               let value = PrimaryMode(rawValue: raw) {
                return value
            }
            if let legacy = UserDefaults.standard.string(forKey: "screenshotDestination"), // internal-state: one-time migration from legacy screenshotDestination
               let value = PrimaryMode(rawValue: legacy) {
                UserDefaults.standard.set(value.rawValue, forKey: "primaryMode")
                return value
            }
            return .notch
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "primaryMode") }
    }

    var label: String {
        switch self {
        case .notch:   return L("appearance.primaryMode.notch")
        case .menuBar: return L("appearance.primaryMode.menuBar")
        }
    }

    /// Whether default routing should land in the menu bar card rather than
    /// the notch island, respecting whichever modes are enabled.
    static var resolvesToMenuBar: Bool {
        let notchOn = NotchMode.isEnabled
        let menuBarOn = MenuBarIconVisibility.current == .shown
        if !notchOn { return true }
        if !menuBarOn { return false }
        return current == .menuBar
    }
}

/// Images loaded back out of the history store (`NotchModel.historyImage(named:)`),
/// keyed by filename. File-scope rather than a static on the (main-actor) model, so
/// the loader can stay `nonisolated` — a thumbnail is read from wherever the view or
/// a background sweep happens to run. `NSCache` is thread-safe and evicts under
/// memory pressure, so a big archive can't pin every screenshot it ever saw in RAM.
private let historyImageCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 40
    cache.totalCostLimit = 8 * 1024 * 1024
    return cache
}()

/// On-disk per-thread storage for `HistoryItem.turns` (`Application Support/Notch/HistoryTurns/<id>.json`).
/// Keeping full transcripts out of `NotchModel.history` drops tens of MB of resident
/// `Swift.StringStorage` and `Turn` arrays while remaining transparent to every reader
/// via `HistoryItem.conversation`.
private enum HistoryTurnStore {
    private final class Box: NSObject {
        let turns: [NotchModel.Turn]
        init(_ turns: [NotchModel.Turn]) { self.turns = turns }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 6
        return c
    }()

    /// The cache serves repeated reads close together (a streaming round
    /// rebasing on every chunk, one pass over several threads). Every thread
    /// but the main one is dropped `idleRelease` seconds after the last read or
    /// write. NSCache never evicts without memory pressure, and launch alone
    /// reads the main thread and every sub-thread (`upgradeSubThreadReports`),
    /// so without this six full transcripts stayed resident for the life of the
    /// process. The main thread stays: the resting notch's peek and the
    /// menu-bar card read it on every redraw.
    private static let idleRelease: TimeInterval = 20
    private nonisolated(unsafe) static var releaseWork: DispatchWorkItem?
    private nonisolated(unsafe) static var keys = Set<String>()
    private nonisolated(unsafe) static var pinnedKey: String?
    private static let releaseLock = NSLock()

    private nonisolated static func remember(_ key: String, pinned: Bool) {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        keys.insert(key)
        if pinned { pinnedKey = key }
        releaseWork?.cancel()
        let work = DispatchWorkItem { releaseUnpinned() }
        releaseWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + idleRelease, execute: work)
    }

    private nonisolated static func releaseUnpinned() {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        for key in keys where key != pinnedKey {
            cache.removeObject(forKey: key as NSString)
        }
        keys = pinnedKey.map { [$0] } ?? []
    }

    #if DEBUG
    // TEMP memory census.
    nonisolated static func debugCount() -> String {
        releaseLock.lock()
        defer { releaseLock.unlock() }
        return keys.filter { cache.object(forKey: $0 as NSString) != nil }.map { String($0.prefix(8)) }
            .joined(separator: ",")
    }
    #endif

    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        return base.appendingPathComponent("Notch", isDirectory: true)
            .appendingPathComponent("HistoryTurns", isDirectory: true)
    }

    nonisolated static func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    /// `pinned`: the main thread, kept past the idle release.
    nonisolated static func load(id: UUID, pinned: Bool = false) -> [NotchModel.Turn]? {
        let key = id.uuidString
        if let hit = cache.object(forKey: key as NSString) {
            remember(key, pinned: pinned)
            return hit.turns
        }
        guard let turns = loadUncached(id: id) else { return nil }
        cache.setObject(Box(turns), forKey: key as NSString)
        remember(key, pinned: pinned)
        return turns
    }

    nonisolated static func loadUncached(id: UUID) -> [NotchModel.Turn]? {
        guard let data = try? Data(contentsOf: fileURL(for: id)),
              let turns = try? JSONDecoder().decode([NotchModel.Turn].self, from: data)
        else { return nil }
        return turns
    }

    @discardableResult
    nonisolated static func save(_ turns: [NotchModel.Turn], for id: UUID) -> Bool {
        guard let data = try? JSONEncoder().encode(turns) else { return false }
        traceDropped(previous: cache.object(forKey: id.uuidString as NSString)?.turns, now: turns, id: id)
        let url = fileURL(for: id)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        cache.setObject(Box(turns), forKey: id.uuidString as NSString)
        remember(id.uuidString, pinned: false)
        return true
    }

    /// Logs a save that leaves out turns the previous save of the same thread
    /// had, with the calls that led to it, to `Notchi/turn-trace.log`. On
    /// 2026-12-07 the first message after two launches lost one turn (09:40
    /// the user's "test", 10:03 the reply to "hello") and nothing recorded
    /// which path wrote the shorter list.
    private nonisolated static func traceDropped(previous: [NotchModel.Turn]?, now: [NotchModel.Turn], id: UUID) {
        guard let previous, !previous.isEmpty else { return }
        let kept = Set(now.map(\.id))
        let dropped = previous.filter { !kept.contains($0.id) }
        guard !dropped.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let lines = dropped.prefix(4).map { "  - \($0.role) \(String($0.text.prefix(24)).replacingOccurrences(of: "\n", with: " "))" }
        let stack = Thread.callStackSymbols.dropFirst(2).prefix(8).map { "    " + $0 }
        let entry = (["\(stamp) thread=\(id.uuidString.prefix(8)) dropped=\(dropped.count) before=\(previous.count) after=\(now.count)"]
            + lines + stack).joined(separator: "\n") + "\n"
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Notchi/turn-trace.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? Data(entry.utf8).write(to: url)
        }
    }

    nonisolated static func delete(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            cache.removeObject(forKey: id.uuidString as NSString)
        }
        DispatchQueue.global(qos: .utility).async {
            for id in ids {
                try? FileManager.default.removeItem(at: fileURL(for: id))
            }
        }
    }

    nonisolated static func prune(keeping ids: Set<UUID>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for name in names where name.hasSuffix(".json") {
            let stem = String(name.dropLast(5))
            if let uuid = UUID(uuidString: stem), ids.contains(uuid) { continue }
            let url = directory.appendingPathComponent(name)
            let written = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let written, written > cutoff { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    nonisolated static func clearMemoryCache() {
        cache.removeAllObjects()
    }
}

/// Decodes a JSON array element-by-element, dropping any element that fails to
/// decode instead of failing the whole array. Used for persisted history so one
/// corrupt or future-incompatible row can't wipe every Recent item (see
/// `decodeHistory`). A single `try? decode([T].self …)` is all-or-nothing; this
/// isolates each element behind its own `try?`.
private struct LossyArray<T: Decodable>: Decodable {
    let elements: [T]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [T] = []
        while !container.isAtEnd {
            // Decode each element into a throwaway wrapper so a failure advances the
            // container past the bad element (a bare `try? container.decode(T.self)`
            // leaves the cursor stuck and loops forever). The wrapper swallows the
            // error and yields nil; the element is then skipped.
            if let decoded = try container.decode(LossyElement<T>.self).value {
                result.append(decoded)
            }
        }
        elements = result
    }
}

/// One element of a `LossyArray`: decodes a `T`, or captures the failure as `nil`
/// while still consuming the element so the parent container can advance.
private struct LossyElement<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// The live conversation's turns, split into their own ObservableObject so the
/// ~30Hz streaming flushes invalidate ONLY the views that actually render the
/// thread (NotchBody observes this store directly). Before the split `turns` was
/// `@Published` on `NotchModel` itself, and — `@Published` granularity being the
/// whole object — every streamed chunk re-evaluated the body of EVERY surface
/// observing the model: the settings panel, onboarding, What's New, the History
/// window, none of which render the conversation. The model still exposes a
/// `turns` forwarder so its own logic reads/writes exactly as before.
///
/// A streaming flush goes one level further: its text is written here
/// `silently` and published through `LiveAnswerText`, which only the streaming
/// answer's own view observes, so a flush no longer re-evaluates the whole
/// result page (header, composer, every other message).
@MainActor
final class ConversationStore: ObservableObject {
    var turns: [NotchModel.Turn] = [] {
        willSet { if !quiet { objectWillChange.send() } }
        didSet {
            drawnCache = nil
            streamingCache = nil
            agentCache = nil
            loopCache = nil
            indexCache = nil
        }
    }
    private var quiet = false

    // What the thread's views read off the turns, worked out once per write.
    // Each was a pass over the whole thread, and every mounted turn ran
    // several of them on each redraw.
    private var drawnCache: [NotchModel.Turn]?
    private var streamingCache: Bool?
    private var agentCache: Bool?
    private var loopCache: Bool?
    private var indexCache: [UUID: Int]?

    /// The turns the thread draws (`Turn.isDrawn`).
    var drawnTurns: [NotchModel.Turn] {
        if let drawnCache { return drawnCache }
        let drawn = turns.filter(\.isDrawn)
        drawnCache = drawn
        return drawn
    }

    var isStreaming: Bool {
        if let streamingCache { return streamingCache }
        let streaming = turns.contains { $0.streaming }
        streamingCache = streaming
        return streaming
    }

    var hasAgentTurn: Bool {
        if let agentCache { return agentCache }
        let agent = turns.contains { $0.isAgent }
        agentCache = agent
        return agent
    }

    /// Whether the loop started the thread (its first turn is round one).
    /// A conversation a loop runs in is not one: it keeps the ordinary layout.
    var hasLoopRound: Bool {
        if let loopCache { return loopCache }
        let loop = turns.first?.loopRound != nil
        loopCache = loop
        return loop
    }

    func index(of id: UUID) -> Int? {
        if let indexCache { return indexCache[id] }
        var map: [UUID: Int] = [:]
        map.reserveCapacity(turns.count)
        for (i, turn) in turns.enumerated() { map[turn.id] = i }
        indexCache = map
        return map[id]
    }

    /// Write without invalidating the views that observe the store.
    func silently(_ write: () -> Void) {
        quiet = true
        write()
        quiet = false
    }
}

/// The text of the answer streaming on screen, for its own view to observe
/// (`ConversationStore.silently`). `id` names the answer turn it belongs to.
@MainActor
final class LiveAnswerText: ObservableObject {
    @Published private(set) var id: UUID?
    @Published private(set) var text = ""

    /// A store that never changes, for turns that are not streaming, so their
    /// view keeps one type whether or not it streams.
    static let inert = LiveAnswerText()

    func set(id: UUID, text: String) {
        if self.id != id { self.id = id }
        self.text = text
    }
}

/// The notch's interaction state. Mirrors the prototype's `mode` plus the
/// open/closed state, and owns the history list + AI calls.
@MainActor
final class NotchModel: ObservableObject {
    enum Mode: Equatable {
        case idle      // resting input, may show "Recent"
        case load      // waiting on the AI
        case result    // showing an answer
    }

    /// Where pressing Enter on the current line will *send* it — whatever the user
    /// last pinned, and nothing else. This is a routing destination, NOT a rendered
    /// surface: there's only ever one input on screen ("Type anything…"). It just
    /// determines whether Enter asks the AI or files the line somewhere.
    ///   · `chat`     — ask the AI a question (idle/load/result)
    ///   · `note`     — file the line as a new note in Apple Notes
    ///   · `reminder` — file the line in Apple Reminders with the time it names
    enum Panel: String, Equatable {
        case chat
        case note
        case reminder
    }

    /// One bubble in the on-screen conversation. `role` is `"user"` or
    /// `"assistant"`; the assistant turn is created empty and filled as the stream
    /// arrives (`streaming` is true until it finishes), which is what lets the text
    /// appear to grow in place.
    struct Turn: Identifiable, Codable, Equatable {
        var id = UUID()
        var role: String     // "user" | "assistant"
        var text: String
        var streaming: Bool = false
        /// The prompt-shortcut request still belongs to the transcript and wire
        /// context, but its generated instruction + selected-text payload is an
        /// implementation detail and should not render as a user bubble.
        var hidesUserBubble: Bool = false
        /// True on the *user* turn whose message was enriched with the clipboard, so
        /// the result view can show a permanent "based on what you copied" trace above
        /// it — not a flag that flashes during load and vanishes. Always false on
        /// assistant turns.
        var usedClipboard: Bool = false
        /// A transient "🔍 searching…" label shown on a *streaming assistant* turn
        /// while the agent harness runs a tool, then cleared. Purely runtime UI — it
        /// is never persisted (no `CodingKey`), so a saved conversation never carries
        /// a stale activity line. `nil` whenever no tool is running.
        var toolActivity: String? = nil
        /// The rest of a live answer's presentation state. These values are
        /// runtime-only, just like `toolActivity`: detached windows mirror the
        /// exact state the panel renders instead of reconstructing a second,
        /// lossy "Thinking" state from the question text.
        var thinkingWord: String? = nil
        var thinkingOrbState: OrbState? = nil
        var thinkingStartedAt: Date? = nil
        var lastProgressAt: Date? = nil
        var pendingQuestion: PendingUserQuestion? = nil
        /// Web sources behind this assistant answer, when it was grounded by a
        /// search tool (GLM today). Drives the clickable source badge under the
        /// answer. Persisted, so reopening a recent item keeps its sources.
        var sources: [WebSource] = []
        /// True on an *assistant* turn whose text is a failure reason written by the
        /// error path (the XII-85 error card), not model output. Persisted, because a
        /// later successful round snapshots the whole thread into history — and the
        /// wire context must keep filtering the error turn out after a reopen, so the
        /// model never sees "Anthropic · HTTP 401" as something it once said.
        var isError: Bool = false
        /// The model this assistant turn was regenerated with (XII-135), when it
        /// differs from the user's default — set by a one-shot "regenerate with…"
        /// pick so the answer can show which model produced it. `nil` for the normal
        /// case (default model), so a plain answer carries no annotation. Persisted,
        /// so a reopened thread still shows the badge.
        var regenModel: String? = nil
        /// The concrete model the provider actually ran for this assistant answer,
        /// as echoed back in the stream's `model` field. Its whole reason to exist
        /// is the `openrouter/free` auto-router: the request only names the router,
        /// so this is the sole record of which model really replied (e.g.
        /// `openai/gpt-oss-20b:free`). The footer strips the vendor prefix and
        /// `:free` suffix to show a bare model name. `nil` when the provider didn't
        /// report one (or on the plain non-agent path). Persisted, so a reopened
        /// thread still shows it.
        var answerModel: String? = nil

        /// The images this (user) turn rode in with — the copied screenshot an Ask
        /// attached, or the shots pasted into an agent task — as filenames under
        /// `NotchModel.historyImagesDirectory`, never bytes: the archive is one JSON
        /// file rewritten after every answer, and inlining base64 screenshots would
        /// add hundreds of KB to every rewrite. Empty for a plain text turn; a file
        /// that's since been deleted simply renders as nothing.
        var imageFiles: [String] = []

        /// True on a turn that is an agent run's record (the task prompt, the
        /// CLI's report) rather than a chat exchange. Gates the chat-only
        /// affordances on a reopened run: regenerate would re-run the task's
        /// prompt against the *chat model*, which can't touch the run's folder —
        /// so an agent report never offers it. Persisted, so a reopened run
        /// stays distinguishable from an Ask thread.
        var isAgent: Bool = false

        /// An agent answer turn's work trail — the round's tool calls and
        /// narration, sliced per round at settle (`AgentExchange.log`). The
        /// reopened record renders it above the report, so the thread reads
        /// like the live detail page did. `nil` on chat turns and on agent
        /// records filed before the trail was persisted.
        var agentLog: [AgentLogEntry]? = nil
        /// Reasoning-model scratchpad for a chat answer, folded behind a
        /// "Thinking" line. `nil` when the model didn't emit a thinking channel.
        /// Persisted so a reopened thread still has the fold.
        var reasoning: String? = nil
        /// The `/loop` round this turn belongs to (1, 2, …) — on both the round's
        /// question and its answer. Nil on every turn the user typed. The loop
        /// record's round column and `wireContext` read it. Persisted.
        var loopRound: Int? = nil
        /// The loop this round belongs to, on both its question and its answer —
        /// a thread can hold several loops. Nil on turns the user typed and on
        /// rounds saved before turns carried it (their loop's id is the
        /// thread's). Persisted.
        var loopID: UUID? = nil
        /// The emoji Jev put on this *user* turn (`/v1/react`) — shown on the
        /// bubble's corner. Nil on assistant turns and when Jev chose none.
        /// Persisted, so a reopened thread keeps it.
        var reaction: String? = nil
        /// Emoji the user put on this message from its right-click menu, in the
        /// order added, each on the bubble it was put on. Sent to the model as
        /// a note on the next user message (`contextMessages`). Persisted.
        var userReactions: [UserReaction] = []
        /// Emoji the chat model put on a bubble of this message with
        /// `react_to_message`, each on its bubble. Persisted.
        var modelReactions: [UserReaction] = []
        /// Optional quoted reference shown at the top of an assistant bubble
        /// (e.g. which reacted message/excerpt a reaction-triggered reply answers).
        var replyQuote: String? = nil
        /// On a reply Notchi wrote to the user's emoji reaction: the bubbles
        /// the reaction was on (`NotchModel.reactionKey`). Those bubbles show
        /// "Made 1 response", which jumps here. Persisted.
        var reactionSources: [String] = []
        /// A reply to a reaction: arriving, it leaves the thread's scroll
        /// position where it is ("Made 1 response" leads to it).
        var isReactionReply: Bool { !reactionSources.isEmpty }

        struct UserReaction: Codable, Equatable, Hashable {
            var emoji: String
            /// Which bubble of the message: "message" for a whole user message,
            /// "lead" or a bubble key (`AssistantTurnView.keyed`) for an answer.
            var segment: String
            /// The start of that bubble's text, for the model's note.
            var excerpt: String
        }

        /// The emoji on one bubble, in the order added.
        func reactions(on segment: String) -> [String] {
            userReactions.filter { $0.segment == segment }.map(\.emoji)
        }

        /// The emoji on a user message.
        var messageReactions: [String] { reactions(on: "message") }

        /// Notchi's emoji on one bubble: Jev's tapback (`reaction`, on a user
        /// message) first, then the model's own, without repeats.
        func notchiReactions(on segment: String) -> [String] {
            var out: [String] = []
            if segment == "message", let reaction { out.append(reaction) }
            for r in modelReactions where r.segment == segment && !out.contains(r.emoji) {
                out.append(r.emoji)
            }
            return out
        }

        /// Notchi's emoji on a user message.
        var notchiMessageReactions: [String] { notchiReactions(on: "message") }

        /// The short ref the model uses to name this message (`react_to_message`).
        var ref: String { String(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased() }

        /// A bubble's ref: the message ref, plus the bubble key for any bubble
        /// but the message's first.
        func ref(segment: String) -> String {
            segment == "message" || segment == "lead"
                ? ref
                : ref + "/" + segment.replacingOccurrences(of: "\u{1e}", with: "/")
        }
        /// A *user* turn that came in from the Notchi bot in Telegram
        /// (`TelegramBridge`), marked under its bubble. Persisted.
        var fromTelegram: Bool = false
        /// A *user* turn that came in from Signal (`SignalBridge`), marked
        /// under its bubble. Persisted.
        var fromSignal: Bool = false
        /// A *user* turn sent with ⌘↵: saved into the thread with no reply.
        /// It rides in the context of later rounds. Persisted.
        var savedOnly: Bool = false
        /// Pages this *assistant* answer handed over that the harness found
        /// open — written on a line of their own.
        /// Their lines in `text` are drawn as cards, like a page the search
        /// returned (`LinkCardSplitter`). Persisted, so a reopened thread keeps
        /// its cards.
        var sharedLinks: [String] = []
        /// True on a turn the app wrote into the thread itself (the unified
        /// threads guide), not one the user sent or a model answered. Drawn like
        /// any other turn, never sent to the model. Persisted.
        var isLocal: Bool = false
        /// Structured localization spec for local guided/proactive turns, so
        /// switching App Language updates existing guide bubbles live instead
        /// of freezing them in the language active when the guide ran.
        var localizedParts: [LocalizedPart]? = nil

        struct LocalizedPart: Codable, Equatable {
            enum Arg: Codable, Equatable {
                case string(String)
                case int(Int)
            }
            var key: String?
            var literal: String?
            var args: [Arg] = []

            static func key(_ key: String, _ args: Arg...) -> LocalizedPart {
                LocalizedPart(key: key, literal: nil, args: args)
            }

            static func raw(_ text: String) -> LocalizedPart {
                LocalizedPart(key: nil, literal: text, args: [])
            }

            var resolved: String {
                if let literal { return literal }
                guard let key else { return "" }
                let template = Localization.shared.string(key)
                guard !args.isEmpty else { return template }
                let cArgs: [CVarArg] = args.map {
                    switch $0 {
                    case .string(let s): return s as NSString
                    case .int(let n): return Int64(n)
                    }
                }
                return String(format: template, arguments: cArgs)
            }
        }

        static func local(role: String, parts: [LocalizedPart], streaming: Bool = false) -> Turn {
            var turn = Turn(role: role,
                            text: parts.map(\.resolved).joined(separator: "\n\n"),
                            streaming: streaming)
            turn.isLocal = true
            turn.localizedParts = parts
            return turn
        }

        /// The text to draw on screen: resolves `localizedParts` live in the
        /// active language, or maps known legacy English local turns saved
        /// before `localizedParts` existed.
        var displayText: String {
            if let localizedParts, !localizedParts.isEmpty {
                return localizedParts.map(\.resolved).joined(separator: "\n\n")
            }
            if isLocal, let migrated = Self.resolveLegacyLocalText(text) {
                return migrated
            }
            return text
        }

        private static let legacyLocalExactKeys: [String: String] = {
            let keys = [
                "welcome.invite", "welcome.b.open", "welcome.b.search",
                "welcome.b.memory", "welcome.b.commands", "welcome.b.audit",
                "welcome.bye", "welcome.offer.login", "welcome.done.login",
                "welcome.failed.login", "welcome.turnOn", "welcome.skip",
                "unifiedIntro.start", "unifiedIntro.b2", "unifiedIntro.b3",
                "unifiedIntro.switched.free", "unifiedIntro.switched", "unifiedIntro.free",
                "unifiedIntro.end", "unifiedIntro.separate", "unifiedIntro.reply.separate",
                "autoRetire.invite", "autoRetire.continue", "autoRetire.b1", "autoRetire.choose",
                "paidCutoff.b1", "paidCutoff.b1.claim", "paidCutoff.b2",
                "menuBar.cardTip", "license.thread.thanks", "feedback.issueSent",
            ]
            var map: [String: String] = [
                // Pre-0.9.3x wording before Audit moved under Privacy.
                "Settings → Audit lists every request I send: the model, where it was sent, how long it took, and the tokens it used. The record stays on this Mac.": "welcome.b.audit",
            ]
            for key in keys {
                if let en = Strings.en[key] { map[en] = key }
            }
            return map
        }()

        private static func resolveLegacyLocalText(_ raw: String) -> String? {
            let parts = raw.components(separatedBy: "\n\n")
            var matched = false
            let resolved = parts.map { part -> String in
                if let key = legacyLocalExactKeys[part] {
                    matched = true
                    return L(key)
                }
                if part.hasPrefix("Your "), part.hasSuffix(" welcome gift pays for the answers.") {
                    let amount = String(part.dropFirst("Your ".count).dropLast(" welcome gift pays for the answers.".count))
                    matched = true
                    return L("welcome.gift", amount)
                }
                if part.hasPrefix("Your "), part.hasSuffix("-day free trial has started. Everything works until it ends.") {
                    let numStr = String(part.dropFirst("Your ".count).dropLast("-day free trial has started. Everything works until it ends.".count))
                    if let days = Int(numStr) {
                        matched = true
                        return L("welcome.trial", days)
                    }
                }
                if part.hasPrefix("Notchi "), part.hasSuffix(" is here. Shall we take a look at what's new?") {
                    let version = String(part.dropFirst("Notchi ".count).dropLast(" is here. Shall we take a look at what's new?".count))
                    matched = true
                    return L("unifiedIntro.invite", version)
                }
                if part.hasPrefix("Notchi "), let range = part.range(of: " adds Audit.") {
                    let version = String(part[part.index(part.startIndex, offsetBy: "Notchi ".count)..<range.lowerBound])
                    matched = true
                    return L("auditIntro.invite", version)
                }
                if part.hasSuffix(" adds unified threads. Everything you ask in the notch now goes into one conversation, like this one.") {
                    let version = String(part.dropLast(" adds unified threads. Everything you ask in the notch now goes into one conversation, like this one.".count))
                    matched = true
                    return L("unifiedIntro.b1", version)
                }
                if part.hasPrefix("This conversation uses "), part.hasSuffix(", an official Notchi model served by a US provider.") {
                    let name = String(part.dropFirst("This conversation uses ".count).dropLast(", an official Notchi model served by a US provider.".count))
                    matched = true
                    return L("unifiedIntro.about", name)
                }
                if part.hasPrefix("End tour (keep using "), part.hasSuffix(")") {
                    let name = String(part.dropFirst("End tour (keep using ".count).dropLast(1))
                    matched = true
                    return L("unifiedIntro.endKeeping", name)
                }
                if part.hasPrefix("OK. This conversation stays on "), part.hasSuffix(".") {
                    let name = String(part.dropFirst("OK. This conversation stays on ".count).dropLast(1))
                    matched = true
                    return L("unifiedIntro.reply.auto", name)
                }
                if part.hasPrefix("OK. This conversation now uses "), part.hasSuffix(".") {
                    let name = String(part.dropFirst("OK. This conversation now uses ".count).dropLast(1))
                    matched = true
                    return L("unifiedIntro.reply.previous", name)
                }
                if part.hasPrefix("Auto currently uses "), part.hasSuffix(", served by a US provider. From now on, the model list shows each model by its own name.") {
                    let name = String(part.dropFirst("Auto currently uses ".count).dropLast(", served by a US provider. From now on, the model list shows each model by its own name.".count))
                    matched = true
                    return L("autoRetire.b2", name)
                }
                if part.hasPrefix("OK. "), part.hasSuffix(" is now your default. You can change it anytime in Settings → Model.") {
                    let name = String(part.dropFirst("OK. ".count).dropLast(" is now your default. You can change it anytime in Settings → Model.".count))
                    matched = true
                    return L("autoRetire.reply", name)
                }
                if part.hasPrefix("Use "), !part.contains("\n") {
                    let name = String(part.dropFirst("Use ".count))
                    if !name.isEmpty {
                        matched = true
                        return L("autoRetire.use", name)
                    }
                }
                return part
            }
            return matched ? resolved.joined(separator: "\n\n") : nil
        }
        /// True on an *assistant* turn Notchi wrote on its own (`ProactiveEngine`):
        /// a due reminder, a starting event, a follow-up. Unlike a local turn
        /// it reaches the model, as a note on the user's next message
        /// (`wireContext`), so a reply to it is understood. Persisted.
        var proactive: Bool = false
        /// Notes, reminders and events this *assistant* answer filed through
        /// `create_note` / `create_reminder` / `create_event`, in call order. Drawn as a line
        /// above the answer, like "Searched the web", that opens the item in
        /// its app. Persisted.
        var captures: [Capture] = []
        /// The first-run guide's example card this *assistant* turn draws in
        /// place of text (`WelcomeExample`). Persisted, so the guide's thread
        /// reads the same when reopened.
        var example: WelcomeExample? = nil
        /// The first-run guide's license card this *assistant* turn draws in
        /// place of text (`WelcomeLicenseCard`). Persisted, like `example`.
        var licenseCard: Bool = false
        /// The first-run guide's settings card this *assistant* turn draws in
        /// place of text (`WelcomeSettingsLinkCard`). Persisted, like `example`.
        var settingsCard: WelcomeSettingsCard? = nil
        /// The first-run guide's looping media clip this *assistant* turn draws
        /// in place of text (`WelcomeMediaCard`). Persisted, like `example`.
        var media: WelcomeMedia? = nil
        /// When the user sent this *user* turn. `wireContext` writes it on the
        /// message, so a model reading a thread that spans days can tell an old
        /// "明天" from today's. Nil on assistant turns and on turns saved before
        /// it existed. Persisted.
        var sentAt: Date? = nil
        /// An *assistant* answer cut off before it finished — the connection
        /// dropped or the user pressed stop with text already written. Draws
        /// "Continue" under it (`continueAnswer`). Persisted.
        var interrupted: Bool = false
        /// One line per tool call this *assistant* answer made, with what came
        /// back (`ToolTrail.line`). `wireContext` writes them above the answer,
        /// so a later round knows what was run and where files went; the text
        /// alone left the model guessing ("lösche die Screenshots" deleted
        /// nothing — the round that took them was down to one sentence).
        /// Not drawn. Persisted.
        var toolTrail: [String] = []

        /// This answer ran something on the cloud machine. Drawn as a line in
        /// the settled headline's face.
        var usedCloudMachine: Bool { toolTrail.contains(where: ToolTrail.ranCloudMachine) }
        /// Folders on this Mac this answer's file calls worked in
        /// (`ToolTrail.folder(of:)`), first use first. Drawn beside the
        /// cloud machine line. Persisted.
        var folders: [String] = []
        /// A line the app wrote into the main thread where a round was moved
        /// to a sub-thread (`create_thread` / `move_to_thread`): the
        /// sub-thread's id. `text` holds its title. Drawn as a link that opens
        /// it; local, so never sent to the model. Persisted.
        var threadLink: UUID? = nil
        /// A `threadLink` line that reports a sub-thread's newest loop round,
        /// not a round moved there. The main thread keeps one per sub-thread,
        /// the newest. Persisted.
        var threadReport: Bool = false
        /// The sentence this *assistant* answer opened with before its first
        /// tool call ("好，我去查一下…"), exactly as it starts `text`; or the
        /// acknowledgement line, which is not in `text`. Telegram
        /// and Signal send it as its own message as soon as it is set, then the
        /// rest of the answer when the round ends. Not persisted.
        var lead: String? = nil

        struct Capture: Codable, Equatable, Hashable {
            var kind: CaptureRequest.Kind
            /// Same value `HistoryItem.link` stores for the capture's Recent row.
            var link: String?
        }

        /// Whether the thread draws this turn. Two kinds stay in the transcript
        /// without a place on screen: a prompt shortcut's hidden request, and
        /// the empty answer of a round the user replaced with a new line before
        /// any text arrived. Drawn, that answer is a blank card a line tall
        /// between the two questions.
        var isDrawn: Bool {
            if hidesUserBubble { return false }
            if isScheduledRoundInFlight { return false }
            guard role == "assistant", !streaming, !isError else { return true }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !sources.isEmpty || !sharedLinks.isEmpty
                || !(agentLog ?? []).isEmpty || !captures.isEmpty || example != nil || licenseCard || settingsCard != nil || media != nil
        }

        /// The answer of a scheduled loop round (round 2 on) still running.
        /// Nobody asked for it just now, so it shows no wait or tool rows and
        /// is drawn only once it has finished. A question it puts to the user
        /// still shows.
        var isScheduledRoundInFlight: Bool {
            role == "assistant" && streaming && (loopRound ?? 0) > 1 && pendingQuestion == nil
        }

        init(id: UUID = UUID(), role: String, text: String,
             streaming: Bool = false, usedClipboard: Bool = false,
             hidesUserBubble: Bool = false) {
            self.id = id; self.role = role; self.text = text
            self.streaming = streaming; self.usedClipboard = usedClipboard
            self.hidesUserBubble = hidesUserBubble
        }

        // Same defensive decode as `HistoryItem` (see the note there): turns are
        // persisted inside a saved thread, so a turn saved before
        // `usedClipboard`/`streaming` existed must NOT throw `keyNotFound` and take
        // its whole thread down with it. `decodeIfPresent` + defaults is what keeps old saved conversations
        // loadable. `role`/`text` are required — every saved turn has them.
        // `toolActivity` is deliberately absent: it's runtime-only UI state.
        enum CodingKeys: String, CodingKey { case id, role, text, streaming, hidesUserBubble, usedClipboard, sources, isError, regenModel, answerModel, imageFiles, isAgent, agentLog, reasoning, loopRound, loopID, reaction, userReactions, modelReactions, replyQuote, reactionSources, fromTelegram, fromSignal, sharedLinks, isLocal, localizedParts, captures, sentAt, interrupted, example, licenseCard, settingsCard, media, toolTrail, folders, proactive, savedOnly, threadLink, threadReport }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id           = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            role         = try c.decode(String.self, forKey: .role)
            text         = try c.decode(String.self, forKey: .text)
            streaming    = try c.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
            hidesUserBubble = try c.decodeIfPresent(Bool.self, forKey: .hidesUserBubble) ?? false
            usedClipboard = try c.decodeIfPresent(Bool.self, forKey: .usedClipboard) ?? false
            sources      = try c.decodeIfPresent([WebSource].self, forKey: .sources) ?? []
            isError      = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            regenModel   = try c.decodeIfPresent(String.self, forKey: .regenModel)
            answerModel  = try c.decodeIfPresent(String.self, forKey: .answerModel)
            imageFiles   = try c.decodeIfPresent([String].self, forKey: .imageFiles) ?? []
            isAgent      = try c.decodeIfPresent(Bool.self, forKey: .isAgent) ?? false
            agentLog     = try c.decodeIfPresent([AgentLogEntry].self, forKey: .agentLog)
            reasoning    = try c.decodeIfPresent(String.self, forKey: .reasoning)
            loopRound    = try c.decodeIfPresent(Int.self, forKey: .loopRound)
            loopID       = try? c.decodeIfPresent(UUID.self, forKey: .loopID)
            reaction     = try c.decodeIfPresent(String.self, forKey: .reaction)
            userReactions = (try? c.decodeIfPresent([UserReaction].self, forKey: .userReactions)) ?? []
            modelReactions = (try? c.decodeIfPresent([UserReaction].self, forKey: .modelReactions)) ?? []
            replyQuote   = try? c.decodeIfPresent(String.self, forKey: .replyQuote)
            reactionSources = (try? c.decodeIfPresent([String].self, forKey: .reactionSources)) ?? []
            fromTelegram = try c.decodeIfPresent(Bool.self, forKey: .fromTelegram) ?? false
            fromSignal   = try c.decodeIfPresent(Bool.self, forKey: .fromSignal) ?? false
            sharedLinks  = try c.decodeIfPresent([String].self, forKey: .sharedLinks) ?? []
            isLocal      = try c.decodeIfPresent(Bool.self, forKey: .isLocal) ?? false
            localizedParts = try? c.decodeIfPresent([LocalizedPart].self, forKey: .localizedParts)
            // `try?`: a local build briefly stored bare kinds here; an unreadable
            // value drops the line rather than the whole history list.
            captures     = (try? c.decodeIfPresent([Capture].self, forKey: .captures)) ?? []
            sentAt       = try c.decodeIfPresent(Date.self, forKey: .sentAt)
            interrupted  = try c.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
            example      = try? c.decodeIfPresent(WelcomeExample.self, forKey: .example)
            licenseCard  = (try? c.decodeIfPresent(Bool.self, forKey: .licenseCard)) ?? false
            settingsCard = try? c.decodeIfPresent(WelcomeSettingsCard.self, forKey: .settingsCard)
            media        = try? c.decodeIfPresent(WelcomeMedia.self, forKey: .media)
            toolTrail    = try c.decodeIfPresent([String].self, forKey: .toolTrail) ?? []
            folders      = (try? c.decodeIfPresent([String].self, forKey: .folders)) ?? []
            proactive    = try c.decodeIfPresent(Bool.self, forKey: .proactive) ?? false
            savedOnly    = try c.decodeIfPresent(Bool.self, forKey: .savedOnly) ?? false
            threadLink   = try? c.decodeIfPresent(UUID.self, forKey: .threadLink)
            threadReport = (try? c.decodeIfPresent(Bool.self, forKey: .threadReport)) ?? false
        }
    }

    struct HistoryItem: Identifiable, Codable, Equatable {
        var id = UUID()
        var q: String
        var a: String
        var t: Date
        /// The full conversation, kept in memory only while freshly mutated;
        /// persisted to `HistoryTurns/<id>.json` and offloaded (`turns = nil`,
        /// `storedTurnsOnDisk = true`) so old transcripts stay out of RAM.
        var turns: [Turn]? = nil
        /// True when the full `turns` live on disk in `HistoryTurnStore`.
        var storedTurnsOnDisk: Bool = false
        /// Cached lightweight metadata extracted before offloading `turns`, so
        /// list rendering and image pruning never need to read transcripts from disk.
        var storedIsLoop: Bool? = nil
        var storedLoopBorn: Bool? = nil
        var storedImageFiles: [String]? = nil
        /// A short title summarizing the actual conversation content. Generated
        /// asynchronously after the first answer so the recent list can show the
        /// topic (e.g. "小米高管") instead of a generic first prompt (e.g.
        /// "总结一下"). `nil` for legacy items and for unconfigured/offline sessions.
        var title: String? = nil
        /// What the recent list should display: the generated title when available,
        /// otherwise the first user message for backward compatibility.
        var displayTitle: String { title ?? q }
        /// A thread with loop rounds. Its row carries the Loop tag.
        var isLoop: Bool {
            if let turns { return turns.contains { $0.loopRound != nil } }
            return storedIsLoop ?? false
        }
        /// A thread the loop itself started. Its row shows the loop's prompt,
        /// not a generated title. A loop running in an existing conversation
        /// keeps that conversation's title.
        var loopBorn: Bool {
            if let turns { return turns.first?.loopRound != nil }
            return storedLoopBorn ?? false
        }

        /// Every image attached anywhere in this conversation, in turn order — a
        /// screenshot an Ask rode in on, the shots pasted into an agent task. The
        /// Recent / archive rows preview the first one; the transcript shows them
        /// all on the turn they belong to.
        var imageFiles: [String] {
            if let turns { return turns.flatMap(\.imageFiles) }
            return storedImageFiles ?? []
        }

        /// Where this captured line actually went. `.ask` is an AI Q&A and `.agent`
        /// a finished Codex/Claude run — both are threads that reopen; `.note`/
        /// `.reminder` are captures filed into Apple Notes/Reminders — they keep a
        /// trace in Recent but have no answer to reopen, so tapping one jumps to
        /// that note/reminder in its app instead.
        /// Defaults to `.ask`; decoded with `decodeIfPresent` (see `init(from:)`)
        /// so items saved before this field decode as `.ask`, not a hard failure.
        /// (Agent runs filed before `.agent` existed stay `.ask` — they read as
        /// ordinary threads, which is exactly what they were.)
        enum Source: String, Codable {
            case ask, note, reminder, agent

            /// Rows whose body reopens a conversation, as opposed to a capture
            /// whose body is inert and whose trailing button jumps to another app.
            /// Every "is this an Ask row?" branch means this.
            var isThread: Bool { self == .ask || self == .agent }
        }
        var source: Source = .ask

        /// The interaction that created this row, when it needs its own scoped
        /// history surface. Ordinary panel asks and prompt shortcuts leave this
        /// nil; a conversation started from the Force Touch popup is stamped here
        /// so that popup's History button never mixes in unrelated Ask rows.
        enum Origin: String, Codable {
            case forceTouch
            /// A message to the Notchi bot in Telegram (`TelegramBridge`).
            case telegram
            /// A message to Notchi via Signal (`SignalBridge`).
            case signal
        }
        var origin: Origin? = nil

        /// Deep link back to the exact note/reminder this capture created, so
        /// tapping the row jumps straight to it in Apple Notes/Reminders instead
        /// of re-filling the input. The note's `x-coredata://` id (opened via
        /// AppleScript `show`) for notes, an `x-apple-reminderkit://` URL for
        /// reminders. `nil` for `.ask` items, and for captures saved before this
        /// field existed — those fall back to opening the destination app's main
        /// window (see `openCapture`). The service layer captures the identifier at
        /// creation time; if that capture fails the link stays nil and the row
        /// still opens the app, never dead-ends.
        var link: String? = nil

        /// How an `.agent` run ended — "success" / "failure" / "cancelled".
        /// Lets the detail surfaces show a failed run as failed instead of
        /// reading like an ordinary answer. `nil` for non-agent rows and for
        /// runs filed before this field existed.
        var agentOutcome: String? = nil

        /// True once the user has actually looked at this `.agent` row's record.
        /// The settled outcome bead in Recent is NEWS, not a permanent label — it
        /// says "this run finished while you weren't looking". Reading the row is
        /// what consumes that news, so a successful run's blue bead clears the
        /// moment its transcript is on screen and never comes back. A failed or
        /// cancelled run keeps its bead either way: that one is state, not news.
        /// `false` for rows filed before this field existed — their bead clears on
        /// the next read like any other.
        var agentSeen: Bool = false

        /// The CLI session an `.agent` run left behind, and where it was working.
        /// Present on every settled row whose run reported a session id — it's
        /// what lets the reopened thread's follow-up resume the run in place
        /// (`continueAgentThread`), and what the interrupted row's resume button
        /// re-issues the cut round into.
        struct AgentResume: Codable, Equatable {
            /// `AgentEngine.rawValue` — the engine that owns the session.
            let engine: String
            let folderPath: String
            /// The CLI's own conversation handle (claude `session_id` / codex
            /// `thread_id`) — what `--resume` / `exec resume` takes.
            let session: String
        }
        var agentResume: AgentResume? = nil

        /// True only on a row whose run the app died during — the one row that
        /// grows the explicit resume button (`openAgentResume`). A resumed run
        /// re-files this same row on settle with this back to false, so the
        /// affordance disappears the moment the work is no longer interrupted.
        var agentInterrupted: Bool = false

        /// Transient: true while the first answer for this thread is still
        /// streaming. Set when the question is submitted so the row appears in
        /// Recent immediately (showing the question, with a three-dot placeholder
        /// where the timestamp goes), cleared once the answer lands (`persistThread`)
        /// or the round fails with nothing to keep (`settlePending`). Never encoded
        /// (absent from `CodingKeys`) — a reloaded item is always settled, so a row
        /// can't come back from disk stuck mid-answer.
        var pending: Bool = false

        /// True on a row whose last round produced no answer — the model returned
        /// nothing, or the stream died before the first token. The row is kept
        /// anyway (the question is the user's, and deleting it is how a whole
        /// conversation used to disappear from Recent); this is what lets it read
        /// as failed instead of passing for an ordinary answer. `a` carries the
        /// reason. Persisted, so the marker survives a relaunch.
        var failed: Bool = false

        /// A failed row whose cause was an empty Notchi balance. The Recent row
        /// names that cause instead of the generic failed badge. Persisted.
        var outOfCredit: Bool = false

        /// A failed row refused because this account holds no Notchi license
        /// (`NotchiLicense`). Its own badge, like `outOfCredit`. Persisted.
        var licenseRequired: Bool = false

        /// Unified threads (Settings → Chat): this row is the main thread — the
        /// chat that questions from the panel's own prompt continue while the
        /// lab is on. The newest such row is the one continued, and the idle
        /// prompt shows the end of its answer. Rows saved before the lab, or
        /// started any other way, are `false`.
        var mainThread: Bool = false

        /// A sub-thread: a conversation started after unified threads replaced
        /// Recent, outside the main thread (a thread the model filed a round
        /// into, a prompt shortcut, a detached window, a loop). Listed on the
        /// Sub-thread page. Rows from before are left out and stay in the
        /// archive. Persisted.
        var subThread: Bool = false

        /// The turns to restore on reopen: the saved thread when present (in
        /// memory or lazy-loaded from `HistoryTurnStore`), else a two-turn
        /// thread rebuilt from the legacy `q`/`a` fields. A note/reminder
        /// capture has no conversation at all — never synthesize a ghost assistant
        /// bubble for it.
        var conversation: [Turn] {
            guard source.isThread else { return [] }
            if let turns { return turns }
            if storedTurnsOnDisk, let loaded = HistoryTurnStore.load(id: id, pinned: mainThread) {
                return loaded
            }
            return [
                Turn(role: "user", text: q),
                Turn(role: "assistant", text: a),
            ]
        }

        /// Extracts lightweight list metadata from `turns` and truncates the
        /// duplicate full-answer copy in `a` once turns are backed on disk.
        mutating func syncMetadataFromTurns() {
            guard let turns else { return }
            storedIsLoop = turns.contains { $0.loopRound != nil }
            storedLoopBorn = turns.first?.loopRound != nil
            let imgs = turns.flatMap(\.imageFiles)
            storedImageFiles = imgs.isEmpty ? nil : imgs
        }

        mutating func stripTurnsAfterDiskSave() {
            syncMetadataFromTurns()
            storedTurnsOnDisk = true
            turns = nil
            if a.count > 240 {
                a = String(a.prefix(240))
            }
        }

        init(id: UUID = UUID(), q: String, a: String, t: Date,
             turns: [Turn]? = nil, title: String? = nil,
             source: Source = .ask, link: String? = nil,
             agentResume: AgentResume? = nil, origin: Origin? = nil) {
            self.id = id; self.q = q; self.a = a; self.t = t
            self.turns = turns; self.title = title
            self.source = source; self.link = link
            self.agentResume = agentResume
            self.origin = origin
        }

        // Custom decoder — the load-bearing reason this exists: an item that fails
        // to decode is dropped from Recent (`decodeHistory` skips it via
        // `LossyArray`). Swift's *synthesized* `Decodable` calls
        // `decode` (not `decodeIfPresent`) for non-optional stored properties even
        // when they carry a Swift default — the `= .ask` / `= nil` defaults apply
        // only to the memberwise init, NOT to decoding. So an item saved before
        // `source`/`link`/`turns`/`title` existed would throw `keyNotFound` and
        // vanish. Decoding the newer fields with `decodeIfPresent` (and
        // falling back to their defaults) is what actually makes old items decode
        // cleanly with no migration. `id`/`q`/`a`/`t` are required — every saved
        // item has always had them.
        enum CodingKeys: String, CodingKey {
            case id, q, a, t, turns, storedTurnsOnDisk, storedIsLoop, storedLoopBorn, storedImageFiles,
                 title, source, origin, link, agentOutcome, agentResume,
                 agentInterrupted, agentSeen, failed, outOfCredit, licenseRequired, mainThread, subThread
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id     = try c.decode(UUID.self,   forKey: .id)
            q      = try c.decode(String.self, forKey: .q)
            a      = try c.decode(String.self, forKey: .a)
            t      = try c.decode(Date.self,   forKey: .t)
            turns  = try c.decodeIfPresent([Turn].self,  forKey: .turns)
            storedTurnsOnDisk = try c.decodeIfPresent(Bool.self, forKey: .storedTurnsOnDisk) ?? false
            storedIsLoop      = try c.decodeIfPresent(Bool.self, forKey: .storedIsLoop)
            storedLoopBorn    = try c.decodeIfPresent(Bool.self, forKey: .storedLoopBorn)
            storedImageFiles  = try c.decodeIfPresent([String].self, forKey: .storedImageFiles)
            title  = try c.decodeIfPresent(String.self,  forKey: .title)
            source = try c.decodeIfPresent(Source.self,  forKey: .source) ?? .ask
            origin = try c.decodeIfPresent(Origin.self, forKey: .origin)
            link   = try c.decodeIfPresent(String.self,  forKey: .link)
            agentOutcome = try c.decodeIfPresent(String.self, forKey: .agentOutcome)
            agentResume = try c.decodeIfPresent(AgentResume.self, forKey: .agentResume)
            // Legacy rows (saved before this key) only carried `agentResume` when
            // the run WAS interrupted — so a missing key + a resume handle means
            // interrupted, not false, or old interrupted rows would lose their
            // resume button.
            agentInterrupted = try c.decodeIfPresent(Bool.self, forKey: .agentInterrupted)
                ?? (agentResume != nil)
            agentSeen = try c.decodeIfPresent(Bool.self, forKey: .agentSeen) ?? false
            // Rows saved before failed rows were kept at all are, by definition,
            // rows that succeeded.
            failed = try c.decodeIfPresent(Bool.self, forKey: .failed) ?? false
            outOfCredit = try c.decodeIfPresent(Bool.self, forKey: .outOfCredit) ?? false
            licenseRequired = try c.decodeIfPresent(Bool.self, forKey: .licenseRequired) ?? false
            mainThread = try c.decodeIfPresent(Bool.self, forKey: .mainThread) ?? false
            subThread = try c.decodeIfPresent(Bool.self, forKey: .subThread) ?? false
        }

        /// Content search for the `search_history` tool — every place the user's own
        /// words could be, not just the row's title. The Recent list's filter
        /// matches `displayTitle` alone (that's the right behavior for skimming a
        /// list of rows), but a model asked "did I ever note anything about the
        /// landlord" has to find the word wherever it was written: in the generated
        /// title, in the captured line, in the answer, or in any turn of a longer
        /// thread.
        func matchesArchiveSearch(_ needle: String) -> Bool {
            if let title, title.localizedCaseInsensitiveContains(needle) { return true }
            if q.localizedCaseInsensitiveContains(needle) { return true }
            if a.localizedCaseInsensitiveContains(needle) { return true }
            if let turns {
                return turns.contains { $0.text.localizedCaseInsensitiveContains(needle) }
            }
            if storedTurnsOnDisk, let diskTurns = HistoryTurnStore.loadUncached(id: id) {
                return diskTurns.contains { $0.text.localizedCaseInsensitiveContains(needle) }
            }
            return false
        }

        /// Squeeze a stored field onto ONE line: the digest is line-per-row, so a
        /// multi-line note ("会议结论\n下周二出稿") would otherwise split into what
        /// reads as two separate entries.
        private static func flattened(_ s: String) -> String {
            s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// Flatten to the one line the model reads (see `HistoryDigestRow`).
        ///
        /// The headline is free summarization the app already paid for: an Ask row's
        /// `title` was generated from the whole exchange, and a capture's `q` IS the
        /// user's line — so a day of activity reads as a day of activity without any
        /// transcript crossing the wire. `body` carries the literal question behind
        /// an Ask only when the title is a summary that doesn't already say it.
        var digestRow: HistoryDigestRow {
            var kind = source.rawValue
            // A failed run must not read like an ordinary finished task.
            if source == .agent, let outcome = agentOutcome, !outcome.isEmpty {
                kind += "·\(outcome)"
            }
            let headline = String(Self.flattened(displayTitle)
                .prefix(HistoryDigestRow.headlineCap))
            var body: String? = nil
            if source.isThread {
                let asked = Self.flattened(q)
                // Only when it adds something: an untitled row's headline already IS
                // the question, and repeating it would just spend budget.
                if !asked.isEmpty, asked != headline {
                    body = String(asked.prefix(HistoryDigestRow.bodyCap))
                }
            }
            return HistoryDigestRow(date: t, kind: kind, headline: headline, body: body)
        }
    }

    // Open / closed drives the grow-out-of-the-notch animation.
    @Published var open = false {
        didSet {
            if open != oldValue {
                ClickOpenProbe.shared.note("open=\(open)")
                noteLicenseThanks(open: open)
                syncClipboardSenseTimer()
            }
            if open {
                // A bucket that came back armed from the last launch still has to be
                // re-seeded (folder, live engine) — see `rearmPersistedAgentBucket`.
                // Done on open, not at init: the probes it needs shell out, and by
                // the first open the launch `warmUp()` has warmed their caches.
                rearmPersistedAgentBucket()
            }
        }
    }
    /// The brief beat between a close request and the shell actually retracting.
    /// `beginClose()` raises this first: the content pulls in a few percent toward
    /// the notch while the shell holds its expanded size, then `fullClose()` drops
    /// `open` and the content shrinks into the notch with the retracting shell.
    /// `open` stays true through this beat, so window key-handoff and the expanded
    /// geometry hold until the real close lands.
    @Published var closing = false
    /// Which screen's island is unfurled. With one panel per display sharing this
    /// model, `open` alone would unfurl every screen at once — views gate on
    /// `isOpen(on:)` so only the hovered screen expands while the others keep
    /// their resting notch. `nil` while closed (and in single-screen debug paths,
    /// where it means "any screen").
    @Published var activeDisplay: CGDirectDisplayID? = nil
    /// The screen an open without a named display lands on. AppDelegate sets it
    /// to the screen under the pointer. Without it, a resting-notch path that
    /// opens with `activeDisplay` still nil (the clipboard Ask, a reattach, a
    /// What's New link) unfurled every screen's island at once, each with its
    /// own copy of any menu opened afterwards.
    var summonDisplay: () -> CGDirectDisplayID? = { nil }
    @Published var mode: Mode = .idle {
        // Leaving the thread (swipe up, back, a close) folds the Routines card,
        // so the next thread opens without it.
        didSet {
            if mode == .idle, showRoutines {
                showRoutines = false
                activeSubThreadID = nil
            }
            if mode == .idle, oldValue != .idle, !stayQueue.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.drainStayQueue() }
            }
        }
    }

    /// The user pinned the current answer's card (the pin button in `resultHeader`).
    /// While set, `collapseOnLeave` bails: the pointer leaving no longer folds the
    /// panel, so the answer stays parked open for reading. Scoped to the answer on
    /// screen — cleared whenever the page changes underneath it (`newChat`, a fresh
    /// `submit`, a `fullClose`), so a pin never leaks onto the next conversation.
    @Published var isAnswerPinned = false
    /// The pin on screen was set by `judgeCardPin`, not by the user, so the
    /// next verdict may take it off again. A pin the user set stays.
    @Published private(set) var pinIsAuto = false
    /// The answer whose pin verdict is on its way. A leave meanwhile waits for
    /// it (`collapseOnLeave`), so the card does not fold just before Jev says
    /// to keep it.
    private var cardPinPendingID: UUID?
    /// Threads where the user took Jev's pin off. Jev does not pin them again
    /// for as long as the app runs.
    private var autoPinDeclinedThreads: Set<UUID> = []
    /// The automatic pin's pending lapse (`scheduleAutoPinLapse`).
    private var autoPinLapseID: UUID?

    /// Whether the pointer is currently over the open island. Maintained by the
    /// island's own `.onHover` (and seeded from the real pointer position on the
    /// closed→open edge, for a keyboard summon that lands under a resting cursor).
    /// The result header's trailing chips read it so they can rest INVISIBLE and
    /// fade in only under the cursor — at a glance the answer is all there is.
    @Published var pointerInside = false
    /// Displays whose menu bar is set to hide (`visibleFrame` reaches the top
    /// edge). There the resting capsule hides too and shows on hover.
    @Published var menuBarHiddenDisplays: Set<CGDirectDisplayID> = []

    /// Mirrors `HoverSensitivity.current` so the island's SwiftUI tree re-renders
    /// when the level changes. The persisted value stays the source of truth (the
    /// hover gate reads it live); this is the observable shadow, and every writer
    /// goes through `applyHoverSensitivity`.
    @Published private(set) var hoverSensitivity: HoverSensitivity = .current

    /// The `.click` level's hover acknowledgement: WHICH screen's resting notch is
    /// flexed a few points out under the pointer, saying "yes, I'm here — click
    /// me". It is a *gesture*, not an open — the panel stays folded until the
    /// click lands. Per display, because every screen hosts its own island off
    /// this one model and only the one under the pointer should stir. Raised by
    /// `hoverEntered`, dropped by the peek watch (and by any open, so the flex
    /// never survives into the unfurl).
    @Published private(set) var hoverPeek: CGDirectDisplayID? = nil

    /// Whether `display`'s resting notch is wearing the click level's flex.
    func isPeeking(on display: CGDirectDisplayID?) -> Bool {
        guard let display, let peek = hoverPeek else { return false }
        return peek == display
    }

    /// This thread was opened by a user-defined prompt shortcut (`runPromptShortcut`)
    /// rather than by typing into the panel. Such a run is a one-shot — the user
    /// hit a hotkey on a selection and wants to read the answer — so the result
    /// view collapses its follow-up input into a small floating button that costs
    /// no height, and only expands into the full field when tapped. Cleared
    /// wherever the page changes underneath it (`newChat`, `fullClose`, a fresh
    /// typed `submit`), so it never leaks onto the next conversation.
    @Published var fromPromptShortcut = false
    /// The surface the next `submit()` reports to nono, set by the detached
    /// entry points just before they call it (`NoNoRequestContext`). `submit()`
    /// consumes it on entry.
    private var nextSubmitSurface: String?



    /// The model picker popover (anchored to the model chip in settings) is open.
    /// While set, `collapseOnLeave` bails exactly as it does for a pinned answer: the
    /// popover is a separate window outside the island's tracking area, so moving the
    /// pointer into it reads as "left the island" and would otherwise fold the panel
    /// out from under the open picker. Set true while the popover shows, false on close.
    @Published var isModelPickerOpen = false {
        didSet { if oldValue && !isModelPickerOpen { resumeLeaveIfOutside() } }
    }

    /// The cross-provider model-config card, summoned straight from the panel instead of
    /// from inside Settings. Opened by the settings chip, and by ⌘⇧I only as the fallback
    /// for a machine with no agent CLI installed (there, the agent picker has nothing to
    /// show). `NotchBody` hangs the popover off the panel body.
    @Published var showModelPicker = false

    /// What ⌘⇧I summons: the agent's model + reasoning-effort quick picker — the two dials
    /// turned between runs — regardless of mode or whether the Agent bucket is armed.
    /// `NotchBody` hangs the popover off the panel body; `ContentView` owns the chord.
    @Published var showAgentPicker = false

    /// The Ask model chip's quick menu — the agent quick picker's card on the chat
    /// side, switching BYOK recents (`AskModelMRU`, ten) and Notchi's lineup from
    /// a bottom-row menu. `NotchBody` hangs the popover off the panel body like
    /// the other two pickers.
    @Published var showAskModelPicker = false

    /// The agent compose's folder chip menu — the recently worked-in projects
    /// (`AgentFolderMRU`), with the file panel as its tail row. Hung off the chip
    /// itself, exactly like the two model menus.
    @Published var showAgentFolderPicker = false
    /// The `/loop` interval chip's card.
    @Published var showLoopIntervalPicker = false
    /// `/loop` armed on the idle prompt: the minutes between rounds. Scoped to
    /// its line like a `/`-pinned prompt shortcut — it lifts when the field
    /// empties (submit, delete-all, close).
    @Published var loopIntervalMinutes: Int? = nil
    /// The loop round the next `submit()` is, stamped onto its question and
    /// answer turns. Consumed by that submit.
    private var nextSubmitLoopRound: Int? = nil
    /// The loop `nextSubmitLoopRound` belongs to.
    private var nextSubmitLoopID: UUID? = nil
    /// The next `submit()` is a background task's round (`start_task`):
    /// it gets the task's wire note and no task tools. Consumed by that submit.
    private var nextSubmitTaskRound = false
    /// Title for a brand-new background task round, recorded in `AskRoundJournal`
    /// so an interrupted first round keeps its name across a relaunch.
    private var nextSubmitTaskTitle: String? = nil
    /// Keeps the caller's `threadHistoryID` even when `turns.isEmpty`, so a
    /// resumed first-round task stays linked to the `TaskLinkLine` in main chat.
    private var nextSubmitKeepThreadID = false
    /// Tool steps the next submit's round replays after its question: a task
    /// resumed after a quit (`ThreadTrajectory.resumeReplay`). Consumed by that submit.
    private var nextSubmitReplay: [AgentMessage] = []

    /// A settled result's metadata card: the Chat footer's ⓘ model menu or the
    /// Agent follow-up row's command menu. Both live in a separate child window,
    /// so leaving the island to reach one must not fold the result page out from
    /// under the pointer.
    @Published var isResultMetadataMenuOpen = false {
        didSet { if oldValue && !isResultMetadataMenuOpen { resumeLeaveIfOutside() } }
    }
    /// The prompt's + menu (files / folder). A child-window card like the
    /// metadata menu, so reaching it must not fold the island.
    @Published var isAttachMenuOpen = false {
        didSet { if oldValue && !isAttachMenuOpen { resumeLeaveIfOutside() } }
    }
    /// The top-right card's header ⋯ menu (the cloud machine's status).
    @Published var isCardMoreMenuOpen = false {
        didSet { if oldValue && !isCardMoreMenuOpen { resumeLeaveIfOutside() } }
    }
    /// The result header's more menu (detach lives here). Same child-window
    /// problem as the metadata card: the pointer leaves the island to use it.
    @Published var isResultMoreMenuOpen = false {
        didSet { if oldValue && !isResultMoreMenuOpen { resumeLeaveIfOutside() } }
    }
    /// Side-page drawer state, isolated from `NotchModel.objectWillChange` so
    /// opening or closing a sub-thread / routines drawer never invalidates
    /// `ContentView`, `NotchBody`, or the main thread's turn list.
    final class SidePageStore: ObservableObject {
        @Published var isOpen = false
        @Published var tab: SidePageTab = .copies
        /// Which sub-thread is currently open in the right-side drawer.
        /// Nil shows the sub-thread list; non-nil shows that sub-thread's conversation.
        @Published var activeSubThreadID: UUID? = nil
    }

    let sidePage = SidePageStore()

    /// The Threads page beside the result page (`sidePageTab`).
    var showRoutines: Bool {
        get { sidePage.isOpen }
        set { sidePage.isOpen = newValue }
    }
    var sidePageTab: SidePageTab {
        get { sidePage.tab }
        set { sidePage.tab = newValue }
    }
    var activeSubThreadID: UUID? {
        get { sidePage.activeSubThreadID }
        set { sidePage.activeSubThreadID = newValue }
    }
    enum SidePageTab { case copies, codeThreads, websites }

    /// Whether the message tones play: sending, each reply bubble landing, and
    /// a reaction. One switch for the whole app — the notch and every detached
    /// window read the same flag (`MessageTone.isEnabled`). Off unless the user
    /// has turned it on.
    @Published var messageSoundsEnabled: Bool = MessageTone.isEnabled {
        didSet { MessageTone.isEnabled = messageSoundsEnabled }
    }

    /// Whether a finished answer gets a predicted next question in the reply
    /// field (`predictNextQuestion`). On for new installs; existing ones are
    /// offered it by the feature nudge.
    @Published var suggestFollowUpEnabled: Bool =
        OnboardingService.firstRunDefault("suggestFollowUpEnabled", fresh: true, existing: false) {
        didSet {
            UserDefaults.standard.set(suggestFollowUpEnabled, forKey: "suggestFollowUpEnabled")
            if !suggestFollowUpEnabled { nextQuestions = [:]; quickReplies = [:] }
        }
    }

    /// A card hung off the island in its own window is open. The pointer on that
    /// card reads as outside the island, so leave-folding and hover-only chrome
    /// treat these as the pointer still being inside.
    var isFloatingCardOpen: Bool {
        isModelPickerOpen || isFolderPickerOpen || isScreenCaptureOpen || isResultMetadataMenuOpen || isAttachMenuOpen
            || isCardMoreMenuOpen
            || isResultMoreMenuOpen || slashMenuOpen || isCardPositionMenuOpen
    }

    /// The agent task whose detail page is open — the full-page work trail a
    /// status row's tap opens while its run is live (a settled row opens its
    /// Recent record instead, which shows the same trail). `nil` = no detail
    /// page; also cleared by `newChat` so Back/⌘N leaves it like any thread.
    @Published var agentDetailTaskID: UUID? = nil

    /// A model picked from the ⌘⇧I picker whose provider has no key yet. The picker
    /// can't take a key itself, so it hands the pick to Settings: the panel opens on the
    /// key section for that provider, and the model is selected the moment a key lands
    /// (the same "configure only when the pick needs it" flow the settings picker runs).
    /// `InlineSettingsView` consumes and clears it on appear.
    @Published var pendingModelSetup: PendingModelSetup?

    struct PendingModelSetup: Equatable {
        let provider: Provider
        let id: String
    }

    /// Settings should open on this provider's Model pane. Set by the detail
    /// card's first-party pill; `InlineSettingsView` consumes it on appear.
    @Published var pendingSettingsProvider: Provider?
    /// Set with `pendingSettingsProvider` by the pickers' add-credit doors:
    /// the Notchi card opens with the amount stepper already out.
    @Published var pendingAddCredit = false
    /// Settings should scroll to and highlight this `searchTarget` key on open.
    @Published var pendingSettingsSearchKey: String?

    /// Agent compose state (XII: agent-to-Codex): ON while the idle input
    /// is composing an agent task — Enter starts a `AgentTaskManager` run
    /// instead of asking the chat model. Entered by the bucket pill's Agent half
    /// (or Shift-Tab), or by dropping a project folder on the island; left by
    /// Shift-Tab / Tab or the pill's Ask half — NOT by submitting.
    /// A bucket you *live in*, not one you pass through: persisted, so a submit,
    /// a close, and a relaunch all land you back where you were, armed on the
    /// same project and engine.
    @Published var agentComposeActive =
        UserDefaults.standard.bool(forKey: "agentBucketArmed") {
        didSet {
            UserDefaults.standard.set(agentComposeActive, forKey: "agentBucketArmed")
            guard agentComposeActive != oldValue else { return }
            // Chat and Agent own separate Recent views: switching buckets changes
            // which rows exist without touching Chat's source filter itself.
            // Invalidate the derived slice and release any index into the old one.
            agentFilteredHistoryCache = nil
            highlightedHistoryIndex = nil
            historyRecallIndex = nil
        }
    }

    /// The folder the composed task will run in — seeded from the remembered
    /// last project on entry, replaced via the folder chip or a drop. nil until
    /// the user has ever picked one; Enter then opens the picker, which doubles
    /// as the first run's confirmation gate.
    @Published var agentComposeFolder: URL? = nil

    /// Every enabled skill Codex reports for the current agent folder. Loaded via
    /// app-server rather than a filesystem scan so plugins, disabled entries, and
    /// repo-scoped skills follow Codex's own rules exactly.
    @Published private(set) var agentSkills: [CodexCLIService.Skill] = []
    private var agentSkillsTask: Task<Void, Never>?

    /// Which agent CLI the armed task will run on (Codex / Claude Code). Seeded
    /// from the remembered choice (raw read — no process probe at init) and
    /// persisted on change, so the armed mode survives relaunches whole. Driven
    /// by the compose row's model chip — picking a model picks its engine.
    @Published var agentArmedEngine: AgentEngine =
        AgentEngine.storedPreference ?? .codex {
        didSet { AgentEngine.rememberPreference(agentArmedEngine) }
    }

    /// The armed run's explicit model pick — a flag value from the armed
    /// engine's `modelChoices`, nil = that engine's own CLI-config default.
    /// Persisted alongside the engine so the whole compose survives relaunches.
    @Published var agentModelID: String? =
        UserDefaults.standard.string(forKey: "agentModel") {
        didSet { UserDefaults.standard.set(agentModelID, forKey: "agentModel") }
    }

    /// The armed run's reasoning effort (compose row's third chip); nil leaves
    /// both CLIs on their own defaults.
    @Published var agentEffort: AgentEffort? =
        UserDefaults.standard.string(forKey: "agentEffort").flatMap(AgentEffort.init) {
        didSet { UserDefaults.standard.set(agentEffort?.rawValue, forKey: "agentEffort") }
    }

    /// The images ⌘V-pasted into the agent compose — screenshots of the bug,
    /// a design mock, a before/after pair. Each ⌘V appends, so a task can carry
    /// several. They ride the run to the agent alongside the task text (codex
    /// attaches them with one `exec -i` each; claude gets them as vision blocks
    /// via `--input-format stream-json`). Switching Chat ↔ Agent carries them
    /// across when the destination also accepts images; submit still clears
    /// only the round that was sent.
    @Published var agentComposeImages: [NSImage] = []

    /// Images explicitly ⌘V-pasted into an ordinary Ask. Kept separate from the
    /// system clipboard: copying an image never changes the UI or silently sends
    /// pixels. Each paste appends, and submit clears exactly this round's set.
    /// A bucket switch into Agent moves them onto `agentComposeImages` (and
    /// back) so the same paste isn't dropped just because the destination changed.
    @Published var askComposeImages: [NSImage] = []
    /// Files dropped on the island for the next ask, as text (`handleFileDrop`).
    /// Sent inside an `<attached_file>` envelope; the question bubble shows
    /// their names (`fileEnvelope`).
    @Published private(set) var droppedFiles: [DroppedFile] = []

    struct DroppedFile: Equatable {
        let name: String
        let text: String
        /// A folder attached from the + menu: `text` is its path and a listing,
        /// and the chat model reads inside it with its file tools.
        var isFolder: Bool = false
    }

    /// How many images one agent round may carry. Both CLIs take far more —
    /// codex's `-i` is variadic (OpenAI accepts 500 images / 50MB per request)
    /// and claude's stream-json takes 100 image blocks — but Anthropic imposes a
    /// stricter per-image dimension cap on requests holding MORE than 20 images,
    /// so 20 is the line where neither engine needs special handling. (Screenshots
    /// encode at a 1568px long side anyway, well inside even that stricter cap.)
    static let composeImageLimit = 20
    static let agentImageLimit = composeImageLimit

    /// The last project chosen for an agent Codex task. Kept separately so the
    /// folder picker can reopen there even after the user explicitly exits agent
    /// mode.
    private static let agentFolderKey = "agentLastFolder"

    private static func savedAgentFolder(forKey key: String) -> URL? {
        guard let path = UserDefaults.standard.string(forKey: key) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            UserDefaults.standard.removeObject(forKey: key)
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func saveAgentFolder(_ folder: URL?, forKey key: String) {
        if let folder {
            UserDefaults.standard.set(folder.path, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private var lastAgentFolder: URL? {
        get {
            Self.savedAgentFolder(forKey: Self.agentFolderKey)
        }
        set {
            Self.saveAgentFolder(newValue, forKey: Self.agentFolderKey)
        }
    }

    /// The NSOpenPanel for picking a agent folder is up. Gates `collapseOnLeave`
    /// exactly like `isModelPickerOpen`: the open panel is a separate window, so
    /// the pointer moving into it must not fold the island behind it.
    @Published var isFolderPickerOpen = false {
        didSet { if oldValue && !isFolderPickerOpen { resumeLeaveIfOutside() } }
    }

    /// True while `/usr/sbin/screencapture -i` is active. Holds panel state
    /// across the temporary hide/restore so `orderOut` and pointer travel do
    /// not fold the panel or discard drafts.
    @Published var isScreenCaptureOpen = false {
        didSet { if oldValue && !isScreenCaptureOpen { resumeLeaveIfOutside() } }
    }

    /// A captured screenshot routed to the active in-panel follow-up composer
    /// (`agentDetailFollowUpImages` or `splitFollowUpImages`) when one is up.
    @Published var pendingFollowUpScreenshot: (id: UUID, image: NSImage)? = nil

    /// True while the split-view history detail composer is visible on screen,
    /// so panel/global screenshot shortcuts attach to its follow-up slot.
    var isSplitFollowUpActive = false

    /// True while the AI is in its pre-stream *thinking* phase — from the moment a
    /// question is submitted until the first answer token lands (or the round ends).
    /// Drives the 3 thinking dots shown beside the physical notch. Deliberately
    /// SEPARATE from `mode`/`open`: if the cursor leaves mid-think the panel folds
    /// back to the resting notch, but the round keeps running detached — the dots
    /// must stay lit beside the collapsed notch until that round produces text or
    /// finishes, so this can't be gated on the panel being open.
    @Published var thinking = false
    /// The answer turn whose pre-stream wait `thinking` is currently tracking. Lets
    /// the first-token / finish handlers clear `thinking` only for the round that
    /// actually owns it, so a superseded round can't switch the dots off under a
    /// newer one.
    private var thinkingAnswerID: UUID? = nil

    /// How many Ask rounds are currently in flight — on screen or detached. A
    /// fully closed panel with a non-zero count means an answer is still
    /// streaming in the background, and the resting notch flexes into its busy
    /// ears — verb left, elapsed clock right (see `NotchIsland`) — so the work
    /// stays visible in the meanwhile; the walk-away notification and the Recent
    /// row cover the *result*. Unlike `thinking` (pre-stream wait only), this
    /// spans the whole round: incremented when a round's task starts, decremented
    /// on every exit path (clean finish, mid-stream error, supersede-cancel), so
    /// the indicator can never stick on after the last round settles.
    @Published private(set) var roundsInFlight = 0
    /// In-flight rounds that are not scheduled `/loop` runs — drives the menu
    /// bar icon's thinking animation so recurring tasks stay quiet there.
    @Published private(set) var nonLoopRoundsInFlight = 0

    /// When the oldest still-running Ask round started — the resting notch's
    /// busy ear shows this elapsed clock (mirroring the agent card's), so
    /// "working" reads as *for how long*, not just an abstract wave.
    var busySince: Date? { inFlightRounds.first?.startedAt }

    /// The newest tool-activity line from ANY in-flight round, on screen or
    /// detached ("Searching the web…", "Reading github.com…"). Unlike
    /// `thinkingActivity` (on-screen rounds only), this one exists for the
    /// collapsed notch: the busy left ear shows whatever the AI is actually
    /// doing right now, falling back to a plain verb only between tools.
    /// Last-writer-wins across concurrent rounds; cleared when the last round
    /// settles (see the round task's defer).
    @Published private(set) var backgroundActivity: String? = nil
    /// The kind of work `backgroundActivity` names, for the resting notch's
    /// NotchiMark: the same mood the panel's wait line would play.
    @Published private(set) var backgroundOrb: OrbState = .composing

    /// True once an in-flight round has started streaming answer text — the
    /// collapsed busy ear's "Writing" phase. The tool-activity label is nil
    /// during the final compose/stream, and without this the ear would fall
    /// back to "Thinking" for the entire write. One publish per round (guarded
    /// in `appendChunk`), never per chunk; reset when a fresh round starts from
    /// idle and when the last round settles.
    @Published private(set) var backgroundWriting = false

    /// One still-streaming round's live mirror. A detached round streams into a
    /// task-local snapshot the screen can't see — this mirror is the model's
    /// copy of that snapshot, refreshed on every chunk/source, which is what
    /// lets a hover during the busy extension (or a tap on the round's pending
    /// Recent row) put the answer back on screen mid-write instead of landing
    /// on the idle prompt (see `attachInFlightRound`).
    private struct InFlightRound {
        let answerID: UUID
        let threadID: UUID
        var thread: [Turn]
        /// Stamped at append — feeds the resting notch's elapsed clock.
        let startedAt = Date()
    }

    /// Live mirrors of every round currently in flight, oldest first — appended
    /// when a round's task starts and removed on the same defer that settles
    /// `roundsInFlight`, so the two can never disagree.
    private var inFlightRounds: [InFlightRound] = []

    /// Where a main-thread round that started a loop is filed: the loop's
    /// new sub-thread, by answer id. Applied when the round settles.
    struct ThreadRoute {
        let target: UUID
        let title: String
        let isNew: Bool
    }
    var threadRoutes: [UUID: ThreadRoute] = [:]

    /// Rounds moved out of the main thread, by question id: the answer that
    /// went with it and the link line left in its place. Applied to every
    /// copy of the main thread saved later (a round still streaming holds a
    /// snapshot from before the move).
    var threadRelocations: [UUID: (answerID: UUID, link: Turn)] = [:]

    /// The newest report line per sub-thread, for main-thread copies saved
    /// after it was posted (`applyingSubThreadReports`).
    var subThreadReports: [UUID: Turn] = [:]

    /// A background task that is working: its sub-thread and the answer turn
    /// of the round now running there. Keyed by the sub-thread's id. Removed
    /// when the task's work ends (it reports) or it is stopped.
    struct TaskRun {
        let threadID: UUID
        var answerID: UUID
        let startedAt: Date
        /// Rounds started again after the connection dropped mid-round.
        var resumes = 0
    }
    /// Main-thread rounds that tell the user a task's result, keyed by their
    /// answer turn; the value is the task's sub-thread. The answer is tagged
    /// with the task when it is saved.
    private var taskReportRounds: [UUID: UUID] = [:]
    @Published var taskRuns: [UUID: TaskRun] = [:] {
        didSet { refreshTaskStatus() }
    }

    /// The newest sentence each running task wrote about its work, read from
    /// its live answer turn. The task's own thread is the one record of where
    /// the work stands; this, the main thread's link line, the task list the
    /// main conversation reads, and the Telegram status message all show it.
    @Published private(set) var taskNarrations: [UUID: String] = [:]
    private var taskStatusTimer: Timer?
    /// When each task's Telegram status message was last sent or edited.
    private var taskStatusSentAt: [UUID: Date] = [:]
    private var taskStatusSentText: [UUID: String] = [:]
    /// What the user did that shows interest in a running task (asking about
    /// it), for the task to read after its current step.
    var taskAttention: [UUID: [String]] = [:]
    /// The last thing each running task told the user with `tell_user`.
    var taskLastTold: [UUID: (at: Date, text: String)] = [:]
    /// `question_after_answer` questions per answer, until the round saves its answer.
    var pendingRoundQuestions: [UUID: [String]] = [:]


    /// Whether a background task is working on sub-thread `id`.
    func isTaskRunning(_ id: UUID) -> Bool { taskRuns[id] != nil }

    /// Whether a non-running task sub-thread ended incomplete (failed, stopped,
    /// or killed before writing an answer) rather than finishing cleanly.
    func isTaskIncomplete(_ id: UUID) -> Bool {
        guard !isTaskRunning(id),
              let item = history.first(where: { $0.id == id }) else { return false }
        if item.failed { return true }
        if item.turns?.last?.interrupted == true { return true }
        if !item.storedTurnsOnDisk,
           item.a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    /// Link lines to tasks a round started, by that round's answer id. Put
    /// under the answer when the round is saved (`persistThread`).
    var pendingTaskLinks: [UUID: [Turn]] = [:]

    /// A message sent to a thread while its round runs, waiting for the next
    /// tool round. `tag` is the sender's own id for it (a Telegram message id).
    /// `hasOwnBubble` is true when the UI already inserted a separate user bubble
    /// ahead of the active answer turn, so `pendingInput` does not duplicate its
    /// text onto the earlier question bubble.
    struct SteerNote {
        let text: String
        let tag: Int
        var hasOwnBubble: Bool = false
    }

    /// Open only for rounds whose sender reads the leftovers back
    /// (`closeSteering`); other rounds never take steered messages.
    private var steerInboxes: [UUID: [SteerNote]] = [:]

    func openSteering(threadID: UUID) {
        steerInboxes[threadID] = []
    }

    /// Queue `text` for the round running on `threadID`. False when that
    /// thread has no round in flight that takes messages.
    func steer(threadID: UUID, text: String, tag: Int, hasOwnBubble: Bool = false) -> Bool {
        guard steerInboxes[threadID] != nil,
              inFlightRounds.contains(where: { $0.threadID == threadID }) else { return false }
        steerInboxes[threadID]?.append(SteerNote(text: text, tag: tag, hasOwnBubble: hasOwnBubble))
        return true
    }

    /// Stop taking messages for `threadID`; returns the tags of those the round
    /// never read, for the sender to answer in a follow-up.
    func closeSteering(threadID: UUID) -> [Int] {
        steerInboxes.removeValue(forKey: threadID)?.map(\.tag) ?? []
    }

    /// Tags of messages queued for `threadID` that the round has not read yet.
    func unreadSteerTags(threadID: UUID) -> Set<Int> {
        Set(steerInboxes[threadID]?.map(\.tag) ?? [])
    }

    private func takeSteered(threadID: UUID) -> [String]? {
        takeSteeredNotes(threadID: threadID)?.map(\.text)
    }

    private func takeSteeredNotes(threadID: UUID) -> [SteerNote]? {
        guard let notes = steerInboxes[threadID], !notes.isEmpty else { return nil }
        steerInboxes[threadID] = []
        return notes
    }

    /// Dynamic placeholder for the follow-up composer: tells the user upfront
    /// whether sending while the current thread is still working will steer the
    /// active task or queue behind the current round.
    var followUpPlaceholderKey: String {
        guard isAnswering(threadID: threadHistoryID) else { return "result.followUp" }
        if isTaskRunning(threadHistoryID), steerInboxes[threadHistoryID] != nil {
            return "result.followUpSteer"
        }
        return "result.followUpQueue"
    }

    /// `text` with `added` lines after its typed line, ahead of any quote or
    /// file envelope, so the bubble still parses the envelope.
    static func appendingToLine(_ text: String, _ added: [String]) -> String {
        let more = added.joined(separator: "\n")
        if let quote = quoteEnvelope(in: text) ?? fileEnvelopeQuote(in: text),
           !quote.instruction.isEmpty,
           let line = text.range(of: quote.instruction, options: .anchored) {
            return text.replacingCharacters(in: line, with: quote.instruction + "\n" + more)
        }
        return text + "\n" + more
    }

    /// True while a round for this thread is in flight. Reads `roundsInFlight`,
    /// which is published, so a view asking this redraws when the round starts
    /// or ends.
    func isAnswering(threadID: UUID) -> Bool {
        roundsInFlight > 0 && inFlightRounds.contains { $0.threadID == threadID }
    }

    /// Bumped when a main-thread round's mirror changes while the idle prompt
    /// (and so the peek) is on screen, so the peek redraws the round as it
    /// streams. Not bumped otherwise: a round streaming behind a closed panel
    /// must not invalidate the tree on every chunk.
    @Published private var mainThreadPeekRevision = 0

    /// Also bumped for the copy thread while its tab is on screen
    /// (`copyThreadConversation`).
    private func touchMainThreadPeek(_ threadID: UUID) {
        let peek = open && mode == .idle && turns.isEmpty && isMainThread(threadID)
        let copies = open && showRoutines && threadID == copyThreadID
        guard peek || copies else { return }
        mainThreadPeekRevision &+= 1
    }

    /// The cursor's velocity at the instant the island opened — SwiftUI
    /// orientation (+x right, +y down), points/second. Hover-opens pass the
    /// tracker's reading; every other path (⌘, / debug launches) leaves it
    /// zero, which renders as the standard calm unfurl. `NotchIsland` consumes
    /// it to seed the entry kick and ease the open spring — set *before* `open`
    /// flips so the view computes its animation from a fresh reading.
    /// Deliberately not `@Published`: it is only ever written immediately before
    /// `open` flips (which already invalidates the tree), so publishing it would
    /// just add a second whole-tree invalidation on the open edge.
    var entryVelocity: CGVector = .zero

    @Published var text = "" {      // current input (idle prompt or follow-up)
        didSet {
            let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // Deleting the hand-typed sigil retires its little explanation beside
            // the caret — but NOT the mode it pinned. The pin is sticky now (see
            // `manualPanelOverride`); switching back is Tab's job, or the pill's.
            if let trigger = typedNoteTriggerPrefix,
               !text.hasPrefix(trigger) {
                typedNoteTriggerPrefix = nil
                typedNoteModeActive = false
            }
            // A `/`-pinned prompt shortcut is still scoped to its line — it runs
            // its input through an AI instruction, so it parks the pinned mode
            // while it's up. Letting it go hands that mode back.
            if promptShortcutMode != nil,
               empty {
                promptShortcutMode = nil
                manualPanelOverride = Self.storedSubmitMode
            }
            // `@issue` is scoped to its line the same way.
            if issueMode, empty { issueMode = false }
            // `/loop` is scoped to its line the same way.
            if loopIntervalMinutes != nil, empty {
                loopIntervalMinutes = nil
                showLoopIntervalPicker = false
            }
            // The `/` menu's highlight is scoped to the menu being open: every
            // edit that shuts it (a space, a submit, a delete-all) parks the
            // highlight back on the top row, and every edit that *narrows* it
            // clamps the highlight inside the shorter list — so the keyboard can
            // never sit on a row that isn't there.
            if !slashMenuOpen {
                slashHighlight = 0
            } else if slashHighlight >= slashMatches.count {
                slashHighlight = max(slashMatches.count - 1, 0)
            }
            if text == "/" { refreshAgentSkills(forceReload: true) }
            // Any real edit ends an ↑/↓ recall session, so the next ↑ starts fresh
            // from the newest item. `isRecallingText` shields the recall's own
            // fill from tripping this (it writes `text` too).
            if !isRecallingText { historyRecallIndex = nil }
            // The first character of a typed line folds the recent list: the
            // prompt is what you're looking at once you start writing, and a list
            // sitting under a half-typed line is in the way. Only the empty →
            // non-empty edge folds it, so the Recent chevron still works with text
            // in the box (see `NotchBody.bucketRow`) — reopening it mid-line stays,
            // instead of being closed again by the next keystroke.
            //
            // The keyboard highlight DOES go, every keystroke. With text in the box
            // the arrows belong to the caret (`PromptField` routes ↑/↓ to the field
            // once it isn't empty), so a highlight left behind would be un-walkable
            // — and a stale one must never steal Enter from the visible text.
            // (`historyConfirmHighlighted` also guards on `!hasText` as a backstop.)
            if hasText, highlightedHistoryIndex != nil {
                highlightedHistoryIndex = nil
            }
            if !isRecallingText, !empty, showHistory,
               oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showHistory = false
            }
            // Feed the "actively typing" signal that holds off hover-leave folding
            // (the one exception to leave-collapses). Empty writes don't count —
            // submit/clear set "" programmatically and mustn't read as typing.
            if !isRecallingText, !text.isEmpty { noteUserTyping() }
            if empty, !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !hasUnsentInput {
                resumeLeaveIfOutside()
            }
            scheduleDueDetection()
        }
    }

    /// An unsent idle draft parked at the last close so re-opening the notch can
    /// hand it back instead of dropping what the user was mid-way through typing.
    /// `fullClose` stashes `text` here (only when it's a non-empty idle draft —
    /// never a submitted-then-cleared line), and the closed→open edge in
    /// `openPanel` restores it into a fresh idle prompt. Explicit "start fresh"
    /// paths (`newChat`) never fill this, so backing out still lands on a blank
    /// prompt. Consumed on restore so it hands back exactly once.
    private var savedIdleDraft: String = ""

    // MARK: - Parked session (close = park, reopen soon = restore)

    /// The page the user was on when the panel last folded, parked so a return
    /// within `parkedSessionTTL` lands exactly where they left — the thread they
    /// were reading, the follow-up they'd half-typed, the settings page mid-key.
    /// The interaction rule this implements: **closing gestures navigate, they
    /// never destroy** — only ← / ⌘N (`newChat`) and time throw a session away.
    /// After the TTL the context has likely moved on, so a late reopen falls back
    /// to the fresh idle prompt (the conversation stays one tap away in Recent).
    private struct ParkedSession {
        var mode: Mode
        var turns: [Turn]
        var text: String
        var threadHistoryID: UUID
        var showSettings: Bool
        var showWhatsNew: Bool
        var showHistory: Bool
        var closedAt: Date
        /// The thread's measured intrinsic height at close time — see
        /// `lastMeasuredAnswerHeight`. Restored before the reopened panel mounts
        /// so the result view lands in the right (short vs clipped) layout on
        /// its very first frame.
        var measuredAnswerHeight: CGFloat
        /// Whether the thread was opened by a prompt shortcut — parked so a
        /// close+reopen lands back on the FOLDED follow-up (a header chip) instead
        /// of silently promoting the thread to a standing composer.
        var fromPromptShortcut: Bool
    }

    private var parkedSession: ParkedSession? = nil

    /// The answer thread's last measured intrinsic height, mirrored here live by
    /// NotchBody's `AnswerHeightKey` probe. A plain var, deliberately not
    /// @Published — it's layout telemetry for the next mount, never something a
    /// mounted view re-reads.
    ///
    /// Why it exists: NotchBody unmounts on every close (`if isOpen` in
    /// ContentView), which resets its measurement @State to 0 — so a hover-reopen
    /// into a parked answer always mounted in the WRONG layout first (unclipped,
    /// the whole thread at full intrinsic height) and flipped to the clipped
    /// scroller one preference pass later, mid-open-spring. That structural swap
    /// (new ScrollView, header → floating overlay, follow-up → float, scroll
    /// snapped to bottom) stacked onto the unfurl is exactly what made reopening
    /// an answer visibly rougher than opening the idle prompt. Parking the
    /// measurement with the session and seeding the next mount from it means the
    /// first frame is already the final layout, and the open rides one clean
    /// spring — same as idle. Zeroed on every close after parking, so only a
    /// genuine parked-session restore ever hands a seed to a fresh mount.
    var lastMeasuredAnswerHeight: CGFloat = 0

    /// How long a parked session stays restorable. "A few minutes" — long enough
    /// to answer a Slack message and come back, short enough that a reopen after
    /// real absence reads as a fresh start, not a haunting.
    static let parkedSessionTTL: TimeInterval = 300

    /// When the user last actually typed (prompt, follow-up, ⌘F filter, or a
    /// settings key field). This is the ONE exception to leave-collapses: while
    /// the keyboard is engaged, the pointer's position isn't an attention signal,
    /// so hover-leave defers folding until `typingGrace` after the last keystroke.
    private var lastEditAt: Date = .distantPast

    /// How long after the last keystroke the user still counts as "typing".
    static let typingGrace: TimeInterval = 3.0

    /// The armed "leave watch" — one small state machine covering every case
    /// where a fold is warranted but not NOW:
    ///   · the pointer left mid-typing → fold once the keystrokes stop;
    ///   · an exit event was spurious (pointer still on the island) → re-verify
    ///     after the animation settles;
    ///   · the island SHRANK away from a parked pointer (⌘N folding a tall
    ///     thread to the short idle prompt, a list collapsing…) → the user
    ///     didn't leave; fold only once the pointer genuinely moves off.
    /// It polls rather than waiting for events because AppKit's tracking state
    /// is desynced in exactly these situations — the event that would have
    /// told us may never come. Cancelled by every open path (a hover re-entry
    /// or keyboard summon supersedes any pending fold).
    private struct LeaveWatch {
        var display: CGDirectDisplayID?
        var sequenced: Bool
        /// Where the mouse was when the watch was armed. A boundary-shrink
        /// leave folds only after real displacement from here.
        var armedMouse: CGPoint
        /// True when the pointer genuinely crossed out (a moving-cursor exit):
        /// fold as soon as the typing grace clears, no displacement required.
        var movedOut: Bool
    }
    private var leaveWatch: LeaveWatch?
    private var leaveRecheckTask: Task<Void, Never>?

    private func cancelLeaveWatch() {
        leaveHeldByPrompt = false
        leaveRecheckTask?.cancel()
        leaveRecheckTask = nil
        leaveWatch = nil
    }

    /// (Re-)arm the watch and schedule its next re-check.
    private func armLeaveWatch(_ watch: LeaveWatch, after delay: TimeInterval) {
        leaveWatch = watch
        leaveRecheckTask?.cancel()
        leaveRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000) + 50_000_000)
            guard !Task.isCancelled, let self else { return }
            self.recheckLeaveWatch()
        }
    }

    /// Mark the user as actively typing. Called from `text`/`historySearchQuery`
    /// didSets and from view-local fields (settings API keys) via their onChange.
    func noteUserTyping() {
        lastEditAt = Date()
    }

    // MARK: - Hover ground truth

    /// AppKit synthesizes tracking-area enter/exit events for a STATIONARY
    /// pointer whenever the tracked view's geometry changes underneath it — and
    /// the island's geometry animates on every open/close. Trusting those raw
    /// events produced a feedback loop: a spurious exit during the open spring
    /// folds the panel, the collapse sweeps the boundary back under the pointer
    /// and fires an enter, which re-opens it — the island visibly flaps. So
    /// hover events are treated as *hints* and verified against the pointer's
    /// real position before acting: `panelScreenFrames` (registered by
    /// AppDelegate, screen coords, bottom-left origin) plus `islandFrames`
    /// (published by the view, SwiftUI window space, top-left origin) locate
    /// the island on screen; `NSEvent.mouseLocation` is the ground truth.
    private var panelScreenFrames: [CGDirectDisplayID: CGRect] = [:]
    private var islandFrames: [CGDirectDisplayID: CGRect] = [:]
    /// Per-display resting-notch height (the screen's safe-area inset, or the
    /// menu-bar height on notch-less screens) — registered alongside the panel
    /// frame so the resting notch rect can be computed without live layout.
    private var restHeights: [CGDirectDisplayID: CGFloat] = [:]
    /// Per-display width of the REAL hardware notch (measured from the screen's
    /// auxiliary top areas), nil on screens that have none. The hover judgement
    /// is made against this, never against `Tokens.notchWidth`: the drawn island
    /// is deliberately a few points wider than the cutout so its black always
    /// covers the bezel, and those few points hang over live menu bar — hovering
    /// them must not open the panel.
    private var hardwareNotchWidths: [CGDirectDisplayID: CGFloat] = [:]

    func registerPanelFrame(_ frame: CGRect, restHeight: CGFloat,
                            hardwareNotchWidth: CGFloat?,
                            topOverreach: CGFloat = 0,
                            for display: CGDirectDisplayID) {
        panelScreenFrames[display] = frame
        restHeights[display] = restHeight
        hardwareNotchWidths[display] = hardwareNotchWidth
        topOverreaches[display] = topOverreach
    }

    /// How far this display's canvas extends ABOVE the screen's top edge (see
    /// `AppDelegate.canvasTopOverreach`). Every "where is the notch on screen"
    /// derivation goes through `screenTop(of:)` rather than the panel frame's own
    /// max, so the overreach can't quietly shift the island's geometry up.
    private var topOverreaches: [CGDirectDisplayID: CGFloat] = [:]

    private func screenTop(of display: CGDirectDisplayID) -> CGFloat? {
        guard let panel = panelScreenFrames[display] else { return nil }
        return panel.maxY - (topOverreaches[display] ?? 0)
    }

    /// Deliberately a plain var write — this fires per frame during the island's
    /// springs, and publishing it would invalidate the whole tree each frame.
    func registerIslandFrame(_ frame: CGRect, for display: CGDirectDisplayID?) {
        guard let display else { return }
        islandFrames[display] = frame
    }

    /// The resting notch's current ear widths (busy verb/clock, finished badge,
    /// copy-sense hint), registered by `NotchIsland` so the resting-notch hover
    /// rect can include them without the model re-deriving measured text
    /// widths. Global, not per display: the collapsed ears render identically
    /// on every screen. Plain vars for the same reason as `islandFrames`.
    private var restingEarLeft: CGFloat = 0
    private var restingEarRight: CGFloat = 0

    func registerRestingEars(left: CGFloat, right: CGFloat) {
        restingEarLeft = left
        restingEarRight = right
    }

    /// `display`'s island in screen coordinates (bottom-left origin), or nil
    /// when its geometry isn't known yet. For `NotchPanel`'s cap cover.
    func islandScreenRect(on display: CGDirectDisplayID) -> CGRect? {
        guard let panel = panelScreenFrames[display],
              let island = islandFrames[display] else { return nil }
        return CGRect(x: panel.minX + island.minX, y: panel.maxY - island.maxY,
                      width: island.width, height: island.height)
    }

    /// Whether the pointer is really over `display`'s island right now.
    /// `slop` pads the test outward, absorbing measurement/animation slack.
    /// Returns nil when the geometry isn't known (yet) — callers then fall back
    /// to trusting the event, which is the pre-verification behavior.
    private func pointerInsideIsland(on display: CGDirectDisplayID?, slop: CGFloat) -> Bool? {
        guard let display,
              let panel = panelScreenFrames[display],
              let island = islandFrames[display] else { return nil }
        // SwiftUI global space (top-left origin, relative to the borderless
        // canvas window) → screen space (bottom-left origin).
        let screenIsland = CGRect(x: panel.minX + island.minX,
                                  y: panel.maxY - island.maxY,
                                  width: island.width, height: island.height)
        return screenIsland.insetBy(dx: -slop, dy: -slop).contains(NSEvent.mouseLocation)
    }

    /// Where the RESTING notch sits on `display`, in screen coordinates —
    /// computed from the registered canvas frame and rest height, NOT from the
    /// live layout, so it holds still while the island animates. This is the
    /// reference for enter events on a closed panel: during the collapse the
    /// live frame is mid-sweep and would validate exactly the synthetic enters
    /// the sweep generates.
    ///
    /// The width is the MEASURED hardware notch (`hardwareNotchWidths`), falling
    /// back to the drawn constant only on screens with no cutout to measure. The
    /// drawn island is 192pt against a ~185pt physical notch, so trusting the
    /// design constant here made ~3.5pt of live menu bar on each shoulder open
    /// the panel on contact.
    private func pointerInsideRestingNotch(on display: CGDirectDisplayID?, slop: CGFloat) -> Bool? {
        guard let rect = restingNotchRect(on: display) else { return nil }
        return rect.insetBy(dx: -slop, dy: -slop).contains(NSEvent.mouseLocation)
    }

    /// The rect itself, in screen coordinates — split out so the click probe can
    /// report where the press landed relative to it, not just in/out.
    private func restingNotchRect(on display: CGDirectDisplayID?) -> CGRect? {
        guard let display,
              let panel = panelScreenFrames[display],
              let top = screenTop(of: display),
              let restHeight = restHeights[display] else { return nil }
        let width = hardwareNotchWidths[display] ?? Tokens.notchWidth
        var rect = CGRect(x: panel.midX - width / 2,
                          y: top - restHeight,
                          width: width,
                          height: restHeight)
        // While the resting notch is flexed into its ears — background work's
        // verb/clock, the finished-count badge, or the copy-sense hint — those
        // strips are hoverable too. Widths come from the view's registration
        // (measured content); both are zero on a bare notch.
        if !open {
            rect.origin.x -= restingEarLeft
            rect.size.width += restingEarLeft + restingEarRight
        }
        // Reach PAST the screen's top edge. This rect's top IS that edge, and
        // `CGRect.contains` excludes its own max edge — so a pointer shoved all
        // the way up (`NSEvent.mouseLocation.y` lands exactly on the boundary)
        // tested as OUTSIDE the notch, and the island went dead in precisely the
        // spot people aim for: hover dropped, no peek, no open, until the cursor
        // came back down a few points. Nothing above the screen edge exists to
        // claim, so growing the rect upward costs nothing anywhere else.
        rect.size.height += Self.topEdgeReach
        return rect
    }

    /// How far the resting-notch hover rect reaches above the screen's top edge —
    /// see `restingNotchRect`. Any positive value fixes the boundary case; keep
    /// it small so the number reads as the edge fix it is.
    private static let topEdgeReach: CGFloat = 2

    /// The hover-enter entry point (the view calls this, not `openPanel`,
    /// so keyboard summons and notification taps stay ungated): drop enters
    /// whose pointer isn't actually over the island — synthetic events fired
    /// by the animating boundary sweeping under a parked pointer.
    ///   · Panel closed → test against the STATIC resting-notch rect (the live
    ///     frame is mid-collapse and would validate its own sweep artifacts).
    ///   · Panel open → test against the live island frame with generous slop
    ///     (an honest re-entry during the close beat must still cancel it).
    /// Unknown geometry (nil) falls back to trusting the event.
    ///
    /// On the closed→open edge two further gates apply, both aimed at the same
    /// complaint: reaching for a menu bar item near the notch kept unfurling the
    /// panel over it. See `MouseVelocityTracker.cursorMoved` and `isMenuBarSweep`.
    func hoverEntered(on display: CGDirectDisplayID?, velocity: CGVector) {
        ClickOpenProbe.shared.hover("entered display=\(display.map(String.init) ?? "nil") open=\(open)")
        // Working in the Notchi window: the island would only show the same
        // conversation again. A click on the notch still takes it there.
        if holdsWorkspace, display != Self.workspaceDisplay,
           WorkspaceWindowController.shared.isKey { return }
        if open, !cardOpenElsewhere(than: display) {
            if cardFlyingOut { return }
            if pointerInsideIsland(on: display, slop: 16) == false { return }
            openPanel(on: display, velocity: velocity)
            return
        }
        if pointerInsideRestingNotch(on: display, slop: 0) == false {
            ClickOpenProbe.shared.hover("entered DROPPED: pointer outside resting rect")
            return
        }
        let sensitivity = HoverSensitivity.current
        // The pointer has to have DONE the entering. A stationary cursor can be
        // handed a mouseEntered by AppKit whenever the tracked geometry moves
        // under it — and the resting notch's geometry moves on its own: the busy
        // verb/clock and the copy-sense hint flex the ears out by tens of points,
        // straight over the menu bar. That is the island arriving at the cursor,
        // not the cursor arriving at the island, and it must not open anything.
        // (`collapseOnLeave` carries the mirror of this test for exits.)
        guard MouseVelocityTracker.shared.cursorMoved(within: 0.2) else {
            ClickOpenProbe.shared.hover("entered DROPPED: cursor had not moved")
            return
        }
        // The click level answers a hover with a gesture instead of an unfurl:
        // one haptic tap and a few points of outward flex (see `hoverPeek`), so
        // the notch is visibly awake and reachable while the panel stays folded
        // until the click. Nothing below this line runs — the vector gate and the
        // entry watch both exist to decide *when* to open on hover, and here the
        // answer is never.
        if sensitivity.opensOnClickOnly {
            beginHoverPeek(on: display)
            return
        }
        // A fast, near-horizontal crossing is someone travelling ALONG the menu
        // bar to a target on the other side of the notch — the single biggest
        // source of accidental unfurls, since the resting hover strip spans the
        // menu bar's full height. Don't open on contact; hand it to the entry
        // watch, which opens the moment that pointer actually settles here and
        // stays quiet if it just keeps going.
        if Self.isMenuBarSweep(velocity, at: sensitivity) {
            armEntryWatch(display: display)
            return
        }
        openPanel(on: display, velocity: velocity)
    }

    /// Whether this entry reads as travel ALONG the menu bar rather than an
    /// arrival at the notch — the shape of approach each sensitivity refuses to
    /// take at face value. Both levels that test anything key on the same two
    /// facts, just at different tolerances: how flat the approach was, and how
    /// fast. A normal approach comes up from the content below, so its vertical
    /// component keeps it out of the test at every level.
    ///
    /// The cone comes from `HoverSensitivity.blockedAngle` (degrees off
    /// horizontal); only the speed floor is tuning that lives here.
    private static func isMenuBarSweep(_ v: CGVector, at sensitivity: HoverSensitivity) -> Bool {
        let minSpeed: CGFloat
        switch sensitivity {
        case .instant:  return false
        case .balanced: minSpeed = 900
        // Unreachable — `hoverEntered` peels `.click` off before the gate — but
        // "every approach is refused" is the honest answer for the level, and it
        // keeps the nesting property true if another caller ever appears.
        case .click:    return true
        }
        let speed = (v.dx * v.dx + v.dy * v.dy).squareRoot()
        guard speed >= minSpeed else { return false }
        // |dx| : |dy| beyond 1/tan(angle) ⇒ the approach came in flatter than
        // the cone's edge.
        let flatness = CGFloat(1 / tan(sensitivity.blockedAngle * .pi / 180))
        return abs(v.dx) > flatness * abs(v.dy)
    }

    /// Poll interval of the entry watch. Short enough that a sweep which does
    /// stop on the notch still feels like it opened on contact.
    private static let entryWatchTick: TimeInterval = 0.1
    private var entryWatchTask: Task<Void, Never>?

    private func cancelEntryWatch() {
        entryWatchTask?.cancel()
        entryWatchTask = nil
    }

    /// Watch a sweep that's currently over the resting notch: open if it settles
    /// here, dissolve if it leaves. Deliberately a poll rather than a fixed
    /// delay — at sweep speed the pointer is still inside the notch 150ms later,
    /// so "wait, then check once" would open on exactly the pass-throughs this
    /// is meant to ignore.
    private func armEntryWatch(display: CGDirectDisplayID?) {
        entryWatchTask?.cancel()
        entryWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NotchModel.entryWatchTick * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.recheckEntryWatch(display: display)
        }
    }

    private func recheckEntryWatch(display: CGDirectDisplayID?) {
        entryWatchTask = nil
        guard !open || cardOpenElsewhere(than: display) else { return }
        // Gone — it really was a pass-through. No enter event is needed to end
        // the watch: leaving the rect is the answer.
        guard pointerInsideRestingNotch(on: display, slop: 0) != false else { return }
        // Still travelling. Keep watching: the sweep may yet stop here.
        if MouseVelocityTracker.shared.cursorMoved(within: 0.12, threshold: 12) {
            armEntryWatch(display: display)
            return
        }
        // Settled on the notch — that's an arrival, whatever the entry looked
        // like. It opens on the calm unfurl, which is what a stopped cursor
        // should get anyway.
        openPanel(on: display, velocity: MouseVelocityTracker.shared.entryVelocity())
    }

    // MARK: - Click to open (the `.click` sensitivity)

    /// How far the resting notch swells out under the pointer at the click level,
    /// and — the same number, deliberately — how far past the resting rect the
    /// pointer may drift before the swell drops. Small on purpose: the shape has
    /// to read as the notch *noticing* you, not as it opening. Anything bigger and
    /// it starts promising an unfurl it isn't going to deliver. `NotchIsland`
    /// turns it into the scale it renders.
    static let hoverPeekOut: CGFloat = 5

    /// Poll interval of the peek watch — the entry watch's cadence, for the same
    /// reason: short enough that the flex drops the moment the pointer is gone.
    private static let hoverPeekTick: TimeInterval = 0.1
    private var hoverPeekTask: Task<Void, Never>?

    /// Raise the acknowledgement flex, tap once, and watch for the pointer to go.
    ///
    /// The leave is POLLED against the static resting rect rather than driven by
    /// the island's `.onHover`, because the flex moves the island's own tracking
    /// boundary — precisely the geometry that synthesizes bogus enter/exit events
    /// (see `pointerInsideIsland`). Judging both edges against a rect the flex
    /// can't move, and releasing at the flex's own reach rather than at the rect's
    /// edge, gives the peek plain hysteresis: it cannot flap, and drifting onto
    /// the flexed shoulder doesn't cancel the very gesture that put it there.
    private func beginHoverPeek(on display: CGDirectDisplayID?) {
        // Geometry has to be known — the watch below is the only thing that ever
        // lowers the flex, and it can't answer against a rect it can't compute.
        guard let display,
              pointerInsideRestingNotch(on: display, slop: 0) == true else {
            ClickOpenProbe.shared.hover("peek DROPPED: pointer outside resting rect")
            return
        }
        if hoverPeek != display {
            ClickOpenProbe.shared.note("peek up display=\(display)")
            hoverPeek = display
            // The same tap the open would have given, at the moment the notch
            // acknowledges the pointer. It IS the feedback here: with no unfurl
            // to watch, the flex alone is a very quiet "seen you".
            Haptics.alignment()
        }
        armHoverPeekWatch(display: display)
    }

    private func armHoverPeekWatch(display: CGDirectDisplayID?) {
        hoverPeekTask?.cancel()
        hoverPeekTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NotchModel.hoverPeekTick * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.hoverPeekTask = nil
            guard self.hoverPeek != nil, !self.isOpen(on: display) else { return self.endHoverPeek() }
            guard self.pointerInsideRestingNotch(on: display,
                                                 slop: NotchModel.hoverPeekOut) == true
            else { return self.endHoverPeek() }
            self.armHoverPeekWatch(display: display)
        }
    }

    /// Drop the flex and stop watching. Idempotent — the open path, the level
    /// change and the watch itself all call it.
    func endHoverPeek() {
        hoverPeekTask?.cancel()
        hoverPeekTask = nil
        if hoverPeek != nil {
            ClickOpenProbe.shared.note("peek down")
            hoverPeek = nil
        }
    }

    /// A click landed on the resting notch. Only the click level mounts the
    /// target (see `NotchIsland`), so a click arriving here is unambiguously the
    /// open gesture.
    ///
    /// It opens at ZERO velocity, deliberately. The entry vector exists to let a
    /// hover-open inherit the momentum of the approach that caused it — but a
    /// click has no approach: the pointer has been parked on the notch since the
    /// peek went up. Feeding it `entryVelocity()` anyway read the last 120ms of
    /// samples, which by then is nothing but the hand's final settle and the
    /// click's own jitter — a couple of points, but over a few milliseconds, so
    /// hundreds of points per second. Every click therefore unfurled with a
    /// sideways lean and shove it had no reason to have. A parked pointer gets
    /// the calm, centered bloom.
    func notchClicked(on display: CGDirectDisplayID?) {
        ClickOpenProbe.shared.note("gesture: notchClicked display=\(display.map(String.init) ?? "nil") open=\(open) closing=\(closing)")
        // The press fires this; the rest of that drag's ticks find it already
        // open and turn back. An open menu bar card moves to this notch.
        guard !open || cardOpenElsewhere(than: display) else { return }
        // The flex is NOT retired here. Dropping it in this call would put it in
        // the same transaction as `open`, and the island's own peek animation
        // would then govern the unfurl instead of the open spring. The rendered
        // swell already collapses on the open (see `NotchIsland.peekScaleX`); the
        // watch clears the flag a tick later, when nothing on screen depends on it.
        openPanel(on: display)
    }

    /// The one writer of the hover level: persists it and updates the observable
    /// shadow the island renders from, so switching away from `.click` retires a
    /// standing flex instead of leaving it stuck out.
    func applyHoverSensitivity(_ newValue: HoverSensitivity) {
        HoverSensitivity.current = newValue
        hoverSensitivity = newValue
        if !newValue.opensOnClickOnly { endHoverPeek() }
    }

    // MARK: - Click-to-open probe (temporary instrumentation)

    /// Everything the press → unfurl path gates on, in one payload-free
    /// snapshot. Read by `ClickOpenProbe` when a left press lands near a
    /// resting notch, so a click that fails to open says *where* it was lost.
    struct ClickProbeState {
        var display: CGDirectDisplayID?
        var insideRestingNotch: Bool?
        var insideIsland: Bool?
        /// Press offset from the resting rect, in points: 0 when inside, else
        /// how far outside on each axis.
        var dx: CGFloat?
        var dy: CGFloat?
        /// The pointer's y and the resting rect's top edge, in screen points —
        /// the pair that exposes the top-of-screen boundary case.
        var pointerY: CGFloat
        var restTop: CGFloat?
        var open: Bool
        var closing: Bool
        var peeking: Bool
        var activeDisplay: CGDirectDisplayID?
        var sensitivity: String
        /// Mirrors `NotchIsland.clickToOpenArmed`: whether the tap target is
        /// mounted on this display right now.
        var gestureArmed: Bool
    }

    func clickProbeState() -> ClickProbeState {
        let point = NSEvent.mouseLocation
        // The screen whose canvas holds the pointer; falls back to the active
        // one so a press just off the canvas still reports against something.
        // Same top-edge inclusion as `restingNotchRect` — without it the probe
        // itself loses the pointer exactly where the bug lived.
        let display = panelScreenFrames.first {
            $0.value.insetBy(dx: 0, dy: -Self.topEdgeReach).contains(point)
        }?.key ?? activeDisplay
        let rect = restingNotchRect(on: display)
        var dx: CGFloat?
        var dy: CGFloat?
        if let rect {
            dx = point.x < rect.minX ? point.x - rect.minX
               : (point.x > rect.maxX ? point.x - rect.maxX : 0)
            dy = point.y < rect.minY ? point.y - rect.minY
               : (point.y > rect.maxY ? point.y - rect.maxY : 0)
        }
        return ClickProbeState(
            display: display,
            insideRestingNotch: pointerInsideRestingNotch(on: display, slop: 0),
            insideIsland: pointerInsideIsland(on: display, slop: 0),
            dx: dx,
            dy: dy,
            pointerY: point.y,
            restTop: rect?.maxY,
            open: open,
            closing: closing,
            peeking: isPeeking(on: display),
            activeDisplay: activeDisplay,
            sensitivity: hoverSensitivity.label,
            gestureArmed: !isOpen(on: display) && hoverSensitivity.opensOnClickOnly)
    }

    // MARK: - Detached session windows (tear-off / 分裂)

    /// Tear-off into its own window. Off for now; the window code stays so this
    /// can come back by flipping the flag. Compact shortcut windows are a
    /// different path and are not gated here.
    nonisolated static let detachedWindowsEnabled = false

    /// The routes out of the island (the window chip, ⌃⇧=, the tear-off drag)
    /// open the Notchi window while separate session windows are parked.
    nonisolated static let workspaceEnabled = true

    /// Some route out of the island is on: a session window or the Notchi
    /// window. Gates the chips, the chord and the grips that lead out.
    nonisolated static var popOutEnabled: Bool { detachedWindowsEnabled || workspaceEnabled }

    /// The live tear-off drag, while the ghost card is still attached to the
    /// island: set by the header drag gesture (NotchBody), rendered as the ghost
    /// card + goo bridge by NotchIsland's overlay.
    struct DetachDrag: Equatable {
        var session: DetachedSession
        var face: DetachedCardFace
        /// Raw pointer translation since the grab, unclamped.
        var translation: CGSize = .zero
    }
    @Published var detachDrag: DetachDrag? = nil

    /// True while a settled detached window is being dragged over a resting
    /// notch — the island swells slightly to say "drop it here to take it back".
    @Published var detachMergeHint = false

    /// How far the grab must travel (raw, unclamped) before the panel tears
    /// free into its window. Short — the tear should feel immediate, the
    /// pre-phase is just accident insurance.
    static let detachThreshold: CGFloat = 60

    /// The attached phase's rubber band: the pull follows the hand with rising
    /// resistance, saturating at `limit` — the glass giving, not the panel
    /// escaping. tanh keeps the response smooth from the very first point.
    static func detachRubberized(_ t: CGSize, limit: CGFloat = 96) -> CGSize {
        let mag = (t.width * t.width + t.height * t.height).squareRoot()
        guard mag > 0.5 else { return .zero }
        let eff = limit * CGFloat(tanh(Double(mag / limit)))
        return CGSize(width: t.width * eff / mag, height: t.height * eff / mag)
    }

    /// 0…1 how close this pull is to the tear threshold.
    static func detachProgress(_ t: CGSize) -> CGFloat {
        min((t.width * t.width + t.height * t.height).squareRoot() / detachThreshold, 1)
    }

    /// True from the instant a drag hands off to the window until the SwiftUI
    /// gesture ends — its remaining onChanged ticks must not re-arm a drag.
    private var detachHandedOff = false

    /// What a tear-off from the current page would carry: the open agent-run
    /// detail if one is up, the on-screen thread next, and — with neither — the
    /// idle prompt itself, which tears out as a standalone composer (`.compose`).
    /// Nil only on the pages that own the whole body (settings, What's New),
    /// which have nothing to carry.
    var detachableSession: DetachedSession? {
        guard Self.popOutEnabled, !holdsWorkspace else { return nil }
        guard open, !showSettings, !showWhatsNew else { return nil }
        if let id = agentDetailTaskID { return .agentTask(id: id) }
        if mode != .idle, !turns.isEmpty, !showHistory {
            return .thread(id: threadHistoryID)
        }
        if mode == .idle, turns.isEmpty { return .compose }
        return nil
    }

    /// The face the tear-off card wears — computed at grab time so ghost and
    /// window render the same card.
    private func detachedFace(for session: DetachedSession) -> DetachedCardFace {
        switch session {
        case .compose:
            // A composer carries no session — the draft in the box is the only
            // thing it has to show for a face (empty on a bare prompt).
            return DetachedCardFace(
                title: text.replacingOccurrences(of: "\n", with: " "),
                subtitle: L("input.placeholder"),
                isAgent: agentComposeActive,
                running: false)
        case .shortcutComposer:
            return DetachedCardFace(
                title: L("shortcuts.promptAction.window.context"),
                subtitle: "", isAgent: false, running: false)
        case .agentTask(let id):
            if let task = AgentTaskManager.shared.tasks.first(where: { $0.id == id }) {
                return DetachedCardFace(
                    title: task.prompt.replacingOccurrences(of: "\n", with: " "),
                    subtitle: "\(task.engine.displayName) · \(task.folder.lastPathComponent)",
                    isAgent: true,
                    running: task.isRunning)
            }
            return DetachedCardFace(title: L("detached.task.gone"), subtitle: "",
                                    isAgent: true, running: false)
        case .thread:
            let q = turns.first(where: { $0.role == "user" })?.text ?? ""
            let streaming = turns.contains { $0.streaming }
            return DetachedCardFace(
                title: q.replacingOccurrences(of: "\n", with: " "),
                subtitle: streaming ? L("busy.writing") : L("detached.thread.subtitle"),
                isAgent: threadIsAgentRun,
                running: streaming)
        }
    }

    /// Drag tick from the header gesture. Arms the ghost on the first tick,
    /// stretches the membrane while attached, and fires the tear-off once the
    /// pull crosses the threshold.
    func detachDragChanged(_ translation: CGSize) {
        guard !detachHandedOff else { return }
        if detachDrag == nil {
            guard let session = detachableSession else { return }
            detachDrag = DetachDrag(session: session, face: detachedFace(for: session))
        }
        detachDrag?.translation = translation
        if Self.detachProgress(translation) >= 1 { tearOff() }
    }

    /// Release under the threshold: the membrane pulls the card home.
    func detachDragEnded() {
        detachHandedOff = false
        guard detachDrag != nil else { return }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.68)) {
            detachDrag = nil
        }
    }

    /// The split: the COMPLETE window is born in place over the panel — same
    /// position, full session content, no thumbnail stage — and rides the mouse
    /// from here (the window controller owns the rest of the drag). The panel
    /// lets the session go and folds underneath it.
    private func tearOff() {
        guard let drag = detachDrag else { return }
        detachHandedOff = true
        Haptics.alignment()
        if !Self.detachedWindowsEnabled {
            // The whole conversation goes to the Notchi window, which grows
            // out of the island's glass where the pull let go of it.
            let from = detachWindowSpawnRect()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { detachDrag = nil }
            WorkspaceWindowController.shared.present(model: self, from: from)
            return
        }
        let session = drag.session
        let face = drag.face
        if let spawnRect = detachWindowSpawnRect() {
            DetachedSessionWindowController.beginDragDetach(
                session: session, face: face, model: self, spawnRect: spawnRect)
        } else {
            // Geometry unknown (shouldn't happen mid-drag) — still honor the
            // intent: open the window in place without the ride.
            DetachedSessionWindowController.present(
                session: session, face: face, model: self, from: nil)
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { detachDrag = nil }
        completeDetach(of: session)
    }

    /// V0 (no drag): the header button — the same full window, fading in right
    /// over the panel.
    func openDetachedWindow() {
        guard let session = detachableSession else { return }
        if !Self.detachedWindowsEnabled {
            WorkspaceWindowController.shared.present(model: self, from: detachWindowSpawnRect())
            return
        }
        let face = detachedFace(for: session)
        DetachedSessionWindowController.present(
            session: session, face: face, model: self,
            from: detachWindowSpawnRect())
        completeDetach(of: session)
    }

    /// The session left for a window: clear it off the panel (stream keeps
    /// going detached, exactly like `newChat`) and fold the shell.
    private func completeDetach(of session: DetachedSession) {
        switch session {
        case .compose:
            // The draft left with the window (the controller took a copy at
            // birth) — clear it here so the folding panel doesn't park it as an
            // idle draft and hand the same line back on the next open.
            text = ""
            showHistory = false
            highlightedHistoryIndex = nil
        case .shortcutComposer:
            // Compact shortcut composers are born outside the panel and never
            // pass through this detach path.
            break
        case .agentTask:
            agentDetailTaskID = nil
        case .thread:
            tasks = []          // detach, never cancel — the rounds stream on
            parkedSession = nil // the window owns the page now; nothing to restore
            turns = []
            text = ""
            mode = .idle
            isAnswerPinned = false
            fromPromptShortcut = false
        }
        beginClose()
    }

    /// A detached window is closing / merging home: put the session back on the
    /// panel. A still-streaming thread reattaches its live round; a settled one
    /// reopens from Recent; `snapshot` is the window's last view of a thread
    /// that never reached history (edge insurance, not the normal path).
    func reattachDetachedSession(_ session: DetachedSession, snapshot: [Turn]?,
                                 draft: String = "",
                                 on display: CGDirectDisplayID?) {
        openPanel(on: display ?? activeDisplay)
        switch session {
        case .compose:
            // Nothing to restore but the line being written — hand the window's
            // draft back to the prompt (written after `openPanel`, which may
            // have restored a parked draft of its own).
            if !draft.isEmpty { text = draft }
        case .shortcutComposer:
            // This transient face has no panel representation to reattach to.
            break
        case .agentTask(let id):
            if AgentTaskManager.shared.tasks.contains(where: { $0.id == id }) {
                agentDetailTaskID = id
            }
        case .thread(let id):
            if let round = inFlightRounds.first(where: { $0.threadID == id }) {
                attachInFlightRound(round)
            } else if let item = history.first(where: { $0.id == id }),
                      !item.pending, item.source.isThread {
                openHistory(item)
            } else if let snapshot,
                      snapshot.contains(where: { $0.role == "assistant" && !$0.text.isEmpty }) {
                var cleaned = snapshot
                for i in cleaned.indices {
                    cleaned[i].streaming = false
                    cleaned[i].toolActivity = nil
                }
                turns = cleaned
                threadHistoryID = id
                mode = .result
            }
        }
    }

    /// Live mirrors for detached thread windows, keyed by thread id — fed at
    /// streaming cadence from `syncInFlight` and settled by `persistThread`,
    /// so only the window observing a thread re-renders on its chunks.
    private var detachedThreadStores: [UUID: DetachedThreadStore] = [:]

    func adoptDetachedThread(_ threadID: UUID) -> DetachedThreadStore {
        if let existing = detachedThreadStores[threadID] { return existing }
        let historyItem = history.first(where: { $0.id == threadID })
        let seed: [Turn]
        if let round = inFlightRounds.first(where: { $0.threadID == threadID }) {
            seed = round.thread
        } else if threadHistoryID == threadID, !turns.isEmpty {
            seed = turns
        } else {
            seed = historyItem?.conversation ?? []
        }
        let isAgent = historyItem?.source == .agent
        let supportsImages: Bool
        if isAgent,
           let rawEngine = historyItem?.agentResume?.engine,
           let engine = AgentEngine(rawValue: rawEngine) {
            supportsImages = engine.supportsImageInput
        } else {
            supportsImages = activeModelSupportsVision
        }
        let store = DetachedThreadStore(
            threadID: threadID,
            turns: seed,
            agentFolderPath: isAgent ? historyItem?.link : nil,
            completedAt: isAgent ? historyItem?.t : nil,
            followUpSupportsImages: supportsImages)
        detachedThreadStores[threadID] = store
        return store
    }

    func releaseDetachedThread(_ threadID: UUID) {
        detachedThreadStores[threadID] = nil
    }

    /// A follow-up typed in a detached thread window. The round runs through
    /// the exact panel pipeline (`submit`) so tools, persistence, and Recent
    /// behave identically — borrowed headless: the thread is loaded into the
    /// panel state just long enough for `submit()` to arm the round, then
    /// everything is put back and the new round is left detached ("detach,
    /// never cancel" — the same hand-off as the tear-off itself). The round's
    /// snapshots reach the window via `syncInFlight` → `detachedThreadStores`.
    func submitDetachedFollowUp(threadID: UUID, question: String,
                                images: [NSImage] = []) {
        var q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            guard !images.isEmpty else { return }
            q = Self.agentImageOnlyPrompt(count: images.count)
        }
        // The panel is sitting on this very thread: an ordinary panel submit —
        // both surfaces hear every chunk.
        if threadHistoryID == threadID, !turns.isEmpty {
            text = q
            askComposeImages = images
            nextSubmitSurface = NoNoRequestContext.window
            submit()
            return
        }
        runDetachedRound(threadID: threadID, seed: detachedSeed(for: threadID),
                         question: q, images: images)
    }

    /// The thread a detached-window round starts from: the window's live
    /// mirror, else the persisted row (mirror already released — shouldn't
    /// happen while the window is open, but never start from nothing).
    private func detachedSeed(for threadID: UUID) -> [Turn] {
        detachedThreadStores[threadID]?.turns
            ?? history.first(where: { $0.id == threadID })?.conversation
            ?? []
    }

    /// The headless borrow shared by the window's follow-up and regenerate:
    /// swap the thread into the panel state, let `submit()` arm the round
    /// (it captures its own snapshot + thread id immediately), then restore
    /// the panel exactly as it was and leave the round streaming detached.
    /// Returns the thread id the round actually landed on — the caller's id for
    /// a follow-up, a brand-new one when `submit()` treated the (empty) seed as
    /// a fresh thread. A compose window uses it to become that thread.
    @discardableResult
    private func runDetachedRound(threadID: UUID, seed: [Turn], question: String,
                                  hideUserBubble: Bool = false,
                                  trackCompactTask: Bool = false,
                                  pin: ModelPin? = nil,
                                  origin: HistoryItem.Origin? = nil,
                                  surface: String? = nil,
                                  images: [NSImage] = [],
                                  mintsMirror: Bool = true) -> UUID? {
        // Never stack rounds on one thread from the window: the tear-off
        // dropped the round's task handle, so a second submit couldn't
        // supersede-cancel the first. The field is disabled while streaming;
        // this is the backstop.
        guard !seed.contains(where: { $0.streaming }) else { return nil }
        // A detached round borrows the main submit pipeline, not the main
        // composer's transient state. Preserve every value submit mutates
        // synchronously, then give this round its own empty image payload and
        // one-shot model pin. Otherwise a Force Touch fired while the main box
        // holds pasted images or a pending regenerate choice can consume them.
        let highlightedID = highlightedHistoryIndex.flatMap { index in
            history.indices.contains(index) ? history[index].id : nil
        }
        let saved = (turns: turns, threadID: threadHistoryID, mode: mode,
                     text: text, tasks: tasks, pinned: isAnswerPinned,
                     error: askError, history: showHistory,
                     highlightedID: highlightedID,
                     fromPromptShortcut: fromPromptShortcut,
                     composeImages: askComposeImages,
                     regenModel: regenOverrideModel,
                     regenProvider: regenOverrideProvider,
                     loop: loopIntervalMinutes)
        nextSubmitSurface = surface ?? (origin == .forceTouch ? NoNoRequestContext.forceTouch
            : origin == .telegram ? NoNoRequestContext.telegram
            : origin == .signal ? NoNoRequestContext.signal
            : trackCompactTask ? NoNoRequestContext.shortcut
            : NoNoRequestContext.window)
        armModelPin(pin)
        askComposeImages = images
        tasks = []                                    // detach, never cancel
        turns = seed
        threadHistoryID = threadID
        text = question
        submit(hideUserBubble: hideUserBubble)
        // The answer turn `submit` just appended. Channel bridges follow this
        // one turn, never "the newest assistant turn" of a thread other
        // writers also append to.
        let seedIDs = Set(seed.map(\.id))
        lastDetachedAnswerID = turns.last(where: { $0.role == "assistant" && !seedIDs.contains($0.id) })?.id
        // A fresh submit synchronously parks its Recent placeholder. Stamp the
        // entry point before handing the round off; `persistThread` carries this
        // field forward when it replaces the placeholder with the settled row.
        if let origin,
           let index = history.firstIndex(where: { $0.id == threadHistoryID }) {
            history[index].origin = origin
        }
        // A regenerate that emptied the seed re-ids the thread (`submit`
        // treats it as fresh) — re-key the window's mirror so it keeps
        // hearing the round under the new id.
        if threadHistoryID != threadID, let store = detachedThreadStores[threadID] {
            detachedThreadStores.removeValue(forKey: threadID)
            store.threadID = threadHistoryID
            detachedThreadStores[threadHistoryID] = store
        }
        // Show the fresh question pair in the window right away — the first
        // `syncInFlight` only lands with the first token.
        if let store = detachedThreadStores[threadHistoryID] {
            store.turns = turns
        } else if mintsMirror {
            // A compose window's FIRST question has no mirror yet: mint one here,
            // already holding the pair, so the window adopts a live thread rather
            // than an empty one waiting for the first token.
            detachedThreadStores[threadHistoryID] =
                DetachedThreadStore(threadID: threadHistoryID, turns: turns,
                                    followUpSupportsImages: activeModelSupportsVision)
        }
        let landedThreadID = threadHistoryID
        if trackCompactTask, let task = tasks.last {
            compactRoundTasks[landedThreadID] = task
        }
        // Hand the round off detached and put the panel back exactly as it was,
        // except when the panel is showing this same thread (a Telegram or
        // Signal message landing in the main thread while the notch or card
        // has it open): the screen keeps the new question and answer, so the
        // round's chunks reach it (`isOnScreen`) as they do for a panel round.
        let screenHasThread = saved.threadID == landedThreadID && !saved.turns.isEmpty
        tasks = saved.tasks
        if !screenHasThread {
            turns = saved.turns
            threadHistoryID = saved.threadID
            mode = saved.mode
        }
        text = saved.text
        isAnswerPinned = saved.pinned
        askError = saved.error
        showHistory = saved.history
        highlightedHistoryIndex = saved.highlightedID.flatMap { id in
            history.firstIndex(where: { $0.id == id })
        }
        fromPromptShortcut = saved.fromPromptShortcut
        askComposeImages = saved.composeImages
        regenOverrideModel = saved.regenModel
        regenOverrideProvider = saved.regenProvider
        // Handing `text` back empty lifts a `/loop` armed on the idle prompt;
        // the borrow must leave it as it found it.
        loopIntervalMinutes = saved.loop
        return landedThreadID
    }

    // MARK: - Chat loops

    /// `ChatLoopManager` starts rounds through the ordinary chat pipeline; wire
    /// it once at launch so a restored loop can fire before the next `/loop`.
    #if DEBUG
    // TEMP memory census: which fields hold full transcripts.
    private var memCensusTimer: Timer?
    func startMemCensus() {
        guard memCensusTimer == nil else { return }
        memCensusTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeMemCensus() }
        }
        writeMemCensus()
    }
    private func writeMemCensus() {
        func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }
        func bytes(_ t: [Turn]) -> Int {
            t.reduce(0) { $0 + $1.text.utf8.count + ($1.reasoning?.utf8.count ?? 0)
                + ($1.agentLog?.reduce(0) { $0 + "\($1)".utf8.count } ?? 0) }
        }
        var lines = ["\(Date()) thread=\(short(threadHistoryID)) turns=\(turns.count)/\(bytes(turns) / 1024)KB"]
        for item in history where item.turns != nil {
            lines.append("  inline \(short(item.id)) \(item.turns!.count)/\(bytes(item.turns!) / 1024)KB")
        }
        for r in inFlightRounds { lines.append("  inflight \(short(r.threadID)) \(r.thread.count)") }
        for (id, s) in detachedThreadStores { lines.append("  detached \(short(id)) \(s.turns.count)") }
        if let p = parkedSession { lines.append("  parked \(short(p.threadHistoryID)) \(p.turns.count)/\(bytes(p.turns) / 1024)KB") }
        lines.append("  subThreadReports \(subThreadReports.count) cache=\(HistoryTurnStore.debugCount())")
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi/mem-census.log")
        let text = lines.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
    #endif

    private func bindChatLoops() {
        #if DEBUG
        startMemCensus()
        #endif
        let manager = ChatLoopManager.shared
        manager.runRound = { [weak self] threadID, prompt, round, loopID in
            self?.runChatLoopRound(threadID: threadID, prompt: prompt, round: round,
                                   loopID: loopID) != nil
        }
        manager.onRoundFailed = { [weak self] loop, failure, error, next in
            self?.reportLoopFailure(loop, failure: failure, error: error, next: next)
        }
        manager.onRecovered = { [weak self] loop in
            guard let self else { return }
            // A network failure was only a line in the task list: the user was
            // not told, so there is nothing to say about it working again.
            if self.loopNetworkFailures.removeValue(forKey: loop.threadID) != nil { return }
            self.loopsRunningAgain.insert(loop.threadID)
        }
        manager.isThreadBusy = { [weak self] id in
            self?.inFlightRounds.contains { $0.threadID == id } ?? false
        }
        manager.reportsInMainThread = { [weak self] id in
            guard let self else { return false }
            return self.history.contains(where: { $0.mainThread && $0.source == .ask })
                && !(self.history.first(where: { $0.id == id })?.mainThread ?? false)
        }
    }

    /// Enter on the Ask side with `/loop` armed. From an open thread the loop
    /// runs in that thread, beside any loop already there; from an empty prompt
    /// round one runs detached, like a torn-off window's round. Either way the
    /// loop joins the task list.
    private func startChatLoop(minutes: Int) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let openThread = !turns.isEmpty && !turns.contains(where: \.streaming)
        askComposeImages = []
        droppedFiles = []
        text = ""
        if openThread {
            bindChatLoops()
            let threadID = threadHistoryID
            let loopID = UUID()
            guard runChatLoopRound(threadID: threadID, prompt: q, round: 1, loopID: loopID,
                                   showPrompt: true) != nil else { return }
            LoopInterval.remember(minutes)
            ChatLoopManager.shared.register(id: loopID, threadID: threadID,
                                            prompt: q, minutes: minutes)
            return
        }
        beginChatLoop(prompt: q, minutes: minutes)
    }

    /// Start a loop thread whose round one runs now, detached.
    private func beginChatLoop(prompt: String, minutes: Int) {
        bindChatLoops()
        let loopID = UUID()
        guard let threadID = runChatLoopRound(threadID: nil, prompt: prompt, round: 1,
                                              loopID: loopID) else { return }
        LoopInterval.remember(minutes)
        ChatLoopManager.shared.register(id: loopID, threadID: threadID,
                                        prompt: prompt, minutes: minutes)
    }

    /// What a loop round reads first from the main conversation: what the
    /// user said there since the loop last reported, and what the loop asked
    /// the user that is still unanswered. Empty when there is neither.
    static func loopRoundPreface(_ context: MainThreadContext) -> String {
        var out = ""
        if !context.since.isEmpty {
            out += "[What the user wrote in the main conversation since your last round, not typed "
                + "into this loop. Most of it is about other things; act only on what concerns this loop:]\n"
                + context.since.map { turn in
                    guard let prior = context.answered[turn.id] else { return contextLine(turn) }
                    return contextLine(turn) + "  (answering the main conversation's line: \"\(prior)\")"
                }.joined(separator: "\n") + "\n\n"
        }
        if !context.unanswered.isEmpty {
            out += "[This loop's reports that reached the user after they last wrote; no reply yet:]\n"
                + context.unanswered.map(contextLine).joined(separator: "\n")
                + "\nIf one of them asked the user to do or decide something, do not ask again: "
                + "look for a way to do it with your own tools.\n\n"
        }
        if let first = context.recentReports.first {
            let answered = context.recentReports.filter(\.answered)
            out += "[This loop's reports in the user's main conversation over the last 7 days: "
                + "\(context.recentReports.count), the first at \(taskIndexFormatter.string(from: first.at)). "
                + "The user quoted or reacted on \(answered.count) of them"
                + (answered.last.map { "; the last one at \(taskIndexFormatter.string(from: $0.at))" } ?? "")
                + ".] When the user has answered none of them for days, say so in one line in your next "
                + "report and ask whether to change what it reports or when. You keep running unless "
                + "the user says otherwise.\n\n"
        }
        return out
    }

    /// When the loop thread's previous round began: its newest user turn,
    /// the round prompt. Nil for a thread with none.
    func previousRoundStart(_ threadID: UUID) -> Date? {
        history.first { $0.id == threadID }?.conversation
            .last { $0.role == "user" }?.sentAt
    }

    /// One loop round on the thread (`nil` for round one's new thread). The
    /// question bubble shows only on round one of a thread the loop started
    /// (or when `showPrompt`, a `/loop` typed into an open thread): in any other
    /// round it is the loop's own prompt, not something the user typed there.
    /// Runs in the panel when the thread is the one on screen, so the reader
    /// watches it arrive; detached otherwise.
    @discardableResult
    func runChatLoopRound(threadID: UUID?, prompt: String, round: Int, loopID: UUID,
                          showPrompt: Bool = false) -> UUID? {
        nextSubmitLoopRound = round
        nextSubmitLoopID = loopID
        defer { nextSubmitLoopRound = nil; nextSubmitLoopID = nil }
        let prompt = round > 1 && !showPrompt
            ? Self.loopRoundPreface(threadID.map {
                mainThreadContext(for: $0, after: previousRoundStart($0), usersOnly: true)
            } ?? .init()) + prompt
            : prompt
        if let threadID, threadHistoryID == threadID, !turns.isEmpty {
            guard !turns.contains(where: \.streaming) else { return nil }
            let saved = (text: text, images: askComposeImages, loop: loopIntervalMinutes)
            text = prompt
            askComposeImages = []
            submit(hideUserBubble: !showPrompt)
            text = saved.text
            askComposeImages = saved.images
            loopIntervalMinutes = saved.loop
            return threadID
        }
        var seed = threadID.flatMap { id in history.first { $0.id == id }?.conversation } ?? []
        // A thread the app was quit mid-round carries a turn still marked
        // streaming. That stream died with the process; left set, it makes the
        // round refuse to start and the loop end on its first tick after launch.
        for i in seed.indices where seed[i].streaming {
            seed[i].streaming = false
            seed[i].toolActivity = nil
        }
        let hide = !showPrompt && (round > 1 || !seed.isEmpty)
        return runDetachedRound(threadID: threadID ?? UUID(), seed: seed,
                                question: prompt, hideUserBubble: hide,
                                mintsMirror: false)
    }

    // MARK: - Telegram

    /// The answer turn of the latest `runDetachedRound`, read right after it.
    private var lastDetachedAnswerID: UUID?

    /// A round a channel (Telegram, Signal) started: the thread it runs on and
    /// the one answer turn the channel sends back.
    struct ChannelRound {
        let thread: UUID
        let answer: UUID
    }

    /// One message from the Notchi bot in Telegram, run detached like a loop
    /// round: it lands in Recent as its own thread (`nil` starts one) and never
    /// touches what the panel is showing. Returns the round, or nil when
    /// that thread already has a round in flight.
    @discardableResult
    func runTelegramRound(threadID: UUID?, question: String, images: [NSImage],
                          hideUserBubble: Bool = false, pin: ModelPin? = nil) -> ChannelRound? {
        runChannelRound(threadID: threadID, question: question, images: images,
                        origin: .telegram, hideUserBubble: hideUserBubble, pin: pin)
    }

    @discardableResult
    func runChannelRound(threadID: UUID?, question: String, images: [NSImage],
                         origin: HistoryItem.Origin,
                         hideUserBubble: Bool = false, pin: ModelPin? = nil) -> ChannelRound? {
        // Every channel round lands in the main thread when there is one.
        let threadID = channelThread(threadID)
        if let threadID, inFlightRounds.contains(where: { $0.threadID == threadID }) { return nil }
        var seed = threadID.flatMap { id in history.first { $0.id == id }?.conversation } ?? []
        // Same repair as `runChatLoopRound`: a turn left streaming by a quit.
        for i in seed.indices where seed[i].streaming {
            seed[i].streaming = false
            seed[i].toolActivity = nil
        }
        lastDetachedAnswerID = nil
        guard let landed = runDetachedRound(threadID: threadID ?? UUID(), seed: seed, question: question,
                                            hideUserBubble: hideUserBubble,
                                            trackCompactTask: true, pin: pin,
                                            origin: origin, images: images, mintsMirror: false),
              let answer = lastDetachedAnswerID else { return nil }
        return ChannelRound(thread: landed, answer: answer)
    }

    /// Telegram's Continue button under a cut-off answer: the same hidden
    /// instruction `continueAnswer` sends, on the thread in Recent.
    @discardableResult
    func continueTelegramAnswer(threadID: UUID, turnID: UUID) -> ChannelRound? {
        guard let h = history.firstIndex(where: { $0.id == threadID }) else { return nil }
        var thread = history[h].conversation
        guard let i = thread.firstIndex(where: { $0.id == turnID }), thread[i].interrupted,
              thread.last?.id == turnID else { return nil }
        let suffix = L("error.interrupted")
        if thread[i].text.hasSuffix(suffix) { thread[i].text.removeLast(suffix.count) }
        thread[i].interrupted = false
        history[h].turns = thread
        return runTelegramRound(threadID: threadID, question: Self.continueInstruction,
                                images: [], hideUserBubble: true)
    }

    /// Telegram's Try again under a failed answer: the failed pair leaves the
    /// thread and its question runs again, as `retryLastAsk` does in the
    /// notch.
    func retryTelegramRound(threadID: UUID) -> ChannelRound? {
        guard !inFlightRounds.contains(where: { $0.threadID == threadID }),
              let h = history.firstIndex(where: { $0.id == threadID }) else { return nil }
        var thread = history[h].conversation
        guard let question = thread.last(where: { $0.role == "user" })?.text else { return nil }
        if thread.last?.role == "assistant" { thread.removeLast() }
        if thread.last?.role == "user" { thread.removeLast() }
        if thread.isEmpty {
            history.remove(at: h)
            saveHistory()
            return runTelegramRound(threadID: nil, question: question, images: [])
        }
        history[h].turns = thread
        saveHistory()
        return runTelegramRound(threadID: threadID, question: question, images: [])
    }

    /// `/loop` from Telegram: a new loop thread whose round one runs now. Its
    /// rounds reach the chat through `TelegramBridge.mirror`, as a loop started
    /// in the notch does.
    func startTelegramLoop(prompt: String, minutes: Int) {
        beginChatLoop(prompt: prompt, minutes: minutes)
    }

    /// `/note` and `/remind` from Telegram: the same writers and Recent row as
    /// a line filed from the prompt. Returns the line to send back.
    func captureFromTelegram(_ line: String, reminder: Bool) async -> String {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return "" }
        if reminder {
            var due = RemindersService.futureDate(in: line) ?? RemindersService.recurrenceDate(in: line)
            if let d = due, d <= Date() { due = nil }
            let result: Result<String?, Error> = await withCheckedContinuation { done in
                RemindersService.createReminder(line, due: due) { done.resume(returning: $0.mapError { $0 as Error }) }
            }
            switch result {
            case .success(let link):
                persistCapture(line, source: .reminder, link: link)
                return L("feedback.addedReminders", Self.recurrenceSuffix(line: line, due: due))
            case .failure(let error):
                return (error as? LocalizedError)?.errorDescription ?? L("feedback.remindersFailed")
            }
        }
        if NoteDestination.current == .markdownFolder {
            let result: Result<String?, Error> = await withCheckedContinuation { done in
                FileNotesService.writeNote(line) { done.resume(returning: $0.mapError { $0 as Error }) }
            }
            switch result {
            case .success(let path):
                persistCapture(line, source: .note, link: path)
                return L("feedback.addedFile")
            case .failure(let error):
                return (error as? LocalizedError)?.errorDescription ?? L("feedback.fileFailed")
            }
        }
        let result: Result<String?, Error> = await withCheckedContinuation { done in
            NotesService.writeNote(line) { done.resume(returning: $0.mapError { $0 as Error }) }
        }
        switch result {
        case .success(let noteID):
            persistCapture(line, source: .note, link: noteID)
            return L("feedback.addedNotes")
        case .failure(let error):
            return (error as? LocalizedError)?.errorDescription ?? L("feedback.notesFailed")
        }
    }

    /// `/issue` from Telegram: the line goes to the operator's Discord, as
    /// `@issue` sends it. Returns the line to send back.
    func submitIssueFromTelegram(_ line: String) async -> String {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return "" }
        if ClipPrivacy.containsSecret(line) { return L("issue.secret") }
        switch await NoNoAccount.shared.sendIssue(line) {
        case .success: return L("feedback.issueSent")
        case .failure(let error): return error.message
        }
    }

    /// The agent engine, model and effort the Agent pill has armed, checked
    /// the way `startAgentRun` checks them. Nil when no agent CLI is installed.
    var telegramAgentArming: (engine: AgentEngine, model: String?, effort: AgentEffort?)? {
        let engine = agentArmedEngine.isAvailable ? agentArmedEngine : AgentEngine.available.first
        guard let engine else { return nil }
        let model = engine == agentArmedEngine && engine.modelChoices.contains { $0.id == agentModelID }
            ? agentModelID : nil
        let effort = agentEffort.flatMap {
            engine.effortChoices(forModelID: model).contains($0) ? $0 : nil
        }
        return (engine, model, effort)
    }

    /// The folder Enter on the Agent prompt runs in, when one is set.
    var telegramArmedAgentFolder: URL? { agentComposeFolder ?? lastAgentFolder }

    /// The folders the agent folder menu lists: the armed one, then recent ones.
    var telegramAgentFolders: [URL] {
        var out: [URL] = []
        for folder in [agentComposeFolder, lastAgentFolder].compactMap({ $0 }) + AgentFolderMRU.entries
        where !out.contains(where: { $0.standardizedFileURL == folder.standardizedFileURL }) {
            out.append(folder)
        }
        return Array(out.prefix(AgentFolderMRU.capacity))
    }

    /// Threads whose Telegram round was stopped with /stop; the round's
    /// cancellation path saves the partial answer for these.
    private var stoppedRounds: Set<UUID> = []

    /// Stop the Telegram round running on `threadID`. False when none is.
    func stopTelegramRound(threadID: UUID) -> Bool {
        guard inFlightRounds.contains(where: { $0.threadID == threadID }),
              let task = compactRoundTasks.removeValue(forKey: threadID) else { return false }
        stoppedRounds.insert(threadID)
        task.cancel()
        return true
    }

    /// The live transcript of the round in flight on `threadID`, or nil when
    /// none is. `TelegramBridge` reads it to stream the answer back.
    func liveThread(_ threadID: UUID) -> [Turn]? {
        inFlightRounds.last(where: { $0.threadID == threadID })?.thread
    }

    /// Enter pressed in a detached compose window (the torn-out idle prompt).
    /// Routes exactly like the notch's own prompt — the window classified its
    /// own line and hands the destination in — but keeps everything headless:
    /// Note/Remind file through the identical services (their feedback lands on
    /// the model, which the window mirrors), an armed Agent bucket spawns its
    /// run, and an Ask runs the round detached and returns the thread id so the
    /// window can become that conversation in place.
    @discardableResult
    func submitDetachedCompose(_ line: String, destination: Panel) -> UUID? {
        let q = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        if agentComposeActive {
            borrowingText(q) { submitAgent() }
            return nil
        }
        switch destination {
        case .note:
            borrowingText(q) { submitNote() }
            return nil
        case .reminder:
            borrowingText(q) { submitReminder() }
            return nil
        case .chat:
            return runDetachedRound(threadID: UUID(), seed: [], question: q)
        }
    }

    /// Run a panel submit path against a line that isn't in the panel's box:
    /// park `text`, hand the borrowed line over, then put the panel's own draft
    /// back (every one of these paths clears `text` itself on the way through).
    private func borrowingText(_ line: String, _ body: () -> Void) {
        let saved = text
        text = line
        body()
        text = saved
    }

    /// Screens whose panels have registered geometry — the merge zones a
    /// detached window tests its drag against.
    var knownDisplays: [CGDirectDisplayID] { Array(panelScreenFrames.keys) }

    /// The island's current on-screen rect (bottom-left origin screen coords).
    func islandScreenRect(on display: CGDirectDisplayID?) -> CGRect? {
        guard let display,
              let panel = panelScreenFrames[display],
              let island = islandFrames[display] else { return nil }
        return CGRect(x: panel.minX + island.minX,
                      y: panel.maxY - island.maxY,
                      width: island.width, height: island.height)
    }

    /// The resting notch's on-screen rect — the merge drop zone.
    func restingNotchScreenRect(on display: CGDirectDisplayID?) -> CGRect? {
        guard let display,
              let panel = panelScreenFrames[display],
              let top = screenTop(of: display),
              let restHeight = restHeights[display] else { return nil }
        return CGRect(x: panel.midX - Tokens.notchWidth / 2,
                      y: top - restHeight,
                      width: Tokens.notchWidth, height: restHeight)
    }

    /// Where a detached window is born: the panel's own glass body — same
    /// left/right edges, top just under the notch zone — so the tear reads as
    /// the panel itself coming off the bezel. Clamped to a usable session size
    /// (extending downward) and onto the screen.
    private func detachWindowSpawnRect() -> CGRect? {
        guard let display = activeDisplay,
              let island = islandScreenRect(on: display),
              let restHeight = restHeights[display] else { return nil }
        let minSize = CGSize(width: 560, height: 420)
        var rect = CGRect(x: island.minX,
                          y: island.minY,
                          width: island.width,
                          height: max(island.height - restHeight, 0))
        if rect.width < minSize.width {
            rect.origin.x -= (minSize.width - rect.width) / 2
            rect.size.width = minSize.width
        }
        if rect.height < minSize.height {
            rect.origin.y -= minSize.height - rect.height   // grow downward
            rect.size.height = minSize.height
        }
        if let screen = NSScreen.screens.first(where: { $0.displayID == display })?.visibleFrame {
            rect.origin.x = max(screen.minX + 8, min(rect.origin.x, screen.maxX - rect.width - 8))
            rect.origin.y = max(screen.minY + 8, min(rect.origin.y, screen.maxY - rect.height - 8))
        }
        return rect
    }

    /// In-flight date detection for the current text — superseded by every
    /// keystroke so only the read of what's actually in the box lands.
    private var dueTask: Task<Void, Never>?

    /// Recompute `detectedDue` off the main thread. `futureDate`/`recurrenceDate`
    /// run NSDataDetector + a handful of regexes; cheap per call, but synchronous
    /// in `text.didSet` they billed every keystroke to the main thread — visible
    /// jank during fast (IME) typing. Run them detached and publish back on the
    /// main actor, guarding that `text` is still the snapshot we read so a stale
    /// result can never land. Empty text resolves synchronously to nil so the hint
    /// clears instantly on delete-all.
    private func scheduleDueDetection() {
        dueTask?.cancel()
        let snapshot = text
        guard !snapshot.isEmpty else {
            detectedDue = nil
            return
        }
        dueTask = Task { [weak self] in
            let due = await Task.detached {
                RemindersService.futureDate(in: snapshot)
                    ?? RemindersService.recurrenceDate(in: snapshot)
            }.value
            guard !Task.isCancelled, let self, self.text == snapshot else { return }
            self.detectedDue = due
        }
    }

    /// The destination the user has pinned by hand — a typed `:`, Tab, or a `/`
    /// command. `nil` means Ask, the resting default; nothing reads the text to
    /// change that.
    ///
    /// It STAYS pinned. It used to be scoped to one line — cleared the moment the
    /// field emptied — so every capture bounced the pill back to Ask the instant
    /// it was filed, and a run of five notes meant re-pinning five times. A mode
    /// the user set by hand is a setting, not a gesture: it survives the submit,
    /// the panel closing, and the app quitting (`storedSubmitMode`), and only the
    /// same three doors that set it can change it back.
    @Published var manualPanelOverride: Panel? = NotchModel.startingSubmitMode

    /// The pin this launch opens with. Normally just what was stored — except on
    /// the FIRST launch after the Note/Remind → Capture merge, which resets it to
    /// Ask so the new single Capture door is read from the resting state rather
    /// than from a leftover pinned Note/Remind. Runs once.
    static var startingSubmitMode: Panel? {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: captureMergeResetKey) {
            defaults.set(true, forKey: captureMergeResetKey)
            storedSubmitMode = nil
        }
        return storedSubmitMode
    }
    private static let captureMergeResetKey = "captureMergeModeReset"

    /// The pinned destination as it survives a relaunch. Written only by the
    /// explicit doors (Tab, `/`, a typed `:`) — never by the transient nils the
    /// agent compose and image attach set on the live property, which are about
    /// this line and shouldn't rewrite what the user chose.
    static var storedSubmitMode: Panel? {
        get { (UserDefaults.standard.string(forKey: submitModeKey)).flatMap(Panel.init(rawValue:)) }
        set {
            let defaults = UserDefaults.standard
            if let newValue { defaults.set(newValue.rawValue, forKey: submitModeKey) }
            else { defaults.removeObject(forKey: submitModeKey) }
        }
    }
    private static let submitModeKey = "pinnedSubmitMode"

    /// Pin a destination through one of the explicit doors: set it live AND
    /// remember it. The one funnel, so a door can't be added later that changes
    /// the mode without making it stick.
    func pinSubmitPanel(_ panel: Panel?) {
        manualPanelOverride = panel
        Self.storedSubmitMode = panel
    }

    /// True only for Note mode entered by typing its punctuation prefix. It
    /// drives the temporary explanation beside the caret and clears when that
    /// exact first glyph is removed.
    @Published private(set) var typedNoteModeActive = false
    private var typedNoteTriggerPrefix: String?

    func activateTypedNoteMode(trigger: Character) {
        setAgentBucket(false)
        promptShortcutMode = nil
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            typedNoteTriggerPrefix = String(trigger)
            typedNoteModeActive = true
            pinSubmitPanel(.note)
        }
    }

    /// The first *future* moment the current text names (NSDataDetector, sub-ms,
    /// recomputed off `text.didSet`). This is what splits a capture between Notes
    /// and Reminders — a structural fact, not a guess, and the only thing left
    /// that reads the line at all. The same date becomes the due date
    /// `submitReminder()` files, so the split and the alarm can never disagree.
    /// It changes nothing on screen: Capture says Capture either way.
    @Published private(set) var detectedDue: Date? = nil

    /// Where pressing Enter on the *current* text will actually land. Nothing
    /// here reads the text: the destination is Ask until the USER says otherwise
    /// (a typed `:`, Tab, or a `/` command), and it stays put until they say so
    /// again. The classifier used to get a vote here and could flip the
    /// destination out from under a half-typed line; a wrong guess silently filed
    /// a question into Notes, and a right one still made the word beside the
    /// caret jitter while you typed. Guessing is not worth either.
    ///
    /// The engine itself is still around — the ⌘C clipboard hint runs on it
    /// (`senseClassify`), where an unsure read costs nothing because the user has
    /// to confirm the hint anyway.
    var effectiveSubmitPanel: Panel {
        guard turns.isEmpty else { return .chat }
        let resolved = manualPanelOverride ?? .chat
        // Capture names the BUCKET, not which of its two leaves the line lands
        // in: a captured line that names a time is filed in Reminders, everything
        // else in Notes. This is invisible — nothing in the UI switches on it —
        // it only picks which service `submitCurrent` hands the line to.
        // `/remind` is the one thing that pins a leaf, so an explicit `.reminder`
        // override (a dateless reminder) is left alone here.
        if resolved == .note, detectedDue != nil { return .reminder }
        return resolved
    }

    /// True while a typed-`:` capture line is still nothing but its trigger
    /// glyph — the one moment the little explanation beside the caret is for.
    /// The instant real text lands, that slot belongs to `captureLeaf`, which
    /// says the thing the explanation can't: where *this* line is going.
    var typedNoteHintOnly: Bool {
        guard typedNoteModeActive, let trigger = typedNoteTriggerPrefix else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == trigger
    }

    /// Which leaf of Capture the line in the box is heading for — `.note` or
    /// `.reminder` — or nil when the panel isn't capturing, or has nothing to
    /// capture yet. The split is `effectiveSubmitPanel`'s own, driven by
    /// `detectedDue` and recomputed off every keystroke; this only surfaces it.
    /// Capture used to make that call in silence, so a line naming a time filed
    /// itself into Reminders with nothing on screen having said so.
    var captureLeaf: Panel? {
        guard turns.isEmpty, !submitGoesToAgent, hasText, !typedNoteHintOnly else { return nil }
        switch effectiveSubmitPanel {
        case .chat:              return nil
        case .note, .reminder:   return effectiveSubmitPanel
        }
    }

    /// The word for `captureLeaf`, in the app's own destination vocabulary.
    var captureLeafLabel: String? {
        switch captureLeaf {
        case .note:     return L("hint.note")
        case .reminder: return L("hint.remind")
        default:        return nil
        }
    }

    /// Tab in the idle prompt: step where Enter will send the current line
    /// (Ask → Note → Remind → Ask…), overriding the classifier. Steps from
    /// whatever the *effective* destination is right now — including a prior
    /// override — so each press reads as "the next one", exactly what the cycled
    /// inline hint shows. The cycle stays INSIDE the Ask bucket: Agent is not a
    /// stop — it's the bucket pill's job (`setAgentBucket`). Keeping the
    /// heavyweight mode off an ambient navigation key is what makes mashing Tab
    /// through a wrong note/remind guess safe; a misrouted note costs nothing,
    /// a misrouted agent arm is a surprise. Tab while armed is inert: stepping
    /// off the Agent bucket is Shift-Tab's job (or the pill's Ask half).
    ///
    /// It also works on the EMPTY prompt, where there is no "current line" yet:
    /// the press arms a destination for the line about to be typed, the same pin
    /// a `/` command sets, and `idlePlaceholderKey` shows which one is armed.
    /// Since the pin only lifts when the field EMPTIES (`text.didSet`), one armed
    /// on an already-empty field survives right through the typing that follows.
    func toggleSubmitPanel() {
        // Armed on Agent, plain Tab does NOTHING. The Ask → Note → Remind cycle
        // is a *within-bucket* correction, and the agent compose isn't in that
        // bucket — a stray Tab there used to tear the whole compose down (folder,
        // chips, typed task) as a side effect of a key people mash. Leaving the
        // bucket is Shift-Tab's job (`toggleAgentBucket`) or the pill's Ask half.
        guard !agentComposeActive else { return }
        // One spring for the whole switch. The four call sites (Tab in the panel,
        // Tab in the detached window, and both ⌘-cycle paths) all called this
        // bare, so the pill's word, the pill's WIDTH, and the model chip that
        // only Ask carries each snapped to their new state in a single frame.
        // Animating here rather than at the call sites means they can't drift
        // apart again.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            typedNoteTriggerPrefix = nil
            typedNoteModeActive = false
            switch effectiveSubmitPanel {
            case .chat:              pinSubmitPanel(.note)
            case .note, .reminder:   pinSubmitPanel(nil)
            }
        }
    }

    /// Whether any local agent CLI is installed + signed in — gates the bucket
    /// pill. Cheap after the launch `warmUp()`: binary resolution is cached and
    /// the sign-in probe is a file-exists.
    var agentAvailable: Bool { !AgentEngine.available.isEmpty }

    /// The bucket pill's two taps — an idempotent "set", not a toggle, so
    /// clicking the word that's already active is a no-op instead of a surprise
    /// flip. Ask restores the lightweight bucket with the classifier back in
    /// charge (no manual override — the pill picks a bucket, not a destination
    /// within one); Agent arms the compose exactly like the folder-drop path,
    /// seeded with the remembered project folder when there is one. Arming is
    /// deliberately cheap and reversible: it only unfurls the chips row — a run
    /// still needs a folder, a typed task, and an explicit Enter.
    func setAgentBucket(_ armed: Bool) {
        if armed {
            guard !agentComposeActive else { return }
            enterAgentCompose()
        } else {
            guard agentComposeActive else { return }
            // Restore the pinned destination BEFORE Agent switches off. Otherwise
            // `effectiveSubmitPanel` renders one transient Ask frame (the live
            // override is nil while Agent is armed) and only then becomes Capture,
            // making the destination half visibly jump on the way back.
            manualPanelOverride = Self.storedSubmitMode
            exitAgentCompose()
        }
    }

    /// Shift-Tab in the idle prompt: flip the bucket between Ask and Agent — the
    /// keyboard twin of tapping the `BucketTogglePill`. Kept off the plain-Tab
    /// cycle on purpose: Tab stays inside the lightweight Ask bucket (Ask → Note
    /// → Remind), so mashing it through a wrong note/remind guess can never
    /// surprise you into arming the heavyweight agent mode — that gets its own
    /// key. A no-op that stays on Ask when no agent CLI is installed, since
    /// `setAgentBucket` → `enterAgentCompose` already guards on availability.
    func toggleAgentBucket() {
        setAgentBucket(!agentComposeActive)
    }

    // MARK: - Prompt shortcut naming

    /// Give a ready prompt shortcut an AI-generated display name, if it doesn't
    /// have one yet. Called when a prompt first settles into a ready row (the
    /// Settings editor's save path and the chat-driven create path both funnel
    /// here) — NOT while the user is still typing: a name is generated once per
    /// prompt, silently, and never overwrites an existing one. `displayName`
    /// falls back to the prompt meanwhile, so old shortcuts render fine even
    /// before their naming pass completes.
    ///
    /// The name is written straight back into the persisted store (and broadcast
    /// via `.promptShortcutsChanged`), so the `/` menu and the settings row both
    /// pick it up without a relaunch. Runs detached — naming must never block a
    /// keystroke or a submit — and tolerates every failure (no key, a dead
    /// network, a stub service) by simply leaving the shortcut unnamed.
    func ensurePromptShortcutName(_ shortcut: PromptShortcut) {
        let instruction = shortcut.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty,
              shortcut.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        else { return }
        let id = shortcut.id
        Task { [weak self] in
            guard let self else { return }
            let name: String
            do {
                name = try await NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.naming)
                ) {
                    try await self.backgroundService(self.ai).complete(prompt: """
                    Give this prompt shortcut a short, single-phrase display name for a \
                    command menu. Reply with ONLY the name — no quotes, no prefix, no \
                    explanation, under 4 words. Prompt: \(instruction)
                    """)
                }
            } catch { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’"))
            guard !trimmed.isEmpty else { return }
            var shortcuts = PromptShortcutStore.current
            guard let index = shortcuts.firstIndex(where: { $0.id == id }),
                  shortcuts[index].name == nil else { return }
            shortcuts[index].name = trimmed
            PromptShortcutStore.save(shortcuts)
            NotificationCenter.default.post(name: .promptShortcutsChanged, object: nil)
        }
    }

    // MARK: - The `/` command menu

    /// One row of the `/` menu. The menu's original four rows are *modes* — a
    /// `/` on the fresh prompt pins the next line's destination, exactly what the
    /// pill and the Tab cycle already reach. A user-defined prompt shortcut is a
    /// second kind of row with the same shape: pin it and Enter runs the input
    /// through that shortcut's instruction. Codex skills are the third kind: they
    /// arm Agent and leave their explicit `$name` invocation in the input.
    enum SlashMatch: Identifiable {
        case mode(SlashCommand)
        case shortcut(PromptShortcut)
        case skill(CodexCLIService.Skill)
        case mention(MentionCommand)

        var id: String {
            switch self {
            case .mention(let command): return "mention." + command.rawValue
            case .mode(let command): return "mode." + command.rawValue
            case .shortcut(let shortcut): return "shortcut." + shortcut.id.uuidString
            case .skill(let skill): return "skill." + skill.name
            }
        }
    }

    /// The four modes a `/` on the empty prompt can pin the next line to. The set
    /// the pill (Ask ⇄ Agent) and the Tab cycle (Ask → Note → Remind) already
    /// reach between them — this is the one surface that names all four at once,
    /// for the people who'd rather type the destination than learn two keys.
    enum SlashCommand: String, CaseIterable, Identifiable {
        case ask, capture, remind, agent, loop

        var id: String { rawValue }

        /// The destination word — the SAME string the inline ghost and the bucket
        /// pill show, so `/note` and the hint beside the caret can't disagree.
        var title: String { L("hint." + rawValue) }

        /// What the text after the slash matches on: the English command word
        /// (stable in every UI language — `/note` works on a Chinese interface),
        /// a couple of natural aliases, and the localized title, so `/记` finds
        /// 记录 too.
        var keywords: [String] {
            let base: [String]
            switch self {
            case .ask:    base = ["ask", "chat"]
            case .capture: base = ["capture", "note", "notes", "memo"]
            case .remind: base = ["remind", "reminder", "todo"]
            case .agent:  base = ["agent", "code", "task"]
            case .loop:   base = ["loop", "repeat", "every", "cron"]
            }
            return base + [title.lowercased()]
        }
    }

    /// The rows of the `@` menu. It opens and is driven exactly like the `/`
    /// menu (same card, keys and highlight); only the rows differ.
    enum MentionCommand: String, CaseIterable, Identifiable {
        /// The + menu's two rows (`pickAttachmentFiles` / `pickAttachmentFolder`).
        case files, folder
        case issue

        var id: String { rawValue }
        var title: String {
            switch self {
            case .files: return L("attach.files")
            case .folder: return L("attach.folder")
            case .issue: return L("hint.issue")
            }
        }

        /// The + menu's glyphs, on the same rows here.
        var symbol: String? {
            switch self {
            case .files: return "paperclip"
            case .folder: return "folder"
            case .issue: return nil
            }
        }

        var keywords: [String] {
            switch self {
            case .files: return ["file", "files", "photo", "image", title.lowercased()]
            case .folder: return ["folder", "directory", title.lowercased()]
            case .issue: return ["issue", "bug", "feedback", title.lowercased()]
            }
        }
    }

    /// `@issue` pinned as the current line's mode: Enter sends the line to the
    /// operator's Discord as feedback (`submitIssue`). Scoped to its line like
    /// `promptShortcutMode`: it lifts when the field empties.
    @Published var issueMode = false

    /// Which row of the `/` menu the keyboard is on. Kept pinned to the top
    /// whenever the menu is shut (`text.didSet`), so a reopened menu never
    /// inherits a stale highlight.
    @Published var slashHighlight: Int = 0

    /// Is the `/` menu on screen? Only on a FRESH prompt (with a thread up, every
    /// line is a follow-up), only while the text IS the command — a leading `/`
    /// with no whitespace after it — and only while something still matches. That
    /// last clause is what keeps a real line that happens to open with a path
    /// ("/usr/local, what lives there?") from having its keys eaten: the menu
    /// drops away the moment the query stops naming a mode.
    var slashMenuOpen: Bool {
        // `@` also works on a follow-up: attaching a file is not a mode switch.
        guard text.hasPrefix("@") || (turns.isEmpty && text.hasPrefix("/")) else { return false }
        guard !text.dropFirst().contains(where: { $0.isWhitespace || $0.isNewline })
        else { return false }
        return !slashMatches.isEmpty
    }

    /// The rows the current query leaves standing: the four modes (in the enum's
    /// declared order so the list never reshuffles under the highlight as you
    /// type), then every *ready* prompt shortcut and enabled Codex skill after
    /// them. A bare `/` matches all of them. Agent is offered only when a local
    /// agent CLI is actually installed — the same gate the bucket pill runs on.
    /// Prompt shortcuts match on name and prompt; skills match on invocation and
    /// display name.
    var slashMatches: [SlashMatch] {
        if text.hasPrefix("@") {
            let query = String(text.dropFirst()).lowercased()
            return MentionCommand.allCases.compactMap { command in
                guard command != .issue || turns.isEmpty else { return nil }
                guard query.isEmpty || command.keywords.contains(where: { $0.hasPrefix(query) })
                else { return nil }
                return .mention(command)
            }
        }
        let query = text.hasPrefix("/") ? String(text.dropFirst()).lowercased() : ""
        let modes: [SlashMatch] = SlashCommand.allCases.compactMap { command in
            guard command != .agent || agentAvailable else { return nil }
            guard query.isEmpty || command.keywords.contains(where: { $0.hasPrefix(query) })
            else { return nil }
            return .mode(command)
        }
        let shortcuts: [SlashMatch] = PromptShortcutStore.current.compactMap { shortcut in
            guard shortcut.isReady else { return nil }
            guard query.isEmpty
                  || shortcut.name?.lowercased().hasPrefix(query) == true
                  || shortcut.prompt.lowercased().hasPrefix(query) else { return nil }
            return .shortcut(shortcut)
        }
        let skills: [SlashMatch] = agentSkills.compactMap { skill in
            guard AgentEngine.codex.isAvailable else { return nil }
            guard query.isEmpty
                    || skill.name.lowercased().hasPrefix(query)
                    || skill.displayName.lowercased().hasPrefix(query) else { return nil }
            return .skill(skill)
        }
        return modes + shortcuts + skills
    }

    /// Refresh on every fresh `/` so installing or editing a skill does not need an
    /// app relaunch. Repeated keystrokes share the same in-flight request.
    private func refreshAgentSkills(forceReload: Bool = false) {
        guard agentSkillsTask == nil else { return }
        let cwd = (agentComposeFolder ?? lastAgentFolder
                   ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)).path
        agentSkillsTask = Task { [weak self] in
            let loaded = await CodexCLIService.loadSkills(cwd: cwd,
                                                          forceReload: forceReload)
            guard !Task.isCancelled, let self else { return }
            // A transient app-server failure must not blank a previously good
            // menu. A successful Codex list always includes system skills, so an
            // empty response is safely treated as failure once we have a cache.
            if !loaded.isEmpty || self.agentSkills.isEmpty {
                self.agentSkills = loaded
            }
            self.agentSkillsTask = nil
            if self.slashHighlight >= self.slashMatches.count {
                self.slashHighlight = max(self.slashMatches.count - 1, 0)
            }
        }
    }

    /// ↓ / ↑ inside the menu, wrapping at both ends so the rows are a ring.
    /// Returns whether the key was consumed — `false` with no menu open, which is
    /// what lets ↑/↓ fall through to history recall exactly as before.
    func slashMenuStep(_ delta: Int) -> Bool {
        guard slashMenuOpen else { return false }
        let count = slashMatches.count
        guard count > 0 else { return false }
        slashHighlight = ((slashHighlight + delta) % count + count) % count
        MenuHoverScope.keyboardMoved()
        return true
    }

    /// Enter / Tab on an open menu: apply the highlighted row instead of sending
    /// "/no" off to the AI.
    func confirmSlashCommand() -> Bool {
        guard slashMenuOpen else { return false }
        let matches = slashMatches
        guard matches.indices.contains(slashHighlight) else { return false }
        applySlashCommand(matches[slashHighlight])
        return true
    }

    /// The interval chip's "Don't loop" — lifts `/loop` and keeps the prompt.
    func clearLoop() {
        loopIntervalMinutes = nil
        showLoopIntervalPicker = false
    }

    /// Esc on an open menu: drop the command word, and the menu with it, back to
    /// the blank prompt — one step out, not a panel close.
    func dismissSlashMenu() -> Bool {
        guard slashMenuOpen else { return false }
        text = ""
        return true
    }

    /// A prompt shortcut pinned as the current line's mode. When set, Enter on
    /// the idle prompt runs the input through that shortcut's instruction instead
    /// of the ordinary Ask/Note/Remind routing — the shortcut behaves as a named,
    /// switchable mode. Scope mirrors `manualPanelOverride`: it lifts the moment
    /// the field empties (submit, delete-all, close), so every fresh line starts
    /// on the classifier again.
    @Published var promptShortcutMode: PromptShortcut? = nil

    /// Pin where the next line goes, without clearing the field. The `/` menu
    /// and the unified-thread mode word both land here.
    func applyComposeMode(_ command: SlashCommand) {
        issueMode = false
        typedNoteTriggerPrefix = nil
        typedNoteModeActive = false
        switch command {
        case .ask:
            setAgentBucket(false)
            promptShortcutMode = nil
            pinSubmitPanel(nil)
        case .capture:
            setAgentBucket(false)
            promptShortcutMode = nil
            pinSubmitPanel(.note)
        case .remind:
            setAgentBucket(false)
            promptShortcutMode = nil
            pinSubmitPanel(.reminder)
        case .agent:
            promptShortcutMode = nil
            manualPanelOverride = nil
            setAgentBucket(true)
        case .loop:
            // A loop rides whichever side is up — Agent stays Agent, anything
            // else is an Ask. All it adds is the interval chip, set to the
            // last interval used. Tapping the chip opens the card; typing
            // `/loop` does not.
            promptShortcutMode = nil
            if !agentComposeActive { pinSubmitPanel(nil) }
            loopIntervalMinutes = LoopInterval.lastMinutes
            showLoopIntervalPicker = false
        }
    }

    /// Land on a row. Clear the command word FIRST (the field is now empty and
    /// ready for the real line), then pin where Enter will send it — that order
    /// matters, since emptying the field is exactly what clears
    /// `manualPanelOverride` and `promptShortcutMode`. The pin then behaves like
    /// a Tab override that was pressed a keystroke early: it holds through the
    /// whole line and lifts on submit. Note/Remind announce themselves through
    /// the prompt's placeholder until there's text for the inline ghost to trail;
    /// Agent flips the pill; a prompt shortcut names itself in the hint; a skill
    /// arms Codex Agent — keeping the armed model — and leaves its explicit
    /// invocation ready to extend.
    func applySlashCommand(_ match: SlashMatch) {
        text = ""
        slashHighlight = 0
        issueMode = false
        switch match {
        case .mention(.files):
            pickAttachmentFiles()
        case .mention(.folder):
            pickAttachmentFolder()
        case .mention(.issue):
            setAgentBucket(false)
            promptShortcutMode = nil
            loopIntervalMinutes = nil
            manualPanelOverride = nil
            issueMode = true
        case .mode(let command):
            applyComposeMode(command)
        case .shortcut(let shortcut):
            setAgentBucket(false)
            manualPanelOverride = nil
            promptShortcutMode = shortcut
        case .skill(let skill):
            promptShortcutMode = nil
            manualPanelOverride = nil
            setAgentBucket(true)
            armCodexForSkill()
            text = "$\(skill.name) "
        }
    }

    /// A skill has to run on Codex — the list comes from Codex's app-server and
    /// `$name` is its invocation syntax — so picking one arms Codex. What it must
    /// NOT do is cost the user their model: this used to blank `agentModelID`
    /// unconditionally, which dropped the chip from "GPT-5.2 high" to a bare
    /// "Codex high" AND persisted that loss to the remembered pick. Already on
    /// Codex, nothing moves. Coming from another engine, the armed model belongs
    /// to that engine, so it can't carry over — restore Codex's own last-used
    /// pick instead of falling to the CLI default.
    private func armCodexForSkill() {
        guard agentArmedEngine != .codex else { return }
        if let id = AgentModelMRU.entries(for: .codex).first?.model,
           let choice = AgentEngine.codex.modelChoices.first(where: { $0.id == id }) {
            selectAgentModel(choice)
        } else {
            agentArmedEngine = .codex
            agentModelID = nil
        }
    }

    /// The idle prompt's placeholder key. A mode pinned by `/` (or by Tab on a
    /// line since deleted) has nothing else to show on an empty field — the
    /// inline ghost only exists beside typed glyphs — so the placeholder carries
    /// it: "Write a note…", "Remind me to…". A pinned prompt shortcut shows its
    /// name in place of the key. Agent compose keeps its own.
    var idlePlaceholderKey: String {
        if LicenseLock.isLocked { return "license.locked.title" }
        if issueMode { return "issue.placeholder" }
        if loopIntervalMinutes != nil { return "loop.placeholder" }
        if agentComposeActive { return "agent.placeholder" }
        if let shortcut = promptShortcutMode { return shortcut.displayName }
        switch manualPanelOverride {
        case .note:     return "note.placeholder"
        case .reminder: return "remind.placeholder"
        default:        return "input.placeholder"
        }
    }

    /// True when Enter on the current input goes to an agent CLI: an armed
    /// compose on the idle prompt, or a follow-up on an agent thread whose
    /// session is resumable (`submit` hands that line to `continueAgentThread`).
    /// With a thread on screen the THREAD decides — an ask thread's follow-up
    /// goes to the chat model even while the Agent bucket sits armed underneath,
    /// and an agent thread's goes to its agent regardless of the bucket. The
    /// ghost hint, its colours, and `submitCurrent` all read this one switch, so
    /// the word beside the caret can never disagree with where the line lands.
    var submitGoesToAgent: Bool {
        if !turns.isEmpty { return agentThreadContinuation != nil }
        return agentComposeActive
    }

    /// The word in the inline hint — the destination spelled out: "Note" when this
    /// line will be saved to Apple Notes, "Remind" when it'll be filed in Apple
    /// Reminders, "Ask" when it'll go to the AI. Flips live with the classifier as
    /// the text crosses intents, so the hint beside the caret literally says where
    /// Enter sends the line.
    var submitLabel: String {
        // Agent-bound input (armed compose, or an agent thread's follow-up)
        // owns the hint: Enter sends the line to the agent CLI.
        if submitGoesToAgent { return L("hint.agent") }
        if issueMode && turns.isEmpty { return L("hint.issue") }
        switch effectiveSubmitPanel {
        case .chat:              return L("hint.ask")
        // Note and Remind are ONE destination wearing two faces: the word is the
        // same "Capture" for both, and which leaf it lands in rides the dimmer
        // suffix (`submitLabelSuffix`). Two peer words with two marks read as two
        // modes to choose between — which is the choice the date detector already
        // makes for you.
        case .note, .reminder:   return L("hint.capture")
        }
    }

    /// The dimmer trailing detail rendered after `submitLabel` — the Remind
    /// recurrence ("Remind · Daily"), or nothing for Ask/Note. Ask deliberately
    /// carries no model name here: the model is already named in the pill row
    /// below the field, and repeating it in the ghost read as clutter. Kept
    /// separate from the destination word so the inline hint can paint it a shade
    /// lighter than the word: the word answers "where does Enter send this", the
    /// suffix is the softer footnote "…how often".
    var submitLabelSuffix: String {
        // The agent hint names the runner, not a chat model: "Agent Codex" /
        // "Agent Claude" — the thread's own engine on a follow-up, the armed
        // one in a compose.
        if submitGoesToAgent {
            return " " + (agentThreadContinuation ?? agentArmedEngine).displayName
        }
        switch effectiveSubmitPanel {
        case .chat:     return ""
        case .note:     return ""
        case .reminder: return submitHintSuffix
        }
    }

    /// The handful of rounds that already name their own job: a translation that
    /// says "Whispering…" is hiding what it is plainly doing. These are the verbs
    /// people fire at a selection — the prompt-shortcut work — so the wait word
    /// says the work instead of a mood, pinned for the whole round (no rotation).
    ///
    /// Cues are imperative verbs in the languages the app ships in (EN / 简 / 繁 /
    /// 日 / 한 / ES), matched anywhere in the line: the instruction can sit either
    /// side of the quoted text ("翻译一下：…", "… translate to Japanese"). Verbs
    /// only, on purpose — a question *about* a translation ("who did the best
    /// translation of Dante") keeps the mood rotation. Order is priority, so
    /// "translate and summarize this" reads "Translating…".
    ///
    /// Deliberately NOT here: write / draft / plan / brainstorm and the rest of
    /// the generation asks. Those are the ordinary conversation, and pinning every
    /// one of them to a literal verb would retire the mood words entirely.
    static let taskWords: [(word: String, orb: OrbState, cues: [String])] = [
        ("Translating...", .connecting, [
            "translate", "translating",
            "翻译", "翻譯", "译成", "譯成", "译为", "譯為", "转译", "轉譯",
            "翻訳", "번역",
            "traduce", "tradúce", "traducir", "traduzca",
        ]),
        // "summar" on purpose: covers summarize / summarise / summary / summaries
        // in one cue. Spanish keeps the verb forms only — bare "resume" is the
        // English noun ("review my resume"), which is not a summary request.
        ("Summarizing...", .composing, [
            "summar", "tl;dr", "tldr", "recap",
            "总结", "總結", "摘要", "概括", "归纳", "歸納",
            "要約", "요약",
            "resumir", "resumen",
        ]),
        ("Proofreading...", .composing, [
            "proofread", "typos",
            "校对", "校對", "校正", "纠错", "糾錯", "错别字", "錯別字",
            "誤字", "교정",
            "corrige los errores",
        ]),
        ("Rewriting...", .composing, [
            "rewrite", "reword", "rephrase", "paraphrase",
            "改写", "改寫", "重写", "重寫", "润色", "潤色", "改一下措辞",
            "書き直", "다시 써",
            "reescribe", "reescribir", "reformula",
        ]),
        ("Explaining...", .composing, [
            "explain", "eli5",
            "解释", "解釋", "讲解", "講解", "说明一下", "說明一下",
            "解説", "설명",
            "explica", "explique",
        ]),
    ]

    /// The pinned wait word for this question, or nil when it's an ordinary round
    /// that should roll a mood word.
    static func taskStyle(for question: String) -> (word: String, orb: OrbState)? {
        let q = question.lowercased()
        guard let match = taskWords.first(where: { entry in entry.cues.contains { q.contains($0) } })
        else { return nil }
        return (match.word, match.orb)
    }

    /// Text-only convenience for compact shortcut presentation, which shares
    /// the same task classifier but does not render an orb itself.
    static func taskWord(for question: String) -> String? {
        taskStyle(for: question)?.word
    }

    /// A search request is already knowable from the user's own words before the
    /// provider emits its first stream event. Pull out a short topic locally so
    /// the opening wait can say what is about to happen instead of showing a
    /// random mood word for several seconds.
    private static func initialSearchTopic(for question: String) -> String? {
        var candidate = question.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip conversational lead-ins first, then require an imperative search
        // prefix. Anchoring the intent keeps questions *about* search from being
        // mislabeled as an imminent web search.
        let politePrefixes = [
            "麻烦帮我", "麻煩幫我", "请帮我", "請幫我", "帮我", "幫我", "请", "請",
            "please ", "por favor ", "s’il vous plaît ", "s'il vous plaît ",
        ]
        var removedLeadIn = true
        while removedLeadIn {
            removedLeadIn = false
            for prefix in politePrefixes where candidate.lowercased().hasPrefix(prefix.lowercased()) {
                candidate.removeFirst(prefix.count)
                candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                removedLeadIn = true
                break
            }
        }

        let searchPrefixes = [
            "联网搜索一下", "聯網搜尋一下", "上网查一下", "上網查一下",
            "搜索一下", "搜尋一下", "搜一下", "查一下", "查下", "查询", "查詢", "搜索", "搜尋",
            "search for ", "search ", "look up ", "find the latest ", "find latest ",
            "検索して", "調べて", "검색해 줘", "검색해줘", "검색해", "찾아봐",
            "rechercher ", "recherche ", "chercher ", "cherche ", "buscar ", "busca ",
        ]
        guard let prefix = searchPrefixes.first(where: {
            candidate.lowercased().hasPrefix($0.lowercased())
        }) else { return nil }

        candidate.removeFirst(prefix.count)
        candidate = candidate.trimmingCharacters(in:
            CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：,，")))
        // A trailing instruction ("只列三条", "summarize it") is not part of the
        // search topic. The first clause is the most legible truthful label.
        if let cut = candidate.firstIndex(where: { ",，;；\n".contains($0) }) {
            candidate = String(candidate[..<cut])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !candidate.isEmpty else { return nil }
        let limit = 24
        if candidate.count > limit {
            candidate = String(candidate.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return candidate
    }

    /// Non-nil while this round's wait word is pinned to a task word (see
    /// `taskWords`) — the reroll returns it unchanged and the rotation timer
    /// never starts. Cleared when the round ends.
    private var pinnedThinkingWord: String? = nil
    /// Semantic orb paired with the pinned task word. Translation connects
    /// languages; the other literal task labels retain the composing ribbon.
    private var pinnedThinkingOrb: OrbState = .composing

    /// The wait word when no tool is running: the round's task word
    /// ("Translating…") or "Thinking…". Set at the start of each answer. The UI
    /// reads `thinkingStatus`, which decides between this word and a live
    /// tool-activity line so the two can never both show at once.
    @Published private var thinkingWord: String = L("agent.activity.thinking")

    /// A live tool-activity line ("Searching the web…", "Reading the results…") when a
    /// tool is running, else nil. Set by the harness via `updateActivity`.
    @Published private var thinkingActivity: String? = nil

    /// The thinking orb's mode riding the live activity line — set by the SAME
    /// harness call that sets the label (the harness knows which tool it just
    /// launched; see `AgentHarness.orbState(for:)`), so the orb is never guessed
    /// back out of a localized string. Meaningful only while `thinkingActivity`
    /// is non-nil; the exposure below falls back to the calm thinking ribbon.
    @Published private var thinkingActivityOrb: OrbState = .composing

    /// What the wait line's orb should wear right now: the activity's semantic
    /// mode while a tool runs, else the pinned task's own mode. Ordinary mood
    /// words and bare waits keep the reference "Thinking…." ribbon.
    var thinkingOrbState: OrbState {
        thinkingActivity != nil ? thinkingActivityOrb : pinnedThinkingOrb
    }

    /// When the current round's pre-stream wait began — the anchor for the quiet
    /// "· 12s" elapsed suffix on the wait line (see `WaitElapsedSuffix`). Set when
    /// the wait starts, cleared when the first token lands or the round ends, so
    /// the timer can never tick over a streaming answer.
    @Published private(set) var thinkingStartedAt: Date? = nil

    /// Latched true the first time a tool runs this round. Before any tool, the wait is
    /// the bare three dots (no word). Once the round has touched a tool, it stays in
    /// "word mode" for the rest of the wait — the activity line while a tool runs, then
    /// the rotating mood word through the compose gap. Reset at the start of each round.
    @Published private var hasUsedToolThisRound = false

    /// The single source of truth for the pre-stream status line beside the dots:
    ///   • before any tool runs → empty (the wait is pure dots, no word);
    ///   • while a tool runs     → the live activity line ("Searching the web…");
    ///   • after a tool, no tool currently running → the rotating mood word.
    /// One value, so a word and an activity line can never show at once.
    var thinkingStatus: String {
        if let thinkingActivity { return thinkingActivity }
        return hasUsedToolThisRound ? thinkingWord : ""
    }

    /// The live tool-activity line on its own, exposed read-only so the streaming
    /// turn can render it as an INDEPENDENT row (under the growing answer — see
    /// `AssistantTurnView.showActivityRow`) rather than folding it into the
    /// dots/answer cross-fade. Non-nil exactly while a tool is running ("Searching
    /// the web…", "Reading the results…"); nil otherwise. Kept separate from
    /// `thinkingStatus` because the activity line must stay visible even after the
    /// model has emitted a preface — sharing the dots' `hasText` gate is what hid
    /// it mid-search.
    var currentActivity: String? { thinkingActivity }

    /// The rotating mood word on its own (no activity merged in), exposed read-only
    /// so `AssistantTurnView`'s wait row shows *only* the mood word — never the
    /// activity label, which has its own row.
    var currentThinkingWord: String { thinkingWord }

    /// Pick a fresh thinking word, avoiding an immediate repeat. A pinned task word
    /// wins outright — the round says what it's doing and never drifts off it.
    private func rerollThinkingWord(for answerID: UUID? = nil) {
        if let pinnedThinkingWord {
            thinkingWord = pinnedThinkingWord
            if let answerID { mirrorThinkingWord(for: answerID) }
            return
        }
        // The wait says what is happening. Rotating mood words ("Gazing…") were
        // dropped on 2026-11-27: they hid what a long agent round was doing.
        thinkingWord = L("agent.activity.thinking")
        if let answerID { mirrorThinkingWord(for: answerID) }
    }

    /// Slowly rotates the mood word while the pre-stream wait is on screen, so a long
    /// search/compose round (10s+ across several tool rounds) breathes instead of
    /// freezing on one word. Scheduled in `.common` mode so it keeps firing during the
    /// panel's animations/tracking. Started when `.load` begins, stopped the moment the
    /// first token lands or the round ends.
    private var thinkingWordTimer: Timer? = nil

    /// `question` is the line this round is answering: a task-shaped one (translate,
    /// summarize, …) pins the wait word to that job instead of rolling a mood word.
    func startThinkingWordRotation(for question: String = "", answerID: UUID) {
        thinkingWordTimer?.invalidate()
        thinkingActivity = nil
        thinkingStartedAt = Date()
        // Each round starts in pure-dots mode; only a tool flips it into word mode.
        hasUsedToolThisRound = false
        if let taskStyle = Self.taskStyle(for: question) {
            pinnedThinkingWord = taskStyle.word
            pinnedThinkingOrb = taskStyle.orb
        } else {
            pinnedThinkingWord = nil
            pinnedThinkingOrb = .composing
        }
        rerollThinkingWord(for: answerID)
        mirrorThinkingState(for: answerID)
        // The word is fixed for the round: a literal task word or "Thinking…".
        thinkingWordTimer = nil
    }

    func stopThinkingWordRotation(for answerID: UUID) {
        clearRuntimeThinkingState(for: answerID)
        guard thinkingAnswerID == answerID else { return }
        thinkingWordTimer?.invalidate()
        thinkingWordTimer = nil
        thinkingActivity = nil
        thinkingStartedAt = nil
        hasUsedToolThisRound = false
        pinnedThinkingWord = nil
        pinnedThinkingOrb = .composing
        thinking = false
        thinkingAnswerID = nil
    }

    /// The first-token freeze: stop the mood-word rotation (the pre-stream wait
    /// is over) but leave `thinkingActivity` and the elapsed clock ALONE. This is
    /// what the reveal flush calls — it fires on every flush, which can happen
    /// while a tool from the same round is still running (the model spoke a
    /// preface before searching), and clearing the activity there is exactly what
    /// used to kill the "Searching the web…" line the moment any text landed.
    /// Terminal paths (finish/error/stop) use `stopThinkingWordRotation(for:)`, which
    /// clears everything.
    func freezeThinkingWord(for answerID: UUID) {
        guard thinkingAnswerID == answerID else { return }
        thinkingWordTimer?.invalidate()
        thinkingWordTimer = nil
    }

    /// Funnel the harness's activity label into the single `thinkingStatus` value. A
    /// non-nil label means a tool is running — which also latches the round into "word
    /// mode" so that after the tool clears, the wait shows the mood word (not back to
    /// bare dots). `nil` clears the live line, falling back to the mood word.
    func setThinkingActivity(_ label: String?, orb: OrbState = .composing, for answerID: UUID? = nil) {
        if let answerID, answerID != thinkingAnswerID {
            updateRuntimeTurn(answerID) { turn in
                turn.toolActivity = label
                turn.thinkingOrbState = label == nil ? .composing : orb
            }
            return
        }
        if label != nil { hasUsedToolThisRound = true }
        thinkingActivity = label
        thinkingActivityOrb = orb
        if let targetID = answerID ?? thinkingAnswerID {
            mirrorThinkingState(for: targetID)
        }
    }

    /// Copy the panel's live wait state onto the answer turn itself. The turn is
    /// the unit mirrored into a detached window, so both surfaces consume the
    /// same values instead of the window inventing its own fallback state.
    private func mirrorThinkingState(for answerID: UUID) {
        updateRuntimeTurn(answerID) { turn in
            turn.thinkingWord = thinkingWord
            turn.toolActivity = thinkingActivity
            turn.thinkingOrbState = thinkingOrbState
            turn.thinkingStartedAt = thinkingStartedAt
            if turn.lastProgressAt == nil { turn.lastProgressAt = thinkingStartedAt }
        }
    }

    /// Word rotation must not overwrite a detached tool's semantic orb. The
    /// detached harness mirrors that orb directly; only the word changes on this
    /// timer tick.
    private func mirrorThinkingWord(for answerID: UUID) {
        updateRuntimeTurn(answerID) { $0.thinkingWord = thinkingWord }
    }

    /// Record real forward progress (tool event, sources, reasoning, or output
    /// text) so the wait row knows the round is alive and does not surface the
    /// stalled-stop escape hatch prematurely.
    private func markRoundProgress(for answerID: UUID) {
        let now = Date()
        updateRuntimeTurn(answerID) { turn in
            turn.lastProgressAt = now
        }
    }

    private func clearRuntimeThinkingState(for answerID: UUID) {
        updateRuntimeTurn(answerID) { turn in
            turn.thinkingStartedAt = nil
            turn.lastProgressAt = nil
            turn.pendingQuestion = nil
        }
    }

    /// Mutate runtime-only presentation state everywhere this answer may live:
    /// the panel, its in-flight snapshot, and the detached window mirror.
    private func updateRuntimeTurn(_ answerID: UUID,
                                   _ update: (inout Turn) -> Void) {
        if let i = turns.firstIndex(where: { $0.id == answerID }) {
            update(&turns[i])
        }
        guard let roundIndex = inFlightRounds.firstIndex(where: { $0.answerID == answerID }),
              let turnIndex = inFlightRounds[roundIndex].thread.firstIndex(where: {
                  $0.id == answerID
              }) else { return }
        update(&inFlightRounds[roundIndex].thread[turnIndex])
        let round = inFlightRounds[roundIndex]
        detachedThreadStores[round.threadID]?.turns = round.thread
    }

    // MARK: - Natural-language app settings

    /// At most one settings write runs per round. Models are instructed to
    /// batch, but this runtime gate keeps a malformed multi-call turn from
    /// racing two writes.
    private var settingsWriteAnswers: Set<UUID> = []

    /// Entry point injected into `ManageAppSettingsTool` for this answer round.
    /// Listing is generated live from `SettingsRegistry`; updates apply at once.
    func handleAppSettingsRequest(answerID: UUID,
                                  request: AppSettingsRequest) async throws -> String {
        if request.action == .list { return SettingsRegistry.snapshot(in: self) }
        if request.action == .shortcuts { return appShortcutSnapshot() }
        if request.action == .open {
            guard let requested = request.section,
                  let section = AppSettingsSection.parse(requested) else {
                return "Error: section must be \(AppSettingsSection.allTokens.joined(separator: ", "))."
            }
            openAppSettingsSection(section)
            return "Opened the \(section.rawValue) settings page so the user can review the available choices."
        }

        guard settingsWriteAnswers.insert(answerID).inserted else {
            return "Error: another settings update is already running in this answer. Combine all requested changes into one manage_app_settings call."
        }
        defer { settingsWriteAnswers.remove(answerID) }

        return try SettingsRegistry.applyBatch(request.changes, in: self)
    }

    // MARK: - Loops (manage_loop)

    /// Entry point injected into `ManageLoopTool` for this answer round.
    /// `threadID` is the thread the question was asked on, so `list` can mark it.
    /// Starting a loop and shortening one's interval wait on the same in-answer
    /// Confirm card as a settings change; listing and stopping do not.
    func handleLoopRequest(answerID: UUID, threadID: UUID,
                           request: LoopRequest) async throws -> String {
        defer {
            // The loop's thread takes the grant its rounds are held to.
            if request.action == .start, let id = threadRoutes[answerID]?.target ?? Optional(threadID) {
                TaskGrantStore.shared.set(thread: id, allow: [],
                                          userWords: userWords(beforeAnswer: answerID))
            }
        }
        // A loop runs in a sub-thread. A round on the main thread that starts
        // one without having picked a sub-thread gets a new one, and the
        // round moves there with it.
        if request.action == .start, threadRoutes[answerID] == nil,
           isMainThreadForRouting(threadID) {
            threadRoutes[answerID] = ThreadRoute(target: UUID(), title: "", isNew: true)
        }
        let threadID = threadRoutes[answerID]?.target ?? threadID
        let manager = ChatLoopManager.shared
        switch request.action {
        case .list:
            let shown = manager.loops.filter { $0.active || !$0.dismissed }
            guard !shown.isEmpty else { return "The user has no Ask loops." }
            return shown.map { loop in
                var line = "id \(loop.id.uuidString) · every \(LoopInterval.short(loop.intervalMinutes))"
                    + " · \(loop.rounds) rounds so far"
                if !loop.active {
                    line += " · stopped"
                } else if loop.isRunning {
                    line += " · a round is running"
                } else if let next = loop.nextRoundAt {
                    line += " · next round in \(LoopInterval.countdown(next.timeIntervalSinceNow))"
                }
                if loop.threadID == threadID { line += " · this thread" }
                if loop.endReason == .pausedByNotchi {
                    line += " · paused by you on the user's words \"\(loop.endNote ?? "")\""
                }
                line += "\n  prompt: " + String(loop.prompt.prefix(200))
                for (i, rule) in loop.rules.enumerated() {
                    line += "\n  rule \(i + 1): " + rule.text
                }
                return line
            }.joined(separator: "\n")

        case .start:
            guard let prompt = request.prompt, let minutes = request.minutes else {
                return "Error: action=start needs prompt and interval_minutes."
            }
            guard prompt.count <= 4000 else {
                return "Error: the prompt is too long. Keep it under 4000 characters."
            }
            // The loop's rounds answer in the thread it was asked in, beside
            // any other loop already there.
            let loopID = UUID()
            let span = (request.weekdaysOnly ? " on weekdays" : "")
                + (request.endsOn.map { ", through \(Self.captureDueDescription($0))" } ?? ", until the user stops it")
            bindChatLoops()
            LoopInterval.remember(minutes)
            if let first = request.firstRunAt {
                manager.register(id: loopID, threadID: threadID, prompt: prompt, minutes: minutes,
                                 firstRoundAt: first, endsAt: request.endsOn,
                                 weekdaysOnly: request.weekdaysOnly)
                return "Started. Round one runs at \(Self.captureDueDescription(first)) in this "
                    + "thread; then every \(LoopInterval.short(minutes))\(span), while "
                    + "Notchi is open. The user can stop it from the task list."
            }
            manager.registerAfterCurrentRound(id: loopID, threadID: threadID, prompt: prompt,
                                              minutes: minutes,
                                              endsAt: request.endsOn,
                                              weekdaysOnly: request.weekdaysOnly)
            return "Started. Round one runs in this thread as soon as this answer ends; "
                + "then every \(LoopInterval.short(minutes))\(span). The user can stop it "
                + "from the task list."

        case .stop, .resume, .delete, .setInterval, .update, .amend:
            let matches = manager.loops.filter {
                $0.id.uuidString.lowercased().hasPrefix(request.loopID?.lowercased() ?? "-")
            }
            guard matches.count == 1, let loop = matches.first else {
                return matches.isEmpty
                    ? "Error: no loop has that id. Call action=list."
                    : "Error: that id matches more than one loop. Give the full id."
            }
            if request.action == .delete {
                return "Error: only the user deletes a loop, from the task list. "
                    + "To change how it works use amend; to halt it use stop."
            }
            if request.action == .amend {
                guard let rule = request.rule else { return "Error: action=amend needs rule." }
                guard rule.count <= 600 else { return "Error: keep the rule under 600 characters." }
                let words = userWords(beforeAnswer: answerID)
                guard manager.amend(loop.id, rule: rule, userWords: words,
                                    replacing: request.ruleIndex.map { $0 - 1 }) else {
                    return "Error: that loop has no rule \(request.ruleIndex ?? 0). Call action=list."
                }
                return "Rule saved. Every later round follows it; the loop, its thread and its "
                    + "rounds are unchanged" + (loop.active ? "." : ". The loop is still off.")
            }
            if request.action == .resume {
                guard !loop.active else { return "That loop is already running." }
                bindChatLoops()
                if request.runNow {
                    manager.resume(loop.id)
                    return "Resumed. Running a round now; then every \(LoopInterval.short(loop.intervalMinutes))."
                }
                manager.unpause(loop.id)
                if let next = manager.loop(for: loop.id)?.nextRoundAt {
                    return "Resumed. Next round at \(Self.captureDueDescription(next)) (in \(LoopInterval.countdown(next.timeIntervalSinceNow))); then every \(LoopInterval.short(loop.intervalMinutes))."
                }
                return "Resumed. Every \(LoopInterval.short(loop.intervalMinutes))."
            }
            guard loop.active else { return "That loop is already off." }
            if request.action == .stop {
                manager.pauseByNotchi(loop.id, userWords: userWords(beforeAnswer: answerID))
                return "Paused. A round already running finishes; no further round starts until "
                    + "the user turns it back on. Its card and a banner show the user which of "
                    + "their words you acted on. Tell the user it is paused, not deleted."
            }
            if request.action == .update {
                var done: [String] = []
                if let prompt = request.prompt, !prompt.isEmpty {
                    guard prompt.count <= 4000 else {
                        return "Error: the prompt is too long. Keep it under 4000 characters."
                    }
                    manager.setPrompt(loop.id, prompt: prompt)
                    done.append("its next round runs the new prompt")
                }
                return "Updated. Same loop and thread; " + done.joined(separator: "; ") + "."
            }
            guard let minutes = request.minutes else {
                return "Error: action=set_interval needs interval_minutes."
            }
            manager.setInterval(loop.id, minutes: minutes)
            return "The loop now runs every \(LoopInterval.short(minutes))."
        }
    }

    // MARK: - Notes & reminders (create_note / create_reminder)

    /// Entry point injected into `CreateNoteTool` / `CreateReminderTool` for this
    /// answer round. Both are written at once, with no Confirm card, like a typed
    /// `:` capture. Either write goes through the same services — and the same
    /// Recent row — as a hand-typed capture, so a note filed from chat is
    /// indistinguishable from one jotted into the notch.
    func handleCaptureRequest(answerID: UUID, request: CaptureRequest) async -> String {
        let line = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return "Error: there was no text to save." }
        guard line.count <= 4000 else {
            return "Error: that is too long to file. Keep it under 4000 characters."
        }
        let result: (message: String, link: String??)
        switch request.kind {
        case .note:
            result = await commitNoteCapture(line)
        case .memory, .reminderUpdate, .mailDraft, .copied:
            // Memory, reminder changes, drafts and copies have their own tools.
            return "Error: use the memory or reminders tool."
        case .event:
            switch Self.eventDraft(line, request: request) {
            case .failure(let error): return error.message
            case .success(let draft): result = await commitEventCapture(draft)
            }
        case .reminder:
            // An explicit `due` wins; without one we fall back to the same parsers
            // a typed line goes through, so "每周一交周报" still repeats.
            let due: Date?
            var zone: TimeZone?
            if let name = request.timeZone {
                guard let found = TimeZone(identifier: name) else {
                    return "Error: time_zone \"\(name)\" is not an IANA time zone such as Asia/Tokyo."
                }
                zone = found
            }
            if let raw = request.due {
                guard let parsed = Self.parseCaptureDue(raw, in: zone ?? .current) else {
                    return "Error: could not read due=\"\(raw)\". Give the user's local time as YYYY-MM-DDTHH:MM."
                }
                guard parsed > Date() else {
                    return "Error: that due time is already past. Call current_datetime and pass a future local time."
                }
                due = parsed
            } else {
                due = RemindersService.futureDate(in: line)
                    ?? RemindersService.recurrenceDate(in: line)
            }
            let explicit: RemindersService.RecurrenceKind? = switch request.repeatRule {
            case "daily": .daily
            case "weekly": .weekly(nil)
            case "monthly": .monthly
            default: nil
            }
            var until: Date?
            if let raw = request.repeatUntil {
                guard let day = Self.parseCaptureDue(raw) else {
                    return "Error: could not read repeat_until=\"\(raw)\". Give the last day as YYYY-MM-DD."
                }
                // The whole last day counts.
                until = Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: day)
                if let due, let end = until, end < due {
                    return "Error: repeat_until is before the first time it fires."
                }
            }
            result = await commitReminderCapture(line, due: due, recurrence: explicit, until: until,
                                                 list: request.list, timeZone: zone)
        }
        if let link = result.link {
            markCapture(Turn.Capture(kind: request.kind, link: link), answerID: answerID)
        }
        return result.message
    }

    /// A memory file as it was before `memory_write` changed it, carried in the
    /// "Updated memory" capture's link for undo. `text` nil: the file was new.
    private struct MemoryFileBefore: Codable {
        var file: String
        var text: String?
    }

    /// `memory_write` for this answer round: write the file, and mark the
    /// answer with "Updated memory", whose tap undoes it (`openTurnCapture`).
    func handleMemoryWrite(answerID: UUID, file: String, content: String) async -> String {
        let memory = UserMemory.shared
        guard let name = UserMemory.safeName(file) else {
            return "Error: give a plain file name, e.g. \"projects.md\"."
        }
        let before = MemoryFileBefore(file: name, text: memory.read(name))
        if let error = memory.write(name, content: content) { return error }
        if let data = try? JSONEncoder().encode(before), let link = String(data: data, encoding: .utf8) {
            markCapture(Turn.Capture(kind: .memory, link: link), answerID: answerID)
        }
        return before.text == nil ? "Created \(name)." : "Updated \(name)."
    }

    /// The "Undo" beside an "Updated memory" line. Stays on the page.
    func undoTurnCapture(_ capture: Turn.Capture) {
        guard capture.kind == .memory else { return }
        withAnimation(.spring(response: 0.36, dampingFraction: 1)) { undoMemoryUpdate(capture) }
    }

    /// Undo an "Updated memory" line: the file goes back as it was (or away,
    /// if it was new), and the line leaves the answer it was on, on screen and
    /// in Recent.
    private func undoMemoryUpdate(_ capture: Turn.Capture) {
        guard let link = capture.link, let data = link.data(using: .utf8),
              let before = try? JSONDecoder().decode(MemoryFileBefore.self, from: data) else { return }
        if let text = before.text {
            UserMemory.shared.write(before.file, content: text)
        } else {
            UserMemory.shared.remove(before.file)
        }
        for i in turns.indices { turns[i].captures.removeAll { $0 == capture } }
        for key in turnCaptures.keys { turnCaptures[key]?.removeAll { $0 == capture } }
        for h in history.indices where history[h].conversation.contains(where: { $0.captures.contains(capture) }) {
            var thread = history[h].conversation
            for i in thread.indices { thread[i].captures.removeAll { $0 == capture } }
            history[h].turns = thread
        }
        saveHistory()
    }

    /// Captures filed by a still-running round, keyed by its answer turn. Merged
    /// into the round's own snapshot at each sync and at persist, the same path
    /// `turnReactions` takes, so a later chunk cannot drop the mark.
    private var turnCaptures: [UUID: [Turn.Capture]] = [:]

    /// Record a filed capture on the answer turn everywhere it is shown. The
    /// line above the answer grows in on the same spring as the reading list.
    private func markCapture(_ capture: Turn.Capture, answerID: UUID) {
        turnCaptures[answerID, default: []].append(capture)
        let all = turnCaptures[answerID] ?? []
        withAnimation(.spring(response: 0.36, dampingFraction: 1)) {
            updateRuntimeTurn(answerID) { $0.captures = all }
        }
    }

    /// Open the note, reminder or event an answer filed, from the line above it.
    func openTurnCapture(_ capture: Turn.Capture) {
        switch capture.kind {
        case .note:     openCapture(source: .note, link: capture.link)
        case .reminder, .reminderUpdate: openCapture(source: .reminder, link: capture.link)
        case .mailDraft: openApp(bundleID: "com.apple.mail")
        case .copied: break
        case .event:
            if let link = capture.link, let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            } else {
                openApp(bundleID: "com.apple.iCal")
            }
        case .memory:
            // Reveal the updated file in Finder, or open the memory folder directly.
            try? FileManager.default.createDirectory(at: UserMemory.folder,
                                                     withIntermediateDirectories: true)
            if let link = capture.link, let data = link.data(using: .utf8),
               let before = try? JSONDecoder().decode(MemoryFileBefore.self, from: data) {
                let target = UserMemory.folder.appendingPathComponent(before.file)
                if FileManager.default.fileExists(atPath: target.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([target])
                    break
                }
            }
            NSWorkspace.shared.open(UserMemory.folder)
        }
        if !holdsWorkspace { fullClose() }
    }

    private func mergeCaptures(into thread: inout [Turn]) {
        guard !turnCaptures.isEmpty else { return }
        for i in thread.indices {
            if let kinds = turnCaptures[thread[i].id] { thread[i].captures = kinds }
        }
    }

    /// The note write, on whichever destination the user picked — Apple
    /// Notes or their Markdown folder. Same services, same Recent row as `submitNote`.
    /// `link` is `nil` when nothing was saved, `.some(nil)` when the save
    /// returned no identifier (the jump then opens the app itself).
    private func commitNoteCapture(_ line: String) async -> (message: String, link: String??) {
        if NoteDestination.current == .markdownFolder {
            let result: Result<String?, FileNotesError> = await withCheckedContinuation { cont in
                FileNotesService.writeNote(line) { cont.resume(returning: $0) }
            }
            switch result {
            case .success(let path):
                persistCapture(line, source: .note, link: path)
                return ("Saved. The note was appended to the user's Markdown notes folder.", .some(path))
            case .failure(let err):
                return ("Error: \(err.errorDescription ?? "couldn't write the note file.")", nil)
            }
        }
        let result: Result<String?, NotesError> = await withCheckedContinuation { cont in
            NotesService.writeNote(line) { cont.resume(returning: $0) }
        }
        switch result {
        case .success(let noteID):
            persistCapture(line, source: .note, link: noteID)
            return ("Saved. The note is now in the user's Apple Notes.", .some(noteID))
        case .failure(let err):
            return ("Error: \(err.errorDescription ?? "couldn't save to Apple Notes.")", nil)
        }
    }

    /// The reminder write. A `nil` due files a dateless reminder — it
    /// shows in the list without ringing, which is honest and better than refusing.
    private func commitReminderCapture(_ line: String, due: Date?,
                                       recurrence: RemindersService.RecurrenceKind? = nil,
                                       until: Date? = nil, list: String? = nil,
                                       timeZone: TimeZone? = nil) async -> (message: String, link: String??) {
        let result: Result<String?, RemindersError> = await withCheckedContinuation { cont in
            RemindersService.createReminder(line, due: due, recurrence: recurrence, until: until,
                                            listName: list, timeZone: timeZone) { cont.resume(returning: $0) }
        }
        // Say whether it repeats, so the answer never tells the user to set a
        // repeat that is already set (only a dated reminder repeats).
        var repeats: String
        switch due == nil ? nil : (recurrence ?? RemindersService.recurrenceKind(in: line)) {
        case .daily?: repeats = " It repeats every day."
        case .weekly?: repeats = " It repeats every week on that weekday."
        case .monthly?: repeats = " It repeats every month."
        case nil: repeats = " It does not repeat."
        }
        if let until, due != nil, repeats != " It does not repeat." {
            let day = DateFormatter()
            day.locale = Foundation.Locale(identifier: "en_US_POSIX")
            day.dateFormat = "yyyy-MM-dd"
            repeats = String(repeats.dropLast()) + ", until \(day.string(from: until)) (its last day)."
        }
        switch result {
        case .success(let link):
            persistCapture(line, source: .reminder, link: link)
            let inList = list.flatMap(RemindersService.listTitle(named:)).map { " It is in their \"\($0)\" list." } ?? ""
            guard let due else {
                return ("Saved. The reminder is in the user's Reminders app, with no alarm time.\(inList)", .some(link))
            }
            // Another zone's clock: both times, so the answer can say "8:00 in
            // Tokyo, 7:00 here" and not quote only one of them.
            let there = timeZone.flatMap { $0 == .current ? nil : $0 }
                .map { " (\(Self.wallClock(due, in: $0)) in \($0.identifier); it rings at that moment wherever the Mac is)" } ?? ""
            return ("Saved. The reminder is in the user's Reminders app, due \(Self.captureDueDescription(due))\(there).\(repeats)\(inList)", .some(link))
        case .failure(let err):
            return ("Error: \(err.errorDescription ?? "couldn't create the reminder.")", nil)
        }
    }

    /// The event `create_event` asked for, or the error to hand back to the
    /// model. A bare day is an all-day event; a missing end is one hour (or
    /// one day) after the start. Unlike a reminder, a start earlier today is
    /// accepted: "the meeting I had at 9" may be logged after the fact.
    private static func eventDraft(_ title: String, request: CaptureRequest)
        -> Result<CalendarService.Draft, EventDraftError> {
        guard let raw = request.due else {
            return .failure(EventDraftError("Error: give the start as YYYY-MM-DDTHH:MM in the user's local time."))
        }
        let allDay = isBareDay(raw)
        var zone: TimeZone?
        if let name = request.timeZone {
            guard let found = TimeZone(identifier: name) else {
                return .failure(EventDraftError("Error: time_zone \"\(name)\" is not an IANA time zone such as America/Los_Angeles."))
            }
            zone = found
        }
        guard var start = parseCaptureDue(raw, in: zone ?? .current) else {
            return .failure(EventDraftError("Error: could not read start=\"\(raw)\". Give the user's local time as YYYY-MM-DDTHH:MM."))
        }
        let cal = Calendar.current
        if allDay { start = cal.startOfDay(for: start) }
        guard start > cal.startOfDay(for: Date()) else {
            return .failure(EventDraftError("Error: that start is in the past. Call current_datetime and pass a local time from today on."))
        }
        var end = cal.date(byAdding: allDay ? .day : .hour, value: 1, to: start) ?? start
        if let rawEnd = request.end {
            guard let parsed = parseCaptureDue(rawEnd, in: zone ?? .current) else {
                return .failure(EventDraftError("Error: could not read end=\"\(rawEnd)\". Use the same form as start."))
            }
            // An all-day range names its last day; the event ends after it.
            let candidate = isBareDay(rawEnd)
                ? (cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: parsed)) ?? parsed)
                : parsed
            guard candidate > start else {
                return .failure(EventDraftError("Error: end must be after start."))
            }
            end = candidate
        }
        let alert = request.alertMinutes ?? 10
        var repeats: CalendarService.Repeat?
        if let rule = request.repeatRule.flatMap(CalendarService.Repeat.Frequency.init(rawValue:)) {
            var until: Date?
            if let raw = request.repeatUntil {
                guard let day = parseCaptureDue(raw, in: zone ?? .current) else {
                    return .failure(EventDraftError("Error: could not read repeat_until=\"\(raw)\". Give the last day as YYYY-MM-DD."))
                }
                until = cal.date(bySettingHour: 23, minute: 59, second: 0, of: day)
                guard let last = until, last > start else {
                    return .failure(EventDraftError("Error: repeat_until is before the first time it happens."))
                }
            }
            repeats = CalendarService.Repeat(frequency: rule, count: request.repeatCount, until: until)
        }
        return .success(CalendarService.Draft(title: title, start: start, end: end, allDay: allDay,
                                              location: request.location, notes: nil,
                                              alertMinutes: alert > 0 ? alert : nil,
                                              repeats: repeats, timeZone: zone))
    }

    struct EventDraftError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static func isBareDay(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// The event write. No Recent row: the answer that filed it is already in
    /// Recent, and its line above the answer opens the event.
    private func commitEventCapture(_ draft: CalendarService.Draft) async -> (message: String, link: String??) {
        let result: Result<String?, CalendarError> = await withCheckedContinuation { cont in
            CalendarService.createEvent(draft) { cont.resume(returning: $0) }
        }
        switch result {
        case .success(let link):
            let when: String
            if draft.allDay {
                let fmt = DateFormatter()
                fmt.dateStyle = .medium
                fmt.timeStyle = .none
                fmt.locale = Self.localeForInterfaceLanguage()
                when = "all day on \(fmt.string(from: draft.start))"
            } else {
                var span = "from \(Self.captureDueDescription(draft.start)) to \(Self.captureDueDescription(draft.end))"
                if let zone = draft.timeZone {
                    let there = Self.wallClock(draft.start, in: zone) + "–" + Self.wallClock(draft.end, in: zone, timeOnly: true)
                    span += " on this Mac's clock; that is \(there) in \(zone.identifier), the zone the event keeps"
                }
                when = span
            }
            let alert = draft.alertMinutes.map {
                draft.allDay ? " It alerts at 9:00 that day." : " It alerts \($0) minutes before."
            } ?? " It has no alert."
            var repeats = ""
            if let r = draft.repeats {
                let how: String = r.frequency == .weekdays ? "every weekday" : r.frequency.rawValue
                repeats = " It repeats \(how)"
                if let count = r.count { repeats += ", \(count) times in all" }
                if let until = r.until { repeats += ", through \(Self.captureDueDescription(until))" }
                repeats += "."
            }
            return ("Added. The event is in the user's Calendar, \(when).\(alert)\(repeats)", .some(link))
        case .failure(let err):
            return ("Error: \(err.errorDescription ?? "couldn't add the event.")", nil)
        }
    }

    /// Parse the `due` the model wrote. Local wall-clock forms first (`2026-08-20T15:00`,
    /// `2026-08-20 15:00`, a bare day) — that is what the tool asks for and what a
    /// user means by "3pm" — then a full ISO-8601 stamp for models that insist on
    /// sending an offset. A bare day anchors to 9am, matching `recurrenceDate`.
    /// `zone` reads the wall-clock forms in another time zone (an event the
    /// user gave in their colleague's time).
    private static func parseCaptureDue(_ raw: String, in zone: TimeZone = .current) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let local = DateFormatter()
        local.locale = Foundation.Locale(identifier: "en_US_POSIX")
        local.timeZone = zone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
                       "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: text) { return date }
        }
        local.dateFormat = "yyyy-MM-dd"
        if let day = local.date(from: text) {
            return Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }

    /// A moment on another zone's wall clock, for the result to state both times.
    private static func wallClock(_ date: Date, in zone: TimeZone, timeOnly: Bool = false) -> String {
        let fmt = DateFormatter()
        fmt.locale = Foundation.Locale(identifier: "en_US_POSIX")
        fmt.timeZone = zone
        fmt.dateFormat = timeOnly ? "HH:mm" : "EEE MMM d HH:mm"
        return fmt.string(from: date)
    }

    /// The due time as the tool result states it back to the model — the user's
    /// locale and timezone, so a follow-up sentence quotes the same moment the
    /// card showed.
    private static func captureDueDescription(_ due: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = localeForInterfaceLanguage()
        return fmt.string(from: due)
    }

    /// The interface language as a `Locale`, for the date strings this file shows
    /// the user (and states back to the model).
    static func localeForInterfaceLanguage() -> Foundation.Locale {
        switch Localization.shared.language.resolved {
        case .en:     return Foundation.Locale(identifier: "en_US")
        case .zhHans: return Foundation.Locale(identifier: "zh_Hans")
        case .zhHant: return Foundation.Locale(identifier: "zh_Hant")
        case .ja:     return Foundation.Locale(identifier: "ja_JP")
        case .ko:     return Foundation.Locale(identifier: "ko_KR")
        case .fr:     return Foundation.Locale(identifier: "fr_FR")
        case .es:     return Foundation.Locale(identifier: "es_ES")
        }
    }

    /// Open the inline Settings surface directly on one category. This is a
    /// navigation-only capability: it writes no preference.
    func openAppSettingsSection(_ section: AppSettingsSection) {
        settingsSection = section.uiSection.rawValue
        openSettings()
    }

    /// A localized, live reference for shortcut questions asked in chat. It is
    /// derived from the exact catalog rendered by Settings, so the model never
    /// needs to remember key combinations and the configurable summon chord is
    /// always the one the user currently has selected.
    private func appShortcutSnapshot() -> String {
        let reference = AppShortcutReference.groups().map { group in
            let entries = group.entries.map { entry in
                let binding = entry.chords.isEmpty
                    ? (entry.note ?? L("general.shortcut.off"))
                    : entry.chords.joined(separator: " \(L("shortcuts.or")) ")
                // Editable rows carry the id an update has to scope to; a fixed
                // row carries none, which is exactly what "not editable" means.
                let scope: String
                switch entry.editable {
                case .summon: scope = " [setting=summon_shortcut]"
                case .action(let action): scope = " [setting=action_shortcut scope=\(action.token)]"
                case .card, .screenshot, .prompt, nil: scope = ""
                }
                return "- \(entry.label): \(binding)\(scope)"
            }
            return (["\(group.title):"] + entries).joined(separator: "\n")
        }.joined(separator: "\n\n")

        let prompts = PromptShortcutStore.current
        let promptLines: [String] = prompts.isEmpty
            ? ["(none)"]
            : prompts.map { binding in
                let chord = binding.shortcut?.displayString ?? L("general.shortcut.off")
                return "- \(chord): \(binding.prompt) [setting=prompt_shortcut scope=\(chord)]"
            }
        return reference + "\n\n"
            + (["\(L("shortcuts.promptAction")):"] + promptLines).joined(separator: "\n")
    }

    /// The card a command flagged by `ShellRisk` waits on: what an `osascript`
    /// send or delete will do (`scriptActionCopy`), the command as written,
    /// then Cancel / Run. Anything but Run — Cancel, or the card timing
    /// out unanswered — leaves the command unrun.
    func confirmShellCommand(answerID: UUID, command: String) async throws -> Bool {
        let copy = ShellRisk.scriptAction(command).map(scriptActionCopy) ?? shellConfirmationCopy()
        let removes = ShellRisk.deletionPreview(command)
        let choice = try await awaitUserChoice(
            answerID: answerID,
            question: copy.question + (removes.isEmpty ? "" : "\n" + removes) + "\n" + command,
            options: [copy.cancel, copy.run],
            inlineOptions: true)
        return choice == "The user chose: \"\(copy.run)\""
    }

    /// Builds the `mailbox` tool when signed in, refreshing status once if needed.
    /// Interactive rounds get inline confirmation cards for `claim` / `enable`;
    /// background rounds pass `nil` so they can never claim or enable silently.
    private func makeMailboxTool(answerID: UUID, userPresent: Bool) async -> MailboxTool? {
        guard await MainActor.run(body: { NoNoAccount.shared.hasToken }) else { return nil }
        if await MainActor.run(body: { NotchiMailbox.shared.status == nil }) {
            await NotchiMailbox.shared.refresh()
        }
        let mailStatus = await MainActor.run { NotchiMailbox.shared.status }
        var confirmClaim: (@Sendable (String) async throws -> Bool)?
        var confirmEnable: (@Sendable (String) async throws -> Bool)?
        if userPresent {
            confirmClaim = { [weak self] candidate in
                guard let self else { throw CancellationError() }
                return try await self.confirmMailboxClaim(answerID: answerID, address: candidate)
            }
            confirmEnable = { [weak self] existing in
                guard let self else { throw CancellationError() }
                return try await self.confirmMailboxEnable(answerID: answerID, address: existing)
            }
        }
        return MailboxTool(
            initialStatus: mailStatus,
            confirmClaim: confirmClaim,
            confirmEnable: confirmEnable
        )
    }

    /// Confirmation card for claiming a permanent Notchi email address in chat.
    func confirmMailboxClaim(answerID: UUID, address: String) async throws -> Bool {
        let (question, cancel, claim): (String, String, String)
        switch Localization.shared.language.resolved {
        case .zhHans:
            (question, cancel, claim) = ("为 Notchi 申请专属邮箱 \(address)？\n申请后地址不可更改。", "取消", "申请")
        case .zhHant:
            (question, cancel, claim) = ("為 Notchi 申請專屬信箱 \(address)？\n申請後地址不可更改。", "取消", "申請")
        case .ja:
            (question, cancel, claim) = ("Notchi の専用メールアドレス \(address) を取得しますか？\n一度設定すると変更できません。", "キャンセル", "取得")
        case .ko:
            (question, cancel, claim) = ("Notchi 전용 이메일 \(address)을(를) 신청할까요?\n한 번 설정하면 변경할 수 없습니다.", "취소", "신청")
        case .fr:
            (question, cancel, claim) = ("Réserver l’adresse \(address) pour Notchi ?\nElle ne pourra plus être modifiée.", "Annuler", "Réserver")
        case .es:
            (question, cancel, claim) = ("¿Reclamar \(address) para Notchi?\nEsta dirección no se podrá cambiar después.", "Cancelar", "Reclamar")
        case .en:
            (question, cancel, claim) = ("Claim \(address) for Notchi?\nThis address can’t be changed later.", "Cancel", "Claim")
        }
        let choice = try await awaitUserChoice(
            answerID: answerID,
            question: question,
            options: [cancel, claim],
            inlineOptions: true)
        return choice == "The user chose: \"\(claim)\""
    }

    /// Confirmation card for turning on an already-claimed Notchi email address.
    func confirmMailboxEnable(answerID: UUID, address: String) async throws -> Bool {
        let (question, cancel, enable): (String, String, String)
        switch Localization.shared.language.resolved {
        case .zhHans:
            (question, cancel, enable) = ("开启 Notchi 的专属邮箱 \(address)？", "取消", "开启")
        case .zhHant:
            (question, cancel, enable) = ("開啟 Notchi 的專屬信箱 \(address)？", "取消", "開啟")
        case .ja:
            (question, cancel, enable) = ("Notchi の専用メールアドレス \(address) をオンにしますか？", "キャンセル", "オンにする")
        case .ko:
            (question, cancel, enable) = ("Notchi 전용 이메일 \(address)을(를) 켤까요?", "취소", "켜기")
        case .fr:
            (question, cancel, enable) = ("Activer l’adresse e-mail de Notchi (\(address)) ?", "Annuler", "Activer")
        case .es:
            (question, cancel, enable) = ("¿Activar el correo de Notchi (\(address))?", "Cancelar", "Activar")
        case .en:
            (question, cancel, enable) = ("Turn on Notchi’s email address (\(address))?", "Cancel", "Turn on")
        }
        let choice = try await awaitUserChoice(
            answerID: answerID,
            question: question,
            options: [cancel, enable],
            inlineOptions: true)
        return choice == "The user chose: \"\(enable)\""
    }

    /// The card for an `osascript` that sends or deletes: what it will do, in
    /// words, above the script — for a message, who gets it and what it says.
    private func scriptActionCopy(_ action: ShellRisk.ScriptAction) -> (question: String, run: String, cancel: String) {
        // message, to, text, send, mail, emptyTrash, emptyTrashRun, delete
        let t: [String]
        switch Localization.shared.language.resolved {
        case .zhHans: t = ["发送这条信息？", "收件人：", "内容：", "发送", "发送这封邮件？",
                           "清空废纸篓？里面的文件会被永久删除。", "清空", "运行这段会删除内容的脚本？"]
        case .zhHant: t = ["傳送這則訊息？", "收件人：", "內容：", "傳送", "傳送這封郵件？",
                           "清空垃圾桶？裡面的檔案會被永久刪除。", "清空", "執行這段會刪除內容的腳本？"]
        case .ja:     t = ["このメッセージを送信しますか？", "宛先：", "内容：", "送信", "このメールを送信しますか？",
                           "ゴミ箱を空にしますか？中のファイルは完全に削除されます。", "空にする", "削除を含むこのスクリプトを実行しますか？"]
        case .ko:     t = ["이 메시지를 보낼까요?", "받는 사람: ", "내용: ", "보내기", "이 이메일을 보낼까요?",
                           "휴지통을 비울까요? 안의 파일은 영구적으로 삭제됩니다.", "비우기", "삭제가 포함된 이 스크립트를 실행할까요?"]
        case .fr:     t = ["Envoyer ce message ?", "À : ", "Texte : ", "Envoyer", "Envoyer cet e-mail ?",
                           "Vider la corbeille ? Ses fichiers seront supprimés définitivement.", "Vider", "Exécuter ce script ? Il supprime quelque chose."]
        case .es:     t = ["¿Enviar este mensaje?", "Para: ", "Texto: ", "Enviar", "¿Enviar este correo?",
                           "¿Vaciar la papelera? Sus archivos se eliminarán de forma permanente.", "Vaciar", "¿Ejecutar este script? Elimina algo."]
        case .en:     t = ["Send this message?", "To: ", "Text: ", "Send", "Send this email?",
                           "Empty the Trash? Its files will be deleted permanently.", "Empty Trash", "Run this script? It deletes something."]
        }
        let shell = shellConfirmationCopy()
        switch action {
        case .message(let to, let text):
            var lines = [t[0]]
            if let to { lines.append(t[1] + to) }
            if let text { lines.append(t[2] + text) }
            return (lines.joined(separator: "\n"), t[3], shell.cancel)
        case .mail: return (t[4], t[3], shell.cancel)
        case .emptyTrash: return (t[5], t[6], shell.cancel)
        case .delete: return (t[7], shell.run, shell.cancel)
        }
    }

    /// `account_usage`: the wallet from `/v1/me` and this month's lines from
    /// `/v1/usage`, summed by model.
    func accountUsageReport() async -> String {
        let account = NoNoAccount.shared
        guard account.hasToken else { return "The user has no Notchi Balance account." }
        await account.refresh()
        var lines: [String] = []
        if let s = account.snapshot {
            lines.append(String(format: "Credit left: $%.2f (bought $%.2f in total, used $%.2f).",
                                s.credit.remainingUSD + (s.gift?.remainingUSD ?? 0),
                                s.credit.grantedUSD, s.credit.usedUSD))
            if let gift = s.gift, gift.remainingUSD > 0 {
                lines.append(String(format: "Of it, gift credit: $%.2f.", gift.remainingUSD))
            }
            lines.append(String(format: "Today: $%.2f spent of a $%.2f daily cap.",
                                s.limits.daySpentUSD, s.limits.dailySpendCapUSD))
        }
        if let usage = try? await account.loadUsage(limit: 500) {
            let month = Calendar.current.dateInterval(of: .month, for: Date())
            let inMonth = usage.filter { month?.contains($0.date) ?? false }
            let total = inMonth.reduce(0) { $0 + ($1.billedUSD ?? 0) }
            var byModel: [String: (Double, Int)] = [:]
            for line in inMonth {
                let prior = byModel[line.model] ?? (0, 0)
                byModel[line.model] = (prior.0 + (line.billedUSD ?? 0), prior.1 + 1)
            }
            lines.append(String(format: "This month: $%.4f over %d requests%@.", total, inMonth.count,
                                usage.count >= 500 ? " (the last 500 requests; older ones not counted)" : ""))
            for (model, sum) in byModel.sorted(by: { $0.value.0 > $1.value.0 }).prefix(8) {
                lines.append(String(format: "- %@: $%.4f, %d requests", model, sum.0, sum.1))
            }
        }
        return lines.isEmpty ? "The Notchi Balance could not be read just now." : lines.joined(separator: "\n")
    }

    /// Commands `schedule_action` is waiting to run, so they can be counted
    /// and end with the app.
    private var scheduledActions: [UUID: Task<Void, Never>] = [:]

    /// Confirm the command on the answer's card now when `ShellRisk` flags it,
    /// then run it once after `minutes`. The run's output is not shown anywhere; a failure is logged.
    func scheduleAction(answerID: UUID, command: String, minutes: Int) async throws -> String {
        let when = Date().addingTimeInterval(TimeInterval(minutes * 60))
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        let label: String
        switch Localization.shared.language.resolved {
        case .zhHans, .zhHant: label = "\(fmt.string(from: when)) 运行：\(command)"
        case .ja:              label = "\(fmt.string(from: when)) に実行：\(command)"
        case .ko:              label = "\(fmt.string(from: when))에 실행: \(command)"
        default:               label = "At \(fmt.string(from: when)): \(command)"
        }
        if ShellRisk.needsConfirmation(command) {
            guard try await confirmShellCommand(answerID: answerID, command: label) else {
                return "The user did not approve. Nothing was scheduled. Do not retry."
            }
        }
        let id = UUID()
        scheduledActions[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            let output = await ShellRunner.run(command, timeout: ShellRunner.defaultTimeout)
            NSLog("schedule_action ran: %@ → %@", String(command.prefix(80)), String(output.prefix(200)))
            self?.scheduledActions[id] = nil
        }
        return "Scheduled. It will run at \(fmt.string(from: when)) if the app is still open."
    }

    /// A line above the answer for something filed without a link.
    func markCaptureLine(_ kind: CaptureRequest.Kind, answerID: UUID) {
        markCapture(Turn.Capture(kind: kind, link: nil), answerID: answerID)
    }

    /// A completed or rescheduled reminder gets the answer's line, like a filed one.
    func markReminderChange(answerID: UUID, link: String?) {
        markCapture(Turn.Capture(kind: .reminderUpdate, link: link), answerID: answerID)
    }

    private func shellConfirmationCopy() -> (question: String, run: String, cancel: String) {
        switch Localization.shared.language.resolved {
        case .zhHans: return ("运行这条命令？", "运行", "取消")
        case .zhHant: return ("執行這條指令？", "執行", "取消")
        case .ja:     return ("このコマンドを実行しますか？", "実行", "キャンセル")
        case .ko:     return ("이 명령을 실행할까요?", "실행", "취소")
        case .fr:     return ("Exécuter cette commande ?", "Exécuter", "Annuler")
        case .es:     return ("¿Ejecutar este comando?", "Ejecutar", "Cancelar")
        case .en:     return ("Run this command?", "Run", "Cancel")
        }
    }

    // MARK: - Ask-the-user questions (the `ask_user` tool)

    /// One clarifying question the model posed mid-answer via the `ask_user` tool,
    /// waiting on the user to pick an option. Rendered as an option card under the
    /// streaming assistant turn it belongs to. Runtime-only — never persisted, so
    /// a saved conversation can't reopen onto a dead question.
    struct PendingUserQuestion: Identifiable, Equatable {
        let id: UUID
        /// The assistant turn (answer) this question interrupts — the card shows
        /// under that turn while it streams.
        let answerID: UUID
        let question: String
        let options: [String]
        /// Confirmation actions are compact peers and sit side by side. Ordinary
        /// clarifying answers can be longer, so they keep the stacked layout.
        let inlineOptions: Bool
        /// Names of fields the card asks the user to type, hidden as they
        /// type (`request_credential`). What they type never reaches the
        /// model; the card stages it in `CredentialVault`.
        var secureFields: [String] = []
        /// Draw a connector card instead of options (`MessagesAccessCard.id`).
        var accessCard: String? = nil
    }

    /// Questions currently awaiting an answer, oldest first. Almost always 0 or 1
    /// (the tool is told to ask at most one per answer), but a detached round's
    /// unanswered question can coexist with a newer round's.
    @Published private(set) var pendingUserQuestions: [PendingUserQuestion] = []

    /// The suspended `ask_user` tool calls, keyed by question id. Resuming each
    /// exactly once is `resolveUserQuestion`'s job — every exit path (tap, timeout,
    /// round cancellation) funnels through it, and later calls for an already-
    /// resolved id are no-ops.
    private var userChoiceContinuations: [UUID: CheckedContinuation<String, Error>] = [:]

    /// How long an unanswered question waits before the round moves on without one.
    /// Long enough to answer at leisure (or hover a folded panel back open — the
    /// card survives reattach), short enough that a walked-away round still
    /// finishes, lands in Recent, and fires its notification.
    static let userChoiceTimeout: TimeInterval = 120

    /// The question card to show under a streaming assistant turn, if any.
    func pendingQuestion(for answerID: UUID) -> PendingUserQuestion? {
        pendingUserQuestions.first { $0.answerID == answerID }
    }

    /// The user tapped an option on the card: feed it back as the tool result and
    /// let the suspended round continue.
    func chooseUserOption(_ option: String, questionID: UUID) {
        resolveUserQuestion(questionID, with: .success("The user chose: \"\(option)\""))
    }

    /// Suspend an `ask_user` tool call until the user picks an option. Publishes
    /// the question for the UI, parks the continuation, and arms the timeout; the
    /// user's tap, the timeout, or the round's cancellation resumes it — whichever
    /// comes first. Main-actor isolated (with the resolution paths), so the park
    /// and every resume are serialized and none can be lost.
    func awaitUserChoice(answerID: UUID, question: String, options: [String],
                         inlineOptions: Bool = false,
                         secureFields: [String] = [],
                         accessCard: String? = nil,
                         questionID: UUID = UUID(),
                         timeout: TimeInterval = NotchModel.userChoiceTimeout) async throws -> String {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                // Cancelled before we even parked (superseded while the tool call
                // was dispatched): don't surface a dead card.
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                userChoiceContinuations[questionID] = cont
                let pending = PendingUserQuestion(
                    id: questionID, answerID: answerID,
                    question: question, options: options,
                    inlineOptions: inlineOptions,
                    secureFields: secureFields,
                    accessCard: accessCard)
                pendingUserQuestions.append(pending)
                updateRuntimeTurn(answerID) { $0.pendingQuestion = pending }
                // A round no Mac surface draws (a Telegram message, a task, a
                // detached run): put its conversation on screen.
                refreshOffscreenQuestionCard()
                // Sent from the card and walked away from: the model is waiting
                // on an answer, so say so.
                if !isPresented(answerID: answerID),
                   let round = inFlightRounds.first(where: { $0.answerID == answerID }),
                   (cardSends[round.threadID] ?? 0) > 0 {
                    _ = unfoldCardForReply(threadID: round.threadID, live: true, bubbles: [])
                }
                // Timeout backstop: an unanswered question (user walked away, panel
                // stayed closed) must not hang the round forever — resolve with an
                // explicit "no answer" the model is told to proceed on. Unstructured
                // on purpose: it must fire even after the round detaches, and it's a
                // no-op when the question resolved some other way first.
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    self?.resolveUserQuestion(questionID, with: .success(
                        "The user did not answer. Proceed with your best judgment and state the assumption you made."))
                }
            }
        } onCancel: {
            // Round superseded/cancelled while waiting — release the harness so its
            // own cancellation handling runs. Hop to the main actor; idempotent, so
            // racing a simultaneous tap or timeout is safe.
            Task { @MainActor [weak self] in
                self?.resolveUserQuestion(questionID, with: .failure(CancellationError()))
            }
        }
    }

    /// `text_agent` without Full Disk Access: the answer pauses on the
    /// Messages card and goes on once the user turns access on.
    func awaitMessagesAccess(answerID: UUID) async throws -> Bool {
        if TextAgentStore.canRead() { return true }
        let choice = try await awaitUserChoice(
            answerID: answerID, question: L("connector.messages.summary"),
            options: [MessagesAccessCard.grantedOption], accessCard: MessagesAccessCard.id,
            timeout: 300)
        return choice == "The user chose: \"\(MessagesAccessCard.grantedOption)\"" || TextAgentStore.canRead()
    }

    /// `credentials action=request`: a card with one hidden field per name.
    /// The values go from the card to `CredentialVault`; the model gets the
    /// reference.
    func requestCredential(answerID: UUID, site: String, fields: [String]) async throws -> String {
        let questionID = UUID()
        let save = L("credential.save")
        let choice = try await awaitUserChoice(
            answerID: answerID, question: L("credential.title", site),
            options: [L("credential.cancel"), save], inlineOptions: true,
            secureFields: fields, questionID: questionID, timeout: 600)
        guard choice == "The user chose: \"\(save)\"",
              let values = CredentialVault.takeStaged(questionID),
              values.values.contains(where: { !$0.isEmpty }) else {
            _ = CredentialVault.takeStaged(questionID)
            return "The user did not enter it. Do not ask for it in a message; say what you could not do without it."
        }
        let ref = CredentialVault.save(site: site, values: values)
        return CredentialVault.usage(ref: ref, site: site, fields: Array(values.keys))
    }

    /// Resume a parked question exactly once and drop its card. Safe to call from
    /// every path (tap, timeout, cancel) — a second call for the same id finds no
    /// continuation and does nothing.
    private func resolveUserQuestion(_ questionID: UUID, with result: Result<String, Error>) {
        guard let cont = userChoiceContinuations.removeValue(forKey: questionID) else { return }
        let answerID = pendingUserQuestions.first(where: { $0.id == questionID })?.answerID
        pendingUserQuestions.removeAll { $0.id == questionID }
        unfoldedQuestions.remove(questionID)
        if let answerID {
            updateRuntimeTurn(answerID) { $0.pendingQuestion = nil }
        }
        // The next question still waiting from off screen gets its turn.
        refreshOffscreenQuestionCard()
        cont.resume(with: result)
    }

    /// Questions whose conversation has been put on screen for them once
    /// (`refreshOffscreenQuestionCard`). A card the user closes without
    /// answering does not open again; the question then times out.
    private var unfoldedQuestions: Set<UUID> = []

    /// A question from a round that none of the Mac's own surfaces draws (a
    /// Telegram message, a task, a detached run): the top-right card unfolds on
    /// that round's conversation, where the question shows as a message like
    /// any other. A task's conversation opens in the side drawer over the main
    /// thread. Nothing opens while the panel is open on something else; the
    /// next close tries again.
    func refreshOffscreenQuestionCard() {
        guard let question = pendingUserQuestions.last(where: {
                  !hasDesktopCard(for: $0) && !unfoldedQuestions.contains($0.id)
              }),
              let round = inFlightRounds.first(where: { $0.answerID == question.answerID })
        else { return }
        let threadID = round.threadID
        if isSubThreadID(threadID) {
            guard !open, !RestingResult.screenLocked,
                  let unfold = unfoldCardOnThread, unfold(threadID, true),
                  openSubThread(threadID) else { return }
        } else {
            guard unfoldCardForReply(threadID: threadID, live: true, bubbles: []) else { return }
        }
        unfoldedQuestions.insert(question.id)
    }

    /// Whether the question already has a card the user can see: drawn on
    /// screen, followed by a detached window, or already up as the
    /// walked-away toast.
    private func hasDesktopCard(for question: PendingUserQuestion) -> Bool {
        if isPresented(answerID: question.answerID) { return true }
        if let round = inFlightRounds.first(where: { $0.answerID == question.answerID }),
           (cardSends[round.threadID] ?? 0) > 0 { return true }
        return false
    }

    /// The recurrence suffix shown live in the Remind hint *before* Enter (" \u{00B7} Daily"
    /// / " \u{00B7} Weekly \u{00B7} Mon" / " \u{00B7} Monthly"), so the user sees the recurrence
    /// was parsed while they can still correct it — anticipatory, not retrospective. Reads
    /// the same `recurrenceKind(in:)` the post-submit toast uses, off the live `text`.
    ///
    /// Gated on `effectiveSubmitPanel == .reminder` (so a Tab-override to Note/Ask drops
    /// it immediately) — and therefore only meaningful once the classifier has fired
    /// (~140ms after the keystroke). Empty for one-shot lines and non-reminders.
    ///
    /// NOTE: bare "weekly" (no named day) intentionally shows just " \u{00B7} Weekly" here —
    /// the repeat day is only resolved from the due date at file time, which the pre-Enter
    /// text alone can't know. The toast (which *has* the resolved `due`) shows the concrete
    /// day; the two diverge by design only in that one case.
    var submitHintSuffix: String {
        guard effectiveSubmitPanel == .reminder else { return "" }
        switch RemindersService.recurrenceKind(in: text) {
        case .daily:
            return L("recur.daily")
        case .weekly(let ekDay):
            if let ekDay {
                let dayIdx = ekDay.rawValue - 1   // EKWeekday 1-Sun…7-Sat \u{2192} 0-based
                return L("recur.weeklyOn", Calendar.current.shortWeekdaySymbols[dayIdx % 7])
            }
            return L("recur.weekly")
        case .monthly:
            return L("recur.monthly")
        case nil:
            return ""
        }
    }

    /// One past line written to Notes/Reminders this session, kept only to flash a
    /// brief confirmation under the record input. `nil` clears the cue.
    /// Not persisted — Notes/Reminders are the store of record; this is feedback.
    @Published var lastSavedNote: String? = nil
    /// Which app the flashed cue's line landed in, so the cue can say "Added to
    /// Reminders" vs "Added to Notes". Only meaningful while `lastSavedNote` is set.
    @Published var lastSavedToReminders = false
    /// Set when a note write fails (e.g. Automation permission not granted), so the
    /// record view can surface the recovery hint instead of silently dropping the
    /// line. Cleared on the next successful write or when the user edits the field.
    @Published var noteError: String? = nil
    /// True while a note write is in flight (the AppleScript runs off-thread and
    /// the first one waits on the TCC prompt), so the record view can show a quiet
    /// "Saving…" cue instead of looking like nothing happened on Enter.
    @Published var noteSaving = false

    /// Monotonic id for the *current* capture write (XII-117). `submitNote` /
    /// `submitReminder` bump this and capture the new value; their async callback
    /// only owns the shared UI state (`noteSaving`, `text`, `lastSavedNote`,
    /// `noteError`, the cue) when its captured id still equals this — i.e. it's
    /// the write that's actually in flight. A second capture fired inside the
    /// first's ~600ms AppleScript retry window supersedes it, so the first's
    /// late-arriving callback no longer clears the gate early, nor overwrites the
    /// second's success with its own (possibly failed) outcome, nor bounces an
    /// already-filed line back into the input via `reportCaptureFailure`. The
    /// superseded callback still persists its OWN Recent row (idempotent, its own
    /// data), so a successful write is never lost — only the shared cue is ceded.
    private var captureToken = 0

    /// A failed Ask, surfaced as an actionable error state instead of a blank spinner
    /// or a generic line (XII-85). Carries the real, human-readable reason (e.g.
    /// "Anthropic · HTTP 401") and whether the likely fix is to set up a key (no key
    /// configured) versus retry (transient/network). `nil` when there's no error.
    ///
    /// **Never read this directly for rendering or acting — use `visibleAskError`.**
    /// This is raw storage for the round that failed, and it outlives that round's
    /// time on screen (nothing clears it on `newChat` / `openHistory` /
    /// `attachInFlightRound` / a reopened parked session). Read unscoped, a failure
    /// in one conversation followed the user into every *other* conversation they
    /// opened: the stale "Try again" capsule took the place of that thread's
    /// follow-up input, and tapping it re-ran the innocent thread's last question.
    @Published var askError: AskError? = nil

    /// The shape of an Ask failure the result view renders into a capsule action.
    struct AskError: Equatable {
        /// The real reason, passed through from the service layer (not a generic
        /// string) so the user sees what actually happened.
        let message: String
        /// True when no model/key is configured — the action should be "open
        /// Settings" rather than "retry" (retrying without a key can't succeed).
        let needsSetup: Bool
        /// True when the Notchi balance cannot pay for the request — the action
        /// is "Add credit", since a retry fails the same way until there is some.
        let needsCredit: Bool
        /// True when the web-search service failed and the model gave no answer —
        /// the action opens Settings where the search service is picked.
        let needsSearchSwitch: Bool
        /// The backend the failed round streamed from. A round that failed on
        /// another backend can be sent again through Notchi (`retryLastAskOnNotchi`):
        /// one question failed 8 times on a BYOK model while the user kept
        /// reopening the model list (gateway logs, 2026-10-30).
        let provider: Provider
        /// The assistant turn this failure belongs to — the round's own error
        /// bubble. What binds the error state to ONE conversation: the capsule only
        /// renders while that exact turn is the on-screen thread's (see
        /// `visibleAskError`), so switching threads leaves it behind.
        let answerID: UUID
    }

    /// The failure the result view may act on: `askError`, but only while the turn
    /// it belongs to is still the one on screen. Every navigation away (a new chat,
    /// reopening another Recent row, reattaching a detached round, restoring a
    /// parked session) swaps `turns`, so the id stops matching and the capsule
    /// disappears with the conversation that earned it — the follow-up input comes
    /// back for the thread the user is actually looking at. Reopening the failed
    /// thread brings it back (the error turn persists with its id), which is right:
    /// the retry belongs to that round.
    var visibleAskError: AskError? {
        guard let error = askError, isOnScreen(answerID: error.answerID) else { return nil }
        return error
    }

    /// The pasteboard's `changeCount` as of the last moment the notch was *resting*
    /// (closed, or a fresh chat) — i.e. the value from *before* the current open. An
    /// Ask injects the clipboard when the live count has moved past this baseline,
    /// which is the signal that the user copied something for *this* session and a
    /// referential query ("summarize this") is about the thing they just copied.
    ///
    /// Crucially this is the *pre-open* value, NOT the count at the instant the panel
    /// opened: the user's intended flow is copy-THEN-open, so by open time the copy
    /// has already bumped the count. Baselining at open would swallow exactly the copy
    /// we want to catch. Instead we carry forward the resting count (see
    /// `pasteboardChangeCountAtRest`), so a copy made while the notch was closed still
    /// reads as "new" once it opens. A count that hasn't moved since rest means the
    /// clipboard is stale relative to this session, so we leave it alone. Re-baselined
    /// on a new chat so our own handoff write can't leak back in.
    private var pasteboardChangeCountAtOpen = NSPasteboard.general.changeCount

    /// The pasteboard's `changeCount` while the notch is *resting* — refreshed every
    /// time it fully closes, so the next open can baseline against the count from
    /// before the user's copy-then-open. Seeded at construction so the very first
    /// open (copy → open, no prior close) still has a sane pre-copy reference: the
    /// count as of app launch. `openPanel` copies this into `pasteboardChangeCountAtOpen`
    /// on the closed→open edge.
    private var pasteboardChangeCountAtRest = NSPasteboard.general.changeCount

    /// The encoded images riding the current thread, so follow-ups still see every
    /// screenshot from the opening question. Keyed by thread id so attachments
    /// never leak across conversations.
    private var threadImages: (threadID: UUID, images: [ChatImage])? = nil

    /// The live conversation rendered in the result view — alternating user and
    /// assistant `Turn`s. A follow-up appends to this rather than replacing it, so
    /// the whole thread stays on screen and (via `submit`) in the model's context.
    /// Empty while idle; the first submit seeds the first user + assistant turns.
    /// Backed by `conversation` (see `ConversationStore`): streaming writes
    /// publish through the store, never through the model's `objectWillChange`,
    /// so surfaces that don't render the thread are never invalidated by a chunk.
    let conversation = ConversationStore()
    /// The streaming answer's text (`LiveAnswerText`).
    let liveAnswer = LiveAnswerText()
    var turns: [Turn] {
        get { conversation.turns }
        set { conversation.turns = newValue }
    }

    /// The question shown in the result header — the *first* question of the
    /// thread, so the header labels the conversation as a whole. Empty when there's
    /// no conversation yet.
    var question: String { turns.first(where: { $0.role == "user" })?.text ?? "" }

    /// Whether a live backend is wired up (an API key is available for the
    /// selected provider). `false` means we're on the offline stub, in which case
    /// a follow-up can only ever return another placeholder — so the result view
    /// swaps the follow-up field for a "set up your model" call to action instead.
    /// Kept in sync by `AppDelegate` alongside `setService`.
    @Published var isConfigured = false

    /// Predicted next questions (`predictNextQuestion`), keyed by the answer
    /// turn each one follows. Kept whether or not the thread is on screen, so a
    /// round that finishes while the panel is folded, or a thread reopened
    /// later, still shows its suggestion. The follow-up field's placeholder
    /// shows the entry for the last answer on screen; Tab or Enter takes it.
    @Published private(set) var nextQuestions: [UUID: String] = [:]

    /// Tap-to-send replies for an answer that waits on the user's decision
    /// ("领 | 不领"), keyed like `nextQuestions`. Written by
    /// `predictNextQuestion` in place of a predicted question.
    @Published private(set) var quickReplies: [UUID: [String]] = [:]

    /// The quick replies for the settled last answer on screen, if any.
    var followUpQuickReplies: [String] {
        guard !threadIsAgentRun, let last = turns.last, last.role == "assistant",
              !last.streaming, !last.isError else { return [] }
        return quickReplies[last.id] ?? []
    }

    /// Send a quick reply as the user's next message.
    func sendQuickReply(_ reply: String) {
        guard mode == .result, !LicenseLock.isLocked else { return }
        text = reply
        submitCurrent()
    }

    /// The suggestion for the settled last answer on screen, if any.
    var followUpSuggestion: String? {
        guard let last = turns.last, last.role == "assistant",
              !last.streaming, !last.isError else { return nil }
        return nextQuestions[last.id]
    }

    /// Tab on an empty follow-up field: put the suggestion in the field to edit
    /// or send. Returns false when there is none. Called from the window's key
    /// monitor (`ContentView`), which takes Tab before the field sees it.
    #if DEBUG
    /// Screenshot aid (`NOTCH_DEMO_SHELL`): a question whose answer is in the
    /// middle of running `command` — the wait row names it, and with `confirm`
    /// the real confirmation card a flagged command gets is up under it.
    func _debugSeedShell(question: String, command: String, confirm: Bool) {
        let user = Turn(role: "user", text: question)
        var answer = Turn(role: "assistant", text: "")
        answer.streaming = true
        let line = command.split(separator: "\n").first.map(String.init) ?? command
        answer.toolActivity = L("agent.activity.runningTool", line.count > 48 ? line.prefix(48) + "…" : line)
        turns = [user, answer]
        mode = .result
        guard confirm else { return }
        let id = answer.id
        Task { [weak self] in _ = try? await self?.confirmShellCommand(answerID: id, command: command) }
    }
    #endif

    #if DEBUG
    /// Screenshot aid: a suggested next question for the last answer on screen
    /// (`NOTCH_DEMO_NEXT_Q`).
    func _debugSetNextQuestion(_ q: String) {
        guard let last = turns.last, last.role == "assistant" else { return }
        nextQuestions[last.id] = q
    }
    #endif

    func acceptFollowUpSuggestion() -> Bool {
        guard mode == .result, !hasText, let suggestion = followUpSuggestion else { return false }
        text = suggestion
        return true
    }


    @Published var showHistory = false {
        // Closing the recent list (from ANY of its 11+ callsites — fullClose,
        // newChat, collapseHistory, openHistory, settings, submit/submitNote/
        // submitReminder, …) drops any active filter, so reopening always starts on
        // the full unfiltered list. One didSet covers every path atomically.
        didSet {
            if !showHistory {
                historySearchQuery = ""
                showHistoryFilter = false
                historySourceFilter = nil
            }
        }
    }
    /// Whether the compact filter field is expanded below the RECENT header.
    /// Hidden by default so the list stays minimal; toggled from the filter icon.
    /// Cleared automatically when the list closes (see `showHistory`).
    @Published var showHistoryFilter = false
    /// Live substring filter for the recent list. Empty = show everything. Set by the
    /// `HistorySearchField` that appears above the rows once the list is long enough
    /// to need it; cleared automatically when the list closes (see `showHistory`).
    @Published var historySearchQuery = "" {
        // Filtering reshuffles which rows exist, so a stale keyboard highlight could
        // point at a now-hidden (or shifted) row. Release it on every query change;
        // the next ↓ re-selects row 0 of the freshly filtered slice.
        didSet {
            if historySearchQuery != oldValue { highlightedHistoryIndex = nil }
            if !historySearchQuery.isEmpty { noteUserTyping() }
            filteredHistoryCache = nil
            agentFilteredHistoryCache = nil
            chatFilteredHistoryCache = nil
        }
    }
    /// Source filter for the recent list — `nil` shows everything. Set from the
    /// manage menu's filter chips (Note / Remind / Ask); cleared automatically
    /// when the list closes (see `showHistory`).
    @Published var historySourceFilter: HistoryItem.Source? = nil {
        // Same reasoning as `historySearchQuery`: filtering reshuffles which rows
        // exist, so a stale keyboard highlight could point at a hidden row.
        didSet {
            if historySourceFilter != oldValue { highlightedHistoryIndex = nil }
            filteredHistoryCache = nil
            chatFilteredHistoryCache = nil
        }
    }
    /// Whether the inline settings panel is showing in place of the recent list.
    /// The gear (and ⌘,) flip this, and the idle view swaps the RECENT block for the settings form when it's true.
    @Published var showSettings = false {
        didSet { if oldValue && !showSettings { returnToThreadAfterSidePage() } }
    }
    /// The "What's New" release-notes panel — ⌘↵ (and the input-row cue) flip this.
    /// Like settings, it owns the whole idle body when true and the back chevron /
    /// Esc returns to the prompt. Mutually exclusive with `showSettings`.
    @Published var showWhatsNew = false {
        didSet { if oldValue && !showWhatsNew { returnToThreadAfterSidePage() } }
    }

    /// Settings and What's New draw on the idle page, so opening one from a
    /// thread sets `mode = .idle` and leaves `turns` loaded. Closed, that page
    /// was an idle prompt holding a thread: the pull needs no turns and the
    /// collapse needs `.result`, so neither ran. Closing one goes back to the
    /// thread it was opened from.
    private func returnToThreadAfterSidePage() {
        guard open, !showSettings, !showWhatsNew, mode == .idle, !turns.isEmpty,
              threadPullProgress == nil else { return }
        mode = .result
    }
    /// Arms the destructive "Clear recent history?" confirmation. Lives on the
    /// model (not the view) so the Clear pill can raise it while the centered
    /// confirmation card is mounted on the *island* — so it sits in the middle of
    /// the whole glass panel rather than anchored under the pill near the bottom.
    @Published var confirmingClear = false
    /// Whether Settings is asking before it disconnects a signed-in account.
    /// On the model so the panel's Esc dismisses the card first.
    @Published var confirmingDisconnect = false
    /// The Force Click rung the user picked while macOS's own force-click lookup
    /// is still armed — held here, unapplied, until `ForceClickLookupDialog`
    /// gets an answer. Lives on the model (not `InlineSettingsView`) for the same
    /// reason `confirmingClear` does: the card is mounted on the *island*, so its
    /// scrim covers the whole glass panel instead of stopping at the settings
    /// body's bounds and leaving the panel's padding uncovered.
    @Published var forceClickLookupConflict: ForceClickPressure?
    /// The armed Force Click rung, mirrored so the Settings slider and the dialog
    /// (which now lives outside Settings) read and write one value.
    @Published var forceClickPressure: ForceClickPressure = .current

    /// Arm a rung, or hold it back. macOS's own force-click lookup listens for the
    /// very same press, so with both live a hard click opens the system's
    /// dictionary panel over ours — and there is no API to clear that preference,
    /// only to read it. So when it is on, the rung is held (the slider stays put)
    /// and `ForceClickLookupDialog` hands the user over to System Settings; every
    /// other case applies straight away.
    func selectForceClickPressure(_ newValue: ForceClickPressure) {
        guard newValue != forceClickPressure else { return }
        applyForceClickPressure(newValue)
    }

    func applyForceClickPressure(_ newValue: ForceClickPressure) {
        forceClickPressure = newValue
        ForceClickPressure.current = newValue
    }
    /// Armed for the length of a confirmed Clear, and read by the recent rows to
    /// pick their removal transition. A single right-click → Delete slides *one*
    /// row out sideways, which reads as "that one, gone"; the same motion played
    /// by five or twelve rows at once reads as a curtain wipe. So a bulk clear
    /// dissolves its rows in place instead and lets the gap close on the spring.
    ///
    /// It has to be a separate beat from the removal: SwiftUI takes a removal
    /// transition from the view's LAST render before it disappears, so setting
    /// this in the same transaction that empties the array would still play the
    /// single-delete slide.
    @Published var bulkClearing = false
    /// The open settings category (raw value of `InlineSettingsView.Section`),
    /// held here rather than as view-local `@State` so it survives the panel
    /// subtree rebuild an App Language switch triggers (root `.id(loc.language)`).
    /// Without this, switching language while in General would snap back to Model.
    @Published var settingsSection: String = "Model"
    /// Which recent row the keyboard has highlighted while navigating the list
    /// with ↑/↓. `nil` means nothing is highlighted yet — the list may be open
    /// (revealed by mouse) but the caret is still in the input. The first ↓
    /// promotes this to `0`. Indexes into the *visible* slice (`recentVisible`).
    @Published var highlightedHistoryIndex: Int? = nil
    @Published private(set) var history: [HistoryItem] = [] {
        // The archive is one of the three inputs of `filteredHistory` — see the
        // cache note there.
        didSet {
            filteredHistoryCache = nil
            agentFilteredHistoryCache = nil
            chatFilteredHistoryCache = nil
            historyBucketCounts = nil
        }
    }

    /// Shell-style ↑/↓ history recall cursor for the idle prompt. `nil` means no
    /// recall session is in flight (the user is editing normally). Once ↑ pulls a
    /// past question into the box this holds the index into `recallQuestions` (the
    /// dedup'd list, NOT raw `history`) that's shown, so a further ↑ steps older and
    /// ↓ steps newer. Any real keystroke resets it to `nil` (see `text.didSet`), so
    /// recall never fights live editing.
    private var historyRecallIndex: Int? = nil

    /// The question strings ↑/↓ recall walks, newest first — the active bucket's
    /// `history` values with **adjacent duplicates collapsed** (bash `ignoredups`). Asking the
    /// same thing twice in a row leaves one entry here, so ↑ never fills the same
    /// line twice running and the "x / total" counter counts distinct consecutive
    /// questions. Non-adjacent repeats (asked A, then B, then A again) are kept —
    /// only *consecutive* duplicates fold, matching "连续两条相同" exactly.
    private var recallQuestions: [String] {
        var out: [String] = []
        for item in history where
            (agentComposeActive ? item.source == .agent : item.source != .agent) {
            // `history` is newest-first; recall stays inside the active bucket.
            if out.last != item.q { out.append(item.q) }
        }
        return out
    }
    /// Set while `recallPreviousQuestion`/`recallNextQuestion` write `text`
    /// themselves, so the `text.didSet` reset doesn't mistake the recall's own fill
    /// for the user typing and immediately cancel the session.
    private var isRecallingText = false
    /// Whether a ↑/↓ recall session is currently active — the idle prompt's
    /// `PromptField` uses this to keep routing ↑/↓ to recall even after the box is
    /// no longer empty (so "press ↑ again to go further back" works).
    var isRecallingHistory: Bool { historyRecallIndex != nil }

    /// Where the ↑/↓ recall cursor currently sits, for the little "3 / 12" counter
    /// the idle prompt shows in place of the clipboard quote while recalling.
    /// `pos` is 1-based (newest = 1); `total` is the history depth, both capped at
    /// 99 so the readout never overflows its slot. `nil` when no recall is active.
    var recallPosition: (pos: Int, total: Int)? {
        guard let i = historyRecallIndex else { return nil }
        return (min(i + 1, 99), min(recallQuestions.count, 99))
    }

    /// A tick that bumps on every successful ↑/↓ recall step, carrying the step's
    /// direction. The idle input row observes it to fire a small directional
    /// slide-in as the recalled question swaps in: `.older` (↑) slides down from
    /// above, `.newer` (↓) slides up from below. Purely a view cue — never
    /// persisted, and it doesn't gate any behaviour.
    enum RecallDirection { case older, newer }
    @Published private(set) var recallPulse: (n: Int, dir: RecallDirection) = (0, .older)
    private func pulseRecall(_ dir: RecallDirection) {
        recallPulse = (recallPulse.n + 1, dir)
    }

    /// How many recent rows the *notch* list keeps — the compact quick-access slice.
    /// The full archive is retained on disk without limit (see `saveHistory`); the
    /// notch stays light by rendering only the newest `notchRecentCap`. Everything
    /// older is one click away in the standalone History window (`archiveVisible`).
    static let notchRecentCap = 100

    /// The recent items rendered in the *notch* list — the newest `notchRecentCap`
    /// of the (filtered) history, not the whole archive. The list scrolls, and
    /// keyboard nav auto-scrolls the highlight into view, so every visible item is
    /// reachable. Keyboard navigation indexes into THIS, so highlight bounds and the
    /// rendered rows can never drift apart. Older items live in the History window.
    ///
    /// A run whose task is still in the agent tray is already on screen as its
    /// status row (settled card, or a live re-run), directly above this list —
    /// so its filed record is held back here rather than stacking the same title
    /// twice. Dismissing the card reveals the record row; the archive window
    /// (`archiveVisible`) never hides it. (Freshness rides on views also
    /// observing `AgentTaskManager`, whose task changes re-render them.)
    var recentVisible: [HistoryItem] {
        let trayIDs = Set(AgentTaskManager.shared.tasks.map(\.id))
        guard !trayIDs.isEmpty else {
            return Array(recentFilteredHistory.prefix(NotchModel.notchRecentCap))
        }
        return Array(recentFilteredHistory.lazy.filter { !trayIDs.contains($0.id) }
            .prefix(NotchModel.notchRecentCap))
    }

    /// The Debug split browser is one combined Chat + Agent ledger. Keep its data
    /// contract here so rendering, keyboard navigation, search and destructive
    /// actions all address the same ordered ids instead of quietly falling back to
    /// the compose bucket's `recentVisible` slice.
    var unifiedRecentAgentTasks: [AgentTaskManager.AgentTask] {
        let query = historySearchQuery
        return AgentTaskManager.shared.tasks.reversed().filter { task in
            guard !query.isEmpty else { return true }
            if task.prompt.localizedCaseInsensitiveContains(query) { return true }
            return history.first(where: { $0.id == task.id })?
                .displayTitle.localizedCaseInsensitiveContains(query) == true
        }
    }

    var unifiedRecentVisible: [HistoryItem] {
        let trayIDs = Set(AgentTaskManager.shared.tasks.map(\.id))
        let query = historySearchQuery
        return Array(history.lazy.filter { item in
            !trayIDs.contains(item.id)
                && (query.isEmpty
                    || item.displayTitle.localizedCaseInsensitiveContains(query))
        }.prefix(Self.notchRecentCap))
    }

    var unifiedRecentIDs: [UUID] {
        unifiedRecentAgentTasks.map(\.id) + unifiedRecentVisible.map(\.id)
    }

    /// Unique rows before the 100-item notch cap. A settled task and its filed
    /// history item share an id and count once.
    var unifiedHistoryCount: Int {
        let trayIDs = Set(AgentTaskManager.shared.tasks.map(\.id))
        return trayIDs.count + history.lazy.filter { !trayIDs.contains($0.id) }.count
    }

    /// The FULL filtered history, newest-first — every retained item, uncapped.
    /// Backs the standalone History window so nothing captured is ever out of reach.
    var archiveVisible: [HistoryItem] { filteredHistory }

    /// Settled conversations created by the Force Touch popup, newest first.
    /// This is the popup's private drawer rather than another Chat/Agent bucket,
    /// so it never inherits those surfaces' search or source filters.
    var forceTouchHistory: [HistoryItem] {
        history.filter { $0.origin == .forceTouch && !$0.pending && $0.source.isThread }
    }

    /// The unsearched size of the bucket currently owning Recent. Agent compose
    /// sees only agent conversations; Chat owns Ask / Notes / Reminders.
    /// Footer affordances use this instead of the global archive count so an Agent
    /// list never advertises rows that are outside its scope.
    var recentScopeHistoryCount: Int {
        let counts = bucketCounts
        return agentComposeActive ? counts.agent : counts.chat
    }

    /// Rows per bucket, counted once per change to `history`. NotchBody reads
    /// `recentScopeHistoryCount` several times per body evaluation, and a
    /// count that walked the archive each time grew with the archive.
    private var historyBucketCounts: (chat: Int, agent: Int)? = nil

    private var bucketCounts: (chat: Int, agent: Int) {
        if let cached = historyBucketCounts { return cached }
        // Chat counts what the Sub-thread list shows (`isListedSubThread`);
        // Agent counts the code-threads.
        let loopThreads = Set(ChatLoopManager.shared.loops.map(\.threadID))
        var agent = 0
        var chat = 0
        for item in history {
            if item.source == .agent { agent += 1 }
            else if isListedSubThread(item, loopThreads: loopThreads) { chat += 1 }
        }
        let counts = (chat: chat, agent: agent)
        historyBucketCounts = counts
        return counts
    }

    /// Memoized `filteredHistory`, invalidated by the didSets of its only three
    /// inputs (`history`, `historySourceFilter`, `historySearchQuery`). The filter
    /// walks the whole archive — which is unbounded and grows with months of use —
    /// while `recentVisible` is read several times per NotchBody body evaluation,
    /// so without the memo every unrelated re-render re-filtered the full archive.
    private var filteredHistoryCache: [HistoryItem]? = nil

    /// Separate because Agent ignores the Ask-side source filter while sharing its
    /// text query. Keeping two caches prevents the standalone archive / Ask ledger
    /// from inheriting Agent's implicit source scope.
    private var agentFilteredHistoryCache: [HistoryItem]? = nil

    /// Chat's slice of `filteredHistory`, invalidated with it.
    private var chatFilteredHistoryCache: [HistoryItem]? = nil

    private var recentFilteredHistory: [HistoryItem] {
        if agentComposeActive {
            if let cached = agentFilteredHistoryCache { return cached }
            var items = history.filter { $0.source == .agent }
            if !historySearchQuery.isEmpty {
                items = items.filter {
                    $0.displayTitle.localizedCaseInsensitiveContains(historySearchQuery)
                }
            }
            agentFilteredHistoryCache = items
            return items
        }

        // Chat is a sibling bucket, not the old all-source ledger: Agent rows
        // never bleed into it. The optional source filter can only narrow within
        // Ask / Notes / Reminders.
        if let cached = chatFilteredHistoryCache { return cached }
        // Sub-threads only. The main thread is reached from the resting notch;
        // threads from before sub-threads stay in the archive.
        let loopThreads = Set(ChatLoopManager.shared.loops.map(\.threadID))
        let items = filteredHistory.filter { isListedSubThread($0, loopThreads: loopThreads) }
        chatFilteredHistoryCache = items
        return items
    }

    /// A row the Sub-thread list shows: every running or filed thread outside
    /// the main thread, including the clipboard copy thread and loop threads.
    func isListedSubThread(_ item: HistoryItem, loopThreads: Set<UUID>) -> Bool {
        guard item.source == .ask, !item.mainThread else { return false }
        return item.subThread || item.id == copyThreadID || loopThreads.contains(item.id)
    }

    /// Whether `id` belongs to a sub-thread (including copy thread and loop
    /// sub-threads). Sub-threads open in the right-side drawer, never full-screen
    /// in place of the main thread.
    func isSubThreadID(_ id: UUID) -> Bool {
        let loopThreads = Set(ChatLoopManager.shared.loops.map(\.threadID))
        if let item = history.first(where: { $0.id == id }) {
            return isListedSubThread(item, loopThreads: loopThreads)
        }
        return id == copyThreadID || loopThreads.contains(id)
    }

    /// Sub-threads, newest first, for the model's thread index
    /// (`create_thread` / `move_to_thread`).
    var subThreads: [HistoryItem] {
        let loopThreads = Set(ChatLoopManager.shared.loops.map(\.threadID))
        // A new task's row is still pending while its first round runs.
        return history.filter {
            (!$0.pending || taskRuns[$0.id] != nil) && isListedSubThread($0, loopThreads: loopThreads)
        }
    }

    /// The global filter pipeline retained for the standalone all-history archive.
    /// The notch's two bucket scopes live in `recentFilteredHistory`.
    private var filteredHistory: [HistoryItem] {
        if let cached = filteredHistoryCache { return cached }
        var items = history
        if let source = historySourceFilter {
            items = items.filter { $0.source == source }
        }
        if !historySearchQuery.isEmpty {
            items = items.filter {
                $0.displayTitle.localizedCaseInsensitiveContains(historySearchQuery)
            }
        }
        filteredHistoryCache = items
        return items
    }

    // MARK: - Archive as context (search_history)

    /// Answer one `search_history` call: the slice of the user's own archive the
    /// model asked for, flattened to the digest rows it actually reads.
    ///
    /// Deliberately NOT `filteredHistory`: that pipeline serves the on-screen list
    /// (its inputs are the UI's own filter chips, and its text match only looks at
    /// `displayTitle`, so a keyword that appears in the body of a note finds
    /// nothing). This one is a real content search over the whole row, and it must
    /// never be perturbed by — or perturb — whatever the user has typed into the
    /// Recent filter field.
    ///
    /// Two rows are always withheld:
    ///  • **`pending`** — the question being answered right now is parked in
    ///    `history` the instant it's submitted (`parkPending`), so without this the
    ///    model would find the very question it is currently answering and report
    ///    it back as a past activity.
    ///  • **the thread on screen** — already in the wire context verbatim; the tool
    ///    exists for what's *outside* the current conversation.
    /// `offWire` is the thread's own earlier exchanges that this round did
    /// not send (past `wireContextCharBudget`). The thread's row is withheld as the current
    /// thread, so without them those turns could not be found at all.
    func searchArchive(_ query: HistoryQuery, offWire: [HistoryItem] = []) -> HistoryDigest {
        Self.archiveDigest(query, in: history + offWire, currentThread: threadHistoryID)
    }

    /// The query itself, as a pure function of (request, rows) — so it can be
    /// exercised against fixtures and against a real `history.json` without
    /// standing up a `NotchModel` (see `scripts/history_eval`). `nonisolated`
    /// because nothing here touches this object's state: the two rows the instance
    /// method withholds are passed in, not read.
    nonisolated static func archiveDigest(_ query: HistoryQuery,
                                          in items: [HistoryItem],
                                          currentThread: UUID?) -> HistoryDigest {
        let cal = Calendar.current
        // `until` names a whole day, so the bound is the START of the following day
        // and the comparison is strictly-less — otherwise "until today" would drop
        // everything after 00:00 today, i.e. all of today.
        let lowerBound = query.since.map { cal.startOfDay(for: $0) }
        let upperBound = query.until
            .flatMap { cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: $0)) }

        // The main thread is one row holding months of questions, and it is
        // usually the thread being asked from, which the filter below skips.
        // Its questions are searched one by one instead, each with its own
        // send time: "what did we say about the Spain visa yesterday" asked in
        // the main thread would otherwise find nothing at all.
        var threadRows: [(date: Date, row: HistoryDigestRow)] = []
        if query.kind == nil || query.kind == HistoryItem.Source.ask.rawValue {
            for item in items where item.mainThread {
                let turns = item.conversation
                // The question being answered now is not history yet.
                let end = item.id == currentThread ? max(0, turns.count - 2) : turns.count
                for i in 0..<end where turns[i].role == "user" && !turns[i].isLocal {
                    guard let sent = turns[i].sentAt else { continue }
                    if let lower = lowerBound, sent < lower { continue }
                    if let upper = upperBound, sent >= upper { continue }
                    let answer = i + 1 < end && turns[i + 1].role == "assistant" ? turns[i + 1].text : ""
                    if let needle = query.text, !needle.isEmpty,
                       !turns[i].text.localizedCaseInsensitiveContains(needle),
                       !answer.localizedCaseInsensitiveContains(needle) { continue }
                    let flat = { (text: String) in text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                    threadRows.append((sent, HistoryDigestRow(
                        date: sent, kind: "ask",
                        headline: String(flat(turns[i].text).prefix(HistoryDigestRow.headlineCap)),
                        body: nil,
                        answer: String(flat(answer).prefix(HistoryDigestRow.answerCap)))))
                }
            }
        }

        let matches = items.lazy.filter { item in
            guard !item.pending, !item.mainThread else { return false }
            guard item.id != currentThread else { return false }
            if let kind = query.kind, item.source.rawValue != kind { return false }
            if let lower = lowerBound, item.t < lower { return false }
            if let upper = upperBound, item.t >= upper { return false }
            guard let needle = query.text, !needle.isEmpty else { return true }
            return item.matchesArchiveSearch(needle)
        }

        // `history` is maintained newest-first (every write inserts at 0), but sort
        // explicitly rather than lean on that — the digest states "newest first" to
        // the model, and a row that ever lands out of order would make it misread
        // the chronology it's summarizing.
        let ordered = (matches.map { ($0.t, $0.digestRow) } + threadRows.map { ($0.date, $0.row) })
            .sorted { $0.0 > $1.0 }
        // The full match count rides along, not just the capped slice: it's what
        // lets the digest admit it was truncated (see `HistoryDigest`).
        return HistoryDigest(rows: ordered.prefix(query.limit).map(\.1),
                             totalMatches: ordered.count)
    }

    private var ai: AIService
    /// The rounds streaming on the current screen, oldest first. A follow-up
    /// sent while an answer streams runs beside it; Esc stops them all.
    private var tasks: [Task<Void, Never>] = []
    /// The task of each on-screen round in flight, by its answer turn's id.
    private var answerTasks: [UUID: Task<Void, Never>] = [:]
    /// Detached prompt-shortcut rounds leave the panel's `task` slot so they can
    /// stream headlessly. Keep their handles by thread id so a repeated shortcut
    /// can supersede its previous translation in the same compact window.
    private var compactRoundTasks: [UUID: Task<Void, Never>] = [:]
    /// Holds the auto-dismiss timer for the "Saved to Notes" cue so a rapid second
    /// save cancels the first one's fade rather than letting them overlap.
    private var noteCueTask: Task<Void, Never>?
    /// The legacy UserDefaults key the archive used to live under. Only read for
    /// the one-time migration to the archive file (see `readHistoryFromDisk`);
    /// never written anymore.
    private static let historyKey = "notch_history"

    /// Stable id for the conversation currently on screen, so a follow-up updates
    /// the *same* recent-list row instead of inserting a new one each turn. Reset
    /// whenever a fresh thread begins (first question, new chat, reopened item).
    private(set) var threadHistoryID = UUID()

    init(ai: AIService = StubAIService()) {
        self.ai = ai
        RestingResult.shared.model = self
        loadHistoryAsync()
        startClipboardSense()
        ProactiveEngine.shared.start(model: self)
        refreshAgentSkills()
        bindChatLoops()
        AnswerLinks.report = { GlassToastCenter.shared.show(GlassToastItem(kind: .error, title: $0)) }
        // A debounced archive write may still be pending when the user quits;
        // flush it synchronously so a ⌘Q moments after an answer can't lose the
        // newest row.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushHistorySave() }
        }
        // The other half of `rearmPersistedAgentBucket`'s "not yet" rule: it declines
        // to judge a restored bucket while the CLI probes are still in flight, so the
        // moment they land it has to be asked again — otherwise an engine that really
        // did go away would stay armed for the whole session.
        NotificationCenter.default.addObserver(
            forName: .cliAvailabilityResolved, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rearmPersistedAgentBucket() }
        }
    }

    deinit {
        senseTimer?.invalidate()
        agentSkillsTask?.cancel()
    }

    /// Swap the backend at runtime — used when the user saves an API key in
    /// Settings, so the next question goes live without an app restart.
    func setService(_ service: AIService) {
        ai = service
    }

    var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: - Handoff

    /// Compress the on-screen conversation into a single portable block the user can
    /// paste into a full chat (ChatGPT, Claude, …) to pick up exactly where the
    /// notch left off — copied to the clipboard so the handoff is one click. Plain
    /// Q/A transcript with a short framing line; no app-specific markup so it drops
    /// cleanly into any assistant.
    @discardableResult
    func copyHandoffContext() -> String {
        var lines = ["Here's a conversation I'd like to continue. Please pick up from the last answer.\n"]
        var round = 0
        for turn in turns {
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if turn.role == "user" {
                round += 1
                lines.append("Q\(round): \(body)")
            } else {
                lines.append("A\(round): \(body)\n")
            }
        }
        let text = lines.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        return text
    }

    /// Re-sync the clipboard baseline after Notch itself wrote to the pasteboard
    /// from *within* an open panel — e.g. the per-code-block copy button. Without
    /// this, that in-app write bumps `changeCount` past `pasteboardChangeCountAtOpen`,
    /// and `clipboardContextIfEligible()` would then mistake the user's own just-copied
    /// code for "something they copied to ask about" and silently inject it into the
    /// next Ask. Same one-line re-baseline `newChat()` uses after a handoff copy.
    func rebaselineClipboardAfterInAppWrite() {
        pasteboardChangeCountAtOpen = NSPasteboard.general.changeCount
        senseLastChangeCount = pasteboardChangeCountAtOpen
    }

    // MARK: - Clipboard sense (copy → hint on the resting notch → ⌘C again to file)

    /// The copy-sense lifecycle, rendered by the resting notch's left extension
    /// (the same strip the busy dots use). `hinting` = the copied text read as a
    /// note/reminder and the notch is offering it — press ⌘C again to file it.
    /// `saving`/`saved`/`failed` narrate the write after a confirm. Every stage is
    /// only *visible* while the panel is closed; opening the panel hands the same
    /// clip to the in-panel capture chip instead.
    enum ClipboardSense: Equatable {
        case idle
        case hinting(panel: Panel)

        /// An offer is up and waits for the confirming ⌘C.
        var isOffer: Bool {
            switch self {
            case .hinting: return true
            default: return false
            }
        }
        case saving(panel: Panel)
        case saved(panel: Panel)
        /// A copy was acted on; the ear shows the model's emoji for it.
        case done(emoji: String)
        case failed
    }
    @Published private(set) var clipboardSense: ClipboardSense = .idle

    /// Whether the resting notch watches the clipboard at all (Settings → Tools).
    /// On by default; turning it off tears down any visible hint immediately. The
    /// in-panel capture chip is unaffected — this only governs the closed-notch
    /// pre-sensing.
    @Published var copySenseEnabled: Bool =
        UserDefaults.standard.object(forKey: NotchModel.copySenseKey) as? Bool ?? true
    {
        didSet {
            UserDefaults.standard.set(copySenseEnabled, forKey: NotchModel.copySenseKey)
            if !copySenseEnabled { senseReset() }
            syncClipboardSenseTimer()
        }
    }
    private static let copySenseKey = "copySenseEnabled"

    /// Whether background work flexes the resting notch's busy ears. Off for
    /// everyone; Settings no longer offers the switch.
    let liveActivityEnabled = false

    /// Unified threads, always on: each question from the idle prompt is a
    /// follow-up on one main thread — one Recent row — and the idle prompt
    /// shows the end of its newest answer (`mainThreadPeek`).
    @Published var unifiedThreadsEnabled = true {
        // Recent hides the main thread only while unified threads is on.
        didSet {
            chatFilteredHistoryCache = nil
            historyBucketCounts = nil
        }
    }

    // MARK: - Unified threads guide

    /// The one-time guide that turns unified threads on for an account holding
    /// a gift. It starts as an invitation in the peek's slot. Its Start button
    /// opens a main thread the app writes itself: what unified threads does, a
    /// link as answers show it, and the model this conversation uses, with End
    /// tour and two small options under it. Nil when not showing. Ends on End
    /// tour, on the next question sent, or when unified threads is turned off
    /// before Start.
    struct UnifiedIntro: Equatable {
        /// The Ask selection before Start moved it to Auto. Nil when Ask was
        /// already on Auto, so the card offers no model choice.
        struct PreviousModel: Equatable {
            var provider: Provider
            var storedModel: String
            var nonoStoredModel: String
            var name: String
        }

        var previous: PreviousModel?
        /// The guide's thread and the answer the choice card hangs under, once
        /// Start was pressed.
        var threadID: UUID?
        var answerID: UUID?
        /// The answer the choices have been shown under, once their pause after
        /// its last bubble has passed.
        var endShownFor: UUID?
    }

    @Published private(set) var unifiedIntro: UnifiedIntro?

    private static let unifiedIntroDoneKey = "unifiedThreadsIntroShown"
    static let unifiedIntroAutoModel = "auto-us"
    /// The release the guide introduces.
    static let unifiedIntroVersion = "0.9.0"
    private static let unifiedIntroLink = "https://notch.website/releases.html"

    static var unifiedIntroAutoName: String {
        ModelRatings.prettyName(for: unifiedIntroAutoModel, provider: .nono)
    }

    /// Show the invitation when the account has a gift and unified threads is
    /// off. Shown once per install; `NOTCH_DEMO_UNIFIED_INTRO=1` shows it on
    /// every launch, and `=thread` also presses Start.
    func maybeStartUnifiedIntro() {
        guard unifiedIntro == nil, welcomeGuide == nil, autoRetire == nil else { return }
        let demo = ProcessInfo.processInfo.environment["NOTCH_DEMO_UNIFIED_INTRO"]
        let forced = demo == "1" || demo == "thread"
        if !forced {
            guard !UserDefaults.standard.bool(forKey: Self.unifiedIntroDoneKey),
                  !promptHasDraft,
                  !unifiedThreadsEnabled,
                  !OnboardingService.shared.showIntro,
                  Provider.offered.contains(.nono),
                  NoNoAccount.shared.snapshot?.hasGift == true
            else { return }
            UserDefaults.standard.set(true, forKey: Self.unifiedIntroDoneKey)
        }
        unifiedThreadsEnabled = true
        unifiedIntro = UnifiedIntro()
        // The guide stands in for this version's What's New chip.
        WhatsNewService.shared.markSeen()
        if demo == "thread" { startUnifiedIntro() }
    }

    /// Whether the guide's thread is on screen with the guide still running. Its
    /// follow-up field is locked until the guide ends, so a typed line cannot
    /// land in the middle of the guide's messages.
    var unifiedIntroLocksInput: Bool {
        guard let threadID = unifiedIntro?.threadID else { return false }
        return threadHistoryID == threadID && mode == .result
    }

    /// The invitation's ×: close it without the tour. Unified threads stays on.
    func dismissUnifiedIntro() {
        guard unifiedIntro?.threadID == nil else { return }
        unifiedIntro = nil
    }

    /// The invitation's Start: move Ask to Auto, and open the guide's thread as
    /// the main thread with its answer landing bubble by bubble.
    func startUnifiedIntro() {
        guard var intro = unifiedIntro, intro.threadID == nil else { return }
        // The guide does not change the main model: only the notch's model
        // menu does.

        let version = Self.unifiedIntroVersion
        let invite = Turn.local(role: "assistant", parts: [.key("unifiedIntro.invite", .string(version))])
        var start = Turn.local(role: "user", parts: [.key("unifiedIntro.start")])
        // A round of its own, so copies made before it are not drawn
        // under it (`copyThreadMarks`).
        start.sentAt = Date()
        let bubbleParts: [Turn.LocalizedPart] = [
            .key("unifiedIntro.b1", .string(version)),
            .key("unifiedIntro.b2"),
            .key("unifiedIntro.b3"),
            .raw(Self.unifiedIntroLink),
            .key("unifiedIntro.about", .string(Self.unifiedIntroAutoName)),
        ] + Self.unifiedIntroCostParts(switched: intro.previous != nil)
        let bubbles = bubbleParts.map(\.resolved)
        var answer = Turn.local(role: "assistant", parts: Array(bubbleParts[..<2]), streaming: true)
        answer.sharedLinks = [Self.unifiedIntroLink]

        // One main thread: the guide's row takes the flag from any older one.
        for i in history.indices where history[i].mainThread { history[i].mainThread = false }
        let id = UUID()
        var settled = answer
        settled.localizedParts = bubbleParts
        settled.text = bubbles.joined(separator: "\n\n")
        settled.streaming = false
        var item = HistoryItem(id: id, q: start.text, a: settled.text, t: Date(),
                               turns: [invite, start, settled])
        item.title = L("unifiedIntro.title", version)
        item.mainThread = true
        history.insert(item, at: 0)
        saveHistory()

        turns = [invite, start, answer]
        threadHistoryID = id
        mode = .result
        intro.threadID = id
        intro.answerID = answer.id
        unifiedIntro = intro
        streamUnifiedIntro(answer.id, bubbles: bubbles, parts: bubbleParts, written: 2)
        reactToGuideLine(start.id, threadID: id, emoji: "👌")
    }

    /// Notchi's reaction on a guide's Start line, put on once the guide's
    /// thread is on screen, with the haptic and tapback tone of a reaction.
    private func reactToGuideLine(_ id: UUID, threadID: UUID, emoji: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            if let h = self.history.firstIndex(where: { $0.id == threadID }) {
                var thread = self.history[h].conversation
                if let t = thread.firstIndex(where: { $0.id == id }) {
                    thread[t].reaction = emoji
                    self.history[h].turns = thread
                    self.saveHistory()
                }
            }
            guard let i = self.turns.firstIndex(where: { $0.id == id }) else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                self.turns[i].reaction = emoji
            }
            Haptics.alignment()
            MessageTone.play(MessageTone.tapback(for: emoji))
        }
    }

    /// The pause between the guide's last bubble landing and its choices
    /// showing.
    static let unifiedIntroEndPause: TimeInterval = 1.5

    /// Show the guide's choices under `answerID`.
    func showUnifiedIntroEnd(_ answerID: UUID) {
        guard var intro = unifiedIntro, intro.answerID == answerID else { return }
        intro.endShownFor = answerID
        unifiedIntro = intro
    }

    /// The guide's answer grows a message at a time, each after the one before
    /// could be read, the way a streamed answer grows. Given whole, the result
    /// page laid out for the full text while the bubbles were still landing.
    /// The text runs one message ahead of the screen: while streaming,
    /// `BubblePacer` holds the newest text bubble back until the next arrives,
    /// and lands the last one when the stream ends.
    /// `onEnd` runs once the last bubble is in, or when the answer has left the
    /// screen.
    private func streamUnifiedIntro(_ id: UUID, bubbles: [String],
                                    parts: [Turn.LocalizedPart]? = nil,
                                    written: Int,
                                    pace: ((String) -> TimeInterval)? = nil,
                                    onEnd: (() -> Void)? = nil) {
        let bubble = bubbles[written - 2]
        let delay = pace?(bubble) ?? Self.unifiedIntroReadingTime(bubble)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let i = self.turns.firstIndex(where: { $0.id == id }) else {
                onEnd?()
                return
            }
            if written < bubbles.count {
                if let parts {
                    let slice = Array(parts[..<(written + 1)])
                    self.turns[i].localizedParts = slice
                    self.turns[i].text = slice.map(\.resolved).joined(separator: "\n\n")
                } else {
                    self.turns[i].text = bubbles[..<(written + 1)].joined(separator: "\n\n")
                }
                self.streamUnifiedIntro(id, bubbles: bubbles, parts: parts, written: written + 1,
                                        pace: pace, onEnd: onEnd)
            } else {
                self.turns[i].streaming = false
                onEnd?()
            }
        }
    }

    /// How long one of the guide's messages takes to read: a second, plus its
    /// length at 20 characters a second, 9 in Chinese, Japanese and Korean. A
    /// link card gets a look of two and a half seconds.
    private static func unifiedIntroReadingTime(_ bubble: String) -> TimeInterval {
        if bubble.hasPrefix("http") { return 2.5 }
        // About 220 words a minute in English, 8 characters a second in
        // CJK, plus a second to notice a new bubble.
        let perSecond: Double
        switch Localization.shared.language.resolved {
        case .zhHans, .zhHant, .ja, .ko: perSecond = 8
        default: perSecond = 18
        }
        return 1.0 + Double(bubble.count) / perSecond
    }

    /// The guide's last bubble: that Auto is now the default model, and that
    /// the gift pays for it. Empty when neither applies.
    private static func unifiedIntroCostParts(switched: Bool) -> [Turn.LocalizedPart] {
        let gift = NoNoAccount.shared.snapshot?.hasGift == true
        switch (switched, gift) {
        case (true, true): return [.key("unifiedIntro.switched.free")]
        case (true, false): return [.key("unifiedIntro.switched")]
        case (false, true): return [.key("unifiedIntro.free")]
        case (false, false): return []
        }
    }

    /// The guide's choices: End tour, End tour with Ask back on the model it
    /// used before Start, and a small option to go back to separate threads.
    /// The small option leaves the two End tour buttons on offer.
    enum UnifiedIntroEnding { case end, previous, separate }

    /// A choice from the guide's end. It goes into the thread as the user's
    /// line, and the app answers it.
    func finishUnifiedIntro(_ ending: UnifiedIntroEnding) {
        guard var intro = unifiedIntro, let threadID = intro.threadID else { return }
        let linePart: Turn.LocalizedPart
        let replyPart: Turn.LocalizedPart
        switch ending {
        case .end:
            linePart = .key("unifiedIntro.end")
            replyPart = .key("unifiedIntro.reply.auto", .string(Self.unifiedIntroAutoName))
        case .previous:
            guard let previous = intro.previous else { return }
            linePart = .key("unifiedIntro.endKeeping", .string(previous.name))
            replyPart = .key("unifiedIntro.reply.previous", .string(previous.name))
        case .separate:
            guard unifiedThreadsEnabled else { return }
            linePart = .key("unifiedIntro.separate")
            replyPart = .key("unifiedIntro.reply.separate")
        }

        var question = Turn.local(role: "user", parts: [linePart])
        question.sentAt = Date()
        let answer = Turn.local(role: "assistant", parts: [replyPart], streaming: true)
        if let i = history.firstIndex(where: { $0.id == threadID }) {
            var settled = answer
            settled.streaming = false
            history[i].turns = history[i].conversation + [question, settled]
            history[i].a = answer.text
            saveHistory()
        }
        guard ending == .separate else {
            // Both End tour buttons go back to the home page, where the peek
            // shows the reply as the main thread's newest answer.
            unifiedIntro = nil
            if threadHistoryID == threadID { newChat() }
            return
        }
        if mode == .result, threadHistoryID == threadID { turns += [question, answer] }
        unifiedThreadsEnabled = false
        intro.answerID = answer.id
        unifiedIntro = intro
        settleUnifiedIntroTurn(answer.id)
    }

    /// The guide's answers arrive whole: marked streaming so the bubbles after
    /// the first land one at a time (`BubblePacer`), then settled.
    private func settleUnifiedIntroTurn(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let i = self.turns.firstIndex(where: { $0.id == id }) else { return }
            self.turns[i].streaming = false
        }
    }

    // MARK: - Auto retirement guide

    /// The guide that takes Ask off Auto. It starts as an invitation in the
    /// peek's slot, drawn like the unified threads guide's. Continue writes the
    /// guide at the end of the main thread (a thread of its own when there is
    /// none): why Auto goes, the model it runs, and a choice of default model
    /// under the last message. Nil when not showing. Offered once per install,
    /// on the idle prompt of the open notch, while Ask is on Auto.
    struct AutoRetire: Equatable {
        var threadID: UUID?
        var answerID: UUID?
        /// The answer the choices have been shown under, once their pause after
        /// its last bubble has passed.
        var endShownFor: UUID?
    }

    @Published private(set) var autoRetire: AutoRetire?

    /// The models the guide offers, the first one leading.
    static let autoRetireModels = ["glm-5.3-flash", "claude-haiku-5.5"]
    /// The model behind Auto, named in the guide.
    static let autoRetireAutoUpstream = "glm-5.3-flash"

    /// A model's name as the catalog gives it.
    static func autoRetireName(_ id: String) -> String {
        ModelCatalogStore.shared.liveByProvider[.nono]?.first(where: { $0.id == id })?.name
            ?? ModelRatings.prettyName(for: id, provider: .nono)
    }

    private static let autoRetireShownKey = "autoRetireShown"

    /// Whether Ask is on Auto, under its id or one of the older ones that now
    /// run it.
    private var askIsOnAuto: Bool {
        let provider = APIKeyStore.selectedProvider
        guard provider == .nono else { return false }
        let id = APIKeyStore.effectiveModel(for: provider) ?? provider.defaultModel
        return id.hasPrefix("auto-") || ModelRatings.isNonoID(id)
    }

    func maybeStartAutoRetire() {
        guard autoRetire == nil, unifiedIntro == nil, welcomeGuide == nil,
              featureNudge == nil,
              !UserDefaults.standard.bool(forKey: Self.autoRetireShownKey),
              open, mode == .idle, turns.isEmpty, !promptHasDraft,
              !showSettings, !showWhatsNew, !showHistory,
              agentDetailTaskID == nil, !agentComposeActive,
              !OnboardingService.shared.showIntro,
              Provider.offered.contains(.nono), askIsOnAuto
        else { return }
        UserDefaults.standard.set(true, forKey: Self.autoRetireShownKey)
        autoRetire = AutoRetire()
    }

    /// Whether the guide's thread is on screen with the guide still running.
    var autoRetireLocksInput: Bool {
        guard let threadID = autoRetire?.threadID else { return false }
        return threadHistoryID == threadID && mode == .result
    }

    /// The invitation's ×.
    func dismissAutoRetire() {
        guard autoRetire?.threadID == nil else { return }
        autoRetire = nil
    }

    /// The invitation's Continue: write the guide into the main thread with its
    /// answer landing bubble by bubble.
    func startAutoRetire() {
        guard var guide = autoRetire, guide.threadID == nil else { return }
        let invite = Turn.local(role: "assistant", parts: [.key("autoRetire.invite")])
        var start = Turn.local(role: "user", parts: [.key("autoRetire.continue")])
        start.sentAt = Date()
        let bubbleParts: [Turn.LocalizedPart] = [
            .key("autoRetire.b1"),
            .key("autoRetire.b2", .string(Self.autoRetireName(Self.autoRetireAutoUpstream))),
            .key("autoRetire.choose"),
        ]
        let bubbles = bubbleParts.map(\.resolved)
        let answer = Turn.local(role: "assistant", parts: Array(bubbleParts[..<2]), streaming: true)
        var settled = answer
        settled.localizedParts = bubbleParts
        settled.text = bubbles.joined(separator: "\n\n")
        settled.streaming = false

        // As a feature nudge: the main thread takes the guide as its newest
        // turns, unless a round on it is still being written.
        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
                    && !inFlightRounds.contains(where: { $0.threadID == row.id })
            })
            : nil
        let prior = main.map { history[$0].conversation } ?? []
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = prior + [invite, start, settled]
            item.a = settled.text
            item.t = Date()
        } else {
            item = HistoryItem(q: start.text, a: settled.text, t: Date(),
                               turns: [invite, start, settled])
            item.title = L("autoRetire.invite")
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()

        turns = prior + [invite, start, answer]
        threadHistoryID = item.id
        mode = .result
        guide.threadID = item.id
        guide.answerID = answer.id
        autoRetire = guide
        streamUnifiedIntro(answer.id, bubbles: bubbles, parts: bubbleParts, written: 2)
    }

    /// Show the guide's choices under `answerID`.
    func showAutoRetireEnd(_ answerID: UUID) {
        guard var guide = autoRetire, guide.answerID == answerID else { return }
        guide.endShownFor = answerID
        autoRetire = guide
    }

    /// A model picked under the guide goes into the thread as the user's line,
    /// with the app's reply. The main model is changed only in the model menu.
    func finishAutoRetire(_ modelID: String) {
        guard let guide = autoRetire, let threadID = guide.threadID else { return }
        let name = Self.autoRetireName(modelID)
        var question = Turn.local(role: "user", parts: [.key("autoRetire.use", .string(name))])
        question.sentAt = Date()
        let answer = Turn.local(role: "assistant", parts: [.key("autoRetire.reply", .string(name))], streaming: true)
        if let i = history.firstIndex(where: { $0.id == threadID }) {
            var settled = answer
            settled.streaming = false
            history[i].turns = history[i].conversation + [question, settled]
            history[i].a = settled.text
            saveHistory()
        }
        autoRetire = nil
        if mode == .result, threadHistoryID == threadID { turns += [question, answer] }
        settleUnifiedIntroTurn(answer.id)
    }

    // MARK: - Welcome guide

    /// The first-run guide, offered once the intro animation has landed. It
    /// starts as an invitation in the peek's slot, drawn like the unified
    /// threads guide's. Start opens a main thread the app writes itself, one
    /// message at a time: how to open Notchi, what it can do with an example
    /// card for each, the welcome gift, then the settings still off with Turn
    /// on and Skip, and a last line as it steps back. Nil when not showing.
    /// Ends after that line, on × before Start, or on the next question sent
    /// to the main thread.
    struct WelcomeGuide: Equatable {
        /// The settings still off when the guide was offered, in order.
        var offers: [WelcomeOffer]
        /// The guide's thread, once Start was pressed.
        var threadID: UUID?
        /// The offer the choices hang under, once it has landed.
        var answerID: UUID?
        /// The answer the choices have been shown under, once their pause after
        /// it has passed.
        var choicesShownFor: UUID?
        /// Messages are still landing; the follow-up field waits for them.
        var landing = false

        var offer: WelcomeOffer? { offers.first }
    }

    enum WelcomeOffer: CaseIterable {
        case launchAtLogin

        var questionKey: String {
            switch self {
            case .launchAtLogin: return "welcome.offer.login"
            }
        }

        var doneKey: String {
            switch self {
            case .launchAtLogin: return "welcome.done.login"
            }
        }

        var question: String { L(questionKey) }
        var done: String { L(doneKey) }
    }

    /// A bundled silent looping demo clip shown in the first-run guide (`WelcomeMediaCard`).
    enum WelcomeMedia: String, Codable, Equatable {
        case menuBar

        var resourceName: String {
            switch self {
            case .menuBar: return "welcome-menubar"
            }
        }

        var aspectRatio: CGFloat {
            switch self {
            case .menuBar: return 716.0 / 700.0
            }
        }
    }

    /// A tappable Settings card placed in the first-run guide (`WelcomeSettingsLinkCard`).
    enum WelcomeSettingsCard: String, Codable, Equatable {
        case connect, channels

        var titleKey: String { "welcome.card.\(rawValue).title" }
        var subtitleKey: String { "welcome.card.\(rawValue).subtitle" }
        var section: InlineSettingsView.Section {
            switch self {
            case .connect:  return .connect
            case .channels: return .channels
            }
        }
    }

    /// What the guide shows Notchi doing, each as a question and the answer it
    /// would get, drawn with the answer's own marks (`WelcomeExampleCard`).
    /// Legacy cases (`search`, `commands`) stay decodable for saved threads;
    /// `guideCases` is the ordered set new guides present.
    enum WelcomeExample: String, Codable, CaseIterable {
        case search, memory, commands, connectors, background

        static let guideCases: [WelcomeExample] = [.memory, .connectors, .background]

        var introKey: String { "welcome.b.\(rawValue)" }
        var intro: String { L(introKey) }
        var question: String { L("welcome.ex.\(rawValue).q") }
        var answer: String { L("welcome.ex.\(rawValue).a") }

        /// The search answer ends on a page of its results, which the answer
        /// draws as a link card.
        var link: String? { self == .search ? L("welcome.ex.search.link") : nil }

        var sources: [WebSource] {
            guard self == .search else { return [] }
            return [WebSource(title: "Wikipedia", url: link ?? "", date: nil),
                    WebSource(title: "japan-guide.com", url: "https://www.japan-guide.com", date: nil),
                    WebSource(title: "kyoto.travel", url: "https://kyoto.travel", date: nil)]
        }

        var captures: [Turn.Capture] {
            self == .memory ? [Turn.Capture(kind: .memory, link: nil)] : []
        }

        /// Emoji reaction displayed on the example's user bubble once the answer lands.
        var reaction: String {
            switch self {
            case .memory:     return "🎵"
            case .connectors: return "👀"
            case .background: return "🫡"
            case .search:     return "🌸"
            case .commands:   return "💻"
            }
        }
    }

    @Published private(set) var welcomeGuide: WelcomeGuide?

    /// Example cards whose link card is still held back while they land
    /// (`WelcomeExampleCard`). Runtime only: a reopened guide shows them whole.
    @Published private(set) var welcomeHeldLinks: Set<UUID> = []

    /// Example cards whose answer has not landed yet: the question is up and
    /// Notchi's waiting eyes stand where the answer goes. Runtime only.
    @Published private(set) var welcomeHeldAnswers: Set<UUID> = []

    /// How long a landing example's question waits for its answer.
    private static let welcomeAnswerDelay: TimeInterval = 1.2

    /// How long the link card follows the answer.
    private static let welcomeLinkDelay: TimeInterval = 1.5

    private static let welcomeGuideShownKey = "welcomeGuideShown"

    /// Offer the guide, once per install. Called when the intro hands back; with
    /// the intro's debug switch on it is offered every time the intro plays.
    /// With `NOTCH_OPEN=1`, `NOTCH_DEMO_WELCOME=1` offers it on every launch,
    /// settings already on included: the login item is the system's, and
    /// outlives a reset.
    func offerWelcomeGuide() {
        guard welcomeGuide == nil else { return }
        let forced = OnboardingService.alwaysShow
            || ProcessInfo.processInfo.environment["NOTCH_DEMO_WELCOME"] != nil
        if !forced {
            guard !UserDefaults.standard.bool(forKey: Self.welcomeGuideShownKey) else { return }
            UserDefaults.standard.set(true, forKey: Self.welcomeGuideShownKey)
            // The guide has its own line about Audit.
            UserDefaults.standard.set(true, forKey: Self.auditIntroDoneKey)
        }
        unifiedIntro = nil
        featureNudge = nil
        let offers = forced ? WelcomeOffer.allCases : WelcomeOffer.allCases.filter { !isOn($0) }
        welcomeGuide = WelcomeGuide(offers: offers)
    }

    private func isOn(_ offer: WelcomeOffer) -> Bool {
        switch offer {
        case .launchAtLogin: return LaunchAtLogin.isEnabled
        }
    }

    /// Whether the guide's thread is on screen with its messages still landing.
    var welcomeGuideLocksInput: Bool {
        guard let guide = welcomeGuide, guide.landing, let threadID = guide.threadID else { return false }
        return threadHistoryID == threadID && mode == .result
    }

    /// The invitation's ×: close it without the guide.
    func dismissWelcomeGuide() {
        guard welcomeGuide?.threadID == nil else { return }
        welcomeGuide = nil
    }

    /// The invitation's Start: open the guide's thread as the main thread and
    /// let its messages land one at a time.
    func startWelcomeGuide() {
        guard var guide = welcomeGuide, guide.threadID == nil else { return }
        let invite = Turn.local(role: "assistant", parts: [.key("welcome.invite")])
        var start = Turn.local(role: "user", parts: [.key("unifiedIntro.start")])
        start.sentAt = Date()

        for i in history.indices where history[i].mainThread { history[i].mainThread = false }
        let id = UUID()
        var item = HistoryItem(id: id, q: start.text, a: invite.text, t: Date(),
                               turns: [invite, start])
        item.title = L("welcome.title")
        item.mainThread = unifiedThreadsEnabled
        history.insert(item, at: 0)
        saveHistory()

        turns = [invite, start]
        threadHistoryID = id
        mode = .result
        guide.threadID = id
        guide.landing = true
        welcomeGuide = guide
        reactToGuideLine(start.id, threadID: id, emoji: "👌")

        // Each message with the wait before it: a topic's example follows its
        // line closely; a new topic waits until the last one could be read,
        // then a pause.
        var messages: [(turn: Turn, delay: TimeInterval)] = []
        func next(_ turn: Turn, sameTopic: Bool = false) {
            guard let last = messages.last?.turn else {
                messages.append((turn, 0.6))
                return
            }
            // Every message waits until the one before it could be read;
            // an example follows its own line after a shorter pause.
            let delay = Self.welcomeReadingTime(last)
                + (sameTopic ? Self.welcomeTopicGap.within : Self.welcomeTopicGap.between)
            messages.append((turn, delay))
        }
        next(Turn.local(role: "assistant", parts: [.key("welcome.b.open")]))
        var menuBarClip = Turn(role: "assistant", text: "")
        menuBarClip.isLocal = true
        menuBarClip.media = .menuBar
        next(menuBarClip, sameTopic: true)
        for example in WelcomeExample.guideCases {
            next(Turn.local(role: "assistant", parts: [.key(example.introKey)]))
            var card = Turn(role: "assistant", text: "")
            card.isLocal = true
            card.example = example
            next(card, sameTopic: true)
            if example == .connectors {
                var link = Turn(role: "assistant", text: "")
                link.isLocal = true
                link.settingsCard = .connect
                next(link, sameTopic: true)
            }
        }
        next(Turn.local(role: "assistant", parts: [.key("welcome.b.channels")]))
        var channelsCard = Turn(role: "assistant", text: "")
        channelsCard.isLocal = true
        channelsCard.settingsCard = .channels
        next(channelsCard, sameTopic: true)
        next(Turn.local(role: "assistant", parts: [.key("welcome.b.audit")]))
        // In the trial: that it is running, then the purchase, as the
        // passport's right page has it (`WelcomeLicenseCard`).
        let license = NotchiLicense.shared
        if license.needsPurchase, !license.locked {
            next(Turn.local(role: "assistant", parts: [.key("welcome.trial", .int(license.trialDays))]))
            var card = Turn(role: "assistant", text: "")
            card.isLocal = true
            card.licenseCard = true
            next(card, sameTopic: true)
        }
        next(Turn.local(role: "assistant", parts: [.key(guide.offer?.questionKey ?? "welcome.bye")]))
        landWelcomeMessages(messages[...], threadID: id)
    }

    /// The pause before an example that belongs to the line above it, and the
    /// pause added after reading time before a new topic.
    private static let welcomeTopicGap = (within: 0.25 as TimeInterval, between: 0.4 as TimeInterval)

    /// The guide's lines come faster than reading speed: they are short and
    /// stay on screen.
    private static let welcomePace = 0.6

    /// How long a guide message takes to take in: a line by its length, an
    /// example card a fixed look.
    private static func welcomeReadingTime(_ turn: Turn) -> TimeInterval {
        // The card: a title, four short lines, the price.
        if turn.licenseCard { return 3 }
        if turn.media != nil { return 2.4 }
        if turn.settingsCard != nil { return 1.6 }
        guard let example = turn.example else { return unifiedIntroReadingTime(turn.text) * welcomePace }
        // An example is read whole: its question, then its answer.
        let read = unifiedIntroReadingTime(example.question + " " + example.answer) * welcomePace
            + welcomeAnswerDelay
        return example.link != nil ? read + welcomeLinkDelay : read
    }

    private static func welcomeLine(_ text: String) -> Turn {
        var turn = Turn(role: "assistant", text: text)
        turn.isLocal = true
        return turn
    }

    /// Append the guide's messages one at a time, each after its own wait.
    /// After the last: the choices go under it when an offer is open,
    /// otherwise the guide ends.
    private func landWelcomeMessages(_ messages: ArraySlice<(turn: Turn, delay: TimeInterval)>,
                                     threadID: UUID) {
        guard let (next, delay) = messages.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, var guide = self.welcomeGuide, guide.threadID == threadID else { return }
            // An example lands as an exchange: the question, the wait, the
            // answer, then its link card.
            if next.example != nil {
                self.welcomeHeldAnswers.insert(next.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.welcomeAnswerDelay) { [weak self] in
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                        _ = self?.welcomeHeldAnswers.remove(next.id)
                    }
                }
            }
            if next.example?.link != nil {
                self.welcomeHeldLinks.insert(next.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.welcomeAnswerDelay + Self.welcomeLinkDelay) { [weak self] in
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                        _ = self?.welcomeHeldLinks.remove(next.id)
                    }
                }
            }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                self.appendWelcomeTurns([next], threadID: threadID)
            }
            let rest = messages.dropFirst()
            guard rest.isEmpty else {
                self.landWelcomeMessages(rest, threadID: threadID)
                return
            }
            if guide.offer == nil {
                self.welcomeGuide = nil
            } else {
                guide.landing = false
                guide.answerID = next.id
                self.welcomeGuide = guide
            }
        }
    }

    /// Add the guide's turns to the end of its thread, on screen when it is.
    private func appendWelcomeTurns(_ added: [Turn], threadID: UUID) {
        if let i = history.firstIndex(where: { $0.id == threadID }) {
            let settled = added.map { turn -> Turn in
                var turn = turn
                turn.streaming = false
                return turn
            }
            history[i].turns = history[i].conversation + settled
            if let last = settled.last(where: { $0.role == "assistant" && !$0.text.isEmpty }) {
                history[i].a = last.text
            }
            saveHistory()
        }
        if mode == .result, threadHistoryID == threadID { turns += added }
    }

    /// Show the guide's choices under `answerID`.
    func showWelcomeChoices(_ answerID: UUID) {
        guard var guide = welcomeGuide, guide.answerID == answerID else { return }
        guide.choicesShownFor = answerID
        welcomeGuide = guide
    }

    /// Turn on or Skip for the current offer. The choice goes into the thread
    /// as the user's line, and the app answers with what changed and the next
    /// offer. After the last, it says it is stepping back and the guide ends.
    func answerWelcomeOffer(turnOn: Bool) {
        guard var guide = welcomeGuide, let threadID = guide.threadID,
              let offer = guide.offer else { return }
        var turnedOn = false
        if turnOn {
            switch offer {
            case .launchAtLogin: turnedOn = (try? LaunchAtLogin.setEnabled(true)) != nil
            }
        }
        guide.offers.removeFirst()
        var replyParts: [Turn.LocalizedPart] = []
        if turnOn { replyParts.append(.key(turnedOn ? offer.doneKey : "welcome.failed.login")) }
        replyParts.append(.key(guide.offer?.questionKey ?? "welcome.bye"))

        var line = Turn.local(role: "user", parts: [.key(turnOn ? "welcome.turnOn" : "welcome.skip")])
        line.sentAt = Date()
        let reply = Turn.local(role: "assistant", parts: replyParts, streaming: true)
        appendWelcomeTurns([line, reply], threadID: threadID)
        settleUnifiedIntroTurn(reply.id)
        if turnedOn { reactToGuideLine(line.id, threadID: threadID, emoji: "👌") }
        if guide.offer == nil {
            welcomeGuide = nil
        } else {
            guide.answerID = reply.id
            guide.choicesShownFor = nil
            welcomeGuide = guide
        }
    }

    // MARK: - Audit note

    /// The one-time note to an updated install that Settings → Audit exists,
    /// written as an ordinary message from Notchi at the end of the main thread
    /// (a thread of its own when there is none), so the peek shows it like any
    /// answer. A first install hears the same from the welcome guide instead.
    private static let auditIntroDoneKey = "auditIntroShown"
    /// The release the note introduces.
    static let auditIntroVersion = "0.9.19"

    /// Write the note once per install. `NOTCH_DEMO_AUDIT_INTRO=1` writes it on
    /// every launch.
    /// Set on an open that showed What's New after an auto update. The card
    /// reads it to move that page into the Settings window.
    private(set) var autoUpdateNotesThisOpen = false

    /// The first open after an auto update installed this version shows its
    /// What's New.
    private func maybeShowAutoUpdateNotes() -> Bool {
        guard mode == .idle, !showSettings, UpdaterService.takeAutoInstalledNotice() else { return false }
        showWhatsNew = true
        showHistory = false
        highlightedHistoryIndex = nil
        WhatsNewService.shared.markSeen()
        return true
    }

    func maybeStartAuditIntro() {
        let forced = ProcessInfo.processInfo.environment["NOTCH_DEMO_AUDIT_INTRO"] == "1"
        if !forced {
            guard !UserDefaults.standard.bool(forKey: Self.auditIntroDoneKey),
                  OnboardingService.hasRunBefore,
                  !OnboardingService.shared.showIntro,
                  welcomeGuide == nil
            else { return }
        }
        // Not into a round still being written.
        let main = history.firstIndex(where: { row in
            row.mainThread && row.source == .ask && !row.pending
                && !inFlightRounds.contains(where: { $0.threadID == row.id })
        })
        if main == nil, history.contains(where: { $0.mainThread && $0.source == .ask }) { return }
        UserDefaults.standard.set(true, forKey: Self.auditIntroDoneKey)

        let note = Turn.local(role: "assistant",
                              parts: [.key("auditIntro.invite", .string(Self.auditIntroVersion))])
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [note]
            item.a = note.text
            item.t = Date()
        } else {
            item = HistoryItem(q: "", a: note.text, t: Date(), turns: [note])
            item.title = L("sidebar.audit")
            item.mainThread = unifiedThreadsEnabled
        }
        history.insert(item, at: 0)
        saveHistory()
        if mode == .result, threadHistoryID == item.id {
            MessageArrivalPacer.shared.markArrived(note.id, role: .assistant)
            turns.append(note)
        }
    }

    // MARK: - Paid cutoff notice

    static let paidCutoffNoticeDoneKey = "paidCutoffNotice.v1.shown"
    static let paidCutoffShareURL = "https://notch.website"
    /// Do not show after Dec 30, 2026 (stops at Dec 31, 2026 00:00 local time).
    private static let paidCutoffNoticeEnd: Date = {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 31)) ?? .distantPast
    }()
    static var isBeforePaidCutoff: Bool { Date() < paidCutoffNoticeEnd }

    /// Write the Jan 1 paid-cutoff notice once per install into the main thread,
    /// with a shareable link card at the bottom. `NOTCH_DEMO_PAID_CUTOFF=1`
    /// writes it on every launch without marking it shown.
    func maybePostPaidCutoffNotice() {
        let forced = ProcessInfo.processInfo.environment["NOTCH_DEMO_PAID_CUTOFF"] == "1"
        if !forced {
            guard Self.isBeforePaidCutoff,
                  !UserDefaults.standard.bool(forKey: Self.paidCutoffNoticeDoneKey),
                  OnboardingService.hasRunBefore,
                  !OnboardingService.shared.showIntro,
                  welcomeGuide == nil
            else { return }
        }
        let main = history.firstIndex(where: { row in
            row.mainThread && row.source == .ask && !row.pending
                && !inFlightRounds.contains(where: { $0.threadID == row.id })
        })
        if main == nil, history.contains(where: { $0.mainThread && $0.source == .ask }) { return }
        if !forced {
            UserDefaults.standard.set(true, forKey: Self.paidCutoffNoticeDoneKey)
        }

        var note = Turn.local(role: "assistant", parts: [
            .key(NotchiLicense.shared.claimFree ? "paidCutoff.b1.claim" : "paidCutoff.b1"),
            .key("paidCutoff.b2"),
            .raw(Self.paidCutoffShareURL),
        ])
        note.sentAt = Date()
        note.sharedLinks = [Self.paidCutoffShareURL]

        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [note]
            item.a = note.text
            item.t = Date()
        } else {
            item = HistoryItem(q: "", a: note.text, t: Date(), turns: [note])
            item.title = "Notchi"
            item.mainThread = unifiedThreadsEnabled
        }
        history.insert(item, at: 0)
        saveHistory()
        mainThreadPeekRevision += 1

        if mode == .result, threadHistoryID == item.id {
            MessageArrivalPacer.shared.markArrived(note.id, role: .assistant)
            turns.append(note)
        } else if open, mode == .idle, turns.isEmpty, !promptHasDraft,
                  !showSettings, !showWhatsNew, !showHistory,
                  agentDetailTaskID == nil, !agentComposeActive {
            turns = item.conversation
            threadHistoryID = item.id
            mode = .result
        }
    }

    // MARK: - Mail intro

    private static let mailIntroShownKey = "mailIntroShown"

    /// True when `turn` is the one-time Notchi email intro message.
    static func isMailIntroTurn(_ turn: Turn) -> Bool {
        turn.role == "assistant"
            && turn.localizedParts?.first == .key("mailIntro.invite")
    }

    /// Write a one-time normal assistant message into the main thread letting
    /// the user know Notchi now has its own email address. `NOTCH_DEMO_MAIL_INTRO=1`
    /// writes it on every launch without marking it shown.
    func maybePostMailIntro() {
        let forced = ProcessInfo.processInfo.environment["NOTCH_DEMO_MAIL_INTRO"] == "1"
        if !forced {
            guard !UserDefaults.standard.bool(forKey: Self.mailIntroShownKey),  // internal-state: one-time mail intro message shown flag
                  NotchiMailbox.shared.status?.address == nil,
                  OnboardingService.hasRunBefore,
                  !OnboardingService.shared.showIntro,
                  welcomeGuide == nil,
                  Provider.offered.contains(.nono)
            else { return }
        }
        let main = history.firstIndex(where: { row in
            row.mainThread && row.source == .ask && !row.pending
                && !inFlightRounds.contains(where: { $0.threadID == row.id })
        })
        if main == nil, history.contains(where: { $0.mainThread && $0.source == .ask }) { return }
        if !forced {
            UserDefaults.standard.set(true, forKey: Self.mailIntroShownKey)  // internal-state: one-time mail intro message shown flag
        }

        var note = Turn.local(role: "assistant", parts: [.key("mailIntro.invite")])
        note.sentAt = Date()

        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [note]
            item.a = note.text
            item.t = Date()
        } else {
            item = HistoryItem(q: "", a: note.text, t: Date(), turns: [note])
            item.title = "Notchi"
            item.mainThread = unifiedThreadsEnabled
        }
        history.insert(item, at: 0)
        saveHistory()
        mainThreadPeekRevision += 1

        if mode == .result, threadHistoryID == item.id {
            MessageArrivalPacer.shared.markArrived(note.id, role: .assistant)
            turns.append(note)
        }
    }

    // MARK: - Announcement

    /// Write the announcement that is due (`Announcements`) at the end of the
    /// main thread as Notchi's message, and show it, on the idle prompt of the
    /// open notch. Without a main thread it is a thread of its own. Waits for
    /// every guide and the feature nudge. `NOTCH_DEMO_ANNOUNCEMENT=<policy
    /// file>` shows that file's first entry on every launch without saving it.
    func maybeShowAnnouncement() {
        guard featureNudge == nil, unifiedIntro == nil, welcomeGuide == nil,
              autoRetire == nil else { return }
        let announcements = Announcements.shared
        if !announcements.forced {
            // An hour from a message Notchi sent on its own.
            guard !ProactiveEngine.shared.sentRecently(within: 3600) else { return }
            guard open, mode == .idle, turns.isEmpty, !promptHasDraft,
                  !showSettings, !showWhatsNew, !showHistory,
                  agentDetailTaskID == nil, !agentComposeActive,
                  !OnboardingService.shared.showIntro
            else { return }
        }
        guard let pick = announcements.pick() else { return }
        announcements.noteShown(pick.entry)

        var line = Turn(role: "assistant", text: pick.text)
        line.isLocal = true
        if announcements.forced {
            turns = [line]
            threadHistoryID = UUID()
            mode = .result
            return
        }
        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
                    && !inFlightRounds.contains(where: { $0.threadID == row.id })
            })
            : nil
        let prior = main.map { history[$0].conversation } ?? []
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = prior + [line]
            item.a = line.text
            item.t = Date()
        } else {
            item = HistoryItem(q: "", a: line.text, t: Date(), turns: [line])
            item.title = line.text
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()

        turns = prior + [line]
        threadHistoryID = item.id
        mode = .result
    }

    // MARK: - Proactive message

    /// The thread proactive messages go into when unified threads is off, so
    /// they do not each start a thread in Recent. Like `copyThreadID`.
    private static let proactiveThreadKey = "proactiveThreadID"
    private var proactiveThreadID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.proactiveThreadKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: Self.proactiveThreadKey) }
    }

    /// Write a message Notchi sends on its own (`ProactiveEngine`) at the end
    /// of the main thread, and show `glance` on the resting notch for a few
    /// seconds. The user answers it in the thread like any other message.
    /// False when a round is being written into that thread: the engine tries
    /// again a minute later.
    /// The row proactive messages are written into: the main thread, or
    /// their own thread when unified threads is off. Nil before the first one.
    private var proactiveTargetIndex: Int? {
        if unifiedThreadsEnabled {
            return history.firstIndex(where: { $0.mainThread && $0.source == .ask })
        }
        return proactiveThreadID.flatMap { id in history.firstIndex(where: { $0.id == id }) }
    }

    /// False while a round is being written into that thread.
    var canPostProactiveMessage: Bool {
        guard let target = proactiveTargetIndex else { return true }
        let row = history[target]
        return !row.pending && !inFlightRounds.contains(where: { $0.threadID == row.id })
    }

    /// Every line written into a thread that the user reads in Telegram and
    /// Signal goes out through here: a round's answer, a sub-thread report, a
    /// message Notchi sends on its own. `surface` is the channel the question
    /// came in on; that channel already holds the question and gets the answer
    /// from its own round, so only the other one gets it here.
    /// The thread Telegram and Signal hold: the main thread whenever there
    /// is one, so the channels and the notch show the same history. Without
    /// unified threads, the thread asked for.
    var channelMainThreadID: UUID? {
        guard unifiedThreadsEnabled else { return nil }
        return history.first(where: { $0.mainThread && $0.source == .ask })?.id
    }

    func channelThread(_ requested: UUID?) -> UUID? {
        channelMainThreadID ?? requested
    }

    /// Whether a line from this thread may go out to Telegram and Signal.
    /// Each bridge checks it in every method that posts thread content, so a
    /// new caller cannot send a sub-thread out by mistake.
    func channelAccepts(_ threadID: UUID) -> Bool {
        channelMainThreadID.map { $0 == threadID } ?? true
    }

    /// Loop threads whose rounds failed and then worked again, waiting for
    /// their next report to say so (`ChatLoopManager.onRecovered`).
    private var loopsRunningAgain: Set<UUID> = []

    /// Loop threads whose rounds fail on no connection, not yet reported in a
    /// round of their own. A model round run at that moment fails the same
    /// way: on 2026-12-09 18:21 two loops lost the connection and the main
    /// thread showed "Could not connect to the server." twice as its answer.
    /// The failure is a line in the task list (`taskIndexSuffix`) instead,
    /// which the next main-thread round reads once the user writes again.
    private var loopNetworkFailures: [UUID: (at: Date, error: String, next: Date?)] = [:]

    // MARK: - Channels: a copy of the main thread

    /// What `syncChannels` has done: the main-thread lines that were there
    /// when it first ran (never sent, so connecting does not replay history),
    /// and the lines it sent since, oldest first.
    private struct ChannelSyncState: Codable {
        var baseline: Set<UUID>
        var sent: [UUID]
    }
    private static let channelSyncKey = "channelSync.v1"

    /// Telegram and Signal hold a copy of the main thread, and nothing else.
    /// This is the one place that sends to them. After every history save it
    /// compares the main thread with what the channels were sent: a new line
    /// goes out, with the question it answers quoted above it, and a line that
    /// left the main thread (a loop's newer report replaced it, a round was
    /// moved to a sub-thread) is deleted from Telegram and left in Signal,
    /// where a deleted message still shows as "deleted this message". A
    /// sub-thread's text or a task's progress is never a main-thread line, so
    /// it cannot reach them.
    func syncChannels() {
        guard let mainID = channelMainThreadID,
              let main = history.first(where: { $0.id == mainID }) else { return }
        let thread = main.conversation
        let decoded = UserDefaults.standard.data(forKey: Self.channelSyncKey)
            .flatMap { try? JSONDecoder().decode(ChannelSyncState.self, from: $0) }
        guard var state = decoded else {
            let first = ChannelSyncState(baseline: Set(thread.map(\.id)), sent: [])
            if let data = try? JSONEncoder().encode(first) {
                UserDefaults.standard.set(data, forKey: Self.channelSyncKey)
            }
            return
        }
        let present = Set(thread.map(\.id))
        var changed = false
        for id in state.sent where !present.contains(id) {
            TelegramBridge.shared.retract(turnID: id)
            changed = true
        }
        state.sent.removeAll { !present.contains($0) }
        let sent = Set(state.sent)
        for (index, turn) in thread.enumerated() {
            guard turn.role == "assistant", !state.baseline.contains(turn.id), !sent.contains(turn.id),
                  !turn.streaming, !turn.isError, turn.isDrawn,
                  turn.threadLink == nil || turn.threadReport,
                  !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            // The question it answers, when the user typed it just before.
            let asked = index > 0 && thread[index - 1].role == "user"
                && !thread[index - 1].hidesUserBubble && thread[index - 1].loopRound == nil
                ? thread[index - 1] : nil
            // A channel's own question is answered there already, and the
            // other channel showed the question when it arrived.
            if asked?.fromTelegram != true {
                TelegramBridge.shared.mirror(threadID: mainID,
                                             question: asked?.fromSignal == true ? "" : asked?.text ?? "",
                                             answer: turn.text, turnID: turn.id)
            }
            if asked?.fromSignal != true {
                SignalBridge.shared.mirror(threadID: mainID,
                                           question: asked?.fromTelegram == true ? "" : asked?.text ?? "",
                                           answer: turn.text, turnID: turn.id)
            }
            state.sent.append(turn.id)
            changed = true
        }
        guard changed else { return }
        if state.sent.count > 500 { state.sent.removeFirst(state.sent.count - 500) }
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.channelSyncKey)
        }
    }

    @discardableResult
    func postProactiveMessage(_ text: String, glance: String,
                              localizedParts: [Turn.LocalizedPart]? = nil) -> Bool {
        guard canPostProactiveMessage else { return false }
        var line = Turn(role: "assistant", text: text)
        line.proactive = true
        line.sentAt = Date()
        line.localizedParts = localizedParts

        let target = proactiveTargetIndex
        var item: HistoryItem
        if let target {
            item = history.remove(at: target)
            item.turns = item.conversation + [line]
            item.a = text
            item.t = Date()
        } else {
            item = HistoryItem(q: "", a: text, t: Date(), turns: [line])
            item.source = .ask
            item.title = L("proactive.thread.title")
            if unifiedThreadsEnabled {
                item.mainThread = true
            } else {
                proactiveThreadID = item.id
            }
        }
        history.insert(item, at: 0)
        saveHistory()
        // The thread on screen, kept in step while its page is up.
        if mode == .result, threadHistoryID == item.id { turns.append(line) }
        mainThreadPeekRevision += 1

        // The panel is open: the thread, or the idle prompt's peek, shows it.
        guard !open else { return true }
        if PrimaryMode.resolvesToMenuBar {
            if !unfoldCardForReply(threadID: item.id, live: false, bubbles: [text]) {
                NotificationService.shared.postAnswerReady(
                    threadID: item.id, title: glance, question: glance, answer: text,
                    proactive: true)
            }
        } else if !RestingResult.shared.show(glance, failed: false, kind: .message) {
            NotificationService.shared.postAnswerReady(
                threadID: item.id, title: glance, question: glance, answer: text,
                proactive: true)
        }
        return true
    }

    /// After a purchase lands: Notchi says the license is active and thanks
    /// the user, at the end of the main thread. Tries again every 10 seconds
    /// while a round is being written into that thread.
    /// A license landed and the user has not seen the thanks yet: the idle
    /// prompt's invitation slot carries it ahead of the first-run guide's
    /// invitation. Cleared when the panel closes after showing it.
    @Published var licenseThanksShowing = false {
        didSet { if !licenseThanksShowing { licenseThanksSeen = false } }
    }
    /// The panel was open while the thanks showed.
    private var licenseThanksSeen = false

    /// Called as the panel opens and closes.
    func noteLicenseThanks(open: Bool) {
        guard licenseThanksShowing else { return }
        if open { licenseThanksSeen = true } else if licenseThanksSeen { licenseThanksShowing = false }
    }

    func postLicenseThanks() {
        licenseThanksShowing = true
        let text = L("license.thread.thanks")
        guard postProactiveMessage(text, glance: text,
                                   localizedParts: [.key("license.thread.thanks")]) else {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self?.postLicenseThanks()
            }
            return
        }
    }

    // MARK: - Feature nudge

    /// An invitation to turn on a feature that is off, chosen by
    /// `FeatureNudges` from the remote policy and written like the unified
    /// threads guide. It starts in the peek's slot: a message from Notchi, the
    /// confirm button and ×. Confirm switches the feature on and writes the
    /// guide into the main thread (a thread of its own when there is none): the
    /// invitation, the confirm line, and the policy's messages landing bubble
    /// by bubble. × declines the feature for good. Nil when not showing; the
    /// next question sent before an answer also closes it, and the nudge comes
    /// back after its interval.
    struct FeatureNudge: Equatable {
        let feature: NudgeFeature
        let invite: String
        let confirm: String
        let title: String
        let messages: [String]
        let reaction: String?
        /// Put in the follow-up field as the predicted next question once the
        /// last bubble is in.
        let suggestion: String?
        /// The thread the guide was written into and its answer, once confirm
        /// was pressed.
        var threadID: UUID?
        var answerID: UUID?
    }

    @Published private(set) var featureNudge: FeatureNudge?

    /// Show the nudge that is due, on the idle prompt of the open notch. Waits
    /// for the unified threads guide. `NOTCH_DEMO_NUDGE=<policy file>` shows
    /// that file's first entry on every launch, and `NOTCH_DEMO_NUDGE_START=1`
    /// also presses confirm.
    func maybeStartFeatureNudge() {
        guard featureNudge == nil, unifiedIntro == nil, welcomeGuide == nil,
              autoRetire == nil else { return }
        let nudges = FeatureNudges.shared
        if !nudges.forced {
            guard !ProactiveEngine.shared.sentRecently(within: 3600) else { return }
            guard open, mode == .idle, turns.isEmpty, !promptHasDraft,
                  !showSettings, !showWhatsNew, !showHistory,
                  agentDetailTaskID == nil, !agentComposeActive,
                  !OnboardingService.shared.showIntro
            else { return }
        }
        guard let pick = nudges.pick(usable: { [unowned self] feature, requires in
            nudgeUsable(feature, requires: requires)
        }) else { return }
        nudges.noteShown(pick.nudge)
        featureNudge = FeatureNudge(feature: pick.feature,
                                    invite: pick.copy.invite,
                                    confirm: pick.copy.confirm,
                                    title: pick.copy.title ?? pick.copy.confirm,
                                    messages: pick.copy.messages,
                                    reaction: pick.nudge.reaction,
                                    suggestion: pick.copy.suggestion)
        if ProcessInfo.processInfo.environment["NOTCH_DEMO_NUDGE_START"] == "1" {
            startFeatureNudge()
        }
    }

    /// Whether `feature` is off and can work: every feature runs on Jev, which
    /// needs a nono account, and a suggested next question is billed to the
    /// balance, so it also needs one not known to be empty. `requires` are the
    /// policy entry's own conditions.
    private func nudgeUsable(_ feature: NudgeFeature, requires: [String]) -> Bool {
        let isOn: Bool
        switch feature {
        case .suggestFollowUp: isOn = suggestFollowUpEnabled
        case .memory: isOn = UserMemory.shared.enabled
        }
        guard !isOn, Provider.offered.contains(.nono), NoNoAccount.shared.hasToken
        else { return false }
        return requires.allSatisfy { condition in
            switch condition {
            case "gift": return NoNoAccount.shared.snapshot?.hasGift == true
            case "unifiedThreads": return unifiedThreadsEnabled
            default: return false
            }
        }
    }

    /// Whether the guide's thread is on screen with its answer still landing.
    /// The follow-up field is locked until then, as in the unified threads guide.
    var featureNudgeLocksInput: Bool {
        guard let threadID = featureNudge?.threadID else { return false }
        return threadHistoryID == threadID && mode == .result
    }

    /// Whether the prompt holds something the user put there: typed text, a
    /// pasted image or a dropped file. A guide's invitation takes the prompt's
    /// place, so none is offered over a draft; it is decided again on the next
    /// open.
    private var promptHasDraft: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !askComposeImages.isEmpty || !droppedFiles.isEmpty
    }

    /// Either guide is writing its thread on screen.
    var guideLocksInput: Bool {
        unifiedIntroLocksInput || featureNudgeLocksInput || welcomeGuideLocksInput
            || autoRetireLocksInput
    }

    /// The invitation's ×: close it, and never offer this feature again.
    func dismissFeatureNudge() {
        guard let nudge = featureNudge, nudge.threadID == nil else { return }
        FeatureNudges.shared.decline(nudge.feature)
        featureNudge = nil
    }

    /// The invitation's confirm: switch the feature on, and write the guide at
    /// the end of the main thread with its answer landing bubble by bubble.
    func startFeatureNudge() {
        guard var nudge = featureNudge, nudge.threadID == nil else { return }
        switch nudge.feature {
        case .suggestFollowUp: suggestFollowUpEnabled = true
        case .memory:
            UserMemory.shared.enabled = true
            scanHistoryForMemories()
        }

        var invite = Turn(role: "assistant", text: nudge.invite)
        invite.isLocal = true
        var start = Turn(role: "user", text: nudge.confirm)
        start.isLocal = true
        start.sentAt = Date()
        let bubbles = nudge.messages
        // A single message has nothing to land after it.
        let paced = bubbles.count > 1
        var answer = Turn(role: "assistant",
                          text: bubbles.prefix(2).joined(separator: "\n\n"),
                          streaming: paced)
        answer.isLocal = true
        var settled = answer
        settled.text = bubbles.joined(separator: "\n\n")
        settled.streaming = false

        // The main thread takes the guide as its newest turns, unless a round
        // on it is still being written. Without one, the guide is a thread of
        // its own, and the main thread when unified threads is on.
        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
                    && !inFlightRounds.contains(where: { $0.threadID == row.id })
            })
            : nil
        let prior = main.map { history[$0].conversation } ?? []
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = prior + [invite, start, settled]
            item.a = settled.text
            item.t = Date()
        } else {
            item = HistoryItem(q: start.text, a: settled.text, t: Date(),
                               turns: [invite, start, settled])
            item.title = nudge.title
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()

        turns = prior + [invite, start, answer]
        threadHistoryID = item.id
        mode = .result
        let suggestion = nudge.suggestion
        if paced {
            nudge.threadID = item.id
            nudge.answerID = answer.id
            featureNudge = nudge
            streamUnifiedIntro(answer.id, bubbles: bubbles, written: 2,
                               pace: { _ in Self.featureNudgeBubbleGap }) { [weak self] in
                self?.featureNudge = nil
                if let suggestion { self?.nextQuestions[answer.id] = suggestion }
            }
        } else {
            featureNudge = nil
            if let suggestion { nextQuestions[answer.id] = suggestion }
        }
        if let emoji = nudge.reaction {
            reactToGuideLine(start.id, threadID: item.id, emoji: emoji)
        }
    }

    /// The pause between a feature nudge's bubbles. Fixed, not a reading time:
    /// its bubbles are long, and timed by length the guide took half a minute.
    private static let featureNudgeBubbleGap: TimeInterval = 0.8

    /// Overrides how the next `submit()` decides whether a new thread joins the
    /// main thread. `nil`: decide from how the round started. `false`: never (a
    /// `/`-pinned prompt shortcut, which submits like a typed line). `true`: a
    /// regenerate that emptied the main thread — it re-runs under the same id,
    /// so the main thread keeps its row.
    /// Consumed on entry to `submit()`.
    private var nextSubmitMainThread: Bool? = nil

    /// Set by a regenerate just before it re-runs `submit()`, so the re-run
    /// doesn't play the send tone. Consumed on entry to `submit()`.
    private var nextSubmitIsRegenerate = false

    // MARK: - Thread pull (Unified threads)

    /// How far a two-finger pull on the idle prompt has opened the main thread:
    /// 0 is the peek at rest, 1 is the thread's result page. `nil` while no pull
    /// is under way. NotchBody draws every in-between state from this one number
    /// and `openWidth` widens with it, so the idle page becomes the result page
    /// in one continuous motion.
    ///
    /// Only the start and end of a pull (`threadPulling`) publish on the model.
    /// The value itself lives on `threadPullLive`, which the three views that
    /// draw it observe, so a pull frame re-runs those views and not every view
    /// that observes the model.
    private(set) var threadPullProgress: CGFloat? {
        get { threadPulling ? threadPullLive.progress : nil }
        set {
            if let newValue {
                threadPullLive.progress = newValue
                if !threadPulling { threadPulling = true }
            } else {
                if threadPulling { threadPulling = false }
                threadPullLive.progress = 0
            }
        }
    }

    /// A pull is under way. Views that change layout for a pull read this.
    @Published private(set) var threadPulling = false

    /// The pull's progress, for the views that draw it frame by frame.
    let threadPullLive = ThreadPullLive()

    /// Points of pull that reach progress 1. NotchBody sets it from the height
    /// the panel has to grow, so the panel's bottom edge tracks the fingers.
    var threadPullSpan: CGFloat = 240

    /// Cached reveal height for the main thread, keyed by thread fingerprint
    /// and stack width so a pull starts with exact geometry on frame 0 instead
    /// of shrinking toward a 0pt viewport before `onGeometryChange` fires.
    struct MainThreadRevealCache: Equatable {
        let itemID: UUID
        let drawnCount: Int
        let lastTurnID: UUID?
        let lastTurnLength: Int
        let width: CGFloat
        let height: CGFloat
        let partial: Bool
    }
    var mainThreadRevealCache: MainThreadRevealCache?

    /// Updates `threadPullSpan` without causing `travelled` to jump backwards
    /// if a layout measurement refines the span mid-gesture.
    func updateThreadPullSpan(_ newSpan: CGFloat) {
        let clamped = max(newSpan, 1)
        if threadPullGesture == .tracking, threadPullDistance > 0, threadPullSpan > 0 {
            threadPullDistance = threadPullDistance * (clamped / threadPullSpan)
        }
        threadPullSpan = clamped
    }

    /// The row a pull opens — the peek's, fixed when the pull starts.
    private(set) var threadPullItemID: UUID?

    /// Quote picked on the idle page's peek: applied once the pull has
    /// opened the thread (`endThreadPull`).
    private var pendingPeekQuote: String?

    /// Quote on the peek's answer: open the thread, then reply quoting it.
    func quoteFromPeek(_ quote: String) {
        pendingPeekQuote = quote
        animateThreadPullOpen()
        if threadPullProgress == nil { pendingPeekQuote = nil }
    }

    /// The pull under way runs backwards: an upward swipe at the bottom of the
    /// main thread's result page folds the thread back into the peek, from
    /// progress 1 down to 0.
    private var threadPullCollapsing = false

    /// The main thread's result page scroller, reported by NotchBody while the
    /// long layout is mounted. A collapse starts only from its bottom.
    weak var threadScrollView: NSScrollView?
    /// Whether the result page's window ends before the thread's newest turn
    /// (after ⌘F jumped far up), so the bottom of its scroller is not the
    /// bottom of the thread.
    var threadWindowStopsShort = false

    /// The idle prompt + bucket row's height at rest, kept across panel
    /// closes: a collapse can start on a panel that opened straight onto the
    /// result page, before the idle page has been measured.
    var idleBottomRestHeight: CGFloat = 0

    private enum ThreadPullGesture {
        case none, pending, pendingAttach, pendingCollapse, pendingDismiss, tracking, ignoring, coasting
    }
    /// Points a swipe up travels on a result page before it closes the panel.
    private static let threadDismissDistance: CGFloat = 24
    private var threadPullGesture: ThreadPullGesture = .none
    private var threadPullDistance: CGFloat = 0
    private var threadPullSamples: [(time: TimeInterval, delta: CGFloat)] = []
    private var threadPullMonitor: Any?
    /// Counts settles, so each one's ending runs once and only for itself.
    private var threadPullSettle = 0
    /// Drives a settle's frames on the display's VSync (see `settleThreadPull`).
    private var threadPullTicker: ThreadPullDisplayLink?
    /// A click or wheel open waiting for the thread's first measurement, so the
    /// motion starts from the real target geometry.
    private var threadPullAutoOpenPending = false
    /// The reveal is a sent line's, not a pull's: the thread is already in
    /// `turns` (with the new question and its answer on the way), so the reveal
    /// draws `turns` and hands over without reopening the row.
    private(set) var threadPullSubmitting = false

    /// Whether a pull can start: the idle prompt with the peek showing and
    /// nothing else on the page.
    private var threadPullAvailable: Bool {
        // A main thread with a round still streaming isn't on the saved row
        // yet — the prompt reattaches that round instead (see `submit`).
        guard let peek = mainThreadPeek,
              !inFlightRounds.contains(where: { $0.threadID == peek.item.id })
        else { return false }
        return threadPullPageClear
    }

    /// The peek is live (a main-thread round still streaming): a pull down
    /// reattaches that round, as a click or ↓ does, instead of tracking.
    private var threadPullAttachesRound: Bool {
        guard threadPullProgress == nil, let peek = mainThreadPeek,
              inFlightRounds.contains(where: { $0.threadID == peek.item.id })
        else { return false }
        return threadPullPageClear
    }

    /// The idle prompt with nothing else on the page. The unified threads
    /// guide's invitation holds the pull until Start or × answers it.
    private var threadPullPageClear: Bool {
        open && mode == .idle && turns.isEmpty && featureNudge == nil
            && (unifiedIntro == nil || unifiedIntro?.threadID != nil)
            && (autoRetire == nil || autoRetire?.threadID != nil)
            && (welcomeGuide == nil || welcomeGuide?.threadID != nil)
            && !showSettings && !showWhatsNew && !showHistory
            && agentDetailTaskID == nil && !agentComposeActive
            && promptShortcutMode == nil
            && loopIntervalMinutes == nil
            && askComposeImages.isEmpty && droppedFiles.isEmpty && recallPosition == nil
            && !noteSaving && lastSavedNote == nil && noteError == nil
    }

    /// Whether an upward swipe can fold the page back into the peek: the main
    /// thread's result page, settled and scrolled to its bottom, with nothing
    /// on it the idle page at progress 1 doesn't draw, and nothing that would
    /// keep the peek off the idle page once it is back.
    private var threadCollapseAvailable: Bool {
        guard open, mode == .result, !turns.isEmpty, !isStreaming,
              mainThreadPeek?.item.id == threadHistoryID,
              !inFlightRounds.contains(where: { $0.threadID == threadHistoryID })
        else { return false }
        return !showSettings && !showWhatsNew && !showHistory
            && agentDetailTaskID == nil && !fromPromptShortcut
            && visibleAskError == nil && openAgentResume == nil && isConfigured
            && !isResultMoreMenuOpen && !agentComposeActive && !showRoutines
            && promptShortcutMode == nil && loopIntervalMinutes == nil
            && askComposeImages.isEmpty && recallPosition == nil
            && !noteSaving && lastSavedNote == nil
            && threadScrolledToBottom
    }

    /// Whether an upward swipe closes the panel: either a result page scrolled
    /// to its bottom that has no fold back into the peek (a pinned answer,
    /// another thread, a page the collapse won't take), or the idle page itself
    /// (with or without the main-thread peek — matching `MenuBarChat`'s swipe-up
    /// dismiss at short height), with no menu hung off it and no side page open.
    private var threadDismissAvailable: Bool {
        guard open, threadPullProgress == nil else { return false }
        guard !showSettings && !showWhatsNew && !showHistory && !showRoutines
            && agentDetailTaskID == nil && !isFloatingCardOpen
            && !InfoPopoverGate.open && detachDrag == nil
        else { return false }
        if mode == .result, !turns.isEmpty {
            return threadScrolledToBottom
        }
        return mode == .idle
    }

    /// Tracks downward jitter during `.pendingCollapse` so a tiny initial
    /// trackpad wobble doesn't cancel an intentional upward swipe.
    private var threadCollapseJitter: CGFloat = 0

    /// The short layout has no scroller, so it is always at its bottom.
    private var threadScrolledToBottom: Bool {
        guard let scroll = threadScrollView, scroll.window != nil,
              let document = scroll.documentView else { return true }
        return !threadWindowStopsShort
            && scroll.contentView.bounds.maxY >= document.frame.height - 12
    }

    /// Scroll events reach the pull through one app-wide monitor, installed at
    /// launch. It consumes a gesture only once that gesture has become a pull;
    /// everything else passes through. Installed from the peek's first
    /// appearance, a first run had no swipe up to close until a main thread
    /// had been peeked: its first thread opens straight from the prompt.
    func installThreadPullMonitor() {
        guard threadPullMonitor == nil else { return }
        threadPullMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { self.handleThreadPullScroll(event) }
            return consumed ? nil : event
        }
    }

    /// Positive `scrollingDeltaY` moves content down — with natural scrolling,
    /// fingers moving down — which is the pull. Negative, on the main thread's
    /// result page, is the collapse.
    private func handleThreadPullScroll(_ event: NSEvent) -> Bool {
        // The top-right card has no peek to pull: its messages scroll, and
        // every scroll event is theirs. Taking a swipe's start here stalled
        // the card's list until the gesture ended.
        if activeDisplay.map(isCornerDisplay) ?? false {
            threadPullGesture = .none
            return false
        }
        // The coast after the fingers lift belongs to the gesture that ended.
        if event.momentumPhase != [] {
            guard threadPullGesture == .coasting else { return false }
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                threadPullGesture = .none
            }
            return true
        }
        let dy = event.scrollingDeltaY
        // A mouse wheel has no phases, so it can't be tracked: one notch down
        // plays the whole open.
        if event.phase == [] {
            guard dy > 0, threadPullProgress == nil, pullTargetsPanel(event) else { return false }
            if threadPullAttachesRound { return attachMainThreadRound() }
            guard threadPullAvailable else { return false }
            animateThreadPullOpen()
            return true
        }
        switch event.phase {
        case .began:
            threadPullSamples = []
            threadPullDistance = 0
            threadCollapseJitter = 0
            guard threadPullProgress == nil, pullTargetsPanel(event) else {
                threadPullGesture = .ignoring
                return false
            }
            if threadPullAvailable {
                threadPullGesture = .pending
                return true
            }
            if threadPullAttachesRound {
                threadPullGesture = .pendingAttach
                return true
            }
            if threadCollapseAvailable {
                // Not consumed: until the swipe turns out to be a collapse, it
                // may be a scroll, and the thread's scroller needs its start.
                threadPullGesture = .pendingCollapse
                return false
            }
            if threadDismissAvailable {
                // Not consumed, for the same reason as the collapse.
                threadPullGesture = .pendingDismiss
                return false
            }
            threadPullGesture = .ignoring
            return false
        case .changed:
            switch threadPullGesture {
            case .pending:
                // Up, on the idle page, closes the panel (matching MenuBarChat).
                if dy < 0, abs(event.scrollingDeltaX) <= 2 * abs(dy), threadDismissAvailable {
                    threadPullGesture = .pendingDismiss
                    return trackThreadDismiss(dy)
                }
                // Up, or mostly sideways, isn't a pull.
                if dy < 0 || abs(event.scrollingDeltaX) > abs(dy) {
                    threadPullGesture = .ignoring
                    return false
                }
                guard dy > 0, let item = mainThreadPeek?.item else { return true }
                threadPullItemID = item.id
                threadPullGesture = .tracking
                trackThreadPull(dy)
                return true
            case .pendingAttach:
                // Up, on the idle page, closes the panel (matching MenuBarChat).
                if dy < 0, abs(event.scrollingDeltaX) <= 2 * abs(dy), threadDismissAvailable {
                    threadPullGesture = .pendingDismiss
                    return trackThreadDismiss(dy)
                }
                if dy < 0 || abs(event.scrollingDeltaX) > abs(dy) {
                    threadPullGesture = .ignoring
                    return false
                }
                guard dy > 0 else { return true }
                threadPullGesture = .coasting
                _ = attachMainThreadRound()
                return true
            case .pendingCollapse:
                // Allow tiny initial downward wobble (< 6pt) before deciding the
                // user actually intends to scroll back up into older history.
                if dy > 0 {
                    threadCollapseJitter += dy
                    if threadCollapseJitter > 6 {
                        threadPullGesture = .ignoring
                        return false
                    }
                    return false
                }
                if abs(event.scrollingDeltaX) > 2 * abs(dy) && dy != 0 {
                    threadPullGesture = .ignoring
                    return false
                }
                guard dy < 0 else { return false }
                guard beginThreadCollapse() else {
                    threadPullGesture = .ignoring
                    return false
                }
                threadPullGesture = .tracking
                trackThreadPull(dy)
                return true
            case .pendingDismiss:
                if dy > 0 || abs(event.scrollingDeltaX) > 2 * abs(dy) && dy != 0 {
                    threadPullGesture = .ignoring
                    return false
                }
                guard dy < 0 else { return false }
                return trackThreadDismiss(dy)
            case .tracking:
                trackThreadPull(dy)
                return true
            case .coasting:
                return true
            case .none, .ignoring:
                return false
            }
        case .ended, .cancelled:
            switch threadPullGesture {
            case .tracking:
                threadPullGesture = .coasting
                releaseThreadPull()
                return true
            case .pending, .pendingAttach, .coasting:
                threadPullGesture = .coasting
                return true
            case .pendingCollapse, .pendingDismiss, .none, .ignoring:
                threadPullGesture = .none
                return false
            }
        default:
            return threadPullGesture == .tracking
        }
    }

    /// Live pointer-in-island test, immune to stale `.onHover` exit events
    /// after a resize or while the card is pinned.
    func isPointerOverIsland(slop: CGFloat = 2) -> Bool {
        pointerInsideIsland(on: activeDisplay, slop: slop) ?? pointerInside
    }

    /// Judged from where the pointer is, not from `pointerInside`: when the
    /// island resizes under a resting pointer (the split list folding back to
    /// the idle prompt), AppKit sends an exit with no enter after it, and the
    /// hover flag stays false until the pointer leaves and comes back.
    private func pullTargetsPanel(_ event: NSEvent) -> Bool {
        guard event.window is NotchPanel else { return false }
        return isPointerOverIsland(slop: 2)
    }

    private func trackThreadDismiss(_ dy: CGFloat) -> Bool {
        threadPullDistance += -dy
        guard threadPullDistance >= Self.threadDismissDistance else { return true }
        threadPullGesture = .coasting
        DispatchQueue.main.async { [weak self] in
            guard let self, self.threadDismissAvailable else { return }
            self.fullClose()
        }
        return true
    }

    /// Coalesced target progress for `trackThreadPull`, flushed at most once
    /// per runloop turn so high-frequency trackpad scroll events don't trigger
    /// multiple synchronous SwiftUI layout + glass-resize passes in one frame.
    private var pendingThreadPullProgress: CGFloat?

    /// One tracked step: the pull follows the fingers point for point. Reaching
    /// the end opens the thread — or, collapsing, lands on the peek — without
    /// waiting for the fingers to lift.
    private func trackThreadPull(_ dy: CGFloat) {
        // Distance and samples count along the pull's own direction.
        let step = threadPullCollapsing ? -dy : dy
        threadPullDistance = max(0, threadPullDistance + step)
        let now = ProcessInfo.processInfo.systemUptime
        threadPullSamples.append((now, step))
        threadPullSamples.removeAll { now - $0.time > 0.08 }
        let travelled = min(threadPullDistance / max(threadPullSpan, 1), 1)
        let target: CGFloat = threadPullCollapsing ? 1 - travelled : travelled
        if travelled >= 1 {
            pendingThreadPullProgress = nil
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                threadPullProgress = target
            }
            threadPullGesture = .coasting
            endThreadPull(opened: !threadPullCollapsing)
            return
        }
        let shouldSchedule = pendingThreadPullProgress == nil
        pendingThreadPullProgress = target
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingThreadPullProgress()
        }
    }

    private func flushPendingThreadPullProgress() {
        guard let target = pendingThreadPullProgress else { return }
        pendingThreadPullProgress = nil
        guard threadPullGesture == .tracking || threadPullProgress != nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            threadPullProgress = target
        }
    }

    /// Fingers lifted mid-pull: past a third of the way, or flicked down, it
    /// opens; otherwise it settles back to the peek. A collapse lands past a
    /// fifth of the way, or a quick swipe past a tenth; shorter and slower, it
    /// is a reader nudging past the end of the thread, and the page stays.
    private func releaseThreadPull() {
        flushPendingThreadPullProgress()
        guard let progress = threadPullProgress else { return }
        let times = threadPullSamples.map(\.time)
        let elapsed = max((times.max() ?? 0) - (times.min() ?? 0), 1.0 / 120)
        let velocity = threadPullSamples.reduce(0) { $0 + $1.delta } / elapsed
        let speed = velocity / max(threadPullSpan, 1)
        if threadPullCollapsing {
            let travelled = 1 - progress
            let closes = (travelled > 0.2 && velocity > -250) || (travelled > 0.1 && velocity > 400)
            settleThreadPull(open: !closes, velocity: -speed)
            return
        }
        let opens = velocity > 500 || (progress > 0.33 && velocity > -250)
        settleThreadPull(open: opens, velocity: speed)
    }

    /// An upward swipe's first step on the main thread's result page: the page
    /// is swapped for the idle page at progress 1, which draws it identically,
    /// and the swipe runs the reveal backwards from there. The follow-up's
    /// draft moves to the prompt, which continues the same thread.
    private func beginThreadCollapse() -> Bool {
        let id = threadHistoryID
        guard history.contains(where: { $0.id == id }) else { return false }
        let draft = text
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            newChat()
            text = draft
            threadPullItemID = id
            threadPullCollapsing = true
            threadPullProgress = 1
        }
        return true
    }

    /// The whole open as one motion, for a click on the peek or a wheel notch.
    /// The thread mounts at progress 0 first (it looks exactly like the peek);
    /// the motion starts once NotchBody has measured it.
    func animateThreadPullOpen() {
        if attachMainThreadRound() { return }
        guard threadPullProgress == nil, threadPullAvailable,
              let item = mainThreadPeek?.item else { return }
        threadPullItemID = item.id
        threadPullGesture = .none
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { threadPullProgress = 0 }
        threadPullAutoOpenPending = true
        // In case no new measurement arrives (the thread's height is unchanged).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.startPendingThreadPullOpen()
        }
    }

    /// ↓ on the empty idle prompt: the same open as a pull. Returns whether the
    /// main thread was there to open.
    func openMainThreadFromKey() -> Bool {
        if attachMainThreadRound() { return true }
        guard threadPullProgress == nil, threadPullAvailable else { return false }
        animateThreadPullOpen()
        return true
    }

    /// The menu bar chat opening on its idle page while a main-thread round
    /// streams: the round goes back on screen, so its answer keeps arriving.
    func attachLiveMainThreadRound() {
        _ = attachMainThreadRound()
    }

    /// A live peek (a main-thread round still streaming) opens the way its
    /// pending Recent row does: the round goes back on screen.
    private func attachMainThreadRound() -> Bool {
        guard threadPullProgress == nil, open, mode == .idle, turns.isEmpty,
              let item = mainThreadPeek?.item,
              let round = inFlightRounds.last(where: { $0.threadID == item.id })
        else { return false }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            attachInFlightRound(round)
        }
        return true
    }

    /// A line sent from the idle prompt continues the main thread; the page
    /// opens onto it with the same motion as a pull — the idle page stays up,
    /// drawing `turns`, while the progress runs 0 → 1, then hands over to the
    /// result page.
    private func beginSubmitReveal(threadID: UUID) {
        threadPullItemID = threadID
        threadPullSubmitting = true
        threadPullGesture = .none
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { threadPullProgress = 0 }
        threadPullAutoOpenPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.startPendingThreadPullOpen()
        }
    }

    /// NotchBody reports here once it has measured the thread a pull opens.
    func threadPullMeasured() {
        guard threadPullAutoOpenPending else { return }
        DispatchQueue.main.async { [weak self] in self?.startPendingThreadPullOpen() }
    }

    private func startPendingThreadPullOpen() {
        guard threadPullAutoOpenPending, threadPullProgress != nil else { return }
        threadPullAutoOpenPending = false
        settleThreadPull(open: true, velocity: 0)
    }

    /// `velocity` is progress per second, held to ten times the distance left
    /// to cover.
    ///
    /// The settle writes the progress itself, one un-animated value per frame,
    /// as the fingers do while tracking. It used to hand the progress to a
    /// SwiftUI spring, and SwiftUI sometimes stopped interpolating the panel's
    /// width part way (the heights went on) and never called the completion: the
    /// panel sat narrow until a 0.6 s fallback ended the pull, then jumped to
    /// the result page's width in one frame. `threadPullSettle` stops a
    /// settle's ticker once a newer pull or an ending has replaced it.
    private func settleThreadPull(open opens: Bool, velocity: CGFloat) {
        let from = Double(threadPullProgress ?? 0)
        let to: Double = opens ? 1 : 0
        let remaining = to - from
        let initial = abs(remaining) > 0.01
            ? min(max(Double(velocity) / remaining, -10), 10) * remaining : 0
        let spring = Spring(duration: 0.42, bounce: 0)
        let duration = spring.settlingDuration(fromValue: from, toValue: to,
                                               initialVelocity: initial, epsilon: 0.001)
        threadPullSettle += 1
        let settle = threadPullSettle
        var firstTimestamp: CFTimeInterval?
        threadPullTicker?.invalidate()
        let screen = activeDisplay.flatMap { id in
            NSScreen.screens.first { $0.displayID == id }
        } ?? NSScreen.main ?? NSScreen.screens.first
        let ticker = ThreadPullDisplayLink(screen: screen) { [weak self] timestamp in
            guard let self, self.threadPullSettle == settle else {
                return false
            }
            let start = firstTimestamp ?? timestamp
            firstTimestamp = start
            let t = max(0, timestamp - start)
            if t >= duration {
                self.endThreadPull(opened: opens)
                return false
            }
            let value = spring.value(fromValue: from, toValue: to,
                                     initialVelocity: initial, time: t)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { self.threadPullProgress = CGFloat(value) }
            return true
        }
        threadPullTicker = ticker
    }

    /// The pull's last frame. Opened, the idle page at progress 1 is swapped for
    /// the real result page, which is drawn identically, so the swap can't be
    /// seen. Cancelled, the page at progress 0 is the peek it started as. A
    /// collapse ends the same two ways: on the peek, or back on the thread.
    private func endThreadPull(opened: Bool) {
        guard threadPullProgress != nil else { return }
        threadPullSettle += 1
        threadPullTicker?.invalidate()
        threadPullTicker = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if opened, !threadPullSubmitting, let id = threadPullItemID,
               let item = history.first(where: { $0.id == id }) {
                // The draft in the prompt carries into the follow-up field — the
                // prompt already continued this thread.
                let draft = text
                openHistory(item)
                text = draft
                if let quote = pendingPeekQuote { beginReply(quote: quote) }
            }
            pendingPeekQuote = nil
            threadPullProgress = nil
            threadPullItemID = nil
            threadPullSubmitting = false
            threadPullCollapsing = false
        }
    }

    /// Drop a pull in flight — the panel closed or the page changed under it.
    private func resetThreadPull() {
        pendingThreadPullProgress = nil
        threadPullSettle += 1
        threadPullTicker?.invalidate()
        threadPullTicker = nil
        threadPullProgress = nil
        threadPullItemID = nil
        pendingPeekQuote = nil
        threadPullSubmitting = false
        threadPullCollapsing = false
        threadPullAutoOpenPending = false
        if threadPullGesture == .tracking || threadPullGesture == .pending
            || threadPullGesture == .pendingAttach {
            threadPullGesture = .coasting
        }
    }

    /// The main thread can't be deleted: Clear, row Delete and deleting its
    /// last message all leave it in place.
    func isProtectedMainThread(_ item: HistoryItem) -> Bool {
        unifiedThreadsEnabled && item.mainThread
    }

    /// Whether `threadID`'s row is the main thread and the lab is on.
    private func isMainThread(_ threadID: UUID) -> Bool {
        unifiedThreadsEnabled && (history.first(where: { $0.id == threadID })?.mainThread ?? false)
    }

    /// The main thread's newest drawn message and the row it belongs to. The
    /// idle prompt shows the bottom of it. It is the same last message the
    /// thread draws (`Turn.isDrawn`), of either role: a line saved with ⌘↵, an
    /// error, an answer with only sources or links. Nil with the lab off, and
    /// until the main thread has a message.
    ///
    /// While a round on the main thread is still streaming, its question and
    /// answer are only in the round's mirror (the row is written when the round
    /// ends), so the peek draws them from the mirror (`live`, the round's whole
    /// thread).
    var mainThreadPeek: (item: HistoryItem, answer: Turn, live: [Turn]?)? {
        guard unifiedThreadsEnabled else { return nil }
        _ = mainThreadPeekRevision
        for item in history where item.mainThread && item.source == .ask {
            if let round = inFlightRounds.last(where: { $0.threadID == item.id }),
               let answer = round.thread.first(where: { $0.id == round.answerID }),
               !answer.isScheduledRoundInFlight {
                return (item, answer, round.thread)
            }
            // A row parked for a round in flight holds no message of its own
            // yet; the round's mirror above is where its messages are.
            guard !item.pending else { continue }
            if let last = item.conversation.last(where: \.isDrawn) {
                return (item, last, nil)
            }
        }
        return nil
    }

    /// The proxy Notch connects through (Settings → General) — the app's own
    /// requests and the spawned agent CLIs alike. Empty means auto — the app
    /// follows the system proxy natively, and `ProxyConfig` walks the CLIs through
    /// the inherited env, the system proxy, then the login shell. Storage and
    /// resolution live in `ProxyConfig`; this only publishes the field the
    /// settings row binds to.
    @Published var proxyURL: String = ProxyConfig.manual {
        didSet {
            ProxyConfig.manual = proxyURL
            SignalBridge.shared.reloadForProxyChange()
        }
    }

    /// A personal preference the user set in Settings (XII-137), appended after
    /// the built-in persona on the Ask path — "always answer in English",
    /// "I'm a developer, prefer code", "use metric units". Empty = zero behaviour
    /// change (the default). Persisted in UserDefaults.
    @Published var customInstructions: String =
        UserDefaults.standard.string(forKey: NotchModel.customInstructionsKey) ?? ""
    {
        didSet {
            UserDefaults.standard.set(customInstructions, forKey: NotchModel.customInstructionsKey)
        }
    }
    private static let customInstructionsKey = "customInstructions"

    /// Background sensing must earn its interruption: it is now the only place
    /// the engine gets a say at all, and a hint that lights up the closed notch on
    /// every copy needs a strong read. Below this the background default is
    /// *nothing* — and even above it the hint only offers; the user still presses
    /// ⌘C again to file. Nothing is ever routed on a guess.
    static let senseActionFloor = 0.55

    /// Jev's floor: the probability that the clip is one of the save kinds
    /// rather than `none`. Lower than the local floor because Jev decides
    /// "worth saving" directly, and the hint still needs a second ⌘C.
    static let senseRemoteFloor = 0.5

    /// How long a hint stays up with no response before it fades on its own.
    private static let senseHintTimeout: TimeInterval = 5.0

    /// The minimum gap between the hint appearing and a re-copy that counts as a
    /// confirm. People habitually double-tap ⌘C "to make sure it copied" — those
    /// land well under this; a real "saw the hint, pressed again" can't. A re-copy
    /// faster than this refreshes the hint instead of firing it.
    private static let senseMinReaction: TimeInterval = 0.6

    /// Poll cadence for the resting watcher. Each tick is one `changeCount` read
    /// (an Int, no content access) unless the count actually moved.
    private static let senseTickInterval: TimeInterval = 0.5

    private var senseTimer: Timer?
    private var senseDemandWatches: [AnyCancellable] = []
    /// The last `changeCount` the watcher has accounted for. While the panel is
    /// open every tick just re-syncs this, so copies made in-session (including
    /// Notch's own pasteboard writes) can never read as new once the panel closes.
    private var senseLastChangeCount = NSPasteboard.general.changeCount
    /// The clip the current hint is about — a re-copy must match it exactly.
    private var senseClip: String?
    /// When the current hint appeared (the `senseMinReaction` anchor).
    private var senseHintShownAt: Date?
    /// The clip a sense confirm has (or is currently) filing — suppresses both a
    /// re-hint and the in-panel capture chip for the same text, so one copied line
    /// can't be filed twice. Cleared if the write fails (the chip then returns as
    /// the retry path — the text is still safe in the clipboard).
    private var senseCapturedClip: String?
    /// True once a read was attempted while the system's pasteboard-privacy state
    /// is `ask`/`default` (macOS 15.4+). One attempt lets the system surface its
    /// access alert so the user can decide; after that the watcher stays quiet
    /// until Settings says always-allow, instead of prompting on every copy.
    private var senseAskAttempted = false
    private var senseClassifyTask: Task<Void, Never>?
    private var senseDismissTask: Task<Void, Never>?

    /// Arm the resting watcher (called once from `init`) and re-evaluate its
    /// timer whenever demand changes (panel open/closed, Copy Sense, Clipboard
    /// History, or Memory toggled). Stops the timer completely when nothing
    /// needs clipboard polling.
    private func startClipboardSense() {
        senseDemandWatches = [
            ClipboardHistory.shared.$enabled
                .dropFirst()
                .sink { [weak self] _ in
                    DispatchQueue.main.async { self?.syncClipboardSenseTimer() }
                },
            UserMemory.shared.$enabled
                .dropFirst()
                .sink { [weak self] _ in
                    DispatchQueue.main.async { self?.syncClipboardSenseTimer() }
                },
        ]
        syncClipboardSenseTimer()
    }

    private func syncClipboardSenseTimer() {
        let wantsHistory = ClipboardHistory.available && ClipboardHistory.shared.recording
        let wantsSense = copySenseEnabled && ClipboardHistory.shared.feedsMemory
        let needed = !open && (wantsHistory || wantsSense)
        if needed {
            guard senseTimer == nil else { return }
            // Re-baseline before resuming so copies made while open or disabled
            // cannot fire retroactively.
            senseLastChangeCount = NSPasteboard.general.changeCount
            let t = Timer(timeInterval: Self.senseTickInterval, repeats: true) { [weak self] _ in
                // Scheduled on RunLoop.main, so the fire is always on the main
                // thread — assume (not hop to) the actor to keep the tick synchronous.
                MainActor.assumeIsolated { self?.senseTick() }
            }
            t.tolerance = Self.senseTickInterval / 2
            RunLoop.main.add(t, forMode: .common)
            senseTimer = t
        } else if let t = senseTimer {
            t.invalidate()
            senseTimer = nil
            senseLastChangeCount = NSPasteboard.general.changeCount
        }
    }

    private func senseTick() {
        let pb = NSPasteboard.general
        // Panel open: the in-panel clipboard flow owns the pasteboard. Track the
        // count so nothing copied (or written by us) in-session triggers a hint
        // after close.
        guard !open else {
            senseLastChangeCount = pb.changeCount
            return
        }
        let count = pb.changeCount
        // One privacy-gated read decision per copy, shared by the history and
        // Copy Sense: under macOS's ask mode a second check in the same tick
        // would read as a second attempt and be refused.
        var accessAllowed: Bool?
        if count != senseLastChangeCount, ClipboardHistory.available, ClipboardHistory.shared.recording {
            accessAllowed = senseClipboardAccessAllowed()
            if accessAllowed == true { recordClipboardHistory() }
        }
        // Disabled (or memory not fed by copies) still tracks the count, so
        // re-enabling can't act on a stale copy made while off.
        guard copySenseEnabled, ClipboardHistory.shared.feedsMemory else {
            senseLastChangeCount = count
            return
        }
        guard count != senseLastChangeCount else {
            senseExpireHintIfStale()
            return
        }
        senseLastChangeCount = count

        guard let clip = senseReadClipboard(accessAllowed: accessAllowed) else {
            // The clipboard moved to something we won't touch (empty, oversized,
            // concealed, denied…) — any hint about the previous clip is stale.
            senseCancelHint()
            return
        }
        // A write is narrating (saving/saved/failed) — the strip is spoken for.
        // New copies during that beat just pass through unsensed.
        switch clipboardSense {
        case .saving, .saved, .done, .failed:
            return
        default:
            senseClassify(clip)
        }
    }

    /// Read the pasteboard for sensing, or `nil` for anything the background
    /// watcher must not touch. Stricter than `clipboardContextIfEligible`: only a
    /// plain string (a bare URL or file path is never a note), never anything a
    /// password manager marked concealed/transient, and never while the system's
    /// pasteboard-privacy setting denies programmatic reads.
    private func senseReadClipboard(accessAllowed: Bool? = nil) -> String? {
        guard accessAllowed ?? senseClipboardAccessAllowed() else { return nil }
        let pb = NSPasteboard.general
        let types = pb.types ?? []
        let offLimits = ["org.nspasteboard.ConcealedType",
                         "org.nspasteboard.TransientType",
                         "org.nspasteboard.AutoGeneratedType"]
        guard !offLimits.contains(where: { types.contains(NSPasteboard.PasteboardType($0)) })
        else { return nil }
        guard let raw = pb.string(forType: .string) else { return nil }
        let clip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clip.count >= 2, clip.count <= 1500 else { return nil }
        // Text this app itself produced (a parked draft, a copied answer) is not
        // a jot the user wants filed back at them.
        guard !isCurrentSessionText(clip) else { return nil }
        // Credentials are never sensed: no hint, no classification, and nothing
        // sent to the gateway. Runs before either classifier.
        guard !ClipPrivacy.containsSecret(clip) else { return nil }
        return clip
    }

    /// Add the copy that just landed to `ClipboardHistory`, under Copy Sense's
    /// exclusions (concealed or transient types, credentials, Notchi's own text)
    /// but with a longer length cap.
    private func recordClipboardHistory() {
        let pb = NSPasteboard.general
        let types = pb.types ?? []
        let offLimits = ["org.nspasteboard.ConcealedType",
                         "org.nspasteboard.TransientType",
                         "org.nspasteboard.AutoGeneratedType"]
        guard !offLimits.contains(where: { types.contains(NSPasteboard.PasteboardType($0)) }),
              let raw = pb.string(forType: .string) else { return }
        let clip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clip.count >= 2, !isCurrentSessionText(clip), !ClipPrivacy.containsSecret(clip) else { return }
        let front = NSWorkspace.shared.frontmostApplication
        ClipboardHistory.shared.add(clip, app: front?.localizedName, bundleID: front?.bundleIdentifier)
    }

    /// Gate content reads on the system pasteboard-privacy state (macOS 15.4+).
    /// `alwaysAllow` senses freely; `alwaysDeny` never reads; `ask`/`default` get
    /// exactly one attempt per app session — enough for the system to show its
    /// consent alert once, never a prompt-per-copy drip.
    private func senseClipboardAccessAllowed() -> Bool {
        if #available(macOS 15.4, *) {
            switch NSPasteboard.general.accessBehavior {
            case .alwaysAllow:
                return true
            case .alwaysDeny:
                return false
            case .default, .ask:
                if senseAskAttempted { return false }
                senseAskAttempted = true
                return true
            @unknown default:
                return false
            }
        }
        return true
    }

    /// Classify a fresh copy to decide whether it should be judged for memory.
    /// Copies are never executed as reminders, calendar events, questions, or
    /// map launches — they only feed memory when Memory takes copies.
    private func senseClassify(_ clip: String) {
        // Locked: no copy sensing (`NotchiLicense.locked`).
        guard !LicenseLock.isLocked else { return }
        guard ClipboardHistory.shared.feedsMemory else { return }
        guard clip != senseCapturedClip else { return }   // already filed this text
        // The busy dots own the strip while a detached answer streams.
        guard roundsInFlight == 0, !noteSaving else { return }
        senseClassifyTask?.cancel()
        let startedAt = Date()
        senseClassifyTask = Task { [weak self] in
            let shouldOffer: Bool
            if let verdict = await NoNoAccount.shared.sense(clip) {
                // A copy that reads as a question or nothing is left alone.
                shouldOffer = verdict.kind != "none" && verdict.kind != "question"
                    && verdict.saveProbability >= Self.senseRemoteFloor
            } else {
                let reading = await IntentEngine.shared.classify(clip)
                shouldOffer = reading.intent == .note
                    && reading.confidence >= Self.senseActionFloor
            }
            guard !Task.isCancelled, let self, !self.open, self.copySenseEnabled,
                  ClipboardHistory.shared.feedsMemory else { return }
            guard shouldOffer else {
                Self.copyTiming.notice("skipped \(Date().timeIntervalSince(startedAt), format: .fixed(precision: 2))s")
                self.senseCancelHint()
                return
            }
            Self.copyTiming.notice("sense \(Date().timeIntervalSince(startedAt), format: .fixed(precision: 2))s")
            self.senseRemember(clip, startedAt: startedAt)
        }
    }

    /// Judge a fresh copy for memory only. Never creates reminders or calendar
    /// events, never executes commands, and never asks the copy as a question.
    /// When something is saved to the memory folder, it is recorded in the copy
    /// thread (with Undo support) and the resting notch nods briefly; when
    /// nothing belongs in memory, it stays completely silent.
    /// Durations only, never content: `log show --predicate 'category == "copy-timing"'`.
    static let copyTiming = Logger(subsystem: "com.notchglass.app", category: "copy-timing")

    private func senseRemember(_ clip: String, startedAt: Date = Date()) {
        senseClassifyTask?.cancel()
        senseHintShownAt = nil
        guard ClipboardHistory.shared.feedsMemory else { return }
        // Claim the clip now, so the same text copied again is not handled
        // twice. Released on failure.
        senseCapturedClip = clip
        guard !(ai is StubAIService) else {
            senseLetGo()
            return
        }
        let service = ai
        let memory = UserMemory.shared
        let now = Date()
        let clock = DateFormatter()
        clock.dateFormat = "yyyy-MM-dd HH:mm EEEE"
        let prompt = "Now: \(clock.string(from: now)) (\(TimeZone.current.identifier))\n\n"
            + "Memory folder:\n\(memory.promptList)\n\n"
            + "The user just copied:\n\(clip)"
        Task { [weak self] in
            var reply = ""
            do {
                // Bills as memory; the audit log names it a memory check for a copy.
                let chunks = RequestAudit.$purpose.withValue("copy") {
                    NoNoRequestContext.$current.withValue(
                        NoNoRequestContext(surface: NoNoRequestContext.memory)
                    ) {
                        service.stream(system: copyActionSystemPrompt,
                                       messages: [ChatMessage(role: "user", content: prompt)])
                    }
                }
                for try await chunk in chunks { reply += chunk }
            } catch {
                await MainActor.run { self?.senseLetGo() }
                return
            }
            guard let self else { return }
            guard let plan = Self.parseCopyActions(reply), !plan.files.isEmpty else {
                // Nothing worth keeping in memory: stay completely quiet.
                await MainActor.run { self.senseLetGo() }
                return
            }
            let written = await MainActor.run { () -> (captures: [Turn.Capture], failed: Bool) in
                guard ClipboardHistory.shared.feedsMemory else { return ([], false) }
                var captures: [Turn.Capture] = []
                var failed = false
                Self.copyTiming.notice("done \(Date().timeIntervalSince(startedAt), format: .fixed(precision: 2))s")
                for (file, content, appends) in plan.files {
                    guard let name = UserMemory.safeName(file) else { continue }
                    let current = memory.read(name)
                    let before = MemoryFileBefore(file: name, text: current)
                    let text = appends && current != nil
                        ? current!.trimmingCharacters(in: .newlines) + "\n" + content
                        : content
                    guard memory.write(name, content: text) == nil else { failed = true; continue }
                    if let data = try? JSONEncoder().encode(before),
                       let link = String(data: data, encoding: .utf8) {
                        captures.append(Turn.Capture(kind: .memory, link: link))
                    }
                }
                return (captures, failed)
            }
            guard !written.failed else {
                await MainActor.run { self.senseWriteFailed() }
                return
            }
            guard !written.captures.isEmpty else {
                await MainActor.run { self.senseLetGo() }
                return
            }
            await MainActor.run {
                self.senseAnswered(clip: clip, reply: plan.reply, emoji: "",
                                   captures: written.captures, at: now)
            }
        }
    }

    /// Record a remembered copy in the copy thread and give a brief saved nod.
    private func senseAnswered(clip: String, reply: String, emoji: String,
                               captures: [Turn.Capture], at date: Date) {
        postCopyReply(clip: clip, reply: reply, emoji: emoji, captures: captures, at: date)
        senseClip = nil
        clipboardSense = copySenseEnabled ? .saved(panel: .note) : .idle
        senseDismiss(after: 2.4)
    }

    /// Ask a copied question in the main thread, headless: the round streams
    /// there like one typed at the notch, with the resting notch's busy ear.
    /// The one thread everything a copy triggers goes into: quick answers,
    /// what was saved or set. It is a thread of its own in Recent, kept apart
    /// from the main thread, under a fixed title.
    private static let copyThreadKey = "copyThreadID"
    private var copyMarksCache: (key: CopyMarksKey, marks: [UUID: CopyMark])?
    var copyThreadID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.copyThreadKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: Self.copyThreadKey) }
    }

    /// The copy thread's row, when it still exists.
    private var copyThreadIndex: Int? {
        guard let id = copyThreadID else { return nil }
        return history.firstIndex(where: { $0.id == id && !$0.pending })
    }

    /// The copy thread's turns, oldest first, with a round still being
    /// written; empty when there is none.
    var copyThreadConversation: [Turn] {
        _ = mainThreadPeekRevision
        if let id = copyThreadID,
           let round = inFlightRounds.last(where: { $0.threadID == id }) {
            return round.thread
        }
        return copyThreadIndex.map { history[$0].conversation } ?? []
    }

    /// One line in the main thread for the copies after one round: the copied
    /// text, and what the copy thread did with them.
    struct CopyMark: Equatable, Identifiable {
        var id: UUID
        var copies: [String]
        /// The sentence form, for VoiceOver.
        var summary: String
        /// What the replies did, by kind ("answer", "memory", …), in display order.
        var counts: [Count]

        struct Count: Equatable {
            var kind: String
            var n: Int
        }
    }

    /// The copy marks for the main thread on screen, keyed by the turn they
    /// follow: the last turn of the round asked before the copies. Copies
    /// older than the thread's first question are left out.
    func copyThreadMarks(for drawn: [Turn]) -> [UUID: CopyMark] {
        // `.load` too: a follow-up's thread is on screen while it waits, and a
        // mark that only arrived with `.result` pushed the question down.
        guard mode != .idle else { return [:] }
        return copyThreadMarks(for: drawn, in: threadHistoryID)
    }

    /// The same marks for `threadID`'s turns, for a pull that is opening it.
    func copyThreadMarks(for drawn: [Turn], in threadID: UUID?) -> [UUID: CopyMark] {
        guard let threadID, isMainThread(threadID), copyThreadIndex != nil,
              let lastID = drawn.last?.id else { return [:] }
        // The thread redraws on every scroll step and every model change, and
        // the marks below walk all of its turns for each copy. Worked out again
        // only when the turns or the copy thread changed.
        let copies = copyThreadConversation
        var signature = Hasher()
        for turn in copies {
            signature.combine(turn.id)
            signature.combine(turn.role)
            signature.combine(turn.isError)
            signature.combine(turn.streaming)
            signature.combine(turn.sentAt)
            signature.combine(turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            for capture in turn.captures { signature.combine(capture.kind.rawValue) }
        }
        let key = CopyMarksKey(threadID: threadID, count: drawn.count, firstID: drawn.first?.id,
                               lastID: lastID, copies: signature.finalize(),
                               join: L("copyMark.join"))
        if let cached = copyMarksCache, cached.key == key { return cached.marks }
        let marks = computeCopyThreadMarks(for: drawn, lastID: lastID, copies: copies)
        copyMarksCache = (key, marks)
        return marks
    }

    private struct CopyMarksKey: Equatable {
        var threadID: UUID
        var count: Int
        var firstID: UUID?
        var lastID: UUID
        var copies: Int
        var join: String
    }

    private func computeCopyThreadMarks(for drawn: [Turn], lastID: UUID,
                                        copies: [Turn]) -> [UUID: CopyMark] {
        // Each main turn with the time its round was asked.
        var anchors: [(id: UUID, at: Date)] = []
        var roundAt: Date?
        for turn in drawn {
            if turn.role == "user", let at = turn.sentAt { roundAt = at }
            if let roundAt { anchors.append((turn.id, roundAt)) }
        }
        // Each copy with what its reply did.
        struct Exchange { var id: UUID; var copy: String; var at: Date?; var counts: [String: Int] = [:] }
        var exchanges: [Exchange] = []
        for turn in copies {
            if turn.role == "user" {
                exchanges.append(Exchange(id: turn.id, copy: turn.text, at: turn.sentAt))
            } else if !exchanges.isEmpty, !turn.isError {
                if !turn.captures.isEmpty {
                    for capture in turn.captures {
                        exchanges[exchanges.count - 1].counts[capture.kind.rawValue, default: 0] += 1
                    }
                } else if turn.streaming
                    || !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    exchanges[exchanges.count - 1].counts["answer", default: 0] += 1
                }
            }
        }
        // One group per turn.
        struct Group { var id: UUID; var copies: [String]; var counts: [String: Int] }
        var groups: [UUID: Group] = [:]
        for exchange in exchanges where !exchange.counts.isEmpty {
            let anchor: UUID?
            if anchors.isEmpty {
                anchor = lastID
            } else if let at = exchange.at {
                anchor = anchors.last(where: { $0.at <= at })?.id
            } else {
                anchor = nil
            }
            guard let anchor else { continue }
            if groups[anchor] == nil {
                groups[anchor] = Group(id: exchange.id, copies: [], counts: [:])
            }
            groups[anchor]!.copies.append(exchange.copy)
            groups[anchor]!.counts.merge(exchange.counts, uniquingKeysWith: +)
        }
        // Answered questions are not counted: the line names what was filed.
        let order = ["memory", "note", "reminder", "reminderUpdate",
                     "event", "mailDraft", "copied"]
        return groups.compactMapValues { group in
            let counts = order.compactMap { kind -> CopyMark.Count? in
                guard let n = group.counts[kind], n > 0 else { return nil }
                return CopyMark.Count(kind: kind, n: n)
            }
            guard !counts.isEmpty else { return nil }
            let parts = counts.map { c in
                c.n == 1 ? L("copyMark.\(c.kind).one") : L("copyMark.\(c.kind).many", c.n)
            }
            return CopyMark(id: group.id, copies: group.copies,
                            summary: L("copyMark.format", parts.joined(separator: L("copyMark.join"))),
                            counts: counts)
        }
    }

    /// A remembered copy's exchange in the copy thread: the copy as the user's
    /// line, and the model's one-line reply with what it saved to memory.
    private func postCopyReply(clip: String, reply: String, emoji: String,
                               captures: [Turn.Capture], at date: Date) {
        guard !reply.isEmpty || !captures.isEmpty else { return }
        var question = Turn(role: "user", text: clip)
        question.sentAt = date
        question.usedClipboard = true
        question.reaction = emoji.isEmpty ? nil : emoji
        var answer = Turn(role: "assistant", text: reply)
        answer.captures = captures
        // Into the copy thread, unless a round on it is still being written
        // (then a thread of its own, so the round is not overwritten).
        var item: HistoryItem
        if let index = copyThreadIndex,
           !inFlightRounds.contains(where: { $0.threadID == history[index].id }) {
            item = history.remove(at: index)
            item.turns = item.conversation + [question, answer]
            item.a = reply
            item.t = Date()
        } else {
            item = HistoryItem(q: clip, a: reply, t: Date(), turns: [question, answer])
            item.source = .ask
            item.subThread = true
            item.title = L("copyThread.title")
            if copyThreadIndex == nil { copyThreadID = item.id }
        }
        history.insert(item, at: 0)
        saveHistory()
        // The thread on screen, kept in step while its page is up.
        if mode == .result, threadHistoryID == item.id { turns = item.conversation }
    }

    struct CopyActions: Equatable {
        /// File, text, and whether the text is added to the file's end.
        var files: [(String, String, Bool)] = []
        var reply = ""
        var isEmpty: Bool { files.isEmpty }
        static func == (a: Self, b: Self) -> Bool {
            a.reply == b.reply
                && a.files.map(\.0) == b.files.map(\.0)
                && a.files.map(\.1) == b.files.map(\.1) && a.files.map(\.2) == b.files.map(\.2)
        }
    }

    /// A line of a keyed reply ("REPLY: …", "FILE: …"), trimmed, with a
    /// full-width colon after the key read as ":". A model answering in
    /// Chinese writes "REPLY：".
    static func keyedLine<S: StringProtocol>(_ line: S) -> String {
        let head = line.trimmingCharacters(in: .whitespaces)
        guard let colon = head.firstIndex(of: "："), colon > head.startIndex,
              head[..<colon].allSatisfy({ $0.isASCII && $0.isLetter }) else { return head }
        return head.replacingCharacters(in: colon...colon, with: ":")
    }

    /// `copyActionSystemPrompt`'s reply: memory file writes only (`FILE:` /
    /// `APPEND:`) plus an optional `REPLY:` line. Any action directives
    /// (`REMINDER:`, `EVENT:`, `ASK`, `EMOJI:`) are ignored so a copy can never
    /// execute side effects outside memory. Empty for `NONE`; nil when
    /// malformed.
    static func parseCopyActions(_ reply: String, calendar: Calendar = .current) -> CopyActions? {
        _ = calendar
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        var plan = CopyActions()
        if text.uppercased() == "NONE" { return plan }
        var file: String?
        var appending = false
        var body: [Substring] = []
        func flush() {
            guard let f = file else { return }
            let trimmed = body.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                plan.files.append((f, trimmed + "\n", appending))
            }
            file = nil
            body = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let head = keyedLine(line)
            let upper = head.uppercased()
            func value(_ key: String) -> Substring { Substring(head.dropFirst(key.count)).drop { $0 == " " } }
            if upper.hasPrefix("REMINDER:") || upper.hasPrefix("EVENT:") || upper == "ASK" || upper.hasPrefix("EMOJI:") {
                // Hard guardrail: copies are never executed as reminders, events, or Ask rounds.
                flush()
            } else if upper.hasPrefix("REPLY:") {
                flush()
                plan.reply = String(value("REPLY:"))
            } else if upper.hasPrefix("FILE:") {
                flush()
                file = String(value("FILE:"))
                appending = false
            } else if upper.hasPrefix("APPEND:") {
                flush()
                file = String(value("APPEND:"))
                appending = true
            } else if file != nil {
                body.append(line)
            } else if !head.isEmpty {
                return nil   // text outside any block
            }
        }
        flush()
        return plan
    }

    /// Settings → Memory's instruction box: the model rewrites or deletes the
    /// memory files the way the user says. Returns false when the request
    /// failed or the reply could not be read; nothing is changed then.
    func editMemory(instruction: String) async -> Bool {
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !(ai is StubAIService) else { return false }
        let memory = UserMemory.shared
        let prompt = "Memory folder:\n\(memory.promptContents)\n\nThe user says:\n\(instruction)"
        let service = backgroundService(ai)
        var reply = ""
        do {
            let chunks = NoNoRequestContext.$current.withValue(
                NoNoRequestContext(surface: NoNoRequestContext.memory)
            ) {
                service.stream(system: memoryEditSystemPrompt,
                               messages: [ChatMessage(role: "user", content: prompt)])
            }
            for try await chunk in chunks { reply += chunk }
        } catch {
            return false
        }
        guard let ops = Self.parseMemoryEdits(reply) else { return false }
        for op in ops {
            switch op {
            case .write(let file, let content): memory.write(file, content: content)
            case .delete(let file): memory.remove(file)
            }
        }
        return true
    }

    enum MemoryEdit: Equatable {
        case write(file: String, content: String)
        case delete(file: String)
    }

    /// `memoryEditSystemPrompt`'s reply as file operations: `[]` for NONE, nil
    /// when it does not follow the format.
    static func parseMemoryEdits(_ reply: String) -> [MemoryEdit]? {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.uppercased() == "NONE" { return [] }
        var ops: [MemoryEdit] = []
        var file: String?
        var body: [Substring] = []
        func flush() {
            guard let f = file else { return }
            let content = body.joined(separator: "\n").trimmingCharacters(in: .newlines)
            ops.append(.write(file: f, content: content + "\n"))
            file = nil
            body = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let head = keyedLine(line)
            if head.uppercased().hasPrefix("FILE:") {
                flush()
                file = head.dropFirst(5).trimmingCharacters(in: .whitespaces)
            } else if head.uppercased().hasPrefix("DELETE:") {
                flush()
                ops.append(.delete(file: head.dropFirst(7).trimmingCharacters(in: .whitespaces)))
            } else if file != nil {
                body.append(line)
            } else if !head.isEmpty {
                return nil   // text outside any block
            }
        }
        flush()
        return ops.isEmpty ? nil : ops
    }

    /// The judgment itself failed before anything showed: release the clip so
    /// a later copy of it is judged again, and keep the notch still.
    private func senseLetGo() {
        senseCapturedClip = nil
        senseClip = nil
        clipboardSense = .idle
    }

    private func senseWriteFailed() {
        // Release the claim: the text is still safe in the clipboard, and the
        // in-panel capture chip becomes the retry path.
        senseCapturedClip = nil
        senseClip = nil
        clipboardSense = copySenseEnabled ? .failed : .idle
        senseDismiss(after: 2.4)
    }

    /// Retract the strip after a terminal cue has had its beat.
    private func senseDismiss(after seconds: TimeInterval) {
        senseDismissTask?.cancel()
        senseDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            switch self.clipboardSense {
            case .saved, .done, .failed: self.clipboardSense = .idle
            default: break
            }
        }
    }

    /// Fade an unanswered hint once it has outstayed `senseHintTimeout`.
    private func senseExpireHintIfStale() {
        guard clipboardSense.isOffer, let shown = senseHintShownAt,
              Date().timeIntervalSince(shown) > Self.senseHintTimeout else { return }
        senseCancelHint()
    }

    /// Drop a visible hint (never a saving/saved narration — those settle on
    /// their own via `senseDismiss`).
    private func senseCancelHint() {
        senseClassifyTask?.cancel()
        if clipboardSense.isOffer { clipboardSense = .idle }
        senseClip = nil
        senseHintShownAt = nil
    }

    /// Tear the whole sense state down (setting toggled off, panel opened).
    private func senseReset() {
        senseClassifyTask?.cancel()
        senseDismissTask?.cancel()
        clipboardSense = .idle
        senseClip = nil
        senseHintShownAt = nil
    }

    // MARK: - Open / collapse

    /// The key of the top-right card the menu bar icon opens: a panel of its own
    /// beside the per-screen panels, so the screen's resting notch stays as it is.
    /// Not a real display ID; `AppDelegate` picks the card's screen on each open.
    static let menuBarCardDisplay: CGDirectDisplayID = .max - 1

    /// The key of the Notchi window (`WorkspaceWindowController`): the
    /// conversation in a window of its own, the same session the island and the
    /// card show. Not a real display ID.
    static let workspaceDisplay: CGDirectDisplayID = .max - 2

    /// The Notchi window is on screen. Kept by `WorkspaceWindowController`.
    @Published var workspaceShown = false

    /// The Notchi window holds the conversation: leaving, resigning key and
    /// the close beats do not fold it. Only closing the window does.
    var holdsWorkspace: Bool { open && activeDisplay == Self.workspaceDisplay }

    /// Opens the Notchi window, or brings it forward, with the conversation on
    /// screen in it.
    func openWorkspace() {
        WorkspaceWindowController.shared.present(model: self)
    }

    /// Moves the conversation into the Notchi window. A session open on the
    /// island or the card moves with everything on it; a closed one reopens the
    /// way a hover would (the parked page, a live round, else the idle prompt).
    func claimWorkspace() {
        if showSettings { closeSettings() }
        if showWhatsNew { showWhatsNew = false }
        if !open { mode = .idle }
        openPanel(on: Self.workspaceDisplay)
    }

    /// Whether the island on `display` should render expanded. A `nil` active
    /// display means "no specific screen claimed the panel" (debug launch paths
    /// set `open` directly) and unfurls everywhere; otherwise only the claiming
    /// screen expands.
    func isOpen(on display: CGDirectDisplayID?) -> Bool {
        open && (activeDisplay == nil || display == nil || activeDisplay == display)
    }

    /// The menu bar card is open and `display` is a notch. An entry or click on
    /// that notch opens it with the card's content, through the same gates as
    /// an entry on a closed notch.
    func cardOpenElsewhere(than display: CGDirectDisplayID?) -> Bool {
        open && (activeDisplay == Self.menuBarCardDisplay || activeDisplay == Self.workspaceDisplay)
            && display != nil && display != activeDisplay && !cardFlyingOut
    }

    /// Point the panel at `display`, or keep the current screen; a panel that
    /// has none yet takes `summonDisplay`.
    private func claimDisplay(_ display: CGDirectDisplayID?) {
        // A reopen during the card's flight out keeps the page up.
        if cardFlyingOut {
            cardFlight?.cancel()
            cardFlight = nil
            cardFlyingOut = false
            cardCloseCleanup?()
            cardCloseCleanup = nil
        }
        if let display {
            activeDisplay = display
        } else if activeDisplay == nil {
            activeDisplay = summonDisplay()
        }
    }

    /// Open (or migrate) the panel on the given screen. Hovering another screen's
    /// resting notch while the panel is open elsewhere moves the whole island —
    /// conversation and all — to where the user actually is. `activeDisplay` is
    /// set BEFORE `open` so AppDelegate's combined observer keys the right panel.
    /// `velocity` is the cursor's approach vector (zero for non-hover opens);
    /// it must land before `open` so the island's animation reads it fresh.
    /// The screen whose canvas is rendering the open panel's content unseen,
    /// shortly after launch (see `prewarmPanel`). Nil otherwise.
    @Published private(set) var prewarmDisplay: CGDirectDisplayID?

    /// Render the open panel's content once, invisible, so the first real open
    /// doesn't pay for building it. That first build — view types, text layout,
    /// glass and blur surfaces, shader setup — blocked the main thread for
    /// 0.3–0.4s on the first click after every launch; later opens reuse what it
    /// set up. A no-op while the panel is open.
    func prewarmPanel(on display: CGDirectDisplayID?) {
        guard !open, prewarmDisplay == nil, let display else { return }
        prewarmDisplay = display
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.prewarmDisplay = nil
        }
    }

    func openPanel(on display: CGDirectDisplayID?, velocity: CGVector = .zero) {
        ClickOpenProbe.shared.note("openPanel edge=\(!open) display=\(display.map(String.init) ?? "nil")")
        prewarmDisplay = nil
        claimDisplay(display)
        // Only the *closed→open* edge sets the clipboard baseline. Hover fires
        // `openPanel` again on every re-enter and on display migration while already
        // open — re-baselining there would clobber a copy the user made mid-session.
        // The baseline is the count from when the notch was last *resting* (before
        // this open), NOT the count right now: the user copies first and opens
        // second, so by now the copy has already bumped the live count. Carrying the
        // pre-open resting value forward is what lets that copy-then-open read as
        // fresh in `clipboardContextIfEligible`.
        if !open {
            replyOnly = false
            openedFromNotification = false
            replyComposerShown = false
            replyBubblesGone = 0
            replyVanishTask?.cancel()
            replyVanishTask = nil
            // The entry vector belongs to the closed→open EDGE and nowhere else.
            // Setting it on every call meant the synthetic enter that the unfurling
            // island fires at its own parked pointer — the island arriving at the
            // cursor, which `hoverEntered` forwards straight back here — overwrote
            // the real approach with whatever the last 120ms held. On a click open
            // that is the press's own jitter: a couple of points over a few
            // milliseconds, i.e. hundreds of points per second, pointing wherever
            // the hand happened to twitch. `applyEntryKick` then read it off the
            // `isOpen` edge and shoved the panel sideways on every single open.
            entryVelocity = velocity
            // Seed the hover flag from where the pointer really is: a hover-open
            // already had `.onHover` set it, but a hot-key summon under a resting
            // cursor gets no fresh enter event, and its chips would stay hidden
            // with the pointer sitting right on them. Unknown geometry falls back
            // to "shown" — the pre-hide behaviour.
            pointerInside = pointerInsideIsland(on: display, slop: 16) ?? true
            // One trackpad tap on the closed→open edge only — hover re-enters and
            // display migrations while already open stay silent, as do the
            // programmatic opens (settings / What's New), which can
            // fire without the cursor on the island.
            Haptics.alignment()
            pasteboardChangeCountAtOpen = pasteboardChangeCountAtRest
            // A grant sent while the app runs reaches the prompt's chip on this
            // open, not the next launch. Here rather than in NotchBody: the body
            // mounts already open and never sees this edge.
            // The unified threads guide needs the gift. Decided here, from the
            // account the launch already read, so the first frame of this open
            // already shows the invitation; decided again after the refresh
            // for an account that was not read yet.
            maybeStartUnifiedIntro()
            maybeStartAuditIntro()
            maybePostPaidCutoffNotice()
            maybePostMailIntro()
            autoUpdateNotesThisOpen = maybeShowAutoUpdateNotes()
            // Defer background account/nudge/announcement refreshes past the open
            // spring so they never contend with the first frames of panel unfurl.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self, self.open else { return }
                await NoNoAccount.shared.refreshIfStale()
                await NotchiMailbox.shared.refresh()
                await FeatureNudges.shared.refreshIfDue()
                self.maybeStartUnifiedIntro()
                self.maybeStartAuditIntro()
                self.maybePostPaidCutoffNotice()
                self.maybePostMailIntro()
                self.maybeStartFeatureNudge()
                await Announcements.shared.refreshIfDue()
                self.maybeShowAnnouncement()
            }
            let attachableRound = inFlightRounds.last(where: { round in
                !unifiedThreadsEnabled || !isSubThreadID(round.threadID)
            })
            if mode == .idle, turns.isEmpty, let round = attachableRound {
                // A round is still streaming in the background — the busy
                // extension is out, and hovering the working notch should land
                // on the answer being written, not on the idle prompt with the
                // work hidden behind a Recent row. Sub-thread rounds (such as
                // background loops) stay out of this path so they never hijack
                // the full-screen panel. Newest round wins when several are in
                // flight (older ones stay reachable through their pending Recent
                // rows). The parked idle draft is deliberately NOT consumed on
                // this path: it stays parked and hands back on the next plain
                // idle open. Any parked page IS dropped: the live round is newer
                // activity than the snapshot.
                attachInFlightRound(round)
                parkedSession = nil
            } else {
                // A return within the TTL lands back on the parked page — the
                // thread being read, the half-typed follow-up, the settings form.
                // Past the TTL the snapshot is stale context: drop it and open
                // fresh (the conversation is still one tap away in Recent).
                if let parked = parkedSession,
                   Date().timeIntervalSince(parked.closedAt) <= Self.parkedSessionTTL {
                    restoreParkedSession(parked)
                }
                parkedSession = nil
                // Hand back an unsent idle draft parked at the last close, so folding
                // the notch away and re-opening it doesn't drop what the user was
                // typing. Only into a fresh, empty idle prompt — never clobber a line
                // already in the box (e.g. one restored with the panel). Consumed here
                // so it's handed back exactly once. Runs on the closed→open edge only:
                // hover re-enters and display migrations keep `open` true and skip it.
                if mode == .idle, !hasText, !savedIdleDraft.isEmpty {
                    text = savedIdleDraft
                }
                savedIdleDraft = ""
            }
            // Opening the panel is the app being *used*, which is the moment the
            // curated shortlists want to be current — launch alone misses a Mac
            // that stays up for a week. A cheap no-op inside the manifest's TTL.
            Task.detached(priority: .background) { await RemoteModelManifest.refreshIfDue() }
        }
        // A hover re-entry supersedes any pending leave watch — and any pending
        // entry watch has just been answered (by itself or by another route in).
        cancelLeaveWatch()
        cancelEntryWatch()
        // Re-entering during the close beat cancels it: clear the flag so the
        // content (held mounted while `open` is true) springs back to full size,
        // and the pending `beginClose` timer no-ops.
        closing = false
        open = true
        // An open retires a visible sense hint (the panel takes over the screen),
        // while a saving/saved narration settles on its own timer, just unseen.
        if clipboardSense.isOffer { senseCancelHint() }
    }

    /// Toggle the panel from a global hot key: open it on `display` if resting,
    /// or close it if it's already showing. Summoned by keyboard, so it routes
    /// through `openPanel` (idle prompt, clipboard baseline preserved) on the open
    /// edge and a hard `fullClose` on the close edge — no hover required.
    func toggleSummon(on display: CGDirectDisplayID?) {
        // The Notchi window holds the conversation: the hot key puts it away
        // while it is in front, and brings it back to the front otherwise.
        if holdsWorkspace {
            WorkspaceWindowController.shared.toggleFromHotKey()
            return
        }
        if open {
            fullClose()
        } else {
            mode = .idle
            openPanel(on: display)
        }
    }

    /// Toggle the inline settings panel. Opening it folds the recent list away
    /// (they share the same slot below the prompt) and drops any keyboard
    /// highlight; closing returns to the bare idle prompt.
    func toggleSettings() {
        if !showSettings, holdsWorkspace, let presentSettingsWindow {
            presentSettingsWindow()
            return
        }
        if !showSettings, let active = activeDisplay, isCornerDisplay(active),
           let presentSettingsWindow {
            if open { fullClose() }
            presentSettingsWindow()
            return
        }
        showSettings.toggle()
        if showSettings {
            showWhatsNew = false
            showHistory = false
            highlightedHistoryIndex = nil
        }
    }

    /// Open the panel straight into settings — the path the gear and ⌘, take.
    /// Works whether the panel was resting or already open on some other view.
    /// `display` says which screen should host it (AppDelegate passes the screen
    /// under the mouse when ⌘, fires from anywhere); nil keeps the current one.
    func openSettings(on display: CGDirectDisplayID? = nil) {
        // The Notchi window shows Settings in its own window, as the card does,
        // and keeps its conversation.
        if display == nil, holdsWorkspace, let presentSettingsWindow {
            presentSettingsWindow()
            return
        }
        // The floating card shows Settings in its own standard window.
        if let target = display ?? activeDisplay ?? summonDisplay(),
           isCornerDisplay(target), let presentSettingsWindow {
            if open { fullClose() }
            presentSettingsWindow()
            return
        }
        // Summoned by keyboard, not approached by mouse — a stale entry vector
        // from an earlier hover must not kick the settings unfurl sideways.
        entryVelocity = .zero
        claimDisplay(display)
        // Same closed→open-edge rule as openPanel: adopt the pre-open resting
        // baseline so a copy-then-⌘, still leaves the clipboard eligible for the
        // first Ask, and a re-open while already open doesn't clobber it.
        if !open {
            pasteboardChangeCountAtOpen = pasteboardChangeCountAtRest
        }
        // Cancel any in-flight close beat (see `openPanel`), and any pending
        // leave watch — this keyboard summon supersedes it.
        closing = false
        cancelLeaveWatch()
        open = true
        mode = .idle
        showSettings = true
        showWhatsNew = false
        showHistory = false
        highlightedHistoryIndex = nil
    }

    /// Open Settings on a provider's Model pane — the path the detail card's
    /// first-party pill takes. Closes any open model menu first so the island
    /// is not sitting under a picker that no longer has a job.
    func openProviderSettings(_ provider: Provider, on display: CGDirectDisplayID? = nil,
                              addCredit: Bool = false) {
        // Before the provider: its `onChange` reads this flag.
        pendingAddCredit = addCredit
        pendingSettingsProvider = provider
        settingsSection = "Model"
        // The recents card is a child window and does not fade with the
        // settings spring. Take the binding down without that animation so
        // SwiftUI does not keep the card alive until the spring ends.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            showAskModelPicker = false
            showModelPicker = false
            showAgentPicker = false
            isModelPickerOpen = false
        }
        openSettings(on: display)
    }

    /// Open Settings on the Model pane, where the search-service picker lives —
    /// the action a failed web search offers.
    func openSearchSettings() {
        settingsSection = InlineSettingsView.Section.model.rawValue
        openSettings()
    }

    /// Open Settings on the Chat pane, scrolled to Notchi's email address setup.
    func openMailSettings() {
        settingsSection = InlineSettingsView.Section.chat.rawValue
        pendingSettingsSearchKey = "mail.title"
        openSettings()
    }

    /// Leave settings and return to the idle prompt (panel stays open).
    func closeSettings() {
        showSettings = false
        confirmingDisconnect = false
    }

    /// Open the panel straight into the "What's New" release notes — the path ⌘↵,
    /// the input-row cue, and the once-per-version auto-show all take. Mirrors
    /// `openSettings`: works whether the panel was resting or already open, clears
    /// any stale entry vector so the keyboard summon doesn't kick the unfurl, and
    /// folds the recent list / settings away (they share the same body slot).
    /// Marks the running version as seen so the cue and auto-show don't re-fire.
    func openWhatsNew(on display: CGDirectDisplayID? = nil) {
        entryVelocity = .zero
        claimDisplay(display)
        if !open {
            pasteboardChangeCountAtOpen = pasteboardChangeCountAtRest
        }
        // Cancel any in-flight close beat (see `openPanel`), and any pending
        // leave watch — this keyboard summon supersedes it.
        closing = false
        cancelLeaveWatch()
        open = true
        mode = .idle
        showWhatsNew = true
        showSettings = false
        showHistory = false
        highlightedHistoryIndex = nil
        WhatsNewService.shared.markSeen()
    }

    /// Leave What's New and return to the idle prompt (panel stays open).
    func closeWhatsNew() {
        showWhatsNew = false
    }

    /// Toggle the pin on the answer currently on screen. Pinned → the pointer can
    /// leave without folding the panel (see `collapseOnLeave`). Unpinning while the
    /// pointer is already off the island re-arms the normal leave-fold immediately,
    /// so an un-pin doesn't strand a panel open until the next hover.
    func toggleAnswerPin() {
        if isAnswerPinned, pinIsAuto, let id = cardThreadID {
            autoPinDeclinedThreads.insert(id)
        }
        isAnswerPinned.toggle()
        autoPinLapseID = nil
        pinIsAuto = false
        cardPinPendingID = nil
        if !isAnswerPinned { collapseOnLeave(from: activeDisplay) }
    }

    /// Whether ⌘P and double-click may toggle the pin: wherever a pin button is on
    /// screen. The only `.load` page without one is the first question's bare wait
    /// (`turns` empty); a follow-up in `.load` shows the thread and its header pin.
    var canTogglePin: Bool {
        !(mode == .load && turns.isEmpty) && !showWhatsNew
    }

    /// Set when a leave arrived while a permission prompt held the panel.
    private var leaveHeldByPrompt = false

    /// The permission prompts are answered: run the leave that was held, if one
    /// was. A panel the pointer never left (a keyboard summon) stays open.
    func resumeLeaveAfterPrompt() {
        guard leaveHeldByPrompt else { return }
        leaveHeldByPrompt = false
        collapseOnLeave(from: activeDisplay)
    }

    /// True while any non-permission hold gate is suppressing leave-collapse.
    private var isLeaveHeldByGate: Bool {
        replyOnly
            || isAnswerPinned || isFloatingCardOpen || InfoPopoverGate.open || detachDrag != nil
            || hasUnsentInput
            || cardPinPendingID != nil
            || TelegramBridge.shared.holdsPanel || SignalBridge.shared.holdsPanel || MCPConnectorAuth.shared.holdsPanel
            || UpdaterService.shared.phase == .updating
    }

    /// A gate that held the panel open (floating menu, popover, unsent draft)
    /// just cleared. If the pointer is already off the island, re-run the leave
    /// check on the next runloop turn — AppKit won't send another `mouseExited`
    /// for a cursor that left while the gate was up.
    func resumeLeaveIfOutside() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.open, !self.isLeaveHeldByGate, !PermissionPromptGate.open else { return }
            guard self.pointerInsideIsland(on: self.activeDisplay, slop: 2) == false else { return }
            self.collapseOnLeave(from: self.activeDisplay)
        }
    }

    /// The active panel lost keyboard focus (e.g. the user clicked another app).
    /// When the pointer is already off the island and nothing is holding the
    /// panel open, fold it immediately — covers keyboard summons (where the
    /// pointer never entered the island, so `.onHover(false)` never fired) and
    /// leaves whose watch was cancelled or still waiting for displacement.
    func collapseOnResignKey(from display: CGDirectDisplayID?) {
        guard open, !holdsWorkspace else { return }
        if let display, let active = activeDisplay, display != active { return }
        guard !isLeaveHeldByGate else { return }
        if PermissionPromptGate.open {
            cancelLeaveWatch()
            leaveHeldByPrompt = true
            return
        }
        guard pointerInsideIsland(on: display ?? activeDisplay, slop: 2) == false else { return }
        cancelLeaveWatch()
        beginClose()
    }

    /// Auto-retract once the pointer leaves — for EVERY page (the rule the user
    /// settled on: leave = fold, always). Closing is cheap now: the page is
    /// parked by `fullClose` and a hover within `parkedSessionTTL` restores it
    /// exactly, so the panel no longer needs to cling open to protect content.
    ///
    /// The single exception: **actively typing**. While the keyboard is engaged
    /// the pointer isn't an attention signal — folding mid-keystroke would yank
    /// focus, a real interruption no restore compensates. So a leave during
    /// typing defers the fold until `typingGrace` after the last keystroke
    /// (the deferred fold re-checks, so continued typing keeps deferring; a
    /// hover re-entry or keyboard summon cancels it via `leaveRecheckTask`).
    func collapseOnLeave(from display: CGDirectDisplayID? = nil, sequenced: Bool = true) {
        // The pointer left: a sweep being watched for a possible arrival has its
        // answer. Cleared before the `open` guard — the watch only ever exists
        // while the panel is CLOSED, so leaving it to the guard would strand it.
        cancelEntryWatch()
        // Nothing to fold on a resting notch — and a stale deferred fold must
        // never fire `fullClose` on an already-closed panel (that would wipe a
        // freshly parked session).
        guard open else { return }
        // The Notchi window is not left by the pointer: it closes with its window.
        if holdsWorkspace {
            cancelLeaveWatch()
            return
        }
        // Unfolded for a reply: its bubbles leave on a timer and the card
        // folds after the last (`runReplyVanish`), not on a leave.
        if replyOnly {
            cancelLeaveWatch()
            return
        }
        // The user pinned this answer: leaving is no longer a fold signal. Drop any
        // watch that was already armed (a leave-during-typing may have scheduled
        // one before the pin) so it can't fire behind the pin's back.
        //
        // The open `/` menu joins the pickers here for the same reason: its card
        // hangs BELOW the island in its own window, so reaching down to the lower
        // rows reads as "left the island" and would fold the panel out from under
        // the menu being read. Ordinary leave-folding resumes the moment the menu
        // is gone (a picked row, a keystroke past the command word, Esc).
        // An open ⓘ popover holds the panel for the same reason the `/` card
        // does: it hangs off the island in its own window (see
        // `InfoPopoverGate`).
        if isAnswerPinned || isFloatingCardOpen || InfoPopoverGate.open || detachDrag != nil {
            cancelLeaveWatch()
            return
        }
        // Something typed, pasted or dropped into the input and not yet sent:
        // a leave does not fold it. Esc and the close shortcuts still do.
        if hasUnsentInput {
            cancelLeaveWatch()
            return
        }
        // Jev is judging whether to pin the answer that just finished: its
        // judgement runs this again (`judgeCardPin`).
        if cardPinPendingID != nil {
            cancelLeaveWatch()
            return
        }
        // Telegram / Signal setup and connector OAuth send the user to another
        // app or browser and back; the panel stays open until they finish or cancel.
        if TelegramBridge.shared.holdsPanel || SignalBridge.shared.holdsPanel || MCPConnectorAuth.shared.holdsPanel {
            cancelLeaveWatch()
            return
        }
        // A system permission prompt Notchi raised holds it too: answering it
        // means moving the pointer to a window off the island (see
        // `PermissionPromptGate`). The leave is remembered, so the prompt's
        // answer re-runs this check (`resumeLeaveAfterPrompt`).
        if PermissionPromptGate.open {
            cancelLeaveWatch()
            leaveHeldByPrompt = true
            return
        }
        // An update the user just started holds the panel too. It runs for as
        // long as the download takes and ends by quitting and relaunching the
        // app — folding the panel mid-way would take the only progress on screen
        // with it and make the relaunch arrive out of nowhere. Esc still closes
        // deliberately; only the leave-fold stands down.
        if UpdaterService.shared.phase == .updating {
            cancelLeaveWatch()
            return
        }
        // The pointer leaving a *resting* notch on a screen that isn't hosting
        // the open panel has nothing to fold — and must never close the island
        // that's actually in use on another display.
        if let display, let active = activeDisplay, display != active { return }
        // Verify the exit against the pointer's real position: the open/close
        // springs update the tracking area per frame, and AppKit synthesizes
        // exit events for a stationary pointer when the boundary moves under
        // it. Folding on those made the island flap (see `pointerInsideIsland`).
        // Tight slop: a real leave should fold even from just past the edge.
        let mouse = NSEvent.mouseLocation
        let inside = pointerInsideIsland(on: display ?? activeDisplay, slop: 2)
        if inside == true {
            armLeaveWatch(LeaveWatch(display: display, sequenced: sequenced,
                                     armedMouse: mouse, movedOut: false), after: 0.35)
            return
        }
        // The pointer really is outside. But WHY: did it cross the boundary, or
        // did the boundary shrink away from a parked pointer (⌘N folding a tall
        // thread to the short idle prompt, a list collapsing)? A genuine leave
        // has the cursor in motion; a UI shrink arrives with a cursor that
        // hasn't moved at all — that one is NOT the user leaving, so hold the
        // panel and fold only once the pointer really moves off (the watch).
        // Unknown geometry (nil) falls back to trusting the event, as before.
        let movedOut = inside == nil
            || MouseVelocityTracker.shared.cursorMoved(within: 0.25)
        if !movedOut {
            armLeaveWatch(LeaveWatch(display: display, sequenced: sequenced,
                                     armedMouse: mouse, movedOut: false), after: 0.35)
            return
        }
        let sinceEdit = Date().timeIntervalSince(lastEditAt)
        if sinceEdit < Self.typingGrace {
            armLeaveWatch(LeaveWatch(display: display, sequenced: sequenced,
                                     armedMouse: mouse, movedOut: true),
                          after: Self.typingGrace - sinceEdit)
            return
        }
        // The menu bar chat waits a moment first: its bubbles end short of the
        // column's edges, and a pointer on its way to a message to select or
        // copy crosses outside them. Back inside by then, the chat stays
        // (`recheckLeaveWatch`).
        if let shown = display ?? activeDisplay, isCornerDisplay(shown) {
            armLeaveWatch(LeaveWatch(display: display, sequenced: sequenced,
                                     armedMouse: mouse, movedOut: true),
                          after: Self.cardLeaveGrace)
            return
        }
        // Route through the two-beat dissolve so the content fades before the
        // shell retracts, matching Esc.
        beginClose(sequenced: sequenced)
    }

    /// The input holds text, images or files that have not been sent.
    var hasUnsentInput: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !askComposeImages.isEmpty || !agentComposeImages.isEmpty
            || !droppedFiles.isEmpty
    }

    /// How long the menu bar chat stays up after the pointer leaves it.
    static let cardLeaveGrace: TimeInterval = 0.6

    /// One poll tick of the armed leave watch. Ends in exactly one of: fold
    /// (pointer verifiably off the island, displaced or genuinely crossed out,
    /// keyboard quiet), re-arm (still undecided), or dissolve (panel no longer
    /// open / answer pinned / watch cancelled elsewhere).
    private func recheckLeaveWatch() {
        guard let watch = leaveWatch else { return }
        guard open else { leaveWatch = nil; return }
        if isAnswerPinned || isFloatingCardOpen || InfoPopoverGate.open || hasUnsentInput
            || TelegramBridge.shared.holdsPanel || SignalBridge.shared.holdsPanel
            || MCPConnectorAuth.shared.holdsPanel {
            cancelLeaveWatch(); return
        }
        if PermissionPromptGate.open {
            cancelLeaveWatch()
            leaveHeldByPrompt = true
            return
        }
        // Parked back over (or still over) the island: nothing to fold, but keep
        // watching — AppKit's tracking state may be desynced, so the exit that
        // would restart this conversation might never arrive.
        if pointerInsideIsland(on: watch.display ?? activeDisplay, slop: 2) == true {
            armLeaveWatch(watch, after: 0.35)
            return
        }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - watch.armedMouse.x
        let dy = mouse.y - watch.armedMouse.y
        let displaced = (dx * dx + dy * dy).squareRoot() > 6
        // A boundary-shrink leave holds until the pointer actually goes
        // somewhere. Displacement is measured against the ORIGINAL armed
        // position, so slow drift accumulates instead of resetting each tick.
        if !watch.movedOut, !displaced {
            armLeaveWatch(watch, after: 0.35)
            return
        }
        let sinceEdit = Date().timeIntervalSince(lastEditAt)
        if sinceEdit < Self.typingGrace {
            var held = watch
            held.movedOut = true
            armLeaveWatch(held, after: Self.typingGrace - sinceEdit)
            return
        }
        leaveWatch = nil
        beginClose(sequenced: watch.sequenced)
    }

    /// How long the content pulls in before the shell retracts. Short: the content
    /// reacts the moment the close starts, and the shell's retract spring, which
    /// carries the content into the notch, picks up right after.
    static let closeAnticipation: TimeInterval = 0.08

    /// The two-beat close. The first beat pulls the content in slightly while the
    /// shell holds its expanded size (`closing = true`, `open` still true); the
    /// second drops `open` so the shell retracts and the content shrinks into the
    /// notch with it.
    ///
    /// `sequenced` is the caller's reduce-motion gate (the views own that
    /// environment value): when motion is reduced — or when there's nothing to fade
    /// because the panel is already resting — it collapses straight away. Re-entrancy
    /// is safe: a second close request while already `closing` is a no-op, and any
    /// open (`openPanel`/`openSettings`/…) clears `closing` so an interrupted close
    /// that reopens starts clean.
    func beginClose(sequenced: Bool = true) {
        // Closing beats (Esc, a finished save, a leave watch) do not take the
        // conversation out of the Notchi window; closing the window does
        // (`WorkspaceWindowController.windowWillClose` → `fullClose`).
        if holdsWorkspace { return }
        // The card flies out whole, so it takes no pull-in beat first.
        let onCard = activeDisplay.map(isCornerDisplay) ?? false
        guard open, sequenced, !onCard else { fullClose(); return }
        guard !closing else { return }
        closing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchModel.closeAnticipation) { [weak self] in
            // The close may have been overtaken — a hover re-opened the island, or a
            // full close already fired — in which case `closing` was cleared and this
            // stale beat must not yank the panel shut.
            guard let self, self.closing else { return }
            self.fullClose()
        }
    }

    private static let menuBarCardTipSeenKey = "menuBarCardTipSeen"

    /// The first card opened from the menu bar icon says where the menu went: one
    /// local message on the main thread, in history like any other. A panel
    /// already showing a page stays on it.
    func offerMenuBarCardTip() {
        guard !UserDefaults.standard.bool(forKey: Self.menuBarCardTipSeenKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.menuBarCardTipSeenKey)
        let tip = Turn.local(role: "assistant", parts: [.key("menuBar.cardTip")])

        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
                    && !inFlightRounds.contains(where: { $0.threadID == row.id })
            })
            : nil
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [tip]
            item.a = tip.text
            item.t = Date()
        } else {
            item = HistoryItem(q: tip.text, a: tip.text, t: Date(), turns: [tip])
            item.title = tip.text
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()

        guard mode == .idle, turns.isEmpty else { return }
        turns = item.conversation
        threadHistoryID = item.id
        mode = .result
    }

    /// Moves the open card's window with the pointer; `true` ends the drag.
    /// Set by `AppDelegate`, which keeps the position for the next open.
    var onCardDrag: ((Bool) -> Void)?
    /// Puts the card back in the top-right corner. Set by `AppDelegate`.
    var onCardPositionReset: (() -> Void)?
    /// Whether the card sits somewhere the user moved it.
    var cardMoved: () -> Bool = { false }
    /// Whether the card hangs under the menu bar icon, where it cannot be moved.
    var cardAnchored: () -> Bool = { false }
    /// The card under the menu bar icon is folding back up into it. Its window
    /// does not move: `MenuBarChat` plays the fold, and the close runs when the
    /// flight's time is up.
    @Published var cardRetracting = false

    /// The card's position menu is up (see `isFloatingCardOpen`).
    @Published var isCardPositionMenuOpen = false {
        didSet { if oldValue && !isCardPositionMenuOpen { resumeLeaveIfOutside() } }
    }

    func dragCard(ended: Bool) { onCardDrag?(ended) }

    /// A click on the card's move handle: a menu with the default position.
    func showCardPositionMenu() {
        // At its default spot there is nothing to restore.
        guard cardMoved() else { return }
        // The same glass card as every right-click menu.
        isCardPositionMenuOpen = true
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        LiquidGlassContextMenuPanel.show(
            entries: [.item(title: L("card.restorePosition"), action: { [weak self] in
                self?.onCardPositionReset?()
            })],
            isDark: isDark,
            onClosed: { [weak self] in self?.isCardPositionMenuOpen = false })
    }

    /// Whether `display` draws the top-right card. Set by `AppDelegate`.
    var isCornerDisplay: (CGDirectDisplayID) -> Bool = { _ in false }
    /// Opens Settings in its own window (AppDelegate wires it to
    /// `SettingsWindowController`). Used instead of the in-panel page on the card.
    var presentSettingsWindow: (() -> Void)?
    /// The open card is flying off the screen's right edge. Its page stays as it
    /// is for the flight; the close runs when the flight ends.
    /// Deliberately not `@Published`: no view reads it, and publishing it would
    /// re-render every panel on the flight's first frame. `AppDelegate` moves the
    /// window through `onCardFlight`.
    private(set) var cardFlyingOut = false {
        didSet {
            if cardFlyingOut != oldValue { onCardFlight?(cardFlyingOut) }
        }
    }
    var onCardFlight: ((Bool) -> Void)?
    private var cardFlight: DispatchWorkItem?
    static let cardFlightDuration: TimeInterval = 0.28

    /// Start the card's flight, or swallow a repeat close during one. False when
    /// the close should run now: no card is open, Reduce Motion is on, or the
    /// flight has just ended.
    private func flyCardOut() -> Bool {
        guard open, let active = activeDisplay, isCornerDisplay(active),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        if cardFlyingOut { return cardFlight != nil }
        cancelLeaveWatch()
        closing = false
        cardFlyingOut = true
        let flight = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cardFlight = nil
            self.fullClose()
            self.cardFlyingOut = false
        }
        cardFlight = flight
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cardFlightDuration, execute: flight)
        return true
    }

    /// Hard close from Esc / click-outside — always collapses regardless of mode,
    /// including mid-request: an answer still in flight is detached, not cancelled.
    /// The task keeps streaming on its own snapshot (see `submit`) and files the
    /// finished round into Recent, so closing never loses a conversation.
    func fullClose() {
        if flyCardOut() { return }
        cardCloseCleanup?()
        cardCloseCleanup = nil
        // A pending leave watch is moot once the panel actually closes.
        cancelLeaveWatch()
        // A pull caught mid-way closes as the idle page it started from.
        resetThreadPull()
        // Park the page the user was on, so a reopen within the TTL lands right
        // back here (closing gestures navigate, they never destroy). A bare idle
        // prompt has nothing worth parking — its unsent draft rides the separate,
        // un-expiring `savedIdleDraft` below. Unconditional overwrite is safe:
        // every close is preceded by an open, and every open consumed or cleared
        // the previous snapshot.
        parkedSession = (mode != .idle || showSettings || showWhatsNew || showHistory)
            ? ParkedSession(mode: mode, turns: turns, text: text,
                            threadHistoryID: threadHistoryID,
                            showSettings: showSettings, showWhatsNew: showWhatsNew,
                            showHistory: showHistory, closedAt: Date(),
                            measuredAnswerHeight: lastMeasuredAnswerHeight,
                            fromPromptShortcut: fromPromptShortcut)
            : nil
        // The measurement now lives in the park (if any). Zero the live mirror so
        // every non-restore open (fresh idle, settings, a different thread) seeds
        // the next NotchBody mount with "unmeasured", exactly as before.
        lastMeasuredAnswerHeight = 0
        // Detach, don't cancel: dropping the reference leaves the Task running
        // (deinit doesn't cancel it) and frees the slot so a stop on the next
        // screen can't reach the detached round.
        tasks = []
        open = false
        // The two-beat close has landed (or this was a direct hard close): the shell
        // is retracting now, so drop the close flag. Clearing it here also disarms
        // any in-flight `beginClose` timer — its `guard self.closing` then no-ops.
        closing = false
        activeDisplay = nil
        // Park an unsent idle draft so the next open can restore it — but only a
        // genuine idle draft: never a follow-up typed on top of an answer
        // (`.result`), and never an empty line. A submit already cleared `text`
        // before any close, so a sent line stashes nothing. `newChat` clears
        // without routing through here, so "start fresh" still lands blank.
        savedIdleDraft = (mode == .idle && hasText) ? text : ""
        mode = .idle
        isAnswerPinned = false
        fromPromptShortcut = false
        isModelPickerOpen = false
        isFolderPickerOpen = false
        showModelPicker = false
        showAgentPicker = false
        showAskModelPicker = false
        showAgentFolderPicker = false
        showLoopIntervalPicker = false
        isResultMetadataMenuOpen = false
        isAttachMenuOpen = false
        isCardMoreMenuOpen = false
        isResultMoreMenuOpen = false
        showRoutines = false
        text = ""; turns = []
        replyTarget = nil
        editTarget = nil
        closeThreadSearch()
        showHistory = false
        showSettings = false
        showWhatsNew = false
        confirmingClear = false
        highlightedHistoryIndex = nil
        // Drop any lingering note-save feedback so a fresh open starts clean.
        noteCueTask?.cancel()
        lastSavedNote = nil
        noteError = nil
        noteSaving = false
        // Retire any in-flight capture write's claim (XII-117): bumping the token
        // means a late callback from a write still in its AppleScript retry window
        // won't touch the state we just reset (it still saves its own Recent row).
        captureToken += 1
        // Snapshot the resting clipboard count: the next open baselines against this
        // (the count from *before* the user's next copy-then-open), so a copy made
        // while the notch is closed still reads as fresh context on the next Ask.
        pasteboardChangeCountAtRest = NSPasteboard.general.changeCount
        // The sense watcher resumes from here too: anything written or copied
        // during the session (handoff copy, code-block copy, in-panel ⌘C) is
        // already accounted for and can never hint on the way out.
        senseLastChangeCount = pasteboardChangeCountAtRest
        // A question that waited while the panel showed something else opens
        // its conversation now that the panel is free.
        if !pendingUserQuestions.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.cardFlightDuration) { [weak self] in
                guard let self, !self.open else { return }
                self.refreshOffscreenQuestionCard()
            }
        }
    }

    /// "Back" / start a new conversation: drop the current Q&A from the screen and
    /// return to the idle input — but stay OPEN, so the user lands straight on a
    /// fresh prompt instead of the panel collapsing. Triggered by the back button
    /// in a result view and by the ← arrow key. Like `fullClose`, an answer still
    /// in flight is detached rather than cancelled — it finishes in the background
    /// and lands in Recent, so backing out while waiting never loses the round.
    func newChat() {
        tasks = []
        resetThreadPull()
        // ← / ⌘N is the one gesture that DESTROYS a session (closing only parks).
        // Drop any parked page too, so "start fresh" can't be haunted by a
        // snapshot from before the reset.
        parkedSession = nil
        // The park is gone; so must the parked height measurement. Left in place,
        // a long thread's >300pt value would seed the next NotchBody mount into
        // the clipped full-height layout for a brand-new short chat. NotchBody
        // zeroes its live @State when `turns` empties below — this covers the
        // mirror when the body isn't mounted to see that change.
        lastMeasuredAnswerHeight = 0
        mode = .idle
        // The pin is a property of the open panel, not of the thread on it:
        // backing out of a result or a detail page keeps the panel pinned, so
        // the panel doesn't collapse the moment the pointer leaves the idle
        // prompt. `fullClose` still clears it — a closed panel is never pinned.
        fromPromptShortcut = false
        droppedFiles = []
        agentDetailTaskID = nil
        text = ""; turns = []
        replyTarget = nil
        editTarget = nil
        closeThreadSearch()
        showHistory = false
        showSettings = false
        highlightedHistoryIndex = nil
        // Clear the note/reminder-save state, exactly like `fullClose` does (XII-86).
        // Backing out with Back while a Note/Reminder write is still in flight (e.g.
        // an AppleScript retry) used to leave `noteSaving` stuck true here. Resetting
        // it (plus the cue task and feedback fields) keeps the next session clean.
        noteCueTask?.cancel()
        lastSavedNote = nil
        noteError = nil
        noteSaving = false
        // Retire any in-flight capture write's claim (XII-117) — see fullClose.
        captureToken += 1
        // Re-baseline the clipboard against NOW. The handoff-copy button writes the
        // transcript to the pasteboard (bumping changeCount past the open baseline);
        // without this reset, the next first-turn Ask would mistake our own handoff
        // text for "something the user copied to ask about" and inject it.
        pasteboardChangeCountAtOpen = NSPasteboard.general.changeCount
    }

    // MARK: - Submit

    /// A user-defined global prompt shortcut: open on the requested display,
    /// discard any page the panel happened to be showing, and submit the bound
    /// instruction against the already-captured outside selection immediately.
    /// `openPanel` comes first so its reattach-on-open behavior can settle; the
    /// following `newChat` then guarantees this action starts its own conversation.
    func runPromptShortcut(prompt: String, selectedText: String,
                           pin: ModelPin? = nil,
                           on display: CGDirectDisplayID?) {
        let instruction = RemoteModelManifest.PromptTemplate
            .resolvingYourLanguage(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty,
              !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        mode = .idle
        openPanel(on: display)
        newChat()
        text = """
        \(instruction)

        <selected_text>
        \(selectedText)
        </selected_text>
        """
        // Mark the thread as shortcut-driven BEFORE submitting: the result view
        // reads this to collapse its follow-up input into a floating button.
        fromPromptShortcut = true
        armModelPin(pin)
        submit(hideUserBubble: true)
    }

    /// Arm the next `submit()` with a shortcut's pinned backend. Once saved, that
    /// provider/model pair is authoritative: losing its key or CLI session should
    /// surface that backend's error, never silently reroute the shortcut through
    /// the app's current default.
    private func armModelPin(_ pin: ModelPin?) {
        guard let pin else {
            regenOverrideModel = nil
            regenOverrideProvider = nil
            return
        }
        regenOverrideModel = pin.model
        regenOverrideProvider = pin.provider
        overrideIsSavedPin = true
    }

    /// A prompt shortcut whose presentation is a compact pointer-side window.
    /// The round starts headlessly, preserving whatever the notch is currently
    /// showing, then its live mirror is handed directly to the window.
    func runPromptShortcutInWindow(shortcutID: UUID, prompt: String, selectedText: String,
                                   pin: ModelPin? = nil,
                                   title: String, near pointer: NSPoint,
                                   sourceApplication: NSRunningApplication?) {
        guard let threadID = startPromptShortcutRound(
            prompt: prompt, selectedText: selectedText, pin: pin)
        else { return }
        DetachedSessionWindowController.presentCompactShortcut(
            shortcutID: shortcutID, threadID: threadID,
            title: title, model: self, near: pointer,
            sourceApplication: sourceApplication)
    }

    /// Start the headless round shared by saved prompt shortcuts and the compact
    /// one-off composer. Keeping construction here guarantees both paths wrap the
    /// captured selection identically and both remain invisible to panel state.
    @discardableResult
    func startPromptShortcutRound(threadID: UUID = UUID(),
                                  prompt: String, selectedText: String,
                                  pin: ModelPin? = nil,
                                  origin: HistoryItem.Origin? = nil) -> UUID? {
        let instruction = RemoteModelManifest.PromptTemplate
            .resolvingYourLanguage(prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        let context = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else { return nil }

        // The one-off composer can DROP its captured selection (the × on the
        // "Using copied text" badge) — the line then stands on its own and asks
        // exactly what was typed.
        let question = context.isEmpty ? instruction : """
        \(instruction)

        <selected_text>
        \(selectedText)
        </selected_text>
        """
        return runDetachedRound(
            threadID: threadID, seed: [], question: question,
            hideUserBubble: true, trackCompactTask: true, pin: pin,
            origin: origin)
    }

    /// Fallback for a global Text action when no text selection could be read:
    /// launch interactive area screenshot (`screencapture -i -x -o`), open the
    /// compact pointer window immediately once the user finishes dragging so
    /// there is zero dead time while cloud/Vision OCR runs, then stream the
    /// shortcut answer into that exact window.
    func runPromptShortcutWithScreenOCR(shortcutID: UUID, prompt: String,
                                        pin: ModelPin? = nil, title: String) {
        let hideWindows = open || !Self.windowsToHideForScreenshot().isEmpty
        runScreenshotCapture(
            arguments: ["-i", "-x", "-o"],
            hideVisibleWindows: hideWindows,
            takesImages: true
        ) { [weak self] image, _, capturePoint in
            guard let self, let image,
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { return }

            let threadID = UUID()
            let hiddenUser = Turn(role: "user", text: "", hidesUserBubble: true)
            var placeholder = Turn(role: "assistant", text: "", streaming: true)
            placeholder.thinkingWord = "Reading text"
            placeholder.thinkingOrbState = .composing
            placeholder.thinkingStartedAt = Date()
            self.detachedThreadStores[threadID] = DetachedThreadStore(
                threadID: threadID,
                turns: [hiddenUser, placeholder],
                followUpSupportsImages: self.activeModelSupportsVision
            )
            DetachedSessionWindowController.presentCompactShortcut(
                shortcutID: shortcutID,
                threadID: threadID,
                title: title,
                model: self,
                near: capturePoint,
                sourceApplication: nil
            )

            let ocrTask = Task { @MainActor [weak self] in
                let recognized = await Task.detached(priority: .userInitiated) {
                    await Self.recognizedText(in: cgImage)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.compactRoundTasks.removeValue(forKey: threadID)
                guard self.detachedThreadStores[threadID] != nil else { return }

                let text = recognized?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else {
                    self.detachedThreadStores[threadID]?.turns = [
                        Turn(role: "assistant", text: "No readable text found.", streaming: false)
                    ]
                    return
                }
                self.startPromptShortcutRound(
                    threadID: threadID,
                    prompt: prompt,
                    selectedText: text,
                    pin: pin
                )
            }
            self.compactRoundTasks[threadID] = ocrTask
        }
    }

    /// Supersede a compact shortcut's previous headless round. This is a replace,
    /// not a visible stop: discard its unfinished Recent placeholder while the
    /// existing window immediately adopts the newer translation.
    func cancelCompactRound(threadID: UUID) {
        compactRoundTasks.removeValue(forKey: threadID)?.cancel()
        settlePending(threadID)
    }

    /// Leaving or replacing a Force Touch result is a presentation detach, like
    /// folding the main panel: relinquish the handle that can supersede the round
    /// without cancelling the unstructured task itself. Its in-flight snapshot
    /// keeps streaming and persists the finished thread into Recent.
    func detachCompactRound(threadID: UUID) {
        compactRoundTasks.removeValue(forKey: threadID)
    }

    /// The single Enter entry point the input field calls. There's only one surface
    /// — the chat input — so this never changes what the panel looks like; it just
    /// routes the line by **intent**:
    ///   · note naming a future time → file it in Apple Reminders (alarm at that time)
    ///   · note                      → write it to Apple Notes (feedback shows inline)
    ///   · ask, or ambiguous         → send it to the AI
    /// Ambiguity falls to ask (`effectiveSubmitPanel` resolves `nil` → `.chat`), so an
    /// unsure line on a fresh prompt asks the AI — the agreed "ambiguous → ask" rule.
    /// This matches `submitLabel` exactly, so the inline "Ask"/"Note"/"Remind" hint
    /// always names where the line actually went.
    func submitCurrent() {
        // Locked: the prompt takes no input (`NotchiLicense.locked`).
        if LicenseLock.isLocked { return }
        // Enter on an empty follow-up field sends the predicted next question
        // its placeholder shows.
        if mode == .result, !hasText,
           let suggestion = followUpSuggestion {
            text = suggestion
        }
        // A thread on screen routes by the THREAD, not the armed bucket:
        // `submit()` continues the conversation (its agent session when
        // resumable, else the chat model), so a persisted Agent bucket can
        // never hijack an ask thread's follow-up into a fresh agent task.
        if let target = editTarget, !turns.isEmpty {
            submitEdit(target)
            return
        }
        if issueMode { submitIssue(); return }
        if !turns.isEmpty { submit(); return }
        // An active agent compose sends the line to the agent CLI, not the
        // chat model — regardless of what the classifier reads.
        if agentComposeActive { submitAgent(); return }
        // A `/`-pinned prompt shortcut acts as the line's mode: wrap the input
        // in that shortcut's instruction and ask — the same intent the chord
        // path fires with captured selection, just against what was typed.
        if let shortcut = promptShortcutMode {
            let instruction = shortcut.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !instruction.isEmpty else { return }
            text = """
            \(instruction)

            <selected_text>
            \(text)
            </selected_text>
            """
            promptShortcutMode = nil
            // Same shortcut, same pin: a `/`-driven run is the chord's twin, so it
            // runs on the backend that shortcut names.
            armModelPin(shortcut.pin)
            // …and like the chord, it keeps a thread of its own.
            nextSubmitMainThread = false
            submit()
            return
        }
        // `/loop` on the Ask side: the line becomes a thread that re-asks itself.
        if let minutes = loopIntervalMinutes, effectiveSubmitPanel == .chat {
            startChatLoop(minutes: minutes)
            return
        }
        // Dropped files ride along with an ask, and a dropped file with no
        // line is a request to read it.
        if !droppedFiles.isEmpty, effectiveSubmitPanel == .chat {
            let files = droppedFiles
            droppedFiles = []
                var instruction = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if instruction.isEmpty { instruction = L("file.drop.defaultQuestion") }
            text = Self.fileEnvelope(line: instruction, files: files)
            submit()
            return
        }
        switch effectiveSubmitPanel {
        case .chat:     submit()
        case .note:
            askComposeImages = []
            droppedFiles = []
            submitNote()
        case .reminder:
            askComposeImages = []
            droppedFiles = []
            submitReminder()
        }
    }

    // MARK: - Agent to Codex (XII: agent-to-Codex)

    /// Enter the agent compose: unfurl the chip row and point the hint at the
    /// agent CLI. With a `folder` (the drop path) that folder is the compose's;
    /// without one (the pill path) the remembered last project seeds it — possibly
    /// nothing, in which case the folder chip says "choose" and Enter opens the
    /// picker. Animated here because both entries (a pill tap, a drop) land
    /// outside any withAnimation context.
    func enterAgentCompose(folder: URL? = nil) {
        guard !AgentEngine.available.isEmpty else { return }
        // A task for the agent is written against a project on disk; dropped
        // files are not sent with it.
        droppedFiles = []
        withAnimation(.smooth(duration: 0.3)) {
            if let folder {
                lastAgentFolder = folder
                AgentFolderMRU.record(folder)
                agentComposeFolder = folder
            } else if agentComposeFolder == nil {
                agentComposeFolder = lastAgentFolder
            }
            agentComposeActive = true
            manualPanelOverride = nil
            carryComposeImages(toAgent: true)
        }
        // The remembered engine may have been uninstalled / signed out since it
        // was last used — fall back to whichever is live, and drop the model
        // pick with it (it named the dead engine's model). Gated on KNOWN dead,
        // never on a probe that simply hasn't landed (see `isKnownUnavailable`).
        if agentArmedEngine.isKnownUnavailable,
           let fallback = AgentEngine.available.first {
            agentArmedEngine = fallback
            agentModelID = nil
        }
    }

    /// The persisted-bucket twin of `enterAgentCompose`: a bucket restored from the
    /// last launch is armed without ever having been *entered* this run, so nothing
    /// seeded it. Run on open — seed the remembered project, and repoint a stale
    /// engine (uninstalled / signed out since it was last used), dropping its model
    /// pick with it. No agent CLI survives at all → fall back to Ask rather than
    /// unfurl a compose row that can't run.
    ///
    /// **Only a KNOWN-dead engine is repointed.** This runs on the first open, which
    /// after a relaunch can land inside the launch probe's window — and there every
    /// engine reads unavailable. Repointing on that made a relaunch quietly reset the
    /// armed model: Command Code + Deepseek came back as Codex on the CLI default,
    /// and because both writes persist through `didSet`, the pick wasn't just drawn
    /// wrong, it was gone. A pick that can't be judged yet is left exactly as it is;
    /// `.cliAvailabilityResolved` runs this again once the probe has an answer.
    private func rearmPersistedAgentBucket() {
        guard agentComposeActive else { return }
        // Same "not yet" caution one level up: `agentAvailable` is false during the
        // probe window too, and closing the bucket there would drop the user out of
        // a mode they're still in.
        guard AgentEngine.offered.allSatisfy(\.isAvailabilityResolved) else { return }
        guard agentAvailable else {
            agentComposeActive = false
            return
        }
        if agentComposeFolder == nil { agentComposeFolder = lastAgentFolder }
        if agentArmedEngine.isKnownUnavailable, let fallback = AgentEngine.available.first {
            agentArmedEngine = fallback
            agentModelID = nil
        }
    }

    /// Exit the compose (Shift-Tab, Tab, or the pill's Ask half — NOT a submit; the
    /// bucket outlives the task it sent). Keeps the folder memory — re-entering
    /// lands on the same project. Pasted images move onto the Ask compose when
    /// the chat model can take them, so Chat ↔ Agent doesn't drop a screenshot.
    func exitAgentCompose() {
        withAnimation(.smooth(duration: 0.3)) {
            agentComposeActive = false
            carryComposeImages(toAgent: false)
        }
    }

    /// Move the idle prompt's pasted images with the Chat ↔ Agent bucket switch
    /// when the destination also accepts them. The other side's set is left
    /// alone if it can't — switching back still has the paste.
    private func carryComposeImages(toAgent: Bool) {
        if toAgent {
            guard agentArmedEngine.supportsImageInput else { return }
            moveComposeImages(from: &askComposeImages, to: &agentComposeImages)
        } else {
            guard activeModelSupportsVision else { return }
            moveComposeImages(from: &agentComposeImages, to: &askComposeImages)
        }
    }

    private func moveComposeImages(from: inout [NSImage], to: inout [NSImage]) {
        guard !from.isEmpty else { return }
        let room = Self.composeImageLimit - to.count
        guard room > 0 else { return }
        to.append(contentsOf: from.prefix(room))
        from = Array(from.dropFirst(room))
    }

    /// ⌘V in the prompt attaches a clipboard image to the active compose. Ask and
    /// Agent keep separate attachment sets, but share the same explicit-paste,
    /// append, cap, and delete interaction. Text-only clipboards fall through to
    /// the editor's ordinary paste behavior.
    func handleComposePasteImage() -> Bool {
        if !agentComposeActive, agentThreadContinuation == nil {
            let pdfs = Self.pasteboardPDFs()
            if !pdfs.isEmpty {
                readAndAttach(pdfs, fromPaste: true)
                return true
            }
        }
        guard let image = Self.pasteboardImage() else { return false }
        if agentComposeActive {
            guard agentComposeImages.count < Self.composeImageLimit else { return true }
        } else {
            if let engine = agentThreadContinuation {
                guard engine.supportsImageInput else { return false }
            } else {
                guard activeModelSupportsVision else { return false }
            }
            guard askComposeImages.count < Self.composeImageLimit else { return true }
        }
        // A pasted image is real input, exactly like typed text — so fold the
        // Recent list the same way the `text` setter does. Without this the
        // list lingers open over the compose until the user also types
        // something (the bug: "粘贴图片时没有自动收起历史记录，必须要打字").
        collapseHistory()
        noteUserTyping()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            if agentComposeActive {
                agentComposeImages.append(image)
            } else {
                // An image attachment is an explicit Ask intent; don't let a short
                // caption such as "save this" silently route the pixels to Notes.
                manualPanelOverride = .chat
                askComposeImages.append(image)
            }
        }
        return true
    }

    /// The stand-in instruction an image-only send carries: the CLIs read the
    /// prompt from stdin/args, so "no text" still has to say *something* — and
    /// what it should say is "the images are the task".
    static func agentImageOnlyPrompt(count: Int) -> String {
        count > 1
            ? "See the attached images — they describe the task."
            : "See the attached image — it describes the task."
    }

    /// True when `text` is the stand-in line an image-only send carries. It goes
    /// to the model but is never shown as the user's bubble.
    static func isImageOnlyPrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t == agentImageOnlyPrompt(count: 1) || t == agentImageOnlyPrompt(count: 2)
    }

    /// The image on the clipboard, or `nil` if it doesn't carry one. Keyed on the
    /// pasteboard actually declaring an IMAGE payload — not on "it has no text".
    /// The distinction is the whole feature: most apps that copy an image put a
    /// string alongside the pixels (a source URL, an alt text, a file path), so a
    /// "text ⇒ not an image" rule only ever recognizes a bare ⌃⇧⌘4 screenshot and
    /// pastes that URL as text everywhere else. Two shapes count:
    ///   · pixels on the board (screenshot, in-app image copy) — text riding along
    ///     is metadata about the image, so the image still wins;
    ///   · an image FILE copied in Finder, which puts a file URL and no pixels.
    /// Anything else (plain text, RTF/HTML from a doc, a non-image file) returns
    /// `nil` and pastes as text.
    static func pasteboardImage() -> NSImage? {
        let pb = NSPasteboard.general
        if pb.availableType(from: [.png, .tiff]) != nil,
           let image = NSImage(pasteboard: pb), image.isValid {
            return image
        }
        if let url = (pb.readObjects(forClasses: [NSURL.self]) as? [URL])?.first,
           let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
           let image = NSImage(contentsOf: url), image.isValid {
            return image
        }
        return nil
    }

    /// PDF files copied in Finder.
    static func pasteboardPDFs() -> [URL] {
        let urls = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .pdf) == true }
    }

    /// A thumbnail's × in the attached-images strip — drop that one, keep the
    /// rest and keep composing.
    func removeAgentComposeImage(at index: Int) {
        guard agentComposeImages.indices.contains(index) else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            agentComposeImages.remove(at: index)
        }
    }

    func removeAskComposeImage(at index: Int) {
        guard askComposeImages.indices.contains(index) else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            askComposeImages.remove(at: index)
        }
    }

    /// A project folder dropped on the island — the compose's second doorway.
    /// The folder is exactly the argument the mode is missing, so one drop both
    /// enters the compose and answers "where". Wherever the panel was (a thread,
    /// settings), the drop lands it on the idle prompt — that's where the task
    /// gets written; a thread on screen files into Recent like ⌘N.
    func handleAgentFolderDrop(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }
        // The drop landing — the trackpad answers the release like Finder's snap.
        Haptics.alignment()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            if showSettings { showSettings = false }
            if showWhatsNew { showWhatsNew = false }
            if mode != .idle { newChat() }
        }
        enterAgentCompose(folder: url)
    }

    // MARK: - Files dropped on the island

    /// Files other than a project folder attach to the next ask
    /// (`handleFileDrop`). When off, a drop takes a single folder or PDFs.
    static let fileDropAskEnabled = true
    /// The in-panel screenshot shortcut (`AppShortcutAction.askScreen`).
    static let screenAreaAskEnabled = true

    /// ⌘F search in the conversation on screen (`openThreadSearch`).
    static let threadSearchEnabled = true

    /// The text all dropped files may add to one message, together. Past it a
    /// file is cut, and says so.
    static let droppedFileTextLimit = 60_000
    /// A text file larger than this is not read at all.
    private static let droppedFileByteLimit = 4 * 1024 * 1024

    /// Files dropped on the island. A single folder starts an agent task in it
    /// (`handleAgentFolderDrop`); anything else attaches to the next ask on the
    /// idle prompt as its path. While `fileDropAskEnabled` is off, only PDFs attach.
    func handleFileDrop(_ urls: [URL]) {
        if urls.count == 1, isDirectory(urls[0]) {
            handleAgentFolderDrop(urls[0])
            return
        }
        var files = urls.filter { !isDirectory($0) }
        if !Self.fileDropAskEnabled {
            files = files.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .pdf) == true }
        }
        guard !files.isEmpty else { return }
        readAndAttach(files, fromPaste: false)
    }

    /// Attach `files` to the next ask as paths. A drop starts a fresh ask
    /// (`attachDropped`); a paste joins the line being typed.
    private func readAndAttach(_ files: [URL], fromPaste: Bool) {
        let attached = files.map(Self.fileAttachment)
        if fromPaste {
            attachPasted(files: attached)
        } else {
            attachDropped(images: [], files: attached)
        }
    }

    /// A file as an attachment: its full path, for read_file.
    nonisolated static func fileAttachment(_ file: URL) -> DroppedFile {
        DroppedFile(name: file.lastPathComponent,
                    text: "File: \(file.path)\nRead it with read_file.")
    }

    private func attachPasted(files: [DroppedFile], images: [NSImage] = []) {
        guard !files.isEmpty || !images.isEmpty else { return }
        collapseHistory()
        noteUserTyping()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            manualPanelOverride = .chat
            let room = max(0, Self.composeImageLimit - askComposeImages.count)
            askComposeImages.append(contentsOf: images.prefix(room))
            droppedFiles.append(contentsOf: files)
        }
    }

    // MARK: - The prompt's + menu

    /// Where the + menu's file panel last picked from.
    private static let attachFilesDirectoryKey = "attachLastFilesDirectory"
    /// The last folder attached to an ask from the + menu.
    private static let attachFolderKey = "attachLastFolder"

    /// + → Add files or photos. Opens at the folder of the last files picked,
    /// else Downloads. In Chat the files join the line being typed, read like a
    /// paste; in Agent only images attach, since the run reads its project itself.
    func pickAttachmentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = L("attach.pickFiles.message")
        if agentComposeActive { panel.allowedContentTypes = [.image] }
        panel.directoryURL = Self.savedAgentFolder(forKey: Self.attachFilesDirectoryKey)
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        runAttachPanel(panel) { [weak self] urls in
            guard let self, let first = urls.first else { return }
            Self.saveAgentFolder(first.deletingLastPathComponent(),
                                 forKey: Self.attachFilesDirectoryKey)
            if self.agentComposeActive {
                let images = urls.compactMap { NSImage(contentsOf: $0) }.filter(\.isValid)
                let room = max(0, Self.agentImageLimit - self.agentComposeImages.count)
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    self.agentComposeImages.append(contentsOf: images.prefix(room))
                }
            } else {
                self.readAndAttach(urls, fromPaste: true)
            }
        }
    }

    /// + → Add folder. In Agent this is the run's project (`pickAgentFolder`).
    /// In Chat the folder attaches as its path and a listing; the model reads
    /// files inside it with `read_file` / `find_files` / `grep_files`.
    /// The panel opens at the folder attached last, else the agent's last
    /// project, else the home folder, so Open with nothing selected re-attaches
    /// the same folder.
    func pickAttachmentFolder() {
        if agentComposeActive {
            pickAgentFolder()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = L("attach.pickFolder.message")
        panel.directoryURL = Self.savedAgentFolder(forKey: Self.attachFolderKey)
            ?? lastAgentFolder
            ?? FileManager.default.homeDirectoryForCurrentUser
        runAttachPanel(panel) { [weak self] urls in
            guard let self, let folder = urls.first else { return }
            Self.saveAgentFolder(folder, forKey: Self.attachFolderKey)
            Task.detached(priority: .userInitiated) {
                let file = Self.folderAttachment(folder)
                await MainActor.run { self.attachPasted(files: [file]) }
            }
        }
    }

    /// + in a detached thread window: the same pickers as the prompt's + menu,
    /// with what was picked handed to that window's own line.
    func pickAttachments(folder: Bool,
                         done: @escaping ([NSImage], [DroppedFile]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = !folder
        if folder {
            panel.message = L("attach.pickFolder.message")
            panel.directoryURL = Self.savedAgentFolder(forKey: Self.attachFolderKey)
                ?? lastAgentFolder
                ?? FileManager.default.homeDirectoryForCurrentUser
        } else {
            panel.message = L("attach.pickFiles.message")
            panel.directoryURL = Self.savedAgentFolder(forKey: Self.attachFilesDirectoryKey)
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }
        runAttachPanel(panel) { urls in
            guard let first = urls.first else { return }
            if folder {
                Self.saveAgentFolder(first, forKey: Self.attachFolderKey)
                Task.detached(priority: .userInitiated) {
                    let file = Self.folderAttachment(first)
                    await MainActor.run { done([], [file]) }
                }
            } else {
                Self.saveAgentFolder(first.deletingLastPathComponent(),
                                     forKey: Self.attachFilesDirectoryKey)
                done([], urls.map(Self.fileAttachment))
            }
        }
    }

    private func runAttachPanel(_ panel: NSOpenPanel, then done: @escaping ([URL]) -> Void) {
        isFolderPickerOpen = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor in
                self?.isFolderPickerOpen = false
                if response == .OK { done(panel.urls) }
            }
        }
    }

    /// The most entries a folder attachment lists.
    private static let folderListingLimit = 200

    /// A folder as an attachment: its full path and its top-level entries,
    /// folders marked with a trailing slash. Hidden entries are left out.
    nonisolated static func folderAttachment(_ folder: URL) -> DroppedFile {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        let names = entries.map { url -> String in
            let dir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            return url.lastPathComponent + (dir ? "/" : "")
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var lines = ["Folder: \(folder.path)",
                     "Read files inside it with read_file, find_files and grep_files.",
                     "Top-level entries (\(names.count)):"]
        lines += names.prefix(folderListingLimit)
        if names.count > folderListingLimit {
            lines.append("[… \(names.count - folderListingLimit) more]")
        }
        return DroppedFile(name: folder.lastPathComponent + "/",
                           text: lines.joined(separator: "\n"), isFolder: true)
    }

    private func attachDropped(images: [NSImage], files: [DroppedFile]) {
        guard !images.isEmpty || !files.isEmpty else { return }
        Haptics.alignment()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            if showSettings { showSettings = false }
            if showWhatsNew { showWhatsNew = false }
            if mode != .idle || !turns.isEmpty { newChat() }
            if agentComposeActive { exitAgentCompose() }
        }
        collapseHistory()
        noteUserTyping()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            // A file is something to ask about, never a line to file as a note.
            manualPanelOverride = .chat
            let room = max(0, Self.composeImageLimit - askComposeImages.count)
            askComposeImages.append(contentsOf: images.prefix(room))
            droppedFiles.append(contentsOf: files)
        }
    }

    // MARK: - Screenshot capture

    private var screenAreaCaptureRunning = false

    /// Visible Notchi windows that should step out of the way while
    /// `screencapture -i` runs so Notchi never appears in its own screenshot.
    /// Excludes the system status bar icon window and transient `MenuCardPanel`
    /// popups (which are dismissed upfront and must never be zombie-restored).
    private static func windowsToHideForScreenshot() -> [NSWindow] {
        NSApp.windows.filter { window in
            guard window.isVisible else { return false }
            let typeName = String(describing: type(of: window))
            if typeName.contains("StatusBar") || typeName.contains("MenuCardPanel") { return false }
            return window is NotchPanel || window.canBecomeKey || window is NSPanel
        }
    }

    /// 1-based display index for `screencapture -D`, matching `CGGetActiveDisplayList`.
    private static func screencaptureDisplayIndex(for display: CGDirectDisplayID?) -> Int? {
        guard let display else { return nil }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        guard let idx = displays.prefix(Int(count)).firstIndex(of: display) else { return nil }
        return idx + 1
    }

    /// Runs `/usr/sbin/screencapture` with the given arguments into a temporary
    /// PNG without touching the system pasteboard, temporarily hiding visible
    /// Notchi windows and restoring them cleanly afterward (including on Esc cancel).
    private func runScreenshotCapture(
        arguments: [String],
        hideVisibleWindows: Bool,
        takesImages: Bool,
        restoreKeyWindow: NSWindow? = nil,
        completion: @escaping @MainActor (NSImage?, String?, NSPoint) -> Void
    ) {
        guard !screenAreaCaptureRunning else { return }
        screenAreaCaptureRunning = true
        isScreenCaptureOpen = true
        isAttachMenuOpen = false
        MenuCardWindow.dismissOpen()

        let hiddenWindows = hideVisibleWindows ? Self.windowsToHideForScreenshot() : []
        let previousKey = restoreKeyWindow ?? NSApp.keyWindow
        for window in hiddenWindows {
            window.orderOut(nil)
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchi-area-\(UUID().uuidString).png")
        let delayNs: UInt64 = hiddenWindows.isEmpty ? 0 : 70_000_000

        Task.detached(priority: .userInitiated) {
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = arguments + [url.path]
            // screencapture -i waits for the user's selection, which can take
            // minutes; wait for its exit without holding a thread.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                process.terminationHandler = { _ in done.resume() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    done.resume()
                }
            }
            defer { try? FileManager.default.removeItem(at: url) }

            let capturePoint = await MainActor.run { NSEvent.mouseLocation }
            let image = NSImage(contentsOf: url)
            let validImage = (image?.isValid == true) ? image : nil
            let text = (validImage != nil && !takesImages) ? await Self.recognizedText(at: url) : nil

            await MainActor.run { [validImage, text] in
                self.screenAreaCaptureRunning = false
                self.isScreenCaptureOpen = false
                for window in hiddenWindows {
                    window.orderFrontRegardless()
                }
                if let previousKey, hiddenWindows.contains(where: { $0 === previousKey }) {
                    NSApp.activate(ignoringOtherApps: true)
                    previousKey.makeKeyAndOrderFront(nil)
                }
                completion(validImage, text, capturePoint)
            }
        }
    }

    /// Capture an area/window screenshot (`screencapture -i -x -o`) and attach
    /// it to whichever composer is active right now.
    func captureScreenshotForCurrentComposer(
        on display: CGDirectDisplayID? = nil,
        openIfClosed: Bool = false
    ) {
        captureIntoCurrentComposer(
            arguments: ["-i", "-x", "-o"],
            on: display,
            openIfClosed: openIfClosed
        )
    }

    /// Backing scale factor for a display id (e.g. 2.0 on Retina), falling back to 2.0.
    private static func backingScaleFactor(for displayID: CGDirectDisplayID) -> CGFloat {
        for screen in NSScreen.screens {
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            if id == displayID { return screen.backingScaleFactor }
        }
        return NSScreen.main?.backingScaleFactor ?? 2.0
    }

    /// Explains why Screen Recording is needed before opening System Settings.
    /// Only after the user clicks "Open System Settings" do we open the privacy
    /// pane and dock the floating drag-to-authorize helper beside it.
    private func presentScreenRecordingPermissionAlert() {
        isScreenCaptureOpen = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("screenshot.permission.title")
        alert.informativeText = L("screenshot.permission.body")
        alert.addButton(withTitle: L("screenshot.permission.openSettings"))
        alert.addButton(withTitle: L("screenshot.permission.cancel"))
        let response = alert.runModal()
        isScreenCaptureOpen = false
        if response == .alertFirstButtonReturn {
            ScreenPermissionGuideController.shared.showScreenRecordingGuide()
        }
    }

    /// Immediately capture the full screen on `captureDisplay` via
    /// `ScreenCaptureKit` without area selection or Notchi's own windows, then
    /// fly it into `targetDisplay` (notch or menu bar card) and attach it.
    func captureFullScreenForCurrentComposer(
        on captureDisplay: CGDirectDisplayID? = nil,
        targetDisplay: CGDirectDisplayID? = nil,
        openIfClosed: Bool = false
    ) {
        guard !screenAreaCaptureRunning else { return }

        guard CGPreflightScreenCaptureAccess() else {
            presentScreenRecordingPermissionAlert()
            return
        }

        screenAreaCaptureRunning = true
        isScreenCaptureOpen = true
        isAttachMenuOpen = false
        MenuCardWindow.dismissOpen()

        let takesImages: Bool = if agentComposeActive {
            true
        } else if let engine = agentThreadContinuation {
            engine.supportsImageInput
        } else {
            activeModelSupportsVision
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let resolvedTarget = targetDisplay ?? captureDisplay

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: true
                )
                guard let scDisplay = content.displays.first(where: { $0.displayID == captureDisplay })
                        ?? content.displays.first else {
                    self.screenAreaCaptureRunning = false
                    self.isScreenCaptureOpen = false
                    return
                }
                let ownApps = content.applications.filter { $0.processID == ownPID }
                let filter = SCContentFilter(
                    display: scDisplay,
                    excludingApplications: ownApps,
                    exceptingWindows: []
                )
                let scale = Self.backingScaleFactor(for: scDisplay.displayID)
                let config = SCStreamConfiguration()
                config.width = max(1, Int((CGFloat(scDisplay.width) * scale).rounded()))
                config.height = max(1, Int((CGFloat(scDisplay.height) * scale).rounded()))
                config.showsCursor = false

                let cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                let image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: scDisplay.width, height: scDisplay.height)
                )
                let fallbackText: String? = takesImages ? nil : await Task.detached(priority: .userInitiated) {
                    await Self.recognizedText(in: cgImage)
                }.value

                self.screenAreaCaptureRunning = false
                self.isScreenCaptureOpen = false
                self.deliverCapturedScreenshot(
                    image: image,
                    fallbackText: fallbackText,
                    style: .fullScreen,
                    captureDisplay: scDisplay.displayID,
                    on: resolvedTarget,
                    openIfClosed: openIfClosed
                )
            } catch {
                self.screenAreaCaptureRunning = false
                self.isScreenCaptureOpen = false
                self.presentScreenRecordingPermissionAlert()
            }
        }
    }

    /// Incremented whenever a flow (such as screenshot delivery) finishes and
    /// needs the active panel to become key and place the caret in the input box.
    @Published var inputFocusNonce: Int = 0

    func requestInputFocus() {
        inputFocusNonce &+= 1
    }

    private func deliverCapturedScreenshot(
        image: NSImage,
        fallbackText: String?,
        style: ScreenshotFlyInAnimator.Style,
        captureDisplay: CGDirectDisplayID? = nil,
        on display: CGDirectDisplayID?,
        openIfClosed: Bool
    ) {
        let target = ScreenshotFlyInAnimator.targetPoint(
            for: display,
            captureDisplay: captureDisplay,
            activeDisplay: activeDisplay,
            panelOpen: open
        )
        ScreenshotFlyInAnimator.play(
            image: image,
            style: style,
            targetPoint: target.point,
            on: target.screen
        ) { [weak self] in
            guard let self else { return }
            if openIfClosed && !self.open {
                self.openPanel(on: display)
            }
            if self.showSettings || self.showWhatsNew {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.showSettings = false
                    self.showWhatsNew = false
                }
            }
            Haptics.alignment()
            if self.agentDetailTaskID != nil || self.isSplitFollowUpActive {
                self.pendingFollowUpScreenshot = (UUID(), image)
            } else {
                self.attachCapturedScreenshot(image: image, fallbackText: fallbackText)
            }
            self.requestInputFocus()
        }
    }

    private func captureIntoCurrentComposer(
        arguments: [String],
        on display: CGDirectDisplayID?,
        openIfClosed: Bool
    ) {
        let wasOpen = open
        let takesImages: Bool = if agentComposeActive {
            true
        } else if let engine = agentThreadContinuation {
            engine.supportsImageInput
        } else {
            activeModelSupportsVision
        }

        runScreenshotCapture(
            arguments: arguments,
            hideVisibleWindows: wasOpen || !Self.windowsToHideForScreenshot().isEmpty,
            takesImages: takesImages
        ) { [weak self] image, fallbackText, _ in
            guard let self, let image else { return }
            self.deliverCapturedScreenshot(
                image: image,
                fallbackText: fallbackText,
                style: .area,
                on: display,
                openIfClosed: openIfClosed
            )
        }
    }

    /// Appends a captured screenshot to the main composer (Agent or Ask) while
    /// preserving any existing draft text and attachments.
    func attachCapturedScreenshot(image: NSImage, fallbackText: String?) {
        collapseHistory()
        noteUserTyping()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            if agentComposeActive {
                let limit = min(Self.composeImageLimit, Self.agentImageLimit)
                guard agentComposeImages.count < limit else { return }
                agentComposeImages.append(image)
            } else {
                let supportsImage = agentThreadContinuation?.supportsImageInput ?? activeModelSupportsVision
                manualPanelOverride = .chat
                if supportsImage {
                    guard askComposeImages.count < Self.composeImageLimit else { return }
                    askComposeImages.append(image)
                } else if let fallbackText {
                    droppedFiles.append(DroppedFile(name: L("screenArea.name"), text: fallbackText))
                }
            }
        }
    }

    /// Screenshot capture for a detached thread window's follow-up composer.
    func captureScreenshotForDetachedWindow(
        window: NSWindow?,
        takesImages: Bool,
        done: @escaping ([NSImage], [DroppedFile]) -> Void
    ) {
        runScreenshotCapture(
            arguments: ["-i", "-x", "-o"],
            hideVisibleWindows: true,
            takesImages: takesImages,
            restoreKeyWindow: window
        ) { [weak self] image, fallbackText, _ in
            guard let self, let image else { return }
            let target = ScreenshotFlyInAnimator.targetPoint(
                for: nil,
                activeDisplay: self.activeDisplay,
                panelOpen: false,
                detachedWindow: window
            )
            ScreenshotFlyInAnimator.play(
                image: image,
                style: .area,
                targetPoint: target.point,
                on: target.screen
            ) {
                Haptics.alignment()
                if takesImages {
                    done([image], [])
                } else if let fallbackText {
                    done([], [DroppedFile(name: L("screenArea.name"), text: fallbackText)])
                }
                if let window {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    /// Legacy entry point kept as a thin forwarder.
    func askAboutScreenArea(on display: CGDirectDisplayID?) {
        captureScreenshotForCurrentComposer(on: display, openIfClosed: true)
    }

    /// The text in an image, read with the configured cloud OCR service
    /// (Notchi Moondream 3.1 or BYOK Google Cloud Vision) with macOS on-device
    /// Vision as fallback.
    nonisolated static func recognizedText(at url: URL) async -> String? {
        switch APIKeyStore.resolvedOCRBackend() {
        case .notchi:
            if case .ok(let text) = await OCRService.recognizeWithNotchi(at: url),
               let text, !text.isEmpty {
                return text
            }
        case .google:
            if case .ok(let text) = await OCRService.recognizeWithGoogle(at: url),
               let text, !text.isEmpty {
                return text
            }
        case nil:
            break
        }
        return recognizedText(with: VNImageRequestHandler(url: url))
    }

    nonisolated static func recognizedText(in image: CGImage) async -> String? {
        switch APIKeyStore.resolvedOCRBackend() {
        case .notchi:
            if case .ok(let text) = await OCRService.recognizeWithNotchi(in: image),
               let text, !text.isEmpty {
                return text
            }
        case .google:
            if case .ok(let text) = await OCRService.recognizeWithGoogle(in: image),
               let text, !text.isEmpty {
                return text
            }
        case nil:
            break
        }
        return recognizedText(with: VNImageRequestHandler(cgImage: image))
    }

    private nonisolated static func recognizedText(with handler: VNImageRequestHandler) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        guard (try? handler.perform([request])) != nil else { return nil }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func removeDroppedFile(at index: Int) {
        guard droppedFiles.indices.contains(index) else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            droppedFiles.remove(at: index)
        }
    }

    /// A PDF's text, or a text file's contents. Nil for anything else, or a
    /// file that is too large or not UTF-8. Also `read_file`'s reader.
    /// Document types `droppedFileText` reads with `NSAttributedString`.
    nonisolated private static let richDocumentTypes: [UTType] = [
        .rtf, .rtfd, .flatRTFD,
        UTType("org.openxmlformats.wordprocessingml.document"),
        UTType("com.microsoft.word.doc"),
        UTType("org.oasis-open.opendocument.text"),
    ].compactMap { $0 }

    nonisolated static func droppedFileText(_ url: URL, type: UTType?) async -> String? {
        let body: String?
        if type?.conforms(to: .pdf) == true {
            body = await pdfText(url)
        } else if let type, richDocumentTypes.contains(where: { type.conforms(to: $0) }) {
            // Word, RTF and OpenDocument text: read through the system's text
            // importers, which give the document's plain text.
            body = (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        } else {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= droppedFileByteLimit,
                  let data = try? Data(contentsOf: url) else { return nil }
            // Files with no known type (a Makefile, a .env) are read when they
            // decode as UTF-8 text with no NUL bytes; known non-text types are not.
            if let type, !type.isDynamic,
               ![UTType.text, .sourceCode, .json, .xml].contains(where: { type.conforms(to: $0) }) {
                return nil
            }
            guard !data.contains(0) else { return nil }
            body = String(data: data, encoding: .utf8)
        }
        let trimmed = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// How many pages of a scanned PDF are read with OCR.
    private static let pdfOCRPageLimit = 20

    /// A PDF's text layer. A scanned PDF has none; its first pages are read
    /// with the Vision framework on this Mac instead.
    nonisolated static func pdfText(_ url: URL) async -> String? {
        guard let document = PDFDocument(url: url) else { return nil }
        if let text = document.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        var pages: [String] = []
        for index in 0..<min(document.pageCount, pdfOCRPageLimit) {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let image = page.thumbnail(of: CGSize(width: bounds.width * 2, height: bounds.height * 2),
                                       for: .mediaBox)
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let text = await recognizedText(in: cgImage) else { continue }
            pages.append(text)
        }
        guard !pages.isEmpty else { return nil }
        if document.pageCount > pdfOCRPageLimit {
            pages.append("[… pages after \(pdfOCRPageLimit) were not read]")
        }
        return pages.joined(separator: "\n\n")
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The message an ask with dropped files sends: the line, then each file's
    /// text in an envelope naming it.
    static func fileEnvelope(line: String, files: [DroppedFile]) -> String {
        let blocks = files.map { file in
            let name = file.name.replacingOccurrences(of: "\"", with: "'")
            return "<attached_file name=\"\(name)\">\n\(file.text)\n</attached_file>"
        }
        return ([line] + blocks).joined(separator: "\n\n")
    }

    /// Split a message built by `fileEnvelope` into its line and the files'
    /// names, one per line, for the question bubble to show in place of their
    /// text.
    static func fileEnvelopeQuote(in text: String) -> (instruction: String, selection: String)? {
        guard let first = text.range(of: "\n\n<attached_file name=\""),
              text.hasSuffix("</attached_file>") else { return nil }
        let pattern = #"<attached_file name="([^"\n]*)">"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        let names = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
        guard !names.isEmpty else { return nil }
        return (instruction: String(text[..<first.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                selection: names.joined(separator: "\n"))
    }

    /// Pick (or change) the compose's folder. The picker is a separate window,
    /// so `isFolderPickerOpen` holds the island open while it's up (same trick
    /// as the model picker popover). `then` runs on a successful pick — the
    /// no-remembered-folder Enter path uses it to fire the run straight from
    /// the picker's OK, making the picker the first run's confirmation gate.
    func pickAgentFolder(then completion: ((URL) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = L("agent.pick.message")
        // Reopen at the user's last project when selecting a different agent folder.
        panel.directoryURL = lastAgentFolder
        isFolderPickerOpen = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.isFolderPickerOpen = false
                if response == .OK, let url = panel.url {
                    self.selectAgentFolder(url)
                    completion?(url)
                }
            }
        }
    }

    /// Point the compose at `url` — the one path every folder change goes through
    /// (the file panel's OK, and the chip menu's recent rows), so the remembered
    /// project and the recents list can never drift from what the chip shows.
    func selectAgentFolder(_ url: URL) {
        lastAgentFolder = url
        AgentFolderMRU.record(url)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            agentComposeFolder = url
        }
        refreshAgentSkills(forceReload: true)
    }

    /// The compose row's model menu: picking a model picks its engine with it
    /// (the menu mixes every available engine's entries into one list).
    func selectAgentModel(_ choice: AgentModelChoice) {
        agentArmedEngine = choice.engine
        agentModelID = choice.id
        // Drop an effort the new model doesn't take. The run already clamps this
        // at spawn (see `startAgentRun`), but leaving it armed made the chip read
        // "Kimi K3 max" for a model with no adjustable effort at all — a level the
        // run would silently discard. The chip should never name a dial that isn't
        // connected to anything.
        if let effort = agentEffort,
           !choice.engine.effortChoices(forModelID: choice.id).contains(effort) {
            agentEffort = nil
        }
        // An explicit pick counts as "recently used" right away, so the picker's
        // top section reflects it on the next open even before a run goes out —
        // the same rule the Ask chip's recents follow.
        AgentModelMRU.record(engine: choice.engine, model: choice.id)
    }

    /// Enter on a composed line: start the agent run. With no folder yet
    /// (first-ever agent) the picker opens and its OK starts the run — the
    /// natural confirmation gate; nothing ever launches silently. The run is
    /// owned by the manager — closing the panel doesn't touch it; a notification
    /// announces the finish. Submitting does NOT end the compose: the bucket is a
    /// mode you stay in, so the next task starts armed on the same project.
    /// The Agent-bucket meaning of Command-Return: start this task and follow it
    /// straight into its live detail page. Kept separate from plain Return, which
    /// deliberately leaves the compose bucket visible for quickly starting more
    /// independent tasks.
    @discardableResult
    func submitAgentAndOpenDetail() -> Bool {
        guard agentComposeActive else { return false }
        return submitAgent(openDetail: true)
    }

    @discardableResult
    private func submitAgent(openDetail: Bool = false) -> Bool {
        var prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Attached images alone are a valid task — a screenshot of the bug IS
        // the description. The CLIs still need some text next to the pixels, so
        // a wordless send rides a minimal stand-in instruction.
        if prompt.isEmpty {
            guard !agentComposeImages.isEmpty else { return false }
            prompt = Self.agentImageOnlyPrompt(count: agentComposeImages.count)
        }
        // No single-task gate: tasks run in parallel — a submit while others
        // are working just spawns another run. `/loop` is read now: the folder
        // picker below can outlive the line it belongs to.
        let loopMinutes = loopIntervalMinutes
        if loopMinutes == nil { MessageTone.play(MessageTone.sent) }
        if let folder = agentComposeFolder {
            startAgentRun(folder: folder, prompt: prompt, openDetail: openDetail,
                          loopMinutes: loopMinutes)
        } else {
            pickAgentFolder { [weak self] folder in
                self?.startAgentRun(folder: folder, prompt: prompt,
                                    openDetail: openDetail, loopMinutes: loopMinutes)
            }
        }
        return true
    }

    private func startAgentRun(folder: URL, prompt: String,
                               openDetail: Bool = false, loopMinutes: Int? = nil) {
        // Pass the model pick only if it still belongs to the armed engine —
        // a stale cross-engine leftover would 404 the run.
        let engine = agentArmedEngine
        let model = engine.modelChoices.contains { $0.id == agentModelID }
            ? agentModelID : nil
        // Same staleness rule for the effort: a level the picked engine+model
        // doesn't offer (e.g. ultra left over from another model) drops to the
        // CLI default rather than erroring the run.
        let effort = agentEffort.flatMap {
            engine.effortChoices(forModelID: model).contains($0) ? $0 : nil
        }
        if let loopMinutes { LoopInterval.remember(loopMinutes) }
        // What actually ran is the truest "recent" signal there is — including the
        // CLI-default pick (`model == nil`), which is a choice like any other.
        AgentModelMRU.record(engine: engine, model: model)
        // Captured before the send clears them. Encoding a Retina
        // screenshot (downscale + JPEG) is real CPU — and there may now be
        // several — so it runs off-main, same as the chat path: the spawn waits
        // a beat but ⏎ stays instant. An image that fails to encode is dropped,
        // not fatal to the run.
        let images = agentComposeImages
        Task {
            var jpegs: [Data] = []
            if !images.isEmpty {
                jpegs = await Task.detached(priority: .userInitiated) {
                    images.compactMap { Self.encodeJPEGForVision($0) }
                }.value
            }
            if let taskID = AgentTaskManager.shared.start(
                folder: folder, prompt: prompt, engine: engine, model: model,
                effort: effort, imagesJPEG: jpegs, loopMinutes: loopMinutes
            ), openDetail {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    self.agentDetailTaskID = taskID
                }
            }
        }
        text = ""
        // The bucket survives its own send: sending a task doesn't mean you're done
        // sending tasks, so the compose stays armed on the same project and engine.
        // Only the attachments go — they belonged to the task just sent.
        withAnimation(.smooth(duration: 0.3)) { agentComposeImages = [] }
    }

    /// File a settled agent run into Recent as an ask-shaped record — the
    /// task description as the user turn, Codex's report as the answer — so the
    /// result outlives the card (dismiss, app restart) and reopens like any
    /// conversation. The answer footer carries "Codex · <folder>" so the row's
    /// thread reads as what it is. Keyed by the task id, so the finished banner's
    /// tap can route straight to this row. Reopening also makes the result
    /// follow-up-able: questions about it go to the chat model with the report
    /// in context.
    func recordAgentHistory(_ task: AgentTaskManager.AgentTask) {
        // Every settled round is an exchange — cancels and interrupted runs
        // included, so a run that ended badly still leaves a record; a follow-up
        // settles the same task id again with a longer thread, replacing the
        // previous record in place.
        guard let last = task.exchanges.last else { return }
        let footer = "\(task.engine.displayName) · \(task.folder.lastPathComponent)"
        var thread: [Turn] = []
        for exchange in task.exchanges {
            var promptTurn = Turn(role: "user", text: exchange.prompt)
            // The screenshots pasted into this round — often the whole task ("fix
            // this"), so the record is unreadable without them.
            promptTurn.imageFiles = exchange.imageFiles
            promptTurn.isAgent = true
            // A loop's later rounds re-ask the loop's own prompt, which the
            // record already shows at its top.
            promptTurn.loopRound = exchange.loopRound
            if let round = exchange.loopRound, round > 1 { promptTurn.hidesUserBubble = true }
            thread.append(promptTurn)
            var answerTurn = Turn(role: "assistant", text: exchange.answer)
            answerTurn.loopRound = exchange.loopRound
            answerTurn.answerModel = footer
            // Marked as the agent's turn so the reopened thread knows what it is:
            // no regenerate on the report (the chat model can't redo the run),
            // and the follow-up field says who a question actually goes to.
            answerTurn.isAgent = true
            // The round's work trail rides the record, so the reopened thread
            // shows the same tool rows the live detail page does — patches and
            // plans included, hence `kind`. Trimmed on the way in: the archive is
            // one JSON file rewritten after every answer, so a marathon round
            // keeps its newest 200 steps and each captured output its first
            // 1200 chars (a patch needs more room than a command's tail did).
            if !exchange.log.isEmpty {
                answerTurn.agentLog = exchange.log.suffix(200).map {
                    AgentLogEntry(id: $0.id, title: $0.title, mono: $0.mono,
                                  detail: $0.detail.map { String($0.prefix(1200)) },
                                  kind: $0.kind)
                }
            }
            thread.append(answerTurn)
        }
        var item = HistoryItem(id: task.id, q: task.prompt, a: last.answer,
                               t: Date(), turns: thread, source: .agent)
        // The run's working folder, full path — what the reopened thread's and the
        // archive's open-folder buttons jump to. (The footer string above only
        // carries the last path component, for reading.)
        item.link = task.folder.path
        switch task.outcome {
        case .success:   item.agentOutcome = "success"
        case .failure:   item.agentOutcome = "failure"
        case .cancelled: item.agentOutcome = "cancelled"
        case nil:        break   // unreachable: only settled tasks are filed
        }
        // The CLI session handle rides EVERY settled row that has one — it's what
        // lets the reopened thread's follow-up go back to the agent, resuming the
        // run in place (`continueAgentThread`). `agentInterrupted` marks the rows
        // whose run the app died during; only those grow the explicit resume
        // button (`openAgentResume`).
        if let session = task.sessionID {
            item.agentResume = .init(engine: task.engine.rawValue,
                                     folderPath: task.folder.path,
                                     session: session)
        }
        item.agentInterrupted = task.interrupted
        history.removeAll { $0.id == task.id }
        history.insert(item, at: 0)
        // Straight to disk — NOT through the 0.4s save debounce — and the run's
        // in-flight crash marker clears only once the row is written. The
        // debounced path left a window (marker already cleared at settle, row
        // not yet on disk) where a crash erased the run without a trace.
        let settledTaskID = task.id
        saveHistoryNow { AgentTaskManager.clearInFlight(taskID: settledTaskID) }
    }

    /// Whether the on-screen thread is (or grew out of) an agent run's record.
    /// Drives the affordances that must read differently there: the follow-up
    /// placeholder names the chat model as the answerer, and the result header
    /// grows an open-folder button.
    var threadIsAgentRun: Bool { conversation.hasAgentTurn }

    /// The working folder of the agent run behind the on-screen thread — non-nil
    /// only for a reopened `.agent` row that kept its folder path. Drives the
    /// result header's open-folder button (parity with the live card's footer).
    var currentThreadAgentFolder: String? {
        guard threadIsAgentRun,
              let item = history.first(where: { $0.id == threadHistoryID }),
              item.source == .agent, let path = item.link, !path.isEmpty else { return nil }
        return path
    }

    /// When the agent run behind the on-screen thread finished — the reopened
    /// record's own timestamp (`recordAgentHistory` stamps it at settle). Drives
    /// the settled report footer's completion stamp. `nil` for non-agent threads
    /// and threads not backed by a saved record.
    var currentThreadCompletedAt: Date? {
        guard threadIsAgentRun,
              let item = history.first(where: { $0.id == threadHistoryID }),
              item.source == .agent else { return nil }
        return item.t
    }

    /// Jump to the reopened run's working folder in Finder — the result header's
    /// folder button. Deliberate app-leave, same as the capture jumps.
    func openThreadAgentFolder() {
        guard let path = currentThreadAgentFolder else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// The interrupted agent run behind the thread that's open right now, if any.
    /// Drives the result view's resume row: the open Recent row still holds the CLI
    /// session its run was killed in, so the answer can carry a button that picks it
    /// back up — no terminal, no copied command. `nil` for every other thread.
    var openAgentResume: (engine: AgentEngine, resume: HistoryItem.AgentResume)? {
        guard let item = history.first(where: { $0.id == threadHistoryID }),
              item.agentInterrupted,
              let resume = item.agentResume,
              let engine = AgentEngine(rawValue: resume.engine) else { return nil }
        return (engine, resume)
    }

    /// Re-issue the round the interruption cut off, in the CLI session it left
    /// behind — the button under an interrupted run's answer, and the GUI half of
    /// `AgentEngine.resumeCommand`. The task revives under this row's own id, so
    /// when it settles it re-files the SAME Recent row (interrupted marker and all
    /// replaced) instead of forking a second copy of the conversation. The panel
    /// drops back to idle, where the revived run rides the bucket row's badge like
    /// any other working task.
    func resumeAgentThread() {
        guard let item = history.first(where: { $0.id == threadHistoryID }),
              let resume = item.agentResume,
              let engine = AgentEngine(rawValue: resume.engine) else { return }

        // Rebuild the rounds from the saved thread. Everything before the last one
        // settled normally and stays in the transcript; the last IS the interrupted
        // round (its answer is the "Task interrupted" notice) — its prompt is what
        // goes back to the CLI, so the work resumes where it was cut off.
        var rounds = agentRounds(of: item)
        guard let cut = rounds.popLast() else { return }
        // The screenshots that round rode in on go back out with it — they were
        // often the whole task ("fix this").
        let jpegs = cut.imageFiles.compactMap { try? Data(contentsOf: Self.historyImageURL($0)) }

        AgentTaskManager.shared.resume(taskID: item.id, engine: engine,
                                       folder: URL(fileURLWithPath: resume.folderPath),
                                       headline: item.q, session: resume.session,
                                       priorRounds: rounds, prompt: cut.prompt,
                                       imagesJPEG: jpegs)
        newChat()
    }

    /// An agent thread's rounds, rebuilt from its Recent row.
    private func agentRounds(of item: HistoryItem) -> [AgentTaskManager.AgentExchange] {
        var rounds: [AgentTaskManager.AgentExchange] = []
        var askedTurn: Turn? = nil
        for turn in item.conversation {
            if turn.role == "user" {
                askedTurn = turn
            } else if let asked = askedTurn {
                rounds.append(.init(prompt: asked.text, answer: turn.text,
                                    imageFiles: asked.imageFiles,
                                    log: turn.agentLog ?? [], loopRound: turn.loopRound))
                askedTurn = nil
            }
        }
        return rounds
    }

    /// The Recent row of an agent loop thread whose loop the manager no longer
    /// holds (its task was dismissed, or the app relaunched), when it kept the
    /// CLI session that can continue it.
    private func dismissedAgentLoop(_ id: UUID) -> (item: HistoryItem, engine: AgentEngine,
                                                   resume: HistoryItem.AgentResume)? {
        let task = AgentTaskManager.shared.tasks.first { $0.id == id }
        guard task?.loop == nil, task?.isRunning != true,
              let item = history.first(where: { $0.id == id }),
              item.source == .agent, item.isLoop,
              let resume = item.agentResume,
              let engine = AgentEngine(rawValue: resume.engine) else { return nil }
        return (item, engine, resume)
    }

    /// The ⌘ card's facts for such a thread: a stopped loop.
    func dismissedAgentLoopInfo(_ id: UUID) -> LoopMenuInfo? {
        guard let found = dismissedAgentLoop(id) else { return nil }
        let rounds = found.item.conversation.compactMap(\.loopRound).max() ?? 1
        return LoopMenuInfo(
            id: id,
            intervalMinutes: AgentTaskManager.shared.stoppedLoopInterval(taskID: id)
                ?? LoopInterval.lastMinutes,
            rounds: rounds, nextRoundAt: nil, active: false,
            endReason: AgentTaskManager.shared.stoppedLoopReason(taskID: id))
    }

    /// The Continue in such a thread's ⌘ card. False when the thread is not one.
    @discardableResult
    func reviveAgentLoop(_ id: UUID) -> Bool {
        guard let found = dismissedAgentLoop(id) else { return false }
        AgentTaskManager.shared.reviveLoop(
            taskID: id, engine: found.engine,
            folder: URL(fileURLWithPath: found.resume.folderPath),
            headline: found.item.q, session: found.resume.session,
            priorRounds: agentRounds(of: found.item))
        return true
    }

    /// The engine that can pick the on-screen agent thread's CLI session back up
    /// for a follow-up — non-nil only when the thread's record kept its session
    /// handle and that engine is still installed. Drives the follow-up routing
    /// (`submit` hands such a line to `continueAgentThread`) and the placeholder
    /// that says who answers.
    var agentThreadContinuation: AgentEngine? {
        guard threadIsAgentRun,
              let item = history.first(where: { $0.id == threadHistoryID }),
              let resume = item.agentResume,
              let engine = AgentEngine(rawValue: resume.engine),
              engine.isAvailable else { return nil }
        return engine
    }

    /// True while the on-screen agent thread's task is running a round right
    /// now (a follow-up already dispatched from this thread, or the settled
    /// tray card re-opened mid-round). Enter still routes to
    /// `continueAgentThread` — the manager queues the line for the next round —
    /// so the follow-up placeholder says "queued" instead of promising an
    /// immediate continue. (Freshness rides on views also observing
    /// `AgentTaskManager`, whose task changes re-render them.)
    var agentThreadTaskRunning: Bool {
        guard threadIsAgentRun else { return false }
        return AgentTaskManager.shared.tasks
            .first { $0.id == threadHistoryID }?.isRunning == true
    }

    /// Route a result-view follow-up back into the run's CLI session. The record
    /// in Recent IS the run's conversation now, so Enter on its thread means
    /// "next instruction to the agent", not "ask the chat model about this". The
    /// round then runs like any background task — the panel drops to idle, the
    /// status row carries the live activity — and on settle it re-files the SAME
    /// Recent row (task id == row id), so reopening lands on the grown thread.
    func continueAgentThread(prompt: String, images: [NSImage] = []) {
        guard let item = history.first(where: { $0.id == threadHistoryID }),
              let resume = item.agentResume,
              let engine = AgentEngine(rawValue: resume.engine) else { return }
        let dispatch: ([Data]) -> Void = { jpegs in
            let manager = AgentTaskManager.shared
            if manager.tasks.contains(where: { $0.id == item.id }) {
                // The run's task is still in the tray (its status row not yet
                // dismissed) — a plain follow-up round on it. Settled → spawns
                // now; still running → the manager queues it for the next round,
                // so a line typed mid-run is never dropped.
                manager.followUp(taskID: item.id, prompt: prompt, imagesJPEG: jpegs)
            } else {
                // The task is gone (row dismissed, or the app relaunched since):
                // rebuild the prior rounds from the record and spawn a resumed run
                // under the row's own id.
                let rounds = self.agentRounds(of: item)
                manager.resume(taskID: item.id, engine: engine,
                               folder: URL(fileURLWithPath: resume.folderPath),
                               headline: item.q, session: resume.session,
                               priorRounds: rounds, prompt: prompt,
                               imagesJPEG: jpegs)
            }
        }
        if images.isEmpty {
            dispatch([])
        } else {
            Task {
                let jpegs = await Task.detached(priority: .userInitiated) {
                    images.compactMap { Self.encodeJPEGForVision($0) }
                }.value
                dispatch(jpegs)
            }
        }
        newChat()
    }

    /// "42s" / "12m 05s" — the one elapsed format for background work: the
    /// agent card, the no-report fallback answer, and the resting notch's
    /// busy ear all read the same clock.
    static func formatAgentElapsed(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s < 60 ? "\(s)s" : String(format: "%dm %02ds", s / 60, s % 60)
    }

    /// ⌘↵ on the idle prompt: save the line into the thread without a reply,
    /// and stay on the prompt. The line joins the thread plain Return would
    /// (with unified threads on, the main thread; otherwise a new row). It is
    /// marked `savedOnly`, shows in the thread with a note saying so, and goes
    /// to the model as context with the next question (`wireContext` merges it
    /// with the user turn after it).
    ///
    /// A round streaming on the main thread persists its own snapshot when it
    /// ends, which would drop a line written into the row meanwhile. Such a
    /// line waits in `stayQueue` and is saved when that round ends
    /// (`drainStayQueue`).
    func submitAndStay() {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty || !askComposeImages.isEmpty else { return }
        let files = Self.storeSavedOnlyImages(askComposeImages)
        guard !line.isEmpty || !files.isEmpty else { return }
        text = ""
        askComposeImages = []
        MessageTone.play(MessageTone.sent)
        if unifiedThreadsEnabled,
           inFlightRounds.contains(where: { isMainThread($0.threadID) }) {
            stayQueue.append((line, files))
            return
        }
        saveWithoutReply(line, imageFiles: files)
    }

    /// The prompt's images for a ⌘↵ line, encoded as a sent question's are
    /// and parked in the image store. The turn keeps the filenames, and
    /// `wireContext` sends the pictures with the next question.
    private static func storeSavedOnlyImages(_ images: [NSImage]) -> [String] {
        images.compactMap { image in
            encodeJPEGForVision(image).flatMap { storeHistoryImage($0) }
        }
    }

    /// ⌘↵ in the follow-up field: the line joins the thread on screen without
    /// a reply. False while a round streams on that thread (its snapshot would
    /// overwrite the row when it ends) or when there is no saved row yet.
    func saveFollowUpWithoutReply() -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty || !askComposeImages.isEmpty, mode == .result, !turns.isEmpty,
              !inFlightRounds.contains(where: { $0.threadID == threadHistoryID }),
              let index = history.firstIndex(where: { $0.id == threadHistoryID })
        else { return false }
        let files = Self.storeSavedOnlyImages(askComposeImages)
        guard !line.isEmpty || !files.isEmpty else { return false }
        var body = line
        if let quote = activeReplyQuote {
            body = Self.replyEnvelope(line: body, quote: quote)
            replyTarget = nil
        }
        var turn = Turn(role: "user", text: body)
        turn.sentAt = Date()
        turn.savedOnly = true
        turn.imageFiles = files
        text = ""
        askComposeImages = []
        MessageTone.play(MessageTone.sent)
        MessageArrivalPacer.shared.markArrived(turn.id, role: .user)
        if files.isEmpty {
            MessageArrivalPacer.shared.launchFlyingUserMessage(.init(
                id: turn.id, text: turn.displayText, isAgent: turn.isAgent,
                savedOnly: true))
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
            turns.append(turn)
        }
        var item = history.remove(at: index)
        item.turns = item.conversation + [turn]
        item.t = Date()
        history.insert(item, at: 0)
        saveHistory()
        return true
    }

    /// Writes a ⌘↵ line from the idle prompt into the main thread (or a new
    /// row) as a `savedOnly` user turn.
    private func saveWithoutReply(_ line: String, imageFiles: [String] = []) {
        var turn = Turn(role: "user", text: line)
        turn.sentAt = Date()
        turn.savedOnly = true
        turn.imageFiles = imageFiles
        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
            })
            : nil
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [turn]
            item.t = Date()
        } else {
            item = HistoryItem(q: line, a: "", t: Date(), turns: [turn])
            item.source = .ask
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()
    }

    /// Rounds sent from the top-right card and not finished yet, by thread. When
    /// the card folded before the answer, it unfolds once the answer is complete
    /// (`unfoldCardForReply`).
    private var cardSends: [UUID: Int] = [:]

    /// Opens the top-right card on a thread without taking the keyboard.
    /// `live` attaches a round still being answered. Set by `AppDelegate`.
    var unfoldCardOnThread: ((_ threadID: UUID, _ live: Bool) -> Bool)?
    /// The card unfolded for a reply: it shows that reply's messages only,
    /// without the earlier thread, the header or the composer. Read only by
    /// `MenuBarChat`; cleared on the next open.
    @Published private(set) var replyOnly = false
    /// The card opened from a notification (`openThreadFromNotification`), so
    /// `MenuBarChat` starts at its expanded height. Cleared on the next
    /// non-notification open or manual thread switch.
    @Published private(set) var openedFromNotification = false
    /// Bumped on every `openThreadFromNotification` call so an already-open
    /// card also expands its height.
    @Published private(set) var notificationExpandToken = 0
    /// The pointer has been over a card unfolded for a reply: its composer shows.
    @Published var replyComposerShown = false

    /// A reply to a question sent from the card arrived after the card folded:
    /// the card unfolds in place on the thread. False when it can't (the panel
    /// is open on something else, the screen is locked).
    ///
    /// `bubbles` holds each message's text in the order the card draws them
    /// (the answer's first bubble, then each later one). They leave one at a
    /// time, oldest first, each after its reading time, and the card folds
    /// after the last. Empty for a question the model waits on: it stays.
    private func unfoldCardForReply(threadID: UUID, live: Bool, bubbles: [String]) -> Bool {
        guard !open, !RestingResult.screenLocked,
              let unfold = unfoldCardOnThread, unfold(threadID, live) else { return false }
        replyOnly = true
        replyBubblesGone = 0
        replyHolds = bubbles.map { body in
            body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : ReplyTiming.hold(for: body)
        }
        runReplyVanish()
        return true
    }

    /// A finished answer's bubbles as `AssistantTurnView` draws them: the
    /// first, then each later message, link and image.
    private func replyBubbles(text: String, sources: [WebSource], question: String,
                              shared: [String]) -> [String] {
        let layout = LinkCardSplitter.layout(text, streaming: false, sources: sources,
                                             question: question, shared: shared)
        return [MarkdownParser.plainText(layout.lead)] + layout.rest.map { segment in
            switch segment {
            case .text(let body): return MarkdownParser.plainText(body)
            case .link(let url, let label): return label ?? url.host ?? url.absoluteString
            case .media: return "image"
            }
        }
    }

    /// How many of the reply's bubbles have left the card, oldest first.
    @Published private(set) var replyBubblesGone = 0
    /// Each bubble's reading time, in the order they leave.
    private var replyHolds: [TimeInterval] = []
    private var replyVanishTask: Task<Void, Never>?

    /// The reply's bubbles leave one at a time, oldest first, each after its
    /// reading time; the card folds after the last. Stops while the pointer
    /// is over the card or the user is typing. Nothing leaves for a question
    /// the model waits on (`replyHolds` empty).
    private func runReplyVanish() {
        replyVanishTask?.cancel()
        let holds = replyHolds
        guard !holds.isEmpty else { replyVanishTask = nil; return }
        replyVanishTask = Task { @MainActor [weak self] in
            for hold in holds {
                try? await Task.sleep(for: .seconds(hold))
                guard let self, !Task.isCancelled, self.replyOnly, self.open else { return }
                while Date().timeIntervalSince(self.lastEditAt) < Self.typingGrace {
                    try? await Task.sleep(for: .seconds(0.5))
                    guard !Task.isCancelled else { return }
                }
                withAnimation(.easeIn(duration: 0.3)) { self.replyBubblesGone += 1 }
            }
            try? await Task.sleep(for: .seconds(0.35))
            guard let self, !Task.isCancelled, self.replyOnly, self.open else { return }
            self.fullClose()
        }
    }

    /// The pointer is over a card unfolded for a reply: every bubble is back,
    /// the composer shows, and nothing leaves until the pointer does.
    func replyCardHovered(_ inside: Bool) {
        guard replyOnly else { return }
        if inside {
            replyVanishTask?.cancel()
            replyVanishTask = nil
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                replyBubblesGone = 0
                replyComposerShown = true
            }
        } else {
            runReplyVanish()
        }
    }

    /// A pull down on a card unfolded for a reply: the whole thread and the
    /// composer show, and the card stays like any open card.
    func showWholeThreadFromReply() {
        guard replyOnly else { return }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            leaveReplyMode()
        }
    }

    /// A message sent from a card unfolded for a reply: it is an ordinary card again.
    private func leaveReplyMode() {
        replyVanishTask?.cancel()
        replyVanishTask = nil
        replyOnly = false
        replyComposerShown = false
        replyBubblesGone = 0
    }
    /// What the close of a follow-up sent from the card still has to reset. Held
    /// until the flight ends, so the thread page flies out at its own height.
    private var cardCloseCleanup: (() -> Void)?

    /// Enter on the prompt. The top-right card answers in place, the same as
    /// the island: it keeps its size with the wait line, then shows the thread.
    func submitFromPrompt() {
        submitCurrent()
    }

    /// ⌘↵: send the line as ↵ does, then pin the panel so the answer stays
    /// open when the pointer leaves. A pin the user set, not Jev's.
    func submitAndPin(followUp: Bool) {
        if followUp { submit() } else { submitFromPrompt() }
        isAnswerPinned = true
        pinIsAuto = false
        autoPinLapseID = nil
        cardPinPendingID = nil
    }

    /// A click on an answer card. Unlike `openThread` this also takes a thread
    /// still being answered, the case of a card asking the user something.
    func openCardThread(id: UUID) {
        guard let item = history.first(where: { $0.id == id }) else { return }
        openHistory(item)
    }

    /// Whether this round was sent from the card, counting it as answered.
    private func takeCardSend(_ threadID: UUID) -> Bool {
        guard let count = cardSends[threadID], count > 0 else { return false }
        cardSends[threadID] = count > 1 ? count - 1 : nil
        return true
    }

    /// The line a card shows for `question`, without any envelope around it.
    private func cardTitle(_ question: String) -> String {
        let line = (Self.quoteEnvelope(in: question) ?? Self.fileEnvelopeQuote(in: question))?
            .instruction ?? question
        return line.split(whereSeparator: \.isNewline).first.map(String.init) ?? line
    }

    /// Lines sent with ⌘↵ while the main thread was busy, oldest first.
    private var stayQueue: [(line: String, imageFiles: [String])] = []

    /// Save the queued ⌘↵ lines once the main thread is free.
    private func drainStayQueue() {
        guard !stayQueue.isEmpty,
              !inFlightRounds.contains(where: { isMainThread($0.threadID) })
        else { return }
        let lines = stayQueue
        stayQueue = []
        for item in lines { saveWithoutReply(item.line, imageFiles: item.imageFiles) }
    }

    /// The clipboard string that's *available* as fresh outside context, or `nil`
    /// when the clipboard itself isn't a candidate. Used by deictic note capture
    /// ("save this" folds the copied URL/snippet into the note body). Available
    /// means: the user copied for *this*
    /// session — the `changeCount` has moved past its pre-open resting baseline, which
    /// covers the intended copy-THEN-open flow (the baseline is the count from before
    /// the open; see `pasteboardChangeCountAtOpen`) as well as a copy made while the
    /// panel is open; the clipboard holds a non-empty string, URL, or file URL; and
    /// it's short enough (≤ 1500 chars) to inject without blowing up the prompt;
    /// and it isn't text this session is itself displaying (see
    /// `isCurrentSessionText` — an in-panel copy never counts as outside context).
    /// Anything longer than 1500 chars, an image, or a stale clipboard returns nil.
    /// Never mutates the pasteboard.
    private func clipboardContextIfEligible() -> String? {
        let pb = NSPasteboard.general
        guard pb.changeCount != pasteboardChangeCountAtOpen else { return nil }
        // Read priority: plain string (the common case) → "Copy Link" URL → Finder
        // file path. Safari/Chrome's right-click "Copy Link" writes `.URL` with no
        // `.string` companion, so a copied link would otherwise read as nil and inject
        // nothing on "summarize this link"; a Cmd-C from the address bar DOES write
        // `.string`, so it resolves in the first arm. Finder file copies write
        // `.fileURL` (a file:// URI) with no `.string`. First non-nil arm wins, so
        // plain-text copies are completely unaffected.
        let raw = pb.string(forType: .string)
               ?? pb.string(forType: .URL)
               ?? pb.string(forType: .fileURL)
        guard let s = raw else { return nil }
        let clip = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clip.isEmpty, clip.count <= 1500 else { return nil }
        // Text already visible inside this session is an *in-app* copy, not outside
        // context — quoting it back adds nothing. This catches the copies our code
        // never sees (⌘C in the input field, selecting answer text), which bypass
        // `rebaselineClipboardAfterInAppWrite` because the system performs them.
        guard !isCurrentSessionText(clip) else { return nil }
        return clip
    }

    /// True when `clip` (already trimmed) is text the current session itself is
    /// showing: the input-box draft, the parked idle draft, or a turn of the
    /// on-screen conversation. Turns also match on *containment* for clips of
    /// ≥ 40 chars, so a partial selection copied out of an answer still counts as
    /// in-app; short clips must match a whole turn exactly, so a word copied from
    /// another app that merely appears somewhere in the answer isn't swallowed.
    private func isCurrentSessionText(_ clip: String) -> Bool {
        func matches(_ s: String) -> Bool {
            let body = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return clip == body || (clip.count >= 40 && body.contains(clip))
        }
        return matches(text) || matches(savedIdleDraft) || turns.contains { matches($0.text) }
    }

    /// The clipboard image available to attach to an Ask (XII-121), or `nil`.
    /// Gated on the ACTIVE MODEL first: only a model known to read images (see
    /// `Provider.modelSupportsVision`) gets the thumbnail at all — a text-only
    /// model shows no preview rather than promising an attach that would fail.
    /// Then the same freshness gate as the text path (the changeCount must have
    /// moved past the pre-open baseline), and only consulted when NO eligible
    /// text clip exists — a copied string always wins, so nothing about the text
    /// flow changes. `NSImage(pasteboard:)` reads PNG/TIFF (the screenshot
    /// formats) and returns nil for a text-only pasteboard.
    /// Can the model an Ask would go to right now actually read an image? Gates both
    /// the clipboard thumbnail below and the re-attach of a reopened thread's saved
    /// image — nothing offers or sends pixels a text-only model would choke on.
    /// Codex / Claude Code / Grok (CLI backends) count as text-only here: their
    /// models report as vision-capable by id, but the chat path doesn't forward
    /// images to the subprocess, so an attach there would be silently dropped.
    private var activeModelSupportsVision: Bool {
        let provider = APIKeyStore.selectedProvider
        let model = APIKeyStore.effectiveModel(for: provider) ?? provider.defaultModel
        guard provider != .codex, provider != .claudeCode, provider != .grokCode,
              provider != .piCode, provider != .cursorCode,
              provider != .dshCode else { return false }
        return Provider.modelSupportsVision(model)
    }

    /// Downsample + encode an attached image (XII-121): long side capped at 1568px
    /// (Anthropic's documented vision sweet spot; also keeps any provider's payload
    /// sane), JPEG at 0.82 — a full-screen Retina screenshot lands in the
    /// hundreds-of-KB range instead of many MB. Returns `nil` when the bitmap can't
    /// be read or encoded, in which case the turn just goes out as plain text.
    /// Every consumer takes these same bytes: the chat wraps them as a base64
    /// `ChatImage`, the agent hands them to its CLI (a temp file for codex's
    /// `exec -i`, a base64 vision block for claude's stream-json stdin), and the
    /// history store keeps them as the saved thumbnail.
    /// `nonisolated`: the downscale + JPEG of a Retina screenshot is real CPU, so
    /// callers run it on a detached task (see the encode step at the top of the
    /// round's task) instead of on the main actor at the moment of ⏎. Everything
    /// here draws into an offscreen bitmap context, which is safe off the main thread.
    nonisolated static func encodeJPEGForVision(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        let w = rep.pixelsWide, h = rep.pixelsHigh
        guard w > 0, h > 0 else { return nil }
        let maxSide = 1568
        let scale = min(1.0, Double(maxSide) / Double(max(w, h)))
        let finalRep: NSBitmapImageRep
        if scale < 1.0 {
            let outW = max(1, Int(Double(w) * scale))
            let outH = max(1, Int(Double(h) * scale))
            guard let resized = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: outW, pixelsHigh: outH,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return nil }
            // Draw in pixel space: pin the rep's point size to its pixel size so
            // the NSImage draw isn't rescaled by a Retina points-vs-pixels factor.
            resized.size = NSSize(width: outW, height: outH)
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: resized) {
                NSGraphicsContext.current = ctx
                image.draw(in: NSRect(x: 0, y: 0, width: outW, height: outH),
                           from: .zero, operation: .copy, fraction: 1.0)
                ctx.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
            finalRep = resized
        } else {
            finalRep = rep
        }
        return finalRep.representation(using: .jpeg,
                                       properties: [.compressionFactor: 0.82])
    }

    /// Whole-word containment for the Latin-script gates in `isDeicticNoteCapture` —
    /// avoids "it" firing inside "edit" or "this" inside "thistle". Loops over every
    /// occurrence so a non-boundary first hit doesn't mask a later word-boundary one.
    /// Builds a manual boundary test rather than dragging in NSRegularExpression.
    private func containsWord(_ word: String, in haystack: String) -> Bool {
        var start = haystack.startIndex
        while start < haystack.endIndex,
              let r = haystack.range(of: word, range: start..<haystack.endIndex) {
            let isBoundary: (Character?) -> Bool = { c in
                guard let c else { return true }            // string edge is a boundary
                return !(c.isLetter || c.isNumber)
            }
            let before = r.lowerBound > haystack.startIndex
                ? haystack[haystack.index(before: r.lowerBound)] : nil
            let after = r.upperBound < haystack.endIndex
                ? haystack[r.upperBound] : nil
            if isBoundary(before) && isBoundary(after) { return true }
            start = haystack.index(after: r.lowerBound)
        }
        return false
    }

    /// Rough char budget for the wired conversation history. A long thread grows
    /// unbounded turn by turn; left uncapped it eventually overruns the provider's
    /// context window, which comes back as a non-retryable 400 that kills the turn
    /// outright (not a graceful "too long"). We trim the OLDEST turns first, keeping
    /// the tail — the current question and its recent lead-up, which is what the
    /// answer actually depends on. ~48k characters is a conservative few-k-token
    /// slice that leaves ample room for the system prompt, tools, and the reply on
    /// every provider we ship, while still holding many turns of normal chat.
    private static let wireContextCharBudget = 48_000

    /// The wire copy of the thread for `submit()` (XII-88). Drops, besides the new
    /// round's placeholder, the assistant turns that never became a real answer:
    ///   - an *empty* turn left behind when a follow-up superseded a round before
    ///     its first token (Anthropic 400s on empty assistant content);
    ///   - an *error* turn holding the failure reason the XII-85 card wrote (the
    ///     model would read "Anthropic · HTTP 401" as its own prior reply).
    /// Dropping a turn can leave two user messages adjacent, which Anthropic also
    /// rejects (roles must alternate) — so consecutive same-role messages are
    /// merged. Only this wire copy is filtered; the visible thread keeps every turn.
    /// Also trims the oldest turns past `wireContextCharBudget` — see there.
    private nonisolated static func wireContext(from turns: [Turn], excluding answerID: UUID,
                                                loopRound: Bool = false)
        -> (messages: [ChatMessage], keptFrom: Int)
    {
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Foundation.Locale(identifier: "en_US_POSIX")
        stampFormatter.dateFormat = "yyyy-MM-dd (EEE) HH:mm"
        // Keep only the turns that will actually be wired (same hygiene filter as
        // below), then walk from the newest backwards, admitting turns until the
        // char budget is spent. The current question is the last kept turn, so it is
        // always admitted first — a single turn is never dropped for being too big,
        // it's just the only one that fits. Older turns beyond the budget fall off.
        // Everything the user can see goes, so the model reads what they read.
        // The one exception: a loop round that runs on its own sends the task
        // and the previous round, not every round so far (a week of hourly
        // rounds would otherwise be the whole context). Round one's question
        // and everything the user typed always ride. A message the user types
        // into a loop thread sends all of it.
        let latestLoopRound = loopRound ? turns.compactMap(\.loopRound).max() : nil
        // A question whose answer failed (an error, or nothing came back) is
        // sent marked as such, with the error the user saw. Unmarked, the model
        // reads a run of questions nobody answered and answers all of them
        // under the next "hi".
        var unanswered: [UUID: String] = [:]
        for i in turns.indices.dropLast() where turns[i].role == "user" {
            let next = turns[i + 1]
            guard next.role == "assistant", next.id != answerID else { continue }
            if next.isError || next.streaming
                || next.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                unanswered[turns[i].id] = next.isError ? next.text : ""
            }
        }
        // Newest first and lazy: the walk below stops at the budget, so a long
        // thread's older turns are never filtered (the trim copies each answer).
        // An error card is carried by its question's mark; an empty bubble
        // shows nothing.
        let wirable = turns.reversed().lazy.filter { turn in
            if turn.id == answerID { return false }
            // A link line to a sub-thread is for the user to open; the model
            // has the task list.
            if turn.threadLink != nil, !turn.threadReport { return false }
            if let round = turn.loopRound, let latest = latestLoopRound,
               round < latest - 1, !(round == 1 && turn.role == "user") {
                return false
            }
            if turn.role == "assistant" {
                let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if body.isEmpty || turn.isError || turn.streaming { return false }
            }
            return true
        }
        var kept: [Turn] = []
        var used = 0
        for turn in wirable {
            // Admit the newest turn unconditionally; after that, stop once adding the
            // next-older turn would blow the budget (older history just drops off).
            if !kept.isEmpty && used + turn.text.count > wireContextCharBudget { break }
            used += turn.text.count
            kept.append(turn)
        }
        kept.reverse()
        // The budget cut can land between a question and its answer, leaving an
        // assistant turn first, which Anthropic rejects (the conversation must
        // open with a user turn). Those turns go as a note on the user's next
        // message (below) instead.
        if !kept.contains(where: { $0.role == "user" }) { kept = [] }

        // Each user message carries its send time (`sentTimeStance` tells the
        // model how to read it). The stamp is absolute, so an old turn's wire
        // text never changes and the cached prefix still matches. Turns saved
        // before `sentAt` existed get one note on the first of them instead.
        var notedUndated = false
        var messages: [ChatMessage] = []
        // What the previous answer ran: the next round needs the paths and exit
        // codes, which the reply itself rarely repeats. It goes on the following
        // user message, not inside the assistant's text — placed there, the model
        // copied the trail lines into its new answers.
        var pendingTrail: [String] = []
        // Messages Notchi sent on its own since the last user message. They go
        // on the next user message too: as assistant turns they would merge
        // into the answer before them, or be dropped at the head of the thread.
        // An answer ahead of the first user message (its question fell before
        // the sitting) goes the same way: it cannot open the conversation.
        var pendingProactive: [String] = []
        var seenUser = false
        let lastUserID = kept.last(where: { $0.role == "user" })?.id
        for turn in kept {
            // Reactions the user put on this message go on the next user
            // message, like the other harness notes. They ask for no reply.
            defer {
                for r in turn.userReactions {
                    let whose = turn.role == "user" ? "their own message" : "your message"
                    pendingProactive.append("[Harness note, not from the user: the user reacted \(r.emoji) to "
                        + "\(whose) (ref \(turn.ref(segment: r.segment))): \"\(r.excerpt)\"]")
                }
            }
            var text = turn.text
            // A line the app wrote into the thread itself (a guide, an
            // announcement, a feedback receipt): the user saw it.
            if turn.isLocal {
                let whose = turn.role == "user" ? "as an example of the user's message" : "in your voice"
                pendingProactive.append("[Harness note, not from the user: the app showed the user this line "
                    + "\(whose): \"\(turn.text)\"]")
                continue
            }
            if turn.role == "assistant", turn.proactive {
                let when = turn.sentAt.map { " at " + stampFormatter.string(from: $0) } ?? ""
                pendingProactive.append("[Harness note, not from the user: you wrote to the user on your own\(when), "
                    + "unprompted: \"\(turn.text)\" The message below may be their reply to it.]")
                continue
            }
            if turn.role == "assistant", !seenUser {
                let when = turn.sentAt.map { " at " + stampFormatter.string(from: $0) } ?? ""
                pendingProactive.append("[Harness note, not from the user: your last message before this one, "
                    + "sent\(when): \"\(turn.text)\" The message below may be their reply to it.]")
                continue
            }
            // A background report reaches the model in full only in the round
            // that answers it. After that the user knows only that answer, so
            // later rounds get a pointer instead of the output: on 2026-12-09
            // replies named things from task output the user never saw
            // (a second cart item, "Stripe 会话"), and read as jumps.
            if turn.role == "user", turn.hidesUserBubble, turn.id != lastUserID,
               let stub = Self.backgroundReportStub(turn.text) {
                text = stub
            }
            if turn.role == "user" {
                seenUser = true
                if let failure = unanswered[turn.id] {
                    text += failure.isEmpty
                        ? "\n[Harness note: this message got no answer.]"
                        : "\n[Harness note: your answer to this message failed; the user saw: \"\(failure)\"]"
                }
            }
            if turn.role == "assistant" {
                pendingTrail = turn.toolTrail
            }
            if turn.role == "user", let note = imageLocationNote(turn.imageFiles) { text += note }
            if turn.role == "user" {
                if let sent = turn.sentAt {
                    text = "[sent \(stampFormatter.string(from: sent)), ref \(turn.ref)]\n" + text
                } else if !notedUndated {
                    notedUndated = true
                    text = "[sent earlier; time not recorded, ref \(turn.ref)]\n" + text
                } else {
                    text = "[ref \(turn.ref)]\n" + text
                }
                if !pendingTrail.isEmpty {
                    text = "[Harness note, not from the user: tools you ran for your previous answer. "
                        + "Do not repeat these lines in your reply.]\n"
                        + pendingTrail.joined(separator: "\n") + "\n\n" + text
                    pendingTrail = []
                }
                if !pendingProactive.isEmpty {
                    text = pendingProactive.joined(separator: "\n") + "\n\n" + text
                    pendingProactive = []
                }
            }
            // Pictures saved with ⌘↵ go with the text they were saved with.
            // A sent question's pictures reach the model through the round
            // that answered it (`threadImages`), so only saved-only turns carry
            // theirs here.
            let images = turn.role == "user" && turn.savedOnly
                ? savedOnlyWireImages(turn.imageFiles) : []
            if let last = messages.last, last.role == turn.role {
                messages[messages.count - 1] = ChatMessage(
                    role: turn.role, content: last.content + "\n\n" + text,
                    images: last.images + images)
            } else {
                messages.append(ChatMessage(role: turn.role, content: text, images: images))
            }
        }
        let keptFrom = kept.first.flatMap { first in turns.firstIndex(where: { $0.id == first.id }) }
            ?? turns.count
        return (messages, keptFrom)
    }

    /// The wire text of a background report (`reportTaskInMainThread`, a
    /// failed loop round) once the round that answered it is over; nil for any
    /// other hidden turn, which keeps its text.
    nonisolated static func backgroundReportStub(_ text: String) -> String? {
        guard text.hasPrefix("[Not from the user.") else { return nil }
        let title = text.split(separator: "\"", maxSplits: 2, omittingEmptySubsequences: false)
            .dropFirst().first.map(String.init) ?? ""
        let what: String
        if text.contains("round failed") {
            what = "a round of the loop \"\(title)\" failed"
        } else if text.contains("ended without a result") {
            what = "the background task \"\(title)\" ended without a result"
        } else {
            what = "the background task \"\(title)\" finished and sent you its output"
        }
        return "[Harness note, not from the user: here \(what). The user never saw that output; they saw only "
            + "your reply that follows, so what is not in that reply is unknown to them. Talk with them from "
            + "what they have seen; read_task on that task returns the output if you need a detail from it.]"
    }

    /// The exchanges this round did not send, one archive row per dated
    /// question, so `search_history` can still reach them. Undated turns have
    /// no time to file them under and are left out.
    nonisolated static func offWireExchanges(_ turns: ArraySlice<Turn>) -> [HistoryItem] {
        var rows: [HistoryItem] = []
        var i = turns.startIndex
        while i < turns.endIndex {
            let turn = turns[i]
            i += 1
            guard turn.role == "user", !turn.isLocal, let sent = turn.sentAt else { continue }
            var answer = ""
            if i < turns.endIndex, turns[i].role == "assistant", !turns[i].isError {
                answer = turns[i].text
            }
            rows.append(HistoryItem(q: turn.text, a: answer, t: sent))
        }
        return rows
    }

    /// The stored JPEGs of a ⌘↵ turn, ready for the wire. A file that is gone
    /// is skipped.
    private nonisolated static func savedOnlyWireImages(_ files: [String]) -> [ChatImage] {
        files.compactMap { name in
            (try? Data(contentsOf: historyImageURL(name))).map {
                ChatImage(base64: $0.base64EncodedString(), mediaType: "image/jpeg")
            }
        }
    }


    /// The `[sent …]` stamp. Fixed locale, same shape as `SearchHistoryTool`'s
    /// rows, so the model reads one date format everywhere.
    private static let sentStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd (EEE) HH:mm"
        return f
    }()

    /// Automatically resumes the active conversation right after the user
    /// connects an app from an in-chat `ConnectorInviteCard` and its MCP tools
    /// have finished loading.
    func continueAfterConnectorConnected(_ connector: MCPConnector) {
        guard !LicenseLock.isLocked, !showSettings, !showWhatsNew,
              !turns.isEmpty, !turns.contains(where: \.streaming) else { return }
        let savedDraft = text
        text = "I just connected \(connector.title). Please continue and complete my previous request using \(connector.title) now."
        submit(hideUserBubble: true)
        if !savedDraft.isEmpty {
            text = savedDraft
        }
        if open { requestInputFocus() }
    }

    func submit(hideUserBubble: Bool = false) {
        if LicenseLock.isLocked { return }
        // Unified threads: whether a NEW thread started by this round joins the
        // main thread. Only a line typed into the panel's own prompt does, with
        // or without a selection carried in from the app the user came from — a
        // prompt shortcut, a detached window, Force Touch and /loop keep threads
        // of their own. Read before the line below clears
        // `fromPromptShortcut` and before `nextSubmitSurface` is consumed.
        let mainThreadOverride = nextSubmitMainThread
        nextSubmitMainThread = nil
        let isRegenerate = nextSubmitIsRegenerate
        nextSubmitIsRegenerate = false
        let joinsMainThread = unifiedThreadsEnabled
            && (mainThreadOverride ?? (!hideUserBubble && !fromPromptShortcut
                                       && nextSubmitSurface == nil
                                       && nextSubmitLoopRound == nil))
        // A line the user actually typed ends the shortcut's one-shot character —
        // from here the thread is an ordinary conversation, so the follow-up input
        // goes back to being a full field instead of a collapsed button.
        if !hideUserBubble { fromPromptShortcut = false }
        // Whether this round may end as a bare note (see `settleFiledNoteRound`):
        // a line typed on the panel's idle prompt, with no image, that is not a
        // regenerate, a /loop round, a prompt shortcut or a detached window.
        let noteMayStandAlone = turns.isEmpty && !hideUserBubble && !isRegenerate
            && nextSubmitSurface == nil && nextSubmitLoopRound == nil
            && askComposeImages.isEmpty
        // Which part of the app this round came from, for nono's usage rows. A
        // detached round names itself; otherwise it is a shortcut still in its
        // one-shot form, or a typed question. Taken here, before any early
        // return, so a value set for this submit can never leak into the next.
        let nonoContext = NoNoRequestContext(
            surface: nextSubmitSurface
                ?? (fromPromptShortcut ? NoNoRequestContext.shortcut : NoNoRequestContext.ask))
        nextSubmitSurface = nil
        // Prompt-shortcut / OCR / Force Touch rounds stay silent and never
        // post desktop notifications.
        let quietShortcut = nonoContext.surface == NoNoRequestContext.shortcut
            || nonoContext.surface == NoNoRequestContext.forceTouch
        let loopRound = nextSubmitLoopRound
        nextSubmitLoopRound = nil
        let taskRound = nextSubmitTaskRound
        nextSubmitTaskRound = false
        // The one thing that differs between kinds of round: who authorizes a
        // send from this Mac (`EgressGate`). The user, when the round answers a
        // line they entered just now; otherwise the grant its thread was
        // started with. Any other kind of round, including one added later, is
        // held to the grant. Tools and the step record are the same for all.
        let userPresent = !hideUserBubble && !taskRound && loopRound == nil
        let taskTitle = nextSubmitTaskTitle
        nextSubmitTaskTitle = nil
        let keepThreadID = nextSubmitKeepThreadID
        nextSubmitKeepThreadID = false
        let replay = nextSubmitReplay
        nextSubmitReplay = []
        let loopID = loopRound == nil ? nil : nextSubmitLoopID
        nextSubmitLoopID = nil
        var q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pastedImages = askComposeImages
        if q.isEmpty {
            guard !pastedImages.isEmpty else { return }
            q = Self.agentImageOnlyPrompt(count: pastedImages.count)
        }
        if let quote = activeReplyQuote {
            q = Self.replyEnvelope(line: q, quote: quote)
            replyTarget = nil
        }
        // Messages' send tone for a line that actually goes out — not for a
        // regenerate re-running the same question, or a /loop round.
        // A queued ⌘↵ line already played it when it was queued.
        if !isRegenerate, loopRound == nil, !taskRound, !quietShortcut { MessageTone.play(MessageTone.sent) }
        // A follow-up on an agent thread whose CLI session is still resumable
        // goes back to the AGENT, not the chat model: the result view is the
        // run's conversation, so Enter there means "next instruction". Only
        // when the session is gone (no handle on record / engine uninstalled)
        // does the line fall through to the chat model, report as context.
        if agentThreadContinuation != nil {
            text = ""
            askComposeImages = []
            continueAgentThread(prompt: q, images: pastedImages)
            return
        }
        // The guide's thread takes no typed line until the guide ends.
        if guideLocksInput { return }
        // The next question on the main thread ends the unified threads guide:
        // the invitation unanswered, or the guide left from its thread. It also
        // closes the reactions guide's invitation, left unanswered.
        if unifiedIntro != nil, joinsMainThread { unifiedIntro = nil }
        if featureNudge != nil, featureNudge?.threadID == nil, joinsMainThread { featureNudge = nil }
        if welcomeGuide != nil, joinsMainThread { welcomeGuide = nil }
        if autoRetire != nil, joinsMainThread { autoRetire = nil }
        // Clear any prior error state — this attempt replaces it (XII-85).
        askError = nil
        // One-shot regenerate-with-model override (XII-135): build a service pinned
        // to the picked model for THIS turn only, without touching the saved
        // default. Consumed + cleared here. `regenModel` is stamped onto the answer
        // turn below so the result shows which model produced it.
        let overrideModel = regenOverrideModel
        let overrideProvider = regenOverrideProvider
        let overrideIsSavedPin = self.overrideIsSavedPin
        regenOverrideModel = nil
        regenOverrideProvider = nil
        self.overrideIsSavedPin = false
        // A prompt shortcut can pin a backend other than the selected one, so the
        // override builds against ITS provider.
        let pinnedProvider = overrideProvider ?? APIKeyStore.selectedProvider
        let overrideService: AIService? = overrideModel.flatMap { m in
            // Build the explicitly selected backend even if its credentials have
            // since disappeared. The resulting request will surface that setup
            // error instead of falling back to an unrelated default provider.
            return AppDelegate.makeService(provider: pinnedProvider,
                                           apiKey: APIKeyStore.keyOrEmpty(for: pinnedProvider),
                                           model: m)
        }
        // The provider this round actually streams from — the pin only counts once
        // its service exists. Everything provider-scoped below (tool registry, tool
        // support, recents) follows the service, never the setting behind it.
        let runProvider = overrideService == nil ? APIKeyStore.selectedProvider : pinnedProvider
        // This ask "uses" the model it will stream from — feed the chip menu's
        // recents (the one-shot regenerate override counts as the model used).
        let askProvider = runProvider
        // The model this round streams from, resolved once: the recents below and
        // the tool set further down both have to name the same one.
        let runModel = overrideModel
            ?? APIKeyStore.effectiveModel(for: askProvider)
            ?? askProvider.defaultModel
        if !(overrideIsSavedPin && overrideService != nil) {
            AskModelMRU.record(provider: askProvider, model: runModel)
        }
        text = ""
        askComposeImages = []
        showHistory = false
        highlightedHistoryIndex = nil

        // Unified threads: a line typed on the idle prompt continues the main
        // thread. Its turns come back on screen and this round is a follow-up on
        // its row. A main thread with a round still streaming is reattached first,
        // the same as opening its pending row. No main-thread row (never started,
        // or deleted from Recent): the round below starts one.
        if turns.isEmpty, joinsMainThread, mainThreadOverride == nil,
           let main = history.first(where: { $0.mainThread && $0.source == .ask }) {
            if let round = inFlightRounds.last(where: { $0.threadID == main.id }) {
                attachInFlightRound(round)
            } else if !main.pending {
                // From the idle prompt with the peek showing, the thread opens
                // with the pull's motion (see `beginSubmitReveal`). Read before
                // the thread lands in `turns`.
                // The top-right card opens straight on its full-height
                // thread page, without the reveal.
                let reveals = threadPullAvailable && !(activeDisplay.map(isCornerDisplay) ?? false)
                turns = main.conversation
                threadHistoryID = main.id
                threadImages = activeModelSupportsVision ? Self.parkedImages(for: main) : nil
                if reveals { beginSubmitReveal(threadID: main.id) }
            }
        }

        // A first question starts a fresh thread: give it a new history id so it
        // becomes its own recent row. A follow-up keeps the existing id, so the
        // whole conversation stays one row, updated in place. Captured before the
        // append below empties this out — clipboard injection keys off it too
        // (only a first turn pulls in the clipboard).
        let firstTurn = turns.isEmpty
        // …except a regenerate that emptied the main thread, which keeps its id
        // so its row is replaced in place (see `nextSubmitMainThread`).
        if firstTurn && mainThreadOverride != true && !keepThreadID {
            threadHistoryID = UUID()
        }
        // Submitting never touches the pin. A follow-up keeps the pin the user set
        // to read the thread (asking on doesn't fold it), and a first question keeps
        // the pin set on the idle prompt — the only way one can be armed here, since
        // `newChat` / `fullClose` both clear it as they empty `turns`. Dropping it on
        // a first turn would fold the panel on leave exactly when the answer arrives.

        // Sub-thread running a background task with open steering: a typed
        // follow-up without new images steers the active task in place instead
        // of spawning a second queued round. Insert the new user bubble directly
        // ahead of the single active assistant turn so only one Thinking row
        // ever sits at the bottom of the thread.
        if !firstTurn, !taskRound, loopRound == nil, !hideUserBubble, pastedImages.isEmpty,
           isTaskRunning(threadHistoryID),
           steerInboxes[threadHistoryID] != nil,
           let activeRound = inFlightRounds.last(where: { $0.threadID == threadHistoryID }) {
            var steerTurn = Turn(role: "user", text: q, hidesUserBubble: false)
            steerTurn.fromTelegram = nonoContext.surface == NoNoRequestContext.telegram
            steerTurn.fromSignal = nonoContext.surface == NoNoRequestContext.signal
            steerTurn.sentAt = Date()
            if steer(threadID: threadHistoryID, text: q, tag: 0, hasOwnBubble: true) {
                let activeID = activeRound.answerID
                MessageArrivalPacer.shared.markArrived(steerTurn.id, role: .user)
                if let ai = turns.firstIndex(where: { $0.id == activeID }) {
                    turns.insert(steerTurn, at: ai)
                } else {
                    turns.append(steerTurn)
                }
                if let ri = inFlightRounds.firstIndex(where: { $0.answerID == activeID }) {
                    if let ai = inFlightRounds[ri].thread.firstIndex(where: { $0.id == activeID }) {
                        inFlightRounds[ri].thread.insert(steerTurn, at: ai)
                    } else {
                        inFlightRounds[ri].thread.append(steerTurn)
                    }
                    detachedThreadStores[threadHistoryID]?.turns = inFlightRounds[ri].thread
                }
                let previousActivity = turns.first(where: { $0.id == activeID })?.toolActivity
                let previousOrb = turns.first(where: { $0.id == activeID })?.thinkingOrbState ?? .composing
                let notedLabel = L("agent.activity.notedAdjusting")
                markRoundProgress(for: activeID)
                setThinkingActivity(notedLabel, orb: .composing, for: activeID)
                let threadToRestore = threadHistoryID
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard let self,
                          self.inFlightRounds.contains(where: { $0.answerID == activeID && $0.threadID == threadToRestore }),
                          self.turns.first(where: { $0.id == activeID })?.toolActivity == notedLabel
                    else { return }
                    self.setThinkingActivity(previousActivity, orb: previousOrb, for: activeID)
                }
                return
            }
        }

        // Never queue behind an earlier streaming round on the same thread:
        // stop any in-flight round on this thread immediately (settling partial
        // text if any, or dropping its empty assistant slot) so the new message
        // sends right away.
        if !firstTurn {
            let earlier = inFlightRounds
                .filter { $0.threadID == threadHistoryID }
                .map(\.answerID)
            for id in earlier {
                stopAnswer(answerID: id, dropUserBubbleIfEmpty: false)
            }
        }

        // Append this question and an empty assistant turn it'll stream into. On a
        // first question `turns` is empty (fresh thread); on a follow-up the prior
        // turns are already here, so the new pair just extends the conversation.
        var questionTurn = Turn(role: "user", text: q,
                                hidesUserBubble: hideUserBubble)
        questionTurn.loopRound = loopRound
        questionTurn.loopID = loopID
        questionTurn.fromTelegram = nonoContext.surface == NoNoRequestContext.telegram
        questionTurn.fromSignal = nonoContext.surface == NoNoRequestContext.signal
        questionTurn.sentAt = Date()
        if !pastedImages.isEmpty { questionTurn.usedClipboard = true }
        // Held so the deferred image encode below can find this exact turn again —
        // by id, never by index, since the thread on screen may have moved on (a new
        // chat, a reopened row) by the time the JPEG lands.
        let questionID = questionTurn.id
        let answerID = UUID()
        var answerTurn = Turn(id: answerID, role: "assistant", text: "", streaming: true)
        answerTurn.loopRound = loopRound
        answerTurn.loopID = loopID
        // A /loop round lands its bubbles without the reply tone, like its first.
        if loopRound != nil || taskRound { BubblePacer.shared.silence(answerID) }
        // Stamp the one-shot regenerate model (XII-135) so the answer shows which
        // model produced it; rides into the saved snapshot below.
        answerTurn.regenModel = overrideModel
        // One mutation to `turns` instead of separate appends + clipboard flag
        // write so SwiftUI diffs the thread once on Enter.
        // Hold the assistant's "Thinking…" bubble for a brief IM beat when a
        // visible user bubble was just sent, so the question lands first and
        // Notchi's reply rises underneath it instead of both jumping together.
        let staggerAnswer = !hideUserBubble && loopRound == nil && !taskRound
        let flyingUser: MessageArrivalPacer.FlyingUserMessage? = (!hideUserBubble && pastedImages.isEmpty)
            ? .init(id: questionID, text: questionTurn.displayText, isAgent: questionTurn.isAgent,
                    savedOnly: questionTurn.savedOnly)
            : nil
        MessageArrivalPacer.shared.recordExchange(
            questionID: hideUserBubble ? nil : questionID,
            answerID: answerID,
            staggerAnswer: staggerAnswer,
            flyingUser: flyingUser)
        turns.append(contentsOf: [questionTurn, answerTurn])
        if !hideUserBubble, loopRound == nil, !taskRound {
            let previous = turns.dropLast(2)
                .last(where: { $0.role == "assistant" && !$0.isError })?.text ?? ""
            requestReaction(to: q, previous: previous, questionID: questionID, answerID: answerID)
        }

        // The history sent to the model: built off the main thread inside
        // `roundTask` so pressing Enter never stalls walking a long thread or
        // reading/base64-encoding saved-only images from disk.
        let wireThreadID = threadHistoryID
        let onMainThread = isMainThread(wireThreadID)
        let parkedImages = (!firstTurn && pastedImages.isEmpty)
            ? threadImages.flatMap { $0.threadID == wireThreadID ? $0.images : nil } : nil
        let computeWireSuffix: @MainActor () -> String = { [weak self] in
            var suffix = ""
            if loopRound == nil, !taskRound, onMainThread {
                suffix = self?.taskIndexSuffix() ?? ""
            }
            if let loopRound {
                let loop = loopID.flatMap { ChatLoopManager.shared.loop(for: $0) }
                suffix = LoopInterval.wireSuffix(
                    minutes: loop?.intervalMinutes ?? LoopInterval.lastMinutes,
                    round: loopRound, endsAt: loop?.endsAt,
                    weekdaysOnly: loop?.weekdaysOnly ?? false,
                    pageSlug: loop?.pageSlug,
                    rules: loop?.rules ?? [])
            }
            if taskRound { suffix = Self.taskRoundWireSuffix + Self.taskRequestNote(wireThreadID) }
            return suffix
        }
        let buildWireAsync: @MainActor ([Turn]) async -> (messages: [ChatMessage], offWire: [HistoryItem]) = { turnsIn in
            let suffix = computeWireSuffix()
            return await Task.detached(priority: .userInitiated) {
                var wireTurns = turnsIn
                if let loopID {
                    wireTurns.removeAll { turn in
                        turn.loopRound != nil
                            && (turn.loopID ?? wireThreadID) != loopID
                    }
                }
                let wire = Self.wireContext(from: wireTurns, excluding: answerID,
                                            loopRound: loopRound != nil)
                var context: [ChatMessage] = wire.messages
                let offWire = Self.offWireExchanges(wireTurns[..<wire.keptFrom])
                if !suffix.isEmpty, let last = context.last, last.role == "user" {
                    var message = ChatMessage(role: last.role, content: last.content + suffix)
                    message.images = last.images
                    context[context.count - 1] = message
                }
                if let parkedImages, let firstUser = context.firstIndex(where: { $0.role == "user" }) {
                    context[firstUser].images = parkedImages + context[firstUser].images
                }
                return (context, offWire)
            }.value
        }

        // Explicitly pasted images attach to the newest wire message. The encoded
        // set is also parked on the thread so follow-ups still see every image.
        // The agent harness sends them as image parts, so image rounds keep tools.
        let pendingVisionImages = pastedImages
        // Fresh thinking word for this answer's pre-stream wait, rotating slowly
        // while we wait so a long search/compose round doesn't freeze on one word.
        // Light the thinking dots for this round (cleared on the first token or when
        // the round ends) — they ride beside the notch even if the panel folds away.
        let initialActivity = Self.initialSearchTopic(for: q).map { _ in
            (label: L("agent.activity.planningSearch"), orb: OrbState.searching)
        }
        thinking = true
        thinkingAnswerID = answerID
        startThinkingWordRotation(for: q, answerID: answerID)
        if let initialActivity {
            setThinkingActivity(initialActivity.label, orb: initialActivity.orb)
        }
        mode = .load

        // The task owns a value-type snapshot of the thread it's answering, plus
        // the thread id captured here. Backing out (`newChat`) or closing the panel
        // (`fullClose`) only detaches the screen — the task keeps streaming into
        // its snapshot and persists the finished round to Recent, so an in-flight
        // round is never lost. The snapshot is also what gets saved, so whatever
        // `turns` shows by completion time (a new chat, a reopened history item,
        // nothing at all) can never leak into this thread's history row.
        let threadID = threadHistoryID
        let seedThread = turns

        // A first question parks a placeholder row in Recent right now, so leaving
        // the conversation mid-answer (collapse / newChat / close) shows the
        // question with a three-dot "answering…" marker instead of an empty list
        // that only fills in once the answer finishes. Follow-ups stream into the
        // row their first turn already created. The same-id row is replaced in
        // place by `persistThread` on completion, or removed by `settlePending` if
        // the round yields nothing.
        if firstTurn { parkPending(threadID: threadID, question: q, mainThread: joinsMainThread) }

        // Written now, cleared when the round's task ends. A process killed
        // mid-round (reinstall, crash, quit) leaves it behind, and the next
        // launch runs the question again (`resumeInterruptedAskRounds`).
        if loopRound == nil {
            let journalTitle = taskRound
                ? (taskTitle ?? history.first(where: { $0.id == threadID })?.title)
                : nil
            AskRoundJournal.write(.init(answerID: answerID, questionID: questionID,
                                        threadID: threadID, question: q,
                                        hidesUserBubble: hideUserBubble,
                                        startedAt: Date(),
                                        isTask: taskRound,
                                        title: journalTitle))
        }

        // Sent from the top-right card: its answer comes back to the card
        // (`unfoldCardForReply`) when the card folded meanwhile.
        if loopRound == nil, !taskRound, open, let shown = activeDisplay, isCornerDisplay(shown) {
            cardSends[threadID, default: 0] += 1
            if replyOnly { leaveReplyMode() }
        }

        // A round still streaming on this screen keeps going: the follow-up is a
        // second question, not a replacement for the first.
        let roundTask = Task { [weak self] in
            guard let self else { return }
            // Count this round in flight for the resting notch's background
            // indicator, and park its live mirror for reattach-on-open; the
            // defer pairs the teardown with every way out of this task —
            // finish, error, and supersede-cancel alike.
            self.roundsInFlight += 1
            if loopRound == nil { self.nonLoopRoundsInFlight += 1 }
            // A round starting from idle owns the busy ear's phase from scratch.
            if self.inFlightRounds.isEmpty { self.backgroundWriting = false }
            self.inFlightRounds.append(
                InFlightRound(answerID: answerID, threadID: threadID, thread: seedThread))
            defer {
                self.roundsInFlight -= 1
                if loopRound == nil { self.nonLoopRoundsInFlight -= 1 }
                self.answerTasks[answerID] = nil
                self.inFlightRounds.removeAll { $0.answerID == answerID }
                AskRoundJournal.clear(answerID)
                self.touchMainThreadPeek(threadID)
                self.drainStayQueue()
                self.compactRoundTasks[threadID] = nil
                // Don't let the last round's tool label / write phase outlive
                // it on the collapsed notch's busy ear.
                if self.inFlightRounds.isEmpty {
                    self.backgroundActivity = nil
                    self.backgroundOrb = .composing
                    self.backgroundWriting = false
                }
                // A question can't normally outlive its round (cancellation and the
                // timeout both resolve it), but never strand a card on screen — or a
                // parked continuation — if one somehow does.
                for q in self.pendingUserQuestions where q.answerID == answerID {
                    self.resolveUserQuestion(q.id, with: .failure(CancellationError()))
                }
            }
            let roundSeed = seedThread
            let builtWire = await buildWireAsync(roundSeed)
            var context: [ChatMessage] = builtWire.messages
            let roundOffWire = builtWire.offWire
            var imageAttached = parkedImages != nil
                || !pendingVisionImages.isEmpty
                || context.contains(where: { !$0.images.isEmpty })
            // The deferred vision encode (see `pendingVisionImages` above): produce
            // the wire bytes off the main actor, then attach them to the outgoing
            // context — nothing reads `context` until the stream starts below, so
            // the suspension is invisible beyond the thinking dots it happens under.
            // The same bytes are parked in the image store, so the row this round
            // settles into keeps the picture it was asked about.
            var savedImageFiles: [String] = []
            if !pendingVisionImages.isEmpty {
                let jpegs = await Task.detached(priority: .userInitiated) {
                    pendingVisionImages.compactMap { Self.encodeJPEGForVision($0) }
                }.value
                let encoded = jpegs.map {
                    ChatImage(base64: $0.base64EncodedString(), mediaType: "image/jpeg")
                }
                if !encoded.isEmpty {
                    context[context.count - 1].images += encoded
                    self.threadImages = (threadID: threadID, images: encoded)
                    savedImageFiles = await Task.detached(priority: .utility) {
                        jpegs.compactMap { Self.storeHistoryImage($0) }
                    }.value
                    // Where the image now lives, so "save that image to my
                    // Downloads" is a copy the model can make.
                    if let note = Self.imageLocationNote(savedImageFiles) {
                        let last = context[context.count - 1]
                        context[context.count - 1] = ChatMessage(role: last.role, content: last.content + note,
                                                                 images: last.images)
                    }
                    if let i = self.turns.firstIndex(where: { $0.id == questionID }) {
                        self.turns[i].imageFiles = savedImageFiles
                    }
                }
            }
            var thread = roundSeed
            // …and on the snapshot that actually gets persisted — `seedThread` was
            // captured before the encode finished, so it still has the bare question.
            if !savedImageFiles.isEmpty,
               let i = thread.firstIndex(where: { $0.id == questionID }) {
                thread[i].imageFiles = savedImageFiles
            }
            // Hoisted out of `do` so the error `catch` can read whatever streamed
            // before the failure — a mid-stream drop that already produced text must
            // persist that partial round, not discard it (see the catch below).
            var acc = ""
            // Set when the harness ended this round because the line was filed as
            // a note and nothing else was said (`endsRound` below).
            var filedNote = false
            var touchedPageURLs: [String] = []
            // Throttle + pacing state for the streamed-text sink below. Providers
            // deliver deltas far faster than the display refreshes (some near
            // per-character) and in uneven bursts (a stall, then a slab), and
            // every write to `turns` re-evaluates NotchBody's whole tree (via
            // `ConversationStore`) and re-parses the growing tail's markdown — so
            // the per-chunk work is limited to accumulating into `acc`, and one
            // shared flush loop reveals the text at most ~30 times a second AND
            // at a smoothed rate: a burst is smeared across up to `paceMaxLag`
            // seconds instead of slamming in as one frame's slab.
            // Hoisted with `acc` so the catch paths can settle the throttle (a
            // trailing scheduled flush must never overwrite their final text).
            var pendingFlush: DispatchWorkItem? = nil
            var lastFlushAt: TimeInterval = 0
            var streamSettled = false
            // Pacing: how many characters of `acc` the UI currently shows, plus
            // the fractional remainder the integer step leaves behind each tick.
            var released = 0
            var releaseBudget: Double = 0
            // The service for THIS turn: a one-shot regenerate override (XII-135)
            // wins, else the main service. The title goes to it too.
            let askService: AIService = overrideService ?? self.ai
            do {
                // Push the PACED prefix of what's accumulated into the model/UI —
                // the one place the streamed text performs @Published writes.
                // Shared by the plain and agent paths so the snapshot threading,
                // first-chunk mode-flip, and on-screen guard live in exactly one
                // place. Main-actor (the task inherits it), so it can mutate the
                // task-local `acc`/`thread` and touch UI directly. `[weak self]`
                // mirrors the task; on a detached round `self` is gone and the
                // closure is a no-op.
                let flushInterval: TimeInterval = 1.0 / 30.0
                // The reveal rate self-regulates around one invariant: the display
                // never trails what has arrived by more than `paceMaxLag` seconds
                // (rate = backlog / maxLag, floored at `paceMinRate` so a trickle
                // still types along). Small bursts get smeared into a calm walk;
                // a giant slab still clears quickly — just smoothly.
                let paceMaxLag: TimeInterval = 1.2
                let paceMinRate: Double = 40   // characters per second
                // How long the close-out below is allowed to take. Short enough
                // that the settled footer reads as arriving WITH the last words,
                // long enough that a big remaining backlog still ramps out instead
                // of landing as one frame's slab — the very thing the pacing above
                // exists to prevent.
                let drainWindow: TimeInterval = 0.25
                // Non-nil once arrival has finished: the flat characters-per-second
                // that empties whatever is still buffered within `drainWindow`,
                // computed ONCE at that moment (see the close-out below). While it
                // is nil the live rate law above applies.
                //
                // Why the live law must not keep running past the end of the
                // stream: `rate = backlog / paceMaxLag` is derived from an
                // invariant about a LIVE stream — "the display never trails what
                // has arrived by more than 1.2s". Once nothing more is arriving
                // there is nothing left to smooth against, and the law decays
                // exponentially (τ = paceMaxLag) into the `paceMinRate` floor, so
                // the tail crawls exactly where the reader has already caught up:
                // a 240-character backlog took ~3s to finish, a short answer paid
                // 40 c/s all the way out. Nothing downstream can settle until it
                // does — `streaming` (and with it the answer's footer) flips only
                // after this drains — so that crawl was read as the footer lagging
                // the answer.
                var closeOutRate: Double? = nil
                var flushChunks: @MainActor () -> Void = {}
                flushChunks = { [weak self] in
                    guard let self, !streamSettled else { return }
                    pendingFlush?.cancel()
                    pendingFlush = nil
                    let now = ProcessInfo.processInfo.systemUptime
                    // First tick (lastFlushAt == 0) counts as one interval, so the
                    // very first characters paint immediately — time-to-first-paint
                    // is untouched by pacing.
                    let dt = lastFlushAt == 0 ? flushInterval : min(now - lastFlushAt, 0.25)
                    lastFlushAt = now
                    let backlog = acc.count - released
                    if backlog > 0 {
                        // Closing out (arrival done) → the flat rate fixed at that
                        // moment; still streaming → the live self-regulating law.
                        let rate = closeOutRate
                            ?? max(paceMinRate, Double(backlog) / paceMaxLag)
                        releaseBudget += rate * dt
                        let step = min(backlog, Int(releaseBudget))
                        if step > 0 {
                            releaseBudget -= Double(step)
                            released += step
                        }
                    }
                    var shown = released >= acc.count ? acc : String(acc.prefix(released))
                    if loopRound != nil { shown = LoopInterval.hidingDoneMarker(shown) }
                    if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        thread[i].text = shown
                    }
                    // Keep the reattach mirror current, so an open mid-stream
                    // restores everything revealed so far, not a stale snapshot.
                    self.syncInFlight(answerID, thread)
                    // The on-screen turn must still be live: a stop (Esc) settles
                    // it synchronously while this task is still being cancelled,
                    // and a trailing scheduled flush must not grow a turn the
                    // user already froze (what they saw at stop is what persists).
                    if self.isOnScreen(answerID: answerID),
                       self.turns.first(where: { $0.id == answerID })?.streaming == true {
                        // First real token ends the pre-stream wait: freeze the
                        // rotating thinking word (the dots/word fade out now anyway).
                        // Freeze ONLY — a full stop would also clear the tool
                        // activity, and a tool can still be running under this very
                        // text (a preface before a search): its line must survive.
                        self.freezeThinkingWord(for: answerID)
                        // First chunk: flip to the result view so the answer appears
                        // to grow in place out of the thinking state.
                        if self.mode == .load { self.mode = .result }
                        // The first flush publishes, so the page swaps the thinking
                        // state for the answer; later ones redraw only the answer.
                        let following = self.liveAnswer.id == answerID
                        self.liveAnswer.set(id: answerID, text: shown)
                        if following {
                            self.conversation.silently { self.updateAnswer(id: answerID, text: shown) }
                        } else {
                            self.updateAnswer(id: answerID, text: shown)
                        }
                    }
                    // Keep draining: while revealed text still trails what has
                    // arrived, the loop schedules its own next tick — a stall in
                    // ARRIVALS must not stall the reveal (the old throttle only
                    // ticked when chunks landed, which is exactly what let a
                    // burst's slab sit until the next burst).
                    if released < acc.count, pendingFlush == nil {
                        let work = DispatchWorkItem { MainActor.assumeIsolated { flushChunks() } }
                        pendingFlush = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + flushInterval, execute: work)
                    }
                }
                // The per-chunk sink: accumulate, then tick now if the throttle
                // window has passed (the first chunk always has — `lastFlushAt`
                // starts at 0 — so time-to-first-paint is untouched), else make
                // sure ONE trailing tick is scheduled for the window's end; from
                // there the flush loop keeps itself alive until drained.
                let appendChunk: @MainActor (String) -> Void = { [weak self] piece in
                    guard let self else { return }
                    // The answer's first text plays the reply sound — once per
                    // round, and not for a /loop round or an off-screen external
                    // channel round (Telegram/Signal already notify there).
                    if acc.isEmpty, loopRound == nil, !taskRound, !quietShortcut,
                       !nonoContext.isExternalChannel || self.isPresented(answerID: answerID) {
                        MessageTone.play(MessageTone.received)
                    }
                    acc += piece
                    self.markRoundProgress(for: answerID)
                    // First real text for this round ends the thinking phase — clear the
                    // dots even if the panel folded away (the round is detached but still
                    // ours). Idempotent: only the round that owns the flag clears it.
                    self.endThinking(for: answerID)
                    // Mark the write phase for the collapsed busy ear — guarded
                    // so it publishes once per round, never per chunk.
                    if !self.backgroundWriting { self.backgroundWriting = true }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastFlushAt >= flushInterval {
                        flushChunks()
                    } else if pendingFlush == nil {
                        let work = DispatchWorkItem { MainActor.assumeIsolated { flushChunks() } }
                        pendingFlush = work
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + (flushInterval - (now - lastFlushAt)),
                            execute: work)
                    }
                }

                // Agent path when the backend can drive tools AND there are tools to
                // offer; otherwise the plain single-shot stream. The harness reads
                // tool calls, runs them, and threads the results back over several
                // turns — but to the UI it's the same growing answer. Any provider
                // that can't do tools, or a turn with an empty registry, falls
                // straight back to the existing behavior: nothing about plain Q&A
                // changes.
                // The standard tool set, plus the tools that can't live in
                // `ToolRegistry.standard(for:)` because they need the live model:
                //  · `ask_user` — its suspension is owned by the model
                //    (`awaitUserChoice`), keyed to THIS round's answer turn so the
                //    question card renders under the answer it interrupts;
                //  · `manage_app_settings` — reads the live model-backed preferences
                //    and reuses this round's question card as its mandatory write
                //    confirmation gate;
                //  · `search_history` — reads the archive off `history`, which is
                //    main-actor state on this object;
                //  · `create_note` / `create_reminder` — the second write surface,
                //    filing their Recent row through the model that owns `history`;
                //  · `run_shell` — a command `ShellRisk` flags waits on this
                //    round's question card;
                //  · `manage_loop` — starts loops through `ChatLoopManager`, after
                //    a Confirm on this round's question card.
                // `ToolCatalog` then folds them into grouped tools and holds the
                // rarely needed ones behind `load_tools`.
                var agentTools = ToolRegistry.standard(for: runProvider).tools
                agentTools.append(ManageAppSettingsTool { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return try await self.handleAppSettingsRequest(answerID: answerID,
                                                                   request: request)
                })
                if runProvider != .nono {
                    agentTools.append(AskUserTool { [weak self] question, options in
                        guard let self else { throw CancellationError() }
                        return try await self.awaitUserChoice(answerID: answerID,
                                                              question: question,
                                                              options: options)
                    })
                }
                agentTools.append(CreateNoteTool { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return await self.handleCaptureRequest(answerID: answerID,
                                                           request: request)
                })
                agentTools.append(CreateReminderTool { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return await self.handleCaptureRequest(answerID: answerID,
                                                           request: request)
                })
                agentTools.append(CreateEventTool { [weak self] request in
                    guard let self else { throw CancellationError() }
                    return await self.handleCaptureRequest(answerID: answerID,
                                                           request: request)
                })
                agentTools.append(CurrentContextTool(supportsVision: activeModelSupportsVision))
                if ClipboardHistory.available { agentTools.append(ClipboardHistoryTool()) }
                agentTools.append(ListFilesTool())
                agentTools.append(ReadFileTool())
                agentTools.append(FindFilesTool())
                agentTools.append(GrepFilesTool())
                // Changing files goes with the shell: off where the shell is.
                if ChatSwitch.runCommands {
                    agentTools.append(WriteFileTool())
                    agentTools.append(EditFileTool())
                }
                if UserMemory.shared.enabled {
                    agentTools.append(MemoryListTool())
                    agentTools.append(MemoryReadTool())
                    agentTools.append(MemoryWriteTool { [weak self] file, content in
                        guard let self else { return "Error: the conversation closed." }
                        return await self.handleMemoryWrite(answerID: answerID, file: file, content: content)
                    })
                    agentTools.append(MemoryDeleteTool())
                }
                agentTools.append(ManageReminderTool(
                    mark: { [weak self] link in
                        await self?.markReminderChange(answerID: answerID, link: link)
                    }))
                agentTools.append(ManageEventTool())
                if ChatSwitch.runCommands {
                    agentTools.append(ScheduleActionTool { [weak self] command, minutes in
                        guard let self else { throw CancellationError() }
                        return try await self.scheduleAction(answerID: answerID, command: command, minutes: minutes)
                    })
                }
                if runProvider == .nono || NoNoAccount.shared.hasToken {
                    agentTools.append(AccountUsageTool { [weak self] in
                        await self?.accountUsageReport() ?? "Unavailable."
                    })
                }
                agentTools.append(RecentProjectsTool { await MainActor.run { AgentFolderMRU.entries } })
                agentTools.append(TravelTimeTool())
                agentTools.append(WeatherTool())
                agentTools.append(TelegramChannelTool())
                agentTools.append(NotchiSourceTool())
                agentTools.append(WiFiStatusTool())
                agentTools.append(RecentSongsTool())
                agentTools.append(CopyToClipboardTool { [weak self] in
                    await self?.rebaselineClipboardAfterInAppWrite()
                    await self?.markCaptureLine(.copied, answerID: answerID)
                })
                agentTools.append(SendMessageTool())
                agentTools.append(TextAgentTool { [weak self] in
                    guard let self else { return false }
                    return (try? await self.awaitMessagesAccess(answerID: answerID)) ?? false
                })
                agentTools.append(ReadPhotosTool())
                agentTools.append(OCRTool())
                agentTools.append(EditNoteTool())
                // Read-only: the user's Calendar, Reminders and notes.
                agentTools.append(ReadCalendarTool())
                agentTools.append(ReadRemindersTool())
                agentTools.append(ReadNotesTool())
                // A loop round never starts or re-times loops itself; it can only
                // report its stop condition met with `LoopInterval.doneMarker`,
                // which pauses the loop.
                if loopRound == nil {
                    // Background tasks, offered to every round but a task's own
                    // and a loop's, so the tool list stays the same from one
                    // question to the next. A task never starts tasks.
                    if !taskRound {
                        agentTools.append(StartTaskTool { [weak self] title, brief, taskID in
                            guard let self else { throw CancellationError() }
                            return try await MainActor.run {
                                try self.startTask(title: title, brief: brief, continuing: taskID,
                                                   fromAnswerID: answerID, fromThreadID: threadID)
                            }
                        })
                        agentTools.append(MessageTaskTool { [weak self] taskID, message in
                            guard let self else { throw CancellationError() }
                            return try await MainActor.run {
                                try self.messageTask(taskID, message: message)
                            }
                        })
                        agentTools.append(StopTaskTool { [weak self] taskID in
                            guard let self else { throw CancellationError() }
                            return try await MainActor.run { try self.stopTask(taskID) }
                        })
                        agentTools.append(ReadTaskTool { [weak self] taskID in
                            guard let self else { throw CancellationError() }
                            return try await MainActor.run {
                                try self.readTask(taskID, askedIn: answerID)
                            }
                        })
                        agentTools.append(ReactToMessageTool { [weak self] ref, emoji in
                            guard let self else { return "Not added: the conversation is gone." }
                            return await MainActor.run {
                                self.reactFromModel(ref: ref, emoji: emoji, answerID: answerID, threadID: threadID)
                            }
                        })
                        agentTools.append(QuestionAfterAnswerTool { [weak self] questions in
                            guard let self else { return "Not sent: the conversation is gone." }
                            return await MainActor.run {
                                self.pendingRoundQuestions[answerID, default: []] += questions
                                return "Queued. The user gets these as their own message right after "
                                    + "your answer; do not repeat them in it."
                            }
                        })
                    } else {
                        // A task's own line into the main conversation, sent
                        // on its judgment, plus its live milestone proposal.
                        agentTools.append(TellUserTool(tell: { [weak self] message, interrupt in
                            guard let self else { throw CancellationError() }
                            return await MainActor.run {
                                self.postTaskUpdate(threadID: threadID, text: message, interrupt: interrupt)
                            }
                        }, threadID: threadID))
                        agentTools.append(ProposalTool(threadID: threadID))
                    }
                    agentTools.append(ManageLoopTool { [weak self] request in
                        guard let self else { throw CancellationError() }
                        return try await self.handleLoopRequest(answerID: answerID,
                                                                threadID: threadID,
                                                                request: request)
                    })
                }
                let boundPageSlug = loopID.flatMap { ChatLoopManager.shared.loop(for: $0)?.pageSlug }
                agentTools.append(PageTool(
                    isLoopRound: loopRound != nil,
                    boundLoopSlug: boundPageSlug,
                    mayWritePublic: { slug in
                        userPresent || PageThreads.thread(for: slug) == threadID
                    },
                    onTouch: { slug, title, url, created in
                        await MainActor.run {
                            if created { PageThreads.remember(slug, thread: threadID) }
                            let urlString = url.absoluteString
                            if !touchedPageURLs.contains(urlString) {
                                touchedPageURLs.append(urlString)
                            }
                            if let loopID {
                                ChatLoopManager.shared.bindPage(loopID: loopID, slug: slug, title: title)
                            }
                        }
                    }
                ))
                // A flagged command's card reaches Telegram too, as inline buttons
                // (`TelegramBridge.ask`).
                if ChatSwitch.runCommands {
                    agentTools.append(RunShellTool { [weak self] command in
                        guard let self else { throw CancellationError() }
                        return try await self.confirmShellCommand(answerID: answerID,
                                                                  command: command)
                    })
                    agentTools.append(WaitJobTool())
                }
                agentTools.append(PlaceImageTool())
                agentTools.append(SearchHistoryTool { [weak self] query in
                    // A round whose model went away has no archive to read; an empty
                    // digest renders as "nothing recorded", which is honest.
                    guard let self else { return .empty }
                    return await MainActor.run { self.searchArchive(query, offWire: roundOffWire) }
                })
                // Notchi's own email address (`NotchiMailbox`): always registered when
                // signed in so the agent can claim or enable it inline via a
                // confirmation card and use it immediately in the same turn.
                if let mailboxTool = await self.makeMailboxTool(answerID: answerID, userPresent: userPresent) {
                    agentTools.append(mailboxTool)
                }
                // Last, so the list before it is the same with or without an
                // account.
                if CloudMachineAccount.isAvailable {
                    let egress = EgressContext(threadID: threadID, unattended: !userPresent)
                    agentTools.append(CloudMachineTool(egress: egress))
                    // This thread's own record, for a site that asks for the
                    // session that did the work. Every round has it.
                    agentTools.append(ExportThreadTool(
                        context: egress, userWords: userPresent ? q : nil,
                        origin: userPresent ? .typed : loopRound != nil ? .scheduled
                            : taskRound ? .handedOff : .resumed))
                    // Logins and keys for the cloud browser, typed on a card
                    // and handed to the model as references only.
                    agentTools.append(CredentialsTool { [weak self] site, fields in
                        guard let self else { throw CancellationError() }
                        return try await self.requestCredential(answerID: answerID, site: site, fields: fields)
                    })
                }
                // The connectors' MCP tools come last, so the built-in prefix of
                // the list stays the same with or without them. All of them
                // wait behind `load_tools`, which names the apps only.
                await MCPHub.shared.reloadIfChangedAsync()
                // A task, or a thread that used an app before, waits for the
                // connectors it may need before the list is built. A plain
                // question does not wait.
                let threadServers = ThreadApps.servers(threadID)
                if taskRound {
                    await MCPHub.shared.awaitStarting(nil, timeout: Self.connectorReadyWait)
                } else if !threadServers.isEmpty {
                    await MCPHub.shared.awaitStarting(threadServers, timeout: Self.connectorReadyWait)
                }
                let unavailableApps = MCPHub.shared.unavailable(taskRound ? nil : threadServers)
                let mcpTools = MCPHub.shared.agentTools()
                // Built-in tools of a connected app (`sheets_patch`) are on the
                // wire from the first turn, not behind `load_tools`: a task
                // resumed after an update had loaded the app before they
                // existed and never saw them (2026-12-03).
                agentTools += mcpTools + SheetTools.companions(for: mcpTools)
                let mcpHeld = Set(mcpTools.map(\.name))
                let connectedApps = MCPHub.connectedApps(mcpTools)
                // Apps this thread loaded in earlier rounds come with all their
                // current tools from the first turn, so a resumed task sees a
                // tool added since without loading the app again.
                let threadAppTools = ThreadApps.loadout(thread: threadID, mcpTools: mcpTools)
                // Every provider starts a run with the same list, so a prompt
                // cache that matches on a prefix keeps matching from one
                // question to the next.
                // Simple mode (custom endpoint): short prompt, recent messages
                // only, and web search plus the file tools. write_file and
                // edit_file are in `agentTools` only while runCommands is on.
                let simple = runProvider == .custom && CustomProvider.simpleMode
                    && overrideModel == nil
                let registry = simple
                    ? ToolRegistry(agentTools.filter { CustomProvider.simpleTools.contains($0.name) })
                    : ToolRegistry(ToolCatalog.assemble(agentTools),
                                   deferring: ToolCatalog.deferredNames.union(mcpHeld),
                                   apps: connectedApps,
                                   preload: threadAppTools.preload,
                                   onLoad: threadAppTools.record)
                // Prompt stances match the tools a run starts with; a loaded
                // tool's stance comes back in the `load_tools` result.
                // Non-tool backends advertise none.
                let advertised: Set<String> =
                    (runProvider.supportsTools && !registry.isEmpty)
                    ? registry.advertisedNames : []
                let memories: String? = (!UserMemory.shared.enabled || UserMemory.shared.entries.isEmpty)
                    ? nil : await UserMemory.shared.loadPromptList()
                let system = simple
                    ? CustomProvider.simpleSystemPrompt(customInstructions: customInstructions,
                                                        tools: advertised)
                    : notchSystemPromptDated(customInstructions: customInstructions,
                                                    memories: memories,
                                                    provider: runProvider,
                                                    advertisedTools: advertised)
                        + Self.unavailableAppsNote(unavailableApps)
                // An upgraded model still gets the tool harness below (search
                // etc.), so the override rides both paths.
                if let agent = askService as? AgentCapableService,
                   runProvider.supportsTools,
                   !registry.isEmpty {
                    // `forceSearchOnChangingFacts` stays off for Nono: its upstream
                    // (Darkbloom) cannot serve a forced `tool_choice`. See the flag.
                    var harness = AgentHarness(service: agent, registry: registry)
                    harness.requestContext = nonoContext
                    // Every round records its steps, for `export_thread`.
                    harness.trajectoryThread = threadID
                    // A loop round is its own session: its export starts here,
                    // not at the loop's first round (make.fun refused every
                    // bounty opened after 2026-12-03 03:57 for that).
                    // A loop round the app quit during runs again at launch
                    // with the same number: it continues its session, with the
                    // steps it already took replayed, as a resumed task does.
                    let sessionKey = loopRound.map {
                        ThreadTrajectory.loopSessionKey(loopID: loopID ?? threadID, round: $0)
                    }
                    let resumesSession = sessionKey.map {
                        ThreadTrajectory.shared.isOpenSession(thread: threadID, key: $0)
                    } ?? false
                    harness.trajectorySessionStart = loopRound != nil && !resumesSession
                    harness.trajectorySessionKey = sessionKey
                    var runReplay = replay
                    if resumesSession {
                        runReplay = ThreadTrajectory.shared.resumeReplay(thread: threadID)
                        var note = runReplay.isEmpty
                            ? "\(ThreadTrajectory.resumePrefix): check existing files or progress before continuing so you don't duplicate completed work.]"
                            : "\(ThreadTrajectory.resumePrefix): the steps this round already took follow. Continue from the last one; a step marked \"No result recorded\" may or may not have taken effect.]"
                        if let digest = ThreadTrajectory.shared.resumeDigest(thread: threadID) {
                            note += "\n\n" + digest
                        }
                        if let last = context.last, last.role == "user" {
                            context[context.count - 1] = ChatMessage(role: last.role, content: note + "\n\n" + last.content,
                                                                     images: last.images)
                        }
                        LoopLog.write("round \(loopRound ?? 0) resumed its session with \(runReplay.count / 2) steps")
                    }
                    // A reply that ends the round is checked for work it says
                    // is done or is starting (`AgentHarness.replyIntent`).
                    harness.checkService = askService
                    // A round that reports a task's result is backed by the
                    // task's calls; read when the check runs, after
                    // `taskReportRounds` names this answer.
                    harness.backingCalls = { [weak self] in
                        guard let task = self?.taskReportRounds[answerID] else { return [] }
                        return TaskResources.shared.done(task)
                    }
                    harness.hasRunningWork = { [weak self] in
                        self?.taskRuns.keys.contains { $0 != threadID } ?? false
                    }
                    harness.trajectoryPrivate = [memories, customInstructions].compactMap { $0 }
                    // Telegram and Signal show nothing until the first message
                    // arrives: a short first line runs beside the first step.
                    if !taskRound,
                       nonoContext.surface == NoNoRequestContext.telegram
                        || nonoContext.surface == NoNoRequestContext.signal {
                        harness.ackService = askService
                    }
                    if taskRound {
                        TaskProposals.shared.resetStats(threadID)
                        harness.timeBudget = Self.taskTimeBudget
                        // Routine tool steps stay fast on "low"; opening
                        // planning, diverged replanning, and forced closing
                        // turns step up to "medium".
                        harness.reasoningEffort = "low"
                        harness.reasoningEffortForTurn = { iteration, forceNoTools in
                            if forceNoTools || iteration == 0 { return "medium" }
                            if iteration <= 2 && !TaskProposals.shared.hasProposal(threadID) { return "medium" }
                            if TaskProposals.shared.hasDiverged(threadID) { return "medium" }
                            return "low"
                        }
                        harness.roundNote = { [weak self] completed in
                            TaskProposals.shared.recordStep(threadID, completed)
                            return self?.taskRoundFacts(threadID)
                        }
                    } else if onMainThread {
                        // Task reports that reach the user while this round works
                        // reach the model after its next tool step. On 2026-12-02
                        // 16:04 a task said the sheet was done, and ten seconds
                        // later this round told the user it was still being rewritten.
                        let roundStarted = Date()
                        let given = ReportsGiven()
                        harness.roundNote = { [weak self] completed in
                            guard let self else { return nil }
                            let notes = [self.claimOverlapNote(completed, except: threadID),
                                         self.reportsArrived(in: threadID, since: roundStarted, given: given)]
                                .compactMap { $0 }
                            return notes.isEmpty ? nil : notes.joined()
                        }
                    }
                    // A main-thread round stays short, so the main thread is
                    // free for the user's next line: work past a few steps
                    // goes to a background task (`start_task`).
                    if onMainThread, loopRound == nil, !taskRound {
                        harness.maxIterations = Self.mainRoundStepCap
                        harness.capWarning = Self.mainRoundCapWarning
                        harness.lastToolTurnTools = [StartTaskTool.toolName]
                    }
                    // A line from the idle prompt that the model only filed as a
                    // note ends here: no second model turn for a reply that would
                    // just say it was saved.
                    harness.endsRound = { completed in
                        guard noteMayStandAlone,
                              acc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              !completed.isEmpty,
                              completed.allSatisfy({
                                  $0.capability == "create_note" && !$0.isError
                                      && $0.result.hasPrefix("Saved.")
                              })
                        else { return false }
                        filedNote = true
                        return true
                    }
                    // Messages sent to this thread while it works (Telegram or
                    // in-app steer) reach the model after the next tool round.
                    // External messages without their own bubble are appended to
                    // this round's question so the saved thread keeps them.
                    harness.pendingInput = { [weak self] in
                        guard let self, let notes = self.takeSteeredNotes(threadID: threadID) else { return [] }
                        let merged = notes.filter { !$0.hasOwnBubble }.map(\.text)
                        if !merged.isEmpty,
                           let a = thread.firstIndex(where: { $0.id == answerID }), a > 0,
                           thread[a - 1].role == "user" {
                            let questionID = thread[a - 1].id
                            thread[a - 1].text = Self.appendingToLine(thread[a - 1].text, merged)
                            self.syncInFlight(answerID, thread)
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == questionID }) {
                                self.turns[i].text = thread[a - 1].text
                            }
                        }
                        self.markRoundProgress(for: answerID)
                        return notes.map(\.text)
                    }
                    let agentMessages = (simple ? Self.simpleWire(context) : context).map {
                        AgentMessage(kind: .text(role: $0.role, text: $0.content), images: $0.images)
                    } + (simple ? [] : runReplay)
                    try await harness.run(
                        system: system,
                        messages: agentMessages,
                        onText: appendChunk,
                        onActivity: { [weak self] label, orb in
                            guard let self else { return }
                            // Raw reasoning can arrive before the model finishes
                            // opening its search tool. The locally known search
                            // topic is more useful, so keep it until a concrete
                            // tool label, visible text, or terminal state replaces
                            // it; never regress to generic "Thinking…" first.
                            if label == L("agent.activity.thinking"),
                               let initialLabel = initialActivity?.label,
                               let i = thread.firstIndex(where: { $0.id == answerID }),
                               thread[i].toolActivity == initialLabel {
                                return
                            }
                            // Every round feeds the background slot, on screen
                            // or detached — the collapsed notch's busy ear shows
                            // the same live line the panel would ("Searching the
                            // web…", "Reading github.com…"). This must sit BEFORE
                            // the isOnScreen gate: a detached round is exactly
                            // the one the resting notch is reporting on.
                            self.backgroundActivity = label
                            self.backgroundOrb = label == nil ? .composing : orb
                            // The detached thread mirror needs the same live state:
                            // its header and answer wait row must say Search / Read /
                            // Calculate rather than falling back to a hard-coded verb.
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                let changed = thread[i].toolActivity != label
                                thread[i].toolActivity = label
                                thread[i].thinkingOrbState = label == nil
                                    ? (Self.taskStyle(for: q)?.orb ?? .composing)
                                    : orb
                                if changed && label != nil && label != L("agent.activity.thinking") {
                                    thread[i].lastProgressAt = Date()
                                }
                                self.syncInFlight(answerID, thread)
                            }
                            // The activity line only shows on a still-on-screen
                            // round; a detached harness silently ignores it.
                            if self.isOnScreen(answerID: answerID) {
                                if self.mode == .load { self.mode = .result }
                                self.updateActivity(id: answerID, label: label, orb: orb)
                            }
                        },
                        onSources: { [weak self] roundSources in
                            guard let self else { return }
                            self.markRoundProgress(for: answerID)
                            if !roundSources.isEmpty {
                            }
                            // Accumulate sources across rounds onto the snapshot
                            // (so they persist with the thread) and, when on screen,
                            // the live turn (so the badge appears). Deduped by URL.
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].sources = Self.mergedSources(thread[i].sources, roundSources)
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID) {
                                self.appendSources(id: answerID, roundSources)
                            }
                        },
                        onModel: { [weak self] ran in
                            guard let self else { return }
                            // Stamp the concrete model on both the persisted snapshot
                            // and the on-screen turn, mirroring `onSources`, so the
                            // footer shows which model actually replied.
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].answerModel = ran
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                self.turns[i].answerModel = ran
                            }
                        },
                        onReasoning: { [weak self] full in
                            guard let self else { return }
                            self.markRoundProgress(for: answerID)
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].reasoning = full
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                self.turns[i].reasoning = full
                            }
                        },
                        onLinks: { [weak self] links in
                            guard let self else { return }
                            let shared = links.map(\.absoluteString)
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].sharedLinks += shared
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                self.turns[i].sharedLinks += shared
                            }
                        },
                        onTools: { [weak self] calls in
                            guard let self else { return }
                            self.markRoundProgress(for: answerID)
                            let folders = calls.compactMap(ToolTrail.folder(of:))
                            func adding(_ new: [String], to old: [String]) -> [String] {
                                new.reduce(into: old) { if !$0.contains($1) { $0.append($1) } }
                            }
                            // The previous answer's trail: commands it marked as
                            // the form that worked stay marked when run again.
                            let priorWorked: [String] = {
                                guard let i = thread.firstIndex(where: { $0.id == answerID }) else { return [] }
                                return thread[..<i].last { $0.role == "assistant" && !$0.toolTrail.isEmpty }?.toolTrail ?? []
                            }()
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].toolTrail = ToolTrail.merge(thread[i].toolTrail, calls, priorWorked: priorWorked)
                                thread[i].folders = adding(folders, to: thread[i].folders)
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                self.turns[i].toolTrail = ToolTrail.merge(self.turns[i].toolTrail, calls, priorWorked: priorWorked)
                                self.turns[i].folders = adding(folders, to: self.turns[i].folders)
                            }
                        },
                        onRetract: { count in
                            guard count > 0, acc.count >= count else { return }
                            acc.removeLast(count)
                            released = min(released, acc.count)
                            flushChunks()
                        },
                        onLead: { [weak self] lead in
                            guard let self else { return }
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].lead = lead
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID),
                               let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                self.turns[i].lead = lead
                            }
                        })
                } else {
                    // A regenerate override (XII-135) streams from its pinned
                    // service; everything else uses the main model.
                    let service = askService
                    // Stamp the model that answered, so the reply footer shows it. The
                    // harness path does this via `onModel`; this plain-stream path
                    // (Codex and other non-tool turns) otherwise left the footer blank.
                    let ranModel = overrideModel
                        ?? APIKeyStore.effectiveModel(for: runProvider)
                        ?? runProvider.defaultModel
                    if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        thread[i].answerModel = ranModel
                        self.syncInFlight(answerID, thread)
                    }
                    if self.isOnScreen(answerID: answerID),
                       let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                        self.turns[i].answerModel = ranModel
                    }
                    let wire = simple ? Self.simpleWire(context) : context
                    let events = await NoNoRequestContext.$current.withValue(nonoContext) {
                        service.streamEvents(system: system, messages: wire)
                    }
                    // No tools are advertised on this path, but a thread whose
                    // earlier turns ran tools still leads some models (DeepSeek)
                    // to write a call as `<｜DSML｜…>` text. Hide it here as the
                    // harness does; there is no tool to run it with.
                    var markupFilter = ToolMarkupFilter()
                    for try await event in events {
                        if Task.isCancelled { return }
                        switch event {
                        case .text(let chunk):
                            let visible = markupFilter.feed(chunk)
                            if !visible.isEmpty { appendChunk(visible) }
                        case .reasoning(let piece):
                            guard !piece.isEmpty else { continue }
                            let prior = thread.first(where: { $0.id == answerID })?.reasoning ?? ""
                            let acc = prior + piece
                            if let i = thread.firstIndex(where: { $0.id == answerID }) {
                                thread[i].reasoning = acc
                                self.syncInFlight(answerID, thread)
                            }
                            if self.isOnScreen(answerID: answerID) {
                                if let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                                    self.turns[i].reasoning = acc
                                }
                                if self.mode == .load { self.mode = .result }
                            }
                        }
                    }
                    if let tail = markupFilter.flush(), !tail.isEmpty { appendChunk(tail) }
                    if runProvider == .grokCode,
                       let salvaged = GrokCLIService.consumeSalvagedAnswer(),
                       salvaged != acc {
                        acc = salvaged
                        released = salvaged.count
                        if let i = thread.firstIndex(where: { $0.id == answerID }) {
                            thread[i].text = salvaged
                        }
                        if self.isOnScreen(answerID: answerID),
                           let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                            self.turns[i].text = salvaged
                        }
                    }
                    // The pages the reply wrote on lines of their own become
                    // cards once they are found open, as on the harness path.
                    let written = Array(LinkLine.urls(in: acc).prefix(LinkCheck.maxPerAnswer))
                    let opened = written.isEmpty ? [] : await LinkCheck.opened(written)
                    if !opened.isEmpty {
                        let shared = opened.map(\.absoluteString)
                        if let i = thread.firstIndex(where: { $0.id == answerID }) {
                            thread[i].sharedLinks += shared
                            self.syncInFlight(answerID, thread)
                        }
                        if self.isOnScreen(answerID: answerID),
                           let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                            self.turns[i].sharedLinks += shared
                        }
                    }
                }
                if Task.isCancelled { return }
                if filedNote {
                    pendingFlush?.cancel()
                    streamSettled = true
                    self.settleFiledNoteRound(answerID: answerID, threadID: threadID)
                    return
                }
                // Arrival is over. Switch the throttle to close-out: one flat rate,
                // fixed here, that empties whatever is still buffered in
                // `drainWindow` — a short linear ramp instead of the live law's
                // long exponential tail (see `closeOutRate`). The floor still
                // applies so a couple of trailing characters don't crawl.
                closeOutRate = max(paceMinRate,
                                   Double(acc.count - released) / drainWindow)
                // Let that close-out finish walking what's still buffered before
                // settling, so the tail ramps out instead of snapping in. Bounded
                // twice over: the flat rate empties the backlog in `drainWindow`,
                // and a hard deadline covers any stall.
                // Cancellation (Esc / superseded) breaks out — the catch paths
                // settle instantly, and what the user saw at stop is what persists.
                let drainDeadline = ProcessInfo.processInfo.systemUptime + 3
                while released < acc.count, !Task.isCancelled,
                      ProcessInfo.processInfo.systemUptime < drainDeadline {
                    try? await Task.sleep(nanoseconds: 33_000_000)
                }
                if Task.isCancelled { return }
                // A loop round can end its own loop: the model writes the done
                // marker at the end of its answer. The marker never reaches the
                // record.
                let loopDone = loopRound != nil && acc.contains(LoopInterval.doneMarker)
                if loopDone {
                    acc = acc.replacingOccurrences(of: LoopInterval.doneMarker, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let loopSilent = loopRound != nil && acc.contains(LoopInterval.silentMarker)
                if loopSilent {
                    acc = acc.replacingOccurrences(of: LoopInterval.silentMarker, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if loopSilent && acc.isEmpty && !loopDone {
                    pendingFlush?.cancel()
                    streamSettled = true
                    self.stopThinkingWordRotation(for: answerID)
                    self.endThinking(for: answerID)
                    if self.isOnScreen(answerID: answerID),
                       let ansIdx = self.turns.firstIndex(where: { $0.id == answerID }) {
                        self.turns.remove(at: ansIdx)
                        if ansIdx > 0, self.turns[ansIdx - 1].role == "user",
                           self.turns[ansIdx - 1].loopRound == loopRound {
                            self.turns.remove(at: ansIdx - 1)
                        }
                    }
                    self.markFinished(id: answerID)
                    ChatLoopManager.shared.roundFinished(
                        threadID: threadID, loopID: loopID, loopRound: loopRound,
                        failed: false, quietly: true, done: false, answer: "")
                    return
                }
                // Any Notchi page this round created/updated/appended is always
                // attached as a clickable link card even if the model forgot to
                // paste its URL in the prose ("已写进报告").
                if !touchedPageURLs.isEmpty {
                    let trimmedAcc = acc.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedAcc.isEmpty {
                        for pageURL in touchedPageURLs where !acc.localizedCaseInsensitiveContains(pageURL) {
                            acc += "\n\n" + pageURL
                        }
                    }
                    if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        for pageURL in touchedPageURLs where !thread[i].sharedLinks.contains(pageURL) {
                            thread[i].sharedLinks.append(pageURL)
                        }
                    }
                    if self.isOnScreen(answerID: answerID),
                       let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                        for pageURL in touchedPageURLs where !self.turns[i].sharedLinks.contains(pageURL) {
                            self.turns[i].sharedLinks.append(pageURL)
                        }
                    }
                }
                // The model answered with a reaction only: the round keeps no
                // answer turn.
                if loopRound == nil, self.reactedRounds.contains(answerID),
                   acc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pendingFlush?.cancel()
                    streamSettled = true
                    self.stopThinkingWordRotation(for: answerID)
                    self.endThinking(for: answerID)
                    self.markFinished(id: answerID)
                    if let i = thread.firstIndex(where: { $0.id == answerID }) { thread[i].streaming = false }
                    thread = self.rebased(thread, answerID: answerID, threadID: threadID)
                    thread.removeAll { $0.id == answerID }
                    if self.isOnScreen(answerID: answerID),
                       let i = self.turns.firstIndex(where: { $0.id == answerID }) {
                        self.turns.remove(at: i)
                    }
                    self.persistThread(thread, threadID: threadID, answer: "", answerID: answerID,
                                       service: askService)
                    _ = self.takeCardSend(threadID)
                    ChatLoopManager.shared.roundFinished(
                        threadID: threadID, loopID: loopID, loopRound: loopRound,
                        failed: false, done: false, answer: "")
                    return
                }
                // Final flush: the terminal writes below must see the complete
                // text (pieces may still be buffered inside the throttle window,
                // or left by the drain deadline), and settling the flag keeps a
                // trailing scheduled flush from firing after them.
                released = acc.count
                flushChunks()
                streamSettled = true
                self.stopThinkingWordRotation(for: answerID)
                self.endThinking(for: answerID)
                if let i = thread.firstIndex(where: { $0.id == answerID }) {
                    thread[i].streaming = false
                    if thread[i].sentAt == nil { thread[i].sentAt = Date() }
                }
                // Captured BEFORE persist: whether this round finished detached —
                // the user walked away while it streamed, so the panel folded back
                // to the resting notch (the three dots). When so, fire a native
                // banner so the finished answer doesn't just quietly go out.
                let walkedAway = !self.isPresented(answerID: answerID)
                self.markFinished(id: answerID)   // no-op when detached
                thread = self.rebased(thread, answerID: answerID, threadID: threadID)
                self.persistThread(thread, threadID: threadID, answer: acc, answerID: answerID,
                                   service: askService)
                if walkedAway { thread.prepareCards(for: answerID) }
                // Telegram and Signal get this answer from `syncChannels`, if
                // and only if it is a line of the main thread.
                if self.suggestFollowUpEnabled, loopRound == nil, !taskRound,
                   !acc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.predictNextQuestion(for: thread, answerID: answerID, answeredBy: askService)
                }
                if loopRound == nil, !taskRound, !walkedAway {
                    self.judgeCardPin(for: thread, answerID: answerID, threadID: threadID, answeredBy: askService)
                }
                if loopRound == nil, !taskRound, threadID != self.copyThreadID,
                   let asked = thread.last(where: { $0.role == "user" && !$0.isLocal }),
                   !asked.hidesUserBubble {
                    // The user's message right after one Notchi sent on its
                    // own is their answer to it (`ProactiveEngine.outcomes`).
                    if let at = thread.lastIndex(where: { $0.id == asked.id }),
                       let before = thread[..<at].last(where: { $0.role != "user" }),
                       before.proactive {
                        ProactiveEngine.shared.noteReply(to: before.text, reply: asked.text)
                    }
                }
                // A loop round's banner is the loop's own (`ChatLoopManager`).
                // External channels (Telegram, Signal, …) notify in their own
                // channel, never on the desktop.
                let fromCard = self.takeCardSend(threadID)
                if walkedAway, loopRound == nil, !taskRound, !quietShortcut, !nonoContext.isExternalChannel {
                    if fromCard {
                        let cardTurn = thread.first(where: { $0.id == answerID })
                        if !self.unfoldCardForReply(
                            threadID: threadID, live: false,
                            bubbles: self.replyBubbles(
                                text: acc, sources: cardTurn?.sources ?? [],
                                question: q, shared: cardTurn?.sharedLinks ?? [])) {
                            self.notifyAnswerReady(threadID: threadID, question: q, answer: acc)
                        }
                    } else {
                        self.notifyAnswerReady(threadID: threadID, question: q, answer: acc)
                    }
                }
                // The round's session ends once its answer is on disk, so a
                // quit before the loop records the round does not run it again
                // (`ChatLoopManager.fire` reads `sessionState`).
                if loopRound != nil {
                    let ended = acc
                    self.saveHistoryNow {
                        ThreadTrajectory.shared.recordEnd(thread: threadID, answer: ended)
                    }
                }
                ChatLoopManager.shared.roundFinished(
                    threadID: threadID, loopID: loopID, loopRound: loopRound,
                    failed: !loopDone
                        && acc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    done: loopDone,
                    answer: acc)
            } catch is CancellationError {
                // superseded by a newer round on the same screen; nothing to persist
                pendingFlush?.cancel()
                streamSettled = true
                // A task cancelled some other way than `stop_task` is not
                // running any more either.
                if self.taskRuns[threadID]?.answerID == answerID {
                    self.taskRuns[threadID] = nil
                    _ = self.closeSteering(threadID: threadID)
                }
                // Stopped from Telegram (`stopTelegramRound`): keep what was
                // written, marked interrupted, as the panel's own stop does.
                if self.stoppedRounds.remove(threadID) != nil {
                    self.stopThinkingWordRotation(for: answerID)
                    self.endThinking(for: answerID)
                    if acc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.settlePending(threadID)
                    } else if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        thread[i].text = acc
                        thread[i].streaming = false
                        thread[i].toolActivity = nil
                        thread[i].interrupted = true
                        if thread[i].sentAt == nil { thread[i].sentAt = Date() }
                        thread = self.rebased(thread, answerID: answerID, threadID: threadID)
                        self.persistThread(thread, threadID: threadID, answer: acc,
                                           answerID: answerID, service: askService)
                    }
                }
                // A superseded loop round still ends: the loop waits from here.
                ChatLoopManager.shared.roundFinished(threadID: threadID, loopID: loopID,
                                                     loopRound: loopRound,
                                                     failed: false, quietly: true)
            } catch {
                if Task.isCancelled { return }
                // Settle the throttle before the terminal writes below: they own
                // the final text (partial + interrupted suffix, or the error
                // reason), and a trailing scheduled flush firing after them would
                // overwrite it with the bare partial.
                pendingFlush?.cancel()
                streamSettled = true
                self.stopThinkingWordRotation(for: answerID)
                self.endThinking(for: answerID)
                let partial = acc.trimmingCharacters(in: .whitespacesAndNewlines)
                if !partial.isEmpty {
                    // A mid-stream drop *after* the first chunk: we already have a real
                    // partial answer. Persist it to Recent exactly like a completed
                    // round — crucially this runs whether or not the thread is still on
                    // screen, so backing out / closing mid-answer over a flaky network
                    // no longer makes the question vanish from Recent. Settle the
                    // snapshot's streaming flag and tag the saved answer as interrupted,
                    // in both the assistant turn and the answer field so the reopened
                    // thread and the collapsed row agree.
                    let saved = acc + L("error.interrupted")
                    if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        thread[i].text = saved
                        thread[i].streaming = false
                        thread[i].interrupted = true
                        if thread[i].sentAt == nil { thread[i].sentAt = Date() }
                    }
                    let walkedAway = !self.isPresented(answerID: answerID)
                    thread = self.rebased(thread, answerID: answerID, threadID: threadID)
                    self.persistThread(thread, threadID: threadID, answer: saved, answerID: answerID,
                                       service: askService)
                    ChatLoopManager.shared.roundFinished(threadID: threadID, loopID: loopID,
                                                         loopRound: loopRound, failed: false,
                                                         answer: saved)
                    // Only touch the screen when this round still owns it.
                    if self.isOnScreen(answerID: answerID) {
                        self.updateAnswer(id: answerID, text: saved)
                        self.markFinished(id: answerID)
                        if let j = self.turns.firstIndex(where: { $0.id == answerID }) {
                            self.turns[j].interrupted = true
                        }
                        self.mode = .result
                    } else if walkedAway, loopRound == nil, !taskRound, !quietShortcut, !nonoContext.isExternalChannel {
                        // Interrupted but salvaged a partial answer, and the user had
                        // already walked away — still notify, same as a clean finish.
                        if self.takeCardSend(threadID) {
                            let cardTurn = thread.first(where: { $0.id == answerID })
                            if !self.unfoldCardForReply(
                                threadID: threadID, live: false,
                                bubbles: self.replyBubbles(
                                    text: saved, sources: cardTurn?.sources ?? [],
                                    question: q, shared: cardTurn?.sharedLinks ?? [])) {
                                self.notifyAnswerReady(threadID: threadID, question: q, answer: saved)
                            }
                        } else {
                            self.notifyAnswerReady(threadID: threadID, question: q, answer: saved)
                        }
                    }
                } else {
                    // Failed before any text arrived (refused connection, bad key):
                    // there's no answer to keep — but the QUESTION is the user's and
                    // must survive. File the row marked failed, carrying the real
                    // reason, instead of deleting it: a round that fails should leave
                    // a trace you can reopen and re-ask, not erase itself from Recent.
                    // `persistThread` also settles any detached mirror on this same
                    // text, so a mirroring window never sits on a spinner.
                    if let i = thread.firstIndex(where: { $0.id == answerID }) {
                        thread[i].text = error.localizedDescription
                        thread[i].isError = true
                        thread[i].streaming = false
                        if thread[i].sentAt == nil { thread[i].sentAt = Date() }
                    }
                    if (error as? OpenAICompatAIService.ServiceError)?.isLicenseRequired == true {
                        NotchiLicense.shared.noteRefusal()
                    }
                    let walkedAway = !self.isPresented(answerID: answerID)
                    thread = self.rebased(thread, answerID: answerID, threadID: threadID)
                    self.persistThread(thread, threadID: threadID, answer: "", answerID: answerID,
                                       outOfCredit: (error as? OpenAICompatAIService.ServiceError)?
                                           .isOutOfCredit == true,
                                       licenseRequired: (error as? OpenAICompatAIService.ServiceError)?
                                           .isLicenseRequired == true)
                    ChatLoopManager.shared.roundFinished(threadID: threadID, loopID: loopID,
                                                         loopRound: loopRound, failed: true,
                                                         answer: error.localizedDescription,
                                                         failure: LoopFailure.classify(error))
                    let fromCard = self.takeCardSend(threadID)
                    if walkedAway, loopRound == nil, !taskRound, !quietShortcut, !nonoContext.isExternalChannel {
                        if fromCard {
                            let body = error.localizedDescription
                            if !self.unfoldCardForReply(threadID: threadID, live: false, bubbles: [body]) {
                                RestingResult.shared.show(body, failed: true)
                            }
                        } else {
                            RestingResult.shared.show(error.localizedDescription, failed: true)
                        }
                    }
                    if self.isOnScreen(answerID: answerID) {
                        // Surface the REAL reason (XII-85) — `ServiceError` already
                        // localizes to e.g. "Anthropic · HTTP 401" — and raise an
                        // actionable error state (retry, or open Settings when no key
                        // is set) instead of a dead generic line. An image round adds
                        // the vision hint (XII-121): the most likely cause of a
                        // rejected image payload is a model without vision support,
                        // and the raw provider error rarely says so legibly.
                        let reason = error.localizedDescription
                            + (imageAttached ? "\n" + L("ask.visionHint") : "")
                        self.updateAnswer(id: answerID, text: reason)
                        // Flag the turn so `wireContext` keeps this reason out of the
                        // next round's wire copy — a follow-up typed instead of a
                        // retry must not send the error text as model speech (XII-88).
                        self.markTurnError(id: answerID)
                        self.markFinished(id: answerID)
                        self.askError = AskError(message: reason,
                                                 needsSetup: !self.isConfigured,
                                                 needsCredit: (error as? OpenAICompatAIService.ServiceError)?
                                                     .isOutOfCredit == true,
                                                 needsSearchSwitch: error is SearchServiceError,
                                                 provider: runProvider,
                                                 answerID: answerID)
                        self.mode = .result
                    }
                    // Metadata-only breadcrumb (no prompt/answer/key) — failures
                    // go through the same diagnostics path whether the round is in
                    // the main panel, a Force Touch window, or already detached.
                    DiagnosticsLog.shared.record(
                        provider: runProvider.displayName,
                        status: Self.httpStatus(from: error),
                        error: error)
                }
            }
        }
        tasks.append(roundTask)
        answerTasks[answerID] = roundTask
    }

    /// The HTTP status carried by a service error, if any — for the diagnostics
    /// breadcrumb only. Pulls it from `ServiceError.http` without ever touching the
    /// response body. Nil for non-HTTP failures (timeout, offline, malformed).
    private static func httpStatus(from error: Error) -> Int? {
        (error as? OpenAICompatAIService.ServiceError)?.httpStatus
    }

    /// True while an ask round is streaming on THIS screen — the stop
    /// affordance's gate (XII-122). A round detached by `newChat`/`fullClose`
    /// keeps streaming into its snapshot but is no longer on-screen, so it
    /// doesn't count (there's nothing visible to stop).
    var isStreaming: Bool { conversation.isStreaming }

    /// Stop the in-flight ask (XII-122) — the streaming answer's stop button and
    /// Esc both land here. Cancels the current task but KEEPS whatever already
    /// streamed: a partial answer settles in place (and persists to Recent, like
    /// the mid-stream-drop path) so the thread stays followable and follow-ups
    /// work on it. A stop before the first token has nothing to keep — the empty
    /// pair is dropped and the question lifted back into the input instead, so
    /// the words aren't lost either way. No-op when nothing is streaming.
    func stopStreaming() {
        guard isStreaming else { return }
        for task in tasks { task.cancel() }
        tasks = []
        let activeAnswerIDs = turns.filter { $0.role == "assistant" && $0.streaming }.map(\.id)
        for answerID in activeAnswerIDs {
            stopThinkingWordRotation(for: answerID)
        }
        thinking = false
        thinkingAnswerID = nil
        // Settle the on-screen streaming flag(s), reading back the partial text.
        var partial = ""
        for i in turns.indices where turns[i].streaming {
            turns[i].streaming = false
            if turns[i].role == "assistant" {
                partial = turns[i].text
                turns[i].interrupted = !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if turns[i].sentAt == nil { turns[i].sentAt = Date() }
            }
        }
        if partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Nothing streamed yet: an empty assistant bubble is dead weight —
            // drop the pair, put the question back (ready to edit or resend), and
            // clear the parked "answering…" placeholder from Recent.
            if let lastUser = turns.last(where: { $0.role == "user" }) {
                let question = lastUser.text
                if turns.last?.role == "assistant" { turns.removeLast() }
                if turns.last?.role == "user" { turns.removeLast() }
                if text.isEmpty { text = question }
            }
            settlePending(threadHistoryID)
            mode = turns.isEmpty ? .idle : .result
        } else {
            mode = .result
            persistThread(turns, threadID: threadHistoryID, answer: partial)
        }
    }

    /// Stop one specific streaming round (used by the stalled-wait escape hatch
    /// and when a new follow-up supersedes an in-flight round on the same thread).
    /// Settles partial text if any; otherwise drops the empty assistant slot cleanly.
    func stopAnswer(answerID: UUID, dropUserBubbleIfEmpty: Bool = false) {
        answerTasks[answerID]?.cancel()
        answerTasks[answerID] = nil
        stopThinkingWordRotation(for: answerID)
        let roundThreadID = inFlightRounds.first(where: { $0.answerID == answerID })?.threadID
            ?? threadHistoryID
        inFlightRounds.removeAll { $0.answerID == answerID }
        AskRoundJournal.clear(answerID)
        guard threadHistoryID == roundThreadID,
              let ai = turns.firstIndex(where: { $0.id == answerID }) else { return }
        turns[ai].streaming = false
        turns[ai].toolActivity = nil
        let partial = turns[ai].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if partial.isEmpty {
            turns.remove(at: ai)
            if dropUserBubbleIfEmpty, ai > 0, turns[ai - 1].role == "user" {
                let q = turns[ai - 1].text
                turns.remove(at: ai - 1)
                if text.isEmpty { text = q }
            }
            if turns.isEmpty {
                settlePending(threadHistoryID)
                mode = .idle
            } else {
                mode = .result
            }
        } else {
            turns[ai].interrupted = true
            if turns[ai].sentAt == nil { turns[ai].sentAt = Date() }
            mode = .result
            persistThread(turns, threadID: threadHistoryID, answer: partial)
        }
    }

    /// Re-run every Ask round the previous process was killed during (a
    /// reinstall, crash or quit while answering). Each journaled question runs
    /// again on its own thread, detached, starting from the thread as saved minus
    /// that round's dead question/answer pair; the answer lands in Recent like any
    /// background round. A round with no earlier turns starts a new thread and its
    /// old row is dropped. Pasted images are not journaled and are not re-sent.
    /// Runs once, after history has loaded.
    func resumeInterruptedAskRounds() {
        let entries = AskRoundJournal.drain()
        guard !entries.isEmpty else { return }
        DiagnosticsLog.shared.record(provider: "Ask", kind: "resume-interrupted-\(entries.count)")
        for entry in entries.sorted(by: { $0.startedAt < $1.startedAt }) {
            let dead: Set<UUID> = [entry.questionID, entry.answerID]
            var seed = (history.first(where: { $0.id == entry.threadID })?.conversation ?? [])
                .filter { !dead.contains($0.id) }
            if entry.isTask {
                for i in seed.indices where seed[i].streaming {
                    seed[i].streaming = false
                    seed[i].toolActivity = nil
                }
                // The steps the round took before the quit come back from its
                // record (`ThreadTrajectory`), so it continues from the last
                // one instead of starting over.
                let replay = ThreadTrajectory.shared.resumeReplay(thread: entry.threadID)
                var resumeNote = replay.isEmpty
                    ? "\(ThreadTrajectory.resumePrefix): check existing files or progress before continuing so you don't duplicate completed work.]"
                    : "\(ThreadTrajectory.resumePrefix): the steps this round already took follow. Continue from the last one; a step marked \"No result recorded\" may or may not have taken effect.]"
                if let digest = ThreadTrajectory.shared.resumeDigest(thread: entry.threadID) {
                    resumeNote += "\n\n" + digest
                }
                var original = entry.question.hasPrefix(ThreadTrajectory.resumePrefix)
                    ? (entry.question.range(of: "]\n\n").map { String(entry.question[$0.upperBound...]) } ?? entry.question)
                    : entry.question
                // A question resumed before carries the digest of that time.
                if original.hasPrefix(ThreadTrajectory.digestHead),
                   let end = original.range(of: "\n\n") {
                    original = String(original[end.upperBound...])
                }
                let question = "\(resumeNote)\n\n\(original)"
                nextSubmitReplay = replay
                _ = try? runTaskRound(threadID: entry.threadID, seed: seed,
                                      question: question, title: entry.title,
                                      keepThreadID: true)
                nextSubmitReplay = []
                continue
            }
            if seed.isEmpty {
                history.removeAll { $0.id == entry.threadID && $0.source != .agent }
            }
            runDetachedRound(threadID: entry.threadID, seed: seed, question: entry.question,
                             hideUserBubble: entry.hidesUserBubble,
                             surface: NoNoRequestContext.ask, mintsMirror: false)
        }
    }

    /// "Continue" under an answer that was cut off: drop its "connection lost"
    /// line and ask the model, in a hidden line, to carry on from the last word.
    /// The rest arrives as the next answer, directly under the partial one.
    func continueAnswer(turnID: UUID) {
        guard !isStreaming, let i = turns.firstIndex(where: { $0.id == turnID }),
              turns[i].interrupted, turns.last?.id == turnID else { return }
        let suffix = L("error.interrupted")
        if turns[i].text.hasSuffix(suffix) { turns[i].text.removeLast(suffix.count) }
        turns[i].interrupted = false
        let saved = (text: text, images: askComposeImages)
        text = Self.continueInstruction
        askComposeImages = []
        submit(hideUserBubble: true)
        text = saved.text
        askComposeImages = saved.images
    }

    /// The hidden line `continueAnswer` sends. English: the model reads it, the
    /// user never sees it.
    static let continueInstruction = "[Continue] Your previous answer was cut off. Continue it "
        + "from exactly where it stopped. Do not repeat anything you already wrote and do not "
        + "start over; begin with the next words, in the same language and format."

    /// Retry the Ask that just failed (XII-85). The failed turn pair (the question
    /// plus its empty/error assistant turn) is still on screen; drop the assistant
    /// half and the question turn, lift the question back into the input, and re-run
    /// `submit()` so it streams a fresh answer into a clean pair. No-op when there's
    /// nothing to retry.
    /// A non-nil `model` runs this one retry on that model only (same one-shot
    /// override as "regenerate with…"), which is what the error row's chevron menu
    /// picks — a failed round is often exactly where the user wants another model.
    func retryLastAsk(model: String? = nil) {
        // Gated on the *visible* error: a retry may only ever re-run the round that
        // actually failed on this screen, never the last question of whatever
        // conversation the user has since opened.
        guard visibleAskError != nil else { return }
        askError = nil
        resubmitLastQuestion(model: model)
    }

    /// Whether the visible failure can be sent again through Notchi: it came
    /// from another backend, and there is a Notchi account to send it with.
    var canRetryOnNotchi: Bool {
        guard let error = visibleAskError else { return false }
        return error.provider != .nono && !error.needsCredit && NoNoAccount.shared.hasToken
    }

    /// The error row's "Try with Notchi": the failed question once more, on
    /// DeepSeek V4.1 Flash served by Notchi. It also becomes the saved model,
    /// and stays until the user picks another one.
    func retryLastAskOnNotchi() {
        guard canRetryOnNotchi else { return }
        askError = nil
        // This one retry only. The main model is changed only in the notch's
        // model menu.
        resubmitLastQuestion(model: Self.notchiRetryModel, provider: .nono)
    }

    /// Notchi's DeepSeek V4.1 Flash (`deepseek-flash` on the gateway).
    static let notchiRetryModel = "deepseek-flash"

    /// The newest SETTLED assistant answer's text, trimmed — the target of the
    /// keyboard copy/save actions (XII-131). `nil` when there's no answer or the
    /// last one is still streaming (nothing final to act on yet).
    var lastAnswerText: String? {
        guard let last = turns.last, last.role == "assistant", !last.streaming else { return nil }
        let text = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }


    /// One-shot model override for the NEXT `submit()` (XII-135): a "regenerate
    /// with X" pick sets this, `submit()` reads and clears it, builds a service
    /// pinned to X for just that turn, and stamps the answer with X — without ever
    /// touching the user's saved default. Nil for every normal submit.
    private var regenOverrideModel: String?

    /// The provider half of that override, set only when the pick names a backend
    /// other than the selected one (a prompt shortcut's cross-provider pin). Nil
    /// means "the selected provider", which is every regenerate-with pick.
    private var regenOverrideProvider: Provider?

    /// Whether the armed override is a shortcut's or channel's saved pin rather
    /// than a model the user just picked. A saved pin runs its round but is not
    /// recorded as a recently used model, so the Ask chip's menu keeps showing
    /// the models the user chose.
    private var overrideIsSavedPin = false

    /// Shared tail of retry/regenerate: drop the newest Q/A pair, lift the question
    /// back into the input, and re-run `submit()` so a fresh answer streams into a
    /// clean pair. No-op when there's no question to re-run. A non-nil `model` runs
    /// this one regeneration on that model only (XII-135).
    private func resubmitLastQuestion(model: String? = nil, provider: Provider? = nil) {
        guard let lastUser = turns.last(where: { $0.role == "user" }) else { return }
        let question = lastUser.text
        if turns.last?.role == "assistant" { turns.removeLast() }
        if turns.last?.role == "user" { turns.removeLast() }
        if turns.isEmpty, isMainThread(threadHistoryID) { nextSubmitMainThread = true }
        regenOverrideModel = model
        regenOverrideProvider = provider
        text = question
        nextSubmitIsRegenerate = true
        submit()
    }

    /// Does this *note* line point at something on the clipboard rather than carry
    /// its own content? Calibrated for **note-filing**: the
    /// verbs are save/keep/bookmark/file, and the useful payload is the copied
    /// URL/snippet, not the directive phrase. "Add this to my reading list" should
    /// file the link, not the literal sentence. Two signals, either is enough:
    ///   1. A note-filing verb paired with a deictic ("save **this**", "收藏**这个**").
    ///   2. A very short line that is essentially a bare deictic ("this", "这个") —
    ///      <=5 words / a lone CJK deictic, with nothing else to file.
    /// Conservative by design: a self-contained jot ("buy milk", "dentist tue 3pm")
    /// matches neither and is filed verbatim as today. Lexical only; no model call.
    private func isDeicticNoteCapture(_ line: String) -> Bool {
        let q = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return false }

        // Discourse markers that merely *contain* a deictic word — never captures.
        let discourseMarkers = ["that said", "that is to say", "that being said",
                                "it depends", "it is what it is"]
        if discourseMarkers.contains(where: { q.contains($0) }) { return false }

        let enDeictics = ["this", "that", "these", "those", "it"]
        let cjkDeictics = ["这个", "这段", "这些", "这条", "这句", "这篇", "它"]
        let hasEnDeictic = enDeictics.contains { containsWord($0, in: q) }
        let hasCjkDeictic = cjkDeictics.contains { q.contains($0) }
        let hasDeictic = hasEnDeictic || hasCjkDeictic
        guard hasDeictic else { return false }

        // 1. Note-filing verb + deictic → capture (the verb's object is the clip).
        let enFileVerbs = ["save", "add", "bookmark", "keep", "file", "store",
                           "note", "jot", "log", "put", "record", "capture"]
        let cjkFileVerbs = ["保存", "收藏", "记下", "记录", "存", "加到", "添加", "留着"]
        let hasFileVerb = enFileVerbs.contains { containsWord($0, in: q) }
            || cjkFileVerbs.contains { q.contains($0) }
        if hasFileVerb { return true }

        // 2. Essentially a bare deictic — nothing else of substance to file.
        let words = q.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
        if hasEnDeictic && words <= 5 { return true }
        if hasCjkDeictic && q.count <= 6 { return true }

        return false
    }

    // MARK: - Note submit

    /// Route a note-classified line into Apple Notes as a new note. The surface never
    /// changes — the user stays on the same "Type anything…" input and can keep
    /// jotting (or asking) right after; the only sign it went to Notes is the quiet
    /// "Added to Notes" line that flashes below the input.
    ///
    /// The write runs **off the main thread** (see `NotesService`) so the first-run
    /// TCC permission prompt doesn't deadlock the UI. We optimistically clear the
    /// field right away and show a quiet "Saving…" cue; the main-thread callback
    /// then either confirms "Saved" or — on failure (most often permission not yet
    /// granted, or the user clicking "Don't Allow") — **restores the exact line** so
    /// nothing typed is lost, and surfaces the recovery hint.
    func submitNote() {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }

        // A deictic note ("save this", "收藏这个") points at the clipboard, not at
        // itself — fold the copied URL/snippet into the note body so what gets filed
        // is the *referent*, not a useless directive phrase. The raw `line` is still
        // what we persist to Recent and restore on failure; only the Notes payload
        // is the compound. Self-contained jots take the plain path unchanged.
        let clip = isDeicticNoteCapture(line) ? clipboardContextIfEligible() : nil
        let noteBody = clip.map { "\(line)\n\n\($0)" } ?? line
        let usedClip = clip != nil

        // Optimistic: free the field for the next jot immediately, show progress.
        // Collapse the recent list too — clearing the text would otherwise let a
        // still-true `showHistory` pop it right back open under the saved cue.
        text = ""
        showHistory = false
        highlightedHistoryIndex = nil
        noteError = nil
        noteCueTask?.cancel()
        lastSavedNote = nil
        noteSaving = true
        // Claim the in-flight slot for THIS write (XII-117), so a later capture
        // fired inside our AppleScript retry window can supersede us.
        captureToken += 1
        let token = captureToken

        // Same optimistic contract on both destinations; only the writer (and the
        // cue wording) differs. The Markdown path appends to today's file in the
        // user's folder — no TCC prompt, no AppleScript — and its `link` is the
        // day file's path instead of an `x-coredata://` id (see `openCapture`).
        if NoteDestination.current == .markdownFolder {
            FileNotesService.writeNote(noteBody) { [weak self] result in
                guard let self else { return }
                let current = self.captureToken == token
                if current { self.noteSaving = false }
                switch result {
                case .success(let path):
                    if current { self.lastSavedToReminders = false }
                    self.persistCapture(line, source: .note, link: path)
                    if current {
                        self.flashSavedCue(usedClip ? L("feedback.addedFileClip") : L("feedback.addedFile"))
                    }
                case .failure(let err):
                    if current {
                        self.reportCaptureFailure(line, message: err.errorDescription ?? L("feedback.fileFailed"))
                    }
                }
            }
            return
        }

        NotesService.writeNote(noteBody) { [weak self] result in
            guard let self else { return }
            // This write always persists its own Recent row (idempotent, its own
            // data) so a success is never dropped. But the shared UI state is only
            // ours to touch while we're still the current in-flight write — a newer
            // capture that superseded us owns the gate and cue now.
            let current = self.captureToken == token
            if current { self.noteSaving = false }
            switch result {
            case .success(let noteID):
                if current { self.lastSavedToReminders = false }
                self.persistCapture(line, source: .note, link: noteID)
                if current {
                    self.flashSavedCue(usedClip ? L("feedback.addedNotesClip") : L("feedback.addedNotes"))
                }
            case .failure(let err):
                // Only bounce the line back into the input / raise the error when
                // we still own the shared state; a superseded failure must not
                // clobber the newer write's success or restore an already-filed line.
                if current {
                    self.reportCaptureFailure(line, message: err.errorDescription ?? L("feedback.notesFailed"))
                }
            }
        }
    }

    // MARK: - Issue submit

    /// Send an `@issue` line to the operator's Discord (`POST /v1/issue`). The
    /// line goes into the main thread as the user's message, and the app
    /// answers it locally with whether it was sent; no model is asked. Open to
    /// every install: an install without a Notchi token registers one first,
    /// which is free.
    func submitIssue() {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        if ClipPrivacy.containsSecret(line) {
            noteError = L("issue.secret")
            return
        }
        text = ""
        issueMode = false
        noteError = nil
        showHistory = false
        highlightedHistoryIndex = nil

        var question = Turn(role: "user", text: line)
        question.sentAt = Date()
        let main = unifiedThreadsEnabled
            ? history.firstIndex(where: { row in
                row.mainThread && row.source == .ask && !row.pending
                    && !inFlightRounds.contains(where: { $0.threadID == row.id })
            })
            : nil
        var item: HistoryItem
        if let main {
            item = history.remove(at: main)
            item.turns = item.conversation + [question]
            item.t = Date()
        } else {
            item = HistoryItem(q: line, a: "", t: Date(), turns: [question])
            item.source = .ask
            if unifiedThreadsEnabled
                && !history.contains(where: { $0.mainThread && $0.source == .ask }) {
                item.mainThread = true
            }
        }
        history.insert(item, at: 0)
        saveHistory()
        turns = item.conversation
        threadHistoryID = item.id
        mode = .result

        let threadID = item.id
        Task { [weak self] in
            let result = await NoNoAccount.shared.sendIssue(line)
            guard let self else { return }
            let reply: Turn = {
                switch result {
                case .success:
                    return Turn.local(role: "assistant", parts: [.key("feedback.issueSent")])
                case .failure(let error):
                    var t = Turn(role: "assistant", text: error.message)
                    t.isLocal = true
                    return t
                }
            }()
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                self.appendWelcomeTurns([reply], threadID: threadID)
            }
        }
    }

    // MARK: - Reminder submit

    /// Route a time-bound line into Apple Reminders, due (and ringing) at the
    /// moment the text names. Same optimistic shape as `submitNote`: clear the
    /// field immediately, show "Saving…", and on failure (usually the Reminders
    /// permission not yet granted) restore the exact line so nothing is lost.
    ///
    /// The due date is captured **before** clearing the field — `text.didSet`
    /// recomputes `detectedDue` to nil on the clear, so reading it after would
    /// file a dateless reminder.
    func submitReminder() {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        // `detectedDue` is computed asynchronously (off-main Task). On the clipboard
        // path the submit can run in the same call stack that just kicked that Task
        // off, so it can still be nil here even though the line names a time (XII-97).
        // Fall back to a synchronous parse so a timed reminder never silently lands
        // with no due date. A line with no parseable time (incl. a pure "every day"
        // recurring reminder) legitimately stays nil — EventKit's repeat rule carries
        // it — so we don't force a date on those.
        var due = detectedDue
            ?? RemindersService.futureDate(in: line)
            ?? RemindersService.recurrenceDate(in: line)
        // Guard against a due that resolves into the PAST (a stale async value, or a
        // DST/clock-skew edge in the synthesized recurrence date): EventKit accepts it
        // but the reminder would never fire. Drop it to nil rather than file a dead
        // reminder — better a reminder with no time than one that silently never rings.
        if let d = due, d <= Date() { due = nil }

        text = ""
        showHistory = false
        highlightedHistoryIndex = nil
        noteError = nil
        noteCueTask?.cancel()
        lastSavedNote = nil
        noteSaving = true
        // Claim the in-flight slot for THIS write (XII-117) — see submitNote.
        captureToken += 1
        let token = captureToken

        RemindersService.createReminder(line, due: due) { [weak self] result in
            guard let self else { return }
            // Shared UI state is only ours while we're still the current write;
            // the Recent row always persists (its own data). See submitNote.
            let current = self.captureToken == token
            if current { self.noteSaving = false }
            switch result {
            case .success(let link):
                if current { self.lastSavedToReminders = true }
                self.persistCapture(line, source: .reminder, link: link)
                // Echo the recurrence kind write() applied.
                let suffix = Self.recurrenceSuffix(line: line, due: due)
                if current { self.flashSavedCue(L("feedback.addedReminders", suffix)) }
            case .failure(let err):
                // Only bounce the line back / raise the error when we still own the
                // shared state — a superseded failure must not clobber the newer
                // write's success or restore an already-filed line (XII-117).
                if current {
                    self.reportCaptureFailure(line, message: err.errorDescription ?? L("feedback.remindersFailed"))
                }
            }
        }
    }

    /// The recurrence a reminder line was filed with, for the saved cue,
    /// resolving a bare "weekly" line's day from `due` exactly as
    /// `RemindersService` does so the weekday matches what EventKit filed.
    static func recurrenceSuffix(line: String, due: Date?) -> String {
        let suffix: String
        switch RemindersService.recurrenceKind(in: line) {
        case .daily:
            suffix = L("recur.daily")
        case .weekly(let ekDay):
            let dayIdx: Int
            if let ekDay {
                dayIdx = ekDay.rawValue - 1   // EKWeekday 1-Sun…7-Sat \u{2192} 0-based
            } else if let due {
                dayIdx = Calendar.current.component(.weekday, from: due) - 1
            } else {
                dayIdx = -1
            }
            if dayIdx >= 0 {
                let abbr = Calendar.current.shortWeekdaySymbols[dayIdx % 7]
                suffix = L("recur.weeklyOn", abbr)
            } else {
                suffix = L("recur.weekly")
            }
        case .monthly:
            suffix = L("recur.monthly")
        case nil:
            suffix = ""
        }
        return suffix
    }

    /// Surface a Note/Reminder save failure without ever silently dropping the
    /// user's words. If the input is still empty we put the exact line back so a
    /// retry is one keypress away. But if they've already started the next jot,
    /// clobbering that draft would be its own data loss — so instead we fold the
    /// failed line into the inline error, where it stays visible and copyable
    /// rather than vanishing with no trace.
    private func reportCaptureFailure(_ line: String, message: String) {
        if text.isEmpty {
            text = line
            noteError = message
        } else {
            noteError = L("feedback.savePreservedLine", message, line)
        }
    }

    /// File a successful Note/Reminder capture into the same Recent history the AI
    /// Q&A uses, so a jotted line leaves a visible trace instead of vanishing with
    /// the 1.7s toast. Stored with its `source` (→ Notes / → Reminders tag), the
    /// `link` back to the exact note/reminder the row's trailing button jumps to,
    /// and an explicit empty `turns`, so reopening it can never synthesize a ghost
    /// answer bubble — a capture has no thread to reopen.
    private func persistCapture(_ line: String, source: HistoryItem.Source, link: String?) {
        var item = HistoryItem(q: line, a: "", t: Date(), turns: [])
        item.source = source
        item.link = link
        history.insert(item, at: 0)
        // No cap: the full archive is retained (the notch list shows only the
        // newest `notchRecentCap`; the History window shows everything).
        saveHistory()
    }

    /// A line from the idle prompt that the model filed as a note, with nothing
    /// else said. The round leaves no thread: its placeholder row is dropped, the
    /// panel goes back to the idle prompt, and the saved cue shows as it does for
    /// a typed `:` capture. The note's own Recent row was already written by
    /// `commitNoteCapture`. A line typed into the field meanwhile is kept.
    private func settleFiledNoteRound(answerID: UUID, threadID: UUID) {
        stopThinkingWordRotation(for: answerID)
        endThinking(for: answerID)
        settlePending(threadID)
        guard isOnScreen(answerID: answerID) else { return }
        let typed = text
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            newChat()
        }
        text = typed
        flashSavedCue(NoteDestination.current == .markdownFolder
                      ? L("feedback.addedFile") : L("feedback.addedNotes"))
    }

    /// "Added to Notes" and the like, as a glass toast at the top end of the
    /// window (`GlassToastCenter`).
    private func flashSavedCue(_ line: String) {
        GlassToastCenter.shared.show(GlassToastItem(title: line))
    }

    /// Whether the round identified by its answer placeholder is still the one on
    /// screen. Once `newChat`/`fullClose` (or opening another thread) detaches it,
    /// the screen is no longer the task's to touch — only its snapshot (and, at
    /// the end, history) hears about the stream.
    private func isOnScreen(answerID: UUID) -> Bool {
        turns.contains { $0.id == answerID }
    }

    /// Whether the answer is visibly mounted anywhere. Completion notifications
    /// are only for a round the user actually left; a Force Touch window watching
    /// its detached mirror is still a live presentation, even though it is not in
    /// the main panel's `turns` array.
    private func isPresented(answerID: UUID) -> Bool {
        isOnScreen(answerID: answerID)
            || detachedThreadStores.values.contains { store in
                store.turns.contains { $0.id == answerID }
            }
    }

    // MARK: - Message actions

    /// The message the panel's next follow-up replies to (right-click → Reply).
    struct ReplyTarget: Equatable {
        var threadID: UUID
        var turnID: UUID
        var quote: String
    }

    @Published private(set) var replyTarget: ReplyTarget?

    /// The quote the next follow-up carries: the reply target, while the thread
    /// it was picked on is the one on screen.
    var activeReplyQuote: String? {
        guard let target = replyTarget else { return nil }
        if !turns.isEmpty { return target.threadID == threadHistoryID ? target.quote : nil }
        // Idle: the prompt continues the main thread, which the card shows
        // (`mainThreadPeek`), so a quote picked there rides the next question.
        guard unifiedThreadsEnabled, target.threadID == mainThreadPeek?.item.id else { return nil }
        return target.quote
    }

    func beginReply(to turn: Turn) {
        let quote = Self.replyQuote(for: turn)
        guard !quote.isEmpty else { return }
        if editTarget != nil { cancelEdit() }
        replyTarget = ReplyTarget(threadID: threadHistoryID, turnID: turn.id, quote: quote)
    }

    /// A reply quoting a piece of a message (selected text, a link card)
    /// rather than the whole message.
    func beginReply(quote: String) {
        let quote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return }
        if editTarget != nil { cancelEdit() }
        if let last = turns.last {
            replyTarget = ReplyTarget(threadID: threadHistoryID, turnID: last.id, quote: quote)
        } else if unifiedThreadsEnabled, let peek = mainThreadPeek,
                  let last = (peek.live ?? peek.item.conversation).last {
            replyTarget = ReplyTarget(threadID: peek.item.id, turnID: last.id, quote: quote)
        }
    }

    func cancelReply() { replyTarget = nil }

    // MARK: - Searching the thread on screen (⌘F)

    /// The ⌘F state. Its query, matches and position publish on their own
    /// object, so typing in the bar redraws the bar and the matching turns
    /// only, not every view that observes the model.
    private(set) lazy var threadSearch = ThreadSearchState { [unowned self] in self.searchableTurns }

    /// The thread ⌘F searches: the one on screen, or with none the main
    /// thread the idle page and the menu bar card show (`mainThreadPeek`).
    var searchableTurns: [Turn] {
        if !turns.isEmpty { return turns }
        guard let peek = mainThreadPeek else { return [] }
        return peek.live ?? peek.item.conversation
    }
    /// Whether the ⌘F bar is up.
    @Published private(set) var threadSearchOpen = false
    private var threadSearchTurnsWatch: AnyCancellable?

    func openThreadSearch() {
        guard !threadSearchOpen else { return }
        threadSearch.reset()
        threadSearchOpen = true
        // Turns that change under an open search (an answer streams in, a
        // turn is deleted) are matched again once they settle.
        threadSearchTurnsWatch = conversation.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.threadSearch.refresh() }
    }

    func stepThreadSearch(_ delta: Int) { threadSearch.step(delta) }

    func closeThreadSearch() {
        threadSearchTurnsWatch = nil
        threadSearch.reset()
        if threadSearchOpen { threadSearchOpen = false }
    }

    // MARK: - Editing a sent question

    /// The question being rewritten (right-click → Edit). Sending replaces it
    /// and everything after it. `suffix` is the quote or attachment envelope
    /// the question carried, put back after the edited line.
    struct EditTarget: Equatable {
        var threadID: UUID
        var turnID: UUID
        var original: String
        var suffix: String
    }

    @Published private(set) var editTarget: EditTarget?

    /// The question shown in the edit chip, while its thread is on screen.
    var activeEditOriginal: String? {
        guard let target = editTarget, target.threadID == threadHistoryID,
              !turns.isEmpty else { return nil }
        return target.original
    }

    /// Whether a question can be edited: a settled chat thread on screen, and a
    /// question that carried no images (those are not re-sent).
    func canEdit(_ turn: Turn) -> Bool {
        turn.role == "user" && !turn.hidesUserBubble && !turn.isLocal && turn.imageFiles.isEmpty
            && !threadIsAgentRun && !isStreaming && canDeleteTurns(in: threadHistoryID)
            && conversation.index(of: turn.id) != nil
    }

    /// Put the question's own line in the follow-up field for rewriting.
    func beginEdit(of turn: Turn) {
        guard canEdit(turn) else { return }
        var line = turn.text
        var suffix = ""
        if let quote = Self.quoteEnvelope(in: line) ?? Self.fileEnvelopeQuote(in: line),
           let cut = line.range(of: quote.instruction, options: .anchored) {
            suffix = String(line[cut.upperBound...])
            line = quote.instruction
        }
        replyTarget = nil
        editTarget = EditTarget(threadID: threadHistoryID, turnID: turn.id,
                                original: line, suffix: suffix)
        text = line
    }

    func cancelEdit() {
        guard editTarget != nil else { return }
        editTarget = nil
        text = ""
    }

    /// Send the edited question: the thread is cut back to just before the
    /// original, and the new line goes out as the next question in its place.
    private func submitEdit(_ target: EditTarget) {
        editTarget = nil
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, target.threadID == threadHistoryID,
              let index = turns.firstIndex(where: { $0.id == target.turnID }),
              !isStreaming else { return }
        let removed = turns[index...]
        Self.deleteHistoryImages(removed.flatMap(\.imageFiles))
        turns.removeSubrange(index...)
        if turns.isEmpty, isMainThread(threadHistoryID) { nextSubmitMainThread = true }
        text = line + target.suffix
        submit()
    }

    static let replyQuoteLimit = 500

    /// The text a reply quotes: an answer as plain text, a question by its own
    /// line (without a quote it carried itself), capped at `replyQuoteLimit`.
    static func replyQuote(for turn: Turn) -> String {
        var body = turn.text
        if turn.role == "assistant" {
            body = MarkdownParser.plainText(body)
        } else if let quote = quoteEnvelope(in: body) ?? fileEnvelopeQuote(in: body) {
            body = quote.instruction.isEmpty ? quote.selection : quote.instruction
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.count > replyQuoteLimit
            ? String(body.prefix(replyQuoteLimit)) + "…" : body
    }

    /// A follow-up line with the message it replies to. The question bubble
    /// renders the envelope as a quote (`quoteEnvelope`).
    static func replyEnvelope(line: String, quote: String) -> String {
        """
        \(line)

        <quoted_message>
        \(quote)
        </quoted_message>
        """
    }

    /// The typed line of a message that ends in a `<selected_text>` envelope.
    /// The selection is context for the model only; the bubble shows the line.
    static func selectedTextInstruction(in text: String) -> String? {
        guard text.range(of: "<selected_text>") != nil,
              let quote = quoteEnvelope(in: text), !quote.instruction.isEmpty,
              text.range(of: "<quoted_message>") == nil
        else { return nil }
        return quote.instruction
    }

    /// Split a user message that ends in a `<selected_text>` (prompt shortcut)
    /// or `<quoted_message>` (reply) envelope into its line and the quoted body.
    static func quoteEnvelope(in text: String) -> (instruction: String, selection: String)? {
        for tag in ["selected_text", "quoted_message"] {
            guard let openRange = text.range(of: "<\(tag)>"),
                  let closeRange = text.range(of: "</\(tag)>", options: .backwards,
                                              range: openRange.upperBound..<text.endIndex),
                  text[closeRange.upperBound...]
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            let selection = text[openRange.upperBound..<closeRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selection.isEmpty else { continue }
            return (
                instruction: text[..<openRange.lowerBound]
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                selection: selection
            )
        }
        return nil
    }

    /// Whether a message on this thread can be deleted: not while one of its
    /// rounds is streaming, whose task would write its own snapshot back.
    func canDeleteTurns(in threadID: UUID) -> Bool {
        !inFlightRounds.contains { $0.threadID == threadID }
    }

    /// Remove one message from a settled thread (right-click → Delete Message),
    /// on the panel, in a detached window following it, and in its Recent row.
    /// The thread's last message takes the row with it.
    func deleteTurn(_ turnID: UUID, threadID: UUID) {
        guard canDeleteTurns(in: threadID) else { return }
        let onScreen = threadHistoryID == threadID && !turns.isEmpty
        var thread = onScreen ? turns
            : detachedThreadStores[threadID]?.turns
                ?? history.first(where: { $0.id == threadID })?.conversation
                ?? []
        guard !thread.contains(where: { $0.streaming }),
              let index = thread.firstIndex(where: { $0.id == turnID }) else { return }
        let removed = thread.remove(at: index)
        if replyTarget?.turnID == turnID { replyTarget = nil }

        guard thread.contains(where: { !($0.role == "user" && $0.hidesUserBubble) }) else {
            // The main thread keeps its last message.
            if isMainThread(threadID) { return }
            deleteHistory(id: threadID)
            detachedThreadStores[threadID]?.turns = []
            if onScreen { newChat() }
            return
        }
        Self.deleteHistoryImages(removed.imageFiles)
        if onScreen { turns = thread }
        detachedThreadStores[threadID]?.turns = thread
        if let h = history.firstIndex(where: { $0.id == threadID }) {
            history[h].turns = thread
            if let first = thread.first(where: { $0.role == "user" }) {
                history[h].q = first.text
            }
            history[h].a = thread.last(where: { $0.role == "assistant" })?.text
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            saveHistory()
        }
        touchMainThreadPeek(threadID)
    }

    /// One newly-added user reaction queued for the debounced reaction
    /// decision pipeline (`scheduleReactionResponse`).
    private struct PendingReactionEvent: Equatable {
        let turnID: UUID
        let role: String
        let emoji: String
        let segment: String
        let excerpt: String
    }

    /// Pending user reactions per thread, coalesced over a short window so
    /// reacting to several bubbles in a row triggers one decision, not many.
    private var pendingReactionEvents: [UUID: [PendingReactionEvent]] = [:]
    private var reactionResponseTasks: [UUID: Task<Void, Never>] = [:]
    /// A turn the thread views should scroll to ("Made 1 response"). Each
    /// view on screen that holds the turn scrolls to it.
    let jumpToTurn = PassthroughSubject<UUID, Never>()

    /// A thread's turns wherever they are held: on screen, in a detached
    /// window, or in its saved record.
    func turnsOfThread(_ threadID: UUID) -> [Turn] {
        if threadHistoryID == threadID, !turns.isEmpty { return turns }
        if let detached = detachedThreadStores[threadID] { return detached.turns }
        return history.first(where: { $0.id == threadID })?.conversation ?? []
    }

    /// One bubble of one message: a reaction's place.
    static func reactionKey(_ turnID: UUID, _ segment: String) -> String {
        turnID.uuidString + "|" + segment
    }
    private static let reactionDebounceNs: UInt64 = 1_400_000_000

    /// Add `emoji` to a message's reactions, or remove it when the message
    /// already has it (right-click menu's emoji row, or a click on the chip).
    /// Same reach as `deleteTurn`: the panel, a detached window following the
    /// thread, and its saved record.
    func toggleUserReaction(_ emoji: String, segment: String = "message", excerpt: String,
                            turnID: UUID, threadID: UUID) {
        guard canDeleteTurns(in: threadID) else { return }
        let onScreen = threadHistoryID == threadID && !turns.isEmpty
        var thread = onScreen ? turns
            : detachedThreadStores[threadID]?.turns
                ?? history.first(where: { $0.id == threadID })?.conversation
                ?? []
        guard let index = thread.firstIndex(where: { $0.id == turnID }),
              !thread[index].streaming else { return }
        let addedEvent: PendingReactionEvent?
        if let at = thread[index].userReactions.firstIndex(where: { $0.emoji == emoji && $0.segment == segment }) {
            thread[index].userReactions.remove(at: at)
            addedEvent = nil
            pendingReactionEvents[threadID]?.removeAll {
                $0.turnID == turnID && $0.segment == segment && $0.emoji == emoji
            }
            if pendingReactionEvents[threadID]?.isEmpty == true {
                pendingReactionEvents.removeValue(forKey: threadID)
                reactionResponseTasks.removeValue(forKey: threadID)?.cancel()
            }
        } else {
            let plain = MarkdownParser.plainText(excerpt)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let short = plain.count > 80 ? String(plain.prefix(80)) + "…" : plain
            thread[index].userReactions.append(.init(emoji: emoji, segment: segment, excerpt: short))
            addedEvent = PendingReactionEvent(
                turnID: turnID, role: thread[index].role,
                emoji: emoji, segment: segment, excerpt: short
            )
        }
        if onScreen { turns = thread }
        if detachedThreadStores[threadID] != nil { detachedThreadStores[threadID]?.turns = thread }
        if let h = history.firstIndex(where: { $0.id == threadID }) {
            history[h].turns = thread
            saveHistory()
        }
        touchMainThreadPeek(threadID)
        if let addedEvent {
            pendingReactionEvents[threadID, default: []].append(addedEvent)
            scheduleReactionResponse(for: threadID, baselineUserTurnID: thread.last(where: { $0.role == "user" })?.id)
        }
    }

    private func scheduleReactionResponse(for threadID: UUID, baselineUserTurnID: UUID?) {
        reactionResponseTasks[threadID]?.cancel()
        reactionResponseTasks[threadID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.reactionDebounceNs)
            guard !Task.isCancelled, let self else { return }
            await self.processPendingReactions(in: threadID, baselineUserTurnID: baselineUserTurnID)
        }
    }

    private struct ReactionDecision: Decodable {
        struct MemoryNote: Decodable {
            let file: String
            let note: String
        }
        let action: String
        let reply: String?
        let emoji: String?
        let memory: MemoryNote?
    }

    private static let reactionDecisionPrompt = """
    The user just reacted with an emoji to a message in an ongoing conversation with you (Notchi).
    Decide how to respond based on the actual context and the emoji's meaning. Respond ONLY with a single JSON object (no markdown fences, no commentary):

    {
      "action": "reply" | "react",
      "reply": "<short natural reply in the user's language, only when action is reply, else null>",
      "emoji": "<one emoji, only when action is react, else null>",
      "memory": { "file": "<filename.md>", "note": "<one concise bullet to remember>" } | null
    }

    Facts about this reply:
    - It has no tools. It cannot search, open, export, write files or start a task. A reply that says
      you will do something ("行，那我就按这版导出") is a promise nothing will keep. On 2026-12-08 a ✈️
      reaction got "那我把这份行程导出…？" and then "行，那我就按这版导出", and nothing was exported.
    - A reaction is the user's feedback on a message, not a question. The user did not type anything.
      Text they did not ask for lands in their conversation as a new message. On 2026-12-08 reactions
      (❤️, 🙏, 👀, 🎉) drew eight unrequested lines such as "嫌太软就直说，我再给你来个…" and
      "要的话我按一个具体场合给你排个座位示意图…".
    - A reaction on the user's own message is them marking it, not asking you anything.

    How to choose:
    1. "reply" only when the reaction tells you something in the last answer was wrong or missed what
       the user wanted (usually 👎): one sentence that says what you take from it, in the user's language.
       It may state the corrected fact if the conversation above already contains it. It does not offer
       or promise work; the user will ask when they want more.
    2. Every other reaction: "react". Pick one emoji back, or the same one.
    3. Memory linkage (independent of action):
       - Set "memory" ONLY when the reaction reveals a durable preference, taste, or correction worth remembering across future conversations — especially on a dislike (👎) indicating what the user dislikes (style, topic, cadence, type of recommendation) or a clear positive preference.
       - Reuse an existing memory file from the list below when one fits (e.g., "preferences.md"); otherwise use "preferences.md".
       - Leave "memory": null for one-off situational reactions that are not long-term preferences.
    """

    private func processPendingReactions(in threadID: UUID, baselineUserTurnID: UUID?) async {
        let events = pendingReactionEvents.removeValue(forKey: threadID) ?? []
        reactionResponseTasks.removeValue(forKey: threadID)
        guard !events.isEmpty else { return }
        guard !isStreaming, inFlightRounds.isEmpty else { return }
        guard let service = proactiveService else {
            applyReactionTapback(events.last!.emoji, for: events, in: threadID)
            return
        }

        let currentTurns: [Turn] = {
            if threadHistoryID == threadID, !turns.isEmpty { return turns }
            if let detached = detachedThreadStores[threadID] { return detached.turns }
            return history.first(where: { $0.id == threadID })?.conversation ?? []
        }()
        guard !currentTurns.isEmpty else { return }
        // If the user already sent a newer message while the debounce waited,
        // let that message carry the reaction context instead of double-replying.
        if currentTurns.last(where: { $0.role == "user" })?.id != baselineUserTurnID {
            return
        }

        let recentTurns = currentTurns.filter {
            !$0.streaming && !$0.isError
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.suffix(8)

        var input = "Recent conversation:\n"
        for turn in recentTurns {
            let who = turn.role == "user" ? "User" : "Assistant"
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = body.count > 600 ? String(body.prefix(600)) + "…" : body
            let marker = events.contains(where: { $0.turnID == turn.id }) ? " [REACTED]" : ""
            input += "- \(who)\(marker): \(clipped)\n"
        }
        input += "\nNew reaction(s) from the user:\n"
        for event in events {
            let whose = event.role == "user" ? "their own message" : "your message"
            input += "- Reacted \(event.emoji) to \(whose): \"\(event.excerpt)\"\n"
        }

        var system = Self.reactionDecisionPrompt
        let memoryEnabled = UserMemory.shared.enabled
        if memoryEnabled {
            let memories = await UserMemory.shared.loadPromptList()
            if !memories.isEmpty {
                system += "\n\nExisting user memory files:\n" + memories
            }
        }

        var raw = ""
        do {
            let chunks = NoNoRequestContext.$current.withValue(
                NoNoRequestContext(surface: NoNoRequestContext.suggest)
            ) {
                service.stream(
                    system: system,
                    messages: [ChatMessage(role: "user", content: input)]
                )
            }
            for try await chunk in chunks { raw += chunk }
        } catch {
            raw = ""
        }

        guard let decision = Self.parseReactionDecision(raw) else {
            // No usable decision: Notchi still answers, with the user's own emoji.
            guard !isStreaming, inFlightRounds.isEmpty else { return }
            applyReactionTapback(events.last!.emoji, for: events, in: threadID)
            return
        }
        // Re-check that the user hasn't started a new turn while the decision ran.
        guard !isStreaming, inFlightRounds.isEmpty else { return }
        let latestTurns: [Turn] = {
            if threadHistoryID == threadID, !turns.isEmpty { return turns }
            if let detached = detachedThreadStores[threadID] { return detached.turns }
            return history.first(where: { $0.id == threadID })?.conversation ?? []
        }()
        if latestTurns.last(where: { $0.role == "user" })?.id != baselineUserTurnID {
            return
        }

        // 1. Memory linkage (runs regardless of reply / react / silent).
        var memoryCapture: Turn.Capture? = nil
        if memoryEnabled, let mem = decision.memory {
            let note = mem.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty {
                let fileName = UserMemory.safeName(mem.file) ?? "preferences.md"
                memoryCapture = applyReactionMemory(file: fileName, note: note)
            }
        }

        // 2. Response action.
        switch decision.action.lowercased() {
        case "reply":
            let replyText = (decision.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !replyText.isEmpty else {
                applyReactionTapback(events.last!.emoji, for: events, in: threadID)
                return
            }
            let quote = events.map { event in
                event.excerpt.isEmpty ? event.emoji : "\(event.emoji) \(event.excerpt)"
            }.joined(separator: "\n")
            var sources: [String] = []
            for event in events {
                let key = Self.reactionKey(event.turnID, event.segment)
                if !sources.contains(key) { sources.append(key) }
            }
            appendReactionReply(replyText, replyQuote: quote, sources: sources,
                                memoryCapture: memoryCapture, to: threadID)
        default:
            let emoji = (decision.emoji ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            applyReactionTapback(!emoji.isEmpty && emoji.count <= 4 ? emoji : events.last!.emoji,
                                 for: events, in: threadID)
        }
    }

    private static func parseReactionDecision(_ raw: String) -> ReactionDecision? {
        var cleaned = ReasoningTags.visible(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if cleaned.hasSuffix("```") {
                cleaned = String(cleaned.dropLast(3))
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ReactionDecision.self, from: data)
    }

    private func applyReactionMemory(file name: String, note: String) -> Turn.Capture? {
        let memory = UserMemory.shared
        let before = MemoryFileBefore(file: name, text: memory.read(name))
        let bullet = note.hasPrefix("- ") ? note : "- \(note)"
        let nextContent: String
        if let existing = before.text?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            if existing.localizedCaseInsensitiveContains(note) { return nil }
            nextContent = existing + "\n" + bullet + "\n"
        } else {
            let heading = name == "preferences.md"
                ? "# Preferences\n\n"
                : "# " + name.replacingOccurrences(of: ".md", with: "").capitalized + "\n\n"
            nextContent = heading + bullet + "\n"
        }
        guard memory.write(name, content: nextContent) == nil else { return nil }
        guard let data = try? JSONEncoder().encode(before),
              let link = String(data: data, encoding: .utf8) else { return nil }
        return Turn.Capture(kind: .memory, link: link)
    }

    private func appendReactionReply(_ text: String, replyQuote: String?, sources: [String],
                                     memoryCapture: Turn.Capture?, to threadID: UUID) {
        var line = Turn(role: "assistant", text: text)
        line.proactive = true
        line.reactionSources = sources
        line.sentAt = Date()
        line.replyQuote = replyQuote
        if let memoryCapture { line.captures = [memoryCapture] }

        if threadHistoryID == threadID, !turns.isEmpty {
            turns.append(line)
        }
        if detachedThreadStores[threadID] != nil {
            detachedThreadStores[threadID]?.turns.append(line)
        }
        if let h = history.firstIndex(where: { $0.id == threadID }) {
            var item = history.remove(at: h)
            item.turns = item.conversation + [line]
            item.a = text
            item.t = Date()
            history.insert(item, at: 0)
            saveHistory()
        }
        touchMainThreadPeek(threadID)

        guard !open else { return }
        let glance = String(text.prefix(80))
        if PrimaryMode.resolvesToMenuBar {
            if !unfoldCardForReply(threadID: threadID, live: false, bubbles: [text]) {
                NotificationService.shared.postAnswerReady(
                    threadID: threadID, title: glance, question: glance, answer: text,
                    proactive: true)
            }
        } else if !RestingResult.shared.show(glance, failed: false, kind: .message) {
            NotificationService.shared.postAnswerReady(
                threadID: threadID, title: glance, question: glance, answer: text,
                proactive: true)
        }
    }

    /// The reaction decision's "react": the emoji goes on the bubble the
    /// user reacted to last, as Notchi's reaction (`Turn.modelReactions`).
    private func applyReactionTapback(_ emoji: String, for events: [PendingReactionEvent], in threadID: UUID) {
        guard let event = events.last else { return }
        let onScreen = threadHistoryID == threadID && !turns.isEmpty
        var thread = onScreen ? turns
            : detachedThreadStores[threadID]?.turns
                ?? history.first(where: { $0.id == threadID })?.conversation
                ?? []
        guard let i = thread.firstIndex(where: { $0.id == event.turnID }) else { return }
        guard !thread[i].modelReactions.contains(where: { $0.emoji == emoji && $0.segment == event.segment })
        else { return }
        thread[i].modelReactions.append(.init(emoji: emoji, segment: event.segment, excerpt: ""))
        withAnimation(ReactionChips.spring) {
            if onScreen { turns = thread }
            if detachedThreadStores[threadID] != nil { detachedThreadStores[threadID]?.turns = thread }
        }
        if let h = history.firstIndex(where: { $0.id == threadID }) {
            history[h].turns = thread
            saveHistory()
        }
        touchMainThreadPeek(threadID)
    }

    // MARK: - Reactions

    /// Reactions Jev put on user turns whose round has not been persisted yet,
    /// by turn id. The streaming task persists its own snapshot of the thread,
    /// which was taken before the reaction arrived; `syncInFlight` and
    /// `persistThread` merge these back into it.
    private var turnReactions: [UUID: String] = [:]

    /// The gateway's probability that a tapback fits, below which nothing is
    /// shown. This is "should we react", not confidence in one emoji, so a
    /// concrete subject (a car, a cake) can clear it.
    private static let reactionMinProbability = 0.5

    /// Ask Jev, in parallel with the answer, whether to react to the message
    /// just sent. Free for every account (`NoNoAccount.react`). A message or
    /// previous reply that looks like it holds a credential is not sent.
    /// Simple mode's history: the last few messages, starting at a user one.
    static func simpleWire(_ context: [ChatMessage]) -> [ChatMessage] {
        var wire = Array(context.suffix(CustomProvider.simpleContextMessages))
        while let first = wire.first, first.role != "user", wire.count > 1 {
            wire.removeFirst()
        }
        return wire
    }

    private func requestReaction(to text: String, previous: String,
                                 questionID: UUID, answerID: UUID) {
        let account = NoNoAccount.shared
        guard ChatSwitch.emojiReactions, account.canDecide else { return }
        let message = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
        guard !message.isEmpty, !ClipPrivacy.containsSecret(message) else { return }
        let prior = ClipPrivacy.containsSecret(previous) ? "" : String(previous.suffix(1500))
        Task { [weak self] in
            guard let verdict = await account.react(to: message, previous: prior),
                  verdict.probability >= Self.reactionMinProbability,
                  let emoji = verdict.emoji else { return }
            self?.applyReaction(emoji, questionID: questionID, answerID: answerID)
        }
    }

    /// Put `emoji` on the user turn everywhere it is shown. Dropped once the
    /// answer has finished: a reaction that lands after the reply reads as
    /// unrelated to it.
    private func applyReaction(_ emoji: String, questionID: UUID, answerID: UUID) {
        guard let r = inFlightRounds.firstIndex(where: { $0.answerID == answerID }) else { return }
        turnReactions[questionID] = emoji
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            if let i = turns.firstIndex(where: { $0.id == questionID }) {
                turns[i].reaction = emoji
            }
            if let i = inFlightRounds[r].thread.firstIndex(where: { $0.id == questionID }) {
                inFlightRounds[r].thread[i].reaction = emoji
            }
            detachedThreadStores[inFlightRounds[r].threadID]?.turns = inFlightRounds[r].thread
        }
        // A tap on the trackpad as the reaction lands, when it is on screen,
        // with the Messages tapback tone that matches the emoji.
        if turns.contains(where: { $0.id == questionID })
            || detachedThreadStores[inFlightRounds[r].threadID] != nil {
            Haptics.alignment()
            MessageTone.play(MessageTone.tapback(for: emoji))
        }
    }

    private func mergeReactions(into thread: inout [Turn]) {
        for i in thread.indices where thread[i].reaction == nil {
            thread[i].reaction = turnReactions[thread[i].id]
        }
        for i in thread.indices {
            for r in turnModelReactions[thread[i].id] ?? []
            where !thread[i].modelReactions.contains(where: { $0.emoji == r.emoji && $0.segment == r.segment }) {
                thread[i].modelReactions.append(r)
            }
        }
    }

    /// Reactions the model put with `react_to_message` while its round runs,
    /// by turn id; merged into the round's snapshot like `turnReactions`.
    private var turnModelReactions: [UUID: [Turn.UserReaction]] = [:]
    /// Rounds whose model reacted; one that ends with no text saves no answer
    /// turn (the reaction was the reply).
    private var reactedRounds: Set<UUID> = []

    struct RefError: Error { let message: String }

    /// The turn and bubble a `react_to_message` ref names: "3fa2c1" is a
    /// message (a reply's first bubble), "3fa2c1/text/2" a later bubble.
    nonisolated static func resolveReactionRef(_ ref: String, in thread: [Turn]) -> Result<(Turn, String), RefError> {
        let parts = ref.split(separator: "/", maxSplits: 1).map(String.init)
        guard let short = parts.first?.lowercased(), !short.isEmpty else { return .failure(RefError(message: "empty ref.")) }
        guard let target = thread.first(where: { $0.ref == short && !$0.isLocal }) else {
            return .failure(RefError(message: "no message in this conversation has ref \(short)."))
        }
        guard parts.count > 1 else { return .success((target, target.role == "user" ? "message" : "lead")) }
        guard target.role == "assistant" else { return .failure(RefError(message: "a user message's ref has no /part.")) }
        let rest = parts[1]
        guard let slash = rest.firstIndex(of: "/") else { return .success((target, rest)) }
        return .success((target, rest.replacingCharacters(in: slash...slash, with: "\u{1e}")))
    }

    /// `react_to_message`: put `emoji` on the bubble `ref` names, in the thread
    /// of the round `answerID`. Returns the tool result.
    func reactFromModel(ref: String, emoji: String, answerID: UUID, threadID: UUID) -> String {
        let round = inFlightRounds.firstIndex(where: { $0.answerID == answerID })
        let thread: [Turn] = round.map { inFlightRounds[$0].thread }
            ?? (threadHistoryID == threadID ? turns : history.first(where: { $0.id == threadID })?.conversation ?? [])
        let target: Turn
        let segment: String
        switch Self.resolveReactionRef(ref, in: thread) {
        case .failure(let error): return "Error: \(error.message)"
        case .success(let hit): (target, segment) = hit
        }
        let reaction = Turn.UserReaction(emoji: emoji, segment: segment, excerpt: "")
        func add(_ list: inout [Turn]) {
            guard let i = list.firstIndex(where: { $0.id == target.id }),
                  !list[i].modelReactions.contains(where: { $0.emoji == emoji && $0.segment == segment })
            else { return }
            list[i].modelReactions.append(reaction)
        }
        if !(turnModelReactions[target.id] ?? []).contains(reaction) {
            turnModelReactions[target.id, default: []].append(reaction)
        }
        reactedRounds.insert(answerID)
        withAnimation(ReactionChips.spring) {
            add(&turns)
            if let round { add(&inFlightRounds[round].thread) }
            if detachedThreadStores[threadID] != nil {
                if let round {
                    detachedThreadStores[threadID]?.turns = inFlightRounds[round].thread
                } else if var detached = detachedThreadStores[threadID]?.turns {
                    add(&detached)
                    detachedThreadStores[threadID]?.turns = detached
                }
            }
        }
        if let h = history.firstIndex(where: { $0.id == threadID }),
           var saved = history[h].turns, saved.contains(where: { $0.id == target.id }) {
            add(&saved)
            history[h].turns = saved
            saveHistory()
        }
        if turns.contains(where: { $0.id == target.id }) || detachedThreadStores[threadID] != nil {
            Haptics.alignment()
            MessageTone.play(MessageTone.tapback(for: emoji))
        }
        return "Reacted \(emoji) under message \(ref)."
    }

    /// Refresh a still-streaming round's reattach mirror with its task's current
    /// snapshot. No-op once the round has settled (its defer removed the entry).
    private func syncInFlight(_ answerID: UUID, _ incoming: [Turn]) {
        guard let i = inFlightRounds.firstIndex(where: { $0.answerID == answerID }) else { return }
        var thread = rebased(incoming, answerID: answerID, threadID: inFlightRounds[i].threadID)
        // Streaming callbacks own their value-type transcript, while presentation
        // changes (word rotation and ask-user cards) update the in-flight mirror.
        // Merge those runtime-only fields back before a text chunk publishes so a
        // later chunk cannot overwrite the shared state with its older snapshot.
        if let prior = inFlightRounds[i].thread.first(where: { $0.id == answerID }),
           let j = thread.firstIndex(where: { $0.id == answerID }) {
            if thread[j].thinkingWord == nil { thread[j].thinkingWord = prior.thinkingWord }
            if thread[j].thinkingOrbState == nil {
                thread[j].thinkingOrbState = prior.thinkingOrbState
            }
            if thread[j].thinkingStartedAt == nil {
                thread[j].thinkingStartedAt = prior.thinkingStartedAt
            }
            if thread[j].pendingQuestion == nil {
                thread[j].pendingQuestion = prior.pendingQuestion
            }
        }
        mergeReactions(into: &thread)
        mergeCaptures(into: &thread)
        inFlightRounds[i].thread = thread
        // A detached window following this thread hears every snapshot too.
        detachedThreadStores[inFlightRounds[i].threadID]?.turns = thread
        touchMainThreadPeek(inFlightRounds[i].threadID)
    }

    /// A round's own question and answer laid onto the thread's latest turns.
    /// Rounds on one thread run side by side, and each task holds the thread as
    /// it stood at its own submit, so writing that snapshot back as-is would drop
    /// a question asked after it. The base is the newest copy that already holds
    /// this round's answer: the screen, another round's mirror, then the saved row.
    ///
    /// Whatever base wins, loop rounds the saved row holds and the base lacks
    /// are laid back in: a loop round that finished detached while this thread
    /// sat on screen is only in the saved row, and writing the screen's copy
    /// over it would drop that round.
    private func rebased(_ own: [Turn], answerID: UUID, threadID: UUID) -> [Turn] {
        let saved = history.first(where: { $0.id == threadID })?.turns ?? []
        guard let a = own.firstIndex(where: { $0.id == answerID }) else {
            return Self.addingLoopTurns(own, from: saved)
        }
        var candidates: [[Turn]] = []
        if threadHistoryID == threadID { candidates.append(turns) }
        candidates += inFlightRounds.reversed()
            .filter { $0.threadID == threadID && $0.answerID != answerID }
            .map(\.thread)
        if !saved.isEmpty { candidates.append(saved) }
        guard var merged = candidates.first(where: { base in
            base.contains { $0.id == answerID } && base.count >= own.count
        }) else { return Self.addingLoopTurns(own, from: saved) }
        var mine = [own[a]]
        if a > 0, own[a - 1].role == "user" { mine.append(own[a - 1]) }
        for turn in mine {
            if let i = merged.firstIndex(where: { $0.id == turn.id }) { merged[i] = turn }
        }
        return Self.addingLoopTurns(merged, from: saved)
    }

    /// `base` with every loop-round turn of `other` it lacks, each placed
    /// after the turn that precedes it in `other`. Only loop rounds are laid
    /// back: any other turn missing from `base` was removed on purpose (a
    /// regenerate, a deleted message).
    static func addingLoopTurns(_ base: [Turn], from other: [Turn]) -> [Turn] {
        var merged = base
        var present = Set(base.map(\.id))
        var anchor: UUID? = nil
        for turn in other {
            if present.contains(turn.id) {
                anchor = turn.id
                continue
            }
            guard turn.loopRound != nil, !turn.streaming else { continue }
            let at = anchor.flatMap { id in merged.firstIndex { $0.id == id } }.map { $0 + 1 }
                ?? merged.count
            merged.insert(turn, at: at)
            present.insert(turn.id)
            anchor = turn.id
        }
        return merged
    }

    /// Put a still-streaming round back on screen: restore its live snapshot to
    /// `turns`, adopt its thread id (so follow-ups keep updating the same Recent
    /// row), and pick `.load` vs `.result` by whether any answer text has landed
    /// yet (`.load` re-enters the thinking dots + rotating word, which a
    /// pre-token detached round still owns). From this instant
    /// `isOnScreen(answerID:)` is true again, so every subsequent chunk, source,
    /// and activity label flows straight to the panel — the same wiring as a
    /// round that never left the screen.
    private func attachInFlightRound(_ round: InFlightRound) {
        text = ""
        turns = round.thread
        threadHistoryID = round.threadID
        let hasAnswer = round.thread.contains { $0.id == round.answerID && !$0.text.isEmpty }
        mode = hasAnswer ? .result : .load
    }

    /// Land a reopening panel back on the page parked at the last close. Page
    /// flags restore verbatim; the thread needs care, because a round that was
    /// still streaming when the panel folded has since finished (or died)
    /// detached — a live one never reaches here, `attachInFlightRound` wins
    /// first. So for a non-idle snapshot: prefer the thread persisted to
    /// history under the same id (it carries the completed answer), fall back
    /// to the snapshot's own turns if they contain readable answer text, and
    /// give up to the idle prompt when the round died wordless — never restore
    /// `.load`, nothing would ever feed those thinking dots again.
    private func restoreParkedSession(_ parked: ParkedSession) {
        showSettings = parked.showSettings
        showWhatsNew = parked.showWhatsNew
        showHistory = parked.showHistory
        guard parked.mode != .idle else {
            text = parked.text
            return
        }
        if unifiedThreadsEnabled, isSubThreadID(parked.threadHistoryID) {
            text = parked.text
            return
        }
        let persisted = history.first(where: { $0.id == parked.threadHistoryID })?.turns
        var restored: [Turn]
        if let persisted, !persisted.isEmpty {
            restored = persisted
        } else if parked.turns.contains(where: { $0.role == "assistant" && !$0.text.isEmpty }) {
            restored = parked.turns
        } else {
            text = parked.text
            return
        }
        // A snapshot taken mid-stream may carry live-only flags; the stream is
        // over now, so a restored turn must not show a frozen caret or a stale
        // "searching…" line.
        for i in restored.indices {
            restored[i].streaming = false
            restored[i].toolActivity = nil
        }
        turns = restored
        threadHistoryID = parked.threadHistoryID
        text = parked.text
        // Restore the shortcut origin with the thread: `fullClose` cleared it, and
        // without handing it back the reopened answer would come up with a full
        // follow-up field where the user left a folded chip.
        fromPromptShortcut = parked.fromPromptShortcut
        // Hand the parked height measurement back BEFORE `open` flips and the
        // body mounts, so NotchBody's first frame already renders the correct
        // short-vs-clipped layout (see `lastMeasuredAnswerHeight`). A thread that
        // grew while closed (a detached round finishing) may exceed the parked
        // value — harmless: clipping is monotonic with height, so a parked
        // "clipped" stays clipped, and the rare short→long race just re-measures
        // one pass later, exactly like today.
        lastMeasuredAnswerHeight = parked.measuredAnswerHeight
        mode = .result
    }

    /// Replace the streaming assistant turn's text as chunks arrive. Looked up by
    /// id so an out-of-order or post-`newChat` chunk can't write into the wrong row.
    private func updateAnswer(id: UUID, text: String) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[i].text = text
    }

    /// Mark a turn as holding an error reason rather than model output, so
    /// `wireContext` filters it from every later request (XII-88).
    private func markTurnError(id: UUID) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[i].isError = true
    }

    /// End the thinking-dots phase for `id` — but only if `id` is the round that
    /// currently owns the flag, so a superseded round finishing can't switch the dots
    /// off under a newer one. Called on the first token and at every round terminus
    /// (success, cancel, error), so the dots clear exactly when this round stops
    /// thinking, whether or not its panel is still on screen.
    private func endThinking(for id: UUID) {
        guard thinkingAnswerID == id else { return }
        if thinking { thinking = false }
    }

    /// Clear the `streaming` flag on the assistant turn (its caret/typing cue can
    /// stop) without otherwise touching it. Also clears any lingering tool-activity
    /// line so a finished turn never shows "searching…".
    private func markFinished(id: UUID) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[i].streaming = false
        if turns[i].sentAt == nil { turns[i].sentAt = Date() }
        setThinkingActivity(nil, for: id)
    }

    /// Funnel the harness's transient tool-activity label (e.g. "Searching the web…")
    /// into the single `thinkingStatus` value so it *replaces* the rotating mood word
    /// rather than rendering as a second, parallel line. `nil` falls back to the word.
    private func updateActivity(id: UUID, label: String?, orb: OrbState) {
        guard isOnScreen(answerID: id) else { return }
        setThinkingActivity(label, orb: orb, for: id)
    }

    /// Append a search round's sources to the on-screen assistant turn (deduped by
    /// URL), so the source badge under the answer reflects every round.
    private func appendSources(id: UUID, _ newSources: [WebSource]) {
        guard let i = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[i].sources = Self.mergedSources(turns[i].sources, newSources)
    }

    /// Merge two source lists preserving order and dropping URL duplicates — the
    /// same dedup the snapshot and the on-screen turn both use so they agree.
    static func mergedSources(_ existing: [WebSource], _ incoming: [WebSource]) -> [WebSource] {
        var seen = Set(existing.map(\.url))
        var out = existing
        for s in incoming where !seen.contains(s.url) {
            seen.insert(s.url)
            out.append(s)
        }
        return out
    }

    /// Park a placeholder row for a brand-new thread the instant its question is
    /// submitted, so Recent shows the question (with a three-dot "answering…"
    /// marker) immediately instead of staying blank until the answer lands. Only
    /// the FIRST turn parks one — a follow-up streams into an already-present row.
    /// `persistThread` later replaces this same-id row in place with the finished
    /// item; `settlePending` removes it if the round produces nothing.
    private func parkPending(threadID: UUID, question: String, mainThread: Bool = false) {
        // Already have a row for this thread (the main thread re-run by
        // regenerate keeps its id): just flag it pending rather than inserting a
        // duplicate.
        if let i = history.firstIndex(where: { $0.id == threadID }) {
            history[i].pending = true
            return
        }
        var item = HistoryItem(id: threadID, q: question, a: "", t: Date())
        item.pending = true
        item.mainThread = mainThread
        item.subThread = !mainThread
        history.insert(item, at: 0)
        // Not saved to disk — a pending row carries no answer and must never
        // survive a relaunch. `persistThread` is what writes the settled row.
    }

    /// Drop a still-pending placeholder for a thread that ended with nothing to
    /// keep (pre-text failure / cancellation). A row that already settled into a
    /// real answer is left untouched — only an unfinished placeholder is removed.
    private func settlePending(_ threadID: UUID) {
        guard let i = history.firstIndex(where: { $0.id == threadID }), history[i].pending
        else { return }
        // A main thread with earlier rounds was only flagged pending by
        // `parkPending`; clear the flag instead of dropping the thread.
        if isProtectedMainThread(history[i]), !history[i].conversation.isEmpty {
            history[i].pending = false
            return
        }
        history.remove(at: i)
    }

    /// Called once a stream completes: persist the task's snapshot of the thread
    /// to history (one recent item per thread, updated in place as it grows).
    /// Runs whether or not the thread is still on screen — a round detached by
    /// `newChat`/`fullClose` lands here all the same, which is what makes backing
    /// out mid-answer safe. Built from the snapshot rather than the live `turns`,
    /// so whatever the screen shows by completion time can't cross into this
    /// thread's row. Skips empty results (e.g. a stream that errored before any
    /// text). The recent row shows the first question + latest answer; reopening
    /// it restores every turn.
    /// `service` is the one that answered the round; the title is generated on
    /// it. `nil` means the selected default.
    private func persistThread(_ thread: [Turn], threadID: UUID, answer ans: String,
                               answerID: UUID? = nil,
                               outOfCredit: Bool = false, licenseRequired: Bool = false,
                               service: AIService? = nil) {
        var thread = thread
        // A round telling the user a task's result carries the task's tag.
        if let answerID, let task = taskReportRounds.removeValue(forKey: answerID),
           let i = thread.firstIndex(where: { $0.id == answerID }) {
            // The user already knew everything the task's output says: the
            // round and its hidden note leave the thread, and nothing is sent.
            if Self.isSkipReply(thread[i].text) {
                var drop: Set<UUID> = [answerID]
                if i > 0, thread[i - 1].role == "user", thread[i - 1].hidesUserBubble {
                    drop.insert(thread[i - 1].id)
                }
                thread.removeAll { drop.contains($0.id) }
                if threadHistoryID == threadID { turns.removeAll { drop.contains($0.id) } }
                let previous = thread.last(where: { $0.role == "assistant" })?.text ?? ""
                persistThread(thread, threadID: threadID, answer: previous, service: service)
                return
            }
            thread[i].threadLink = task
            thread[i].threadReport = true
            thread[i].proactive = true
        }
        // Rounds already moved to a sub-thread stay out of this copy.
        thread = applyingThreadRelocations(thread)
        // The questions this round put to the user (`question_after_answer`), as their own
        // message under its answer; the task links then go between the two.
        thread = applyingRoundQuestions(thread, threadID: threadID, answerID: answerID)
        // Link lines to the tasks this round started, under its answer.
        thread = applyingTaskLinks(thread, threadID: threadID, answerID: answerID)
        // Report lines posted while this round streamed.
        if history.first(where: { $0.id == threadID })?.mainThread == true {
            thread = applyingSubThreadReports(thread)
        }
        // Another round's turn still marked streaming with no round behind it
        // must not be saved as live. This round's own turn is settled below.
        var live = Set(inFlightRounds.map(\.answerID))
        if let answerID { live.insert(answerID) }
        thread = Self.settlingDeadStreams(thread, live: live)
        mergeReactions(into: &thread)
        mergeCaptures(into: &thread)
        for turn in thread {
            turnReactions[turn.id] = nil; turnCaptures[turn.id] = nil; turnModelReactions[turn.id] = nil
        }
        let trimmed = ans.trimmingCharacters(in: .whitespacesAndNewlines)
        // No answer came back — the model returned nothing (a leaked tool call the
        // harness couldn't recover, an empty completion) or the stream died before
        // the first token. This used to DELETE the row, which took the user's
        // question with it: the thread vanished from Recent and, once the app quit,
        // there was no trace it had ever been asked. Keep the row and mark it
        // failed instead. The body is whatever reason the answer turn already
        // holds (the XII-85 error text), else a plain "no answer" line.
        let reactionOnly = trimmed.isEmpty && answerID.map { reactedRounds.contains($0) } == true
        if let answerID { reactedRounds.remove(answerID) }
        let failed = trimmed.isEmpty && !reactionOnly
        var body = reactionOnly
            ? (thread.last(where: { $0.role == "assistant" && !$0.isError })?.text ?? "")
            : trimmed
        // The round's own answer turn: another round on the thread may sit after it.
        let answerIndex = answerID.flatMap { id in thread.firstIndex(where: { $0.id == id }) }
            ?? thread.lastIndex(where: { $0.role == "assistant" })
        if failed {
            let reason = answerIndex.map { thread[$0].text }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            body = reason.isEmpty ? L("error.noAnswer") : reason
            // Settle the snapshot too, so reopening the row shows the same reason
            // rather than an empty bubble — and flag it `isError` so `wireContext`
            // keeps it out of the next round's wire copy (the model must never see
            // a failure line as something it once said).
            if let i = answerIndex {
                if thread[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    thread[i].text = body
                }
                thread[i].isError = true
                thread[i].streaming = false
            }
        }
        // A detached window following this thread freezes on the final state —
        // caret gone, no stale activity line — whatever happens below. Settled
        // after the patch above so a failed round mirrors the reason, not a blank.
        detachedThreadStores[threadID]?.settle(with: thread)

        let firstQ = thread.first(where: { $0.role == "user" })?.text ?? ""
        // One history entry per conversation: if this thread already has a row
        // (a follow-up), update it in place instead of inserting a duplicate, so
        // a long chat is a single recent row, not one per turn. Carry over any
        // previously generated title so follow-ups don't wipe it.
        let existing = history.first(where: { $0.id == threadID })
        let existingTitle = existing?.title
        var item = HistoryItem(id: threadID, q: firstQ, a: body, t: Date(), turns: thread)
        item.title = existingTitle
        item.failed = failed
        item.outOfCredit = failed && outOfCredit
        item.licenseRequired = failed && licenseRequired
        // A chat follow-up on a reopened agent thread updates the SAME row — it
        // must keep the row's agent identity (source, folder link, outcome,
        // resume handle) rather than silently demoting it to a plain `.ask`.
        if let existing {
            item.source = existing.source
            item.origin = existing.origin
            item.link = existing.link
            item.agentOutcome = existing.agentOutcome
            item.agentResume = existing.agentResume
            // A follow-up is typed from inside the thread — the run's result was
            // already read, so re-filing the row must not relight its bead.
            item.agentSeen = existing.agentSeen
            item.mainThread = existing.mainThread
            item.subThread = existing.subThread
        } else {
            item.subThread = true
        }
        if let i = history.firstIndex(where: { $0.id == threadID }) {
            history.remove(at: i)
        }
        history.insert(item, at: 0)
        if item.source == .agent, let store = detachedThreadStores[threadID] {
            store.agentFolderPath = item.link
            store.completedAt = item.t
        }
        // A loop round that ran detached on the thread on screen: the screen's
        // copy gets it too, so the next message sent from there carries it.
        if threadHistoryID == threadID, !turns.isEmpty {
            let refreshed = Self.addingLoopTurns(turns, from: thread)
            if refreshed.count != turns.count { turns = refreshed }
        }
        // No cap: the full archive is retained (see `persistCapture`).
        saveHistory()

        // A loop round in a sub-thread reports directly in the main thread.
        if !failed, !item.mainThread, item.source == .ask,
           let answerID, let answer = thread.first(where: { $0.id == answerID }),
           answer.loopRound != nil {
            postSubThreadReport(threadID: threadID, answer: answer)
        }

        // A background task's round: its report goes to the main thread.
        if let answerID, taskRuns[threadID]?.answerID == answerID {
            taskRoundSettled(threadID: threadID, answerID: answerID,
                             answer: thread.first(where: { $0.id == answerID }), failed: failed)
        }

        // The model filed this round in a sub-thread: move it there.
        if let answerID, let route = threadRoutes.removeValue(forKey: answerID) {
            if !failed, item.mainThread {
                relocateRound(answerID: answerID, mainID: threadID, route: route)
            }
        }

        // Derive a title from the actual conversation content so the recent list
        // doesn't just display the first user message — prompts like "总结一下"
        // would make many rows look identical. Runs detached so the UI is never
        // blocked; if it fails (offline, no key, timeout) the row falls back to
        // the first question.
        //
        // Regenerate as the thread drifts, but only at milestone rounds (every
        // other round, XII-88) — re-titling on EVERY follow-up fired one extra
        // full request per round, which doubles traffic on low-RPM free tiers
        // (Kimi/GLM/MiniMax) and can 429 the next real answer. A thread that
        // drifts to a new topic still gets re-titled within a round or two;
        // a missing title is always generated regardless of round parity.
        // A failed round has no answer to summarize, and spending a whole extra
        // request on the round that just failed is the wrong moment for it — the
        // row falls back to the question, which is exactly what it should show.
        let atMilestone = thread.count > 2 && thread.count % 4 == 0
        // A loop round does not retitle the thread: in a loop-born thread the
        // row shows the prompt, and in a conversation the round's topic is not
        // the conversation's.
        let loopTurn = thread.first?.loopRound != nil || thread.last?.loopRound != nil
        if !failed, !loopTurn, item.source == .ask {
            rememberFromRound(thread, threadID: threadID, service: service ?? ai)
        }
        // The copy thread keeps its fixed title.
        // A loop-born thread gets one title from its first round, so its row
        // does not show the loop's whole prompt.
        let loopBornUntitled = thread.first?.loopRound != nil && existingTitle == nil
        if !failed, !loopTurn || loopBornUntitled, threadID != copyThreadID,
           existingTitle == nil || atMilestone {
            let titleService = backgroundService(service ?? ai)
            // Simple mode skips the title request; the row shows the question.
            if !CustomProvider.isSimple(titleService) { Task { [weak self] in
                guard let self,
                      let title = await self.generateTitle(for: thread, service: titleService) else { return }
                await MainActor.run {
                    guard let index = self.history.firstIndex(where: { $0.id == threadID }) else { return }
                    self.history[index].title = title
                    self.saveHistory()
                }
            } }
        }
    }

    /// Fire the native "answer ready" banner for a round that finished detached
    /// (the user walked away — see the `walkedAway` gate at the call sites). Pulls
    /// whatever title `persistThread` already has for this thread (a follow-up
    /// carries one; a fresh thread's title is still generating, so it falls back to
    /// the question inside `NotificationService`). The tap reopens this thread.
    private func notifyAnswerReady(threadID: UUID, question: String, answer: String) {
        // Nothing was actually saved (empty answer) → no row to reopen, no banner.
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let title = history.first(where: { $0.id == threadID })?.title
        if RestingResult.shared.show(title?.isEmpty == false ? title! : question,
                                     failed: false) { return }
        NotificationService.shared.postAnswerReady(
            threadID: threadID, title: title, question: question, answer: answer)
    }

    /// When Memory is turned on: read the user's own lines from past Ask
    /// conversations and save the lasting facts in them. Runs once; a failed
    /// request is tried again on the next launch or the next time it is
    /// turned on.
    func scanHistoryForMemories() {
        scanClipboardForMemories()
        if UserMemory.shared.enabled, !UserDefaults.standard.bool(forKey: "memory.tidyV1") {
            UserDefaults.standard.set(true, forKey: "memory.tidyV1")
            tidyMemory()
        }
        let memory = UserMemory.shared
        guard memory.enabled, !memory.historyScanDone, !memory.scanning, !(ai is StubAIService) else { return }
        var lines: [String] = []
        var total = 0
        scan: for item in history where item.source == .ask {
            for turn in item.conversation where turn.role == "user" && !turn.isLocal && !turn.hidesUserBubble {
                var text = turn.text
                if let quote = Self.quoteEnvelope(in: text) ?? Self.fileEnvelopeQuote(in: text) {
                    text = quote.instruction
                }
                text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count >= 4 else { continue }
                let line = "- " + String(text.prefix(300))
                total += line.count
                if total > 12_000 { break scan }
                lines.append(line)
            }
        }
        guard !lines.isEmpty else {
            memory.finishScan([])
            return
        }
        memory.beginScan()
        let service = backgroundService(ai)
        let prompt = lines.joined(separator: "\n")
        Task {
            var reply = ""
            var failed = false
            do {
                let chunks = NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.memory)
                ) {
                    service.stream(system: memoryExtractSystemPrompt,
                                   messages: [ChatMessage(role: "user", content: prompt)])
                }
                for try await chunk in chunks { reply += chunk }
            } catch {
                failed = true
            }
            let facts = reply.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("- ") else { return nil }
                return String(line.dropFirst(2))
            }
            await MainActor.run {
                memory.finishScan(failed ? nil : facts)
                if !failed, !facts.isEmpty { self.tidyMemory() }
            }
        }
    }

    /// When Memory is on: go through the copies already in clipboard history
    /// once, and file the ones worth keeping in the memory folder, one by one
    /// on the model's judgment. New copies are judged as they come
    /// (`senseRemember`). A failed request is tried again next time.
    func scanClipboardForMemories() {
        let memory = UserMemory.shared
        let key = "memory.clipboardScanDone"
        guard ClipboardHistory.shared.feedsMemory, !UserDefaults.standard.bool(forKey: key),
              !clipboardScanRunning, !(ai is StubAIService) else { return }
        // The last week only: history can now run to months, and one request
        // stays within the 20,000 characters below.
        let entries = ClipboardHistory.shared.recent(days: 7, limit: 200)
        guard !entries.isEmpty else {
            UserDefaults.standard.set(true, forKey: key)
            return
        }
        var lines: [String] = []
        var total = 0
        for entry in entries {
            let text = String(entry.text.prefix(1_000))
            let line = "--- copied \(entry.lastCopiedAt.formatted(date: .abbreviated, time: .omitted))\n\(text)"
            total += line.count
            if total > 20_000 { break }
            lines.append(line)
        }
        clipboardScanRunning = true
        let service = backgroundService(ai)
        let prompt = "Memory folder:\n\(memory.promptContents)\n\nCopies:\n" + lines.joined(separator: "\n")
        Task { [weak self] in
            var reply = ""
            var failed = false
            do {
                let chunks = NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.memory)
                ) {
                    service.stream(system: memoryClipboardSystemPrompt,
                                   messages: [ChatMessage(role: "user", content: prompt)])
                }
                for try await chunk in chunks { reply += chunk }
            } catch {
                failed = true
            }
            await MainActor.run {
                self?.clipboardScanRunning = false
                // Turned off meanwhile, or the reply is unreadable: try next time.
                guard !failed, memory.enabled, let ops = Self.parseMemoryEdits(reply) else { return }
                for op in ops {
                    if case .write(let file, let content) = op { memory.write(file, content: content) }
                }
                UserDefaults.standard.set(true, forKey: key)
                if !ops.isEmpty { self?.tidyMemory() }
            }
        }
    }
    private var clipboardScanRunning = false

    /// Reorganise the whole memory folder into a few subject files in a few
    /// folders, with lines that only record history rewritten as the fact or
    /// dropped. Runs after a bulk import (past conversations, clipboard
    /// history) and once for folders written before these rules.
    func tidyMemory() {
        guard UserMemory.shared.enabled, !memoryTidying, !UserMemory.shared.entries.isEmpty else { return }
        memoryTidying = true
        Task {
            _ = await editMemory(instruction: """
            Reorganise the whole folder by the rules above: move every fact into \
            the subject file and folder it belongs to, merge duplicates, rewrite \
            lines that record what was copied or asked as the lasting fact they \
            show, or drop them if they show none. Delete every file you emptied \
            or merged away.
            """)
            memoryTidying = false
        }
    }
    private var memoryTidying = false

    /// After every finished Ask round: the model reads the exchange and files
    /// whatever in it is worth keeping, without waiting for the answering model
    /// to call `memory_write` itself. Each file it touches puts an "Updated
    /// memory" line under the answer, with undo. Skipped when the round already
    /// wrote memory. Runs on the model that answered the round (`service`),
    /// not the background model: a correction the user makes mid-task has to
    /// reach the memory file it contradicts. Jev decides first whether the
    /// round is worth the request (`NoNoAccount.checkMemory`).
    private func rememberFromRound(_ thread: [Turn], threadID: UUID, service: AIService) {
        let memory = UserMemory.shared
        guard memory.enabled, !(ai is StubAIService),
              let answer = thread.last, answer.role != "user", !answer.isError,
              !answer.captures.contains(where: { $0.kind == .memory }),
              let question = thread.last(where: { $0.role == "user" && !$0.isLocal }) else { return }
        let exchange = "User: \(question.text.prefix(4_000))\n\nAssistant: \(answer.text.prefix(4_000))"
        let prompt = "Memory folder:\n\(memory.promptContents(relevantTo: exchange))\n\nThe exchange:\n\(exchange)"
        // A small self-hosted model answers one request at a time; a memory
        // pass would hold up the next question.
        guard !(service is StubAIService), !CustomProvider.isSimple(service) else { return }
        let answerID = answer.id
        // Jev first: the pass runs on the answering model and is billed like
        // it, so an exchange Jev scores as holding nothing to keep or correct
        // is skipped. No verdict (offline, no token, a failure) runs the pass.
        let jevQuestion = String(question.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
        let jevAnswer = String(answer.text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500))
        let askJev = !jevQuestion.isEmpty && !jevAnswer.isEmpty
            && !ClipPrivacy.containsSecret(jevQuestion) && !ClipPrivacy.containsSecret(jevAnswer)
        let account = NoNoAccount.shared
        Task { [weak self] in
            if askJev, let verdict = await account.checkMemory(question: jevQuestion, answer: jevAnswer),
               verdict.verdict == "skip" {
                return
            }
            var reply = ""
            do {
                let chunks = NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.memory)
                ) {
                    service.stream(system: memoryRoundSystemPrompt,
                                   messages: [ChatMessage(role: "user", content: prompt)])
                }
                for try await chunk in chunks { reply += chunk }
            } catch {
                return
            }
            await MainActor.run {
                guard let self, memory.enabled, let ops = Self.parseMemoryEdits(reply) else { return }
                for op in ops {
                    let file: String
                    switch op {
                    case .write(let f, _), .delete(let f): file = f
                    }
                    guard let name = UserMemory.safeName(file) else { continue }
                    let before = MemoryFileBefore(file: name, text: memory.read(name))
                    switch op {
                    case .write(_, let content):
                        guard memory.write(name, content: content) == nil else { continue }
                    case .delete:
                        guard memory.remove(name) else { continue }
                    }
                    if let data = try? JSONEncoder().encode(before),
                       let link = String(data: data, encoding: .utf8) {
                        self.attachSettledCapture(Turn.Capture(kind: .memory, link: link),
                                                  answerID: answerID, threadID: threadID)
                    }
                }
            }
        }
    }

    /// Add a capture line to an answer whose round already settled: on screen
    /// if the thread is showing, and in its Recent row.
    private func attachSettledCapture(_ capture: Turn.Capture, answerID: UUID, threadID: UUID) {
        if let i = turns.firstIndex(where: { $0.id == answerID }) {
            withAnimation(.spring(response: 0.36, dampingFraction: 1)) {
                turns[i].captures.append(capture)
            }
        }
        guard let h = history.firstIndex(where: { $0.id == threadID }) else { return }
        var thread = history[h].conversation
        guard let t = thread.firstIndex(where: { $0.id == answerID }) else { return }
        thread[t].captures.append(capture)
        history[h].turns = thread
        saveHistory()
    }

    /// Ask the model that answered the round (`service`) to summarize the
    /// conversation into a short title. Returns `nil` when offline (stub),
    /// unconfigured, or the request fails, so the UI can always fall back to the
    /// first user message.
    /// The service for work the app does on its own: titles, shortcut names,
    /// memory. On Notchi Balance it runs on `NoNoAccount.backgroundModel`,
    /// which the gateway does not bill for these surfaces, so it works with an
    /// empty balance. Any other provider runs it on the service as given.
    private func backgroundService(_ service: AIService) -> AIService {
        guard let nono = service as? OpenAICompatAIService, nono.provider == .nono else { return service }
        return AppDelegate.makeService(provider: .nono, apiKey: nono.apiKey, model: NoNoAccount.backgroundModel)
    }

    /// The service `ProactiveEngine` runs generation on: always the user's
    /// selected model. Nil when no model is set up.
    var proactiveService: AIService? {
        ai is StubAIService ? nil : ai
    }

    private func generateTitle(for thread: [Turn], service: AIService) async -> String? {
        guard !(service is StubAIService) else { return nil }

        // Only the tail of the conversation, size-capped (XII-88): a title should
        // reflect where the chat *went*, so the last few rounds are the right
        // input anyway — and the cap keeps a long thread from ballooning this
        // side request. Skips turns that never became real answers (a superseded
        // round's empty turn, an error card's reason text).
        var transcript = ""
        for turn in thread.suffix(6) {
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || turn.isError || turn.isLocal { continue }
            let label = turn.role == "user" ? "User" : "Assistant"
            transcript += "\(label): \(body)\n"
        }
        let prompt = String(transcript.suffix(4000))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }

        do {
            var title = ""
            let chunks = NoNoRequestContext.$current.withValue(
                NoNoRequestContext(surface: NoNoRequestContext.title)
            ) {
                service.stream(
                    system: titleSystemPrompt,
                    messages: [ChatMessage(role: "user", content: prompt)])
            }
            for try await chunk in chunks {
                title += chunk
            }
            let cleaned = title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^[\"']+|[\"']+$", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\n", with: " ")
            guard !cleaned.isEmpty else { return nil }
            return cleaned
        } catch {
            return nil
        }
    }

    /// The menu bar chat pins itself. When an answer finishes on the card, and
    /// when the card opens on a recent exchange, the pin is decided from the
    /// question and the answer:
    ///
    /// - The answer is something to work from in another app — a fenced code
    ///   block or three or more numbered steps (`answerIsWorkedFrom`): pinned,
    ///   whatever Jev says. The pointer leaves to the terminal or the editor
    ///   and comes back for the next step.
    /// - Otherwise Jev's follow-up check (`checkFollowUp`): `suggest` pins,
    ///   `skip` takes an automatic pin off. No verdict (no token, a failure,
    ///   a credential in the text) changes nothing.
    ///
    /// It does not pin when the user took Jev's pin off earlier in this thread
    /// (`autoPinDeclinedThreads`), when the user set or removed the pin by
    /// hand, or for an error. An automatic pin lapses after
    /// `autoPinIdleLimit` with the pointer away (`scheduleAutoPinLapse`).
    /// Whichever model answered, the text goes to the
    /// decision model the user picked (the gateway's Jev by default). The
    /// newest judgement wins.
    private func judgeCardPin(question: String, answer: String, threadID: UUID?) {
        guard Self.jevAutoPinEnabled else { return }
        guard let shown = activeDisplay, isCornerDisplay(shown) else { return }
        guard !(isAnswerPinned && !pinIsAuto) else { return }
        if let threadID, autoPinDeclinedThreads.contains(threadID) { return }
        let jevQuestion = String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
        let jevAnswer = String(answer.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500))
        guard !jevQuestion.isEmpty, !jevAnswer.isEmpty else { return }

        if Self.answerIsWorkedFrom(answer) {
            cardPinPendingID = nil
            setAutoPin(true)
            collapseOnLeave(from: activeDisplay)
            return
        }
        guard DecisionModel.usesOwn || NoNoAccount.shared.hasToken,
              !ClipPrivacy.containsSecret(jevQuestion),
              !ClipPrivacy.containsSecret(jevAnswer) else { return }

        let token = UUID()
        cardPinPendingID = token
        // The leave hold ends even if the verdict never comes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.cardPinPendingID == token else { return }
            self.cardPinPendingID = nil
            self.collapseOnLeave(from: self.activeDisplay)
        }
        Task { [weak self] in
            let verdict = await NoNoAccount.shared.checkFollowUp(question: jevQuestion, answer: jevAnswer)
            await MainActor.run {
                guard let self, self.cardPinPendingID == token else { return }
                self.cardPinPendingID = nil
                switch verdict?.verdict {
                case "suggest": self.setAutoPin(true)
                case "skip":    self.setAutoPin(false)
                default:        break
                }
                self.collapseOnLeave(from: self.activeDisplay)
            }
        }
    }

    /// Jev pinning answers on the card (Settings → Appearance). Off by default.
    static let jevAutoPinKey = "jev.autoPin"
    static var jevAutoPinEnabled: Bool {
        UserDefaults.standard.object(forKey: "jev.autoPin") as? Bool ?? false
    }

    /// Sets or removes an automatic pin. A pin the user set is never touched.
    private func setAutoPin(_ pinned: Bool) {
        if pinned {
            guard !isAnswerPinned else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                isAnswerPinned = true
                pinIsAuto = true
            }
            scheduleAutoPinLapse()
        } else {
            guard isAnswerPinned, pinIsAuto else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                isAnswerPinned = false
                pinIsAuto = false
            }
        }
    }

    /// How long an automatic pin holds the card with the pointer away from it.
    static let autoPinIdleLimit: TimeInterval = 10 * 60

    /// Takes an automatic pin off once the pointer has stayed away from the
    /// card for `autoPinIdleLimit`, and folds the card. The pointer over the
    /// card when the time is up starts the wait again.
    private func scheduleAutoPinLapse() {
        let token = UUID()
        autoPinLapseID = token
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoPinIdleLimit) { [weak self] in
            guard let self, self.autoPinLapseID == token,
                  self.isAnswerPinned, self.pinIsAuto else { return }
            if self.pointerInsideIsland(on: self.activeDisplay, slop: 2) == true
                || Date().timeIntervalSince(self.lastEditAt) < Self.autoPinIdleLimit {
                self.scheduleAutoPinLapse()
                return
            }
            self.setAutoPin(false)
            self.collapseOnLeave(from: self.activeDisplay)
        }
    }

    /// An answer the user is likely to work from in another app: it has a
    /// fenced code block, or three or more numbered steps.
    static func answerIsWorkedFrom(_ answer: String) -> Bool {
        if answer.contains("```") { return true }
        var steps = 0
        for line in answer.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            let digits = trimmed.prefix(while: \.isNumber)
            guard !digits.isEmpty, digits.count <= 2 else { continue }
            let rest = trimmed.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") || rest.hasPrefix("、") {
                steps += 1
                if steps >= 3 { return true }
            }
        }
        return false
    }

    /// The thread the card shows: the one on screen, else the main thread.
    private var cardThreadID: UUID? {
        turns.isEmpty ? mainThreadPeek?.item.id : threadHistoryID
    }

    /// An answer finished on the card.
    private func judgeCardPin(for thread: [Turn], answerID: UUID, threadID: UUID, answeredBy: AIService) {
        guard !(answeredBy is StubAIService) else { return }
        guard let answer = thread.last(where: { $0.id == answerID }), !answer.isError else {
            collapseOnLeave(from: activeDisplay)
            return
        }
        let question = thread.last(where: { $0.role == "user" && !$0.isLocal })?.text ?? ""
        judgeCardPin(question: question, answer: answer.text, threadID: threadID)
        // No judgement ran (no question, a pin the user set, a declined
        // thread): the leave held while the answer came runs now.
        if cardPinPendingID == nil { collapseOnLeave(from: activeDisplay) }
    }

    /// How recent the last exchange must be for the card's open to judge it.
    /// An older thread is not one the user is in the middle of.
    static let cardPinOpenWindow: TimeInterval = 30 * 60

    /// The card opened: its last exchange, when it is recent.
    func judgeCardPinOnOpen(thread: [Turn]) {
        if turns.isEmpty {
            guard let peek = mainThreadPeek, peek.live == nil,
                  Date().timeIntervalSince(peek.item.t) < Self.cardPinOpenWindow else { return }
        }
        guard let answer = thread.last(where: { $0.role == "assistant" && !$0.streaming && !$0.isError }),
              let index = thread.firstIndex(where: { $0.id == answer.id }),
              let question = thread[..<index].last(where: { $0.role == "user" && !$0.isLocal })
        else { return }
        judgeCardPin(question: question.text, answer: answer.text, threadID: cardThreadID)
    }

    /// Predict the user's next question after a finished round and store it in
    /// `nextQuestions` under that answer, on screen or not.
    ///
    /// It runs on the model that answered the round (`answeredBy`). A round
    /// answered by Notchi's own models asks Jev first whether the exchange is
    /// worth it: a `skip` ends here, and no verdict (failure, or a credential in
    /// the text) generates anyway. A round answered by the user's own key or CLI
    /// skips Jev and nothing goes through the gateway: the prompt tells the
    /// model to output nothing when the exchange reads as finished. Failure or
    /// an empty reply leaves the default placeholder.
    private func predictNextQuestion(for thread: [Turn], answerID: UUID, answeredBy: AIService) {
        guard !(answeredBy is StubAIService) else { return }
        let account = NoNoAccount.shared
        let ownModel = (answeredBy as? OpenAICompatAIService)?.provider != .nono
        guard ownModel || account.hasToken else { return }
        var transcript = ""
        for turn in thread.suffix(6) {
            let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || turn.isError || turn.isLocal { continue }
            let label = turn.role == "user" ? "User" : "Assistant"
            transcript += "\(label): \(body)\n"
        }
        let prompt = String(transcript.suffix(4000))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let asked = Set(thread.filter { $0.role == "user" }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let lastQuestion = thread.last(where: { $0.role == "user" && !$0.isLocal })?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lastAnswer = thread.last(where: { $0.id == answerID })?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let jevQuestion = String(lastQuestion.prefix(1500))
        let jevAnswer = String(lastAnswer.suffix(1500))
        let askJev = !ownModel && !jevQuestion.isEmpty && !jevAnswer.isEmpty
            && !ClipPrivacy.containsSecret(jevQuestion) && !ClipPrivacy.containsSecret(jevAnswer)

        let service = answeredBy
        Task { [weak self] in
            if askJev, let verdict = await account.checkFollowUp(question: jevQuestion,
                                                                 answer: jevAnswer),
               verdict.verdict == "skip" {
                return
            }
            var reply = ""
            do {
                let chunks = NoNoRequestContext.$current.withValue(
                    NoNoRequestContext(surface: NoNoRequestContext.suggest)
                ) {
                    service.stream(
                        system: nextQuestionSystemPrompt,
                        messages: [ChatMessage(role: "user", content: prompt)])
                }
                for try await chunk in chunks { reply += chunk }
            } catch {
                return
            }
            // One line, no wrapping quotes. Anything long is not the short
            // question the prompt asked for, so it is dropped, not truncated.
            let line = reply
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines).first ?? ""
            // The model's way of saying there is no next message.
            if line == "SKIP" { return }
            // A decision the answer waits on: tap-to-send replies instead.
            if line.uppercased().hasPrefix("CHOICES:") {
                let options = line.dropFirst("CHOICES:".count)
                    .components(separatedBy: CharacterSet(charactersIn: "|｜"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "^[\"'“”「」]+|[\"'“”「」]+$", with: "",
                                              options: .regularExpression) }
                    .filter { !$0.isEmpty }
                var seen = Set<String>()
                let unique = options.filter { seen.insert($0).inserted }
                guard !unique.isEmpty else { return }
                await MainActor.run {
                    guard let self, self.suggestFollowUpEnabled else { return }
                    self.quickReplies[answerID] = Array(unique)
                }
                return
            }
            let cleaned = line
                .replacingOccurrences(of: "^[\"'“”「」]+|[\"'“”「」]+$", with: "",
                                      options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= 60, !asked.contains(cleaned) else { return }
            await MainActor.run {
                guard let self, self.suggestFollowUpEnabled else { return }
                self.nextQuestions[answerID] = cleaned
            }
        }
    }

    /// Debug-only: drop a finished Q/A onto the screen as a one-exchange thread,
    /// so the result view (and its markdown renderer) can be inspected at launch
    /// without a live backend. `sources` decorates the answer with citation chips
    /// and `usedClipboard` marks the question as clipboard-enriched, so those
    /// real states can be screenshotted too. Used by the `NOTCH_DEMO` env path
    /// in `AppDelegate`.
    func seedDemo(question: String, answer: String,
                  sources: [WebSource] = [], usedClipboard: Bool = false) {
        var user = Turn(role: "user", text: question)
        user.usedClipboard = usedClipboard
        var ai = Turn(role: "assistant", text: answer)
        ai.sources = sources
        turns = [user, ai]
        mode = .result
    }

    /// Debug-only: put a line into the idle input exactly as if typed, so the
    /// destination pill ("Ask" / "Note" / "Remind") shows the routing for
    /// screenshots. `route` pins the destination via the same override Tab uses,
    /// so the pill reads the intended verb regardless of the classifier's take.
    /// The set is delayed a beat so the prompt field is mounted when the text
    /// lands. Used by the `NOTCH_DEMO_INPUT` env path.
    func seedDemoInput(_ line: String, route: Panel? = nil) {
        mode = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.text = line
            if let route { self?.manualPanelOverride = route }
            // A programmatic set while the field has focus leaves the whole line
            // selected; park the caret at the end so the shot reads mid-typing.
            DispatchQueue.main.async {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    editor.setSelectedRange(NSRange(location: (line as NSString).length, length: 0))
                }
            }
        }
    }

    /// Debug-only: park a finished exchange where `adoptDetachedThread` will find
    /// it and hand back its thread id, so a pointer window can be posed on a real
    /// answer without a live backend. Used by the `NOTCH_DEMO_FORCE=answer` env
    /// path in `AppDelegate`.
    func seedDemoDetachedThread(question: String, answer: String) -> UUID {
        let id = UUID()
        var seeded = [Turn(role: "user", text: question)]
        // An empty answer is the "still thinking" pose — the card stands with the
        // question attached and nothing under it yet.
        if !answer.isEmpty { seeded.append(Turn(role: "assistant", text: answer)) }
        turns = seeded
        threadHistoryID = id
        mode = .result
        return id
    }

    /// Debug-only: show the "Added to Notes/Reminders" capture cue WITHOUT the
    /// 1.7s auto-clear, so the post-capture state holds still for screenshots.
    /// Used by the `NOTCH_DEMO_SAVED` env path.
    func seedDemoSaved(toReminders: Bool) {
        lastSavedToReminders = toReminders
        lastSavedNote = toReminders ? L("feedback.addedReminders", "") : L("feedback.addedNotes")
    }

    /// Debug-only: seed a long multi-turn thread so the result view's scrolling and
    /// edge fades can be inspected at launch without clicking. Used by the
    /// `NOTCH_DEMO_THREAD` env path in `AppDelegate`.
    /// `NOTCH_DEMO_TURNS`: alternating user / assistant lines joined by "||".
    /// Screenshot aid only.
    func seedDemoTurns(_ raw: String) {
        let parts = raw.components(separatedBy: "||")
        turns = parts.enumerated().map { i, t in
            Turn(role: i % 2 == 0 ? "user" : "assistant", text: t)
        }
        mode = .result
    }

    func seedDemoThread() {
        turns = [
            Turn(role: "user", text: "小米 ceo 是谁"),
            Turn(role: "assistant", text: "小米公司的创始人兼首席执行官（CEO）是**雷军**。他自 2010 年公司创立起便担任这一职务，并持续领导小米的发展。"),
            Turn(role: "user", text: "cfo 呢"),
            Turn(role: "assistant", text: "小米集团首席财务官（CFO）是**林世伟**。他于 2020 年加入小米，此前曾在金融机构有丰富的工作经验。"),
            Turn(role: "user", text: "其他高管呢"),
            Turn(role: "assistant", text: "小米其他主要高管包括：\n\n- **卢伟冰**：集团总裁，兼任国际业务部总裁、分管手机部、生态链部等多个关键部门。\n- **曾学忠**：集团高级副总裁，兼任手机部总裁。\n- **王翔**：高级顾问，前集团总裁。\n- **颜克胜**：集团副总裁，负责质量委员会和采购委员会。\n\n这些高管共同组成了小米的管理层核心。"),
            Turn(role: "user", text: "雷军是哪里人"),
            Turn(role: "assistant", text: "雷军出生于**湖北省仙桃市**，1969 年出生。他毕业于武汉大学计算机系。"),
            Turn(role: "user", text: "他还创办过别的公司吗"),
            Turn(role: "assistant", text: "是的。雷军在创办小米之前，曾长期担任**金山软件**的高管乃至 CEO，并参与创办了**卓越网**（后被亚马逊收购）。他也是知名的天使投资人，通过**顺为资本**投资了大量科技公司。"),
        ]
        mode = .result
    }

    // MARK: - History

    /// Reopen a conversation by its history id — the path a tapped answer
    /// notification takes. Finds the matching (settled) Recent row and routes it
    /// through `openHistory`, so the panel lands straight on that thread's detail
    /// view. No-op if the row is gone or still pending. The caller (AppDelegate)
    /// must already have summoned the panel open on a screen.
    func openThread(id: UUID) {
        guard let item = history.first(where: { $0.id == id }), !item.pending else { return }
        openHistory(item)
    }

    /// A chat loop's task row, tapped. In unified-threads mode a loop lives in
    /// its own sub-thread, so it opens in the right-side drawer on top of the
    /// main thread instead of replacing the notch full-screen. Otherwise a live
    /// round reattaches to the screen or opens like any Recent row.
    func openLoopThread(id: UUID) {
        if unifiedThreadsEnabled, isSubThreadID(id), openSubThread(id) {
            return
        }
        if let round = inFlightRounds.first(where: { $0.threadID == id }) {
            askComposeImages = []
            showHistory = false
            highlightedHistoryIndex = nil
            attachInFlightRound(round)
            return
        }
        openThread(id: id)
    }

    /// Consume the "finished while you weren't looking" bead on an agent row.
    /// Called from every surface that puts a record's transcript on screen — the
    /// split list's selection (including the row it lands on by itself), a
    /// reopened thread, and the transient status row a tap retires. Only a
    /// successful run's bead is news; failure and cancellation stay marked, so
    /// nothing else about the row changes here.
    func markAgentSeen(id: UUID?) {
        guard let id,
              let i = history.firstIndex(where: { $0.id == id }),
              history[i].source == .agent,
              history[i].agentOutcome == "success",
              !history[i].agentSeen else { return }
        history[i].agentSeen = true
        saveHistory()
    }

    func openHistory(_ item: HistoryItem) {
        openedFromNotification = false
        // Opening a saved thread replaces the idle draft; its unsent attachments
        // must not hide off-screen and ride the next follow-up by surprise.
        askComposeImages = []
        droppedFiles = []
        // In unified-threads mode, sub-threads (including loop threads) always
        // open in the right-side drawer on top of the main thread, never
        // full-screen in place of it.
        if unifiedThreadsEnabled, isSubThreadID(item.id), openSubThread(item.id) {
            return
        }
        // Still answering: this row is a placeholder whose live stream runs
        // detached — reattach the stream to the screen (the same move as
        // hovering the busy notch) so tapping the row lands on the answer as
        // it writes; the `inFlightRounds` mirror carries everything streamed so
        // far. A pending row with no live round behind it (the round is settling
        // this very instant) stays a no-op; it becomes a normal row momentarily.
        if item.pending {
            guard let round = inFlightRounds.first(where: { $0.threadID == item.id }) else { return }
            showHistory = false
            highlightedHistoryIndex = nil
            attachInFlightRound(round)
            return
        }

        // A Note/Reminder capture has no AI answer to reopen — it lives in Apple
        // Notes/Reminders. Tapping the ROW body must NOT switch the user out to
        // another app: they opened the notch expecting to stay here, and a silent
        // jump to Notes/Reminders yanks them somewhere they didn't ask to go. The
        // jump lives on a dedicated trailing button instead (`openCaptureInApp`),
        // so leaving the app is always a deliberate, separate tap. Here the row
        // body is a no-op for captures — the list stays open, nothing switches.
        guard item.source.isThread else { return }

        showHistory = false
        highlightedHistoryIndex = nil
        markAgentSeen(id: item.id)

        text = ""
        // Restore the whole thread, and adopt this item's id so a follow-up on the
        // reopened conversation updates the same recent row rather than forking a
        // new one. (Legacy single-Q/A items rebuild a two-turn thread.)
        turns = item.conversation
        threadHistoryID = item.id
        // A reopened thread that rode an image puts it back on the wire, so a
        // follow-up ("so how do I fix it?") still sees the screenshot the thread
        // started from instead of asking about nothing. The saved JPEG is already
        // the downsampled one that went out the first time. Only when the model on
        // duty now reads images at all — a text-only model gets the thread's text.
        threadImages = activeModelSupportsVision ? Self.parkedImages(for: item) : nil
        mode = .result
    }

    /// Whether a follow-up composed directly from the split history detail can
    /// carry an image. Agent records follow their resumable CLI engine; ordinary
    /// Ask records follow the active chat model.
    func historyThreadSupportsImages(_ item: HistoryItem) -> Bool {
        if item.source == .agent,
           let raw = item.agentResume?.engine,
           let engine = AgentEngine(rawValue: raw),
           engine.isAvailable {
            return engine.supportsImageInput
        }
        return activeModelSupportsVision
    }

    /// Images a saved thread carries, rebuilt from the history image store.
    private static func parkedImages(for item: HistoryItem)
        -> (threadID: UUID, images: [ChatImage])?
    {
        // The main thread's opening question is whatever was asked first, maybe
        // weeks ago. Its pictures riding along would re-send them with every later
        // question, and an image on the wire turns the tools off for the round.
        guard !item.mainThread else { return nil }
        let files = item.conversation.first(where: { $0.role == "user" })?.imageFiles ?? []
        let images = files.compactMap { file -> ChatImage? in
            guard let jpeg = try? Data(contentsOf: historyImageURL(file)) else { return nil }
            return ChatImage(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg")
        }
        guard !images.isEmpty else { return nil }
        return (threadID: item.id, images: images)
    }

    /// Jump a Note/Reminder capture out to its app — the DELIBERATE exit, fired
    /// only by the row's trailing "open in app" button, never by tapping the row
    /// body (which stays put; see `openHistory`). Switching apps is a decision the
    /// user makes on purpose, so it has its own control. No-op for `.ask` rows.
    func openCaptureInApp(_ item: HistoryItem) {
        guard !item.source.isThread else { return }
        openCapture(item)
        // Attention is moving to Notes/Reminders — hard-close the panel behind it
        // so the notch doesn't hang unfurled over the app the user just jumped to.
        // The Notchi window stays where the user put it.
        if !holdsWorkspace { fullClose() }
    }

    /// Jump from a Recent row straight to the note/reminder it created.
    ///
    /// Two tiers, so a jump never dead-ends:
    ///   1. With a stored `link`, open that exact item — Notes via AppleScript
    ///      `show` (the `link` is the note's `x-coredata://` id), Reminders via
    ///      the `x-apple-reminderkit://` URL. A stale link (item deleted in the
    ///      app, or the undocumented Reminders scheme stops resolving) fails
    ///      quietly *inside* the app and lands the user on its current view.
    ///   2. Without a link — captures saved before this feature shipped, or a
    ///      save that returned no identifier — just bring the destination app
    ///      forward by its bundle id, so an old row still goes *somewhere* useful
    ///      rather than doing nothing.
    private func openCapture(_ item: HistoryItem) {
        openCapture(source: item.source, link: item.link)
    }

    private func openCapture(source: HistoryItem.Source, link: String?) {
        switch source {
        case .note:
            if let id = link, !id.isEmpty {
                if id.hasPrefix("x-coredata://") {
                    // Apple Notes capture. `show` can fail on a stale id (note
                    // deleted, or a Core Data id synced from another device) or
                    // revoked Automation access — when it does, don't dead-end:
                    // fall back to Notes' main window so the tap still lands the
                    // user *somewhere*.
                    NotesService.showNote(id: id) { [weak self] ok in
                        if !ok { self?.openApp(bundleID: "com.apple.Notes") }
                    }
                } else {
                    // Markdown capture: the link is the day file's absolute path.
                    // Open it in the default editor; if the file has been moved or
                    // deleted, reveal the folder instead so the jump still lands.
                    if FileManager.default.fileExists(atPath: id) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: id))
                    } else {
                        FileNotesService.revealFolder()
                    }
                }
            } else {
                // Link-less legacy row: no way to know which destination filed it,
                // so land on wherever notes go *now* — the least surprising target.
                switch NoteDestination.current {
                case .appleNotes:     openApp(bundleID: "com.apple.Notes")
                case .markdownFolder: FileNotesService.revealFolder()
                }
            }
        case .reminder:
            if let link, let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            } else {
                openApp(bundleID: "com.apple.reminders")
            }
        case .ask, .agent:
            break   // threads — handled by openHistory; never reached here
        }
    }

    /// Bring an app forward by bundle id — the no-deep-link fallback. Uses the
    /// modern `openApplication(at:configuration:)` since `launchApplication` is
    /// deprecated; resolving the URL first keeps it a no-op if the app is missing.
    private func openApp(bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Shell-style history recall (↑/↓ fill the input)

    /// ↑ on the idle prompt: pull the previous question straight into the input,
    /// the way a shell's up-arrow recalls the last command. The first press (from
    /// an empty box) fills the most recent question; each further ↑ steps one item
    /// older, clamping at the oldest. Returns `true` when it filled the box, so the
    /// field swallows the key; `false` (no history, or already at the oldest) lets
    /// ↑ do its usual thing.
    @discardableResult
    func recallPreviousQuestion() -> Bool {
        let questions = recallQuestions
        guard !questions.isEmpty else { return false }
        // Clamp the resume point in case `history` shrank since the last step, then
        // advance one older. `guard` catches "already at the oldest" (no-op).
        let current = min(historyRecallIndex ?? -1, questions.count - 1)
        let next = current + 1
        guard next < questions.count else { return false }   // already at the oldest
        fillRecall(at: next, in: questions)
        pulseRecall(.older)
        return true
    }

    /// ↓ while recalling: step back toward the newest question. Stepping past the
    /// newest clears the box (back to where the user started), ending the session.
    /// Returns `true` while a recall session is live so ↓ stays owned by recall;
    /// `false` when there's nothing being recalled, so ↓ falls through to its
    /// normal duty (opening / stepping the recent list).
    @discardableResult
    func recallNextQuestion() -> Bool {
        guard let current = historyRecallIndex else { return false }
        if current <= 0 {
            // Past the newest — clear back to an empty box and end recall.
            historyRecallIndex = nil
            setRecallText("")
        } else {
            let questions = recallQuestions
            guard !questions.isEmpty else {
                // History emptied out from under us mid-recall — end the session.
                historyRecallIndex = nil
                setRecallText("")
                pulseRecall(.newer)
                return true
            }
            // Clamp defensively: `history` can shrink mid-recall (a row deleted),
            // so the cursor might now point past the end.
            fillRecall(at: min(current - 1, questions.count - 1), in: questions)
        }
        pulseRecall(.newer)
        return true
    }

    /// Move the recall cursor to `index` in the dedup'd `questions` and drop that
    /// question into the box.
    private func fillRecall(at index: Int, in questions: [String]) {
        historyRecallIndex = index
        setRecallText(questions[index])
    }

    /// Write `text` as part of a recall step — flagged so `text.didSet` doesn't
    /// read the fill as the user typing and cancel the session.
    private func setRecallText(_ value: String) {
        isRecallingText = true
        text = value
        isRecallingText = false
    }

    // MARK: - History keyboard navigation

    /// ↓ in the empty idle prompt: open the recent list (if any) and highlight
    /// the next row. The first press both reveals the list and lands on row 0;
    /// each subsequent press steps down, clamping at the last row. Returns
    /// `false` when there's nothing to navigate (no history), so the caller can
    /// let the keystroke fall through to its default behaviour.
    @discardableResult
    func historyNavigateDown() -> Bool {
        let count = DebugFeatureFlags.historySplitView
            ? unifiedRecentIDs.count : recentVisible.count
        guard count > 0 else { return false }
        if !showHistory { showHistory = true }
        let next = (highlightedHistoryIndex ?? -1) + 1
        highlightedHistoryIndex = min(next, count - 1)
        return true
    }

    /// ↑ while navigating the recent list: step the highlight up. Moving up past
    /// the first row collapses the list and returns the caret to the input — the
    /// inverse of the ↓ that opened it. Returns `false` when the list isn't open
    /// / nothing is highlighted, so ↑ behaves normally in the field otherwise.
    @discardableResult
    func historyNavigateUp() -> Bool {
        guard showHistory, let current = highlightedHistoryIndex else { return false }
        if current <= 0 {
            // Past the top — fold the list back up and release the highlight.
            highlightedHistoryIndex = nil
            showHistory = false
        } else {
            highlightedHistoryIndex = current - 1
        }
        return true
    }

    /// Enter while a recent row is highlighted: open it. Returns `false` when
    /// nothing is highlighted, so a normal Enter still submits the prompt. Also
    /// bails whenever the box has text — visible text always owns Enter, so a
    /// stale highlight can never swallow a real submit (backstop to
    /// `text.didSet`, which already closes the list the moment text arrives).
    @discardableResult
    func historyConfirmHighlighted() -> Bool {
        guard !hasText, showHistory, let i = highlightedHistoryIndex else { return false }
        // In the split browser the arrow key has already selected the row and
        // exposed its detail on the right. Consume Enter without routing through
        // the old bucket-scoped open path.
        if DebugFeatureFlags.historySplitView {
            return unifiedRecentIDs.indices.contains(i)
        }
        let items = recentVisible
        guard items.indices.contains(i) else { return false }
        let item = items[i]
        // Enter is a deliberate confirm, not an accidental body tap — so on a
        // highlighted capture it fires the jump (the keyboard twin of clicking the
        // trailing button), while a mouse click on the row body stays put. Ask
        // rows reopen the thread as before.
        if item.source.isThread {
            openHistory(item)
        } else {
            openCaptureInApp(item)
        }
        return true
    }

    /// Esc / outside-collapse for the list alone: fold it back to the input
    /// without closing the whole panel. Returns `false` when the list isn't
    /// open, letting Esc fall through to its usual full-close.
    @discardableResult
    func collapseHistory() -> Bool {
        guard showHistory else { return false }
        showHistory = false
        highlightedHistoryIndex = nil
        return true
    }

    // MARK: - Force Touch pause

    /// How long the force-click trigger stays out of the way. Two rungs, both
    /// timed — "stepping out" and "not for the rest of the day". Turning the
    /// gesture off for good is not one of them: that is the `ForceClickPressure`
    /// slider in Settings, and a second way to reach the same state from a popup
    /// would be one switch too many for a choice that never expires.
    enum ForceTouchDisable: Equatable {
        case oneHour
        case twelveHours

        var seconds: TimeInterval {
            switch self {
            case .oneHour:     return 60 * 60
            case .twelveHours: return 12 * 60 * 60
            }
        }
    }

    private static let forceTouchDisabledUntilKey = "forceTouchDisabledUntil"

    /// When the force-click pause runs out — `nil` while the gesture is live.
    /// Persisted, so quitting (or a crash) inside the window comes back still
    /// paused rather than quietly undoing the choice. A lapsed date reads as live:
    /// `isForceTouchDisabled` compares against the clock, so the gate is right even
    /// if nothing has cleaned up yet.
    @Published private(set) var forceTouchDisabledUntil: Date? = {
        let stored = UserDefaults.standard
            .double(forKey: NotchModel.forceTouchDisabledUntilKey)
        guard stored > 0 else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: stored)
        return date > Date() ? date : nil
    }() {
        didSet {
            guard forceTouchDisabledUntil != oldValue else { return }
            if let until = forceTouchDisabledUntil {
                UserDefaults.standard.set(until.timeIntervalSinceReferenceDate,
                                          forKey: Self.forceTouchDisabledUntilKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.forceTouchDisabledUntilKey)
            }
        }
    }

    /// Whether a timed pause is running. Only the force-click trigger asks: the
    /// notch, the hot-key and the menu bar all keep working, because what is being
    /// put away is the gesture that fires on a press you were making anyway — not
    /// the app.
    var isForceTouchDisabled: Bool {
        guard let until = forceTouchDisabledUntil else { return false }
        return until > Date()
    }

    /// Put the force-click trigger away for a while.
    func disableForceTouch(_ scope: ForceTouchDisable) {
        forceTouchDisabledUntil = Date().addingTimeInterval(scope.seconds)
    }

    /// End the pause early — Settings' Resume, the menu bar's, and what the expiry
    /// wake-up calls. Idempotent.
    func resumeForceTouch() {
        guard forceTouchDisabledUntil != nil else { return }
        forceTouchDisabledUntil = nil
    }

    /// How much of the archive a Clear wipes. The confirmation only offers the
    /// choice when the narrow scope is actually narrower — see
    /// `historyCountWithinLastDay`.
    enum HistoryClearScope: Equatable {
        /// Chat / Notes / Reminders filed in the last 24 hours; older rows and
        /// every Agent conversation stay.
        case lastDay
        /// Every Chat / Notes / Reminders row, leaving Agent untouched.
        case chat
        /// Every Agent conversation, leaving Ask / Notes / Reminders untouched.
        case agent
    }

    /// The window `.lastDay` wipes.
    static let historyLastDayWindow: TimeInterval = 24 * 60 * 60

    /// Rows filed within `historyLastDayWindow` — the size of the narrow scope,
    /// and what tells the confirmation whether there's a choice worth offering.
    var historyCountWithinLastDay: Int {
        let cutoff = Date().addingTimeInterval(-Self.historyLastDayWindow)
        return history.lazy.filter {
            $0.t >= cutoff
                && (self.agentComposeActive ? $0.source == .agent : $0.source != .agent)
                && !self.isProtectedMainThread($0)
        }.count
    }

    /// Total represented by the active Clear confirmation. Agent's confirmation
    /// counts only the rows it can remove; Chat counts Ask / Notes / Reminders.
    var historyClearTotalCount: Int { recentScopeHistoryCount }

    func clearHistory(scope: HistoryClearScope = .chat) {
        // Everything filed at/after this instant goes. A full clear reaches all the
        // way back, which is just `.distantPast` — so both scopes are one cutoff and
        // one code path.
        let cutoff: Date = switch scope {
        case .chat, .agent: .distantPast
        case .lastDay: Date().addingTimeInterval(-Self.historyLastDayWindow)
        }
        // Clearing before the launch load lands must also reach the rows the read
        // hasn't handed over yet, or the wiped window pops back once it finishes.
        if scope == .agent {
            armAgentClearBeforeLoad()
        } else {
            armChatClearBeforeLoad(cutoff)
        }

        let doomed = history.filter {
            $0.t >= cutoff && (scope == .agent ? $0.source == .agent : $0.source != .agent)
                && !isProtectedMainThread($0)
        }
        guard !doomed.isEmpty || !historyLoaded || scope == .chat || scope == .agent else { return }
        // The rows go, so their attachments go with them. (A clear that lands before
        // the load only sees what's in memory; the rest of the store is swept by the
        // prune in `mergeLoadedHistory`, which then finds nothing referencing it.)
        Self.deleteHistoryImages(doomed.flatMap(\.imageFiles))
        let doomedIDs = Set(doomed.map(\.id))
        HistoryTurnStore.delete(ids: Array(doomedIDs))
        history.removeAll { doomedIDs.contains($0.id) }
        saveHistory()

        // The keyboard highlight indexes into the *visible* slice, and a partial
        // clear pulls rows out from the TOP of it — so a stale index would leave
        // the selection sitting on a completely different row (it looked like the
        // highlight teleported down the list as the rows above it vanished), or
        // past the end entirely. Nothing survives a Clear as "the selected row",
        // so release it — and fold the list once it's empty, like `deleteHistory`.
        highlightedHistoryIndex = nil
        if recentVisible.isEmpty { showHistory = false }
    }

    /// Drop a single recent item by id (right-click → Delete on its row). Keeps the
    /// keyboard highlight valid: removing a row at/above the highlighted index would
    /// otherwise leave the caret pointing past the end or at the wrong row, so we
    /// recompute it against the shortened visible slice — clamping to the last row,
    /// or releasing the highlight (and folding the list) once it's empty.
    func deleteHistory(id: UUID) {
        guard let item = history.first(where: { $0.id == id }),
              !isProtectedMainThread(item) else { return }
        let removedVisibleIndex = recentVisible.firstIndex(where: { $0.id == id })
        Self.deleteHistoryImages(item.imageFiles)
        HistoryTurnStore.delete(ids: [id])
        history.removeAll { $0.id == id }
        saveHistory()
        ChatLoopManager.shared.forgetStopped(onThread: id)
        if AgentTaskManager.shared.tasks.first(where: { $0.id == id })?.loopActive != true {
            AgentTaskManager.shared.forgetStoppedLoop(taskID: id)
        }

        guard let current = highlightedHistoryIndex else {
            if DebugFeatureFlags.historySplitView, unifiedHistoryCount == 0 {
                showHistory = false
            }
            return
        }
        if DebugFeatureFlags.historySplitView {
            let remaining = unifiedRecentIDs.count
            if remaining == 0 {
                highlightedHistoryIndex = nil
                showHistory = false
            } else {
                highlightedHistoryIndex = min(current, remaining - 1)
            }
            return
        }
        guard let removedVisibleIndex else { return }
        let remaining = recentVisible.count
        if remaining == 0 {
            highlightedHistoryIndex = nil
            showHistory = false
        } else if removedVisibleIndex <= current {
            highlightedHistoryIndex = min(current, remaining - 1)
        }
    }

    // MARK: - History persistence
    //
    // The archive is unbounded (every retained item, full transcripts included),
    // so both halves of its persistence are kept off the main actor:
    //   • it lives in its own file under Application Support, not in UserDefaults
    //     — a multi-MB blob in the defaults plist rides along on every cfprefsd
    //     round-trip for the whole domain, and `set(_:forKey:)` of the full
    //     archive ran synchronously on the main thread after EVERY answer;
    //   • loads decode on a background task at launch (the archive merges in a
    //     beat later), and saves encode+write on a serial utility queue behind a
    //     short debounce (a finished answer saves once immediately and again when
    //     its generated title lands — the debounce folds those into one write).

    /// Serial queue that owns every write of the archive file, so two debounced
    /// snapshots can never interleave their bytes.
    private static let historyIO = DispatchQueue(label: "com.lofilab.notch.history-io",
                                                 qos: .utility)

    nonisolated private static var historyFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        return base.appendingPathComponent("Notch", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    // MARK: - History images
    //
    // An attached image is kept as its own JPEG beside the archive, and the turn
    // that carried it references it by filename (`Turn.imageFiles`). The bytes are
    // the ones already downsampled for the wire (`encodeJPEGForVision` — long side
    // ≤1568px), so a saved thumbnail costs a couple hundred KB, not the multi-MB
    // Retina original. Files are removed with the rows that reference them
    // (`deleteHistory` / `clearHistory`), and anything orphaned by a crash is swept
    // at the next launch (`pruneHistoryImages`).

    nonisolated static var historyImagesDirectory: URL {
        historyFileURL.deletingLastPathComponent()
            .appendingPathComponent("HistoryImages", isDirectory: true)
    }

    nonisolated static func historyImageURL(_ name: String) -> URL {
        historyImagesDirectory.appendingPathComponent(name)
    }

    /// The line a question with images carries on the wire: the files' paths
    /// on this Mac. The model sees an image's pixels, not where it is kept,
    /// and so used to say it could not save one.
    nonisolated static func imageLocationNote(_ files: [String]) -> String? {
        guard !files.isEmpty else { return nil }
        let paths = files.map { "\"\(historyImageURL($0).path)\"" }.joined(separator: ", ")
        return "\n\n[Attached image\(files.count == 1 ? "" : "s") saved on this Mac at \(paths); copy from there to save it elsewhere.]"
    }

    /// Park one already-encoded JPEG in the store. Returns the filename to stamp on
    /// the turn, or `nil` if the write failed — in which case the turn simply keeps
    /// no attachment.
    nonisolated static func storeHistoryImage(_ jpeg: Data) -> String? {
        let dir = historyImagesDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".jpg"
        guard (try? jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil
        else { return nil }
        return name
    }

    /// The image behind a saved filename, or `nil` if the file is gone (a wiped store,
    /// a hand-deleted file). Views render nothing in that case rather than a broken box.
    /// Decoded once per file per launch (see `historyImageCache`): the Recent list and
    /// the archive rebuild on every keystroke in their search field, and re-decoding a
    /// JPEG on each pass would show as jank.
    nonisolated static func historyImage(named name: String) -> NSImage? {
        if let cached = historyImageCache.object(forKey: name as NSString) { return cached }
        guard let image = NSImage(contentsOf: historyImageURL(name)), image.isValid else { return nil }
        let rep = image.representations.first
        let pixels = max(1, (rep?.pixelsWide ?? Int(image.size.width)) * (rep?.pixelsHigh ?? Int(image.size.height)))
        historyImageCache.setObject(image, forKey: name as NSString, cost: pixels * 4)
        return image
    }

    nonisolated static func deleteHistoryImages(_ names: [String]) {
        guard !names.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for name in names {
                historyImageCache.removeObject(forKey: name as NSString)
                try? FileManager.default.removeItem(at: historyImageURL(name))
            }
        }
    }

    /// Drops evictable in-memory image and transcript caches once the panel has
    /// been resting quietly for a few seconds.
    func releaseIdleCaches() {
        historyImageCache.removeAllObjects()
        HistoryTurnStore.clearMemoryCache()
    }

    /// Sweep images no saved row references any more — the residue of a crash between
    /// writing the file and persisting the row that names it. A file young enough to
    /// belong to a round still in flight (its row lands in the archive only once the
    /// answer does) is left alone, so this can never delete an attachment out from
    /// under a live conversation.
    nonisolated private static func pruneHistoryImages(keeping referenced: Set<String>) {
        let dir = historyImagesDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
        else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for name in names where !referenced.contains(name) {
            let url = dir.appendingPathComponent(name)
            let written = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let written, written > cutoff { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// True once the launch load has merged the on-disk archive into `history`.
    /// Saves that fire before that (a capture seconds into a launch) are deferred:
    /// writing then would snapshot ONLY the new items, and a crash before the
    /// merge would replace the whole archive with them.
    private var historyLoaded = false
    /// Set by the launching instance (`armAskResume`); the interrupted Ask
    /// rounds run again once history has loaded.
    private var askResumeArmed = false

    /// Called once from `applicationDidFinishLaunching`, past the
    /// single-instance guard, so only the instance that stays running resumes.
    func armAskResume() {
        if historyLoaded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.resumeInterruptedAskRounds()
            }
        } else {
            askResumeArmed = true
        }
    }
    private var historySaveDeferred = false
    /// A Chat clear can race the launch-time history read. Once armed, it owns only
    /// Ask / Notes / Reminders rows at or after its cutoff; Agent remains intact.
    private var chatHistoryClearedBeforeLoad: Date?
    /// Agent counterpart to `chatHistoryClearedBeforeLoad`.
    private var agentHistoryClearedBeforeLoad = false

    /// Records a pre-load Chat clear's reach. Two clears keep the earlier cutoff —
    /// it removes more, while still never crossing into Agent.
    private func armChatClearBeforeLoad(_ cutoff: Date) {
        guard !historyLoaded else { return }
        chatHistoryClearedBeforeLoad = min(
            chatHistoryClearedBeforeLoad ?? .distantFuture, cutoff)
    }

    private func armAgentClearBeforeLoad() {
        guard !historyLoaded else { return }
        agentHistoryClearedBeforeLoad = true
    }
    /// The debounced pending save, so a burst of saves collapses to one write and
    /// the terminate flush can run it early.
    private var pendingHistorySave: DispatchWorkItem?

    private func loadHistoryAsync() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = Self.readHistoryFromDisk()
            await MainActor.run { [weak self] in
                self?.mergeLoadedHistory(loaded)
            }
        }
    }

    private func mergeLoadedHistory(_ loaded: [HistoryItem]) {
        defer {
            historyLoaded = true
            if historySaveDeferred {
                historySaveDeferred = false
                saveHistory()
            }
            ChatLoopManager.shared.restore()
            moveLoopsOutOfMainThread()
            upgradeSubThreadReports()
            if askResumeArmed {
                askResumeArmed = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.resumeInterruptedAskRounds()
                }
            }
            // The archive is now whole, so anything in the image store it doesn't
            // reference is residue (a crash between writing the JPEG and persisting
            // the row, a Clear that landed before the load) — sweep it.
            let referenced = Set(history.flatMap(\.imageFiles))
            let keptIDs = Set(history.map(\.id))
            DispatchQueue.global(qos: .utility).async {
                Self.pruneHistoryImages(keeping: referenced)
                HistoryTurnStore.prune(keeping: keptIDs)
            }
        }
        guard !loaded.isEmpty else { return }
        // A clear that landed before this read finished also owns the matching
        // bucket's rows it never got to see. Apply both scopes independently so
        // neither clear can erase the sibling bucket.
        var surviving = chatHistoryClearedBeforeLoad.map { cutoff in
            loaded.filter { $0.source == .agent || $0.t < cutoff || isProtectedMainThread($0) }
        } ?? loaded
        if agentHistoryClearedBeforeLoad {
            surviving.removeAll { $0.source == .agent }
        }
        guard !surviving.isEmpty else { return }
        // Anything already in `history` arrived after launch — newer than
        // everything on disk — so it stays in front (the list is newest-first).
        //
        // De-duped BY ID, in-memory wins. A run can settle before this merge lands
        // (an agent run resumed at launch files its record right away), and
        // `recordAgentHistory`'s "replace the row for this task id" only sees the
        // in-memory half — the disk copy of that same id hasn't arrived yet. A raw
        // concat then leaves two rows carrying the SAME id, which the Recent list's
        // `ForEach(id: \.element.id)` renders as undefined results: one of the two
        // draws as a blank row. Keeping the first occurrence of each id also heals
        // an archive that already picked up such a pair on an earlier launch.
        // Nothing on disk can still be streaming: the process that ran those
        // rounds is gone. Without this, a turn saved mid-round shows a live
        // "Thinking…" forever.
        for i in surviving.indices where surviving[i].turns?.contains(where: \.streaming) == true {
            surviving[i].turns = Self.settlingDeadStreams(surviving[i].turns ?? [], live: [])
        }
        history = Self.dedupedByID(history + surviving)
    }

    /// Settle every turn still marked streaming whose round is not in `live`.
    /// An assistant turn that never got text becomes a failed "no answer" turn,
    /// so it stays out of the wire context and does not render as a wait.
    static func settlingDeadStreams(_ turns: [Turn], live: Set<UUID>) -> [Turn] {
        var out = turns
        for i in out.indices where out[i].streaming && !live.contains(out[i].id) {
            out[i].streaming = false
            out[i].toolActivity = nil
            out[i].thinkingStartedAt = nil
            out[i].pendingQuestion = nil
            if out[i].role == "assistant",
               out[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out[i].text = L("error.noAnswer")
                out[i].isError = true
            }
        }
        return out
    }

    /// Newest-first list with each `id` kept once, at its earliest (newest) position.
    /// `history` must never hold two items sharing an id: rows are keyed by it in
    /// every list, and `deleteHistory`/`openHistory` look items up by it.
    private static func dedupedByID(_ items: [HistoryItem]) -> [HistoryItem] {
        var seen = Set<UUID>()
        return items.filter { seen.insert($0.id).inserted }
    }

    nonisolated private static func readHistoryFromDisk() -> [HistoryItem] {
        var items: [HistoryItem]
        var needsRewrite = false
        if let data = try? Data(contentsOf: historyFileURL) {
            items = decodeHistory(data)
        } else if let data = UserDefaults.standard.data(forKey: historyKey) {
            // No archive file yet: migrate the legacy UserDefaults blob (where the
            // archive lived through 0.1.13) into the file, and only then drop the
            // defaults copy so the plist shrinks back to settings-sized.
            items = decodeHistory(data)
            if writeHistoryToDisk(items) {
                UserDefaults.standard.removeObject(forKey: historyKey)
            }
            needsRewrite = false
        } else {
            return []
        }

        // Offload any inline turns into per-thread files under `HistoryTurns/`
        // so resident RAM only holds lightweight index rows.
        for i in items.indices {
            if let inlineTurns = items[i].turns,
               !inlineTurns.contains(where: \.streaming) {
                if HistoryTurnStore.save(inlineTurns, for: items[i].id) {
                    items[i].stripTurnsAfterDiskSave()
                    needsRewrite = true
                }
            }
        }
        if needsRewrite {
            _ = writeHistoryToDisk(items)
        }
        return items
    }

    nonisolated private static func decodeHistory(_ data: Data) -> [HistoryItem] {
        let decoder = JSONDecoder()
        // Decode item-by-item rather than `decode([HistoryItem].self …)`. The array
        // decode is all-or-nothing — one element that throws (a corrupt blob, or a
        // field that becomes required in a future build) drops the WHOLE list and
        // every Recent row vanishes. `LossyArray` decodes each element in isolation
        // and skips the failures, so one bad item costs only itself.
        if let lossy = try? decoder.decode(LossyArray<HistoryItem>.self, from: data) {
            return lossy.elements
        }
        // Fall back to the strict decode only if even the lossy pass can't open the
        // top-level array (e.g. the blob isn't a JSON array at all).
        return (try? decoder.decode([HistoryItem].self, from: data)) ?? []
    }

    @discardableResult
    nonisolated private static func writeHistoryToDisk(_ items: [HistoryItem]) -> Bool {
        var compact = items
        for i in compact.indices {
            if let inlineTurns = compact[i].turns {
                if HistoryTurnStore.save(inlineTurns, for: compact[i].id) {
                    compact[i].stripTurnsAfterDiskSave()
                }
            }
        }
        guard let data = try? JSONEncoder().encode(compact) else { return false }
        let url = historyFileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // Atomic, so a crash mid-write can never leave a truncated archive.
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// After a snapshot has been persisted to disk, drop inline `turns` from
    /// inactive history rows whose turns haven't changed since the snapshot.
    private func offloadPersistedTurns(matching savedSignatures: [(id: UUID, count: Int, lastID: UUID?, lastLen: Int)]) {
        guard !savedSignatures.isEmpty else { return }
        let map = Dictionary(uniqueKeysWithValues: savedSignatures.map { ($0.id, $0) })
        for i in history.indices {
            let id = history[i].id
            guard id != threadHistoryID, detachedThreadStores[id] == nil,
                  let sig = map[id], let current = history[i].turns,
                  current.count == sig.count,
                  current.last?.id == sig.lastID,
                  (current.last?.text.count ?? 0) == sig.lastLen else { continue }
            history[i].stripTurnsAfterDiskSave()
        }
    }

    private func saveHistory() {
        guard historyLoaded else { historySaveDeferred = true; return }
        pendingHistorySave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingHistorySave = nil
                // Value-type snapshot on the main actor; the encode + write of the
                // full archive happens on the utility queue.
                let snapshot = self.history
                self.syncChannels()
                let sigs: [(id: UUID, count: Int, lastID: UUID?, lastLen: Int)] = snapshot.compactMap { item in
                    guard let t = item.turns else { return nil }
                    return (item.id, t.count, t.last?.id, t.last?.text.count ?? 0)
                }
                Self.historyIO.async { [weak self] in
                    let ok = Self.writeHistoryToDisk(snapshot)
                    guard ok, !sigs.isEmpty else { return }
                    DispatchQueue.main.async {
                        self?.offloadPersistedTurns(matching: sigs)
                    }
                }
            }
        }
        pendingHistorySave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Immediate, non-debounced archive write for rows that must not sit in the
    /// debounce window. `then` runs after the write lands (on the IO queue) —
    /// the agent path uses it to clear its crash-recovery marker only once the
    /// row is safely on disk. Pre-load (launch recovery, whose marker is
    /// already consumed) it falls back to the deferred-save path and runs the
    /// completion immediately.
    private func saveHistoryNow(then completion: @escaping @Sendable () -> Void) {
        guard historyLoaded else {
            historySaveDeferred = true
            completion()
            return
        }
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        let snapshot = history
        let sigs: [(id: UUID, count: Int, lastID: UUID?, lastLen: Int)] = snapshot.compactMap { item in
            guard let t = item.turns else { return nil }
            return (item.id, t.count, t.last?.id, t.last?.text.count ?? 0)
        }
        Self.historyIO.async { [weak self] in
            let ok = Self.writeHistoryToDisk(snapshot)
            completion()
            guard ok, !sigs.isEmpty else { return }
            DispatchQueue.main.async {
                self?.offloadPersistedTurns(matching: sigs)
            }
        }
    }

    /// Quit-time flush: run the debounced save NOW (synchronously through the IO
    /// queue) so the newest rows survive a ⌘Q inside the debounce window.
    private func flushHistorySave() {
        guard pendingHistorySave != nil else { return }
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        guard historyLoaded else { return }
        let snapshot = history
        Self.historyIO.sync { Self.writeHistoryToDisk(snapshot) }
    }

    // MARK: - Open width per state (matches the prototype's s-* widths)

    var openWidth: CGFloat {
        // Settings needs a touch more room for the provider/model rows; it only
        // ever shows over the idle view, so it wins regardless of `mode`.
        if showSettings { return Tokens.openWidthSettings }
        // What's New is a reading surface — give it the same comfortable column
        // as the result view. Also shows only over idle, so it wins like settings.
        if showWhatsNew { return Tokens.openWidthWhatsNew }
        // A thread pull (or a sent line's reveal) widens the idle page toward
        // the result page's width with its progress.
        if let pull = threadPullProgress {
            let p = min(max(pull, 0), 1)
            return Tokens.openWidthIdle + (Tokens.openWidthResult - Tokens.openWidthIdle) * p
        }
        switch mode {
        case .result: return Tokens.openWidthResult
        // A follow-up loads with the thread already on screen (shown via the result
        // view), so it must keep the result width — only the first question, with
        // nothing on screen yet, uses the narrower load width.
        case .load:   return turns.isEmpty ? Tokens.openWidthLoad : Tokens.openWidthResult
        case .idle:
            return hasText ? Tokens.openWidthIdle : Tokens.openWidthIdle
        }
    }
}

/// Relative time strings ("just now", "12m ago"…) matching the prototype.
func relativeTime(_ date: Date) -> String {
    let s = Int(Date().timeIntervalSince(date))
    if s < 60 { return L("time.justNow") }
    if s < 3600 { return L("time.minutesAgo", s / 60) }
    if s < 86400 { return L("time.hoursAgo", s / 3600) }
    return L("time.daysAgo", s / 86400)
}

/// A settled record's wall-clock completion stamp — the time on its own when it
/// finished today, month·day·time once it's older (year dropped either way).
/// Locale-aware (24h vs AM/PM follows the system), kept short so it sits in the
/// answer's right-click menu. The full date lives in the tooltip.
func completionStamp(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) {
        return date.formatted(date: .omitted, time: .shortened)
    }
    return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
}

/// Compact hover timestamp for a chat bubble:
/// - today: time only (`22:40`)
/// - yesterday: `Yesterday 22:40` / `昨天 22:40`
/// - earlier this year: `Nov 19 22:40` / `11月19日 22:40`
/// - previous years: `Nov 19, 2025` / `2025年11月19日`
/// `compact` stacks date and time onto two lines for narrow trailing margins.
func messageTimeStamp(_ date: Date, compact: Bool = false) -> String {
    let cal = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(date) {
        return time
    }
    let sep = compact ? "\n" : " "
    if cal.isDateInYesterday(date) {
        return "\(L("time.yesterday"))\(sep)\(time)"
    }
    if cal.isDate(date, equalTo: Date(), toGranularity: .year) {
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        return "\(day)\(sep)\(time)"
    }
    return date.formatted(.dateTime.year().month(.abbreviated).day())
}

/// Messages' own tones, played through the system sound service. None are
/// bundled: each is a file macOS ships, registered once as a system sound. The
/// service plays out of process, so a tone never costs the main thread — an
/// `NSSound` here started Core Audio on the caller the first time it played,
/// and that start-up landed inside the Enter that sent the line.
/// A path macOS no longer ships just means that tone stays silent.
@MainActor
enum MessageTone {
    typealias Tone = SystemSoundID

    private static let alertTones =
        "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/AlertTones/"

    /// An answer starting to arrive.
    static let received = register(alertTones + "ReceivedMessage.caf")

    /// A message going out.
    static let sent = register(
        "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/SentMessage.caf",
        "/System/Library/PrivateFrameworks/IMDaemonCore.framework/Versions/A/Resources/Sent Message.aiff")

    /// The tapback tone for a reaction: heart, ha-ha, !!, ?, thumbs down, or
    /// thumbs up for every other emoji.
    static func tapback(for emoji: String) -> Tone? {
        let bare = String(String.UnicodeScalarView(emoji.unicodeScalars.filter { $0.value != 0xFE0F }))
        let kind: String
        if "❤♥💕💖💗💘💞💓😍🥰😘🫶".contains(bare) {
            kind = "Heart"
        } else if "😂🤣😆😹😅😁😄".contains(bare) {
            kind = "HaHa"
        } else if "‼❗❕😮😲😱🤯😳".contains(bare) {
            kind = "Exclamation"
        } else if "❓❔🤔🧐😕🤨".contains(bare) {
            kind = "QuestionMark"
        } else if bare == "👎" {
            kind = "ThumbsDown"
        } else {
            kind = "ThumbsUp"
        }
        if let cached = tapbacks[kind] { return cached }
        let tone = register(alertTones + "Text-Message-Acknowledgement-\(kind).caf")
        tapbacks[kind] = tone
        return tone
    }

    /// The message-sounds switch, on by default. Every tone here goes through
    /// `play`, so off silences sending, replies and reactions alike.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
    /// Kept from when the switch covered replies only, so the choice carries over.
    private static let enabledKey = "replySoundEnabled"

    static func play(_ tone: Tone?) {
        guard let tone, isEnabled else { return }
        AudioServicesPlaySystemSound(tone)
    }

    /// Register the send and receive tones ahead of the first message.
    static func prepare() {
        _ = received
        _ = sent
    }

    private static var tapbacks: [String: Tone?] = [:]

    private static func register(_ paths: String...) -> Tone? {
        for path in paths where FileManager.default.fileExists(atPath: path) {
            var tone: SystemSoundID = 0
            if AudioServicesCreateSystemSoundID(URL(fileURLWithPath: path) as CFURL, &tone) == noErr {
                return tone
            }
        }
        return nil
    }
}

/// A thread pull's progress (`NotchModel.threadPullProgress`), published on its
/// own so a pull frame invalidates only the views that draw the pull.
@MainActor
final class ThreadPullLive: ObservableObject {
    @Published var progress: CGFloat = 0
}

/// VSync-aligned frame driver for `NotchModel.settleThreadPull`. Replaces a
/// free-running 1/120s `Timer` so spring frames align with ProMotion's 120Hz
/// refresh cycle without phase judder.
@MainActor
final class ThreadPullDisplayLink: NSObject {
    private var link: CADisplayLink?
    private var fallbackTimer: Timer?
    private var onFrame: ((CFTimeInterval) -> Bool)?

    init(screen: NSScreen?, onFrame: @escaping (CFTimeInterval) -> Bool) {
        self.onFrame = onFrame
        super.init()
        if let screen {
            let link = screen.displayLink(target: self, selector: #selector(step(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.onFrame?(CACurrentMediaTime()) != true {
                        self.invalidate()
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.fallbackTimer = timer
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        if onFrame?(link.timestamp) != true {
            invalidate()
        }
    }

    func invalidate() {
        link?.invalidate()
        link = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        onFrame = nil
    }
}

/// The ⌘F search over the conversation on screen (`NotchModel.threadSearch`).
/// `draft` is the field as typed; matching runs off the main thread once
/// typing pauses, and `query`, `matches` and `target` change together when it
/// lands.
@MainActor
final class ThreadSearchState: ObservableObject {
    /// The field's text. Not published: the bar keeps its own copy, and a
    /// keystroke redraws nothing else.
    private var draft = ""
    /// The query the matches and highlights are for.
    @Published private(set) var query = ""
    /// Turns whose text contains `query`, oldest first.
    @Published private(set) var matches: [UUID] = []
    @Published private(set) var matchSet: Set<UUID> = []
    /// Which match is on screen. Its own object: every mounted turn observes
    /// this one for its highlight, and a step must not redraw them.
    let position = Position()

    @MainActor
    final class Position: ObservableObject {
        /// Index into `matches`.
        @Published fileprivate(set) var current = 0
        /// The match on screen.
        @Published fileprivate(set) var target: UUID?
    }

    var current: Int { position.current }
    var target: UUID? { position.target }

    /// How long typing has to pause before the thread is searched.
    private static let settle: Duration = .milliseconds(120)

    private let turns: () -> [NotchModel.Turn]
    private var pending: Task<Void, Never>?
    private var generation = 0

    init(turns: @escaping () -> [NotchModel.Turn]) {
        self.turns = turns
    }

    func reset() {
        pending?.cancel()
        generation += 1
        draft = ""
        apply(query: "", matches: [], keep: nil)
    }

    /// Move to the next (1) or previous (-1) match, wrapping around.
    func step(_ delta: Int) {
        let count = matches.count
        guard count > 0 else { return }
        let index = ((current + delta) % count + count) % count
        position.current = index
        position.target = matches[index]
    }

    /// Match again over the turns as they are now, keeping the current match
    /// when it is still there.
    func refresh() {
        let query = draft.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        let keep = query == self.query ? target : nil
        pending?.cancel()
        pending = Task { [weak self] in await self?.run(query, keep: keep) }
    }

    /// The field changed.
    func type(_ text: String) {
        guard text != draft else { return }
        draft = text
        pending?.cancel()
        let query = draft.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            generation += 1
            apply(query: "", matches: [], keep: nil)
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.settle)
            guard !Task.isCancelled else { return }
            await self?.run(query, keep: nil)
        }
    }

    private func run(_ query: String, keep: UUID?) async {
        generation += 1
        let generation = generation
        // Hidden questions are skipped. Any other undrawn turn has no text
        // to match.
        let haystack = turns().compactMap { $0.hidesUserBubble ? nil : ($0.id, $0.text) }
        let found = await Task.detached(priority: .userInitiated) {
            haystack.compactMap { id, text in
                text.range(of: query, options: .caseInsensitive) == nil ? nil : id
            }
        }.value
        guard generation == self.generation, !Task.isCancelled else { return }
        apply(query: query, matches: found, keep: keep)
    }

    /// A new query starts at the newest match, nearest the reader.
    private func apply(query: String, matches: [UUID], keep: UUID?) {
        if self.query != query { self.query = query }
        if self.matches != matches {
            self.matches = matches
            matchSet = Set(matches)
        }
        let index = keep.flatMap { matches.firstIndex(of: $0) } ?? max(matches.count - 1, 0)
        if current != index { position.current = index }
        let target = matches.isEmpty ? nil : matches[index]
        if self.target != target { position.target = target }
    }
}

// MARK: - Sub-threads

extension NotchModel {
    /// The ids the model sees: the first 8 hex digits.
    static func shortThreadID(_ id: UUID) -> String {
        String(id.uuidString.lowercased().prefix(8))
    }

    /// Most tool turns a main-thread round takes. Past this the work belongs
    /// in a background task.
    static let mainRoundStepCap = 6

    /// On the last tool turn of a main-thread round (`AgentHarness.capWarning`).
    static let mainRoundCapWarning = "\n\n[System note] One tool turn is left in this reply, and the only "
        + "tool on it is start_task. Nothing runs after this reply until the user writes again, so a reply "
        + "that says what you will do next leaves that work undone. If the work is not finished, call "
        + "start_task with the goal, the context (what you found so far, the exact command or step that is "
        + "next) and done_when; then tell the user in one line that it is running. If it is finished, answer."

    /// How long a task round, or a round of a thread that used an app,
    /// waits for connectors still starting.
    static let connectorReadyWait: TimeInterval = 6

    /// The prompt's line on connected apps that are configured but not up
    /// this round. Empty when every one is up.
    static func unavailableAppsNote(_ apps: [String]) -> String {
        guard !apps.isEmpty else { return "" }
        return "\n\nConnected apps unavailable this round: " + apps.joined(separator: "; ")
            + ". Their tools are missing for that reason, not because the app is not set up. "
            + "Work that needs one of them waits: tell the user which app is down and why, "
            + "and do not reach its data another way (shell, app files, a web page)."
    }

    /// Wall-clock time one task round runs before it stops and reports
    /// (`AgentHarness.timeBudget`). The user continues it with a message.
    static let taskTimeBudget: TimeInterval = 30 * 60
    /// Soft budgets: past either threshold, `taskRoundFacts` tells the task to
    /// stop expanding scope and wrap up with what it has (or ask the user).
    static let taskSoftStepBudget = 28
    static let taskSoftTimeBudget: TimeInterval = 10 * 60

    /// The wire note on a task round's question.
    static let taskRoundWireSuffix = """


    [Harness note, not from the user: you are a background task that the user's main \
    conversation started. You work for the user the way a capable employee works for \
    their boss: do the whole job with your tools, and keep them as informed as they \
    would want, no more. They read their main conversation, not this thread. \
    After 1–3 exploratory steps to inspect the real files or data, call `proposal` \
    with action=write to set 3–5 short outcome milestones the user sees at the top \
    of this thread. As milestones finish, batch progress updates with `proposal` \
    action=mark (`updates`) instead of spending extra turns on single checkmarks. \
    Before each group of steps, write one plain sentence on where the work stands \
    (what is done, with numbers and ids, and what you do next): the newest one is \
    the status line they see under this task. To tell them something before your \
    report, use tell_user, on your own judgment of what matters to them: what they \
    asked for, what they said, and whether they have been asking about this task. \
    When the work stops matching what the user asked — a tool cannot do it, it is \
    taking far longer than it should, a core metric definition conflicts with \
    expectations, you would take a path the user did not ask for, you would touch \
    private data or credentials, or the request itself looks unreasonable — do not \
    keep redoing everything in circles. Mark the affected proposal line `diverged` \
    and bring it to the user with tell_user awaits_reply=true (what you expected, \
    what you found, the options and the one you recommend), or commit to one explicit \
    default definition and finish. When their answer comes, go on. \
    When one way of doing a step has failed twice, do not try it a third time: use \
    another of your tools, or report where it is stuck. \
    Your last message is the report the main conversation reads and passes on: the \
    result first, with exact paths, links and numbers, then anything the user has to \
    do. No greeting and no list of the steps you took.]
    """

    /// The user's own request that started task `threadID`, for the task to
    /// judge what matters to them.
    static func taskRequestNote(_ threadID: UUID) -> String {
        let words = (TaskGrantStore.shared.grant(for: threadID)?.userWords ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return "" }
        return "\n[What the user said when they asked for this, word for word:\n<user_message>\n"
            + String(words.prefix(1500)) + "\n</user_message>]"
    }

    /// What a task may send from this Mac, on its question: the kinds its
    /// grant names, or that it may send nothing.
    private static let taskIndexFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// The tasks running now, one line each, for a proactive check: what each
    /// is doing and what it last told the user. On 2026-12-14 a check wrote
    /// about NeoHeberg's welcome mail at 13:20 while the task signing up
    /// there reported the same mail at 13:23.
    func runningTaskLines() -> [String] {
        taskRuns.values.sorted(by: { $0.startedAt < $1.startedAt }).map { run in
            let minutes = max(0, Int(Date().timeIntervalSince(run.startedAt) / 60))
            var line = "- \(taskTitle(run.threadID).prefix(60)) | running for \(minutes) min"
            if let activity = taskActivity(run.threadID) { line += ", now: \(activity)" }
            if let told = taskLastTold[run.threadID] {
                line += ", last told the user \(Self.elapsed(since: told.at)) ago: \"\(told.text.prefix(120))\""
            }
            return line
        }
    }

    /// The task list sent with a main-thread question: running tasks first,
    /// then recent sub-threads. Empty when there are none.
    func taskIndexSuffix() -> String {
        let f = Self.taskIndexFormatter
        var lines: [String] = []
        var listed = Set<UUID>()
        for run in taskRuns.values.sorted(by: { $0.startedAt < $1.startedAt }) {
            listed.insert(run.threadID)
            let minutes = max(0, Int(Date().timeIntervalSince(run.startedAt) / 60))
            var status = "running for \(minutes) min"
            if let activity = taskActivity(run.threadID) { status += ", now: \(activity)" }
            if let told = taskLastTold[run.threadID] {
                status += ", last told the user \(Self.elapsed(since: told.at)) ago: \"\(told.text.prefix(120))\""
            }
            if pendingUserQuestions.contains(where: { $0.answerID == run.answerID }) {
                status += ", waiting for the user's answer"
            }
            if let proposal = TaskProposals.shared.summary(run.threadID) { status += ", " + proposal }
            status += Self.writesSuffix(run.threadID)
            lines.append("- \(Self.shortThreadID(run.threadID)) | \(taskTitle(run.threadID).prefix(60)) | \(status)")
        }
        for item in subThreads where item.id != copyThreadID && !listed.contains(item.id) {
            guard lines.count < 12 else { break }
            let busy = inFlightRounds.contains { $0.threadID == item.id }
            var status = busy ? "busy with a scheduled run"
                : item.failed ? "failed \(f.string(from: item.t))"
                : "finished \(f.string(from: item.t))"
            // A task that stopped on a question to the user stays visible as such.
            if let proposal = TaskProposals.shared.proposal(item.id), proposal.openQuestion != nil,
               let summary = TaskProposals.shared.summary(item.id) {
                status += ", " + summary
            }
            if let lost = loopNetworkFailures[item.id] {
                status += ", its rounds have failed since \(f.string(from: lost.at)) with no connection (\"\(lost.error)\")"
                    + (lost.next.map { ", next round \(f.string(from: $0))" } ?? "")
                    + "; the user has not been told"
            }
            let line = status + Self.writesSuffix(item.id)
            lines.append("- \(Self.shortThreadID(item.id)) | \(taskTitle(item.id).prefix(60)) | \(line)")
        }
        guard !lines.isEmpty else { return "" }
        return "\n\n[Background tasks and sub-threads (id | title | status), for message_task, "
            + "stop_task, read_task, or start_task with task_id. When the user asks how a running task "
            + "is going, call read_task: it has the task's own words, and it lets the task know the "
            + "user asked.\n" + lines.joined(separator: "\n") + "]"
    }

    /// ", writes: sheet 1ycJoHz7…, file …" for a task that has written
    /// external objects (`TaskResources`); empty otherwise.
    static func writesSuffix(_ id: UUID) -> String {
        let refs = TaskResources.shared.resources(id)
        guard !refs.isEmpty else { return "" }
        return ", writes: " + refs.prefix(4).map(\.label).joined(separator: ", ")
    }

    /// A task's name for the list and the link line.
    func taskTitle(_ id: UUID) -> String {
        let title = history.first(where: { $0.id == id })?.displayTitle ?? ""
        return title.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// What a running task is doing now, from its live answer turn: its own
    /// newest sentence about the work, then the step running now.
    private func taskActivity(_ id: UUID) -> String? {
        guard let turn = liveTaskTurn(id) else { return nil }
        var parts: [String] = []
        if let said = Self.taskNarration(in: turn.text, stepRunning: turn.toolActivity != nil) {
            parts.append("it last wrote \"\(said)\"")
        }
        if let activity = turn.toolActivity, !activity.isEmpty {
            parts.append("step running: \(activity)")
        }
        if !turn.toolTrail.isEmpty { parts.append("\(turn.toolTrail.count) steps done") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// A running task's answer turn as it is now.
    private func liveTaskTurn(_ id: UUID) -> Turn? {
        guard let run = taskRuns[id],
              let round = inFlightRounds.first(where: { $0.answerID == run.answerID }) else { return nil }
        return round.thread.first(where: { $0.id == run.answerID })
    }

    static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func elapsed(since date: Date) -> String {
        let minutes = max(0, Int(Date().timeIntervalSince(date) / 60))
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// Facts a task reads after each tool round (`AgentHarness.roundNote`):
    /// the time, how long it has worked, when it last told the user anything,
    /// whether the user asked about it since, plus soft-budget / caching nudges.
    func taskRoundFacts(_ id: UUID) -> String? {
        guard let run = taskRuns[id] else { return nil }
        let elapsedSeconds = Date().timeIntervalSince(run.startedAt)
        var note = "\n\n[Harness note, facts for your own judgment: it is "
            + Self.clockFormatter.string(from: Date())
            + "; you have worked on this for \(Self.elapsed(since: run.startedAt)); "
        if let told = taskLastTold[id] {
            note += "you last told the user something \(Self.elapsed(since: told.at)) ago: \"\(told.text.prefix(120))\"."
        } else {
            note += "you have not told the user anything since it started."
        }
        if let asked = taskAttention.removeValue(forKey: id), !asked.isEmpty {
            note += " " + asked.joined(separator: " ")
        }
        note += TaskProposals.shared.facts(id)
        let stats = TaskProposals.shared.currentStats(id)
        if stats.steps >= 4 && !TaskProposals.shared.hasProposal(id) {
            note += " You have run \(stats.steps) steps without a proposal: call `proposal` action=write now with 3–5 short outcome milestones so the user can see progress."
        }
        if stats.slowShellStreak >= 3 {
            note += " The last \(stats.slowShellStreak) `run_shell` calls each took 15s+ (latest: \(stats.lastShellSeconds)s). Stop re-parsing raw files every turn: convert large .xlsx/.json files once into a local CSV or SQLite cache, or combine your remaining checks into one script."
        }
        if stats.steps >= Self.taskSoftStepBudget || elapsedSeconds >= Self.taskSoftTimeBudget {
            note += " Soft budget reached (\(stats.steps) steps, \(Self.elapsed(since: run.startedAt))): stop searching for new sources or adding new dimensions. Wrap up and deliver your best answer from the data you already have (state any assumptions/caveats explicitly), or if a key definition blocks you, pause with `tell_user` awaits_reply=true."
        }
        return note + "]"
    }

    /// `tell_user`: a running task's message, posted in the main thread
    /// under the task and sent to the user's chat apps. `interrupt` also
    /// shows a notification when the panel is closed.
    func postTaskUpdate(threadID: UUID, text: String, interrupt: Bool) -> String {
        guard let mi = history.firstIndex(where: { $0.mainThread && $0.source == .ask }) else {
            return "There is no main conversation to write to. Put this in your report instead."
        }
        var line = Turn(role: "assistant", text: text)
        line.proactive = true
        line.threadLink = threadID
        line.threadReport = true
        line.sentAt = Date()
        subThreadReports[threadID] = line
        let mainID = history[mi].id
        history[mi].turns = applyingSubThreadReports(history[mi].conversation)
        history[mi].a = text
        history[mi].t = Date()
        if threadHistoryID == mainID, !turns.isEmpty {
            turns = applyingSubThreadReports(turns)
        }
        saveHistory()
        touchMainThreadPeek(mainID)
        if interrupt, !open {
            let title = taskTitle(threadID)
            if !RestingResult.shared.show(title, failed: false, kind: .message) {
                NotificationService.shared.postAnswerReady(
                    threadID: mainID, title: title, question: title,
                    answer: text, proactive: true)
            }
        }
        taskLastTold[threadID] = (Date(), text)
        return "Sent to the user."
    }

    /// The newest finished paragraph of a task's live text: the sentence it
    /// wrote before its latest steps. A paragraph still streaming counts only
    /// once a step has started after it, or it ends a sentence.
    static func taskNarration(in text: String, stepRunning: Bool) -> String? {
        var paragraphs = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let last = paragraphs.last else { return nil }
        let ends: Set<Character> = ["。", ".", "!", "！", "?", "？", ":", "：", ")", "）"]
        if !stepRunning, let c = last.last, !ends.contains(c) { paragraphs.removeLast() }
        guard var line = paragraphs.last else { return nil }
        line = line.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#-*> ").union(.whitespaces)) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if line.count > 240 { line = String(line.prefix(239)) + "…" }
        return line.isEmpty ? nil : line
    }

    /// Bring `taskNarrations` and the Telegram status messages in line with
    /// the running tasks. Polled while any task runs.
    private func refreshTaskStatus() {
        let running = Set(taskRuns.keys)
        for id in Array(taskNarrations.keys) where !running.contains(id) {
            taskNarrations[id] = nil
        }
        for id in Array(taskLastTold.keys) where !running.contains(id) { taskLastTold[id] = nil }
        for id in Array(taskAttention.keys) where !running.contains(id) { taskAttention[id] = nil }
        for id in Array(taskStatusSentText.keys) where !running.contains(id) {
            taskStatusSentText[id] = nil
            taskStatusSentAt[id] = nil
            TelegramBridge.shared.taskStatus(task: id, threadID: id, text: nil)
        }
        if running.isEmpty {
            taskStatusTimer?.invalidate()
            taskStatusTimer = nil
            return
        }
        if taskStatusTimer == nil {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshTaskStatus() }
            }
            RunLoop.main.add(timer, forMode: .common)
            taskStatusTimer = timer
        }
        let mainID = history.first(where: { $0.mainThread && $0.source == .ask })?.id
        for id in running {
            guard let turn = liveTaskTurn(id),
                  let said = Self.taskNarration(in: turn.text, stepRunning: turn.toolActivity != nil)
            else { continue }
            if taskNarrations[id] != said { taskNarrations[id] = said }
            // A task's progress is not a main-thread line, so it is not sent
            // to Telegram or Signal (`syncChannels`).
        }
    }

    /// The task an id from the list names: a running task or a sub-thread.
    private func resolveTask(_ idPrefix: String) throws -> UUID {
        let needle = idPrefix.lowercased()
        if !needle.isEmpty {
            if let run = taskRuns.keys.first(where: { $0.uuidString.lowercased().hasPrefix(needle) }) {
                return run
            }
            if let item = subThreads.first(where: { $0.id.uuidString.lowercased().hasPrefix(needle) }) {
                return item.id
            }
        }
        throw TaskToolError(message: "No task has the id \(idPrefix). Use an id from the task list.")
    }

    /// `start_task`: run `brief` in a sub-thread of its own (or `continuing`
    /// one), detached, and report back to the main thread when it ends.
    func startTask(title: String, brief: String, continuing: String?,
                   fromAnswerID: UUID, fromThreadID: UUID) throws -> String {
        guard taskRuns[fromThreadID] == nil else {
            throw TaskToolError(message: "You are a background task. Do the work here.")
        }
        guard history.contains(where: { $0.mainThread && $0.source == .ask }) else {
            throw TaskToolError(message: "Background tasks report to the main conversation, and "
                + "there is none (Settings → Chat → unified threads is off). Do the work here.")
        }
        let continuingID = try continuing.map { try resolveTask($0) }
        if let busy = taskWriting(objectsIn: brief, except: continuingID) {
            return busy
        }
        if let continuing {
            let id = try resolveTask(continuing)
            if inFlightRounds.contains(where: { $0.threadID == id }) {
                return try messageTask(continuing, message: brief)
            }
            TaskGrantStore.shared.set(thread: id, allow: [],
                                      userWords: userWords(beforeAnswer: fromAnswerID))
            try runTaskRound(threadID: id, seed: taskSeed(id), question: brief)
            addTaskLink(id, to: fromAnswerID)
            return "Task \(Self.shortThreadID(id)) is working again. Its report reaches you and "
                + "the user when it ends. Tell the user in one line, then go on."
        }
        let name = title.isEmpty ? String(brief.prefix(30)) : title
        // The grant is keyed by the thread the round lands on. Its first
        // question is built after this returns, so it reads the grant.
        let words = userWords(beforeAnswer: fromAnswerID)
        let id = try runTaskRound(threadID: UUID(), seed: [], question: brief, title: name)
        TaskGrantStore.shared.set(thread: id, allow: [], userWords: words)
        addTaskLink(id, to: fromAnswerID)
        return "Task \(Self.shortThreadID(id)) (\"\(name)\") started. Its report reaches you and "
            + "the user when it ends. Tell the user in one line that a background task is doing it, "
            + "then go on. The task has started; what it works on is not done or running yet, so a line "
            + "like \"在跑了\" reads as the thing they asked for already working (2026-12-10 00:16, "
            + "port 8790 was still closed)."
    }

    /// When a running task other than `except` has written an object the
    /// brief names (`TaskResources`), the tool result that says so; the new
    /// task does not start. One object, one writer at a time.
    /// The objects a task works on: those its brief names, from the moment it
    /// starts, and those it has written. The brief is its thread's first
    /// message, saved with the thread, so a task resumed after a restart
    /// holds them again. On 2026-12-03 14:23 a second task started on a sheet
    /// the first had not written yet, and after the 14:33 restart two tasks
    /// wrote one sheet in turn.
    func claimedObjects(_ threadID: UUID) -> [ToolResourceRef] {
        var refs = TaskResources.shared.resources(threadID)
        let item = history.first { $0.id == threadID }
        let brief = item?.conversation.first(where: { $0.role == "user" })?.text ?? item?.q ?? ""
        for id in TaskResources.mentioned(in: brief).sorted() where !refs.contains(where: { $0.id == id }) {
            if id.hasPrefix("/") {
                // A path counts when it names a file: a project folder two
                // tasks both mention is not one object.
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: id, isDirectory: &isDir)
                guard !(id as NSString).pathExtension.isEmpty, !(exists && isDir.boolValue) else { continue }
                refs.append(ToolResourceRef(kind: "file", id: id))
            } else {
                refs.append(ToolResourceRef(kind: "object", id: id))
            }
        }
        return refs
    }

    /// A fact for a round outside a task that wrote an object a running task
    /// works on (`claimedObjects`). It does not stop the write: the user is
    /// there, and the model decides whether to tell the task.
    func claimOverlapNote(_ calls: [ToolInvocation], except: UUID) -> String? {
        let written = Set(calls.filter { !$0.isError }
            .flatMap { TaskResources.writes(name: $0.name, input: $0.input) }.map(\.id))
        guard !written.isEmpty else { return nil }
        var lines: [String] = []
        for run in taskRuns.values.sorted(by: { $0.startedAt < $1.startedAt }) where run.threadID != except {
            let shared = claimedObjects(run.threadID).filter { written.contains($0.id) }
            guard !shared.isEmpty else { continue }
            lines.append("Task \(Self.shortThreadID(run.threadID)) (\"\(taskTitle(run.threadID).prefix(60))\") "
                + "is also working on \(shared.map(\.label).joined(separator: ", ")) since "
                + "\(Self.taskIndexFormatter.string(from: run.startedAt)). Tell it what you changed "
                + "with message_task, or leave this object to it.")
        }
        return lines.isEmpty ? nil : "\n\n[Harness note, not from the user: " + lines.joined(separator: " ") + "]"
    }

    private func taskWriting(objectsIn brief: String, except: UUID?) -> String? {
        let named = TaskResources.mentioned(in: brief)
        guard !named.isEmpty else { return nil }
        for run in taskRuns.values.sorted(by: { $0.startedAt < $1.startedAt }) where run.threadID != except {
            let shared = claimedObjects(run.threadID).filter { named.contains($0.id) }
            guard !shared.isEmpty else { continue }
            let started = Self.taskIndexFormatter.string(from: run.startedAt)
            let now = taskActivity(run.threadID).map { " Now: \($0)." } ?? ""
            return "Not started. Task \(Self.shortThreadID(run.threadID)) (\"\(taskTitle(run.threadID).prefix(60))\"), "
                + "running since \(started), is working on \(shared.map(\.label).joined(separator: ", ")).\(now) "
                + "To add to its work, use message_task with its id. To change how it does the work, "
                + "stop_task it first, then start_task."
        }
        return nil
    }

    /// The user's message that the round answering `answerID` was asked,
    /// word for word.
    private func userWords(beforeAnswer answerID: UUID) -> String {
        guard let round = inFlightRounds.first(where: { $0.answerID == answerID }),
              let index = round.thread.firstIndex(where: { $0.id == answerID }) else { return "" }
        return round.thread[..<index].last(where: { $0.role == "user" })?.text ?? ""
    }

    /// `message_task`: steer a running task, or give a finished one more work.
    func messageTask(_ idPrefix: String, message: String) throws -> String {
        let id = try resolveTask(idPrefix)
        // The user's answer to the task's open question: the question closes,
        // and the task revises its proposal from it.
        if TaskProposals.shared.proposal(id)?.openQuestion != nil {
            TaskProposals.shared.setQuestion(id, nil)
        }
        if inFlightRounds.contains(where: { $0.threadID == id }) {
            guard taskRuns[id] != nil else {
                throw TaskToolError(message: "That sub-thread is busy with a scheduled run. "
                    + "Try again when it finishes.")
            }
            if steerInboxes[id] == nil { openSteering(threadID: id) }
            _ = steer(threadID: id, text: message, tag: 0)
            return "Sent. The task reads it after its current step."
        }
        try runTaskRound(threadID: id, seed: taskSeed(id), question: message)
        return "The task is working on it. Its report reaches you and the user when it ends."
    }

    /// `stop_task`: stop a running task, keeping what it wrote.
    func stopTask(_ idPrefix: String) throws -> String {
        let id = try resolveTask(idPrefix)
        guard let run = taskRuns.removeValue(forKey: id) else {
            return inFlightRounds.contains(where: { $0.threadID == id })
                ? "That sub-thread is running a scheduled loop round, not a task. Stop the loop with manage_loop."
                : "That task is not running."
        }
        steerInboxes.removeValue(forKey: id)
        stoppedRounds.insert(id)
        if let task = compactRoundTasks.removeValue(forKey: id) {
            task.cancel()
        } else {
            answerTasks[run.answerID]?.cancel()
        }
        return "Stopped."
    }

    /// `read_task`: a task's status and recent messages.
    func readTask(_ idPrefix: String, askedIn answerID: UUID? = nil) throws -> String {
        let id = try resolveTask(idPrefix)
        // The user asking about a running task is what it most needs to know
        // about their interest in it. It reads this after its current step.
        if taskRuns[id] != nil, let answerID {
            let words = userWords(beforeAnswer: answerID).trimmingCharacters(in: .whitespacesAndNewlines)
            taskAttention[id, default: []].append(
                "At \(Self.clockFormatter.string(from: Date())) the user asked their main conversation about "
                + "this task" + (words.isEmpty ? "." : ": \"\(words.prefix(300))\""))
        }
        var out = "Task \(Self.shortThreadID(id)) \"\(taskTitle(id))\": "
        if taskRuns[id] != nil {
            out += "running" + (taskActivity(id).map { ", now: \($0)" } ?? "") + ".\n"
        } else {
            out += (history.first(where: { $0.id == id })?.failed ?? false) ? "failed.\n" : "finished.\n"
        }
        let recent = subThreadConversation(for: id)
            .filter { !$0.isLocal && !$0.isError && $0.threadLink == nil }
            .filter { $0.role == "user" || !$0.text.isEmpty }
            .suffix(12)
        out += "Its recent messages, oldest first:\n"
        for turn in recent {
            let who = turn.role == "user" ? "Brief" : "Task"
            out += "\n\(who): \(turn.text.prefix(1500))\n"
        }
        return out
    }

    /// A sub-thread's saved turns, with any turn a quit left streaming settled.
    private func taskSeed(_ id: UUID) -> [Turn] {
        var seed = history.first(where: { $0.id == id })?.conversation ?? []
        for i in seed.indices where seed[i].streaming {
            seed[i].streaming = false
            seed[i].toolActivity = nil
        }
        return seed
    }

    /// Run one task round on `threadID`, detached. Returns the thread it
    /// landed on (a new id when `seed` is empty).
    @discardableResult
    private func runTaskRound(threadID: UUID, seed: [Turn], question: String,
                              title: String? = nil, keepThreadID: Bool = false) throws -> UUID {
        nextSubmitTaskRound = true
        nextSubmitTaskTitle = title
        nextSubmitKeepThreadID = keepThreadID
        lastDetachedAnswerID = nil
        // A task usually starts from inside a main-thread round still on
        // screen: its wait state stays that round's.
        let savedWait = (thinking, thinkingAnswerID, thinkingActivity, thinkingActivityOrb,
                         hasUsedToolThisRound)
        defer {
            thinking = savedWait.0
            thinkingAnswerID = savedWait.1
            thinkingActivity = savedWait.2
            thinkingActivityOrb = savedWait.3
            hasUsedToolThisRound = savedWait.4
        }
        let landed = runDetachedRound(threadID: threadID, seed: seed, question: question,
                                      trackCompactTask: true,
                                      surface: NoNoRequestContext.task,
                                      mintsMirror: false)
        nextSubmitTaskRound = false
        nextSubmitTaskTitle = nil
        nextSubmitKeepThreadID = false
        guard let landed, let answer = lastDetachedAnswerID else {
            throw TaskToolError(message: "The task could not start. Do the work here.")
        }
        if let i = history.firstIndex(where: { $0.id == landed }) {
            history[i].subThread = true
            if let title, !title.isEmpty, history[i].title == nil { history[i].title = title }
        }
        taskRuns[landed] = TaskRun(threadID: landed, answerID: answer,
                                   startedAt: taskRuns[landed]?.startedAt ?? Date())
        openSteering(threadID: landed)
        return landed
    }

    /// Put a link line to task `id` under the answer of the round that
    /// started it, when that round is saved.
    private func addTaskLink(_ id: UUID, to answerID: UUID) {
        guard !(pendingTaskLinks[answerID] ?? []).contains(where: { $0.threadLink == id }) else { return }
        var link = Turn(role: "assistant", text: taskTitle(id))
        link.threadLink = id
        link.sentAt = Date()
        pendingTaskLinks[answerID, default: []].append(link)
    }

    /// The link lines a round started, placed under its answer in `thread`
    /// and in the thread on screen.
    /// The round's `question_after_answer` questions as one assistant message right under
    /// its answer: the panel draws it as its own bubble and `syncChannels`
    /// sends it as its own message.
    func applyingRoundQuestions(_ thread: [Turn], threadID: UUID, answerID: UUID?) -> [Turn] {
        guard let answerID, let questions = pendingRoundQuestions.removeValue(forKey: answerID),
              let a = thread.firstIndex(where: { $0.id == answerID }) else { return thread }
        var line = Turn(role: "assistant", text: questions.joined(separator: "\n\n"))
        line.sentAt = Date()
        var out = thread
        out.insert(line, at: a + 1)
        if threadHistoryID == threadID, let i = turns.firstIndex(where: { $0.id == answerID }) {
            turns.insert(line, at: i + 1)
        }
        return out
    }

    func applyingTaskLinks(_ thread: [Turn], threadID: UUID, answerID: UUID?) -> [Turn] {
        guard let answerID, let links = pendingTaskLinks.removeValue(forKey: answerID),
              let a = thread.firstIndex(where: { $0.id == answerID }) else { return thread }
        // A link's title is the task's title now (the row may have been named
        // since the round started it).
        let fresh = links.map { link -> Turn in
            var link = link
            if let id = link.threadLink { link.text = taskTitle(id) }
            return link
        }.filter { link in !thread.contains(where: { $0.id == link.id }) }
        var out = thread
        out.insert(contentsOf: fresh, at: a + 1)
        if threadHistoryID == threadID, let i = turns.firstIndex(where: { $0.id == answerID }),
           !turns.contains(where: { turn in fresh.contains { $0.id == turn.id } }) {
            turns.insert(contentsOf: fresh, at: i + 1)
        }
        return out
    }

    /// A task round was saved. Messages sent to it that it never read start
    /// its next round; otherwise the task is done and reports to the main
    /// thread.
    func taskRoundSettled(threadID: UUID, answerID: UUID, answer: Turn?, failed: Bool) {
        guard let run = taskRuns[threadID], run.answerID == answerID else { return }
        let told = taskLastTold[threadID]
        let unread = takeSteered(threadID: threadID) ?? []
        _ = closeSteering(threadID: threadID)
        if !unread.isEmpty, !failed {
            // The round's snapshot is saved; the next one starts from it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.taskRuns[threadID] != nil else { return }
                do {
                    try self.runTaskRound(threadID: threadID, seed: self.taskSeed(threadID),
                                          question: unread.joined(separator: "\n\n"))
                } catch {
                    self.taskRuns[threadID] = nil
                }
            }
            return
        }
        // The connection dropped mid-round: the round ended, the work did
        // not. Its partial text is not a result, so it does not report; the
        // task carries on from its saved snapshot.
        if !failed, answer?.interrupted == true {
            if run.resumes < Self.taskResumeLimit {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.taskRuns[threadID] != nil else { return }
                    do {
                        try self.runTaskRound(threadID: threadID,
                                              seed: self.taskSeedForResume(threadID),
                                              question: Self.continueInstruction)
                        self.taskRuns[threadID]?.resumes = run.resumes + 1
                    } catch {
                        self.taskRuns[threadID] = nil
                        self.postTaskFailure(threadID: threadID, reason: Self.connectionLostReason)
                    }
                }
                return
            }
            taskRuns[threadID] = nil
            postTaskFailure(threadID: threadID, reason: Self.connectionLostReason)
            return
        }
        // The model's rate limit outlasted `ModelGateway.maxWait`. Reporting it
        // through a main-thread round would send one more request into the same
        // limit (2026-12-02 21:27: the report itself came back as the 429). Say
        // it in one fixed line, wait for the gates to open, and carry on.
        if failed, Self.isRateLimitText(answer?.text ?? ""), run.resumes < Self.taskResumeLimit {
            if run.resumes == 0 {
                var line = Turn(role: "assistant", text: L("task.rateLimited", taskTitle(threadID)))
                line.sentAt = Date()
                postSubThreadReport(threadID: threadID, answer: line, mustReport: true, verbatim: true)
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                while let until = ModelGateway.latestClosedUntil {
                    let secs = max(1, until.timeIntervalSinceNow)
                    try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                }
                await MainActor.run {
                    guard let self, self.taskRuns[threadID] != nil else { return }
                    var seed = self.taskSeedForResume(threadID)
                    seed.removeAll { $0.id == answerID && $0.isError }
                    do {
                        try self.runTaskRound(threadID: threadID, seed: seed,
                                              question: Self.continueInstruction)
                        self.taskRuns[threadID]?.resumes = run.resumes + 1
                    } catch {
                        self.taskRuns[threadID] = nil
                        self.postTaskFailure(threadID: threadID, reason: answer?.text ?? "")
                    }
                }
            }
            return
        }
        taskRuns[threadID] = nil
        if failed {
            postTaskFailure(threadID: threadID, reason: answer?.text ?? "")
        } else if let answer {
            reportTaskInMainThread(threadID: threadID, output: answer.text, failed: false, told: told)
        }
    }

    /// A task ended. The assistant the user talks to in the main thread hears
    /// it, the way a person hears back from someone they handed work to, and
    /// tells the user in its own round: it has the conversation, knows what
    /// the user asked for and what the user can do, and can start the work
    /// again itself. The note is hidden from the user; only the answer shows.
    /// A loop round failed, the first time since one worked. The main thread
    /// hears it the way it hears a task's end, and tells the user what
    /// stopped and what they can do.
    private func reportLoopFailure(_ loop: ChatLoopManager.ChatLoop, failure: LoopFailure,
                                   error: String, next: Date?) {
        // When no model round can be run in the main thread (none yet, the
        // welcome guide is landing its messages there, or the borrow is
        // refused), the failure still reaches the user as the loop's report.
        func reportVerbatim() {
            var answer = Turn(role: "assistant", text: L("task.failed", String(error.prefix(300))))
            answer.sentAt = Date()
            postSubThreadReport(threadID: loop.threadID, answer: answer, mustReport: true, verbatim: true)
        }
        guard let main = history.first(where: { $0.mainThread && $0.source == .ask }) else {
            reportVerbatim()
            return
        }
        guard main.id != loop.threadID else { return }
        if failure == .network {
            loopNetworkFailures[loop.threadID] = (Date(), String(error.prefix(120)), next)
            return
        }
        let at = Self.taskIndexFormatter.string(from: Date())
        let state = next.map { "will retry at \(Self.taskIndexFormatter.string(from: $0))" }
            ?? "is paused until the user continues it"
        let note = "[Not from the user. Loop \"\(taskTitle(loop.threadID).prefix(60))\" round failed at \(at): "
            + "\(error.prefix(200)). Category: \(failure.rawValue). The loop \(state). Tell the user what "
            + "stopped and what they can do; if it is something you can fix with a tool (switch provider, "
            + "reconnect), say you will and do it. Later failures of this loop are not reported until a "
            + "round works again.]"
        var seed = main.conversation
        for i in seed.indices where seed[i].streaming {
            seed[i].streaming = false
            seed[i].toolActivity = nil
        }
        let guideLanding = welcomeGuide?.threadID == main.id
        if guideLanding || runDetachedRound(threadID: main.id, seed: seed, question: note,
                                            hideUserBubble: true, trackCompactTask: true,
                                            surface: NoNoRequestContext.ask, mintsMirror: false) == nil {
            reportVerbatim()
        }
    }

    private func reportTaskInMainThread(threadID: UUID, output: String, failed: Bool,
                                        told: (at: Date, text: String)? = nil) {
        guard let main = history.first(where: { $0.mainThread && $0.source == .ask }) else {
            var answer = Turn(role: "assistant", text: output)
            answer.sentAt = Date()
            postSubThreadReport(threadID: threadID, answer: answer, mustReport: true, verbatim: failed)
            return
        }
        let title = taskTitle(threadID)
        let body = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let writes = Self.taskWritesFact(threadID)
        let note = failed
            ? "[Not from the user. The background task \"\(title)\" you started ended without a result: \(body.prefix(300)). The user has not been told. Tell them what this means for what they asked you for. If the work still needs doing, start it again yourself rather than asking them to.\(writes)]"
            : "[Not from the user. The background task \"\(title)\" you started has finished. Its final output:\n\n\(body.prefix(4000))\n\n"
                + (told.map { "The task already told the user at \(Self.taskIndexFormatter.string(from: $0.at)): \"\($0.text.prefix(600))\" " }
                   ?? "The user has not seen this output, only what you or the task told them before. ")
                + "When this output says what the task was about to do rather than what it found or made, the task "
                + "stopped before doing it and what it promised does not exist yet: do not tell the user it is done "
                + "(on 2026-12-11 a task ended \"查完即成稿\" and the reply began \"文档我整理好了\"). "
                + "Tell them the result as you would after doing the work yourself. They know only the messages they "
                + "can see in this conversation: a name, place, number or term from the output that you use needs "
                + "its own few words in your reply. Later rounds keep only your reply, not this output. If the user already knows "
                + "everything in the output, reply with exactly SKIP. If something is left undone, do it or "
                + "start it again yourself rather than asking them to.\(writes)]"
        var seed = main.conversation
        for i in seed.indices where seed[i].streaming {
            seed[i].streaming = false
            seed[i].toolActivity = nil
        }
        lastDetachedAnswerID = nil
        guard runDetachedRound(threadID: main.id, seed: seed, question: note,
                               hideUserBubble: true, trackCompactTask: true,
                               surface: NoNoRequestContext.ask, mintsMirror: false) != nil,
              let answerID = lastDetachedAnswerID else {
            var answer = Turn(role: "assistant", text: failed ? L("task.failed", String(body.prefix(300))) : body)
            answer.sentAt = Date()
            postSubThreadReport(threadID: threadID, answer: answer, mustReport: true, verbatim: failed)
            return
        }
        taskReportRounds[answerID] = threadID
    }

    /// How many times a task round cut off by a dropped connection is started
    /// again before the task is reported as failed.
    private static let taskResumeLimit = 3

    /// The task reports a main-thread round has already been given.
    final class ReportsGiven { var ids = Set<UUID>() }

    /// Task reports posted to main thread `threadID` after `since` that this
    /// round has not been given yet, as a harness note; nil when none.
    func reportsArrived(in threadID: UUID, since: Date, given: ReportsGiven) -> String? {
        let saved = history.first(where: { $0.id == threadID })?.conversation ?? []
        let pending = history.first(where: { $0.id == threadID })?.mainThread == true
            ? Array(subThreadReports.values) : []
        var seen = Set<UUID>()
        let fresh = (saved + pending).filter { turn in
            turn.threadReport && (turn.sentAt ?? .distantPast) > since
                && !given.ids.contains(turn.id) && seen.insert(turn.id).inserted
        }.sorted { ($0.sentAt ?? .distantPast) < ($1.sentAt ?? .distantPast) }
        guard !fresh.isEmpty else { return nil }
        for turn in fresh { given.ids.insert(turn.id) }
        let lines = fresh.map { turn -> String in
            let title = turn.threadLink.map { taskTitle($0) } ?? ""
            let at = Self.taskIndexFormatter.string(from: turn.sentAt ?? Date())
            return "- Task \"\(title.prefix(60))\" (\(at)): \(turn.text.prefix(800))"
        }
        return "\n\n[Harness note, not from the user: these task reports reached the user while you "
            + "were working. They are already shown to the user.\n" + lines.joined(separator: "\n") + "]"
    }

    /// A round's whole answer is the word SKIP.
    static func isSkipReply(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).uppercased() == "SKIP"
    }

    /// "\nThis task wrote: …" for the note a task's end sends the main
    /// thread: the objects it wrote (`TaskResources`), with any local file
    /// that is not on disk marked. Empty when it wrote nothing.
    static func taskWritesFact(_ id: UUID) -> String {
        let refs = TaskResources.shared.resources(id)
        guard !refs.isEmpty else { return "" }
        let items = refs.prefix(12).map { ref -> String in
            if ref.kind == "file", !FileManager.default.fileExists(atPath: ref.id) {
                return "\(ref.label) (not on disk)"
            }
            return ref.label
        }
        return "\nThis task wrote: " + items.joined(separator: ", ") + "."
    }

    /// Whether a failed round's text is the rate-limit line
    /// (`OpenAICompatAIService.ServiceError` for a 429), for any provider.
    static func isRateLimitText(_ text: String) -> Bool {
        let parts = L("error.rateLimited", "\u{1}").components(separatedBy: "\u{1}")
        guard parts.count == 2 else { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix(parts[0]) && t.hasSuffix(parts[1]) && t.count > parts[0].count + parts[1].count
    }

    /// The reason a task gives when the connection kept dropping.
    private static var connectionLostReason: String {
        L("error.interrupted").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "—-")))
    }

    /// `taskSeed`, with the "connection lost" line taken off the cut-off
    /// answer so the next round reads only what the task wrote.
    private func taskSeedForResume(_ id: UUID) -> [Turn] {
        var seed = taskSeed(id)
        let suffix = L("error.interrupted")
        for i in seed.indices where seed[i].interrupted {
            if seed[i].text.hasSuffix(suffix) { seed[i].text.removeLast(suffix.count) }
            seed[i].interrupted = false
        }
        return seed
    }

    /// A task that ended without a report: one line in the main thread.
    private func postTaskFailure(threadID: UUID, reason: String) {
        reportTaskInMainThread(threadID: threadID, output: reason, failed: true)
    }

    private func isMainThreadForRouting(_ threadID: UUID) -> Bool {
        unifiedThreadsEnabled
            && (history.first(where: { $0.id == threadID })?.mainThread ?? false)
    }

    /// Replace each moved round in `thread` with its link line.
    func applyingThreadRelocations(_ thread: [Turn]) -> [Turn] {
        guard !threadRelocations.isEmpty else { return thread }
        var out = thread
        for (questionID, moved) in threadRelocations {
            guard let qi = out.firstIndex(where: { $0.id == questionID }) else { continue }
            out.removeAll { $0.id == moved.answerID }
            if let qi2 = out.firstIndex(where: { $0.id == questionID }) {
                out[qi2] = moved.link
            } else if qi < out.count {
                out.insert(moved.link, at: qi)
            }
        }
        return out
    }

    /// File a settled main-thread round into the sub-thread it asked for, while
    /// keeping the exchange in the main thread so the main thread stays the
    /// single place the user reads and replies.
    func relocateRound(answerID: UUID, mainID: UUID, route: ThreadRoute) {
        guard let mi = history.firstIndex(where: { $0.id == mainID }) else { return }
        let mainTurns = history[mi].conversation
        guard let ai = mainTurns.firstIndex(where: { $0.id == answerID }),
              let qi = mainTurns[..<ai].lastIndex(where: { $0.role == "user" && $0.loopRound == nil })
        else { return }
        let question = mainTurns[qi]
        let answer = mainTurns[ai]
        let needsTitle = route.title.isEmpty

        // The sub-thread.
        var item: HistoryItem
        if !route.isNew, let ti = history.firstIndex(where: { $0.id == route.target }) {
            item = history.remove(at: ti)
            item.turns = item.conversation + [question, answer]
            item.a = answer.text
            item.t = Date()
        } else {
            item = HistoryItem(id: route.target, q: question.text, a: answer.text, t: Date(),
                               turns: [question, answer])
            item.title = needsTitle ? nil : route.title
            item.subThread = true
        }

        history.insert(item, at: 0)
        saveHistory()
        if needsTitle { titleSubThread(route.target, linkQuestionID: nil) }
    }

    /// Name a sub-thread from its conversation, and the main thread's link
    /// line with it.
    func titleSubThread(_ id: UUID, linkQuestionID: UUID?) {
        guard let thread = history.first(where: { $0.id == id })?.conversation,
              !thread.isEmpty else { return }
        let service = backgroundService(ai)
        Task { [weak self] in
            guard let self,
                  let title = await self.generateTitle(for: thread, service: service) else { return }
            await MainActor.run {
                guard let i = self.history.firstIndex(where: { $0.id == id }) else { return }
                self.history[i].title = title
                if let q = linkQuestionID, var moved = self.threadRelocations[q] {
                    moved.link.text = title
                    self.threadRelocations[q] = moved
                    for m in self.history.indices where self.history[m].mainThread {
                        var turns = self.history[m].conversation
                        if let l = turns.firstIndex(where: { $0.threadLink == id && !$0.threadReport }) {
                            turns[l].text = title
                            self.history[m].turns = turns
                        }
                    }
                    if let l = self.turns.firstIndex(where: { $0.threadLink == id && !$0.threadReport }) {
                        self.turns[l].text = title
                    }
                }
                self.saveHistory()
            }
        }
    }

    /// Loops started before sub-threads ran in the main thread. Each moves to
    /// a sub-thread of its own, with the rounds it already ran. Runs once.
    func moveLoopsOutOfMainThread() {
        let key = "loopsMovedToSubThreads"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let manager = ChatLoopManager.shared
        for loop in manager.loops {
            guard let mi = history.firstIndex(where: { $0.id == loop.threadID && $0.mainThread })
            else { continue }
            var mainTurns = history[mi].conversation
            let rounds = mainTurns.filter { $0.loopID == loop.id }
            mainTurns.removeAll { $0.loopID == loop.id }
            let last = rounds.last(where: { $0.role == "assistant" && !$0.isError })
            var item = HistoryItem(q: loop.prompt, a: last?.text ?? "",
                                   t: rounds.last?.sentAt ?? loop.startedAt,
                                   turns: rounds)
            item.subThread = true
            history[mi].turns = mainTurns
            history.insert(item, at: 0)
            manager.rehome(loopID: loop.id, to: item.id)
            if threadHistoryID == loop.threadID, !turns.isEmpty {
                turns.removeAll { $0.loopID == loop.id }
            }
            if !rounds.isEmpty { titleSubThread(item.id, linkQuestionID: nil) }
        }
        saveHistory()
    }

    private static let subThreadSecretaryPrompt = """
    You are the user's personal secretary on the main thread — your core job is \
    to act as a strict information filter and gatekeeper. A background \
    sub-thread just finished a run and handed its raw output to you.

    SCREEN FIRST — default to SKIP unless it genuinely deserves the user's attention:
    - Reply with the exact word SKIP (nothing else) when there is nothing \
    genuinely worth interrupting the user about: e.g. a routine check found \
    nothing new or no actionable change ("没有新增", "没有变化", "无异常", \
    "nothing new"), minor/irrelevant noise, or it only repeats what you \
    already told the user.
    - If the user corrected a fact in the main conversation, the correction is \
    true: never repeat the corrected claim, even if the sub-thread output or \
    your earlier report says it.
    - If you already asked the user for something and they have not answered, \
    do not ask again. Report only what changed.
    - Otherwise — ONLY when there is a real new finding, a meaningful change \
    they asked to watch for, an action/decision/login they need to take, or \
    the task reached its goal — write a short, direct message to the user.

    When you write to the user:
    - Address the user as "你" / "you" (never refer to them by name).
    - Speak directly about the substance in 1–3 crisp sentences: only the core \
    takeaway and any concrete next step (include the report/page URL on its own \
    line if one was updated).
    - Never use round numbers or check-in framing (no "第 N 轮", "本轮", \
    "这一轮", "本次巡检", "Round N") and never copy-paste the sub-thread's raw \
    log or narrate what it checked.
    - The sub-thread applies its own task. Report what its output says it \
    found and did; do not judge whether that followed the task, and never \
    write that something is wrong or needs changing unless the output says so.
    - Output ONLY SKIP or the message itself — no preamble, no labels. SKIP is \
    the English word, untranslated, whatever language the output is in.
    """

    private static let taskReportPrompt = """
    You speak for the user's assistant in the main conversation. A background \
    task the assistant started for the user has finished, and its final output \
    is below. Tell the user its result in your own words, in 1 to 4 short \
    sentences: the outcome first, then any step they need to take. Keep file \
    paths, links, names and numbers exactly as written. Address the user as \
    "you" in the language the task's output is in. Do not describe the steps \
    the task took. Output only the message.

    When "What you already told the user" is given, the user has read it. \
    Write only what the final output adds to it. If it adds nothing the user \
    needs, output exactly SKIP (the English word, untranslated).

    If the user corrected a fact in the main conversation, the correction is \
    true: never repeat the corrected claim, even if the output or your earlier \
    report says it. If you already asked the user for something and they have \
    not answered, do not ask again. Report only what changed.
    """

    /// Hand a sub-thread's newest loop output to the main thread's secretary:
    /// it screens out noise / "nothing new" runs silently, and only speaks to
    /// the user in its own concise voice when there is real signal.
    func postSubThreadReport(threadID: UUID, answer: Turn, sendToChannels: Bool = true,
                             mustReport: Bool = false, verbatim: Bool = false) {
        var body = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty, !verbatim {
            if loopsRunningAgain.remove(threadID) != nil {
                body += "\n\nThis loop's rounds had failed and the user was told; this round worked. "
                    + "Say in one short clause that it is running again."
            }
        }
        guard !body.isEmpty,
              let mi = history.firstIndex(where: { $0.mainThread && $0.source == .ask }),
              let sub = history.first(where: { $0.id == threadID })
        else { return }
        let service = backgroundService(ai)
        guard !(service is StubAIService) else { return }

        let subTitle = sub.displayTitle
        let boundLoop = ChatLoopManager.shared.loops.first(where: { $0.threadID == threadID })
        // A loop's prompt is the user's own words. A task's first message is
        // the brief the assistant wrote for it (tool names, parameters, retry
        // notes): it is not material for a line the user reads, so a task's
        // report is written from its title and output only.
        let taskPrompt = boundLoop?.prompt ?? ""
        let boundPageURL = boundLoop?.pageSlug.map { "https://\($0).\(PagesService.domain)" }
        let pageLinks = answer.sharedLinks.filter {
            URL(string: $0).flatMap(PagesService.slug(from:)) != nil
        }
        let reportURLs = Array(Set(pageLinks + (boundPageURL.map { [$0] } ?? [])))
        let previousReport = history[mi].conversation
            .last(where: { $0.threadReport && $0.threadLink == threadID })?.text
        let context = mainThreadContext(for: threadID)
        let sentAt = answer.sentAt ?? Date()

        Task { [weak self] in
            guard let self else { return }
            let screened = verbatim ? body : await self.screenSubThreadReport(
                title: subTitle, task: taskPrompt, rawOutput: body,
                previousReport: previousReport, context: context,
                pageURL: boundPageURL, service: service,
                mustReport: mustReport)
            guard var distilled = screened else { return }
            for pageURL in reportURLs where !distilled.localizedCaseInsensitiveContains(pageURL) {
                distilled += "\n\n" + pageURL
            }
            await MainActor.run {
                guard let mi = self.history.firstIndex(where: { $0.mainThread && $0.source == .ask })
                else { return }
                var line = Turn(role: "assistant", text: distilled)
                line.proactive = true
                line.sharedLinks = reportURLs
                line.threadLink = threadID
                line.threadReport = true
                line.sentAt = sentAt
                self.subThreadReports[threadID] = line
                let mainID = self.history[mi].id
                self.history[mi].turns = self.applyingSubThreadReports(self.history[mi].conversation)
                self.history[mi].a = distilled
                self.history[mi].t = Date()
                if self.threadHistoryID == mainID, !self.turns.isEmpty {
                    self.turns = self.applyingSubThreadReports(self.turns)
                }
                self.saveHistory()
                self.touchMainThreadPeek(mainID)
                // The channels get this line from `syncChannels`.
                if sendToChannels {
                    // The panel is closed: banner the screened line, never
                    // the sub-thread's raw output.
                    if !self.open,
                       !RestingResult.shared.show(subTitle, failed: false, kind: .message) {
                        NotificationService.shared.postAnswerReady(
                            threadID: mainID, title: subTitle, question: subTitle,
                            answer: distilled, proactive: true)
                    }
                }
            }
        }
    }

    /// Ask the secretary model whether a sub-thread's raw output is worth
    /// telling the user, and if so, distill it into a short direct message.
    /// Returns `nil` when the secretary decides to stay silent (`SKIP`).
    /// What the main conversation holds for one sub-thread's report or
    /// loop round: the reports from it the user has not answered, and what
    /// was said in the main thread after its last report.
    struct MainThreadContext {
        var unanswered: [Turn] = []
        var since: [Turn] = []
        /// With `usersOnly`: the assistant line each user turn in `since`
        /// answered, keyed by the user turn's id. On 2026-12-08 the user
        /// wrote "停掉吧" about a spreadsheet task; the Gmail loop saw that
        /// line alone, took it as aimed at itself, and asked the user to
        /// pause it ("这个是什么东西" followed).
        var answered: [UUID: String] = [:]
        /// This sub-thread's reports in the main thread over the last 7 days,
        /// and whether the user quoted or reacted on each. On 2026-12-11
        /// Quest stopped a daily message nobody read and asked why; the xanllu
        /// loop's rounds had no way to know whether its reports were read.
        var recentReports: [(at: Date, answered: Bool)] = []
        var isEmpty: Bool { unanswered.isEmpty && since.isEmpty }
    }

    /// Longest stretch of main-thread text `mainThreadContext` hands over.
    private static let mainThreadContextLimit = 4000

    /// Read from the main thread. On 2026-12-04 the user said at 22:37 that
    /// the purifier's "filter 0%" was a dead reading; the loop's rounds and
    /// its reports, which saw only the loop thread and their own last report,
    /// told the user to replace the filter at 23:43 and 00:23. The make.fun
    /// loop asked the user three times to open a new conversation, unanswered.
    ///
    /// - `since`: the main thread's user and assistant turns after this
    ///   sub-thread's last report, without other sub-threads' reports;
    ///   newest kept up to `mainThreadContextLimit`.
    /// - `unanswered`: this sub-thread's reports after the user's last visible
    ///   message; empty when `since` holds a user message.
    ///
    /// A loop round passes `after` (its previous round's start) and
    /// `usersOnly`: on 2026-12-05 every 10-minute purifier round from 20:27
    /// to 02:06 re-read the same main-thread answers about Taipei politics
    /// and song lyrics, because a round that reports nothing leaves "since
    /// the last report" where it was. A round reads each user message once.
    func mainThreadContext(for threadID: UUID, after: Date? = nil,
                           usersOnly: Bool = false) -> MainThreadContext {
        guard let main = history.first(where: { $0.mainThread && $0.source == .ask }),
              main.id != threadID else { return .init() }
        let convo = main.conversation
        var out = MainThreadContext()
        let weekAgo = Date().addingTimeInterval(-7 * 86_400)
        for (index, turn) in zip(convo.indices, convo)
        where turn.threadReport && turn.threadLink == threadID && (turn.sentAt ?? .distantPast) > weekAgo {
            let head = String(turn.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
            let quoted = !head.isEmpty && convo[(index + 1)...].contains {
                $0.role == "user" && $0.text.contains("<quoted_message>") && $0.text.contains(head)
            }
            out.recentReports.append((turn.sentAt ?? Date(), quoted || !turn.userReactions.isEmpty))
        }
        var lastReport = convo.lastIndex { $0.threadReport && $0.threadLink == threadID }
        if let after, let lastSeen = convo.lastIndex(where: { ($0.sentAt ?? .distantPast) <= after }),
           lastSeen > (lastReport ?? -1) {
            lastReport = lastSeen
        }
        if let lastReport, lastReport + 1 < convo.endIndex {
            var budget = Self.mainThreadContextLimit
            var picked: [Turn] = []
            for index in convo[(lastReport + 1)...].indices.reversed() {
                let turn = convo[index]
                if turn.threadReport || turn.threadLink != nil { continue }
                if turn.role == "user", turn.hidesUserBubble { continue }
                if usersOnly, turn.role != "user" { continue }
                if turn.role == "assistant", turn.isError || turn.streaming { continue }
                let body = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                budget -= min(body.count, 800)
                if budget < 0 { break }
                picked.append(turn)
                if usersOnly,
                   let prior = convo[..<index].last(where: {
                       $0.role == "assistant" && !$0.isError && !$0.streaming
                           && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                   }) {
                    let what = prior.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    out.answered[turn.id] = String(what.prefix(160))
                }
            }
            out.since = picked.reversed()
        }
        if out.since.contains(where: { $0.role == "user" }) { return out }
        let lastUser = convo.lastIndex { $0.role == "user" && !$0.hidesUserBubble
            && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let start = lastUser.map { $0 + 1 } ?? convo.startIndex
        if start < convo.endIndex {
            var budget = Self.mainThreadContextLimit
            var picked: [Turn] = []
            for turn in convo[start...].reversed() where turn.threadReport && turn.threadLink == threadID {
                budget -= min(turn.text.count, 800)
                if budget < 0 { break }
                picked.append(turn)
            }
            out.unanswered = picked.reversed()
        }
        return out
    }

    /// One turn of `MainThreadContext` as a line.
    static func contextLine(_ turn: Turn) -> String {
        let at = turn.sentAt.map { taskIndexFormatter.string(from: $0) } ?? ""
        let who = turn.role == "user" ? "user" : "assistant"
        return "[\(at)] \(who): \(turn.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(800))"
    }

    private func screenSubThreadReport(
        title: String, task: String, rawOutput: String,
        previousReport: String?, context: MainThreadContext = .init(),
        pageURL: String?, service: AIService,
        mustReport: Bool = false
    ) async -> String? {
        var input = "Sub-thread: \(title)\n"
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTask.isEmpty {
            // Whole: on 2026-12-05 22:10 a 600-character cut ended before the
            // purifier loop's night rule, and the report told the user the
            // night mode the round had set correctly "needs changing back".
            input += "Task: \(trimmedTask.prefix(Self.mainThreadContextLimit))\n"
        }
        if let pageURL {
            input += "Report page URL: \(pageURL)\n"
        }
        if let prev = previousReport?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            input += "\nWhat you already told the user last time:\n\(prev.prefix(800))\n"
        }
        if !context.unanswered.isEmpty {
            input += "\nWhat you told the user from this sub-thread since they last wrote (no answer yet):\n"
                + context.unanswered.map(Self.contextLine).joined(separator: "\n") + "\n"
        }
        if !context.since.isEmpty {
            input += "\nThe main conversation since your last report from this sub-thread:\n"
                + context.since.map(Self.contextLine).joined(separator: "\n") + "\n"
        }
        input += "\nSub-thread's new raw output:\n\(rawOutput.prefix(3000))"

        // The user's memories, the same list every round reads: an
        // instruction they gave in any thread ("stop reporting exports")
        // reaches the line written for them here too.
        var system = mustReport ? Self.taskReportPrompt : Self.subThreadSecretaryPrompt
        if UserMemory.shared.enabled, !UserMemory.shared.entries.isEmpty {
            let memories = await UserMemory.shared.loadPromptList()
            if !memories.isEmpty {
                system += "\n\nThe user's saved memories follow. Any instruction in them about what "
                    + "to tell them, or not, applies here: follow it, and output SKIP when it rules "
                    + "the whole output out.\n" + memories
            }
        }
        do {
            var raw = ""
            let chunks = NoNoRequestContext.$current.withValue(
                NoNoRequestContext(surface: NoNoRequestContext.suggest)
            ) {
                service.stream(
                    system: system,
                    messages: [ChatMessage(role: "user", content: input)])
            }
            for try await chunk in chunks {
                raw += chunk
            }
            let cleaned = ReasoningTags.visible(raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // A task the user is waiting on always reports: its own words
            // when the summary comes back empty.
            let upper = cleaned.uppercased()
            let skipped = upper == "SKIP" || upper.hasPrefix("SKIP\n") || upper.hasPrefix("SKIP ")
            if mustReport {
                // A finished task whose result the user already heard from
                // its own `tell_user` line: the secretary may stay silent,
                // only when there is an earlier line to stand for it.
                let told = !context.unanswered.isEmpty
                    || !(previousReport ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if skipped, told { return nil }
                return cleaned.isEmpty || skipped ? String(rawOutput.prefix(1200)) : cleaned
            }
            guard !cleaned.isEmpty, !skipped else { return nil }
            return cleaned
        } catch {
            return mustReport ? String(rawOutput.prefix(1200)) : nil
        }
    }

    /// Clean up any earlier unscreened/raw pass-through `threadReport` turns
    /// in the main thread (old `isLocal` link lines, or verbatim copies that
    /// carried the sub-thread's raw text/sources) and re-screen them through
    /// the secretary so noise disappears and only real signal stays.
    func upgradeSubThreadReports() {
        guard let mi = history.firstIndex(where: { $0.mainThread && $0.source == .ask })
        else { return }
        var mainTurns = history[mi].conversation
        var toRescreen: [(threadID: UUID, answer: Turn)] = []
        var removed = false
        mainTurns.removeAll { turn in
            guard turn.threadReport, let subID = turn.threadLink else { return false }
            let subLast = history.first(where: { $0.id == subID })?.conversation.last(where: {
                $0.role == "assistant" && !$0.isError
                    && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
            let isRawPassThrough = turn.isLocal
                || !turn.sources.isEmpty
                || (subLast != nil && turn.text == subLast?.text)
            guard isRawPassThrough else { return false }
            if let subLast { toRescreen.append((subID, subLast)) }
            removed = true
            return true
        }
        guard removed else { return }
        history[mi].turns = mainTurns
        if let last = mainTurns.last(where: { $0.role == "assistant" && !$0.isError }) {
            history[mi].a = last.text
        }
        if threadHistoryID == history[mi].id, !turns.isEmpty {
            turns = mainTurns
        }
        saveHistory()
        touchMainThreadPeek(history[mi].id)
        for item in toRescreen {
            postSubThreadReport(threadID: item.threadID, answer: item.answer, sendToChannels: false)
        }
    }

    /// Put each sub-thread's newest report line at the end of `thread`, once.
    func applyingSubThreadReports(_ thread: [Turn]) -> [Turn] {
        guard !subThreadReports.isEmpty else { return thread }
        var out = thread
        for (sub, line) in subThreadReports.sorted(by: { ($0.value.sentAt ?? .distantPast) < ($1.value.sentAt ?? .distantPast) }) {
            if out.contains(where: { $0.id == line.id }) { continue }
            // Every report is appended; earlier ones stay where they were.
            out.append(line)
        }
        return out
    }

    /// Open a sub-thread in the right-side drawer instead of replacing the
    /// main thread full-screen. Ensures the main thread is open underneath when
    /// called from idle (e.g. a notification tap or loop row). Returns `true`
    /// if the drawer was opened.
    @discardableResult
    func openSubThread(_ id: UUID) -> Bool {
        guard history.contains(where: { $0.id == id })
            || inFlightRounds.contains(where: { $0.threadID == id })
        else { return false }
        if mode == .idle, !openMainThread() { return false }
        sidePageTab = .copies
        activeSubThreadID = id
        showRoutines = true
        return true
    }

    /// Put the main thread on screen (live round or saved turns). Returns
    /// `false` when there is no main thread to show.
    @discardableResult
    func openMainThread() -> Bool {
        guard let main = history.first(where: { $0.mainThread && $0.source == .ask })
        else { return false }
        showHistory = false
        highlightedHistoryIndex = nil
        if let round = inFlightRounds.last(where: { $0.threadID == main.id }) {
            attachInFlightRound(round)
        } else if !main.pending {
            text = ""
            turns = main.conversation
            threadHistoryID = main.id
            threadImages = nil
            mode = .result
        } else {
            return false
        }
        return true
    }

    /// A notification opened the panel or card on a thread (a tapped banner,
    /// the card unfolding for a reply). Never opens the sub-thread drawer: a
    /// sub-thread or loop thread id lands on the main thread instead.
    func openThreadFromNotification(id: UUID, live: Bool = false) {
        if isSubThreadID(id) {
            showRoutines = false
            if !openMainThread() { mode = .idle }
            openedFromNotification = true
            notificationExpandToken += 1
            return
        }
        if live { openLoopThread(id: id) } else { openCardThread(id: id) }
        openedFromNotification = true
        notificationExpandToken += 1
    }

    /// A sub-thread's conversation (live mirror if a round is streaming in it,
    /// otherwise its saved turns).
    func subThreadConversation(for id: UUID) -> [Turn] {
        if let round = inFlightRounds.last(where: { $0.threadID == id }) {
            return round.thread
        }
        return history.first(where: { $0.id == id })?.conversation ?? []
    }

    /// Display title for a sub-thread tag shown above a main-thread report.
    func subThreadTitle(for id: UUID) -> String? {
        guard let item = history.first(where: { $0.id == id }) else { return nil }
        let title = item.displayTitle
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }
}

/// Ask rounds in flight, one UserDefaults key per round. `submit` writes an
/// entry when a round starts and the round's task clears it when it ends, so an
/// entry found at launch is a round the previous process died during.
/// UserDefaults hands the write to cfprefsd, so it survives a SIGTERM/SIGKILL.
enum AskRoundJournal {
    struct Entry: Codable {
        let answerID: UUID
        let questionID: UUID
        let threadID: UUID
        let question: String
        let hidesUserBubble: Bool
        let startedAt: Date
        let isTask: Bool
        let title: String?

        init(answerID: UUID, questionID: UUID, threadID: UUID, question: String,
             hidesUserBubble: Bool, startedAt: Date,
             isTask: Bool = false, title: String? = nil) {
            self.answerID = answerID
            self.questionID = questionID
            self.threadID = threadID
            self.question = question
            self.hidesUserBubble = hidesUserBubble
            self.startedAt = startedAt
            self.isTask = isTask
            self.title = title
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            answerID = try c.decode(UUID.self, forKey: .answerID)
            questionID = try c.decode(UUID.self, forKey: .questionID)
            threadID = try c.decode(UUID.self, forKey: .threadID)
            question = try c.decode(String.self, forKey: .question)
            hidesUserBubble = try c.decode(Bool.self, forKey: .hidesUserBubble)
            startedAt = try c.decode(Date.self, forKey: .startedAt)
            isTask = (try? c.decodeIfPresent(Bool.self, forKey: .isTask)) ?? false
            title = try? c.decodeIfPresent(String.self, forKey: .title)
        }
    }

    private static let prefix = "askRoundInFlight."

    static func write(_ entry: Entry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        UserDefaults.standard.set(data, forKey: prefix + entry.answerID.uuidString)
    }

    static func clear(_ answerID: UUID) {
        UserDefaults.standard.removeObject(forKey: prefix + answerID.uuidString)
    }

    /// Every entry left behind, removed from disk as it is read.
    static func drain() -> [Entry] {
        let defaults = UserDefaults.standard
        var out: [Entry] = []
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            if let data = defaults.data(forKey: key),
               let entry = try? JSONDecoder().decode(Entry.self, from: data) {
                out.append(entry)
            }
            defaults.removeObject(forKey: key)
        }
        return out
    }
}
