import SwiftUI

// MARK: - A task's proposal
//
// Display only since 2026-12-03. Tasks no longer write or mark a proposal
// (the `proposal` tool is off the task's list); a proposal saved before then
// still shows under its task. The store keeps the question a task is waiting
// on, and its step counts from tool events, which the task reads after each
// step.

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

    @Published private(set) var byThread: [UUID: TaskProposal] = [:]
    /// Steps and failed calls per running thread, for the task's own facts.
    private var stats: [UUID: (steps: Int, failures: Int, recent: [String])] = [:]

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

    func setQuestion(_ id: UUID, _ question: String?) {
        // Tasks no longer write a proposal: a question starts an empty one,
        // so the task list still shows that the task waits on the user.
        guard var proposal = byThread[id] ?? (question == nil ? nil : TaskProposal(goal: "", lines: [])) else { return }
        proposal.openQuestion = question
        byThread[id] = proposal
        save()
    }

    /// One tool step of a running task: counts it and its failed calls.
    func recordStep(_ id: UUID, _ calls: [ToolInvocation]) {
        var s = stats[id] ?? (0, 0, [])
        s.steps += 1
        for call in calls where call.isError {
            s.failures += 1
            s.recent.append("\(call.name): \(call.result.prefix(100))")
        }
        s.recent = Array(s.recent.suffix(3))
        stats[id] = s
    }

    /// The proposal beside what the run has done so far, for the task to read
    /// after each step.
    func facts(_ id: UUID) -> String {
        let s = stats[id] ?? (0, 0, [])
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

/// `proposal`: a task writes and keeps its proposal.
struct ProposalTool: NotchTool {
    static let toolName = "proposal"
    let name = ProposalTool.toolName
    let description = """
    Your proposal for this task. action=write at the start, and again when the \
    user changes the plan: the goal; topics, 3 to 8 short lines (a few words \
    each) that the user sees under the task, each an expectation the work \
    must meet, not a to-do; and detail, for you only: the approach and tools, \
    roughly how many steps and minutes, what you will not touch. action=mark \
    sets one topic to active, met or diverged (with a note on what you found).
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["write", "mark"]],
            "goal": ["type": "string", "description": "write: the goal in one sentence."],
            "topics": ["type": "array", "items": ["type": "string"],
                       "description": "write: 3 to 8 short lines the user sees."],
            "detail": ["type": "string", "description": "write: approach, tools, cost, boundaries. Not shown."],
            "line": ["type": "integer", "description": "mark: the topic's number."],
            "state": ["type": "string", "enum": ["pending", "active", "met", "diverged"]],
            "note": ["type": "string", "description": "mark diverged: what you found, one sentence."],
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
            guard let n = (input["line"] as? NSNumber)?.intValue,
                  let raw = input["state"] as? String, let state = TaskProposal.State(rawValue: raw) else {
                return "Error: mark needs line and state."
            }
            let note = (input["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard await MainActor.run(body: { TaskProposals.shared.mark(id, line: n, state: state, note: note) }) != nil else {
                return "Error: no topic \(n). Write the proposal first."
            }
            if state == .diverged {
                return "Topic \(n) marked diverged. Bring it to the user now with tell_user awaits_reply=true: "
                    + "what you expected, what you found, the options and the one you recommend. Then go on "
                    + "only with what it does not affect, or end this round saying where you stopped."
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
    @Environment(\.chatBubbleGlass) private var onDesktop
    @Environment(\.colorScheme) private var colorScheme

    private static let visible = 5

    private var ink: Color {
        onDesktop && colorScheme == .dark ? Color(white: 0.16) : Tokens.ink
    }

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
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ink.opacity(0.05)))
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

    static func servers(_ thread: UUID) -> Set<String> {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        return Set(all[thread.uuidString] ?? [])
    }

    /// For one round's registry: the held tools to put on the wire at once,
    /// and the listener that records the apps the round loads.
    static func loadout(thread: UUID, mcpTools: [NotchTool])
        -> (preload: [String], record: @Sendable ([String]) -> Void) {
        let known = servers(thread)
        var serverOf: [String: String] = [:]
        var preload: [String] = []
        for case let tool as MCPTool in mcpTools {
            serverOf[tool.name] = tool.server
            if known.contains(tool.server) { preload.append(tool.name) }
        }
        let lookup = serverOf
        return (preload, { names in record(thread, servers: Set(names.compactMap { lookup[$0] })) })
    }

    static func record(_ thread: UUID, servers new: Set<String>) {
        guard !new.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
        let merged = Set(all[thread.uuidString] ?? []).union(new)
        all[thread.uuidString] = merged.sorted()
        UserDefaults.standard.set(all, forKey: key)
    }
}
