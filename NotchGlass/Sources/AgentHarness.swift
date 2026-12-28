import Foundation

/// Turns a streaming reasoning channel into a status line for the wait row:
/// the latest finished sentence, at most once every `interval` seconds, so the
/// row says what the model is working on instead of a fixed "Thinking…".
struct ReasoningStatusTicker {
    static let interval: TimeInterval = 5
    private var last: String? = nil
    private var lastAt = Date.distantPast

    /// The line to show now, or nil when the row should keep what it has.
    mutating func next(from reasoning: String, now: Date = Date()) -> String? {
        guard now.timeIntervalSince(lastAt) >= Self.interval,
              let line = ReasoningPreview.settledLine(from: reasoning, limit: 60),
              line != last
        else { return nil }
        last = line
        lastAt = now
        return line
    }
}

enum ReasoningPreview {
    /// Last non-empty line of a thinking block, clipped for the wait line / fold
    /// preview. Markdown wrappers are presentation noise here.
    static func line(from text: String, limit: Int = 88) -> String? {
        guard let raw = text
            .components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .last(where: { !$0.isEmpty })
        else { return nil }
        return display(raw, limit: limit)
    }

    /// Last *finished* thought — a completed line, or the last sentence that
    /// already closed. The live fold header uses this so it does not twitch on
    /// every token of the still-growing tail.
    static func settledLine(from text: String, limit: Int = 88) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .filter { !$0.isEmpty }
        let tailOpen = !(text.hasSuffix("\n") || text.hasSuffix("\r\n"))
        let finished = tailOpen ? Array(lines.dropLast()) : lines
        if let last = finished.last, let shown = display(last, limit: limit) {
            return shown
        }
        return lastCompletedSentence(in: text).flatMap { display($0, limit: limit) }
    }

    private static func display(_ raw: String, limit: Int) -> String? {
        var line = stripTrailingPunctuation(stripMarkdown(raw))
        guard !line.isEmpty else { return nil }
        if line.count > limit {
            line = stripTrailingPunctuation(String(line.prefix(limit))) + "…"
        }
        return line
    }

    private static let trailingPunctuation = CharacterSet(charactersIn: ".。．!！?？,，、;；:：…~～")

    /// Thinking status pills read as quiet labels, not punctuated prose — drop
    /// trailing sentence/clause punctuation (and whitespace beside it) while
    /// keeping closing brackets or quotes like `(Vercel)` or `「生日」`.
    static func stripTrailingPunctuation(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(trailingPunctuation)
        var s = raw
        while let last = s.unicodeScalars.last, trimSet.contains(last) {
            s.unicodeScalars.removeLast()
        }
        return s
    }

    /// Reasoning arrives as markdown — bullets, headers, `**bold**` runs. The
    /// preview is one plain line of prose, so those markers are noise: a line
    /// like `* **Benefits:**` reads `Benefits:`.
    private static func stripMarkdown(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespaces)
        // Inline emphasis and code spans. Underscores only at a word boundary,
        // so `snake_case` survives.
        line = line.replacingOccurrences(of: "\\*+", with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: "(?<![A-Za-z0-9])_+|_+(?![A-Za-z0-9])",
                                         with: "", options: .regularExpression)
        line = line.replacingOccurrences(of: "`", with: "")
        // Leading block markers: headings, quotes, list bullets, ordered items.
        while true {
            let before = line
            if line.hasPrefix("#") || line.hasPrefix(">") {
                line.removeFirst()
            } else if line.hasPrefix("- ") || line.hasPrefix("+ ") || line.hasPrefix("• ") {
                line.removeFirst()
            } else if let r = line.range(of: "^[0-9]{1,3}[.)]\\s", options: .regularExpression) {
                line.removeSubrange(r)
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if line == before { break }
        }
        return line
    }

    private static let sentenceEnd = CharacterSet(charactersIn: ".!?。．！？…")

    private static func lastCompletedSentence(in text: String) -> String? {
        var sentences: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch.unicodeScalars.allSatisfy({ sentenceEnd.contains($0) }) {
                let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { sentences.append(t) }
                current = ""
            }
        }
        return sentences.last
    }
}

// MARK: - Agent turn protocol
//
// The single-shot `AIService.stream(system:messages:)` answers a question in one
// pass: text in, text out. An *agent* turn is richer — the model may decide to
// call a tool, the harness runs it, feeds the result back, and the model
// continues, possibly for several rounds, until it has nothing left to do. That
// loop needs more than a `String` stream: it needs to see, per turn, the text the
// model wrote, any tool calls it requested, and why it stopped.
//
// `TurnEvent` is that richer stream. `AIService.streamTurn` yields these events
// for one model turn; `AgentHarness` runs the multi-turn loop on top. Every
// non-agent path (title generation, the `complete` convenience, any provider
// that can't or won't do tools) keeps using plain `stream(system:messages:)`.

/// One incremental event from a single agent turn.
enum TurnEvent: Sendable {
    /// The provider has begun a reasoning phase. This deliberately carries no
    /// raw chain-of-thought text: the UI can stop showing a silent spinner while
    /// keeping private/internal reasoning private.
    case reasoningStarted
    /// A provider-designated, user-facing reasoning summary. Unlike raw
    /// `reasoning_content` / `thinking_delta`, this is safe to surface as a short
    /// progress line while the answer is still being prepared.
    case reasoningSummary(String)
    /// A chunk of the model's thinking channel. Accumulated by the harness and
    /// shown folded in chat; never mixed into the visible answer.
    case reasoningDelta(String)
    /// A chunk of visible answer text to append (same semantics as the plain
    /// `stream`'s yielded String).
    case text(String)
    /// The concrete model the provider actually ran, echoed back in the stream's
    /// `model` field. For OpenRouter's `openrouter/free` auto-router this is the
    /// only place the real model surfaces (the request only names the router);
    /// the UI shows it under the answer. Emitted at most once per turn.
    case model(String)
    /// Citation metadata carried beside a provider's generated text (for example
    /// Perplexity's top-level `citations` / `search_results` fields). Keeping it
    /// structured lets the renderer turn `[N]` into a real link instead of
    /// showing a source-looking number with nowhere to go.
    case sources([WebSource])
    /// A tool-call block just OPENED in the stream: the model has committed to
    /// running `name`, but its arguments are still streaming in. Emitted so the
    /// UI can raise the activity line the moment the decision is visible instead
    /// of waiting the seconds it takes the arguments JSON to finish. The
    /// assembled `.toolCall` for the same call still follows.
    case toolCallStarted(name: String)
    /// The model finished a tool-call request: it wants `name(input)` run, keyed
    /// by `id` so the result can be matched back. Emitted once per tool call after
    /// its arguments have fully streamed in.
    case toolCall(id: String, name: String, input: [String: Any])
    /// The turn ended. `stopReason` is the provider's reason: `"tool_use"`/
    /// `"tool_calls"` means the model is waiting on tool results and the harness
    /// should run another turn; anything else (`"end_turn"`, `"stop"`, …) means
    /// the model is done.
    case finished(stopReason: String?)
}

/// One web result a search tool surfaced — the structured source behind a cited
/// answer, kept so the UI can show a clickable source badge under the answer. The
/// text fed back to the model is separate (and lossy); this preserves the URL +
/// metadata the model's prose would otherwise drop. `Codable` so it rides on the
/// persisted `Turn`.
struct WebSource: Codable, Equatable, Sendable, Identifiable {
    var id: String { url }
    let title: String
    let url: String
    /// The publication date as the provider reported it, if any (e.g. "2026-06-23").
    var date: String?
    /// The provider-assigned number used by the answer's inline `[N]` markers.
    /// Search-tool sources leave this nil because each separate tool round starts
    /// at 1, making a merged multi-round mapping ambiguous. Response-native
    /// citation metadata can set it unambiguously.
    var citationIndex: Int? = nil

    /// The page's host with any leading `www.` dropped — "www.tmtpost.com" →
    /// "tmtpost.com", "finance.sina.com.cn" → "finance.sina.com.cn". This is the
    /// "web address" the search activity line reads out ("Reading tmtpost.com"),
    /// deliberately the whole host (not the short `site` label) so it reads as an
    /// address. Falls back to the short `site` when the URL has no host.
    var host: String {
        guard var host = URL(string: url)?.host else { return site }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// The short site name shown on the badge — the registrable domain's main
    /// label, so "www.tmtpost.com" → "tmtpost", "finance.sina.com.cn" → "sina",
    /// "so.com" → "so". We take the second-to-last label *unless* the host ends in
    /// a country-code SLD like ".com.cn"/".co.uk" (where the real name is one
    /// further left). Falls back to the title's first token when there's no host.
    var site: String {
        guard let host = URL(string: url)?.host else {
            return title.split(separator: " ").first.map(String.init) ?? title
        }
        var labels = host.split(separator: ".").map(String.init)
        if labels.first == "www" { labels.removeFirst() }
        guard labels.count >= 2 else { return labels.first ?? host }
        // Two-part public suffixes (com.cn, co.uk, com.hk, …): the name sits one
        // label further left than the usual second-to-last.
        let twoPartSuffix: Set<String> = ["com", "co", "net", "org", "gov", "edu"]
        let secondToLast = labels[labels.count - 2]
        if labels.count >= 3, twoPartSuffix.contains(secondToLast) {
            return labels[labels.count - 3]
        }
        return secondToLast
    }
}

/// Resolves provider-authored numeric citation markers for display.
///
/// A marker becomes a link only when the response supplied its real URL.
/// Perplexity Sonar has one honest fallback: Vercel AI Gateway's OpenAI-compatible
/// endpoint can preserve Sonar's `[N]` prose while omitting all source metadata.
/// Those orphan markers are removed instead of being shown as citations the user
/// cannot inspect. Other models keep unmatched bracketed numbers because they may
/// be ordinary prose rather than citation syntax.
enum CitationMarkup {
    static func rendered(_ text: String,
                         sources: [WebSource],
                         stripUnresolved: Bool) -> String {
        var mapped: [Int: String] = [:]
        for source in sources {
            if let index = source.citationIndex, mapped[index] == nil {
                mapped[index] = source.url
            }
        }
        guard !mapped.isEmpty || stripUnresolved else { return text }

        guard let regex = try? NSRegularExpression(pattern: #"(?<!\[)\[(\d+)\](?!\()"#)
        else { return text }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: full)
        guard !matches.isEmpty else { return text }

        var out = text
        for match in matches.reversed() {
            guard let whole = Range(match.range(at: 0), in: out),
                  let digits = Range(match.range(at: 1), in: out),
                  let index = Int(out[digits])
            else { continue }
            if let url = mapped[index] {
                out.replaceSubrange(whole, with: "[[\(index)]](<\(url)>)")
            } else if stripUnresolved {
                out.removeSubrange(whole)
            }
        }
        return out
    }

    static func shouldStripUnresolved(answerModel: String?, regenModel: String?) -> Bool {
        let id = (answerModel ?? regenModel ?? "").lowercased()
        return id.contains("perplexity/") || id.hasPrefix("sonar")
    }
}

/// One tool call the model made, paired with the result the harness produced —
/// the unit a follow-up turn needs to continue the conversation.
struct ToolInvocation: Sendable {
    let id: String
    let name: String
    let input: [String: Any]
    /// The string result fed back to the model. On a tool error this carries the
    /// error text and `isError` is true (the model is told the call failed and can
    /// adapt, rather than the whole turn dying).
    var result: String = ""
    var isError: Bool = false
    /// Wall-clock duration of this tool call in seconds.
    var duration: TimeInterval = 0
    /// Structured sources a search tool surfaced this call, for the UI's source
    /// badge. Empty for non-search tools; the model never sees these (it gets
    /// `result`), they ride straight to the on-screen turn.
    var sources: [WebSource] = []
    /// Images a visual tool captured (e.g. `current_context` screen capture),
    /// sent to vision-capable models alongside `result`.
    var images: [ChatImage] = []
    /// Set when a search call failed because the search service did (bad key,
    /// quota, outage), so the harness can name the search service as the cause
    /// instead of the model.
    var searchFailure: SearchServiceError? = nil
}

/// Counts failed calls within one answer and says when a tool has failed
/// often enough to be taken away.
struct FailureCount {
    /// Times the same call may fail the same way before its tool is withdrawn.
    static let sameCallLimit = 3
    /// Failed shell commands in a row, any command, before run_shell is withdrawn.
    static let shellLimit = 8

    private var sameCall: [String: Int] = [:]
    private var shellRow = 0

    /// Counts one finished call. Returns why its tool should be withdrawn, or
    /// nil while it may still be used.
    mutating func note(_ call: ToolInvocation) -> String? {
        let key = AgentHarness.failureKey(call)
        let shell = call.capability == RunShellTool.toolName
        let declined = ToolTrail.declined(call)
        guard ToolTrail.failed(call), !(shell && ShellExit.foundNothing(call)) else {
            sameCall[key] = 0
            // A command that was refused or not answered did not run, so it
            // says nothing about whether commands work.
            if shell, ShellExit.ran(call) { shellRow = 0 }
            return nil
        }
        sameCall[key, default: 0] += 1
        if shell, !declined { shellRow += 1 }
        if sameCall[key, default: 0] >= Self.sameCallLimit {
            return declined ? "the user did not approve the same call \(Self.sameCallLimit) times"
                : "the same call failed \(Self.sameCallLimit) times"
        }
        if call.name == RunShellTool.toolName, !declined, shellRow >= Self.shellLimit {
            return "\(shellRow) commands in a row failed"
        }
        return nil
    }
}

/// What the exit code of a run_shell result means.
enum ShellExit {
    /// Commands that exit 1 when they found nothing, or found differences.
    private static let searchers: Set<String> = [
        "grep", "egrep", "fgrep", "zgrep", "bzgrep", "xzgrep", "rg", "ag", "ack", "pgrep",
        "diff", "cmp", "zdiff", "zcmp",
    ]
    private static let gitSearchers: Set<String> = ["grep", "diff"]
    /// Commands that may stand before `&&` without being what the line is for.
    private static let setup: Set<String> = ["cd", "echo", "printf", "export", "pwd", "true", "ls", "cat", "sort"]

    /// The command ran and ended by itself, or was started in the background.
    static func ran(_ call: ToolInvocation) -> Bool {
        !call.isError && (call.result.hasPrefix("exit code: ") || call.result.hasPrefix("Started in the background"))
    }

