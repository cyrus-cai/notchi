import Foundation

/// The record of a background task's thread, step by step: the system prompt
/// and each message the model was sent, each model call (what it wrote, the
/// tools it called, the provider's token counts) and each tool result, with
/// the time of each. Written while the harness runs, one JSON line per event,
/// in Application Support/Notchi/trajectories/<thread id>.jsonl. Local only;
/// `export_thread` is the one reader, and it sends a copy only to the cloud
/// machine.
final class ThreadTrajectory: @unchecked Sendable {
    static let shared = ThreadTrajectory()

    /// The task thread whose model calls are being made. Bound around a
    /// harness turn's request so the request's audit ticket can add its token
    /// counts to the same record (`RequestAudit.Ticket.finish`).
    @TaskLocal static var current: UUID?

    struct Call: Codable, Sendable {
        let id: String
        let name: String
        /// The arguments as JSON.
        let arguments: String
    }

    struct Result: Codable, Sendable {
        let callID: String
        let name: String
        let text: String
        let isError: Bool
    }

    struct Entry: Codable, Sendable {
        /// "session", "system", "user", "agent", "results", "usage" or "end".
        /// A "session" entry starts a new session; its text is the session id.
        /// An "end" entry closes it; its text is the answer the user got.
        var kind: String
        var at: Date
        var text: String? = nil
        var reasoning: String? = nil
        var model: String? = nil
        var calls: [Call]? = nil
        var results: [Result]? = nil
        /// A user message the harness wrote (a note after a tool round), not
        /// the question the round was asked.
        var injected: Bool? = nil
        /// A message from before this session that the session's first run
        /// was sent with (the loop's task, the previous round's answer). Its
        /// time is when this session sent it.
        var context: Bool? = nil
        /// Parts of a system prompt that are the user's own (saved memories,
        /// custom instructions), cut on export.
        var privateSpans: [String]? = nil
        var provider: String? = nil
        var inputTokens: Int? = nil
        var outputTokens: Int? = nil
        /// Input tokens the provider read from its prompt cache, when it said.
        var cachedTokens: Int? = nil
        var milliseconds: Int? = nil
        /// On a "session" entry: what the session is, e.g. one loop round
        /// ("loop <id> round 7"). A run of the same round after the app quit
        /// finds it and continues that session (`isOpenSession`).
        var key: String? = nil
    }

