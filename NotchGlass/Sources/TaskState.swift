import SwiftUI

// MARK: - A task's proposal
//
// Background tasks (sub-threads) write a short proposal once they have
// inspected the workspace/data, mark milestones as they go (single or batch),
// and flag `diverged` when the facts no longer match expectations. The store
// also tracks per-round step counts, failures, and slow-tool streaks for the
// harness's soft-budget and convergence nudges.

struct TaskProposal: Codable, Equatable {
    enum State: String, Codable { case pending, active, met, diverged }

    struct Line: Codable, Equatable, Identifiable {
        var id: Int
        /// The topic, one short line: all the user sees of it.
        var text: String
        var state: State = .pending
        /// What changed, when it diverged. For the task and the main thread.
        var note: String?
    }

    var goal: String
    var lines: [Line]
    /// The task's own detail: approach, tools, expected cost, boundaries.
    /// Never shown in the UI.
    var detail: String = ""
    var revision: Int = 1
    var updatedAt: Date = Date()
    /// The question the task put to the user and is waiting on, if any.
    var openQuestion: String?
}

@MainActor
final class TaskProposals: ObservableObject {
    static let shared = TaskProposals()

    struct RunStats {
        var steps: Int = 0
        var failures: Int = 0
        var recent: [String] = []
        /// Consecutive rounds running `run_shell` with high wall-clock cost,
        /// used to nudge caching instead of re-parsing large files every turn.
        var slowShellStreak: Int = 0
        var shellStreak: Int = 0
        var lastShellSeconds: Int = 0
    }

    @Published private(set) var byThread: [UUID: TaskProposal] = [:]
    /// Steps, failures and slow-tool streaks per running thread.
    private var stats: [UUID: RunStats] = [:]

    private static let key = "taskProposals"