    /// Exit 1 from a line whose last command is a search without a match or a
    /// comparison that found differences.
    static func foundNothing(_ call: ToolInvocation) -> Bool {
        guard !call.isError, call.result == "exit code: 1" || call.result.hasPrefix("exit code: 1\n"),
              let command = call.input["command"] as? String else { return false }
        let segments = CloudMachineTool.splitShell(command)
        guard let last = segments.last else { return false }
        let (tool, throughXargs) = searcher(last)
        guard let tool else { return false }
        // After `&&` or under `set -e` the 1 can be an earlier command's.
        if command.contains("&&") || command.contains("set -") {
            guard segments.dropLast().allSatisfy({ setup.contains(name($0)) || searcher($0).tool != nil }) else { return false }
            if output(call).contains(where: { $0.range(of: #"^(zsh|cd|ls|cat|sort):"#, options: .regularExpression) != nil }) { return false }
        }
        // xargs turns every failure of the command it runs into 1.
        if throughXargs, output(call).contains(where: { $0.hasPrefix(tool + ":") || $0.hasPrefix("xargs:") }) { return false }
        return true
    }

    private static func output(_ call: ToolInvocation) -> [Substring] {
        call.result.split(separator: "\n").dropFirst().map { $0 }
    }

    private static func words(_ segment: String) -> [String] {
        var words = CloudMachineTool.shellWords(segment)[...]
        while let first = words.first, first == "command" || first == "env"
                || first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil {
            words = words.dropFirst()
        }
        return Array(words)
    }

    private static func name(_ segment: String) -> String {
        words(segment).first.map { ($0 as NSString).lastPathComponent } ?? "true"
    }

    private static func searcher(_ segment: String) -> (tool: String?, throughXargs: Bool) {
        let words = words(segment)
        let first = name(segment)
        if first == "xargs" {
            let inner = words.dropFirst().map { ($0 as NSString).lastPathComponent }.first(where: searchers.contains)
            return (inner, true)
        }
        if first == "git" {
            // `git -C folder diff`: the subcommand is the first word past the options.
            var rest = words.dropFirst()
            while let word = rest.first, word.hasPrefix("-") {
                rest = rest.dropFirst(word == "-C" || word == "-c" ? 2 : 1)
            }
            return (rest.first.map(gitSearchers.contains) == true ? "git" : nil, false)
        }
        return (searchers.contains(first) ? first : nil, false)
    }
}

/// What a finished tool call did, in the few forms the harness and the next
/// round's wire need: one trail line, whether it failed, and whether it changes
/// something on the Mac.
///
/// Read back from the gateway logs (2026-10): the model's later rounds saw only
/// the text of earlier answers, so it no longer knew where it had saved a
/// screenshot or a presentation, and said "Erledigt" for a delete it never ran.
enum ToolTrail {
    /// Lines kept per answer; the newest win.
    static let maxLines = 20

    /// `run_shell: rm ~/Desktop/a.png → exit 0`. Arguments and result cut to a
    /// line each; a path or a command is what the next round needs, not output.
    static func line(for call: ToolInvocation, commandLimit: Int = 300) -> String {
        let name = call.name == call.capability ? call.name
            : "\(call.name) action=\(call.input["action"] as? String ?? "")"
        let args: String
        if let command = call.input["command"] as? String {
            args = clip(command, commandLimit)
        } else {
            let parts = call.input.keys.sorted().filter { $0 != "action" }.compactMap { key -> String? in
                guard let value = call.input[key] else { return nil }
                let text = (value as? String) ?? "\(value)"
                return "\(key)=\(clip(text, 120))"
            }
            args = clip(parts.joined(separator: " "), 300)
        }
        return "\(name): \(args) → \(outcome(of: call))"
    }

    /// Appended to the line of a command that succeeded after an earlier form of
    /// the same program and subcommand failed, or that repeats such a form from
    /// the previous answer.
    static let workedMarker = " [this full form worked; earlier forms of it failed]"
    /// How much of a marked command is kept. The flags that made it work are
    /// usually at its end.
    static let workedCommandLimit = 2000

    /// The answer's trail after one tool round.
    ///
    /// Read back from 2026-12-03 (make.fun loop, 9 hourly rounds of 100–185
    /// model calls each): six rounds ran `makefun bundle`, got exit 2 for the
    /// same missing flags, and found them again. The command that worked in the
    /// round before reached them cut at 300 characters, before those flags, and
    /// only the newest 20 lines were kept, so it was often gone.
    ///
    /// So: a command that succeeds after failed calls with the same program and
    /// subcommand (`commandKey`) replaces those failed lines and is kept in full,
    /// marked. A later success with a key the previous answer marked
    /// (`priorWorked`) is marked again, so the full form passes from round to
    /// round while it is used. Trimming to `maxLines` drops unmarked lines first.
    static func merge(_ old: [String], _ calls: [ToolInvocation], priorWorked: [String] = []) -> [String] {
        let carried = Set(priorWorked.filter { $0.hasSuffix(workedMarker) }
            .compactMap { commandKey(arguments(ofLine: $0)) })
        var lines = old
        for call in calls {
            guard !failed(call), let command = call.input["command"] as? String,
                  let key = commandKey(command) else {
                lines.append(line(for: call))
                continue
            }
            let prefix = line(for: call).prefix { $0 != ":" } + ":"
            let before = lines.count
            lines.removeAll { $0.hasPrefix(prefix) && lineFailed($0) && commandKey(arguments(ofLine: $0)) == key }
            // An unmarked success with the same key is superseded by this one.
            let marked = lines.count < before || carried.contains(key)
                || lines.contains { $0.hasPrefix(prefix) && $0.hasSuffix(workedMarker)
                    && commandKey(arguments(ofLine: $0)) == key }
            if marked {
                lines.removeAll { $0.hasPrefix(prefix) && commandKey(arguments(ofLine: $0)) == key }
                lines.append(line(for: call, commandLimit: workedCommandLimit) + workedMarker)
            } else {
                lines.append(line(for: call))
            }
        }
        guard lines.count > maxLines else { return lines }
        var excess = lines.count - maxLines
        lines = lines.filter { line in
            guard excess > 0, !line.hasSuffix(workedMarker) else { return true }
            excess -= 1
            return false
        }
        return Array(lines.suffix(maxLines))
    }

    /// The arguments part of a trail line: between `name: ` and the last ` → `.
    private static func arguments(ofLine line: String) -> String {
        guard let colon = line.range(of: ": ") else { return line }
        let rest = line[colon.upperBound...]
        guard let arrow = rest.range(of: " → ", options: .backwards) else { return String(rest) }
        return String(rest[..<arrow.lowerBound])
    }

    /// The line records a call that failed (see `failed`).
    private static func lineFailed(_ line: String) -> Bool {
        guard let arrow = line.range(of: " → ", options: .backwards) else { return false }
        let outcome = line[arrow.upperBound...]
        if outcome.hasPrefix("exit ") {
            return outcome.dropFirst("exit ".count).prefix { $0.isNumber || $0 == "-" } != "0"
        }
        return outcome.hasPrefix("error") || outcome.hasPrefix("Error") || outcome.hasPrefix("Stopped after")
            || outcome.hasPrefix("Not run") || outcome.hasPrefix("not approved")
    }

    /// Commands that only move, show or filter data. They are skipped when
    /// naming what a command runs.
    private static let plumbing: Set<String> = [
        "cd", "export", "set", "source", ".", "ls", "echo", "printf", "cat", "mkdir", "rm", "cp", "mv",
        "touch", "tail", "head", "grep", "egrep", "sed", "awk", "jq", "wc", "sort", "uniq", "tee", "true",
        "false", "sleep", "test", "[", "[[", "pwd", "which", "date", "du", "df", "find", "chmod", "ln", "tr",
        "cut", "xargs", "exit", "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case",
        "esac", "md5sum", "sha256sum", "stat", "file", "realpath", "basename", "dirname", "rsync", "tar",
    ]
    /// Programs that run a script: their key needs the script or subcommand.
    private static let interpreters: Set<String> = [
        "node", "python", "python3", "bash", "sh", "zsh", "deno", "bun", "npx", "ruby", "perl", "uv",
    ]
    /// Wrappers whose own arguments come before the real program.
    private static let wrappers: Set<String> = ["timeout", "sudo", "env", "time", "nice", "nohup", "exec"]

    /// The program a shell command runs and its first one or two plain words,
    /// paths cut to their last part: `node makefun.mjs bundle` for
    /// `cd x && K=… && timeout 300 node $K/cli/makefun.mjs bundle --repo …`.
    /// Heredoc bodies, plumbing (`cd`, `ls`, `tail`, …) and variable
    /// assignments are skipped. Nil when no segment names a program, or an
    /// interpreter runs inline code only (`python3 - <<EOF`, `node -e '…'`).
    static func commandKey(_ command: String) -> String? {
        // A trail line writes newlines as ` ⏎ ` (`clip`).
        let text = command.replacingOccurrences(of: " ⏎ ", with: "\n")
        for segment in CloudMachineTool.splitShell(withoutHeredocBodies(text)) {
            var words = CloudMachineTool.shellWords(segment)
            while let first = words.first {
                if first.contains("="), !first.hasPrefix("-"), !first.hasPrefix("=") {
                    words.removeFirst()
                } else if wrappers.contains(first) {
                    words.removeFirst()
                    while let w = words.first, w.hasPrefix("-") || Double(w.trimmingCharacters(in: CharacterSet(charactersIn: "smhd"))) != nil {
                        words.removeFirst()
                    }
                } else { break }
            }
            guard let head = words.first else { continue }
            let program = (head as NSString).lastPathComponent
            if plumbing.contains(program) || head.hasPrefix("<") || head.hasPrefix(">") { continue }
            var key = [program]
            var skipNext = false
            for word in words.dropFirst() {
                if key.count == 3 { break }
                if skipNext { skipNext = false; continue }
                if ["-c", "-e", "--eval"].contains(word) { skipNext = true; continue }
                if word.hasPrefix("-") || word.hasPrefix("<") || word.hasPrefix(">") || word.contains(" ")
                    || word.contains("\n") || word.contains("=") || word.isEmpty { continue }
                key.append((word as NSString).lastPathComponent)
            }
            if interpreters.contains(program), key.count < 2 { return nil }
            return key.joined(separator: " ")
        }
        return nil
    }

    /// The command with each heredoc's body removed (the `<<TAG` line stays).
    private static func withoutHeredocBodies(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        var out: [Substring] = []
        var terminator: String? = nil
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let tag = terminator {
                if line.trimmingCharacters(in: .whitespaces) == tag { terminator = nil }
                continue
            }
            out.append(line)
            if let match = line.range(of: #"<<-?\s*['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?"#, options: .regularExpression) {
                terminator = String(line[match]).trimmingCharacters(in: CharacterSet(charactersIn: "<-'\" \t"))
            }
        }
        return out.joined(separator: "\n")
    }

    /// A line for a `cloud_machine` call that ran (one the user turned down
    /// never reached the machine).
    static func ranCloudMachine(_ line: String) -> Bool {
        line.hasPrefix(CloudMachineTool.toolName + ":")
            && !line.hasSuffix("→ not approved by the user, not run")
    }

    /// The folder a file call worked in, written with `~` (`~/Downloads`): the
    /// folder it listed, searched or grepped, or the one holding the file it
    /// wrote or edited. `nil` for any other call, and for one that failed or
    /// only read a single file.
    static func folder(of call: ToolInvocation) -> String? {
        guard !failed(call) else { return nil }
        func clean(_ raw: String) -> String {
            let full = ((raw as NSString).expandingTildeInPath as NSString).standardizingPath
            return (full as NSString).abbreviatingWithTildeInPath
        }
        func string(_ key: String) -> String? {
            guard let v = call.input[key] as? String else { return nil }
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        switch call.capability {
        case ListFilesTool.toolName:
            switch string("folder")?.lowercased() {
            case "downloads": return "~/Downloads"
            case "desktop": return "~/Desktop"
            case "documents": return "~/Documents"
            default: return nil
            }
        case FindFilesTool.toolName:
            return clean(string("folder") ?? "~")
        case GrepFilesTool.toolName:
            let path = clean(string("path") ?? "~")
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: (path as NSString).expandingTildeInPath, isDirectory: &isDir)
            return exists && !isDir.boolValue ? (path as NSString).deletingLastPathComponent : path
        case WriteFileTool.toolName, EditFileTool.toolName:
            guard let path = string("path") else { return nil }
            return (clean(path) as NSString).deletingLastPathComponent
        default:
            return nil
        }
    }

    /// Exit code, refusal or error, else the result's first line.
    static func outcome(of call: ToolInvocation) -> String {
        let lines = call.result.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let first = lines.first else { return call.isError ? "error" : "ok" }
        if first.hasPrefix("The user did not approve") { return "not approved by the user, not run" }
        if first.hasPrefix("exit code: ") {
            let code = first.dropFirst("exit code: ".count)
            if code == "0" { return "exit 0" }
            return "exit \(code)" + (lines.count > 1 ? ": " + clip(lines[1], 120) : "")
        }
        return clip(first, 120)
    }

    /// The user turned the call down.
    static func declined(_ call: ToolInvocation) -> Bool { call.result.hasPrefix("The user did not approve") }

    /// The call did not do what it was asked: an error, a non-zero exit, or a
    /// command the user turned down.
    static func failed(_ call: ToolInvocation) -> Bool {
        if call.isError { return true }
        let head = call.result.prefix(64)
        if head.hasPrefix("The user did not approve") { return true }
        if head.hasPrefix("exit code: "), !head.hasPrefix("exit code: 0\n"), head != "exit code: 0" {
            return true
        }
        return head.hasPrefix("Error") || head.hasPrefix("Stopped after")
    }

    /// Calls that change something on the Mac or send something off it.
    static func acts(_ call: ToolInvocation) -> Bool {
        switch call.capability {
        case "run_shell", "send_message", "text_agent", "write_file", "edit_file", "cloud_machine": return true
        default: return false
        }
    }

    /// A short reply that opens by saying something was done. Lexical and
    /// deliberately narrow — it decides whether the harness spends one hidden
    /// round asking the model to check, and that round can answer `keepMarker`.
    static func claimsDone(_ answer: String) -> Bool {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 600 else { return false }
        let opening = String(text.prefix(200))
        return opening.range(of: claimPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The reply the check round gives when its first reply claimed nothing.
    static let keepMarker = "[[keep]]"

    private static let claimPattern = [
        // English
        #"\b(done|deleted|removed|saved|sent|printed|created|moved|installed|renamed|turned (on|off)|enabled|disabled|all set)\b"#,
        // German
        #"(erledigt|fertig|gelöscht|gespeichert|gesendet|verschickt|geschickt|gedruckt|erstellt|verschoben|installiert|umbenannt|aktiviert|deaktiviert)"#,
        // French, Spanish
        #"(c'est fait|terminé|supprimé|enregistré|envoyé|imprimé|créé|déplacé|listo|hecho|eliminado|borrado|guardado|enviado|impreso|creado|movido)"#,
        // Chinese, Japanese
        #"(已删除|删掉了|删好了|已完成|搞定|已保存|存好了|已发送|发好了|发出去了|已打印|已创建|建好了|已移动|已开启|已关闭|削除しました|完了しました|保存しました|送信しました|作成しました)"#,
    ].joined(separator: "|")

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}

/// The conversation as the harness threads it back to the provider. Beyond the
/// plain user/assistant text turns, an agent conversation also carries
/// *assistant tool-call* turns and *tool-result* turns, which the two wire
/// formats (Anthropic vs OpenAI) encode differently. `AgentMessage` is the
/// provider-neutral shape; each client lowers it to its own JSON.
struct AgentMessage: Sendable {
    enum Kind: Sendable {
        /// Plain text turn — `role` is "user" or "assistant", `text` is the body.
        case text(role: String, text: String)
        /// An assistant turn that requested tool calls. `text` is any prose the
        /// model wrote alongside the calls (often empty); `calls` are the requests.
        case assistantToolCalls(text: String, calls: [ToolInvocation])
        /// The results of those calls, sent back as the next user turn.
        case toolResults([ToolInvocation])
    }
    let kind: Kind
    /// Images on a user `.text` turn, sent with it as the provider's image
    /// parts. Empty on every other turn.
    var images: [ChatImage] = []
    /// On an `.assistantToolCalls` turn: the reasoning the model streamed
    /// before those calls. Sent back on the later steps of the same answer, so
    /// a plan made in one step is still there when the next step runs. Only
    /// steps of the live answer carry it; history from earlier answers is
    /// plain text.
    var reasoning: String = ""
}

/// The streaming-turn capability. A provider that can drive tool calls implements
/// this in addition to the base `stream`; one that can't simply doesn't, and the
/// harness falls back to plain single-shot streaming. `tools` is the JSON-Schema
/// tool list in the provider's expected shape's *neutral* form (see `ToolSpec`).
protocol AgentCapableService: AIService {
    func streamTurn(system: String,
                    messages: [AgentMessage],
                    tools: [ToolSpec],
                    requiredTool: String?) -> AsyncThrowingStream<TurnEvent, Error>

    /// Translate a provider's wire-level tool alias into Notch's stable
    /// capability name. Most providers already use the canonical name.
    func canonicalToolName(_ name: String) -> String
}

extension AgentCapableService {
    func canonicalToolName(_ name: String) -> String { name }

    func streamTurn(system: String,
                    messages: [AgentMessage],
                    tools: [ToolSpec]) -> AsyncThrowingStream<TurnEvent, Error> {
        streamTurn(system: system, messages: messages, tools: tools, requiredTool: nil)
    }
}

/// A tool as advertised to the model: a name, a description the model reads to
/// decide when to call it, and a JSON-Schema object describing its input. Kept
/// provider-neutral; each client serializes it into Anthropic's `{name,
/// description, input_schema}` or OpenAI's `{type:"function", function:{...}}`.
struct ToolSpec: Sendable {
    let name: String
    let description: String
    /// The JSON Schema for the tool input, as a nested dictionary
    /// (`["type": "object", "properties": [...], "required": [...]]`).
    let schema: [String: Any]
}

// MARK: - Tool protocol & registry

/// A capability the agent can invoke. Implementations are pure-ish leaf actions —
/// read the clipboard, fetch the time, open a URL — that take a decoded input dict
/// and return a short string the model reads back. Kept off the main actor so
/// several can run concurrently; a tool that must touch the main actor (UI, NSApp)
/// hops there itself inside `execute`.
protocol NotchTool: Sendable {
    /// Stable identifier the model calls by. Lowercase snake_case, e.g.
    /// `read_clipboard`.
    var name: String { get }
    /// What the tool does and *when* to use it — the model relies on this to decide
    /// whether to call it, so be prescriptive about the trigger, not just the action.
    var description: String { get }
    /// JSON Schema for `execute`'s input (a `type: object`). An argument-less tool
    /// returns an empty-properties object.
    var schema: [String: Any] { get }
    /// Run the tool. `input` is the model's decoded arguments. Return a short
    /// string the model reads; throw to signal failure (the harness turns the
    /// thrown error into an `isError` tool result rather than aborting the turn).
    func execute(_ input: [String: Any]) async throws -> String
}

extension NotchTool {
    /// The advertised spec derived from the tool's own metadata, with the
    /// optional model-authored `activity` status field injected so the model
    /// can narrate in one short phrase what it is doing right now.
    var spec: ToolSpec {
        ToolSpec(name: name,
                 description: description,
                 schema: ToolActivityParam.injecting(into: schema, toolName: name))
    }
}

/// The lines that say what is running now, in the wait row and in the menu
/// bar's capsule. Each fits whole: at most 10 Chinese characters or 20 letters.
/// A line that is longer is replaced by a shorter one, never cut.
enum StatusLine {
    static let limit = 20

    /// In letters; a Chinese, Japanese or Korean character counts as two.
    static func width(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { sum, scalar in
            switch scalar.value {
            case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F,
                 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD: return sum + 2
            default: return sum + 1
            }
        }
    }

    /// The line without its trailing dots.
    static func bare(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = line.last, "….。".contains(last) { line.removeLast() }
        return line
    }

    static func fits(_ text: String) -> Bool { width(bare(text)) <= limit }

    /// Lines that name no work.
    static func isVague(_ line: String) -> Bool {
        ["agent.activity.thinking", "agent.activity.stillThinking", "agent.activity.working", "agent.thinking"]
            .contains { bare(L($0)) == bare(line) }
    }

    /// What the user asked for, when its first clause is short enough to be a
    /// line; nil otherwise.
    static func brief(_ question: String) -> String? {
        var clause = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadIns = ["麻烦", "麻煩", "请", "請", "你", "帮我", "幫我", "给我", "給我", "please ", "can you ", "could you "]
        while let leadIn = leadIns.first(where: { clause.lowercased().hasPrefix($0) }) {
            clause = String(clause.dropFirst(leadIn.count)).trimmingCharacters(in: .whitespaces)
        }
        clause = String(clause.prefix { !",，;；.。!！?？\n".contains($0) }).trimmingCharacters(in: .whitespaces)
        return width(clause) >= 4 && fits(clause) ? clause : nil
    }

    /// The line that names `subject`, or the plain one when that is too long.
    static func naming(_ key: String, _ subject: String, else plain: String) -> String {
        let line = L(key, subject)
        return fits(line) ? line : L(plain)
    }
}

/// Optional `activity` parameter injected into advertised tool schemas so the
/// model can say what a call does in a few words ("Installed CLIs",
/// "查本机装的 CLI") instead of surfacing raw commands.
/// Stripped before `tool.execute` whenever the tool itself didn't declare it,
/// so strict schemas (such as MCP servers) never reject the extra key.
enum ToolActivityParam {
    static let key = "activity"

    private static let excludedTools: Set<String> = ["ask_user", LoadToolsTool.toolName]

    static func ownsKey(in schema: [String: Any]) -> Bool {
        (schema["properties"] as? [String: Any])?[key] != nil
    }

    static func injecting(into schema: [String: Any], toolName: String) -> [String: Any] {
        guard !excludedTools.contains(toolName), !ownsKey(in: schema) else { return schema }
        var out = schema
        var props = (out["properties"] as? [String: Any]) ?? [:]
        props[key] = [
            "type": "string",
            "description": "What this call does, as a status label in the user's language. Chinese, Japanese, Korean: 5 to 8 characters, never more than 10 (\"查上海飞东京航班\", \"看帖子最新回复\"). Other languages: 2 to 3 words, never more than 20 letters (\"Flights to Tokyo\", \"Latest replies\"). Start with the verb, name the subject, and leave out \"我\", \"一下\", \"正在\", \"Let me\" and the ending punctuation. A longer label is not shown. No raw commands or paths.",
        ]
        out["properties"] = props
        // Required, so every call carries the line the wait row shows.
        var required = (out["required"] as? [String]) ?? []
        if !required.contains(key) { required.append(key) }
        out["required"] = required
        return out
    }

    static func stripping(from input: [String: Any], rawSchema: [String: Any], toolName: String) -> [String: Any] {
        guard !excludedTools.contains(toolName), !ownsKey(in: rawSchema), input[key] != nil else {
            return input
        }
        var out = input
        out.removeValue(forKey: key)
        return out
    }

    static func label(in calls: [ToolInvocation]) -> String? {
        for call in calls {
            guard !excludedTools.contains(call.name),
                  let raw = call.input[key] as? String else { continue }
            let line = raw
                .split(whereSeparator: \.isNewline)
                .first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            guard !line.isEmpty else { continue }
            let clean = StatusLine.bare(line)
            // Too long to show whole: the tool's own line stands in.
            guard !clean.isEmpty, StatusLine.fits(clean) else { continue }
            return clean
        }
        return nil
    }
}

/// A tool that, besides the string it feeds the model, surfaces structured web
/// sources for the UI's source badge. A search tool runs once and produces both:
/// the model reads `text`, the on-screen turn keeps `sources`. Tools that conform
/// are run through `runSourced` instead of `execute`, so the structured URLs
/// aren't lost to the text-only path.
protocol SourcedTool: NotchTool {
    /// Run the tool, returning the model-facing text *and* the structured sources.
    func runSourced(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource])
}

/// A tool that returns images (such as a live screen capture) alongside its
/// text result so vision-capable models can inspect them directly.
protocol VisualTool: NotchTool {
    func runVisual(_ input: [String: Any]) async throws -> (text: String, images: [ChatImage])
}

/// The set of tools available to the agent this turn. Construction decides the
/// surface: an unconfigured or restricted session can be handed an empty registry,
/// which makes `submit` fall straight back to plain streaming (no tools → no
/// agent loop).
struct ToolRegistry: Sendable {
    let tools: [NotchTool]
    /// The tools held back from the wire until `load_tools` (or a call by
    /// name) loads them. Nil when nothing is held.
    private let loadout: ToolLoadout?

    /// `deferring` names the tools to hold back (`ToolCatalog.deferred`); any
    /// of them present adds `load_tools` at the end of the list.
    /// `preload` names held tools already on the wire from the first turn: every
    /// current tool of the apps this thread loaded before. `onLoad` hears the
    /// names each later load adds.
    init(_ tools: [NotchTool], deferring: Set<String> = [], apps: [ConnectedApp] = [],
         preload: [String] = [], onLoad: (@Sendable ([String]) -> Void)? = nil) {
        let held = tools.map(\.name).filter { deferring.contains($0) }
        if held.isEmpty {
            self.tools = tools
            loadout = nil
        } else {
            let loadout = ToolLoadout(held: held)
            loadout.load(preload)
            loadout.onLoad = onLoad
            // A held tool the catalog has no line for (an MCP server's) is
            // listed by the first sentence of its own description.
            var summaries: [String: String] = [:]
            for tool in tools where deferring.contains(tool.name) {
                summaries[tool.name] = ToolCatalog.summary(of: tool.name) ?? ToolCatalog.brief(tool.description)
            }
            self.tools = tools + [LoadToolsTool(loadout: loadout, summaries: summaries, apps: apps)]
            self.loadout = loadout
        }
    }

    var isEmpty: Bool { tools.isEmpty }

    /// Built-in tools that only read.
    private static let readers: Set<String> = [
        "current_datetime", "read_page", "search_history", "calculate", "read_clipboard",
        WebSearchTool.toolName, LoadToolsTool.toolName, TelegramChannelTool.toolName,
        MemoryListTool.toolName, MemoryReadTool.toolName, ReadCalendarTool.toolName,
        ReadRemindersTool.toolName, ReadMailTool.toolName, ReadNotesTool.toolName,
        ListFilesTool.toolName, ReadFileTool.toolName, FindFilesTool.toolName, GrepFilesTool.toolName,
    ]

    /// The call changes nothing: a built-in tool that only reads, or a
    /// connector's tool its server marks read-only. Any other tool is taken to
    /// be able to act.
    func onlyReads(_ call: ToolInvocation) -> Bool {
        if Self.readers.contains(call.capability) { return true }
        return (tool(named: call.name) as? MCPTool)?.info.readOnly ?? false
    }

    /// What goes on the wire this turn: every tool not held back, in order,
    /// then the ones loaded so far, in load order. Within a run the list only
    /// grows, so each turn's prefix repeats the previous turn's.
    var specs: [ToolSpec] {
        guard let loadout else { return tools.map(\.spec) }
        let held = Set(loadout.held)
        let open = tools.filter { !held.contains($0.name) }
        let loaded = loadout.loaded.compactMap { name in tools.first { $0.name == name } }
        return (open + loaded).map(\.spec)
    }

    /// The tool names on the wire before anything is loaded, which the system
    /// prompt describes.
    var advertisedNames: Set<String> {
        let held = Set(loadout?.held ?? [])
        return Set(tools.map(\.name).filter { !held.contains($0) })
    }

    /// A tool on the registry, or a member of a group by its own name
    /// (`read_mail` inside `mail`). Refusals, prompts and memory still name
    /// members; on 2026-12-07 21:51 a refusal said "Use read_mail", the wire
    /// only had `mail`, and the reply said there was no tool to read mail.
    func tool(named name: String) -> NotchTool? {
        if let tool = tools.first(where: { $0.name == name }) { return tool }
        for case let group as GroupedTool in tools {
            if let route = group.routes.first(where: { $0.tool.name == name }) { return route.tool }
        }
        return nil
    }

    /// Run one invocation, capturing success or failure into the invocation's
    /// `result`/`isError` so the harness can thread it back regardless of outcome.
    /// An unknown tool name is itself an error result, never a crash. A
    /// `SourcedTool` also fills `sources` (for the UI badge) from the same run.
    func run(_ call: ToolInvocation) async -> ToolInvocation {
        var out = call
        guard let tool = tool(named: call.name) else {
            out.result = "Error: no tool named \(call.name)."
            out.isError = true
            return out
        }
        // A held-back tool called by name runs, and stays on the wire from
        // the next turn, so the call has a tool to match.
        if let loadout, loadout.held.contains(call.name) {
            loadout.load([call.name])
            // Each call counts as use, so an app in use stays on the wire.
            let app = (call.input["app"] as? String).map { [ComposioRouter.appMarker + $0.lowercased()] } ?? []
            loadout.onLoad?([call.name] + app)
        }
        // Arguments that did not parse as JSON reach no tool. Running the tool on
        // an empty input makes it guess what was meant.
        if let unparsed = call.input[ToolArguments.unparsedKey] as? String {
            out.result = "Error: this call's arguments were not valid JSON (\(unparsed)), so nothing ran. "
                + "Send the call again with complete JSON arguments. For a long file, write it in "
                + "smaller parts."
            out.isError = true
            return out
        }
        // The tool's run is part of the turn's processing flow, so it lands on
        // Settings → Audit's chart beside the model calls that asked for it.
        let audit = RequestAudit.shared.beginTool(call.name)
        let splitInput = LeakedParameters.split(call.input)
        let input = ToolActivityParam.stripping(from: splitInput, rawSchema: tool.schema, toolName: tool.name)
        audit.input(input)
        do {
            if let sourced = tool as? SourcedTool {
                let (text, sources) = try await sourced.runSourced(input)
                out.result = text
                out.sources = sources
            } else if let visual = tool as? VisualTool {
                let (text, images) = try await visual.runVisual(input)
                out.result = text
                out.images = images
            } else {
                out.result = try await tool.execute(input)
            }
            audit.finish(.ok)
        } catch let failure as SearchServiceError {
            out.result = failure.modelText
            out.isError = true
            out.searchFailure = failure
            audit.finish(.failed, kind: "tool")
        } catch {
            out.result = "Error: \(error.localizedDescription)"
            out.isError = true
            audit.finish(.failed, kind: "tool")
        }
        out.result = ToolOutputSpill.fit(out.result, tool: call.name)
        return out
    }
}

/// A tool result longer than `inlineLimit` goes to a file; the model gets its
/// start and end and the file's path, and reads the rest with `files`
/// action=read and `offset`. Nothing is lost to a cut in the middle.
enum ToolOutputSpill {
    static let inlineLimit = 16_000

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi/tool-output", isDirectory: true)
    }

    /// Writes `text` to a new file in `folder` and returns its path.
    static func save(_ text: String, tool: String) -> String? {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        sweep()
        let stamp = Int(Date().timeIntervalSince1970)
        let file = folder.appendingPathComponent("\(tool)-\(stamp)-\(UUID().uuidString.prefix(6)).txt")
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        return file.path
    }

    /// The file path `fit` wrote into a result, when it spilled one.
    static func savedPath(in text: String) -> String? {
        guard let range = text.range(of: #"is saved at (/\S+?\.txt)\."#, options: .regularExpression) else { return nil }
        let found = String(text[range]).dropFirst("is saved at ".count).dropLast()
        return String(found)
    }

    static func fit(_ text: String, tool: String) -> String {
        guard text.count > inlineLimit else { return text }
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        sweep()
        let stamp = Int(Date().timeIntervalSince1970)
        let file = folder.appendingPathComponent("\(tool)-\(stamp)-\(UUID().uuidString.prefix(6)).txt")
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else {
            let head = inlineLimit * 3 / 4
            return text.prefix(head) + "\n[… \(text.count - inlineLimit) characters omitted …]\n"
                + text.suffix(inlineLimit - head)
        }
        let lines = text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
        let head = 10_000, tail = 4_000
        return text.prefix(head)
            + "\n[… \(text.count - head - tail) characters omitted …]\n"
            + text.suffix(tail)
            + "\n\n[The full result, \(text.count) characters in \(lines) lines, is saved at \(file.path). "
            + "Read any part of it with files action=read path=\(file.path) offset=<line> lines=<count>.]"
    }

    /// Files older than a day are removed.
    private static func sweep() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-86_400)
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for item in items {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date < cutoff { try? fm.removeItem(at: item) }
        }
    }
}

// MARK: - The harness loop

/// The one failure the harness raises on its own behalf.
///
/// It exists so "the model returned nothing" can travel as an *error* instead of
/// as a successful empty string, which is the difference between a round the user
/// can see failed and one that quietly files itself as finished. Downstream, an
/// error reaches `NotchModel`'s catch: the row carries a real reason, the turn is
/// flagged `isError` (so the next round's wire copy never replays it as model
/// speech), the panel offers a retry, and a diagnostics breadcrumb is left behind.
enum AgentHarnessError: LocalizedError {
    /// Two turns running produced nothing visible — the second with every tool
    /// withdrawn and an explicit instruction to answer in words. There is nothing
    /// to show and nothing left to try.
    case noAnswer

