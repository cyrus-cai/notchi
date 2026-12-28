import Foundation

/// The commands `schedule_action` agreed to run later, kept on disk so an
/// update or a restart does not lose them.
///
/// An entry is marked as begun on disk before its command runs, so a crash
/// cannot run it twice. One whose time passed while Notchi was closed or the
/// Mac slept runs up to an hour late when it is on the short list of harmless
/// commands (`isHarmless`); everything else is only reported as not done.
/// Local only, in Application Support/Notchi/scheduled-actions.json, readable
/// by the user alone.
@MainActor
final class ScheduledActions {
    static let shared = ScheduledActions()

    enum State: String, Codable { case waiting, began, done, failed, missed, unknown }

    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        let thread: UUID
        let command: String
        /// What it does in a few words, for the line in the conversation.
        let title: String
        let due: Date
        var state: State = .waiting
    }

    static let latest: TimeInterval = 60 * 60
    /// How late the clock may fire while Notchi is running and still be on time.
    private static let grace: TimeInterval = 30
    /// The longest wait between two looks, so a sleep or a changed clock is
    /// noticed soon.
    private static let look: TimeInterval = 20

    private(set) var entries: [Entry] = []
    /// Writes what became of an entry into its conversation, then calls `take`.
    var deliver: ([Entry]) -> Void = { _ in }
    /// Running commands may be off in Settings by the time one is due.
    var allowed: () -> Bool = { ChatSwitch.runCommands }
    var run: (String) async -> String = { await ShellRunner.run($0, timeout: ShellRunner.defaultTimeout) }
    var now: () -> Date = { Date() }

    private var clock: Task<Void, Never>?
    private var awake: NSObjectProtocol?
    private var restored = false

    private static var file: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return dir.appendingPathComponent("Notchi/scheduled-actions.json")
    }

    // MARK: Adding and taking away

    /// Adds an action the user agreed to. False when it could not be saved:
    /// then nothing is scheduled.
    func add(thread: UUID, command: String, title: String?, due: Date) -> Bool {
        restore()
        let words = title?.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let shown = words.isEmpty ? "`\(BackgroundJobs.label(command))`" : String(words.prefix(60))
        let before = entries
        entries.append(Entry(id: UUID(), thread: thread, command: command, title: shown, due: due))
        guard save() else { entries = before; return false }
        arm()
        return true
    }

    /// Drops the conversation's waiting actions, or those whose command has
    /// `part` in it.
    func cancel(thread: UUID, part: String?) -> [Entry] {
        restore()
        let gone = entries.filter {
            $0.state == .waiting && $0.thread == thread
                && (part.map { $0.isEmpty } ?? true || $0.command.localizedCaseInsensitiveContains(part ?? ""))
        }
        guard !gone.isEmpty else { return [] }
        let ids = Set(gone.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        save()
        arm()
        return gone
    }

    /// Whether an entry's outcome is still to be told; it is taken off the
    /// list, so it is told once.
    func take(_ id: UUID) -> Bool {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return false }
        entries.remove(at: i)
        save()
        return true
    }

    /// One runs now or is due within `seconds`: an update waits.
    func isDue(within seconds: TimeInterval) -> Bool {
        entries.contains { $0.state == .began || ($0.state == .waiting && $0.due.timeIntervalSince(now()) <= seconds) }
    }

    // MARK: Launch and clock

    /// Reads the file once. `reporting` is the start of the app, with the
    /// history loaded: what is overdue is settled and told.
    func restore(reporting: Bool = false) {
        if !restored {
            restored = true
            if let file = Self.file, let data = try? Data(contentsOf: file),
               let saved = try? JSONDecoder().decode([Entry].self, from: data) {
                entries = saved
                // It began and Notchi quit before it ended.
                for i in entries.indices where entries[i].state == .began { entries[i].state = .unknown }
            }
        }
        guard reporting else { return }
        settle(grace: 0)
        let ended = entries.filter { ![.waiting, .began].contains($0.state) }
        if !ended.isEmpty { deliver(ended) }
        arm()
    }

    private func arm() {
        clock?.cancel()
        clock = nil
        let due = entries.filter { $0.state == .waiting }.map(\.due).min()
        // Without this macOS may put off the timers of an app in the background.
        if due != nil, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                          reason: "A scheduled action is waiting")
        } else if due == nil, let held = awake {
            ProcessInfo.processInfo.endActivity(held)
            awake = nil
        }
        guard let due else { return }
        let wait = min(max(due.timeIntervalSince(now()), 0), Self.look)
        clock = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.settle(grace: Self.grace)
            self.arm()
        }
    }

    /// Runs what is due, and gives up what is too late.
    private func settle(grace: TimeInterval) {
        for entry in entries where entry.state == .waiting && entry.due <= now() {
            let late = now().timeIntervalSince(entry.due)
            let may = late <= grace || (late <= Self.latest && Self.isHarmless(entry.command))
            guard may, allowed() else { finish(entry.id, .missed); continue }
            // On disk first. If that fails it is not run: a crash would run it again.
            set(entry.id, .began)
            guard save() else { finish(entry.id, .missed); continue }
            Task {
                let output = await run(entry.command)
                finish(entry.id, output.hasPrefix("exit code: 0\n") ? .done : .failed)
            }
        }
    }

    private func finish(_ id: UUID, _ state: State) {
        set(id, state)
        save()
        if let entry = entries.first(where: { $0.id == id }) { deliver([entry]) }
    }

    private func set(_ id: UUID, _ state: State) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].state = state }
    }

    @discardableResult
    private func save() -> Bool {
        guard let file = Self.file, let data = try? JSONEncoder().encode(entries) else { return false }
        return PrivateFile.write(data, to: file)
    }

    // MARK: What may run late

    /// Volume, mute, brightness, a new reminder, a notification, or opening
    /// something. The whole command has to read as one of these; anything else,
    /// and anything this cannot read, is not harmless.
    nonisolated static func isHarmless(_ command: String) -> Bool {
        guard let steps = steps(command), !steps.isEmpty else { return false }
        return steps.allSatisfy(isHarmless(words:))
    }

    nonisolated private static func isHarmless(words: [String]) -> Bool {
        guard let name = words.first.map({ ($0 as NSString).lastPathComponent }),
              words[0] == name || words[0].hasPrefix("/usr/bin/") || words[0].hasPrefix("/opt/homebrew/bin/")
                || words[0].hasPrefix("/usr/local/bin/") else { return false }
        let rest = Array(words.dropFirst())
        switch name {
        case "brightness":
            return rest.count == 1 && Double(rest[0]).map { (0...1).contains($0) } ?? false
        case "open":
            return opensOnly(rest)
        case "osascript":
            var lines: [String] = []
            var i = 0
            while i < rest.count {
                guard rest[i] == "-e", i + 1 < rest.count else { return false }
                lines += rest[i + 1].split(whereSeparator: \.isNewline).map(String.init)
                i += 2
            }
            return isHarmless(script: lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        default:
            return false
        }
    }

    /// `open` with an app, a web page or a document. Not with arguments for the
    /// app, and not a file that would run.
    nonisolated private static func opensOnly(_ words: [String]) -> Bool {
        let documents: Set = ["pdf", "txt", "md", "rtf", "png", "jpg", "jpeg", "heic", "gif", "mp3", "m4a", "wav",
                              "mp4", "mov", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx", "pages", "numbers", "key"]
        var opened = 0
        var i = 0
        while i < words.count {
            let word = words[i]
            if ["-g", "-j"].contains(word) { i += 1; continue }
            if word == "-a" {
                guard i + 1 < words.count, !words[i + 1].contains("/"), !words[i + 1].hasPrefix("-") else { return false }
                opened += 1
                i += 2
                continue
            }
            guard !word.hasPrefix("-") else { return false }
            if word.contains("://") {
                guard let url = URL(string: word), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                      url.query == nil, let host = url.host, host.contains("."),
                      host.contains(where: \.isLetter), !host.hasSuffix(".local") else { return false }
            } else {
                guard documents.contains((word as NSString).pathExtension.lowercased()) else { return false }
            }
            opened += 1
            i += 1
        }
        return opened > 0
    }

    nonisolated private static let quoted = #""[^"\\]*""#
    nonisolated private static let scriptLines: [String] = [
        #"set volume (?:output |input |alert )?(?:volume )?\d{1,3}(?:\.\d+)?(?: with(?:out)? output muted)?"#,
        #"set volume (?:with|without) output muted"#,
        #"set volume output muted (?:true|false)"#,
        "display notification \(quoted)(?: with title \(quoted))?(?: subtitle \(quoted))?(?: sound name \(quoted))?",
        "tell application \(quoted) to activate",
        "tell application \"Reminders\" to make new reminder(?: at end(?: of list \(quoted))?)? "
            + "with properties \\{(?:name|body): ?\(quoted)(?:, ?(?:name|body): ?\(quoted))?\\}",
    ]

    nonisolated private static func isHarmless(script lines: [String]) -> Bool {
        !lines.isEmpty && lines.allSatisfy { line in
            scriptLines.contains {
                line.range(of: "^(?:\($0))$", options: [.regularExpression, .caseInsensitive]) != nil
            }
        }
    }

    /// The command's steps, split at `&&` and `;`, each as its words. Nil when
    /// it holds anything the shell would expand, redirect or pipe.
    nonisolated private static func steps(_ command: String) -> [[String]]? {
        var steps: [[String]] = [], words: [String] = [], word = "", inWord = false
        var quote: Character?
        let chars = Array(command.trimmingCharacters(in: .whitespacesAndNewlines))
        func endWord() { if inWord { words.append(word) }; word = ""; inWord = false }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let open = quote {
                if c == open {
                    quote = nil
                } else if open == "\"", "$`!".contains(c) {
                    return nil
                } else if open == "\"", c == "\\" {
                    guard i + 1 < chars.count, "\"\\".contains(chars[i + 1]) else { return nil }
                    i += 1
                    word.append(chars[i])
                } else {
                    word.append(c)
                }
            } else if c == "'" || c == "\"" {
                quote = c
                inWord = true
            } else if c == " " || c == "\t" {
                endWord()
            } else if c == ";" || (c == "&" && i + 1 < chars.count && chars[i + 1] == "&") {
                if c == "&" { i += 1 }
                endWord()
                guard !words.isEmpty else { return nil }
                steps.append(words)
                words = []
            } else if "$`\\|&<>(){}[]*?#!=\n\r".contains(c) || (c == "~" && inWord) {
                return nil
            } else {
                word.append(c)
                inWord = true
            }
            i += 1
        }
        guard quote == nil else { return nil }
        endWord()
        if !words.isEmpty { steps.append(words) }
        return steps
    }

    #if DEBUG
    /// `FeatureSelfCheck`: as after a quit.
    func checkForget() {
        clock?.cancel()
        clock = nil
        entries = []
        restored = false
    }
    static var checkFile: URL? { file }
    #endif
}

/// Writes a file only the user can read, whole or not at all.
enum PrivateFile {
    static func write(_ data: Data, to file: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }
}