    private init() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([String: TaskProposal].self, from: data) else { return }
        for (id, proposal) in saved { if let uuid = UUID(uuidString: id) { byThread[uuid] = proposal } }
    }

    private func save() {
        let raw = Dictionary(uniqueKeysWithValues: byThread.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    func proposal(_ id: UUID) -> TaskProposal? { byThread[id] }

    /// A new revision. Topics whose text is unchanged keep their state.
    func write(_ id: UUID, goal: String, topics: [String], detail: String) -> TaskProposal {
        let old = byThread[id]
        let lines = topics.enumerated().map { i, text -> TaskProposal.Line in
            var line = TaskProposal.Line(id: i + 1, text: text)
            if let kept = old?.lines.first(where: { $0.text == text }), kept.state != .diverged {
                line.state = kept.state
            }
            return line
        }
        let proposal = TaskProposal(goal: goal, lines: lines, detail: detail,
                                    revision: (old?.revision ?? 0) + 1)
        byThread[id] = proposal
        save()
        return proposal
    }

    func mark(_ id: UUID, line: Int, state: TaskProposal.State, note: String?) -> TaskProposal? {
        guard var proposal = byThread[id], let i = proposal.lines.firstIndex(where: { $0.id == line }) else { return nil }
        proposal.lines[i].state = state
        proposal.lines[i].note = state == .diverged ? note : nil
        proposal.updatedAt = Date()
        byThread[id] = proposal
        save()
        return proposal
    }

    /// Update several proposal lines in one tool call so marking progress does
    /// not burn extra LLM turns.
    func markBatch(_ id: UUID, updates: [(line: Int, state: TaskProposal.State, note: String?)])
        -> (proposal: TaskProposal, missing: [Int], diverged: [Int])? {
        guard var proposal = byThread[id] else { return nil }
        var missing: [Int] = []
        var diverged: [Int] = []
        var changed = false
        for u in updates {
            guard let i = proposal.lines.firstIndex(where: { $0.id == u.line }) else {
                missing.append(u.line)
                continue
            }
            proposal.lines[i].state = u.state
            proposal.lines[i].note = u.state == .diverged ? u.note : nil
            if u.state == .diverged { diverged.append(u.line) }
            changed = true
        }
        if changed {
            proposal.updatedAt = Date()
            byThread[id] = proposal
            save()
        }
        return (proposal, missing, diverged)
    }

    func hasProposal(_ id: UUID) -> Bool {
        guard let p = byThread[id] else { return false }
        return !p.lines.isEmpty
    }

    func hasDiverged(_ id: UUID) -> Bool {
        byThread[id]?.lines.contains(where: { $0.state == .diverged }) ?? false
    }

    func currentStats(_ id: UUID) -> RunStats {
        stats[id] ?? RunStats()
    }

    func resetStats(_ id: UUID) {
        stats[id] = RunStats()
    }

    func setQuestion(_ id: UUID, _ question: String?) {
        // Tasks no longer write a proposal: a question starts an empty one,
        // so the task list still shows that the task waits on the user.
        guard var proposal = byThread[id] ?? (question == nil ? nil : TaskProposal(goal: "", lines: [])) else { return }
        proposal.openQuestion = question
        byThread[id] = proposal
        save()
    }

    /// One tool step of a running task: counts it, its failed calls, and slow
    /// repeated `run_shell` streaks.
    func recordStep(_ id: UUID, _ calls: [ToolInvocation]) {
        var s = stats[id] ?? RunStats()
        s.steps += 1
        for call in calls where call.isError {
            s.failures += 1
            s.recent.append("\(call.name): \(call.result.prefix(100))")
        }
        s.recent = Array(s.recent.suffix(3))
        let shellCalls = calls.filter { $0.name == RunShellTool.toolName }
        if !shellCalls.isEmpty {
            let maxDur = shellCalls.map(\.duration).max() ?? 0
            s.shellStreak += 1
            s.lastShellSeconds = Int(maxDur.rounded())
            if maxDur >= 15 {
                s.slowShellStreak += 1
            } else {
                s.slowShellStreak = 0
            }
        } else {
            s.shellStreak = 0
            s.slowShellStreak = 0
        }
        stats[id] = s
    }

    /// The proposal beside what the run has done so far, for the task to read
    /// after each step.
    func facts(_ id: UUID) -> String {
        let s = stats[id] ?? RunStats()
        var out = " Steps so far this round: \(s.steps); failed calls: \(s.failures)."
        if !s.recent.isEmpty { out += " Latest failures: " + s.recent.joined(separator: " | ") + "." }
        guard let proposal = byThread[id], !proposal.lines.isEmpty else {
            if let q = byThread[id]?.openQuestion { out += " Waiting on the user's answer to: \(q)" }
            return out
        }
        out += " Your proposal (revision \(proposal.revision)): \(proposal.goal)."
        for line in proposal.lines {
            out += " [\(line.id) \(line.state.rawValue)] \(line.text)"
            if let note = line.note { out += " (\(note))" }
            out += "."
        }
        if !proposal.detail.isEmpty { out += " Your detail: \(proposal.detail)" }
        if let q = proposal.openQuestion { out += " Waiting on the user's answer to: \(q)" }
        return out
    }

    /// One line for the main conversation's task list.
    func summary(_ id: UUID) -> String? {
        guard let proposal = byThread[id] else { return nil }
        if proposal.lines.isEmpty {
            return proposal.openQuestion.map { "waiting for the user's answer to: \"\($0.prefix(160))\"" }
        }
        let diverged = proposal.lines.filter { $0.state == .diverged }
        let met = proposal.lines.filter { $0.state == .met }.count
        var out = "proposal r\(proposal.revision): \(met)/\(proposal.lines.count) met"
        if !diverged.isEmpty {
            out += ", diverged: " + diverged.map { "\"\($0.text.prefix(60))\"" + ($0.note.map { " — \($0.prefix(80))" } ?? "") }
                .joined(separator: "; ")
        }
        if let q = proposal.openQuestion { out += ", waiting for the user's answer to: \"\(q.prefix(160))\"" }
        return out
    }
}

/// `proposal`: a background task writes and updates its milestone proposal.
struct ProposalTool: NotchTool {
    static let toolName = "proposal"
    let name = ProposalTool.toolName
    let description = """
    Your milestone proposal for this background task. Call action=write once \
    you have inspected the files or data (within the first 1–3 steps, not \
    blindly), and again only when the plan genuinely changes: goal (one \
    sentence), topics (3 to 5 short outcome-oriented lines the user sees at \
    the top of this thread), and detail (for you only: approach, key \
    definitions/assumptions, boundaries). Call action=mark to update progress: \
    pass `updates` to mark several lines at once (e.g. finish one and activate \
    the next in a single call), or `line` + `state` for one line. Use \
    state=diverged with `note` when a key assumption or data definition \
    conflicts with expectations.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["write", "mark"]],
            "goal": ["type": "string", "description": "write: the goal in one sentence."],
            "topics": ["type": "array", "items": ["type": "string"],
                       "description": "write: 3 to 5 short outcome lines the user sees."],
            "detail": ["type": "string", "description": "write: approach, key assumptions, tools, boundaries. Not shown."],
            "line": ["type": "integer", "description": "mark (single): the topic's 1-based number."],
            "state": ["type": "string", "enum": ["pending", "active", "met", "diverged"]],
            "note": ["type": "string", "description": "mark diverged: what you found, one sentence."],
            "updates": [
                "type": "array",
                "description": "mark (batch): update multiple lines in one call.",
                "items": [
                    "type": "object",
                    "properties": [
                        "line": ["type": "integer"],
                        "state": ["type": "string", "enum": ["pending", "active", "met", "diverged"]],
                        "note": ["type": "string"],
                    ],
                    "required": ["line", "state"],
                ],
            ],
        ],
        "required": ["action"],
    ]

    let threadID: UUID

    func execute(_ input: [String: Any]) async throws -> String {
        let id = threadID
        switch input["action"] as? String {
        case "write":
            let goal = (input["goal"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let topics = ((input["topics"] as? [Any]) ?? (input["lines"] as? [Any]) ?? [])
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let detail = (input["detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !goal.isEmpty, (1...12).contains(topics.count) else {
                return "Error: write needs goal and 1 to 12 topics."
            }
            let proposal = await MainActor.run {
                TaskProposals.shared.write(id, goal: goal, topics: topics, detail: detail)
            }
            return "Proposal revision \(proposal.revision) saved; the user sees its topics under the task."
        case "mark":
            if let rawUpdates = input["updates"] as? [[String: Any]], !rawUpdates.isEmpty {
                var parsed: [(line: Int, state: TaskProposal.State, note: String?)] = []
                for item in rawUpdates {
                    guard let n = (item["line"] as? NSNumber)?.intValue,
                          let raw = item["state"] as? String,
                          let state = TaskProposal.State(rawValue: raw) else {
                        return "Error: each item in updates needs line and state."
                    }
                    let note = (item["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    parsed.append((n, state, note))
                }
                guard let result = await MainActor.run(body: {
                    TaskProposals.shared.markBatch(id, updates: parsed)
                }) else {
                    return "Error: no proposal yet. Write the proposal first."
                }
                var parts: [String] = []
                if !result.missing.isEmpty {
                    parts.append("Missing topics: \(result.missing.map(String.init).joined(separator: ", ")).")
                }
                if !result.diverged.isEmpty {
                    parts.append("Topics \(result.diverged.map(String.init).joined(separator: ", ")) marked diverged. "
                        + "Bring the conflict to the user now with tell_user awaits_reply=true (what you expected, "
                        + "what you found, options and your recommendation), or state your explicit default definition "
                        + "and finish without redoing everything.")
                } else {
                    parts.append("Updated \(parsed.count - result.missing.count) topic(s).")
                }
                return parts.joined(separator: " ")
            }
            guard let n = (input["line"] as? NSNumber)?.intValue,
                  let raw = input["state"] as? String, let state = TaskProposal.State(rawValue: raw) else {
                return "Error: mark needs updates, or line and state."
            }
            let note = (input["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard await MainActor.run(body: { TaskProposals.shared.mark(id, line: n, state: state, note: note) }) != nil else {
                return "Error: no topic \(n). Write the proposal first."
            }
            if state == .diverged {
                return "Topic \(n) marked diverged. Bring it to the user now with tell_user awaits_reply=true: "
                    + "what you expected, what you found, the options and the one you recommend — or state an "
                    + "explicit default definition and finish without redoing everything."
            }
            return "Topic \(n) marked \(state.rawValue)."
        default:
            return "Error: action must be write or mark."
        }
    }
}

/// The task's proposal at the top of its sub-thread, as a compact checklist card: one
/// short topic per line with a leading state mark. The first five show; the
/// rest open with "Show N more".
struct TaskProposalList: View {
    @ObservedObject private var store = TaskProposals.shared
    let target: UUID
    @State private var expanded = false

    private static let visible = 5

    /// The smoked glass is dark in dark mode, so the text takes the panel's ink.
    private var ink: Color { Tokens.ink }

    var body: some View {
        if let proposal = store.proposal(target), !proposal.lines.isEmpty {
            let shown = expanded ? proposal.lines : Array(proposal.lines.prefix(Self.visible))
            let hidden = proposal.lines.count - shown.count
            VStack(alignment: .leading, spacing: 5) {
                ForEach(shown) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(icon: icon(line.state))
                            .sfFont(Tokens.TypeSize.meta, weight: .regular)
                            .foregroundStyle(color(line.state))
                            .frame(width: 12)
                        Text(line.text)
                            .sfFont(Tokens.TypeSize.meta)
                            .strikethrough(line.state == .met, color: ink.opacity(0.35))
                            .foregroundStyle(ink.opacity(line.state == .met ? 0.40 : 0.74))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .transition(.opacity)
                }
                if hidden > 0 {
                    Button {
                        withAnimation(.easeOut(duration: Tokens.hoverFade)) { expanded = true }
                    } label: {
                        Text(L("task.proposal.more", hidden))
                            .sfFont(Tokens.TypeSize.meta)
                            .foregroundStyle(ink.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 19)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { Color.clear.smokedGlass(radius: 12) }
            .padding(.horizontal, 8)   // the sub-thread head's inset
            .animation(.easeOut(duration: Tokens.hoverFade), value: proposal)
        }
    }

    private func icon(_ state: TaskProposal.State) -> String {
        switch state {
        case .pending: return "circle"
        case .active: return "circle.dotted"
        case .met: return "checkmark.circle.fill"
        case .diverged: return "exclamationmark.circle.fill"
        }
    }

    private func color(_ state: TaskProposal.State) -> Color {
        switch state {
        case .pending: return ink.opacity(0.30)
        case .active: return Tokens.accent
        case .met: return ink.opacity(0.40)
        case .diverged: return Tokens.danger
        }
    }
}

// MARK: - Apps a thread has loaded

/// The connected apps each thread has loaded with `load_tools`, so a later
/// round of the same thread (a resumed task, a follow-up) starts with every
/// current tool of those apps on the wire, new ones included.
enum ThreadApps {
    private static let key = "threadLoadedApps"
    /// Marks a built-in held tool among the recorded MCP servers.
    private static let builtinMarker = "tool:"

    /// When each entry was last loaded or called, per thread.
    private static let usedKey = "threadLoadedAppsUsed"
    /// How long an app stays on the wire of a thread that keeps only recent ones.
    private static let recentWindow: TimeInterval = 6 * 3600

    /// The MCP servers this thread loaded apps from.
    static func servers(_ thread: UUID, recentOnly: Bool = false) -> Set<String> {
        entries(thread, recentOnly: recentOnly).filter { !$0.hasPrefix(builtinMarker) }
    }

    /// Servers, and built-in held tools under `builtinMarker`.
    private static func entries(_ thread: UUID, recentOnly: Bool = false) -> Set<String> {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        let loaded = Set(all[thread.uuidString] ?? [])
        guard recentOnly else { return loaded }
        let used = (UserDefaults.standard.dictionary(forKey: usedKey) as? [String: [String: Double]])?[thread.uuidString] ?? [:] // internal-state: when each app was last used
        let cutoff = Date().timeIntervalSince1970 - recentWindow
        return loaded.filter { (used[$0] ?? 0) > cutoff }
    }

    /// For one round's registry: the held tools to put on the wire at once,
    /// and the listener that records the apps the round loads.
    /// `rename` maps a merged Composio tool to its wire name
    /// (`ComposioRouter.merge`); those apps are recorded through the
    /// `ComposioRouter.appMarker` names `load_tools(app:)` reports.
    static func loadout(thread: UUID, mcpTools: [NotchTool], rename: [String: String] = [:],
                        recentOnly: Bool = false)
        -> (preload: [String], record: @Sendable ([String]) -> Void) {
        let known = entries(thread, recentOnly: recentOnly)
        var serverOf: [String: String] = [:]
        var preload: [String] = []
        for case let tool as MCPTool in mcpTools {
            let wire = rename[tool.name] ?? tool.name
            if rename[tool.name] == nil { serverOf[wire] = tool.server }
            if known.contains(tool.server), !preload.contains(wire) { preload.append(wire) }
        }
        // Built-in held tools (weather, calendar, …) this thread loaded before
        // go on the wire from the first turn too. Loading one adds it to the
        // tool list, which comes before the system prompt and the messages, so
        // every load misses the provider's prompt cache; on 2026-12-17 one
        // thread loaded weather again for each of three weather questions.
        for name in known.sorted() where name.hasPrefix(builtinMarker) {
            let tool = String(name.dropFirst(builtinMarker.count))
            if !preload.contains(tool) { preload.append(tool) }
        }
        let lookup = serverOf
        return (preload, { names in
            record(thread, servers: Set(names.compactMap { name in
                if name.hasPrefix(ComposioRouter.appMarker) {
                    return String(name.dropFirst(ComposioRouter.appMarker.count))
                }
                if ToolCatalog.deferredNames.contains(name) { return builtinMarker + name }
                return lookup[name]
            }))
        })
    }

    /// A task's thread starts with the built-in held tools (`mac_control`,
    /// `weather`, …) the thread that started it has loaded. Connector apps
    /// are not copied: they stay behind `load_tools` until the task needs one.
    static func inherit(from parent: UUID, to child: UUID) {
        record(child, servers: entries(parent).filter { $0.hasPrefix(builtinMarker) })
    }

    static func record(_ thread: UUID, servers new: Set<String>) {
        guard !new.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        let merged = Set(all[thread.uuidString] ?? []).union(new)
        all[thread.uuidString] = merged.sorted()
        UserDefaults.standard.set(all, forKey: key) // internal-state: apps each thread has loaded
        var used = UserDefaults.standard.dictionary(forKey: usedKey) as? [String: [String: Double]] ?? [:] // internal-state: when each app was last used
        let now = Date().timeIntervalSince1970
        for entry in new { used[thread.uuidString, default: [:]][entry] = now }
        UserDefaults.standard.set(used, forKey: usedKey) // internal-state: when each app was last used
    }
}