    var errorDescription: String? {
        switch self {
        case .noAnswer: return L("error.noAnswer")
        }
    }
}

/// Drives the agentic loop on top of an `AgentCapableService`. Each iteration:
/// stream one turn, surfacing text as it arrives; if the model requested tools,
/// run them concurrently, append the assistant-call turn and the tool-result turn
/// to the running conversation, and loop; otherwise stop.
///
/// The harness is deliberately UI-agnostic — it reports progress through main-actor
/// callbacks (the sinks below) so `NotchModel` can drive its existing streaming `Turn` without the
/// harness knowing anything about SwiftUI. It also respects cancellation at every
/// await point (the surrounding `Task` is cancelled on supersede / panel close,
/// exactly as the plain path), and bounds itself with `maxIterations` so a model
/// that loops forever on tools can't pin the task open.
struct AgentHarness {
    let service: AgentCapableService
    let registry: ToolRegistry
    /// Marks the background shell jobs this run starts, so their end is
    /// reported to this run (`BackgroundJobs`).
    let jobOwner = UUID()
    /// Ceiling on tool-call rounds, after which a final no-tools turn is forced.
    /// None by default: a coding task can take many rounds, and a round that
    /// stopped at a cap left the work undone. The user stops a run by hand. Old
    /// results are cut down as the run goes (`pruneOldResults`), so a long run
    /// stays affordable.
    var maxIterations: Int = .max
    /// The most characters one request may have, when the service refuses more
    /// (`NoNoAccount.unbilledPromptLimit`). A tool result that would pass it is
    /// cut to fit, and once the tools no longer fit beside what was read, the
    /// next turn has no tools and answers.
    var maxRequestChars: Int? = nil
    /// Appended to the tool results one turn before the capped one, when set:
    /// the last turn that can still call a tool.
    var capWarning: String? = nil
    /// The tools the last tool turn before the cap offers, when set (and when
    /// at least one of them is registered). On 2026-12-09 10:13 a main-thread
    /// round spent that turn on one more shell command, then had to answer
    /// "下一条我会执行…" with the work one command from done, and the user had to
    /// write "那就跑啊". With only `start_task` on that turn, the model either
    /// answers from what it has or hands the rest on; it cannot start work the
    /// round has no turn left to finish.
    var lastToolTurnTools: Set<String>? = nil

    /// Every this many tool rounds, the last result carries the run's own
    /// numbers (`runFacts`): rounds, time, which tools ran and how often they
    /// failed. Facts, not a rule: the model decides whether to change course.
    /// Replaced the search-only round ceiling (2026-12-03), which took
    /// `web_search` away after eight rounds and left every other loop alone.
    var factsEvery: Int = 5

    /// Wall-clock time after which the run stops calling tools: the next turn
    /// has none and reports what is done, where it is stuck, and what the user
    /// can choose. Nil, no limit. Background tasks set it.
    var timeBudget: TimeInterval? = nil

    /// The reasoning effort each turn of this run asks for
    /// (`ReasoningEffortHint`). Nil leaves it to the model.
    var reasoningEffort: String? = nil
    /// Optional per-turn override (e.g. "medium" for planning/closing turns,
    /// "low" for routine tool execution). Falls back to `reasoningEffort`.
    var reasoningEffortForTurn: ((_ iteration: Int, _ forceNoTools: Bool) -> String?)? = nil
    /// Awaited once, before the first step shows text or runs a tool. True
    /// means another path answered the message (`MacControlTool.fastClick`)
    /// and the run ends without output.
    var firstOutputGate: (() async -> Bool)? = nil

    /// When true, the first turn of a question whose answer moves with time is
    /// issued with `web_search` required — the model cannot skip it and reply
    /// from memory. Nono's model over-applies the shared "answer stable knowledge
    /// directly" rule to prices, versions, who currently holds a role, and other
    /// facts that age; the prompt already forbids that, and this is the
    /// enforcement. Other providers keep the measured prompt-only split.
    ///
    /// Only the opening turn is forced, and only while search is still advertised.
    /// A clock-time, clipboard, settings, or capture question is left alone.
    ///
    /// Not enabled for Nono (measured 2026-09-11): with a named `tool_choice`,
    /// Darkbloom sends no byte until the whole turn is generated and the model's
    /// reasoning leaks into the tool arguments, so every forced turn outlasts its
    /// first-response timeout and comes back as a `429 … timeout waiting for first
    /// response`. On auto, the same question streamed in 1.6s and still searched.
    var forceSearchOnChangingFacts: Bool = false

    /// What nono is told this run came from (`NoNoRequestContext`). Bound
    /// around every round's request, so all the rounds of one answer carry the
    /// same turn id. No other provider sends it.
    var requestContext: NoNoRequestContext?

    /// The background task thread whose steps this run records
    /// (`ThreadTrajectory`), for `export_thread`. Nil records nothing.
    var trajectoryThread: UUID?
    /// True when this run starts a new session in the record: a loop round.
    /// `export_thread` exports the record from the last session start, so a
    /// round's export begins when the round began. The messages the run is
    /// sent before its question are recorded as context at that time.
    var trajectorySessionStart = false
    /// What the session this run starts is (`ThreadTrajectory.Entry.key`), so
    /// a run of the same loop round after a restart can continue it.
    var trajectorySessionKey: String?
    /// Set for a round asked from Telegram or Signal: the service a short
    /// first line ("好，我去查一下…") is asked from, in parallel with the
    /// round's first step. Whichever comes first, that line or the model's
    /// own first text, is the round's opening message; the other is dropped.
    /// Nil on the Mac, which shows its wait in the panel.
    var ackService: AIService?
    /// The words the user sent this round, for that first line. The last user
    /// message of the conversation is the wire text, which also carries the
    /// harness's notes (earlier unprompted messages, the screen, the task
    /// list). On 2026-12-22 12:54 the user sent only an x.com link, and the
    /// first line, asked from that wire text, said "好，我去 keenable.ai/pricing
    /// 看一下申请流程" after a note quoting a 10:52 message about Keenable.
    var ackQuestion: String?
    /// The service the end-of-answer check (`replyIntent`) is asked from: does
    /// the reply that ends the run say something was done, or say it will be
    /// done now? Nil falls back to the lexical `ToolTrail.claimsDone`.
    var checkService: AIService?
    /// What the user asked, for that check, when the wire text ends in the
    /// harness's own notes. A loop round's ends in its schedule and rules: on
    /// 2026-12-27 the check read the last 1,200 characters of that, and never
    /// the task itself.
    var checkQuestion: String?
    /// The user's own parts of `system` (saved memories, custom
    /// instructions), cut from the record when it is exported.
    var trajectoryPrivate: [String] = []

    /// Asked after each tool round with that round's finished calls. `true` ends
    /// the run there, without another model turn. The Ask round uses it to stop
    /// once a line has been filed as a note, so the notch shows the saved cue
    /// instead of waiting on a reply that only says so.
    var endsRound: (@MainActor ([ToolInvocation]) -> Bool)?

    /// Messages the user sent while this run was working. Read after each tool
    /// round; what it returns is added to the last tool result, so the model
    /// sees it in its next request. Text that arrives after the last tool round
    /// is left for the caller to answer in a follow-up round.
    var pendingInput: (@MainActor () -> [String])?

    /// Facts the model reads after each tool round, added to the last tool
    /// result: for a background task, the time, how long since it last told
    /// the user anything, and whether the user asked about it. Facts, not
    /// rules: the model decides what to do with them.
    var roundNote: (@MainActor ([ToolInvocation]) -> String?)?

    /// Calls made elsewhere that this round reports on: a main-thread round
    /// that tells the user a background task's result. The claim check reads
    /// them with this round's own calls. On 2026-12-04 16:56 a task report
    /// round said the menu rows were in, and the check, seeing no call in the
    /// round itself, spent 44 seconds re-checking the task's work.
    var backingCalls: (@MainActor () -> [ToolInvocation])?

    /// The message this run answers stopped an answer still running on the
    /// thread. The app did the stopping, so a reply that says it stopped is
    /// true without a call. On 2026-12-17 22:57 "停了。后天上海的天气还没查" was
    /// questioned as a claim with no tool, and the next reply said nothing had
    /// been running (`replyIntent`).
    var stoppedByMessage = false

    /// The run's last text is its report to someone who saw none of the work (a
    /// background task, a loop round): the line before its first tool call never
    /// stands in for it. On 2026-12-25 a sign-up task stopped at a human check,
    /// ended with an empty turn, and its report was "我先查看 Sakana Chat 的登录页".
    var mustConclude = false

    /// Set when code reads the run's last text instead of a person: what that
    /// text has to hold. The notes that close a run then ask for it, and text
    /// written next to a tool call is reported to the model as not delivered.
    /// On 2026-12-26 10:06 a proactive check that called a tool in its first,
    /// 3,353-token turn ended with no message and the note "morning brief sent";
    /// at 00:26 the next day one was told to "reply to the user" and its reply
    /// could not be read.
    var replyFormat: String?

    /// Whether work handed off earlier (a background task) is still running.
    /// A reply saying the work is under way is then true without a call.
    var hasRunningWork: (@MainActor () -> Bool)?

    /// Minimum on-screen time for the tool-activity line, so a fast tool (clipboard
    /// and time return in milliseconds) still shows a full, readable cue instead of
    /// a one-frame flicker. The tools run *during* this window — it delays only the
    /// label's clear, not the work. Sized to comfortably cover a fade-in, a beat to
    /// read it, and the fade-out.
    static let minActivityVisible: TimeInterval = 0.9

    /// Streamed visible text → append to the on-screen answer (same role as the
    /// plain `stream`'s chunks). Main-actor isolated: it drives `NotchModel`'s
    /// `@MainActor` UI state, and the harness awaits it per chunk so ordering holds.
    /// Not `@Sendable` — it's only ever called from the harness's `run`, which the
    /// caller runs on the main actor, so it can capture main-actor mutable state.
    typealias TextSink = @MainActor (String) -> Void
    /// A tool is about to run / has finished → drive a transient "🔍 searching…"
    /// activity line on the streaming turn. `nil` clears it. The `OrbState`
    /// rides alongside so the wait line's thinking orb can wear the matching
    /// reference mode (globe while searching, orbits while a tool works) —
    /// decided HERE, where the tool name is known, never re-derived from the
    /// localized label downstream. Also main-actor.
    typealias ActivitySink = @MainActor (String?, OrbState) -> Void
    /// A search round produced structured sources → attach them to the answer turn
    /// for the source badge. Called with the round's sources (accumulated across
    /// rounds is the caller's job). Main-actor.
    typealias SourcesSink = @MainActor ([WebSource]) -> Void
    /// The concrete model the provider ran → stamp it on the answer turn so the
    /// footer can show which model produced this reply (esp. for the
    /// `openrouter/free` auto-router). Fires once, on the first turn that reports
    /// a model. Main-actor.
    typealias ModelSink = @MainActor (String) -> Void
    /// Growing thinking-channel text for the chat fold. Called with the
    /// accumulated string so far, not a delta.
    typealias ReasoningSink = @MainActor (String) -> Void
    /// Pages the answer hands over that opened: the ones the model wrote on a
    /// line of their own, and a search's Wikipedia article added for a reply
    /// that wrote none. Called once, as the reply ends and before that article's
    /// line is appended, so the answer can trust them as cards
    /// (`Turn.sharedLinks`). Main-actor.
    typealias LinksSink = @MainActor ([URL]) -> Void
    /// A tool round finished → its calls, results included, in request order.
    /// The caller keeps `ToolTrail` lines of them on the answer turn.
    typealias ToolsSink = @MainActor ([ToolInvocation]) -> Void
    /// Take back the last `n` characters already passed to `onText`: the
    /// reply the claim check replaced (`unbackedClaimNote`).
    typealias RetractSink = @MainActor (Int) -> Void
    /// The one sentence the model wrote before its first tool call, saying what
    /// it is about to do ("好，我去查一下 voco 明洞的价格。"). It stays in the
    /// answer instead of being taken back, and the caller sends it to the user
    /// at once, before the work. Passed exactly as it went to `onText`.
    typealias LeadSink = @MainActor (String) -> Void
    /// Longest opening sentence kept as a lead. Longer pre-tool text is a plan
    /// or a draft, not an acknowledgement, and is taken back as before.
    static let maxLeadLength = 120
    /// How many turns one run sends again after the connection dropped partway
    /// through them. Each waits for the network as `StreamRetry` does.
    static let midTurnDropRetries = 2

