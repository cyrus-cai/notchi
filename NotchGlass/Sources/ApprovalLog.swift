import Foundation

/// What Notchi asked the user and what the user chose: every confirmation
/// card and `ask_user` question that ended with a choice or timed out, for the
/// sidebar's Approvals tab. A question whose round was stopped is not kept.
/// Beside them, the sensitive things Notchi did without asking
/// (`SensitiveUse`): what kind, where, how often that day.
///
/// Local only, in Application Support/Notchi/approvals.json: the newest
/// `maxEntries` of each, none older than 90 days. What the user types into a
/// credential card's hidden fields is never part of the question or the
/// choice, so it is never here. Clearing history clears this too.
@MainActor
final class ApprovalLog: ObservableObject {
    static let shared = ApprovalLog()

    enum Outcome: String, Codable {
        case allowed, declined, answered, unanswered
        /// Done without a question (`Entry.kind`).
        case used
    }

    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        let at: Date
        /// The conversation or task the question came from.
        let threadID: UUID?
        /// The question's first line.
        let title: String
        /// The lines after it: the command, the settings that change.
        let detail: String?
        let outcome: Outcome
        /// The option picked on a question that is not a yes or no.
        let choice: String?
        /// On `.used`: what was done. `title` is where: the app, the site, the
        /// recipient, the command.
        var kind: SensitiveUse.Kind? = nil
        /// On `.used`: how many times that day.
        var count: Int? = nil
        /// On a background check that wrote to memory: the lines it added.
        /// `kind` is nil then, so a build from before this keeps the file.
        var memory: [MemoryLine]? = nil
    }

    /// Where a remembered line is, not what it says.
    struct MemoryLine: Codable, Equatable, Hashable {
        let file: String
        /// `WrittenDates.id` of the line.
        let line: String
    }

    /// The file. Until the uses were added it was the bare list.
    private struct Saved: Codable {
        var entries: [Entry]
        /// The uses from before they were kept here have been read in.
        var readPast: Bool
    }

    @Published private(set) var entries: [Entry] = []

    private var readPast = false
    private var readingPast = false

    private static let maxEntries = 200
    private static let maxAge: TimeInterval = 90 * 24 * 60 * 60
    private static let writes = DispatchQueue(label: "com.notchglass.approvals")
    private static let fileURL: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("approvals.json")
    }()

    private init() {
        guard let url = Self.fileURL, let data = try? Data(contentsOf: url) else { return }
        if let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            entries = Self.trimmed(saved.entries)
            readPast = saved.readPast
        } else if let old = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Self.trimmed(old)
        }
    }

    /// `result` is what the paused tool call is resumed with
    /// (`NotchModel.resolveUserQuestion`).
    func record(_ question: NotchModel.PendingUserQuestion, result: String, threadID: UUID?) {
        let lines = question.question
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let title = lines.first else { return }
        let detail = lines.dropFirst().joined(separator: "\n")
        let picked = Self.picked(in: result)
        let outcome: Outcome
        if let picked {
            if question.accessCard != nil {
                outcome = .allowed
            } else if question.inlineOptions {
                // A confirmation's options are always cancel, then the action.
                outcome = picked == question.options.last ? .allowed : .declined
            } else {
                outcome = .answered
            }
        } else {
            outcome = .unanswered
        }
        entries = Self.trimmed([Entry(
            id: question.id, at: Date(), threadID: threadID,
            title: String(title.prefix(300)),
            detail: detail.isEmpty ? nil : String(detail.prefix(1000)),
            outcome: outcome,
            choice: outcome == .answered ? picked : nil)] + entries)
        save()
    }

    /// The sensitive uses among a round's finished calls.
    func record(uses: [SensitiveUse], threadID: UUID?) {
        guard !uses.isEmpty else { return }
        entries = Self.trimmed(Self.adding(uses.map { ($0, threadID) }, to: entries))
        save()
    }

    /// What one background check added to memory.
    func record(memory lines: [MemoryLine]) {
        guard !lines.isEmpty else { return }
        entries = Self.trimmed([Entry(id: UUID(), at: Date(), threadID: nil, title: "", detail: nil,
                                      outcome: .used, choice: nil, memory: lines)] + entries)
        save()
    }

    /// Reads the uses of the last 90 days out of the task records already on
    /// this Mac, once. Only `threads`, so a deleted thread does not come back.
    func readPastUses(threads: Set<UUID>) {
        guard !readPast, !readingPast else { return }
        readingPast = true
        let since = Date().addingTimeInterval(-Self.maxAge)
        // Rounds from now on record their own.
        let until = Date()
        Task.detached(priority: .utility) {
            var found: [(SensitiveUse, UUID?)] = []
            for thread in threads {
                found += ThreadTrajectory.shared.finishedCalls(thread: thread, since: since, until: until)
                    .flatMap { SensitiveUse.of($0.call, at: $0.at) }
                    .map { ($0, thread) }
            }
            found.sort { $0.0.at < $1.0.at }
            let past = found
            await MainActor.run {
                self.readingPast = false
                // History was cleared while this read it.
                guard !self.readPast else { return }
                self.readPast = true
                self.entries = Self.trimmed(Self.adding(past, to: self.entries))
                self.save()
            }
        }
    }

    /// The same thing done again in the same thread on the same day is one
    /// entry, with its count and its latest time.
    private static func adding(_ uses: [(SensitiveUse, UUID?)], to entries: [Entry]) -> [Entry] {
        struct Key: Hashable { let kind: SensitiveUse.Kind; let target: String; let thread: UUID?; let day: Date }
        let calendar = Calendar.current
        var out = entries
        var places: [Key: Int] = [:]
        for (i, entry) in out.enumerated() {
            guard let kind = entry.kind else { continue }
            places[Key(kind: kind, target: entry.title, thread: entry.threadID,
                       day: calendar.startOfDay(for: entry.at))] = i
        }
        for (use, thread) in uses {
            let key = Key(kind: use.kind, target: use.target, thread: thread, day: calendar.startOfDay(for: use.at))
            let before = places[key].map { out[$0] }
            let entry = Entry(id: before?.id ?? UUID(), at: max(use.at, before?.at ?? use.at), threadID: thread,
                              title: use.target, detail: nil, outcome: .used, choice: nil,
                              kind: use.kind, count: (before?.count ?? 0) + 1)
            if let place = places[key] {
                out[place] = entry
            } else {
                places[key] = out.count
                out.append(entry)
            }
        }
        return out.sorted { $0.at > $1.at }
    }

    /// The uses as the Approvals tab lists them: the same thing on the same
    /// day is one row, whichever thread did it. Memory is one row per check.
    static func usesByDay(_ entries: [Entry]) -> [Entry] {
        struct Key: Hashable { let kind: SensitiveUse.Kind; let target: String; let day: Date }
        var places: [Key: Int] = [:]
        var out: [Entry] = []
        for entry in entries {
            if entry.memory != nil { out.append(entry) }
            guard let kind = entry.kind else { continue }
            let key = Key(kind: kind, target: entry.title, day: Calendar.current.startOfDay(for: entry.at))
            if let place = places[key] {
                out[place].count = (out[place].count ?? 1) + (entry.count ?? 1)
            } else {
                places[key] = out.count
                out.append(entry)
            }
        }
        return out
    }

    /// History was cleared from `cutoff` on.
    func clear(since cutoff: Date) {
        if !readPast { readPast = true; save() }
        drop { $0.at >= cutoff }
    }

    /// A thread was deleted.
    func forget(thread: UUID) { drop { $0.threadID == thread } }

    private func drop(_ gone: (Entry) -> Bool) {
        let kept = entries.filter { !gone($0) }
        guard kept.count != entries.count else { return }
        entries = kept
        save()
    }

    /// The option inside `The user chose: "…"`; nil when nobody answered.
    private static func picked(in result: String) -> String? {
        let head = "The user chose: \""
        guard result.hasPrefix(head), result.hasSuffix("\""), result.count > head.count else { return nil }
        return String(result.dropFirst(head.count).dropLast())
    }

    private static func trimmed(_ entries: [Entry]) -> [Entry] {
        let cutoff = Date().addingTimeInterval(-maxAge)
        // Capped apart, so a busy day of uses does not push the answers out.
        var asked = 0, used = 0
        return entries.filter { entry in
            guard entry.at >= cutoff else { return false }
            if entry.outcome == .used { used += 1; return used <= maxEntries }
            asked += 1
            return asked <= maxEntries
        }
    }

    private func save() {
        guard let url = Self.fileURL else { return }
        let snapshot = Saved(entries: entries, readPast: readPast)
        Self.writes.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Something Notchi did that touches the user's private data, other people or
/// the outside, and that shows no confirmation card. Read off the finished
/// tool call. It keeps where, never what: no message text, no mail, no value
/// of a login.
struct SensitiveUse: Sendable {
    enum Kind: String, Codable, Sendable {
        case readMail, readMessages, readPhotos, readClipboard, sawScreen
        case controlledApp, changedApp, shared, deleted
        case sent, published, uploaded
        case usedLogin, command
    }

    let kind: Kind
    /// The app, site, recipient or command. Empty when the kind says it all.
    let target: String
    let at: Date

    static func of(_ call: ToolInvocation, at: Date = Date()) -> [SensitiveUse] {
        let input = call.input
        func string(_ key: String) -> String {
            (input[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func use(_ kind: Kind, _ target: String = "") -> SensitiveUse {
            SensitiveUse(kind: kind, target: target, at: at)
        }
        let refused = ["The user did not", "Not run"].contains { call.result.hasPrefix($0) }
        guard !refused else { return [] }
        let action = string("action")

        // A command that ended with an error may still have acted.
        if call.capability == RunShellTool.toolName || call.capability == ScheduleActionTool.toolName {
            return ofShell(string("command")).map { use($0.kind, $0.target) }
        }
        guard !call.isError, !call.result.hasPrefix("Error") else { return [] }

        switch call.capability {
        case ReadMailTool.toolName:
            return [use(.readMail)]
        case TextAgentTool.toolName where action == "ask":
            return [use(.sent, string("agent").capitalized)]
        case TextAgentTool.toolName where action == "read" || action == "history":
            return [use(.readMessages)]
        case ReadPhotosTool.toolName:
            return [use(.readPhotos)]
        case ClipboardHistoryTool.toolName:
            return [use(.readClipboard)]
        case CurrentContextTool.toolName:
            return [use(.sawScreen)]
        case MacControlTool.toolName:
            return action == "open" || string("app").isEmpty ? [] : [use(.controlledApp, string("app"))]
        case SendMessageTool.toolName:
            return [use(.sent, string("to"))]
        case MailboxTool.toolName where action == "send":
            return [use(.sent, (input["to"] as? [String])?.joined(separator: ", ") ?? string("to"))]
        case PhoneTool.toolName where action == "send":
            return [use(.sent, string("to"))]
        case PageTool.toolName where ["create", "update", "append"].contains(action):
            return [use(.published, string("title").isEmpty ? string("page_id") : string("title"))]
        case CredentialsTool.toolName where action == "copy":
            return logins(in: string("ref")).map { use(.usedLogin, $0) }
        case ExportThreadTool.toolName:
            return [use(.uploaded)]
        case CloudMachineTool.toolName:
            switch action {
            case "upload":
                return [use(.uploaded, (string("local_path") as NSString).lastPathComponent)]
            case "publish_port":
                return [use(.published, ":\(input["port"] ?? "")")]
            default:
                return logins(in: ThreadTrajectory.arguments(input)).map { use(.usedLogin, $0) }
            }
        case ManageEventTool.toolName where action == "delete":
            return [use(.deleted, "Calendar")]
        case ManageReminderTool.toolName where action == "delete":
            return [use(.deleted, "Reminders")]
        case EditNoteTool.toolName where action == "delete":
            return [use(.deleted, "Notes")]
        case SheetsPatchTool.toolName:
            return [use(.changedApp, "Google Sheets")]
        default:
            return ofConnector(call).map { use($0.kind, $0.target) }
        }
    }

    // MARK: Connected apps

    private static func ofConnector(_ call: ToolInvocation) -> [(kind: Kind, target: String)] {
        guard call.name.hasPrefix("mcp_") else { return [] }
        if call.name.contains("COMPOSIO_") {
            guard call.name.hasSuffix("MULTI_EXECUTE_TOOL") else { return [] }
            let tools = ComposioCatalog.normalizedExecute(call.input)["tools"] as? [[String: Any]] ?? []
            return tools.compactMap { tool in
                guard let slug = tool["tool_slug"] as? String else { return nil }
                let words = slug.uppercased().split(separator: "_").map(String.init)
                guard words.count > 1, words[0] != "COMPOSIO" else { return nil }
                return connectorUse(app: words[0], words: Set(words.dropFirst()),
                                    arguments: tool["arguments"] as? [String: Any] ?? [:])
            }
        }
        let words = call.name.dropFirst("mcp_".count).uppercased().split(separator: "_").map(String.init)
        guard words.count > 1 else { return [] }
        return connectorUse(app: words[0], words: Set(words.dropFirst()), arguments: call.input).map { [$0] } ?? []
    }

    private static let reads: Set<String> = ["GET", "LIST", "FETCH", "SEARCH", "FIND", "QUERY", "READ",
                                             "DOWNLOAD", "DESCRIBE", "EXPORT"]
    private static let mailApps: Set<String> = ["GMAIL", "OUTLOOK"]

    private static func connectorUse(app: String, words: Set<String>,
                                     arguments: [String: Any]) -> (kind: Kind, target: String)? {
        let title = appTitles[app] ?? MCPConnector.find(app.lowercased())?.title ?? app.capitalized
        let mail = mailApps.contains(app)
        if !reads.isDisjoint(with: words), !words.contains("REPLACE") {
            return mail ? (.readMail, title) : nil
        }
        if !words.isDisjoint(with: ["PERMISSION", "PERMISSIONS", "SHARING", "SHARE"]) { return (.shared, title) }
        if !words.isDisjoint(with: ["SEND", "REPLY", "FORWARD"]) {
            let to = ["recipient_email", "to", "to_email"].lazy.compactMap { arguments[$0] as? String }.first
            return (.sent, to ?? title)
        }
        return (.changedApp, title)
    }

    private static let appTitles = ["GMAIL": "Gmail", "OUTLOOK": "Outlook", "GOOGLESHEETS": "Google Sheets",
                                    "GOOGLEDRIVE": "Google Drive", "GOOGLEDOCS": "Google Docs"]

    // MARK: Saved logins

    /// The sites whose saved login `text` refers to.
    private static func logins(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return Array(Set(CredentialVault.logins()
            .filter { text == $0.id || text.contains("{{cred:\($0.id).") }
            .map(\.site))).sorted()
    }

    // MARK: Shell

    /// The parts of a command that reach outside this Mac, stop or reconfigure
    /// something, remove files, or touch a credential store. A command that
    /// `ShellRisk` puts on a card is in the log as an answer already.
    ///
    /// Only the matching part is kept, never the command as written: on
    /// 2026-12-23 whole commands put API keys in the log
    /// (`KEY="vck_…" && curl …`).
    private static func ofShell(_ command: String) -> [(kind: Kind, target: String)] {
        guard !command.isEmpty else { return [] }
        switch ShellRisk.scriptAction(command) {
        case .message(let to, _): return [(.sent, to ?? "Messages")]
        case .mail: return [(.sent, "Mail")]
        default: break
        }
        guard !ShellRisk.needsConfirmation(command) else { return [] }
        let shell = ShellRisk.withoutHeredocBodies(command)
        let lowered = shell.lowercased()
        if lowered.contains("osascript"), lowered.contains("\"mail\"") { return [(.readMail, "")] }
        let ns = shell as NSString
        let range = NSRange(location: 0, length: ns.length)
        if screenCommand.firstMatch(in: shell, range: range) != nil { return [(.sawScreen, "")] }
        var parts: [String] = []
        for pattern in riskyCommands {
            for match in pattern.matches(in: shell, range: range) {
                guard let part = shown(ns.substring(with: match.range(at: 1))), !parts.contains(part) else { continue }
                parts.append(part)
            }
        }
        if parts.isEmpty, let store = ShellRisk.credentialPaths.first(where: lowered.contains) { parts = [store] }
        return parts.prefix(3).map { (.command, $0) }
    }

    /// One command as the log keeps it; nil when it is not worth a line.
    private static func shown(_ part: String) -> String? {
        let words = part.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let name = words.first else { return nil }
        if name == "curl" {
            // `-G` sends its data in a read.
            guard !words.contains(where: { $0 == "--get" || $0.range(of: "^-[a-zA-Z]*G", options: .regularExpression) != nil }),
                  let url = part.range(of: #"https?://[A-Za-z0-9.-]+"#, options: .regularExpression) else { return nil }
            let host = URL(string: String(part[url]))?.host ?? ""
            return ["localhost", "127.0.0.1", ""].contains(host) ? nil : "curl \(host)"
        }
        if name == "rm" || name == "rmdir" || name == "unlink" {
            let paths = words.dropFirst().filter { !$0.hasPrefix("-") && !$0.contains(">") }
            let scratch = ["/tmp/", "/private/tmp/", "\"/tmp/", "$TMPDIR"]
            if paths.allSatisfy({ path in scratch.contains(where: path.hasPrefix) }) { return nil }
        }
        var out = words.joined(separator: " ")
        for pattern in secrets {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                   withTemplate: "…")
        }
        return String(out.prefix(160))
    }

    /// Where a command can start: a line, after a separator, or after `sudo`.
    private static let start = #"(?:^|[;&|(\n`]|\bthen\s|\bdo\s)\s*(?:sudo\s+)?"#
    /// The rest of the same command.
    private static let rest = #"[^;|&\n]*"#
    private static let screenCommand = try! NSRegularExpression(pattern: start + #"screencapture\b"#)
    private static let riskyCommands: [NSRegularExpression] = [
        #"git\s+(?:-[cC]\s+\S+\s+)*push\b"#,
        #"gh\s+(?:issue|pr|release|repo|gist|secret|workflow|run)\s+(?:create|edit|comment|close|reopen|merge|delete|upload|review|set|run|cancel|rerun)\b"#,
        #"gh\s+api\b"# + rest + #"\s(?:-X\s*(?:POST|PUT|PATCH|DELETE)|-[fF]\s|--field|--input)"#,
        #"(?:npx\s+)?(?:vercel|cf|wrangler)\s+"# + rest + #"\b(?:deploy|prod)\b"#,
        #"(?:npm|pnpm|yarn)\s+publish\b"#,
        #"curl\b"# + rest + #"\s(?:-X\s*(?:POST|PUT|PATCH|DELETE)|--request\s+(?:POST|PUT|PATCH|DELETE)|-[dFT]\s|--data|--form|--upload-file)"#,
        #"(?:ssh|scp|sftp)\s"#,
        #"(?:kill|killall|pkill|shutdown|reboot)\s"#,
        #"launchctl\s+(?:load|unload|bootstrap|bootout|kickstart|remove|enable|disable|kill)\b"#,
        #"networksetup\s+-set"#,
        #"defaults\s+(?:write|delete)\b"#,
        #"(?:rm|rmdir|unlink)\s"#,
    ].map { (body: String) in
        try! NSRegularExpression(pattern: start + "(" + body + rest + ")", options: [.anchorsMatchLines])
    }

    /// A key or token written into a command: the known shapes, the value of
    /// something named like one, and any long run of mixed letters and digits.
    private static let secrets = TrajectoryExport.secretPatterns + [
        #"(?i)(?<=bearer\s)\S+"#,
        #"(?i)(?<=(?:token|secret|password|passwd|key)["']?[=:\s]\s?["']?)[^\s"'&]{6,}"#,
        #"(?<![A-Za-z0-9_-])(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Z])(?=[A-Za-z0-9_-]*[a-z])[A-Za-z0-9_-]{20,}"#,
    ].map { (body: String) in try! NSRegularExpression(pattern: body) }
}