    private let queue = DispatchQueue(label: "com.notchglass.thread-trajectory")
    private let directory: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = dir.appendingPathComponent("Notchi/trajectories", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Records older than this are deleted at launch.
    private let maxAge: TimeInterval = 60 * 24 * 60 * 60

    private init() {
        queue.async { self.sweep() }
    }

    private func file(_ thread: UUID) -> URL? {
        directory?.appendingPathComponent("\(thread.uuidString).jsonl")
    }

    /// Every round of every thread is recorded, so the system prompt (tens of
    /// kilobytes) is written only when it changed, and a file past
    /// `rotateBytes` moves to `<id>.old.jsonl`, replacing the one before.
    private var lastSystem: [UUID: Int] = [:]
    private let rotateBytes = 48 * 1024 * 1024

    private func oldFile(_ thread: UUID) -> URL? {
        directory?.appendingPathComponent("\(thread.uuidString).old.jsonl")
    }

    func record(_ entry: Entry, thread: UUID) {
        queue.async { [weak self] in
            guard let self, let url = self.file(thread) else { return }
            if entry.kind == "session" {
                // The new session starts with its own system prompt.
                self.lastSystem[thread] = nil
                self.lastSession[thread] = (entry.key, false)
            }
            if entry.kind == "system" {
                let hash = (entry.text ?? "").hashValue ^ (entry.privateSpans ?? []).hashValue
                if self.lastSystem[thread] == hash { return }
                self.lastSystem[thread] = hash
            }
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil,
               size > self.rotateBytes, let old = self.oldFile(thread) {
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
                // The new file starts with the system prompt again.
                self.lastSystem[thread] = nil
            }
            guard var line = try? Self.encoder.encode(entry) else { return }
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }

    func entries(for thread: UUID) -> [Entry] {
        queue.sync {
            [oldFile(thread), file(thread)].compactMap { $0 }.flatMap { url -> [Entry] in
                guard let data = try? Data(contentsOf: url) else { return [] }
                return data.split(separator: 0x0A).compactMap { try? Self.decoder.decode(Entry.self, from: Data($0)) }
            }
        }
    }

    /// The tool calls of `thread` that finished in a time span, each with its
    /// result. Read line by line and off the queue: a record can be 48 MB, and
    /// a line still being written only fails to decode.
    func finishedCalls(thread: UUID, since: Date, until: Date) -> [(call: ToolInvocation, at: Date)] {
        var asked: [String: Call] = [:]
        var out: [(call: ToolInvocation, at: Date)] = []
        for url in [oldFile(thread), file(thread)].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            for line in data.split(separator: 0x0A) {
                autoreleasepool {
                    guard line.range(of: Data(#""calls":[{"#.utf8)) != nil
                            || line.range(of: Data(#""kind":"results""#.utf8)) != nil,
                          let entry = try? Self.decoder.decode(Entry.self, from: Data(line)),
                          entry.context != true else { return }
                    for call in entry.calls ?? [] { asked[call.id] = call }
                    for result in entry.results ?? [] {
                        guard let call = asked.removeValue(forKey: result.callID),
                              entry.at >= since, entry.at < until else { continue }
                        let input = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any]
                        var finished = ToolInvocation(id: call.id, name: call.name, input: input ?? [:])
                        finished.result = String(result.text.prefix(200))
                        finished.isError = result.isError
                        out.append((finished, entry.at))
                    }
                }
            }
        }
        return out
    }

    /// The current session of `thread`: the entries from its last "session"
    /// entry on, with that session's id and start. A record with no session
    /// entry is one session from its first entry.
    func currentSession(for thread: UUID) -> (id: String?, started: Date?, entries: [Entry]) {
        let all = entries(for: thread)
        guard let start = all.lastIndex(where: { $0.kind == "session" }) else {
            return (nil, all.first?.at, all)
        }
        return (all[start].text, all[start].at, Array(all[(start + 1)...]))
    }

    /// Where a keyed session stands: never started, started and not ended,
    /// or ended. A session ends only with an "end" entry, which a loop round
    /// writes once its answer is on disk (`recordEnd`). Until 2026-12-06 a
    /// session counted as finished when its last model turn called no tool.
    /// On 2026-12-05 19:09 the app quit after round 38 of the make.fun loop had
    /// answered (it submitted an entry) and before the answer reached Recent;
    /// the round ran again as a new session, did 106 more calls without the
    /// first run's steps, and reported that nothing was submitted.
    enum SessionState: Equatable { case none, open, ended }

    /// The session key of one loop round. `fire` and the round's run use the
    /// same key, so a round that ended before a restart is not run again.
    static func loopSessionKey(loopID: UUID, round: Int) -> String {
        "loop \(loopID.uuidString.lowercased()) round \(round)"
    }

    func sessionState(thread: UUID, key: String) -> SessionState {
        queue.sync {
            let last = lastSession[thread] ?? readLastSession(thread)
            lastSession[thread] = last
            guard last.key == key else { return .none }
            return last.ended ? .ended : .open
        }
    }

    /// The last session of each thread, read from its file once and then kept
    /// as entries are written. A loop asks for it twice a round on the main
    /// thread, and splitting a 33 MB record for each answer held the app for
    /// 0.3 to 0.6 s.
    private var lastSession: [UUID: (key: String?, ended: Bool)] = [:]

    private func readLastSession(_ thread: UUID) -> (key: String?, ended: Bool) {
        guard let url = file(thread),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let marker = data.range(of: Data(#""kind":"session""#.utf8), options: .backwards)
        else { return (nil, false) }
        let start = data[..<marker.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
        let end = data[marker.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
        let session = try? Self.decoder.decode(Entry.self, from: Data(data[start..<end]))
        let ended = data.range(of: Data(#""kind":"end""#.utf8), options: .backwards, in: end..<data.endIndex) != nil
        return (session?.key, ended)
    }

    /// True when the last session of `thread` has `key` and has no "end"
    /// entry: a loop round the app quit during runs again at launch with the
    /// same round number (`ChatLoopManager.persist`) and continues this
    /// session instead of starting a new one.
    func isOpenSession(thread: UUID, key: String) -> Bool {
        sessionState(thread: thread, key: key) == .open
    }

    /// Ends the current session of `thread`. Written synchronously, after the
    /// round's answer is saved, so a quit right after it cannot lose it.
    func recordEnd(thread: UUID, answer: String) {
        let entry = Entry(kind: "end", at: Date(), text: answer)
        queue.sync {
            lastSession[thread]?.ended = true
            guard let url = file(thread), var line = try? Self.encoder.encode(entry) else { return }
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }

    private func sweep() {
        guard let dir = directory,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Times keep their milliseconds: several steps can fall in one second.
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(TrajectoryExport.iso(date))
        }
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = TrajectoryExport.date(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Not an ISO 8601 date: \(text)"))
        }
        return d
    }()

    static func arguments(_ input: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

// MARK: - Export

/// Turns a thread's record into an ATIF trajectory (the Agent Trajectory
/// Interchange Format, v1.8), the format agent benchmarks and sites such as
/// make.fun read for "the session that did the work".
///
/// Nothing is rebuilt or summarised: every step comes from a recorded event.
/// Before anything leaves this Mac, code removes the user's personal details:
/// the saved memories and custom instructions in the system prompt, and the
/// user's full name wherever it appears.
enum TrajectoryExport {
    struct Files {
        let trajectory: Data
        let systemPrompt: String
        let prompt: String
        let models: [String]
        let providers: [String]
        let steps: Int
        let usageSteps: Int
    }

    static let schemaVersion = "ATIF-v1.8"

    static func build(thread: UUID, session: String? = nil, entries: [ThreadTrajectory.Entry],
                      userWords: String, version: String) -> Files? {
        guard entries.contains(where: { $0.kind == "agent" && $0.context != true }) else { return nil }
        let privateSpans = Set(entries.flatMap { $0.privateSpans ?? [] }.filter { $0.count >= 20 })
        let terms = personalTerms()
        func clean(_ text: String) -> String {
            var out = text
            for span in privateSpans.sorted(by: { $0.count > $1.count }) {
                out = out.replacingOccurrences(of: span, with: "[REDACTED: the user's saved memories and instructions]")
            }
            for term in terms {
                out = out.replacingOccurrences(of: term, with: "[REDACTED:personal]", options: .caseInsensitive)
            }
            for pattern in secretPatterns {
                out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                       withTemplate: "[REDACTED:credential]")
            }
            return out
        }

        // Each model call's token counts, matched to the agent step it produced:
        // the nearest usage record that ended within a minute of the step.
        var usage = entries.enumerated().filter { $0.element.kind == "usage" }.map { $0.element }
        func takeUsage(near at: Date) -> ThreadTrajectory.Entry? {
            let ranked = usage.enumerated()
                .map { (index: $0.offset, gap: abs($0.element.at.timeIntervalSince(at))) }
                .filter { $0.gap <= 60 }
                .min { $0.gap < $1.gap }
            guard let ranked else { return nil }
            return usage.remove(at: ranked.index)
        }

        var steps: [[String: Any]] = []
        var models: [String] = []
        var providers: [String] = []
        var promptTotal = 0, completionTotal = 0, usageSteps = 0
        var systemPrompt = ""
        for entry in entries {
            var step: [String: Any] = ["step_id": steps.count + 1, "timestamp": iso(entry.at)]
            switch entry.kind {
            case "system":
                let text = clean(entry.text ?? "")
                if systemPrompt.isEmpty { systemPrompt = text }
                step["source"] = "system"
                step["message"] = text
            case "user":
                step["source"] = "user"
                step["message"] = clean(entry.text ?? "")
                // make.fun's ATIF reader takes these from `extra` itself.
                if entry.injected == true { step["extra"] = ["injected": true] }
                if entry.context == true { step["extra"] = ["context": true] }
            case "agent" where entry.context == true:
                // An earlier answer this session was sent as context; no model
                // call of this session wrote it.
                step["source"] = "agent"
                step["message"] = clean(entry.text ?? "")
                step["llm_call_count"] = 0
                step["extra"] = ["context": true]
            case "agent":
                step["source"] = "agent"
                step["message"] = clean(entry.text ?? "")
                step["llm_call_count"] = 1
                if let model = entry.model, !model.isEmpty {
                    step["model_name"] = model
                    if !models.contains(model) { models.append(model) }
                }
                if let reasoning = entry.reasoning, !reasoning.isEmpty { step["reasoning_content"] = clean(reasoning) }
                if let calls = entry.calls, !calls.isEmpty {
                    step["tool_calls"] = calls.map { call -> [String: Any] in
                        let parsed = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any]
                        return ["tool_call_id": call.id, "function_name": call.name,
                                "arguments": cleanJSON(parsed ?? [:], clean) as? [String: Any] ?? [:]]
                    }
                }
                if let used = takeUsage(near: entry.at) {
                    let prompt = used.inputTokens ?? 0, completion = used.outputTokens ?? 0
                    step["metrics"] = ["prompt_tokens": prompt, "completion_tokens": completion]
                    promptTotal += prompt
                    completionTotal += completion
                    usageSteps += 1
                    if let provider = used.provider, !provider.isEmpty, !providers.contains(provider) {
                        providers.append(provider)
                    }
                    if step["model_name"] == nil, let model = used.model, !model.isEmpty {
                        step["model_name"] = model
                        if !models.contains(model) { models.append(model) }
                    }
                }
            case "results":
                // A tool round's results belong to the agent step that called them.
                let results = (entry.results ?? []).map { result -> [String: Any] in
                    ["source_call_id": result.callID, "content": clean(result.text),
                     "extra": ["timestamp": iso(entry.at), "is_error": result.isError,
                               "notchi": ["tool": result.name]]]
                }
                let ids = Set((entry.results ?? []).map(\.callID))
                if let index = steps.lastIndex(where: { step in
                    guard step["source"] as? String == "agent",
                          let calls = step["tool_calls"] as? [[String: Any]] else { return false }
                    return calls.contains { ids.contains($0["tool_call_id"] as? String ?? "") }
                }) {
                    var observation = (steps[index]["observation"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
                    observation += results
                    steps[index]["observation"] = ["results": observation]
                }
                continue
            default:
                continue
            }
            steps.append(step)
        }

        var agent: [String: Any] = ["name": "Notchi", "version": version]
        if let model = models.last { agent["model_name"] = model }
        if !providers.isEmpty { agent["extra"] = ["model_provider": providers.joined(separator: ",")] }
        let trajectory: [String: Any] = [
            "schema_version": schemaVersion,
            "session_id": session ?? thread.uuidString.lowercased(),
            "agent": agent,
            "steps": steps,
            "final_metrics": ["total_prompt_tokens": promptTotal,
                              "total_completion_tokens": completionTotal,
                              "total_steps": steps.count],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: trajectory,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return Files(trajectory: data, systemPrompt: systemPrompt, prompt: clean(userWords),
                     models: models, providers: providers, steps: steps.count, usageSteps: usageSteps)
    }

    /// Keys and tokens a tool result can print (a `gh auth token`, a site's API
    /// key, a private key file). Cut before the record leaves this Mac.
    static let secretPatterns: [NSRegularExpression] = [
        #"\bgh[opsur]_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bsk-[A-Za-z0-9_-]{20,}"#,
        #"\baf_[A-Za-z0-9_-]{16,}"#,
        #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bAIza[0-9A-Za-z_-]{30,}"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// The user's personal details code can know: their full name.
    static func personalTerms() -> [String] {
        let full = NSFullUserName().trimmingCharacters(in: .whitespaces)
        return full.count >= 3 && full != NSUserName() ? [full] : []
    }

    private static func cleanJSON(_ value: Any, _ clean: (String) -> String) -> Any {
        if let text = value as? String { return clean(text) }
        if let list = value as? [Any] { return list.map { cleanJSON($0, clean) } }
        if let object = value as? [String: Any] { return object.mapValues { cleanJSON($0, clean) } }
        return value
    }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func iso(_ date: Date) -> String { formatter.string(from: date) }

    static func date(_ text: String) -> Date? {
        formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

// MARK: - Tool

/// `export_thread`: write this thread's own record to the cloud machine as an
/// ATIF trajectory, with the user's words and the system prompt beside it.
/// Offered in every round, attended or not. It takes no thread
/// and no destination: it exports the thread it runs in, to a fixed folder on
/// the user's own cloud machine.
struct ExportThreadTool: NotchTool {
    static let toolName = "export_thread"
    let name = ExportThreadTool.toolName
    let description = """
    Writes this thread's own record to the cloud machine: every model call (its text, tool calls and token counts) and every tool \
    result, with the time of each, as an ATIF trajectory (trajectory.json), plus the \
    user's words that started it (prompt.txt) and the system prompt (system-prompt.txt). \
    The user's saved memories, custom instructions, full name and any keys are removed \
    first. This thread is itself an agent session recorded by its harness, Notchi: when \
    a site or program asks for the agent session that did the work (for example \
    make.fun's bundle --session), use this, not another agent's sessions, and do the \
    work yourself in this thread. It covers the current session: in a repeating loop, the current \
    round from when it started, with the loop's task and the previous round's answer as the context \
    it was sent; elsewhere, the thread's steps recorded since recording began. The result gives the \
    session's start time, the folder, the harness name and version, the model and the provider to declare. It \
    exports this thread only and writes only to the cloud machine.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "purpose": [
                "type": "string",
                "description": "Why you are exporting it and what happens to it next, in one sentence "
                    + "(for example: it goes into the make.fun submission for bounty X as the agent "
                    + "session). It is written to the send log.",
            ],
        ],
        "required": ["purpose"],
    ]

    let context: EgressContext
    /// The line the user entered for this round, when they are here. Otherwise
    /// the words stored with the thread's grant are used.
    var userWords: String? = nil
    /// How this round's prompt reached the thread.
    var origin: PromptOrigin = .typed

    /// How the prompt of the exported round reached the thread. A site that
    /// takes the session asks for it (make.fun `bundle --prompt-origin`). Until
    /// 2026-12-04 the result called every prompt a hand-off; the hourly loop
    /// rounds of 2026-12-03 declared `handed-off`, got exit 2, and found
    /// `scheduled` by trying, in round after round.
    enum PromptOrigin {
        /// The user typed it in this thread for this round.
        case typed
        /// A loop sent the user's saved words again on its schedule.
        case scheduled
        /// The main conversation started this task and passed the user's words on.
        case handedOff
        /// The app sent it without the user typing it now (a resumed round).
        case resumed

        var sentence: String {
            switch self {
            case .typed:
                return "the user typed it in this thread for this round"
            case .scheduled:
                return "scheduled: the user wrote it when starting a repeating loop, and the loop sent "
                    + "it again for this round; nobody typed it now"
            case .handedOff:
                return "handed off: the main conversation started this task and passed the user's words on"
            case .resumed:
                return "sent again by the app (a resumed round); the user did not type it now"
            }
        }
    }

    func execute(_ input: [String: Any]) async throws -> String {
        let thread = context.threadID
        let session = ThreadTrajectory.shared.currentSession(for: thread)
        let entries = session.entries
        let userWords = TaskGrantStore.shared.grant(for: thread)?.userWords ?? self.userWords ?? ""
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard let files = TrajectoryExport.build(thread: thread, session: session.id, entries: entries,
                                                 userWords: userWords, version: version) else {
            return "Nothing to export: this session has no recorded model call yet."
        }
        let short = String(thread.uuidString.lowercased().prefix(8))
        let folder = "\(CloudMachineAccount.activeHomeDirectory)/notchi-exports/\(short)"
        let machine = CloudMachineAccount.activeMachine
        try await machine.write(files.trajectory, to: folder + "/trajectory.json")
        try await machine.write(Data(files.systemPrompt.utf8), to: folder + "/system-prompt.txt")
        if !files.prompt.isEmpty {
            try await machine.write(Data(files.prompt.utf8), to: folder + "/prompt.txt")
        }
        let purpose = (input["purpose"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        EgressGate.record(.exportThread, context: context, source: L("egress.source.thread"),
                          destination: folder, bytes: files.trajectory.count,
                          sha256: EgressGate.sha256(files.trajectory),
                          what: "this thread's own record: \(files.steps) steps (every model call's text, "
                              + "tool calls and token counts, every tool result, with times), the system "
                              + "prompt, and the user's message that started the work",
                          removed: "the user's saved memories and custom instructions, their full name, "
                              + "and any keys or tokens",
                          purpose: purpose?.isEmpty == false ? purpose : nil)
        var lines = [
            "Exported to \(folder) on the cloud machine:",
            "- trajectory.json: ATIF \(TrajectoryExport.schemaVersion), \(files.steps) steps, token counts on \(files.usageSteps) model calls",
            "- system-prompt.txt: the system prompt, the user's memories and instructions removed",
        ]
        if !files.prompt.isEmpty {
            lines.append("- prompt.txt: the user's own words that started this work")
        }
        // Tools from connected apps are named mcp_<server>_<tool> (`MCPHub`).
        let mcpTools = Set(entries.flatMap { $0.calls ?? [] }.map(\.name).filter { $0.hasPrefix("mcp_") }).sorted()
        if let started = session.started {
            lines.append(session.id == nil
                ? "- The session starts at \(TrajectoryExport.iso(started)), the first recorded step of this thread."
                : "- The session is this loop round, started \(TrajectoryExport.iso(started)). Earlier "
                    + "rounds are not in it; the messages it was sent before its prompt are steps marked context.")
        }
        lines.append("Facts to declare, all of them, so nothing is guessed:")
        lines.append("- Harness: Notchi \(version).")
        lines.append("- Model: \(files.models.joined(separator: ", ")). Provider as recorded: "
            + "\(files.providers.isEmpty ? "not recorded" : files.providers.joined(separator: ", ")).")
        lines.append("- Reasoning effort: Notchi does not record one; declare the harness default.")
        lines.append("- How the prompt reached this thread: \(origin.sentence).")
        lines.append(mcpTools.isEmpty
            ? "- MCP servers: none were called in this thread; declare none."
            : "- MCP tools called in this thread: \(mcpTools.joined(separator: ", ")).")
        return lines.joined(separator: "\n")
    }
}

/// An external object a tool call wrote: a Google sheet, doc or Drive item, a
/// Notchi page, or a local file.
struct ToolResourceRef: Hashable, Sendable {
    /// "sheet", "doc", "drive", "page" or "file".
    let kind: String
    let id: String

    /// How the task list and notes name it: long ids cut to their start.
    var label: String {
        let short = id.count > 16 && kind != "file" ? String(id.prefix(8)) + "…" : id
        return "\(kind) \(short)"
    }
}

/// The external objects each background task has written, read from the tool
/// calls it made. The main conversation sees them in the task list, and
/// `start_task` refuses a second task on an object a running task writes: on
/// 2026-12-02 four tasks wrote one spreadsheet at once, used up its read quota,
/// and undid each other's links.
final class TaskResources: @unchecked Sendable {
    static let shared = TaskResources()

    private let lock = NSLock()
    private var byThread: [UUID: [ToolResourceRef]] = [:]

    /// The objects thread `id` wrote, in the order it first wrote them.
    func resources(_ id: UUID) -> [ToolResourceRef] {
        lock.lock(); defer { lock.unlock() }
        return byThread[id] ?? []
    }

    /// The calls thread `id` made that succeeded, newest last, for a round
    /// that reports the thread's work (`AgentHarness.backingCalls`).
    private var doneByThread: [UUID: [ToolInvocation]] = [:]
    private static let doneLimit = 40

    func done(_ id: UUID) -> [ToolInvocation] {
        lock.lock(); defer { lock.unlock() }
        return doneByThread[id] ?? []
    }

    /// Record the objects these calls wrote. Only calls that succeeded.
    func record(thread: UUID, calls: [ToolInvocation]) {
        let refs = calls.flatMap { Self.writes(name: $0.name, input: $0.input) }
        if !calls.isEmpty {
            lock.lock()
            doneByThread[thread] = Array(((doneByThread[thread] ?? []) + calls).suffix(Self.doneLimit))
            lock.unlock()
        }
        guard !refs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var list = byThread[thread] ?? []
        for ref in refs where !list.contains(ref) { list.append(ref) }
        byThread[thread] = list
    }

    /// Words in a tool or Composio slug name that mean the call changes the object.
    private static let writeMarkers = ["UPDATE", "WRITE", "INSERT", "APPEND", "DELETE", "FORMAT",
                                       "BATCH", "CREATE", "UPLOAD", "CLEAR", "REPLACE", "MOVE",
                                       "COPY", "SET", "ADD", "SHARE", "PERMISSION"]

    private static func isWrite(_ name: String) -> Bool {
        let upper = name.uppercased()
        if upper.contains("BATCH_GET") || upper.hasSuffix("_GET") { return false }
        return writeMarkers.contains { upper.contains($0) }
    }

    /// The objects one call writes.
    static func writes(name: String, input: [String: Any]) -> [ToolResourceRef] {
        let action = (input["action"] as? String)?.lowercased() ?? ""
        switch name {
        case "files":
            guard ["write", "edit", "append", "delete", "move"].contains(action),
                  let path = input["path"] as? String else { return [] }
            return [ToolResourceRef(kind: "file", id: (path as NSString).expandingTildeInPath)]
        case "page":
            guard ["update", "append", "write", "edit", "delete"].contains(action),
                  let id = input["page_id"] as? String else { return [] }
            return [ToolResourceRef(kind: "page", id: id)]
        case WriteFileTool.toolName:
            guard let path = input["path"] as? String else { return [] }
            return [ToolResourceRef(kind: "file", id: (path as NSString).expandingTildeInPath)]
        default:
            break
        }
        var out: [ToolResourceRef] = []
        // A Composio multi-call: each entry names its slug and carries its arguments.
        if let tools = input["tools"] as? [[String: Any]] {
            for entry in tools {
                let slug = (entry["tool_slug"] ?? entry["slug"] ?? entry["tool"]) as? String ?? ""
                guard isWrite(slug), let args = entry["arguments"] as? [String: Any] else { continue }
                out += ids(in: args)
            }
            return out
        }
        if isWrite(name) { out += ids(in: input) }
        return out
    }

    /// Google object ids in a call's arguments.
    private static func ids(in args: [String: Any]) -> [ToolResourceRef] {
        var out: [ToolResourceRef] = []
        for (key, value) in args {
            guard let id = value as? String, !id.isEmpty else { continue }
            switch key {
            case "spreadsheet_id", "spreadsheetId": out.append(.init(kind: "sheet", id: id))
            case "document_id", "documentId": out.append(.init(kind: "doc", id: id))
            case "file_id", "fileId", "folder_id", "folderId": out.append(.init(kind: "drive", id: id))
            default: break
            }
        }
        return out
    }

    /// Object ids named in free text (a task brief): Google ids, page slugs and
    /// local paths. Matched against `resources` by id, so the kind is a guess.
    static func mentioned(in text: String) -> Set<String> {
        var ids = Set<String>()
        let patterns = [#"[A-Za-z0-9_-]{25,}"#, #"[a-z0-9]+(?:-[a-z0-9]+)+-[a-z0-9]{8}"#,
                        #"(?:~|/Users)/[^\s`'"，。、）)]+"#]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range)
                ids.insert(raw.hasPrefix("~") ? (raw as NSString).expandingTildeInPath : raw)
            }
        }
        return ids
    }
}

// MARK: - Resume from the record

extension ThreadTrajectory {
    /// The prefix a resumed round's question carries.
    static let resumePrefix = "[Resumed after app restart"

    /// The user-facing part of a resumed round's question. Older builds saved
    /// the restart note (and its replay digest) inside the user's own message;
    /// strip it for display so only the question they actually asked shows.
    /// Text without the note is returned unchanged.
    static func strippingResumeNote(_ text: String) -> String {
        guard text.hasPrefix(resumePrefix) else { return text }
        guard let close = text.range(of: "]\n\n") else { return text }
        var rest = String(text[close.upperBound...])
        if rest.hasPrefix(digestHead), let end = rest.range(of: "\n\n") {
            rest = String(rest[end.upperBound...])
        }
        return rest
    }

    /// Longest tool result replayed per call; the rest is cut.
    static let replayResultLimit = 4000
    /// Most tool steps replayed in full. Older ones are listed one line per
    /// call in `resumeDigest`.
    static let replayStepLimit = 30
    /// Longest digest of the older steps; past it the oldest lines are left out.
    static let digestLimit = 40_000

    /// The first words of `resumeDigest`.
    static let digestHead = "Earlier steps of this round, one line per call"

    private typealias ResumeStep = (text: String, reasoning: String, calls: [Call], results: [String: Result])

    /// The tool steps of `thread`'s last round: from the last question that is
    /// not itself a resume, so a round resumed twice keeps the steps of both runs.
    private func resumeSteps(thread: UUID) -> [ResumeStep] {
        guard let round = lastRound(of: thread) else { return [] }
        var steps: [ResumeStep] = []
        for entry in round {
            switch entry.kind {
            case "agent":
                guard let calls = entry.calls, !calls.isEmpty else { continue }
                steps.append((entry.text ?? "", entry.reasoning ?? "", calls, [:]))
            case "results":
                guard !steps.isEmpty else { continue }
                for result in entry.results ?? [] { steps[steps.count - 1].results[result.callID] = result }
            default:
                continue
            }
        }
        return steps
    }

    /// The steps of `thread`'s round so far, for `TaskSupervisor`.
    func roundEntries(thread: UUID) -> [Entry] { lastRound(of: thread) ?? [] }

    /// The entries after that question. Read from the end of the record, so
    /// only the round itself is decoded, not every round before it.
    private func lastRound(of thread: UUID) -> [Entry]? {
        queue.sync {
            var round: [Entry] = []
            for url in [file(thread), oldFile(thread)].compactMap({ $0 }) {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
                var end = data.endIndex
                while end > data.startIndex {
                    let start = data[..<end].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
                    if start < end, let entry = try? Self.decoder.decode(Entry.self, from: Data(data[start..<end])) {
                        if entry.kind == "user", entry.injected != true, entry.context != true,
                           !(entry.text ?? "").hasPrefix(Self.resumePrefix) {
                            return round.reversed()
                        }
                        round.append(entry)
                    }
                    end = start > data.startIndex ? start - 1 : data.startIndex
                }
            }
            return nil
        }
    }

    /// Blocks the harness appends to a tool's result: the browser guide on
    /// the run's first browser call and the round facts after each round.
    static let appendedBlockHeads = ["\n\n[How to work a site", "\n\n[Harness note"]

    /// `text` up to the first block the harness appended. On 2026-12-14 a
    /// resumed NeoHeberg round listed 20 older browser calls whose line ends
    /// were all the same round note, so the end of each page result was lost.
    static func toolOwnText(_ text: String) -> String {
        let cut = appendedBlockHeads.compactMap { text.range(of: $0)?.lowerBound }.min()
        return cut.map { String(text[..<$0]) } ?? text
    }

    /// What a resumed round continues from: `resumeReplay` and `resumeDigest`,
    /// from one read of the record.
    func resume(thread: UUID) -> (replay: [AgentMessage], digest: String?) {
        let steps = resumeSteps(thread: thread)
        return (resumeReplay(steps), resumeDigest(steps))
    }

    /// The steps of the resumed round older than the ones `resumeReplay`
    /// replays, one line per call: the tool, the start of its arguments, and
    /// the start and end of its result. Nil when every step is replayed.
    /// Until 2026-12-06 those steps were left out: round 38 of the make.fun
    /// loop restarted 17 times after 199 calls, and each run saw only the
    /// last 30 and repeated the listing and kit downloads.
    private func resumeDigest(_ steps: [ResumeStep]) -> String? {
        guard steps.count > Self.replayStepLimit else { return nil }
        func flat(_ text: String) -> String {
            text.replacingOccurrences(of: "\n", with: " ⏎ ")
        }
        var lines: [String] = []
        for step in steps.dropLast(Self.replayStepLimit) {
            for call in step.calls {
                let args = flat(String(call.arguments.prefix(160)))
                var outcome = "no result recorded"
                if let result = step.results[call.id] {
                    let text = flat(Self.toolOwnText(result.text).trimmingCharacters(in: .whitespacesAndNewlines))
                    outcome = text.count > 240
                        ? String(text.prefix(120)) + " … " + String(text.suffix(120))
                        : text
                    if result.isError { outcome = "error: " + outcome }
                }
                lines.append("- \(call.name) \(args) → \(outcome)")
            }
        }
        var left = 0
        while lines.joined(separator: "\n").count > Self.digestLimit, !lines.isEmpty {
            lines.removeFirst()
            left += 1
        }
        let head = Self.digestHead + " (the last \(Self.replayStepLimit) follow in full)"
            + (left > 0 ? "; the \(left) oldest calls are left out" : "") + ":"
        return ([head] + lines).joined(separator: "\n")
    }

    /// The last `replayStepLimit` tool steps of `thread`'s last round, as the
    /// messages that follow its question, for a round resumed after the app
    /// quit: each call with its recorded result, and a call with no recorded
    /// result answered with a note that its outcome is unknown. Empty when the
    /// record has no steps.
    private func resumeReplay(_ steps: [ResumeStep]) -> [AgentMessage] {
        var out: [AgentMessage] = []
        for step in steps.suffix(Self.replayStepLimit) {
            let calls = step.calls.map { call -> ToolInvocation in
                let input = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
                return ToolInvocation(id: call.id, name: call.name, input: input)
            }
            let results = calls.map { call -> ToolInvocation in
                var done = call
                if let recorded = step.results[call.id] {
                    var text = recorded.text
                    if text.count > Self.replayResultLimit {
                        text = String(text.prefix(Self.replayResultLimit)) + "\n[cut when the round was resumed]"
                    }
                    done.result = text
                    done.isError = recorded.isError
                } else {
                    done.result = "No result recorded: the app quit while this call ran. It may or may not "
                        + "have taken effect. Check its target before running it again."
                    done.isError = true
                }
                return done
            }
            out.append(AgentMessage(kind: .assistantToolCalls(text: step.text, calls: calls),
                                    reasoning: step.reasoning))
            out.append(AgentMessage(kind: .toolResults(results)))
        }
        return out
    }
}