    /// Run the loop to completion. `onText` receives answer chunks; `onActivity`
    /// receives tool-progress labels; `onSources` receives any web sources a search
    /// round surfaced. Returns when the model stops asking for tools (or the
    /// iteration cap forces a close). Throws on a real stream error or
    /// cancellation, exactly like the plain path, so the caller's existing
    /// catch/persist logic applies unchanged.
    ///
    /// `@MainActor` so UI sinks fire synchronously in order; the consuming side of
    /// `streamTurn` (whose producer stays on a detached `URLSession` task) is driven
    /// from the main actor, like the plain single-shot stream loop.
    @MainActor
    func run(system: String,
             messages: [AgentMessage],
             onText rawOnText: @escaping TextSink,
             onActivity: @escaping ActivitySink,
             onSources: @escaping SourcesSink,
             onModel: ModelSink? = nil,
             onReasoning: ReasoningSink? = nil,
             onLinks: LinksSink? = nil,
             onTools: ToolsSink? = nil,
             onRetract: RetractSink? = nil,
             onLead: LeadSink? = nil) async throws {
        BackgroundJobs.shared.runBegan(jobOwner)
        do {
            try await runSteps(system: system, messages: messages, onText: rawOnText, onActivity: onActivity,
                               onSources: onSources, onModel: onModel, onReasoning: onReasoning, onLinks: onLinks,
                               onTools: onTools, onRetract: onRetract, onLead: onLead)
            BackgroundJobs.shared.runEnded(jobOwner, finished: !Task.isCancelled)
        } catch {
            BackgroundJobs.shared.runEnded(jobOwner, finished: false)
            throw error
        }
    }

    @MainActor
    private func runSteps(system: String,
             messages: [AgentMessage],
             onText rawOnText: @escaping TextSink,
             onActivity: @escaping ActivitySink,
             onSources: @escaping SourcesSink,
             onModel: ModelSink? = nil,
             onReasoning: ReasoningSink? = nil,
             onLinks: LinksSink? = nil,
             onTools: ToolsSink? = nil,
             onRetract: RetractSink? = nil,
             onLead: LeadSink? = nil) async throws {
        var convo = messages
        var outputGate = firstOutputGate
        // Set once the first tool turn's opening sentence was kept as the lead.
        var leadKept = false
        // The lead on the user's screen that the model has not yet been told
        // about. On 2026-12-14 a reply wrote "知道了，我记一下你无 eSIM" before
        // memory_write and "记下了，以后不推 eSIM 这类" after it; both showed.
        var leadUntold: String?
        // The channel first line (`ackService`), raced against the model's
        // own first text.
        let ack = AckSlot()
        let onText: TextSink = { chunk in
            if !chunk.isEmpty { ack.spoke = true }
            rawOnText(chunk)
        }
        var ackTask: Task<Void, Never>?
        if let ackService, let onLead, let question = ackQuestion ?? Self.lastUserText(convo), !question.isEmpty {
            ackTask = Task { @MainActor in
                guard let line = await Self.quickAck(service: ackService, question: question),
                      !ack.spoke, !Task.isCancelled else { return }
                ack.used = true
                ack.line = line
                onLead(line)
            }
        }
        defer { ackTask?.cancel() }
        var iteration = 0
        // The record of a task's steps (`ThreadTrajectory`): the system prompt
        // and question now, then each turn's output, each tool round's results
        // and each note the harness adds.
        var recordedCount = convo.count
        var recordedReasoning = 0
        if let thread = trajectoryThread {
            if trajectorySessionStart {
                ThreadTrajectory.shared.record(.init(kind: "session", at: Date(),
                                                     text: UUID().uuidString.lowercased(),
                                                     key: trajectorySessionKey), thread: thread)
            }
            ThreadTrajectory.shared.record(.init(kind: "system", at: Date(), text: system,
                                                 privateSpans: trajectoryPrivate), thread: thread)
            if trajectorySessionStart {
                for message in convo.dropLast() {
                    guard case .text(let role, let text) = message.kind else { continue }
                    ThreadTrajectory.shared.record(.init(kind: role == "user" ? "user" : "agent", at: Date(),
                                                         text: text, context: true), thread: thread)
                }
            }
            if let last = convo.last, case .text(let role, let text) = last.kind, role == "user" {
                ThreadTrajectory.shared.record(.init(kind: "user", at: Date(), text: text), thread: thread)
            }
        }
        // True once the model has run at least one tool round. It changes what the
        // *gap* should say: before any tool the wait is plain "thinking" (the load
        // view's dots); after a tool round, the gap is the model reading what it
        // just fetched, so we keep a "composing" cue on screen instead of dropping
        // back to generic dots. It also tells a
        // second-or-later tool round to say "refining" rather than "searching".
        var didTool = false
        // The concrete model is reported to `onModel` at most once across the whole
        // answer (a multi-turn tool answer keeps the model of its first turn).
        var reportedModel = false
        // How many *search* rounds have completed: a round that ends empty after
        // searches that found nothing says so instead of failing.
        var searchRounds = 0
        // Each tool round's calls (name, failed), and when the run began, for
        // `runFacts` and `timeBudget`.
        var stepLog: [[(String, Bool)]] = []
        let runStarted = Date()
        // A search/read tool just handed back structured sources and the UI is
        // walking their count/hosts. Raw reasoning often starts immediately on
        // the following model turn; keep that weaker signal from replacing the
        // more informative, source-backed read cue before it can be seen.
        var preserveFetchCue = false
        // Keeps the last tool status visible across the thinking gap between
        // consecutive tool rounds so the activity row never bounces out and
        // back in; cleared once visible answer text starts or the run ends.
        var holdingToolActivity = false
        // Whether the "this turn produced no answer" recovery has already been
        // spent. It is allowed exactly once per run: a second silent turn means the
        // model isn't going to speak, and looping on it would only trade a blank
        // answer for a hang. See the empty-close guard below.
        var emptyCloseRetried = false
        // Turns sent again after the connection dropped partway through them
        // (`midTurnDropRetries`).
        var midTurnDrops = 0
        var sleepMark = SleepMark()
        // Renewed on each step, so it outlasts a long run and not a step that
        // waits for the user.
        var awake: AnsweringAwake?
        defer { withExtendedLifetime(awake) { awake = nil } }
        // One round to replace images that do not load (`brokenImagesNote`).
        var imageRetryDone = false
        // Set by that guard. The next turn must be a plain spoken answer, so it runs
        // with no tools at all — regardless of where the iteration count stands, and
        // regardless of which ceilings would otherwise still allow one.
        var forceNoTools = false
        // Hosts whose earlier bot-check stop this run was already told about,
        // or that this run stopped at itself (`UserOnlyChecks`).
        var checksNoted = Set<String>()
        var reasoningAcc = ""
        // The last search-service failure this run, and whether any search call
        // came back with results. A failure with no working search means the
        // answer (or its absence) is down to the search service, and the user is
        // told so instead of seeing it as a model failure.
        var searchFailure: SearchServiceError? = nil
        var searchWorked = false
        // An empty or failed search in a run with other work, or one nobody
        // waits on, went back to the model as a step like any other. It may
        // search this many more times, then finishes without.
        var searchMissed = false
        var searchesLeft = Self.searchesAfterMiss
        // Everything the model has said across the rounds, and the pages the
        // search returned — a link line naming one of those is already trusted.
        var spokenText = ""
        var allSources: [WebSource] = []
        /// Page URLs this turn's `page` tool created or updated, plus any HTTP(S)
        /// URLs literally returned by non-error tools this turn (e.g. telegram_channel,
        /// mail, notes, browser, run_shell). They are grounded in tool output, not
        /// hallucinated from memory, so they skip `LinkCheck.opened` and never get
        /// dropped by a 5s HEAD timeout or Cloudflare block.
        var touchedPageKeys: Set<String> = []
        var groundedURLKeys: Set<String> = []
        // Every call this run made, results included, for the claim check.
        var ranCalls: [ToolInvocation] = []
        // The claim check (`unbackedClaimNote`) runs at most once per answer.
        // While it runs, the reply it questioned stays on screen and the new
        // turn's text is held back until we know which one to keep.
        var claimCheckDone = false
        var heldReply: String? = nil
        // The held reply said it would act now (`ReplyIntent.willDo`): it stays
        // on screen whatever the check turn does, and that turn's text follows it.
        var heldReplyStays = false
        // The held reply was judged to say something was done with no tool run
        // at all: it is never shown again, whatever the check round answers.
        var heldReplyFalse = false
        // Tools taken off the wire after failing again and again, and the
        // counts that decide it.
        var withdrawn: Set<String> = []
        var failures = FailureCount()
        let question: String = messages.reversed().lazy.compactMap { message -> String? in
            if case .text(let role, let text) = message.kind, role == "user" { return text }
            return nil
        }.first ?? ""
        // As the reply ends: check the pages the model wrote on a line of
        // their own and trust the ones that open. A reply that wrote none gets
        // the search's Wikipedia article about what it answered, on a line
        // after it. The answer draws trusted lines as cards and drops the rest.
        func finishLinks() async {
            let written = LinkLine.urls(in: spokenText)
            let sourceKeys = Set(allSources.compactMap { URL(string: $0.url) }.map(LinkLine.key))
            let unchecked = written
                .filter { !sourceKeys.contains(LinkLine.key($0)) }
                .prefix(LinkCheck.maxPerAnswer)
            let grounded = unchecked.filter {
                let key = LinkLine.key($0)
                return touchedPageKeys.contains(key) || groundedURLKeys.contains(key)
            }
            let external = unchecked.filter {
                let key = LinkLine.key($0)
                return !touchedPageKeys.contains(key) && !groundedURLKeys.contains(key)
            }
            var trusted = grounded + (await LinkCheck.opened(Array(external)))
            var appended: URL? = nil
            if written.isEmpty,
               let article = LinkCheck.wikipediaArticle(about: question, in: allSources) {
                appended = article
                trusted.append(article)
            }
            if !trusted.isEmpty { onLinks?(trusted) }
            if let appended { onText("\n\n" + appended.absoluteString) }
        }

        while true {
            awake = AnsweringAwake()
            try Task.checkCancellation()
            // Past the global cap, advertise no tools: the model is forced to answer
            // from what it has, guaranteeing a terminating turn.
            let toolsThisTurn: [ToolSpec]
            if forceNoTools || iteration >= maxIterations
                || !fits(system: system, convo: convo, specs: registry.specs) {
                toolsThisTurn = []
            } else {
                let offered = registry.specs.filter { !withdrawn.contains($0.name) }
                if let only = lastToolTurnTools, iteration + 1 == maxIterations,
                   offered.contains(where: { only.contains($0.name) }) {
                    toolsThisTurn = offered.filter { only.contains($0.name) }
                } else {
                    toolsThisTurn = offered
                }
            }
            // A claim-check turn's text waits in `assistantText` until the turn
            // ends; every other turn streams.
            let holding = heldReply != nil

            // First turn only: if this question's answer moves with calendar time
            // and search is still on the table, require it. Later turns (and
            // questions that are clock / clipboard / settings / capture) stay
            // auto. See `forceSearchOnChangingFacts`.
            //
            // No search label here. This turn is the model writing the query;
            // the search has not started. `toolCallStarted` raises the label
            // when the call actually arrives, so a model failure on this turn
            // doesn't read as a search that found nothing.
            let requiredTool: String?
            if forceSearchOnChangingFacts,
               iteration == 0,
               !forceNoTools,
               toolsThisTurn.contains(where: { Self.isSearchTool($0.name) }),
               let question = Self.latestUserText(in: convo),
               ChangingFactSearch.needsLiveWeb(question) {
                requiredTool = WebSearchTool.toolName
            } else {
                requiredTool = nil
            }

            var assistantText = ""
            // This step's own reasoning, sent back with its tool calls.
            var stepReasoning = ""
            // Characters this turn put on screen through `onText`, paragraph
            // break included, so a turn that turns out to be a pre-tool preamble
            // can take back exactly what it showed.
            var shownThisTurn = 0
            // Set once this turn starts a tool call. From then on the turn is a
            // step, not the answer: what it showed is taken back and the rest
            // of its text stays off screen (the model is told only its last
            // message reaches the user — see `notchSystemPromptBase`).
            var isToolTurn = false
            var pendingCalls: [ToolInvocation] = []
            var stopReason: String? = nil
            // First visible token of *this* turn clears whatever gap label was
            // showing (a "composing…" carried over from the prior tool round):
            // the answer is now arriving, so the cue has done its job.
            var clearedGapLabel = false
            // Defends against a model that occasionally emits its tool call as
            // plain text DSL (`<|…|>` markup) instead of a structured tool_call —
            // an intermittent provider glitch. The filter swallows that markup so
            // the user never sees raw `<|DSML|invoke …>` soup in the answer.
            var markupFilter = ToolMarkupFilter()
            var turnModel: String? = nil

            if let thread = trajectoryThread {
                for message in convo[min(recordedCount, convo.count)...] {
                    if case .text(let role, let text) = message.kind, role == "user" {
                        ThreadTrajectory.shared.record(.init(kind: "user", at: Date(), text: text,
                                                             injected: true), thread: thread)
                    }
                }
                recordedCount = convo.count
            }
            let trajectoryThread = self.trajectoryThread
            let turnEffort = reasoningEffortForTurn?(iteration, forceNoTools) ?? reasoningEffort
            let turnEvents = await NoNoRequestContext.$current.withValue(requestContext) {
                ThreadTrajectory.$current.withValue(trajectoryThread) {
                    ReasoningEffortHint.$current.withValue(turnEffort) {
                        service.streamTurn(system: system,
                                           messages: convo,
                                           tools: toolsThisTurn,
                                           requiredTool: requiredTool)
                    }
                }
            }
            do {
                for try await event in turnEvents {
                    try Task.checkCancellation()
                    if let gate = outputGate {
                        switch event {
                        case .text, .toolCallStarted, .toolCall, .finished:
                            outputGate = nil
                            if await gate() { return }
                        default: break
                        }
                    }
                    switch event {
                case .reasoningStarted:
                    // A real provider event replaces the previously silent
                    // pre-tool wait without exposing the model's private notes.
                    // No line yet: the row shows only the orb until a
                    // tool or the answer gives it one.
                    break
                case .reasoningSummary(let summary):
                    // Reasoning is the model's private notes ("The user asks…"),
                    // written about the user in the third person: it never
                    // becomes the status line. The line comes from tool calls'
                    // own `activity` sentences.
                    if reasoningAcc.isEmpty {
                        reasoningAcc = summary
                        onReasoning?(reasoningAcc)
                    }
                case .reasoningDelta(let piece):
                    reasoningAcc += piece
                    stepReasoning += piece
                    onReasoning?(reasoningAcc)
                case .text(let piece):
                    let visible = markupFilter.feed(piece)
                    guard !visible.isEmpty else { continue }
                    if holding || isToolTurn {
                        assistantText += visible
                        continue
                    }
                    if !clearedGapLabel,
                       shownThisTurn > 0 || !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onActivity(nil, .composing)
                        clearedGapLabel = true
                        preserveFetchCue = false
                        holdingToolActivity = false
                    }
                    // A later turn's text starts its own paragraph instead of
                    // running on from the sentence an earlier turn ended with.
                    if shownThisTurn == 0, !spokenText.isEmpty, !spokenText.hasSuffix("\n") {
                        spokenText += "\n\n"
                        onText("\n\n")
                        shownThisTurn += 2
                    }
                    assistantText += visible
                    spokenText += visible
                    shownThisTurn += visible.count
                    onText(visible)
                case .model(let ran):
                    turnModel = ran
                    // Report the concrete model once for the whole answer — the
                    // first turn that names it wins (a multi-tool answer keeps the
                    // model it started on).
                    if !reportedModel {
                        reportedModel = true
                        onModel?(ran)
                    }
                case .sources(let responseSources):
                    if !responseSources.isEmpty { onSources(responseSources) }
                    allSources += responseSources
                case .toolCallStarted(let name):
                    // The model has committed to a tool; its arguments are still
                    // streaming. Raise the activity line NOW, from the name alone,
                    // so the wait never goes dark between a spoken preface and the
                    // tool actually running. The label is re-derived (and, for
                    // read_page, refined with the page's host) when the assembled
                    // calls execute below — same helpers, so the words agree.
                    if !holding, onRetract != nil {
                        if shownThisTurn > 0,
                           let lead = Self.lead(spoken: spokenText, shown: shownThisTurn,
                                                kept: leadKept || ack.used, didTool: didTool, sink: onLead) {
                            leadKept = true
                            leadUntold = lead
                            shownThisTurn = 0
                            onLead?(lead)
                        }
                        if shownThisTurn > 0 {
                            onRetract?(shownThisTurn)
                            if spokenText.count >= shownThisTurn { spokenText.removeLast(shownThisTurn) }
                            shownThisTurn = 0
                        }
                        isToolTurn = true
                    }
                    // The arguments, and the model's own status line in them,
                    // have not landed yet: the current line stays until they do.
                    _ = name
                    preserveFetchCue = false
                    // Text after this point is call-adjacent prose, not the answer
                    // displacing the label — don't let it clear the line.
                    clearedGapLabel = true
                case .toolCall(let id, let name, let input):
                    pendingCalls.append(ToolInvocation(id: id,
                                                       name: service.canonicalToolName(name),
                                                       input: input))
                case .finished(let reason):
                    stopReason = reason
                }
                }
            } catch {
                if !(error is CancellationError), let searchFailure, !searchWorked, !searchMissed {
                    throw searchFailure
                }
                // The connection dropped after this turn had started streaming.
                // The transport only retries before the first token, so without
                // this the whole run ended on the half-written turn, and the
                // tool steps it had already taken (a submitted form, a file
                // written) were reported as "connection lost". On 2026-12-10 a
                // cloud_machine sign-up ended this way right after fill_form,
                // with the answer cut at "提交了，Plan A 美国机房，". The tool
                // results are already in `convo`, so the turn is sent again:
                // what it showed is taken back, nothing runs twice.
                if !(error is CancellationError), StreamRetry.isRetryable(error),
                   shownThisTurn == 0 || onRetract != nil,
                   let next = StreamRetry.nextAttempt(midTurnDrops, limit: Self.midTurnDropRetries,
                                                      sleep: &sleepMark) {
                    midTurnDrops = next
                    if shownThisTurn > 0 {
                        onRetract?(shownThisTurn)
                        if spokenText.count >= shownThisTurn { spokenText.removeLast(shownThisTurn) }
                    }
                    onActivity(nil, .composing)
                    try await StreamRetry.waitBeforeRetry(midTurnDrops, after: error, slept: sleepMark.slept)
                    continue
                }
                throw error
            }
            // Flush any character held back as a possible markup opener: if the
            // stream ended mid-`<` it was just a stray `<`, so let it through.
            if let tail = markupFilter.flush(), !tail.isEmpty {
                assistantText += tail
                if !holding, !isToolTurn {
                    spokenText += tail
                    shownThisTurn += tail.count
                    onText(tail)
                }
            }

            // A model that wrote its tool call as *text* markup instead of sending a
            // structured `tool_call` (DeepSeek's `<｜tool▁calls▁begin｜>…` is the one
            // we keep seeing) leaves this turn with nothing at all: the filter above
            // swallowed the markup, and no call arrived. Left alone the harness would
            // return an empty answer — a blank notch, and the search the model asked
            // for never ran. So recover the call out of the swallowed markup and let
            // the round proceed exactly as if the provider had encoded it properly:
            // the user gets the right answer, not a shorter one.
            //
            // Only when the model didn't ALSO send a real call (never run a tool
            // twice), and only for tools advertised on THIS turn. Matching against
            // what was advertised — not merely what the registry owns — is what
            // makes a withdrawal actually stick: past the search ceiling (and past
            // the cap, where nothing at all is offered) the model keeps asking for
            // the searcher out of momentum, and honoring that leaked call would
            // quietly reopen the very loop the withdrawal just closed.
            if pendingCalls.isEmpty, !toolsThisTurn.isEmpty {
                let advertised = Set(toolsThisTurn.map(\.name))
                let recovered = markupFilter.recoveredCalls {
                    advertised.contains(service.canonicalToolName($0))
                }
                for (i, call) in recovered.enumerated() {
                    pendingCalls.append(ToolInvocation(id: "leaked_\(iteration)_\(i)",
                                                       name: service.canonicalToolName(call.name),
                                                       input: call.input))
                }
            }

            if let thread = trajectoryThread {
                let reasoning = reasoningAcc.count > recordedReasoning
                    ? String(reasoningAcc.dropFirst(recordedReasoning)) : ""
                recordedReasoning = reasoningAcc.count
                ThreadTrajectory.shared.record(.init(
                    kind: "agent", at: Date(), text: assistantText,
                    reasoning: reasoning.isEmpty ? nil : reasoning, model: turnModel,
                    calls: pendingCalls.map {
                        .init(id: $0.id, name: $0.name, arguments: ThreadTrajectory.arguments($0.input))
                    }), thread: thread)
            }

            // Whether the provider stopped because it hit the token limit (OpenAI
            // `"length"` / Anthropic `"max_tokens"`) rather than finishing cleanly.
            // Two very different failure modes ride this flag, handled below.
            let truncated = stopReason == "length" || stopReason == "max_tokens"

            // The claim check's turn is over: keep the reply it questioned, or
            // take that reply back and show this turn's instead.
            if let held = heldReply {
                heldReply = nil
                let stays = heldReplyStays
                heldReplyStays = false
                let falseClaim = heldReplyFalse
                heldReplyFalse = false
                let reply = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
                if falseClaim, pendingCalls.isEmpty, reply.isEmpty || reply.contains(ToolTrail.keepMarker) {
                    // On 2026-12-19 13:42 "点好了，复制按钮按过了" came with no call,
                    // and the check round answered [[keep]], so the user read it.
                    onRetract?(held.count)
                    if spokenText.hasSuffix(held) { spokenText.removeLast(held.count) }
                    assistantText = L("agent.notDone")
                    onActivity(nil, .composing)
                    spokenText += assistantText
                    onText(assistantText)
                } else if pendingCalls.isEmpty, reply.isEmpty || reply.contains(ToolTrail.keepMarker) {
                    assistantText = held
                } else if stays {
                    // The announced work: the reply that announced it stays, and
                    // any text without a call is said after it.
                    if pendingCalls.isEmpty {
                        onActivity(nil, .composing)
                        let joined = "\n\n" + assistantText
                        spokenText += joined
                        onText(joined)
                        assistantText = held + joined
                    }
                } else {
                    onRetract?(held.count)
                    if spokenText.hasSuffix(held) { spokenText.removeLast(held.count) }
                    if !reply.isEmpty {
                        onActivity(nil, .composing)
                        spokenText += assistantText
                        onText(assistantText)
                    }
                }
            }

            // Only a turn with no tool calls is the answer. A call recovered
            // from leaked markup raised no `toolCallStarted`, so its turn's text
            // is taken back here.
            if !pendingCalls.isEmpty, !holding, shownThisTurn > 0, onRetract != nil,
               let lead = Self.lead(spoken: spokenText, shown: shownThisTurn,
                                    kept: leadKept || ack.used, didTool: didTool, sink: onLead) {
                leadKept = true
                leadUntold = lead
                shownThisTurn = 0
                onLead?(lead)
            }
            if !pendingCalls.isEmpty, !holding, shownThisTurn > 0, let onRetract {
                onRetract(shownThisTurn)
                if spokenText.count >= shownThisTurn { spokenText.removeLast(shownThisTurn) }
                shownThisTurn = 0
            }
            // A call was started but none arrived (dropped arguments): nothing
            // ran, so this turn is the answer after all — show what was kept back.
            if pendingCalls.isEmpty, isToolTurn, !holding, !assistantText.isEmpty {
                if !spokenText.isEmpty, !spokenText.hasSuffix("\n") {
                    spokenText += "\n\n"
                    onText("\n\n")
                }
                spokenText += assistantText
                onText(assistantText)
            }

            // No tool calls (or we suppressed them at the cap) → the model is done.
            if pendingCalls.isEmpty {
                holdingToolActivity = false
                onActivity(nil, .composing)

                // …done, but did it actually SAY anything? Trimmed, because
                // whitespace is not an answer: a turn that streamed two newlines
                // reads as finished here and lands downstream as a blank row, exactly
                // like a turn that streamed nothing at all.
                //
                // A round must end with an answer or an error — never with silence,
                // which upstream can't tell apart from a real (empty) reply. So give
                // the model one more turn, stripped of tools and told plainly what we
                // saw; if that comes back empty too, fail loudly instead of quietly.
                if assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // The model's own line before its tools is on screen and it
                    // was told it may write nothing more: that line is the
                    // answer. On 2026-12-20 14:17 "好，不管了，让它按系统安排自动暂停。"
                    // came before memory_write and "明白了，这事就放着，后面不再提。"
                    // after it; an empty turn here was sent back as "An empty
                    // reply is not" a valid answer, which asks for a second one.
                    if leadKept, didTool, !ack.used, heldReply == nil, !mustConclude { return }
                    // With other work done, the model is asked once to say so.
                    let mayEnd = !searchMissed || emptyCloseRetried
                    if mayEnd, let searchFailure, !searchWorked { throw searchFailure }
                    if mayEnd, searchRounds > 0, !searchWorked {
                        onText(L("search.error.noResults"))
                        return
                    }
                    if emptyCloseRetried {
                        throw AgentHarnessError.noAnswer
                    }
                    emptyCloseRetried = true
                    forceNoTools = true
                    // Why the turn was silent, when we can tell: a tool call written
                    // as text leaves its name in the markup the filter swallowed. This
                    // reads the leak purely to DESCRIBE it — the call is never run
                    // here, which is the whole point of having withdrawn the tool.
                    let leaked = markupFilter
                        .recoveredCalls {
                            registry.tool(named: service.canonicalToolName($0)) != nil
                        }
                        .first.map { service.canonicalToolName($0.name) }
                    // An empty assistant turn is rejected by the providers, so stand in
                    // a marker the model reads as its own silence — same device as the
                    // truncation replay below.
                    convo.append(AgentMessage(kind: .text(role: "assistant", text: "[no output]")))
                    convo.append(AgentMessage(kind: .text(role: "user",
                                                          text: Self.emptyTurnNote(leaked: leaked, format: replyFormat))))
                    iteration += 1
                    continue
                }

                // A reply that says it did something the tool results do not
                // back: one more round, held off screen, to do it or to say it
                // was not done (`unbackedClaimNote`).
                // A reply that says it will do something now, with no call
                // made: the run would end here with nothing started. On
                // 2026-12-03 11:12 a reply ended "按这个改表格。" with no call
                // and the thread sat still. One more round, its reply kept on
                // screen, to start the work or to say it waits for the user.
                if !claimCheckDone, !truncated, !forceNoTools, iteration < maxIterations,
                   !registry.isEmpty {
                    let (intent, judged) = await Self.replyIntent(service: checkService,
                                                                  question: checkQuestion ?? question,
                                                                  answer: assistantText,
                                                                  stoppedPrevious: stoppedByMessage)
                    // Also after calls in the same answer: on 2026-12-10 15:57 two
                    // shell calls measured an image, the reply ended "现在把原图遮掉、
                    // 做成能点的领券交互" and nothing ran until the user asked seven
                    // minutes later. The note lists the calls that ran, so a reply
                    // whose work those calls already did is kept (on 2026-12-04 22:43
                    // the old note said "you called no tool" after four device calls).
                    let workRunning = await hasRunningWork?() ?? false
                    if intent == .willDo, !workRunning {
                        // With no call in this answer and no task running, the
                        // reply cannot be true, so the model is not asked to
                        // vouch for it. On 2026-12-19 15:54 "跑起来了：只挑 10–50
                        // 分的短问卷" came with no call, the check round answered
                        // [[keep]], and the user asked for results of a task that
                        // never existed. Now the reply is replaced: by the call's
                        // outcome, by a new reply, or by `agent.notDone`.
                        let unbacked = ranCalls.isEmpty && onRetract != nil
                        claimCheckDone = true
                        heldReply = assistantText
                        heldReplyStays = !unbacked
                        heldReplyFalse = unbacked
                        convo.append(AgentMessage(kind: .text(role: "assistant", text: assistantText)))
                        convo.append(AgentMessage(kind: .text(role: "user",
                                                              text: Self.unstartedWorkNote(ranCalls)
                                                                + (unbacked ? Self.unseenReplyNote : ""))))
                        onActivity(nil, .composing)
                        iteration += 1
                        continue
                    }
                    // A reply that says it cannot do it, with nothing tried: no
                    // call ran, or every call was refused before it ran ("Not
                    // run: … use X") or failed. On 2026-12-07 10:27 "点不了，我没有
                    // 接入瑞幸的下单入口" came with no call, and the next message
                    // installed Luckin's CLI; at 21:51 "看不了" followed two
                    // refusals that named the tool to use. Held off screen like
                    // the DONE check, so the user sees one answer.
                    let untried = ranCalls.allSatisfy { ToolTrail.failed($0) || $0.result.hasPrefix("Not run:") }
                    if intent == .cannot, untried, onRetract != nil, !workRunning {
                        claimCheckDone = true
                        heldReply = assistantText
                        convo.append(AgentMessage(kind: .text(role: "assistant", text: assistantText)))
                        convo.append(AgentMessage(kind: .text(role: "user",
                                                              text: Self.untriedCannotNote(ranCalls)
                                                                + Self.unseenReplyNote)))
                        iteration += 1
                        continue
                    }
                    let backing = await backingCalls?() ?? []
                    if intent == .done, onRetract != nil,
                       let note = Self.unbackedClaimNote(answer: assistantText, calls: ranCalls + backing,
                                                         judged: judged,
                                                         onlyRead: backing.isEmpty
                                                             && ranCalls.allSatisfy(registry.onlyReads)) {
                        claimCheckDone = true
                        heldReply = assistantText
                        heldReplyFalse = judged && (ranCalls + backing).isEmpty
                        convo.append(AgentMessage(kind: .text(role: "assistant", text: assistantText)))
                        // The questioned reply is taken back unless the check
                        // keeps it: the user does not see it. On 2026-12-03 14:25
                        // the user got an apology for a reply they never read.
                        convo.append(AgentMessage(kind: .text(role: "user",
                                                              text: note + Self.unseenReplyNote)))
                        iteration += 1
                        continue
                    }
                }
                // Images that do not load: the answer hides them, and the model
                // gets one more round to replace them — a model asked for
                // pictures writes plausible Wikimedia paths that 404.
                if !imageRetryDone, !truncated, iteration < maxIterations {
                    let images = Self.imageURLs(in: assistantText)
                    if !images.isEmpty {
                        let opened = Set(await LinkCheck.opened(images))
                        let broken = images.filter { !opened.contains($0) }
                        if !broken.isEmpty {
                            imageRetryDone = true
                            convo.append(AgentMessage(kind: .text(role: "assistant", text: assistantText)))
                            convo.append(AgentMessage(kind: .text(role: "user",
                                                                  text: Self.brokenImagesNote(broken))))
                            onText("\n\n")
                            iteration += 1
                            continue
                        }
                    }
                }

                // A clean stop → done. But if the model ran out of budget mid-answer,
                // the visible text is cut off mid-sentence with no sign to the user.
                // Append a short marker so the reply doesn't just trail off as if
                // complete. (The blank-and-truncated case never reaches here — it's
                // the silence above, which earns a real retry rather than a marker.)
                if truncated {
                    onText(L("error.truncated"))
                }
                // A silent loop round stays silent.
                if let searchFailure, !searchWorked, !assistantText.contains(LoopInterval.silentMarker) {
                    onText(L("search.error.notice", searchFailure.service, searchFailure.detail))
                }
                await finishLinks()
                return
            }

