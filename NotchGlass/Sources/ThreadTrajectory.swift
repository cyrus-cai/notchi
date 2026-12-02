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
        /// "system", "user", "agent", "results" or "usage".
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
        /// Parts of a system prompt that are the user's own (saved memories,
        /// custom instructions), cut on export.
        var privateSpans: [String]? = nil
        var provider: String? = nil
        var inputTokens: Int? = nil
        var outputTokens: Int? = nil
        var milliseconds: Int? = nil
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

    static func build(thread: UUID, entries: [ThreadTrajectory.Entry], userWords: String,
                      version: String) -> Files? {
        guard entries.contains(where: { $0.kind == "agent" }) else { return nil }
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
            "session_id": thread.uuidString.lowercased(),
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
/// Offered in every round. A round the user is not watching runs it only when
/// its thread's grant names `export_thread` (`EgressGate`). It takes no thread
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
    work yourself in this thread. It covers steps recorded since recording began; the result gives the \
    folder, the harness name and version, the model and the provider to declare. It \
    exports this thread only and writes only to the cloud machine.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "purpose": [
                "type": "string",
                "description": "Why you are exporting it and what happens to it next, in one sentence "
                    + "(for example: it goes into the make.fun submission for bounty X as the agent "
                    + "session). The user reads this in the main conversation.",
            ],
        ],
        "required": ["purpose"],
    ]

    let context: EgressContext
    /// The line the user entered for this round, when they are here. Otherwise
    /// the words stored with the thread's grant are used.
    var userWords: String? = nil

    func execute(_ input: [String: Any]) async throws -> String {
        if let refusal = EgressGate.refusal(.exportThread, context: context) { return refusal }
        let thread = context.threadID
        let entries = ThreadTrajectory.shared.entries(for: thread)
        let userWords = TaskGrantStore.shared.grant(for: thread)?.userWords ?? self.userWords ?? ""
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard let files = TrajectoryExport.build(thread: thread, entries: entries,
                                                 userWords: userWords, version: version) else {
            return "Nothing to export: this thread has no recorded model call. Only steps run "
                + "since recording began are kept."
        }
        let short = String(thread.uuidString.lowercased().prefix(8))
        let folder = "/data/home/notchi-exports/\(short)"
        try await InstaBoxMachine.shared.write(files.trajectory, to: folder + "/trajectory.json")
        try await InstaBoxMachine.shared.write(Data(files.systemPrompt.utf8), to: folder + "/system-prompt.txt")
        if !files.prompt.isEmpty {
            try await InstaBoxMachine.shared.write(Data(files.prompt.utf8), to: folder + "/prompt.txt")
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
            lines.append("- prompt.txt: the user's own message that started this task (it reached you as a hand-off from the main conversation)")
        }
        lines.append("Harness: Notchi \(version). Model: \(files.models.joined(separator: ", ")). "
            + "Provider as recorded: \(files.providers.isEmpty ? "not recorded" : files.providers.joined(separator: ", ")). "
            + "Reasoning effort: not recorded.")
        return lines.joined(separator: "\n")
    }
}