            // Truncated *while emitting a tool call*: the arguments JSON was very
            // likely cut off mid-object, so `decodeArgs` fell back to an empty/partial
            // input dict — executing on that runs the tool with garbage (an empty
            // `url`, a blank `query`) and confuses the model with a spurious error.
            // Don't run it. Instead push the assistant text we did get plus a system
            // note telling the model its output was too long, and loop so it retries
            // more concisely. Count the round so a model that keeps overshooting still
            // hits the cap and is forced to a final answer rather than spinning.
            if truncated && iteration < maxIterations {
                // ALWAYS append the assistant turn, even with no prose (the common
                // case — models usually emit tool calls without preamble). Skipping
                // it would leave the note adjacent to the previous user-role message
                // (the question, or tool results — which lower to role "user" on
                // Anthropic), breaking the strict user/assistant alternation. An
                // *empty* assistant turn is equally rejected, so stand in a marker
                // the model reads as its own cut-off output.
                let replay = assistantText.isEmpty ? "[output truncated]" : assistantText
                convo.append(AgentMessage(kind: .text(role: "assistant", text: replay)))
                convo.append(AgentMessage(kind: .text(role: "user", text:
                    "[System note] Your previous message was cut off because it "
                    + "exceeded the length limit before the tool call finished, so it "
                    + "could not be run. Issue fewer tool calls at once and keep each "
                    + "one's arguments short, or answer directly if you already have "
                    + "enough to respond.")))
                holdingToolActivity = false
                onActivity(nil, .composing)
                iteration += 1
                continue
            }

            // Surface what's running, then execute every call concurrently. The
            // results are reassembled in request order so the wire turn lines up
            // with the assistant's tool_use blocks.
            //
            // Hold the activity line on screen for at least `minActivityVisible`
            // even when the tool returns almost instantly (the clipboard/time
            // tools take milliseconds): otherwise the cue flickers in and out in a
            // frame and reads as a glitch. We don't slow the actual work — the
            // tools run during the dwell — we only delay *clearing* the label so it
            // completes a full appear → settle → disappear cycle. The fade in/out
            // itself is the view's `.transition(.opacity)` (see `turnView`).
            let shownAt = Date()
            let toolLabel = activityLabel(for: pendingCalls, isRepeatRound: didTool)
            if let toolLabel {
                onActivity(toolLabel, Self.orbState(for: pendingCalls, isRepeatRound: didTool))
            }
            // Under the turn's context, so each tool run's record names the
            // part of the app that asked for it.
            var refused: [Int: ToolInvocation] = [:]
            if searchMissed, !searchWorked {
                for (i, call) in pendingCalls.enumerated() where Self.isSearchTool(call.name) {
                    if searchesLeft > 0 { searchesLeft -= 1; continue }
                    var out = call
                    out.result = "Not run: this run has no searches left."
                    out.isError = true
                    refused[i] = out
                }
            }
            let allowed = pendingCalls.indices.filter { refused[$0] == nil }
            let ran = await NoNoRequestContext.$current.withValue(requestContext) {
                await runConcurrently(allowed.map { pendingCalls[$0] })
            }
            var completed = pendingCalls
            for (i, call) in refused { completed[i] = call }
            for (i, call) in zip(allowed, ran) { completed[i] = call }
            ranCalls += completed
            onTools?(completed)
            // What touched private data or the outside without a card.
            let uses = completed.flatMap { SensitiveUse.of($0) }
            if !uses.isEmpty {
                let thread = trajectoryThread
                await MainActor.run { ApprovalLog.shared.record(uses: uses, threadID: thread) }
            }
            // The same call failing the same way again: past the limit, the tool
            // leaves the wire for the rest of this answer, and the model is told
            // to say so. One iMessage request ran the same broken AppleScript 9
            // times in 17 rounds before this existed.
            var exhausted: [(name: String, reason: String)] = []
            for call in completed {
                guard let reason = failures.note(call), !withdrawn.contains(call.name) else { continue }
                withdrawn.insert(call.name)
                exhausted.append((call.name, reason))
            }
            for call in ran where Self.isSearchTool(call.name) {
                if let failure = call.searchFailure {
                    searchFailure = failure
                } else if !call.isError, !SearchMiss.isMiss(call.result) {
                    searchWorked = true
                }
            }
            let elapsed = Date().timeIntervalSince(shownAt)
            if elapsed < Self.minActivityVisible {
                let remaining = Self.minActivityVisible - elapsed
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            try Task.checkCancellation()
            if let endsRound, endsRound(completed) { return }

            // Empty or failed search as the first step of a question: tell the
            // user that, now. Feeding the miss back into another model round
            // waits ~30s and then surfaces as a model 429 ("timeout waiting for
            // first response"). Once other work was done, or in a task or loop,
            // ending here would throw that work away: the model goes on.
            let didSearchThisRound = pendingCalls.contains { Self.isSearchTool($0.name) }
            if didSearchThisRound, !searchWorked, mustConclude || ranCalls.contains(where: Self.isWork) {
                searchMissed = true
                if searchesLeft == 0 { withdrawn.insert(WebSearchTool.toolName) }
            }
            if didSearchThisRound, !searchWorked, !searchMissed {
                holdingToolActivity = false
                onActivity(nil, .composing)
                if let searchFailure {
                    // No preamble → fail as a search error (Settings). Already-
                    // streamed text must not go through the model-error catch,
                    // which would rewrite it as a dropped connection.
                    if assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw searchFailure
                    }
                    onText(L("search.error.notice", searchFailure.service, searchFailure.detail))
                    return
                }
                if !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    onText("\n\n")
                }
                onText(L("search.error.noResults"))
                return
            }
            // Hand any structured sources this round produced to the UI so they can
            // appear as a source badge under the answer. Deduped/accumulated on the
            // caller's side across rounds.
            for call in completed where !call.isError {
                if call.name == PageTool.toolName {
                    for page in PagesService.pageURLs(in: call.result) {
                        touchedPageKeys.insert(LinkLine.key(page.url))
                    }
                }
                if call.result.contains("http"),
                   let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
                    let ns = call.result as NSString
                    let matches = detector.matches(in: call.result, options: [], range: NSRange(location: 0, length: ns.length))
                    for match in matches {
                        if let url = match.url, let scheme = url.scheme?.lowercased(),
                           scheme == "http" || scheme == "https" {
                            groundedURLKeys.insert(LinkLine.key(url))
                        }
                    }
                }
            }
            let roundSources = completed.flatMap(\.sources)
            if !roundSources.isEmpty { onSources(roundSources) }
            allSources += roundSources
            // Don't clear into a blank gap: the next turn is the model reading these
            // results and composing the answer, which takes a real round-trip. Carry
            // a "composing…" cue through that gap so the wait stays narrated; the
            // next turn's first token (or its next tool round) replaces it. Only the
            // fetch-style tools warrant this — a clipboard/time read composes
            // instantly, so for those we just clear. `read_page` gets the cue too
            // (the model chews on up to ~8k chars of page text) but deliberately
            // stays out of `isSearchTool`: it must not count as a search round or
            // draw the stop-searching nudge — reading a page is how the model
            // *escapes* the re-search loop, not another lap of it.
            let fetchedMaterial = pendingCalls.contains {
                Self.isSearchTool($0.name) || $0.name == "read_page" || $0.name == SocialSearchTool.toolName
            }
            let isAskUser = pendingCalls.count == 1 && pendingCalls[0].name == "ask_user"
            preserveFetchCue = fetchedMaterial
            if fetchedMaterial {
                // The read-the-results gap is still the search flow — keep the globe.
                // Keep the tool's own line ("Searching …") through the read gap;
                // no separate "Reading the results…" cue.
                holdingToolActivity = false
                if let toolLabel { onActivity(toolLabel, .searching) }
            } else if isAskUser {
                holdingToolActivity = false
                onActivity(nil, .composing)
            } else {
                // Keep the last tool's status line steady across the thinking
                // gap until the next tool round replaces it or visible answer
                // text starts — avoids repeated row mount/unmount bounce.
                holdingToolActivity = true
            }
            try Task.checkCancellation()

            var resultsToSend = completed
            stepLog.append(completed.map { ($0.name, $0.isError) })
            if factsEvery > 0, (iteration + 1) % factsEvery == 0, !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += Self.runFacts(steps: stepLog, since: runStarted)
            }
            if let timeBudget, Date().timeIntervalSince(runStarted) >= timeBudget, !resultsToSend.isEmpty {
                forceNoTools = true
                resultsToSend[resultsToSend.count - 1].result += Self.budgetNote(timeBudget)
            }

            // The next turn is the capped one, with no tools. Say so on the last
            // result, or the model reaches for another call it can only write as
            // text (`<tool_call>…`).
            if iteration + 1 >= maxIterations, !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += replyFormat.map(Self.stepCapNote(format:)) ?? Self.stepCapNote
            }
            if let capWarning, iteration + 2 == maxIterations, !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += capWarning
            }
            if didSearchThisRound, !searchWorked, !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += Self.searchMissNote(left: searchesLeft)
            }
            if !exhausted.isEmpty, !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += Self.withdrawnNote(exhausted)
            }
            // A web step only the user can finish (a bot check the cloud browser
            // cannot pass) ends the tool work: the next turn has no tools and
            // answers. On 2026-11-27 a model told to stop by that result went on
            // for 13 minutes and 39 calls (other sites, installing an SDK, the
            // clipboard) before answering with the same hand-off.
            for call in resultsToSend where call.result.contains(CloudBrowserCDP.handOffMarker) {
                if let host = UserOnlyChecks.shared.record(call.result) { checksNoted.insert(host) }
            }
            if let fact = UserOnlyChecks.shared.fact(for: resultsToSend.filter { $0.name == CloudMachineTool.toolName }
                .map(\.result).joined(separator: "\n"), skipping: &checksNoted), !resultsToSend.isEmpty {
                resultsToSend[resultsToSend.count - 1].result += fact
            }
            if resultsToSend.contains(where: { $0.result.contains(CloudBrowserCDP.handOffMarker) }) {
                forceNoTools = true
                resultsToSend[resultsToSend.count - 1].result += "\n\nNo more tools this turn: answer now with what is done, "
                    + "what is left for the user, and the links for it."
            }

            if replyFormat != nil, !resultsToSend.isEmpty,
               !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resultsToSend[resultsToSend.count - 1].result += Self.undeliveredNote
            }

            if let pendingInput, !resultsToSend.isEmpty {
                let sent = pendingInput()
                if !sent.isEmpty {
                    resultsToSend[resultsToSend.count - 1].result += Self.userSentNote(sent)
                }
            }

            // The line already shown above the answer, so the text after the
            // tools continues it instead of saying it again.
            if !resultsToSend.isEmpty,
               let shown = (leadUntold ?? ack.line)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !shown.isEmpty {
                // Only the model's own line can be the whole answer; the quick
                // first line (`ackService`) only says the work started.
                let own = leadUntold != nil
                resultsToSend[resultsToSend.count - 1].result += "\n\n[The user already sees this line from you, "
                    + "and your next text appears right under it: \"\(shown)\". Do not say it again; "
                    + (own && mustConclude ? "it is not your report: end with what you found or did.]"
                        : own ? "add only what is new, or write nothing when that line already answers them.]"
                           : "add the answer under it.]")
                leadUntold = nil
                ack.line = nil
            }

            if let roundNote, !resultsToSend.isEmpty, let note = roundNote(completed) {
                resultsToSend[resultsToSend.count - 1].result += note
            }
            // Background commands of this run that ended, so the model never
            // has to poll for them.
            if !resultsToSend.isEmpty, let note = BackgroundJobs.shared.finishedNote(owner: jobOwner) {
                resultsToSend[resultsToSend.count - 1].result += note
            }

            if let thread = trajectoryThread {
                ThreadTrajectory.shared.record(.init(
                    kind: "results", at: Date(),
                    results: resultsToSend.map {
                        .init(callID: $0.id, name: $0.name, text: $0.result, isError: $0.isError)
                    }), thread: thread)
                let succeeded = Set(resultsToSend.filter { !$0.isError }.map(\.id))
                TaskResources.shared.record(thread: thread,
                                            calls: pendingCalls.filter { succeeded.contains($0.id) })
            }
            convo.append(AgentMessage(kind: .assistantToolCalls(text: assistantText,
                                                                calls: pendingCalls),
                                      reasoning: stepReasoning))
            convo.append(AgentMessage(kind: .toolResults(resultsToSend)))
            Self.pruneOldResults(&convo)
            fitNewestResults(system: system, convo: &convo)
            if didSearchThisRound { searchRounds += 1 }
            didTool = true
            iteration += 1
            _ = stopReason  // reason is informational; presence of calls drives the loop
        }
    }

    /// Collapse a provider's display-safe reasoning summary into the single
    /// progress line used by the result panel. Markdown wrappers are presentation
    /// noise here; long prose is clipped rather than turning the status into a
    /// second answer.
    private static func reasoningStatusLabel(_ summary: String) -> String? {
        ReasoningPreview.settledLine(from: summary)
    }

    /// The most recent user-authored text the model is answering — skipping
    /// harness-injected `[System note]` lines so a retry/nudge is not classified
    /// as the question.
    private static func latestUserText(in messages: [AgentMessage]) -> String? {
        for message in messages.reversed() {
            if case .text(let role, let text) = message.kind, role == "user" {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("[System note]") { continue }
                return trimmed
            }
        }
        return nil
    }

    /// Left free under `maxRequestChars` for the request's own fields and the
    /// notes added after the size is taken.
    private static let requestMargin = 2_500

    /// The request's size as JSON, close to what the service counts.
    static func requestChars(system: String, convo: [AgentMessage], specs: [ToolSpec]) -> Int {
        func size(_ value: Any) -> Int {
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) else { return 0 }
            return String(decoding: data, as: UTF8.self).utf16.count
        }
        // Each entry also carries keys, ids and braces.
        var total = size(system)
        for spec in specs { total += size(spec.description) + size(spec.schema) + spec.name.count + 80 }
        for message in convo {
            total += size(message.reasoning) + 60
            switch message.kind {
            case .text(_, let text):
                total += size(text)
            case .assistantToolCalls(let text, let calls):
                // Arguments go out as a JSON string inside the JSON.
                total += size(text)
                for call in calls { total += size(call.input) * 5 / 4 + call.name.count + call.id.count + 80 }
            case .toolResults(let calls):
                for call in calls { total += size(call.result) + call.id.count + 80 }
            }
        }
        return total
    }

    private func fits(system: String, convo: [AgentMessage], specs: [ToolSpec]) -> Bool {
        guard let maxRequestChars else { return true }
        return Self.requestChars(system: system, convo: convo, specs: specs) <= maxRequestChars - Self.requestMargin
    }

    /// Cuts the round that just finished so the next request fits
    /// `maxRequestChars` without tools, longest result first, and says so on
    /// the last result when the tools will not fit.
    private func fitNewestResults(system: String, convo: inout [AgentMessage]) {
        guard let maxRequestChars, let last = convo.indices.last,
              case .toolResults(var calls) = convo[last].kind, !calls.isEmpty else { return }
        let room = maxRequestChars - Self.requestMargin - Self.noRoomNote.count
        while true {
            let over = Self.requestChars(system: system, convo: convo, specs: []) - room
            guard over > 0,
                  let i = calls.indices.max(by: { calls[$0].result.count < calls[$1].result.count }),
                  calls[i].result.count > 400 else { break }
            let keep = max(300, calls[i].result.count - over - Self.cutNote.count)
            guard keep + Self.cutNote.count < calls[i].result.count else { break }
            calls[i].result = String(calls[i].result.prefix(keep)) + Self.cutNote
            convo[last] = AgentMessage(kind: .toolResults(calls))
        }
        if !fits(system: system, convo: convo, specs: registry.specs) {
            calls[calls.count - 1].result += Self.noRoomNote
            convo[last] = AgentMessage(kind: .toolResults(calls))
        }
    }

    private static let cutNote = "\n[… the rest was cut: no room in this request]"
    private static let noRoomNote = "\n\n[System note] There is no room for another tool call in this run. "
        + "Answer now from what you have, without calling tools, and leave out what you could not check."

    /// Tool-result rounds kept whole, counted from the newest.
    static let keptResultRounds = 2
    /// Tool-result rounds kept at the normal 4,000-char limit before deeper compaction.
    static let deepPruneAfterRounds = 8
    /// An older result longer than this keeps only its start and end.
    static let prunedResultLimit = 4_000
    /// Much older results (past `deepPruneAfterRounds`) are compacted more
    /// tightly so long multi-step tasks do not balloon past 100K+ tokens.
    static let deepPrunedResultLimit = 800
    static let deepPrunedReasoningLimit = 800
    static let prunedMarker = "characters of this older result were dropped"
    static let deepPrunedMarker = "characters of this deep-history result were compacted"

    /// Cut down long results older than the last `keptResultRounds` rounds to
    /// their start and end, and compact results older than `deepPruneAfterRounds`
    /// more tightly. Each result is rewritten at most once per tier so the
    /// provider prompt cache stays stable. A spilled result keeps its file path.
    static func pruneOldResults(_ convo: inout [AgentMessage]) {
        let rounds = convo.indices.filter {
            if case .toolResults = convo[$0].kind { return true }
            return false
        }
        let deepCutCount = max(0, rounds.count - deepPruneAfterRounds)
        let deepIndices = Set(rounds.prefix(deepCutCount))
        // The thinking of those older steps keeps its end, where the conclusion
        // is. Whole, thirty steps of it took a task's request past 110K tokens.
        for index in convo.indices.prefix(rounds.prefix(deepCutCount).last ?? 0) {
            guard case .assistantToolCalls = convo[index].kind,
                  convo[index].reasoning.count > deepPrunedReasoningLimit else { continue }
            convo[index].reasoning = String(convo[index].reasoning.suffix(deepPrunedReasoningLimit))
        }
        for index in rounds.dropLast(keptResultRounds) {
            guard case .toolResults(var calls) = convo[index].kind else { continue }
            let isDeep = deepIndices.contains(index)
            let limit = isDeep ? deepPrunedResultLimit : prunedResultLimit
            let marker = isDeep ? deepPrunedMarker : prunedMarker
            let head = isDeep ? 350 : 2_000
            let tail = isDeep ? 250 : 1_000
            var changed = false
            for i in calls.indices {
                if !calls[i].images.isEmpty {
                    calls[i].images = []
                    changed = true
                }
                let text = calls[i].result
                guard text.count > limit, !text.contains(marker) else { continue }
                let cut = text.count - head - tail
                guard cut > 0 else { continue }
                // On 2026-11-21 one answer opened the same three pages in the cloud
                // browser in turn, 62 calls of about 42 s each (aifree.dev/changes 18
                // times): every page was cut here two rounds later, and the old note
                // said to run the call again. The full text goes to a file instead.
                let note: String
                if let saved = ToolOutputSpill.savedPath(in: text) ?? ToolOutputSpill.save(text, tool: calls[i].name) {
                    note = "the full result is saved at \(saved). Read it with files action=read path=\(saved) "
                        + "offset=<line> lines=<count>; do not run the call again to see it"
                } else {
                    note = "run the call again if you need them"
                }
                calls[i].result = text.prefix(head)
                    + "\n[… \(cut) \(marker); \(note) …]\n"
                    + text.suffix(tail)
                changed = true
            }
            if changed { convo[index] = AgentMessage(kind: .toolResults(calls)) }
        }
    }

    /// Whether `call` names a local file that `shells`, earlier in the same
    /// turn, may write: their commands name it, or it is not on disk yet.
    static func needsShellOutput(_ call: ToolInvocation, after shells: [ToolInvocation]) -> Bool {
        guard !shells.isEmpty else { return false }
        let commands = shells.compactMap { $0.input["command"] as? String }.joined(separator: "\n")
        return call.input.values.compactMap { $0 as? String }.contains { value in
            guard value.hasPrefix("/") || value.hasPrefix("~/"), !value.contains("\n") else { return false }
            let path = (value as NSString).expandingTildeInPath
            return commands.contains((path as NSString).lastPathComponent)
                || !FileManager.default.fileExists(atPath: path)
        }
    }

    /// Execute all of a turn's tool calls at once, preserving request order in the
    /// returned array (a `tool_result` must map back to its `tool_use` by id, and
    /// some providers also care about order).
    private func runConcurrently(_ calls: [ToolInvocation]) async -> [ToolInvocation] {
        BackgroundJobs.shared.stepBegan(jobOwner)
        return await BackgroundJobs.$thread.withValue(trajectoryThread) { await BackgroundJobs.$owner.withValue(jobOwner) {
            // Shell commands run one after another in the order the model
            // wrote them, so one confirmation card is up at a time; the other
            // calls of the turn run beside them.
            // Cloud machine calls run in order too (a click follows its
            // open), except when the step's cloud calls only open URLs
            // (`CloudMachineTool.onlyOpens`): then all but the last open in
            // tabs of their own, at most three at a time, beside the rest.
            let cloud = calls.indices.filter { calls[$0].name == CloudMachineTool.toolName }
            let aside = CloudMachineTool.onlyOpens(cloud.map { calls[$0].input }) ? Array(cloud.dropLast()) : []
            let isShell = { (i: Int) in
                (calls[i].name == RunShellTool.toolName || calls[i].name == CloudMachineTool.toolName)
                    && !aside.contains(i)
            }
            let shellIndices = calls.indices.filter { isShell($0) }
            // A call that reads a file an earlier shell command of the turn makes
            // runs after the shell commands. On 2026-12-24 a task cropped a picture
            // and opened it in one step, and three times the open came first.
            let afterShell = Set(calls.indices.filter { i in
                !isShell(i) && !aside.contains(i)
                    && Self.needsShellOutput(calls[i], after: shellIndices.filter { $0 < i }.map { calls[$0] })
            })
            return await withTaskGroup(of: [(Int, ToolInvocation)].self) { group in
                for lane in 0..<min(3, aside.count) {
                    let indices = aside.indices.filter { $0 % 3 == lane }.map { aside[$0] }
                    group.addTask {
                        var done: [(Int, ToolInvocation)] = []
                        for i in indices {
                            let started = Date()
                            var ran = await CloudMachineTool.$opensAside.withValue(true) { await registry.run(calls[i]) }
                            ran.duration = Date().timeIntervalSince(started)
                            done.append((i, ran))
                        }
                        return done
                    }
                }
                if !shellIndices.isEmpty {
                    group.addTask {
                        var done: [(Int, ToolInvocation)] = []
                        for i in shellIndices + afterShell.sorted() {
                            let started = Date()
                            var ran = await registry.run(calls[i])
                            ran.duration = Date().timeIntervalSince(started)
                            done.append((i, ran))
                        }
                        return done
                    }
                }
                for (i, call) in calls.enumerated() where !isShell(i) && !aside.contains(i) && !afterShell.contains(i) {
                    group.addTask {
                        let started = Date()
                        var ran = await registry.run(call)
                        ran.duration = Date().timeIntervalSince(started)
                        return [(i, ran)]
                    }
                }
                var out = Array<ToolInvocation?>(repeating: nil, count: calls.count)
                for await batch in group { for (i, done) in batch { out[i] = done } }
                return out.compactMap { $0 }
            }
        } }
    }

    /// Tool names that hit the network for fresh information — the ones whose
    /// follow-up "reading the results" gap is worth narrating with a "composing…"
    /// cue. Provider-specific wire aliases are normalized by the service boundary,
    /// so the harness only consumes the stable capability name.
    private static func isSearchTool(_ name: String) -> Bool {
        name == WebSearchTool.toolName
    }

    /// Searches a run may still make after one came back with nothing.
    static let searchesAfterMiss = 2

    /// A step whose result the user would lose if the answer ended now. The
    /// clock and loading tools only prepare a search.
    private static func isWork(_ call: ToolInvocation) -> Bool {
        !isSearchTool(call.name) && call.name != LoadToolsTool.toolName && call.name != "current_datetime"
            && !ToolTrail.failed(call)
    }

    static func searchMissNote(left: Int) -> String {
        "\n\n[System note] The search found nothing or failed. That does not end this work. "
            + (left > 0 ? "You may search at most \(left) more time\(left == 1 ? "" : "s"), with different words. "
                        : "Do not search again. ")
            + "Do what is left that does not need it. In your final reply say what was done and name what "
            + "was not found; do not present anything as a search result."
    }

    /// The `![alt](url)` images in an answer, in order, without repeats.
    static func imageURLs(in text: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\((https?://[^)\s]+)\)"#) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let r = Range(m.range(at: 1), in: text), seen.insert(String(text[r])).inserted else { return nil }
            return URL(string: String(text[r]))
        }
    }

    /// What the model reads when images it linked do not load.
    private static func brokenImagesNote(_ urls: [URL]) -> String {
        "[System note] These images in your answer do not load, and the user cannot see them:\n"
            + urls.map { "- \($0.absoluteString)" }.joined(separator: "\n")
            + "\nThe user has already read the rest of your answer. Reply with working images "
            + "only: use image addresses that appear in search results or in pages you read with "
            + "read_page, never ones you put together yourself. If you cannot find any, say so in "
            + "one short line. Do not repeat the rest of the answer."
    }

    /// The same call, for counting repeats: the tool and its arguments with
    /// whitespace evened out.
    static func failureKey(_ call: ToolInvocation) -> String {
        let args: String
        if let command = call.input["command"] as? String {
            args = command
        } else {
            args = call.input.keys.sorted().map { "\($0)=\(call.input[$0].map { "\($0)" } ?? "")" }
                .joined(separator: "&")
        }
        return call.name + " " + args.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Appended to the round's last result when tools were withdrawn.
    static func withdrawnNote(_ tools: [(name: String, reason: String)]) -> String {
        "\n\n[System note] " + tools.map { "`\($0.name)` is no longer available in this answer: \($0.reason)." }
            .joined(separator: " ")
            + " Do not try it another way. Tell the user plainly that it did not work and "
            + "what the error said, then give the steps they can take themselves."
    }

    /// The note for a reply that says something was done when the run's tool
    /// results do not show it: no tool ran at all, or the last call that acts
    /// on the Mac failed and nothing after it succeeded. Nil when the reply
    /// makes no such claim or the results back it.
    ///
    /// Measured on the gateway logs (2026-10): "Erledigt – die beiden
    /// Screenshots sind gelöscht" came back in 15 tokens with no tool call, on
    /// a request that carried the tools and the "never say … you did not call a
    /// tool for" rule. The prompt rule alone does not hold on the small models.
    /// `judged`: a model read the reply and said it claims work done; then a
    /// reply with no call at all is not kept.
    /// `onlyRead`: every call of the answer only read something, so nothing the
    /// reply says it changed was changed. On 2026-12-27 12:30 a loop round read
    /// six X profiles and wrote that one account was "已从扫描名单中移除"; a round
    /// has no tool to change its list, and the check let it pass because no
    /// call had failed.
    static func unbackedClaimNote(answer: String, calls: [ToolInvocation], judged: Bool = false,
                                  onlyRead: Bool = false) -> String? {
        let keep = "If your reply did not say that anything was done, reply with exactly "
            + ToolTrail.keepMarker + " and nothing else."
        if calls.isEmpty {
            return "[System note] Your reply says something was done, but you called no "
                + "tool in this answer, so nothing was done. If the user asked you to do "
                + "something, do it now with a tool and then report what the result says, "
                + "or tell them plainly that it was not done." + (judged ? "" : " " + keep)
        }
        if judged, onlyRead {
            return "[System note] Your reply says something was done or changed, but every call in this "
                + "answer only read:\n" + calls.suffix(8).map { "- " + ToolTrail.line(for: $0) }.joined(separator: "\n")
                + "\nNothing was changed by them. If the user asked for that change and you have a tool for it, "
                + "make it now. Otherwise write your whole reply again without the statement, or say plainly "
                + "that it was not done. If the reply only reports what you read, reply with exactly "
                + ToolTrail.keepMarker + " and nothing else."
        }
        let acting = calls.filter(ToolTrail.acts)
        guard let last = acting.lastIndex(where: ToolTrail.failed),
              acting[(last + 1)...].allSatisfy(ToolTrail.failed) else { return nil }
        let failures = acting.filter(ToolTrail.failed).suffix(5).map { "- " + ToolTrail.line(for: $0) }
        return "[System note] Your reply says it worked, but these calls failed and "
            + "nothing after them succeeded:\n" + failures.joined(separator: "\n")
            + "\nFix it with a tool now and report what the result says, or tell the user "
            + "plainly what did not work. " + keep
    }

    /// What the reply that ends a run says about work: that it was done, that
    /// it will be done now, or neither (an answer, a question, an offer).
    enum ReplyIntent: String { case done, willDo, cannot, neither }

    /// Asked from `service` with reasoning off (`ModelGateway.quick`), so the
    /// model reading the reply decides, not a word list. Without a service, or
    /// when the request fails, falls back to `ToolTrail.claimsDone`.
    static func replyIntent(service: AIService?, question: String, answer: String,
                            stoppedPrevious: Bool = false) async -> (intent: ReplyIntent, byModel: Bool) {
        let fallback: (intent: ReplyIntent, byModel: Bool) = (ToolTrail.claimsDone(answer) ? .done : .neither, false)
        guard let service else { return fallback }
        let system = """
        You read the last reply an assistant sent to a user. The assistant can act with tools. \
        Answer with one word:
        DONE if the reply says the assistant has already done, changed, saved or sent something \
        while answering this user message, also when only one sentence of it says so ("已从名单中移除"). \
        A reply that only refers to work done before this message (the user quotes it, asks about \
        it, or objects to it) is NONE. Looking, reading, searching or checking changes nothing: a \
        reply that says only that is NONE.
        WILL if the reply says the assistant itself is doing or going to do something now or next \
        (for example "按这个改表格。", "我这就去改", "I'll update the sheet now"), without waiting for \
        the user to answer first. A reply that says a loop, reminder or task already set up will \
        do something at a later time ("明早九点那轮我自己跑", "the 9am round will run") is NONE: \
        nothing needs starting now.
        CANNOT if the reply says the assistant cannot do, reach, see or read what the user asked \
        for, or has no tool or access for it (for example "点不了，我没有接入…", "看不了，这台机器没有能读你邮箱的工具", \
        "I can't access your inbox").
        NONE otherwise: it only answers, asks the user something, offers, suggests, or says what \
        the user could do.
        When the user's message is marked as having stopped an answer that was still running, the \
        app already did that stopping: a reply that says it stopped or is no longer doing it is NONE.
        """
        let stopped = stoppedPrevious
            ? "[This message stopped the assistant's previous answer while it was still running.]\n"
            : ""
        let user = "User's message:\n" + stopped + String(question.suffix(1200))
            + "\n\nAssistant's reply:\n" + String(answer.suffix(1500))
        var out = ""
        do {
            try await ModelGateway.$quick.withValue(true) {
                try await RequestAudit.$purpose.withValue("reply-check") {
                    for try await chunk in service.stream(
                        system: system,
                        messages: [ChatMessage(role: "user", content: user)]) {
                        out += chunk
                        if out.count > 40 { break }
                    }
                }
            }
        } catch { return fallback }
        let word = out.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if word.hasPrefix("WILL") { return (.willDo, true) }
        if word.hasPrefix("DONE") { return (.done, true) }
        if word.hasPrefix("CANNOT") { return (.cannot, true) }
        if word.hasPrefix("NONE") { return (.neither, true) }
        return fallback
    }

    /// The note for a reply that says it cannot do what the user asked when
    /// nothing was tried: no call, or only calls that were refused or failed.
    static func untriedCannotNote(_ calls: [ToolInvocation]) -> String {
        let tried = calls.isEmpty
            ? "you called no tool in this answer"
            : "every call you made was refused or failed before it did anything:\n"
                + calls.suffix(4).map { "- " + ToolTrail.line(for: $0) }.joined(separator: "\n")
                + "\nA refusal names what to use instead"
        return "[System note] Your reply says you cannot do this, but " + tried + ". "
            + "Try it now with the tools you have: run_shell (an installed CLI, or one you "
            + "can install), web_search for an official CLI or API, load_tools for a connected "
            + "app, or the connector card for an app that is not connected. Then answer from "
            + "what the results show. If it is something you must not do (move money, type a "
            + "password) or you already tried it earlier in this conversation, reply with "
            + "exactly " + ToolTrail.keepMarker + " and nothing else."
    }

    /// Added to `unbackedClaimNote`: the reply it questions is not shown.
    static let unseenReplyNote = " The user did not see your previous reply. Do not refer "
        + "to it or apologise for it."

    /// The note for a reply that ends the run saying it is doing something
    /// now: what ran in this answer, and that nothing runs after the reply.
    static func unstartedWorkNote(_ calls: [ToolInvocation]) -> String {
        // No call ran: nothing can have done the work, so there is no [[keep]].
        // Work that goes on after this reply needs start_task.
        if calls.isEmpty {
            return "[System note] Your reply says you are doing something now, but you called "
                + "no tool in this answer and no task is running, so nothing has started and "
                + "nothing will run after this reply. Do the work now with a tool. For work "
                + "that should keep going after you answer (many items, a long run, a report "
                + "later), call start_task. Then report what the result shows. If you will "
                + "not start it, or it waits for the user to answer first, write a new reply "
                + "that says so plainly."
        }
        let ran = calls.isEmpty
            ? "you called no tool in this answer, so nothing has started"
            : "the calls in this answer were:\n"
                + calls.suffix(6).map { "- " + ToolTrail.line(for: $0) }.joined(separator: "\n")
                + "\nNothing runs after this reply until the user writes again"
        return "[System note] Your reply says you are doing something now, but " + ran + ". "
            + "If the work the reply says is under way is not done by those calls, do it now "
            + "with a tool and then report what the result shows. If those calls already did "
            + "it, or the reply waits for the user to answer first, reply with exactly "
            + ToolTrail.keepMarker + " and nothing else."
    }

    /// Appended to the last tool result before the capped turn (`maxIterations`).
    /// The user's messages sent during the run, as they reach the model.
    static func userSentNote(_ messages: [String]) -> String {
        "\n\n[System note] While you were working, the user sent:\n"
            + messages.map { "<user_message>\n\($0)\n</user_message>" }.joined(separator: "\n")
            + "\nThey may add to, correct or replace the request, or ask something else. "
            + "Take them into account and answer everything in your reply."
    }

    private static let stepCapNote = "\n\n[System note] This was the last tool call this round allows. "
        + "Next, reply to the user without calling tools: what you did, what you found, "
        + "and what is still left for them to do or to ask you for."

    /// `stepCapNote` for a run with a `replyFormat`.
    private static func stepCapNote(format: String) -> String {
        "\n\n[System note] This was the last tool call this round allows. "
            + "Next, write your reply without calling tools, from what you already have. It must hold \(format)."
    }

    /// For a run with a `replyFormat`: what the model wrote next to its calls
    /// went nowhere.
    private static let undeliveredNote = "\n\n[System note] The text you wrote next to these calls was not "
        + "delivered to anyone. Only your last reply, the one without tool calls, is read: write all of it there."

    /// The note handed to a model whose turn produced no answer at all: what we saw,
    /// and what to do instead. English for the same reason `runFacts` is —
    /// every provider, CJK models included, follows an English directive most
    /// reliably, exactly as the tool descriptions are English.
    ///
    /// Naming the leaked tool is what makes this worth sending. A model told only
    /// "you produced nothing" will often produce nothing again — it has no idea what
    /// it did wrong. Told "the `web_search` call you wrote as text cannot run", it
    /// has something specific to correct, and the obvious correction is to speak.
    ///
    /// The last sentence matters as much as the first: a model that searched and
    /// found nothing will sometimes rather say nothing than admit the miss, and
    /// silence is precisely the failure we're closing. So "I couldn't find it" is
    /// named explicitly as an acceptable answer.
    private static func emptyTurnNote(leaked name: String?, format: String? = nil) -> String {
        let seen: String
        if let name {
            seen = "Your previous message contained no answer — only a `\(name)` tool call "
                 + "written as plain text, which cannot be executed."
        } else {
            seen = "Your previous message contained no answer text at all."
        }
        if let format {
            return "[System note] " + seen
                + " No tools are available on this turn. Write your reply now, from what you "
                + "already have. It must hold \(format). An empty reply is not valid."
        }
        return "[System note] " + seen
             + " No tools are available on this turn. Reply to the user now, in your own "
             + "words, from what you already have. If you could not find the answer, say "
             + "so plainly — that is a valid answer. An empty reply is not."
    }

    /// The run's numbers so far, added to a tool result every `factsEvery`
    /// rounds: rounds and minutes, each tool's calls and failures, and the
    /// tools of the last rounds. English, like the other notes the model reads.
    static func runFacts(steps: [[(String, Bool)]], since start: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(start) / 60)
        var count: [String: (calls: Int, failed: Int)] = [:]
        var order: [String] = []
        for step in steps {
            for (name, failed) in step {
                if count[name] == nil { order.append(name) }
                count[name, default: (0, 0)].calls += 1
                if failed { count[name, default: (0, 0)].failed += 1 }
            }
        }
        let tools = order.map { name -> String in
            let c = count[name]!
            return c.failed > 0 ? "\(name) \(c.calls) (\(c.failed) failed)" : "\(name) \(c.calls)"
        }.joined(separator: ", ")
        let recent = steps.suffix(4).map { step in
            Set(step.map(\.0)).sorted().joined(separator: "+")
        }.joined(separator: " → ")
        return "\n\n[Run facts, not from the user: \(steps.count) tool rounds, \(minutes) min so far. "
            + "Calls: \(tools). Last rounds: \(recent). Decide yourself whether the current way is "
            + "getting closer to the result; if it is not, change it or report what is done.]"
    }

    /// Added when the run reaches `timeBudget`: the next turn has no tools.
    static func budgetNote(_ budget: TimeInterval) -> String {
        "\n\n[System note] This run has used its \(Int(budget / 60)) minutes. No more tools this turn. "
            + "Write your report now: what is done (with paths, links and numbers), where the work "
            + "is stuck and why, and what the user can choose: continue it, change the approach, or stop."
    }

    /// The thinking-orb mode for the running calls — the semantic twin of
    /// `activityLabel`, decided from the same tool names, on the same
    /// `isRepeatRound` flag, in the same place, so the orb and the words can
    /// never disagree. A first search (and any page read) wears the reference's
    /// searching globe; a REPEAT search round wears the solver, because the
    /// words have already switched to "digging deeper" and an unchanged globe
    /// makes round two look like round one frozen. Everything else that runs a
    /// tool wears the working orbits; `ask_user` is a wait on the human, not
    /// work, so it keeps the calm thinking ribbon (the wait line is usually
    /// hidden behind the question card there anyway).
    static func orbState(for calls: [ToolInvocation], isRepeatRound: Bool) -> OrbState {
        if let first = calls.first, calls.count == 1 {
            switch first.name {
            case WebSearchTool.toolName:
                return isRepeatRound ? .solving : .searching
            case SocialSearchTool.toolName:
                return .searching
            case "read_page":
                // Reading a page keeps its own wait line ("Reading example.com")
                // on every round, so its orb doesn't flip either.
                return .searching
            case "ask_user":
                return .composing
            default:
                return .working
            }
        }
        // A multi-call round is mixed work; orbits is the honest generic.
        return .working
    }

    /// The query a search call is about to run, tidied for the one-line wait
    /// slot — or nil when the call's arguments haven't arrived yet (the
    /// streaming `toolCallStarted` preview passes an empty input), so the caller
    /// falls back to the generic line. Our search tools name the argument
    /// `query`; Kimi's wire-level builtin names it `search_query`.
    private static func searchQuery(of call: ToolInvocation) -> String? {
        let raw = (call.input["query"] as? String) ?? (call.input["search_query"] as? String)
        guard var q = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
            return nil
        }
        // Collapse internal whitespace so a multi-line query can't blow up the
        // single-line slot. A query wider than the slot is left to the row's own
        // tail truncation.
        q = q.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return q
    }

    /// The text this turn showed, when it qualifies as the answer's lead: the
    /// first tool turn of the answer, a caller that takes a lead, and one short
    /// line. Nil means the text is a pre-tool step and is taken back.
    /// Which of the channel first line and the model's own text came first.
    @MainActor final class AckSlot {
        /// The model has shown text (or the harness sent its activity line).
        var spoke = false
        /// The first line was sent as the round's lead.
        var used = false
        /// That line, until the model is told it was shown.
        var line: String?
    }

    /// The newest user message in the conversation.
    static func lastUserText(_ convo: [AgentMessage]) -> String? {
        for message in convo.reversed() {
            if case .text(let role, let text) = message.kind, role == "user" { return text }
        }
        return nil
    }

    /// One short line saying what the round is about to do, asked from
    /// `service` with reasoning off (`ModelGateway.quick`). Requires a JSON
    /// payload `{"ack": "<sentence>"}` or `{"ack": null}`; any non-compliant
    /// output is dropped so meta-commentary never leaks into the chat.
    static func quickAck(service: AIService, question: String) async -> String? {
        let system = """
        Respond with ONLY a JSON object containing a single key "ack" (no markdown, no extra text):
        - If the user's message clearly needs looking something up or running a task, set "ack" to \
        one short sentence in the user's language saying what you will do next, for example \
        {"ack": "好，我去查一下 Flighty 的导入规则。"}. Do not answer the message and do not guess any result.
        - If it can be answered directly without looking anything up, is a brief acknowledgement \
        (such as "ok", "thanks"), or needs nothing done, return {"ack": null}.
        """
        let text = question
        var out = ""
        do {
            try await ModelGateway.$quick.withValue(true) {
                try await RequestAudit.$purpose.withValue("ack") {
                    for try await chunk in service.stream(
                        system: system,
                        messages: [ChatMessage(role: "user", content: String(text.suffix(2000)))]) {
                        out += chunk
                        if out.count > 400 { break }
                    }
                }
            }
        } catch { return nil }
        return parseQuickAck(out)
    }

    private struct QuickAckPayload: Decodable {
        let ack: String?
    }

    static func parseQuickAck(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            let lines = trimmed.components(separatedBy: .newlines)
            if lines.count >= 3, lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
                trimmed = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard let data = trimmed.data(using: .utf8),
              let payload = try? JSONDecoder().decode(QuickAckPayload.self, from: data),
              let ack = payload.ack else { return nil }
        let line = ack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= maxLeadLength, !line.contains("\n") else { return nil }
        let lowered = line.lowercased()
        if lowered == "skip" || lowered == "null" || lowered == "none" { return nil }
        if (line.hasPrefix("(") && line.hasSuffix(")"))
            || (line.hasPrefix("（") && line.hasSuffix("）")) {
            return nil
        }
        return line
    }

    static func lead(spoken: String, shown: Int, kept: Bool, didTool: Bool,
                     sink: LeadSink?) -> String? {
        guard sink != nil, !kept, !didTool, shown > 0, spoken.count >= shown else { return nil }
        let text = String(spoken.suffix(shown))
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= maxLeadLength, !line.contains("\n") else { return nil }
        return text
    }

    /// A short, human-readable progress label for the running calls, e.g.
    /// "Searching the web…". `isRepeatRound` is true on a second-or-later tool
    /// round, where a search reads as "digging deeper" rather than a fresh start.
    /// Falls back to a generic line for unmapped tools.
    /// What one cloud_machine call is doing, named from its arguments: the site
    /// a browse opens, the site a click lands on, the command a shell runs. On
    /// 2026-11-27 a sign-up showed "Using the cloud browser…" for 22 minutes
    /// across 40 calls, and the rotating mood words in the gaps between them.
    static func cloudActivityLabel(_ input: [String: Any]) -> String? {
        switch input["action"] as? String {
        case "browse":
            guard let raw = input["url"] as? String else { return nil }
            let url = URL(string: raw.contains("://") ? raw : "https://" + raw)
            guard var host = url?.host else { return nil }
            if host.hasPrefix("www.") { host.removeFirst(4) }
            return StatusLine.naming("agent.activity.browser.open", host, else: "agent.activity.browser.read")
        case "fill_form":
            return L(input["submit"] == nil ? "agent.activity.browser.form" : "agent.activity.browser.submit")
        case "click", "select", "back", "key":
            return L("agent.activity.browser.click")
        case "fill", "type":
            return L("agent.activity.browser.type")
        case "page_state", "scroll", "show_element":
            return L("agent.activity.browser.read")
        case "shell":
            return L("agent.activity.browser.shell")
        case "read", "write", "upload", "download", "publish_port", "show_image":
            return L("agent.activity.cloudMachine")
        default:
            return nil
        }
    }

    /// Named from what the calls actually do (tool, site, command, query), not
    /// from the model's own `activity` phrase, which described its intent.
    /// nil when the calls cannot be named more specifically than "working":
    /// the caller then keeps whatever line is already up.
    private func activityLabel(for calls: [ToolInvocation], isRepeatRound: Bool) -> String? {
        // Work leaving this Mac is named whatever runs beside it, so it never
        // reads like a local command.
        let cloud = calls.filter { $0.capability == CloudMachineTool.toolName }
        if !cloud.isEmpty {
            if cloud.count == 1, let label = Self.cloudActivityLabel(cloud[0].input) { return label }
            let browsing = cloud.allSatisfy {
                CloudMachineTool.browserActions.contains($0.input["action"] as? String ?? "")
            }
            return L(browsing ? "agent.activity.cloudBrowser" : "agent.activity.cloudMachine")
        }
        // The model's own sentence about what it is doing comes first.
        if let own = ToolActivityParam.label(in: calls) { return own }
        // Several calls at once: the first one that has a specific line.
        for call in calls {
            if let label = singleActivityLabel(call, isRepeatRound: isRepeatRound) { return label }
        }
        return nil
    }

    private func singleActivityLabel(_ first: ToolInvocation, isRepeatRound: Bool) -> String? {
        do {
            switch first.capability {
            case WebSearchTool.toolName:
                // Name what it's actually looking up once the arguments have
                // landed — the same move `read_page` makes with its host. At
                // `toolCallStarted` they're still streaming, so the generic line
                // stands until the assembled call re-derives this.
                // Fallback only: the model's own sentence normally names the
                // search. The raw keywords never go in the line.
                return L(isRepeatRound ? "agent.activity.refining" : "agent.activity.search")
            case SocialSearchTool.toolName:
                let platform = SocialSearchTool.displayName((first.input["platform"] as? String) ?? "")
                return StatusLine.naming("agent.activity.socialSearchPlain", platform, else: "agent.activity.search")
            case "ask_user": return L("agent.activity.askUser")
            case "read_clipboard": return L("agent.activity.clipboard")
            case "current_datetime": return L("agent.activity.time")
            case "open_url": return L("agent.activity.open")
            case "calculate": return L("agent.activity.calc")
            case "search_history": return L("agent.activity.history")
            case "create_note": return L("input.saving")
            // A grouped call whose `action` has not streamed in yet is named by
            // its group.
            case ReadCalendarTool.toolName, ManageEventTool.toolName, ToolCatalog.calendar.name:
                return L("agent.activity.calendar")
            case ReadRemindersTool.toolName, ManageReminderTool.toolName, ToolCatalog.reminders.name:
                return L("agent.activity.reminders")
            case ReadNotesTool.toolName, EditNoteTool.toolName, ToolCatalog.notes.name:
                return L("agent.activity.notes")
            case MemoryListTool.toolName, MemoryReadTool.toolName, MemoryWriteTool.toolName,
                 MemoryDeleteTool.toolName, ToolCatalog.memory.name:
                return L("agent.activity.memory")
            case CurrentContextTool.toolName: return L("agent.activity.screen")
            case MacControlTool.toolName:
                if let app = (first.input["app"] as? String)?.trimmingCharacters(in: .whitespaces), !app.isEmpty {
                    return StatusLine.naming("agent.activity.macControl", app, else: "agent.activity.macControlPlain")
                }
                return L("agent.activity.macControlPlain")
            case ListFilesTool.toolName, RecentProjectsTool.toolName, ToolCatalog.files.name:
                return L("agent.activity.listFiles")
            case ReadPhotosTool.toolName, ReadMailTool.toolName, DraftMailTool.toolName, ToolCatalog.mail.name:
                return L("agent.activity.readFile")
            case ToolCatalog.clipboard.name: return L("agent.activity.clipboard")
            case LoadToolsTool.toolName:
                // Loading tools is setup: name what the loaded tools will do.
                let asked = (first.input["tools"] as? [String])
                    ?? (first.input["tools"] as? String).map { [$0] } ?? []
                for name in asked where name != LoadToolsTool.toolName {
                    let call = ToolInvocation(id: "", name: name, input: [:])
                    if let label = singleActivityLabel(call, isRepeatRound: isRepeatRound) { return label }
                }
                return nil
            case ClipboardHistoryTool.toolName: return L("agent.activity.clipboardHistory")
            case WeatherTool.toolName: return L("agent.activity.weather")
            case TelegramChannelTool.toolName: return L("agent.activity.telegramChannel")
            case WiFiStatusTool.toolName: return L("agent.activity.wifi")
            case RecentSongsTool.toolName: return L("agent.activity.music")
            case ReadFileTool.toolName, NotchiSourceTool.toolName: return L("agent.activity.readFile")
            case OCRTool.toolName: return L("agent.activity.ocr")
            case RunShellTool.toolName:
                // A short command by itself ("git status"), a longer one unnamed.
                if let raw = first.input["command"] as? String {
                    return StatusLine.naming("agent.activity.runningTool", raw.trimmingCharacters(in: .whitespacesAndNewlines),
                                             else: "agent.activity.command")
                }
                return nil
            case "read_page":
                // Read the host out of the url argument so it reads as an address
                // ("Reading tmtpost.com"); fall back to the generic line if absent.
                if let raw = first.input["url"] as? String,
                   var host = URL(string: raw)?.host {
                    if host.hasPrefix("www.") { host.removeFirst(4) }
                    return StatusLine.naming("agent.activity.readingPage", host, else: "agent.activity.readingPagePlain")
                }
                return nil
            default:
                // An unmapped tool still gets NAMED rather than hiding behind a
                // bare "Working…" — the weakest wait line in the app. The raw id
                // is prettified just enough to read as words ("fetch_weather" →
                // "fetch weather").
                let pretty = first.name
                    .trimmingCharacters(in: CharacterSet(charactersIn: "$"))
                    .replacingOccurrences(of: "_", with: " ")
                    .replacingOccurrences(of: "-", with: " ")
                if !pretty.isEmpty {
                    return StatusLine.naming("agent.activity.runningTool", pretty, else: "agent.activity.working")
                }
            }
        }
        return nil
    }
}

/// Whether a question's answer is likely to have moved since training — the
/// gate for `AgentHarness.forceSearchOnChangingFacts`. Conservative on purpose:
/// a translation, a how-to, or "what is a monad" must stay a direct answer.
/// Recency words ("目前", "latest") or a moving domain (price, version, who
/// holds a role) trip it; clipboard / clock / settings / capture do not.
enum ChangingFactSearch {
    static func needsLiveWeb(_ question: String) -> Bool {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }
        let folded = q.lowercased()
        if matches(folded, Self.notWeb) { return false }
        if matches(folded, Self.languageWork), !matches(folded, Self.domain) {
            return false
        }
        if matches(folded, Self.strongRecency) { return true }
        if matches(folded, Self.domain) { return true }
        return false
    }

    private static func matches(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }

    private static let notWeb = [
        "clipboard", "copied", "paste", "剪贴板", "剪貼簿", "我复制", "我複製", "粘贴的", "貼上的",
        "what time is it", "what's the time", "current time", "current date",
        "what day is it", "what date is it",
        "几点了", "幾點了", "现在几点", "現在幾點", "现在的时间", "現在的時間",
        "星期几", "星期幾", "几号了", "幾號了",
        "remind me", "提醒", "记一下", "記一下", "note this", "create a note",
        "shortcut", "hotkey", "settings", "偏好", "设置里", "設定裡",
        "open this url", "打开这个链接", "打開這個連結",
    ]

    private static let strongRecency = [
        "latest", "newest", "currently", "right now", "as of",
        "this year", "this week", "this month", "this quarter",
        "today", "breaking",
        "最新", "目前", "今年", "今天", "本周", "本週", "本月", "本季",
        "此刻", "实时", "實時", "在售", "现任", "現任",
    ]

    private static let domain = [
        "stock price", "share price", "exchange rate", "weather", "forecast",
        "score", "ranking", "standings", "earnings", "revenue", "ceo of",
        "president", "prime minister", "on sale", "release notes",
        "股价", "股價", "汇率", "匯率", "金价", "金價", "油价", "油價",
        "收盘", "收盤", "指数", "指數", "天气", "天氣", "气温", "氣溫",
        "比分", "排名", "财报", "財報", "财季", "財季", "营收", "營收",
        "发布会", "發布會", "新闻", "新聞", "售价", "售價", "定价", "定價",
        "总统", "總統", "首相", "上证", "上證", "比特币", "比特幣",
        "version of", "headline", "wwdc",
    ]

    private static let languageWork = [
        "translate", "translating", "rewrite", "reword", "rephrase", "paraphrase",
        "proofread", "翻译", "翻譯", "译成", "譯成", "改写", "改寫", "润色", "潤色",
        "校对", "校對",
    ]
}

/// A model's reasoning, when it leaks into the answer as `<think>…</think>`.
/// Only the text outside the tags is the answer: a stray `</think>` means
/// everything before it was reasoning, and an unclosed `<think>` hides what
/// follows until it closes.
enum ReasoningTags {
    static func visible(_ text: String) -> String {
        guard text.contains("think>") else { return text }
        var rest = text
        if let close = rest.range(of: "</think>", options: .backwards),
           rest[..<close.lowerBound].range(of: "<think>") == nil {
            rest = String(rest[close.upperBound...])
        }
        var out = ""
        while let open = rest.range(of: "<think>") {
            out += rest[..<open.lowerBound]
            guard let close = rest.range(of: "</think>", range: open.upperBound..<rest.endIndex) else {
                return out.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            rest = String(rest[close.upperBound...])
        }
        out += rest
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Strips tool-call DSL markup that some models occasionally leak into their
/// *text* output instead of returning a structured tool_call. The tell-tale is a
/// `<|…|>` opener (e.g. MiniMax's `<|DSML|tool_calls>` / `<|DSML|invoke name=…>`);
/// normal answer prose never contains the `<` + pipe sequence, so it's a safe
/// sentinel. GLM also writes `<tool_call>name<arg_key>…`, the second opener.
/// The pipe comes in two flavors: the ASCII `|` (U+007C) and the **fullwidth**
/// `｜` (U+FF5C). Chinese-trained tokenizers (MiniMax, DeepSeek, GLM, Kimi, Qwen)
/// emit their special control tokens with the fullwidth bar — the real leaked
/// token is `<｜tool▁calls｜>`, not `<|...|>` — so both must be treated as the
/// opener, or the markup sails straight through.
///
/// Stateful because text streams in token by token: an opener can be split across
/// chunks (`<`, then `|DS`…). Once an opener is seen, *everything* from it onward
/// in the turn is swallowed — the whole leaked tool-call block (tags plus the
/// query text nested inside) is junk to the user, and a well-behaved turn won't
/// resume prose after starting one. A lone trailing `<` is held back until the
/// next chunk (or `flush`) disambiguates whether it began an opener.
///
/// Swallowed is not the same as discarded: the markup is *kept* (`captured`) so
/// the harness can reconstruct the tool call the model was really asking for —
/// see `recoveredCalls`. Hiding the soup from the user is right; losing the call
/// inside it is what turned a leaked turn into a blank answer.
struct ToolMarkupFilter {
    private var suppressing = false   // saw an opener — swallow the rest of the turn
    /// Text from a `<` whose meaning is still open: the bare `<`, or a prefix
    /// of `<tool_call>`. Released as ordinary text once it can no longer be one.
    private var held = ""
    /// Everything swallowed from the opener onward, verbatim, for `recoveredCalls`.
    private var captured = ""

    /// The opener's second character: the ASCII vertical bar or its fullwidth
    /// twin. Matching both is what makes the filter catch the Chinese-tokenizer
    /// markup (`<｜…｜>`) and not just the half-width `<|…|>`.
    private static func isPipe(_ c: Character) -> Bool { c == "|" || c == "\u{FF5C}" }

    /// GLM's other spelling: `<tool_call>name<arg_key>…</arg_key><arg_value>…`.
    private static let tagOpener = "<tool_call>"

    /// Feed one streamed chunk; returns the portion safe to show the user.
    mutating func feed(_ piece: String) -> String {
        if suppressing { captured += piece; return "" }
        var out = ""
        var rest = Substring(piece)
        while let c = rest.first {
            if held.isEmpty {
                guard let lt = rest.firstIndex(of: "<") else { out += rest; break }
                out += rest[..<lt]
                held = "<"
                rest = rest[rest.index(after: lt)...]
                continue
            }
            if held == "<", Self.isPipe(c) {            // `<|` → leak begins
                suppressing = true
                captured += held + rest
                held = ""
                return out
            }
            let next = held + String(c)
            if Self.tagOpener.hasPrefix(next) {
                rest = rest.dropFirst()
                if next == Self.tagOpener {             // `<tool_call>` → leak begins
                    suppressing = true
                    captured += next + rest
                    held = ""
                    return out
                }
                held = next
                continue
            }
            out += held                                 // a `<` that opened nothing
            held = ""
        }
        return out
    }

    /// Stream ended: release held text (it never became an opener).
    mutating func flush() -> String? {
        defer { held = "" }
        return held.isEmpty ? nil : held
    }

    /// The tool calls hiding inside the markup this turn swallowed, decoded into
    /// real invocations. Empty when nothing leaked, when the block was cut off
    /// mid-JSON, or when it named nothing `isKnownTool` recognizes — a call the
    /// registry can't run is never guessed into existence.
    func recoveredCalls(isKnownTool: (String) -> Bool) -> [(name: String, input: [String: Any])] {
        LeakedToolCall.parse(captured, isKnownTool: isKnownTool)
    }
}

/// Parameters a provider left inside another parameter's string as DSML
/// markup. On 2026-12-01 a DeepSeek call to cloud_machine arrived with
/// action = `shell">` + `<｜｜DSML｜｜ parameter name="command" string="true">cd …`
/// and no `command`; the tool read the action as invalid and ran page_state.
/// Each marker's text becomes its own parameter, unless the call already has
/// a non-empty value for that name, and the value that held them keeps only
/// the text before the first marker.
enum LeakedParameters {
    private static let marker = try? NSRegularExpression(
        pattern: #"<[|\x{FF5C}]+[^>]*?parameter\s+name="([^"]+)"([^>]*)>"#)
    private static let closing = try? NSRegularExpression(pattern: #"</?[|\x{FF5C}]"#)

    static func split(_ input: [String: Any]) -> [String: Any] {
        guard let marker else { return input }
        var out = input
        for (key, value) in input {
            guard let text = value as? String, text.contains("parameter") else { continue }
            let ns = text as NSString
            let matches = marker.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard let first = matches.first else { continue }
            var head = ns.substring(to: first.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
            while head.hasSuffix(">") || head.hasSuffix("\"") { head.removeLast() }
            out[key] = head
            for (index, match) in matches.enumerated() {
                let name = ns.substring(with: match.range(at: 1))
                let attributes = ns.substring(with: match.range(at: 2))
                let start = match.range.location + match.range.length
                let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
                var raw = ns.substring(with: NSRange(location: start, length: end - start))
                if let close = closing?.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                    raw = (raw as NSString).substring(to: close.range.location)
                }
                raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let existing = out[name] as? String, !existing.isEmpty { continue }
                if out[name] != nil, !(out[name] is String) { continue }
                // `string="false"` marks a JSON value (a number, a bool).
                if attributes.contains("string=\"false\""),
                   let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]) {
                    out[name] = parsed
                } else {
                    out[name] = raw
                }
            }
        }
        return out
    }
}

/// Reads a leaked tool-call block back into the call the model meant to make.
///
/// The wire shape varies by vendor, but the leak always reduces to the same two
/// things sitting in the text: the tool's **name** and its **arguments JSON**,
/// separated by the model's own control tokens. DeepSeek's is
///
///     <｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜>web_search
///     ```json
///     {"query": "…"}
///     ```<｜tool▁call▁end｜><｜tool▁calls▁end｜>
///
/// so rather than pattern-match one vendor's token spelling, we drop every
/// `<｜…｜>` marker, walk the remaining text for balanced JSON objects, and take
/// the nearest preceding word that the registry actually knows as the tool name.
/// That skips the scaffolding words (`function`, the ```` ```json ```` fence) for
/// free and — because an unknown name is never accepted — cannot invent a call
/// out of prose that merely contains braces.
private enum LeakedToolCall {
    static func parse(_ markup: String,
                      isKnownTool: (String) -> Bool) -> [(name: String, input: [String: Any])] {
        guard !markup.isEmpty else { return [] }
        if markup.contains("<arg_key>") || markup.hasPrefix("<tool_call>") {
            return parseTagged(markup, isKnownTool: isKnownTool)
        }
        let payload = strippingMarkers(markup)
        var out: [(name: String, input: [String: Any])] = []
        var cursor = payload.startIndex
        while let object = nextObject(in: payload, from: cursor) {
            let preceding = payload[cursor..<object.start]
            cursor = object.end
            guard let name = lastKnownName(in: preceding, isKnownTool: isKnownTool),
                  let data = String(payload[object.start..<object.end]).data(using: .utf8),
                  let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            out.append((name: name, input: input))
        }
        return out
    }

    private static func isPipe(_ c: Character) -> Bool { c == "|" || c == "\u{FF5C}" }

    /// GLM's tagged form: `<tool_call>name<arg_key>k</arg_key><arg_value>v</arg_value>…</tool_call>`.
    /// A value that parses as JSON (a number, a bool, an object) keeps that type;
    /// anything else is a string. A block cut off before `</tool_call>` is dropped.
    private static func parseTagged(_ markup: String,
                                    isKnownTool: (String) -> Bool) -> [(name: String, input: [String: Any])] {
        guard let pair = try? NSRegularExpression(
            pattern: #"<arg_key>(.*?)</arg_key>\s*<arg_value>(.*?)</arg_value>"#,
            options: [.dotMatchesLineSeparators]) else { return [] }
        var out: [(name: String, input: [String: Any])] = []
        for block in markup.components(separatedBy: "<tool_call>").dropFirst() {
            guard let close = block.range(of: "</tool_call>") else { continue }
            let body = String(block[..<close.lowerBound])
            let name = String(body.prefix { $0 != "<" }).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isKnownTool(name) else { continue }
            var input: [String: Any] = [:]
            for m in pair.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                guard let k = Range(m.range(at: 1), in: body), let v = Range(m.range(at: 2), in: body) else { continue }
                let raw = String(body[v])
                input[String(body[k]).trimmingCharacters(in: .whitespaces)] =
                    (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]))
                    .flatMap { $0 is String ? nil : $0 } ?? raw
            }
            out.append((name: name, input: input))
        }
        return out
    }

    /// Drop every `<｜…｜>` control marker, leaving a space in its place so the
    /// words on either side can't glue into one token. An unterminated marker means
    /// the block was cut off — everything after it is markup, so stop there.
    private static func strippingMarkers(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "<" {
                let after = s.index(after: i)
                if after < s.endIndex, isPipe(s[after]) {
                    guard let close = s[after...].firstIndex(of: ">") else { break }
                    out.append(" ")
                    i = s.index(after: close)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    /// The next balanced `{…}` at or after `from`, honoring quoted strings and
    /// escapes so a brace inside an argument value can't close the object early.
    /// `nil` when there is none, or when one opens and never closes (a truncated
    /// leak — running it on half its arguments is worse than not running it).
    private static func nextObject(in s: String,
                                   from: String.Index) -> (start: String.Index, end: String.Index)? {
        var i = from
        while i < s.endIndex, s[i] != "{" { i = s.index(after: i) }
        guard i < s.endIndex else { return nil }
        let start = i
        var depth = 0
        var inString = false
        var escaped = false
        while i < s.endIndex {
            let c = s[i]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case "{":  depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 { return (start, s.index(after: i)) }
                default:   break
                }
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// The last word before the arguments that names a tool the registry has.
    /// Scanning backwards is what makes the scaffolding harmless: in
    /// `function … web_search … json {`, `json` is tried first, rejected,
    /// and the real name is the next one back.
    private static func lastKnownName(in text: Substring,
                                      isKnownTool: (String) -> Bool) -> String? {
        var tokens: [String] = []
        var current = ""
        for ch in text {
            if ch == "$" || ch == "_" || ch == "-" || ch == "." || ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens.reversed().first(where: isKnownTool)
    }
}

/// Sites where a cloud browser run stopped at a check only a person can pass
/// (`CloudBrowserCDP.handOffMarker`). Each run starts a new browser session,
/// so the stop note reaches only the run that hit it. On 2026-12-09 ola.cv's
/// checkout stopped three background tasks in four minutes at the same hCaptcha
/// box (10:27, 10:29, 10:31); the main thread started the second and third
/// after reading the first one's report. A later run that touches the same
/// site gets the earlier stop as a fact and decides itself whether to go on.
final class UserOnlyChecks: @unchecked Sendable {
    static let shared = UserOnlyChecks()
    private struct Stop { let check: String; let url: String; let at: Date; var runs: Int }
    private var stops: [String: Stop] = [:]
    private let lock = NSLock()
    /// Earlier than this, a stop is not reported.
    private static let keep: TimeInterval = 12 * 3600

    /// Records the stop a cloud_machine result describes; returns its host.
    @discardableResult
    func record(_ result: String) -> String? {
        let url = Self.firstMatch(#"Give the user (https?://\S+?) to open"#, in: result)
            ?? Self.urls(in: result).first
        guard let url, let host = Self.host(url) else { return nil }
        let check = Self.firstMatch(#"has an? (.+?) check, which"#, in: result) ?? "bot check"
        lock.lock(); defer { lock.unlock() }
        let runs = (stops[host].map { Date().timeIntervalSince($0.at) < Self.keep ? $0.runs : 0 } ?? 0) + 1
        stops[host] = Stop(check: check, url: url, at: Date(), runs: runs)
        return host
    }

    /// A fact line for the first recorded host these results mention that this
    /// run has not been told about yet; nil if none.
    func fact(for results: String, skipping noted: inout Set<String>) -> String? {
        guard !results.isEmpty else { return nil }
        let hosts = Set(Self.urls(in: results).compactMap(Self.host))
        lock.lock(); defer { lock.unlock() }
        for host in hosts.sorted() where !noted.contains(host) {
            guard let stop = stops[host], Date().timeIntervalSince(stop.at) < Self.keep else { continue }
            noted.insert(host)
            let time = stop.at.formatted(date: .omitted, time: .shortened)
            let times = stop.runs == 1 ? "a cloud browser run" : "\(stop.runs) cloud browser runs"
            return "\n\n[Fact, not from the user: \(times) on \(host) stopped at a \(stop.check) the cloud browser "
                + "cannot pass, the last at \(time) on \(stop.url). Every run opens a new browser session in front of the "
                + "same check. The step behind it is the user's: they open that site in their own browser.]"
        }
        return nil
    }

    private static func urls(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"https?://[^\s)\]>"'`]+"#) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    private static func host(_ url: String) -> String? {
        guard var host = URL(string: url)?.host?.lowercased() else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
