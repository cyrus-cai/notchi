import Foundation
import AppKit
import Carbon.HIToolbox

// MARK: - Built-in agent tools
//
// The deliberately small tool surface: read what the user already copied, tell
// the time, do exact arithmetic, search the user's own Notch archive, ask the
// user a clarifying question, run a web search, read a web page's text, manage
// this app's own preferences, file a note or a reminder, start or stop an Ask
// loop, and run a shell command. Those last five are the only write surfaces.
// Settings that touch keys, endpoints, instructions or shell access, and loops
// faster than hourly, ask first; other settings and loops apply directly. Notes
// and reminders are written directly, the same way a typed `:` capture is;
// `run_shell` runs directly except for the commands `ShellRisk` flags, which ask
// first. Clicking and typing in other apps' windows is `mac_control`
// (MacControl.swift), through Accessibility.
//
// The model sees them through `ToolCatalog`: tools about one thing are grouped
// under one name, and the rarely needed ones wait behind `load_tools`. Growing
// the surface is a matter of adding a
// `NotchTool` and registering it (see `ToolRegistry.standard(for:)`, or — for a
// tool that needs the live model, like `search_history` / `ask_user` /
// `manage_app_settings` — the per-round append in `NotchModel.submit`).

/// How far a moment is from now, worked out here so the model does not have
/// to: "in 2 d 1 h", "3 h 5 min ago".
enum TimeLeft {
    static func phrase(to date: Date, from now: Date = Date()) -> String {
        let minutes = Int((abs(date.timeIntervalSince(now)) / 60).rounded())
        guard minutes > 0 else { return "now" }
        let (d, h, m) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        var parts: [String] = []
        if d > 0 { parts.append("\(d) d") }
        if h > 0 { parts.append("\(h) h") }
        if d == 0, m > 0 { parts.append("\(m) min") }
        let span = parts.joined(separator: " ")
        return date > now ? "in \(span)" : "\(span) ago"
    }
}

/// Current local date and time. The notch assistant has no clock of its own
/// (the model's knowledge has a cutoff), so any "what day is it / how long until
/// …" question needs this. With a `moment`, also
/// converts that moment to the user's clock and says how far off it is.
struct DateTimeTool: NotchTool {
    let name = "current_datetime"
    let description = """
    Returns the user's current local date, time, and timezone. Call for the clock \
    or a relative time ("how long until X"). With `moment`, also returns that \
    moment on the user's clock and how long until it: use it for a deadline, above \
    all one given on another place's clock ("Dec 24, 23:59 PT"). Today's date is \
    already in the system prompt — do not call this just to learn the date.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "moment": ["type": "string", "description": "A date and time, YYYY-MM-DDTHH:MM, on the clock of `time_zone`."],
            "time_zone": ["type": "string", "description": "IANA zone `moment` is written in, e.g. America/Los_Angeles. Omit for the user's own."],
        ],
    ]

    /// `moment` on the user's clock, with the time left.
    static func describe(moment raw: String, zone name: String?, now: Date) -> String {
        var zone = TimeZone.current
        if let name, !name.isEmpty {
            guard let named = TimeZone(identifier: name) else {
                return "Error: time_zone \"\(name)\" is not an IANA time zone such as America/Los_Angeles."
            }
            zone = named
        }
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let date = f.date(from: String(raw.replacingOccurrences(of: " ", with: "T").prefix(16))) else {
            return "Error: moment must be YYYY-MM-DDTHH:MM."
        }
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd EEE HH:mm"
        return "\(raw) (\(zone.identifier)) is \(f.string(from: date)) on the user's clock, \(TimeLeft.phrase(to: date, from: now))."
    }

    func execute(_ input: [String: Any]) async throws -> String {
        let now = Date()
        let clock = Self.clock(now)
        guard let raw = (input["moment"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return clock }
        let zone = (input["time_zone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Now: \(clock)\n" + Self.describe(moment: raw, zone: zone, now: now)
    }

    private static func clock(_ now: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = .full
        fmt.timeStyle = .long
        // Render in the user's chosen interface language so the model reads a date
        // string in the same language it's answering in.
        switch Localization.shared.language.resolved {
        case .en:     fmt.locale = Foundation.Locale(identifier: "en_US")
        case .zhHans: fmt.locale = Foundation.Locale(identifier: "zh_Hans")
        case .zhHant: fmt.locale = Foundation.Locale(identifier: "zh_Hant")
        case .ja:     fmt.locale = Foundation.Locale(identifier: "ja_JP")
        case .ko:     fmt.locale = Foundation.Locale(identifier: "ko_KR")
        case .fr:     fmt.locale = Foundation.Locale(identifier: "fr_FR")
        case .es:     fmt.locale = Foundation.Locale(identifier: "es_ES")
        }
        let tz = TimeZone.current
        return "\(fmt.string(from: now)) (timezone \(tz.identifier), UTC offset \(tz.secondsFromGMT() / 3600))"
    }
}

/// Read the system clipboard. This is how the *model* gets at what the user
/// copied ("summarize this", "what I copied") — explicit, on-demand access on
/// any turn, with no client-side injection heuristic. Returns text or
/// a short "nothing usable" note; never the raw pasteboard object.
struct ReadClipboardTool: NotchTool {
    let name = "read_clipboard"
    let description = """
    Returns the current clipboard text. Call when the user refers to "this", \
    "what I copied", or content that is not already in the conversation.
    """
    let schema: [String: Any] = ["type": "object", "properties": [:]]

    /// Cap the returned text so a giant clipboard can't blow up the next turn's
    /// context. Mirrors the 1500-char gate the heuristic path uses, with headroom.
    private static let maxChars = 4000

    func execute(_ input: [String: Any]) async throws -> String {
        // NSPasteboard must be read on the main thread.
        let text: String? = await MainActor.run {
            NSPasteboard.general.string(forType: .string)
        }
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return "The clipboard is empty or holds no readable text."
        }
        return raw.count > Self.maxChars
            ? String(raw.prefix(Self.maxChars)) + "\n…(clipboard truncated)"
            : raw
    }
}

/// Open a URL in the user's default browser. A visible, side-effecting action —
/// a window jumps in front of whatever the user was doing — so it is gated on
/// *intent*, not on usefulness: the description below (reinforced by the persona
/// in `notchSystemPrompt`) forbids calling it for any research purpose. Looking
/// something up is what `read_page` and the search tools are for; this tool
/// exists only to carry out an explicit "open / visit / take me to that page".
/// The scheme is validated to http/https so the model can't open arbitrary
/// `file://`, `x-apple-…`, or app-scheme URLs.
struct OpenURLTool: NotchTool {
    let name = "open_url"
    let description = """
    Opens a http(s) URL in the user's browser. Call ONLY when this message \
    explicitly asks to open, visit, launch, or go to a page. Never for research \
    or to show a source — write a Markdown link instead.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "url": ["type": "string", "description": "The full http(s) URL to open. Only when the user explicitly asked for it to be opened."]
        ],
        "required": ["url"]
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        guard let s = input["url"] as? String,
              let url = URL(string: s),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Error: not a valid http(s) URL."
        }
        // The link pre-check (`LinkGate`) applies to the agent's opens too. A
        // flagged address is not opened here; the agent hands it over as a link,
        // and the click on that link is what asks the user.
        if await LinkGate.shared.warns(url) {
            return "Not opened: the link pre-check flagged \(url.absoluteString) as possibly unsafe. Give it to the user as a Markdown link and say it was flagged."
        }
        let ok = await MainActor.run { NSWorkspace.shared.open(url) }
        return ok ? "Opened \(url.absoluteString)." : "Couldn't open \(url.absoluteString)."
    }
}

/// A line of an answer that hands over pages and says nothing else: a bare
/// URL, `<url>`, or `[label](url)` — or several of those separated by ` · `,
/// ` | `, ` / `, `、` or a comma — optionally after a short lead-in such as
/// `官网：`. The answer draws such a line as cards when its pages are trusted
/// (`LinkCardSplitter`); the harness checks the pages of the ones the model
/// wrote (`AgentHarness.run`).
enum LinkLine {
    /// The page a line hands over, and the link text when it had some.
    /// Trailing sentence punctuation is dropped.
    static func parse(_ line: String) -> (URL, String?)? {
        if let hit = bare(line) { return hit }
        guard let rest = droppingLeadIn(line) else { return nil }
        return bare(rest)
    }

    /// Every page a line hands over when it holds nothing but links, in order.
    static func parseAll(_ line: String) -> [(URL, String?)]? {
        if let one = parse(line) { return [one] }
        let pieces = split(droppingLeadIn(line) ?? line)
        guard pieces.count > 1 else { return nil }
        var out: [(URL, String?)] = []
        for piece in pieces {
            guard let hit = bare(piece) else { return nil }
            out.append(hit)
        }
        return out
    }

    /// A line whose last sentence is followed by links on the same line —
    /// `…打折。 [规定](url) · [对比](url)` — cut into the text up to that
    /// sentence's end and the pages after it. `nil` when the line does not end
    /// that way.
    static func splitTrailing(_ line: String) -> (text: String, links: [(URL, String?)])? {
        guard line.contains("http") else { return nil }
        for i in line.indices where endsSentence(line, at: i) {
            let tail = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            guard !tail.isEmpty, let links = parseAll(tail) else { continue }
            return (String(line[...i]), links)
        }
        return nil
    }

    /// The text of a line still being written, without a link group that may be
    /// growing after its last sentence. `nil` when the line has no such tail.
    static func headBeforeGrowingLinks(_ line: String) -> String? {
        for i in line.indices where endsSentence(line, at: i) {
            let tail = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            guard !tail.isEmpty, parseAll(tail) != nil || couldBecome(tail) else { continue }
            return String(line[...i])
        }
        return nil
    }

    private static let sentenceEnds: Set<Character> = ["。", "！", "？", "；", ".", "!", "?", ";"]

    /// Whether the character at `i` ends a sentence. The `!` of an image,
    /// `![alt](url)`, does not.
    private static func endsSentence(_ line: String, at i: String.Index) -> Bool {
        guard sentenceEnds.contains(line[i]) else { return false }
        if line[i] == "!", line[line.index(after: i)...].hasPrefix("[") { return false }
        return true
    }

    /// Whether a line still being written could end up as a link line.
    static func couldBecome(_ line: String) -> Bool {
        if couldBecomeBare(line) { return true }
        let leadIn = droppingLeadIn(line)
        var body = leadIn ?? line
        if body.isEmpty { return leadIn != nil }
        // A separator typed before the next link.
        while let last = body.last, "·|/、，,".contains(last) || last == " " { body.removeLast() }
        let pieces = split(body)
        guard pieces.count > 1 || leadIn != nil || body != line else { return false }
        for piece in pieces.dropLast() where bare(piece) == nil { return false }
        let last = pieces.last ?? ""
        return bare(last) != nil || couldBecomeBare(last)
    }

    private static let separators = [" · ", " | ", " / ", "、", "，", ", "]

    private static func split(_ body: String) -> [String] {
        var pieces = [body]
        for separator in separators {
            pieces = pieces.flatMap { $0.components(separatedBy: separator) }
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The pages an answer's link lines hand over, in order, outside code
    /// blocks, each page once.
    static func urls(in text: String) -> [URL] {
        var out: [URL] = []
        var keys = Set<String>()
        var inFence = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            guard !inFence,
                  let links = parseAll(trimmed) ?? splitTrailing(trimmed)?.links else { continue }
            for (url, _) in links where keys.insert(key(url)).inserted {
                out.append(url)
            }
        }
        return out
    }

    /// Extracts any allowed `x-apple.systempreferences:` URLs appearing anywhere
    /// on `line` (bare, backtick-wrapped, parenthesized, or markdown-linked) so
    /// raw System Settings URIs never leak as ugly unclickable text in a bubble.
    static func extractSystemSettings(_ line: String) -> (text: String?, links: [(URL, String?)])? {
        guard line.localizedCaseInsensitiveContains("x-apple.systempreferences:") else { return nil }
        // Match markdown `[label](x-apple.systempreferences:...)` first, then bare URIs.
        let pattern = #"\[([^\]]+)\]\(\s*(x-apple\.systempreferences:[^\s\)<>`"]+)\s*\)|[`<(（]?(x-apple\.systempreferences:[^\s\)<>`"，。；：！？]+)[`>)）]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = line as NSString
        let matches = regex.matches(in: line, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var links: [(URL, String?)] = []
        var keptRanges: [NSRange] = []
        for match in matches {
            let isMarkdown = match.range(at: 2).location != NSNotFound
            let urlRange = isMarkdown ? match.range(at: 2) : match.range(at: 3)
            var rawURL = ns.substring(with: urlRange)
            while let last = rawURL.last, ".,;:!?。，；：！？、".contains(last) { rawURL.removeLast() }
            guard let url = URL(string: rawURL), SystemSettingsLink.isAllowed(url) else { continue }
            let label: String? = isMarkdown ? ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces) : nil
            links.append((url, label?.isEmpty == false ? label : nil))
            keptRanges.append(match.range)
        }
        guard !links.isEmpty else { return nil }

        var cleaned = line
        for range in keptRanges.reversed() {
            if let swiftRange = Range(range, in: cleaned) {
                cleaned.removeSubrange(swiftRange)
            }
        }
        cleaned = cleaned
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Drop dangling lead-in colon left behind when a line was e.g. "也可以直接点这个跳转：<uri>".
        while let last = cleaned.last, ":：".contains(last) {
            cleaned.removeLast()
            cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        }
        return (cleaned.isEmpty ? nil : cleaned, links)
    }

    /// The same page written two ways (`https://obsidian.md` and
    /// `https://www.obsidian.md/`) has one key.
    static func key(_ url: URL) -> String {
        if SystemSettingsLink.isAllowed(url) {
            return url.absoluteString.lowercased()
        }
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return host(url) + path + (url.query.map { "?" + $0 } ?? "")
    }

    static func host(_ url: URL) -> String {
        normalizedHost(url.host ?? "")
    }

    static func normalizedHost(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    private static func bare(_ line: String) -> (URL, String?)? {
        if let leaked = leakedCall(line) { return (leaked, nil) }
        var s = line
        for (open, close) in [("**", "**"), ("`", "`"), ("<", ">")] {
            if s.hasPrefix(open), s.hasSuffix(close), s.count > open.count + close.count {
                s = String(s.dropFirst(open.count).dropLast(close.count))
            }
        }
        var label: String? = nil
        if s.hasPrefix("["), s.hasSuffix(")"),
           let mid = s.range(of: "](") {
            let text = String(s[s.index(after: s.startIndex)..<mid.lowerBound])
            guard !text.contains("]") else { return nil }
            label = text.trimmingCharacters(in: .whitespaces)
            s = String(s[mid.upperBound..<s.index(before: s.endIndex)])
        }
        while let last = s.last, ".,;:!?。，；：！？、".contains(last) { s.removeLast() }
        guard !s.isEmpty, !s.contains(where: \.isWhitespace),
              let url = URL(string: s),
              let scheme = url.scheme?.lowercased()
        else { return nil }
        if SystemSettingsLink.isAllowed(url) {
            return (url, label?.isEmpty == false ? label : nil)
        }
        guard (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty
        else { return nil }
        return (url, label?.isEmpty == false ? label : nil)
    }

    /// `share_link` written out as text instead of called — `share_link(url)`,
    /// `[share_link](url)`, `[[share_link](url)]`, `share_link({"url": …})` —
    /// read as the page it names.
    private static func leakedCall(_ line: String) -> URL? {
        guard namesShareLink(line),
              let range = line.range(of: #"https?://[^\s"'<>()\[\]{}]+"#, options: .regularExpression)
        else { return nil }
        var s = String(line[range])
        while let last = s.last, ".,;:!?。，；：！？、".contains(last) { s.removeLast() }
        return URL(string: s)
    }

    /// Whether a line opens with the tool's name, in any spelling
    /// (`share_link`, `share link`, `Share-Link`), after any brackets.
    private static func namesShareLink(_ line: String) -> Bool {
        let head = line.lowercased().drop(while: { "[({<`*".contains($0) })
        return ["share_link", "share link", "share-link", "sharelink"].contains { head.hasPrefix($0) }
    }

    /// A placeholder the model wrote where the card goes instead of calling
    /// `share_link` — `[[share link]]`, `[share_link]`, `share_link()` — which
    /// names no page. The answer drops the line.
    static func isCardStub(_ line: String) -> Bool {
        guard namesShareLink(line) else { return false }
        let letters = line.lowercased().filter { !"[](){}<>`*_- ".contains($0) }
        return letters == "sharelink"
    }

    private static func couldBecomeBare(_ line: String) -> Bool {
        if line.lowercased().hasPrefix("share_link")
            || (line.first.map { "[({<`".contains($0) } == true && namesShareLink(line)) { return true }
        var s = line
        for opener in ["**", "`", "<"] where s.hasPrefix(opener) { s = String(s.dropFirst(opener.count)) }
        guard !s.isEmpty else { return false }
        if s.hasPrefix("[") {
            // `[label` or `[label](partial-url`, not yet closed.
            guard let close = s.firstIndex(of: "]") else { return !s.contains("\n") }
            let after = s[s.index(after: close)...]
            return after.isEmpty || (after.hasPrefix("(") && !after.contains(where: \.isWhitespace))
        }
        guard !s.contains(where: \.isWhitespace) else { return false }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("x-apple.systempreferences:") { return true }
        if lower.count >= 6, "x-apple.systempreferences:".hasPrefix(lower) { return true }
        return lower.count >= 4 && ("https://".hasPrefix(lower) || "http://".hasPrefix(lower))
    }

    /// The line after a short lead-in ending in a colon (`官网：`, `Website:`),
    /// or `nil` when the line has none. The colon in `https:` is the URL's own.
    private static func droppingLeadIn(_ line: String) -> String? {
        guard let colon = line.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return nil }
        let head = line[..<colon].trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, head.count <= 12,
              !head.contains(where: { "[(<`/".contains($0) }),
              !head.lowercased().hasSuffix("http"), !head.lowercased().hasSuffix("https")
        else { return nil }
        return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
}

/// Checks the pages an answer hands over on lines of their own before they
/// are drawn as cards. The model writes the page's URL on a line by itself
/// after its reply (`notchSystemPromptLinkLine`); a page that does not open is
/// dropped, so a made-up address never reaches the user.
enum LinkCheck {
    /// Pages one answer may hand over.
    static let maxPerAnswer = LinkCardSplitter.maxCards

    struct Refused: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// The pages among `urls` that open, in their order.
    static func opened(_ urls: [URL]) async -> [URL] {
        let checked = await withTaskGroup(of: (Int, Bool).self) { group -> [Int: Bool] in
            for (i, url) in urls.enumerated() {
                group.addTask { (i, (try? await check(url)) != nil) }
            }
            var out: [Int: Bool] = [:]
            for await (i, ok) in group { out[i] = ok }
            return out
        }
        return urls.enumerated().filter { checked[$0.offset] == true }.map(\.element)
    }

    /// The Wikipedia article among a search's results that is about the one
    /// named thing the question asks about, for a reply that handed over no
    /// page itself. "dario 的背景" → "Dario Amodei"; "苏北人民医院在哪里" →
    /// "苏北人民医院". Taken only when the article names a proper noun: a
    /// Chinese or Japanese title of three characters or more that the question
    /// contains, or a title of two or more capitalised words one of which the
    /// question uses. A one-word English title ("Laptop") is a topic, not a
    /// name, and is passed over.
    static func wikipediaArticle(about question: String, in sources: [WebSource]) -> URL? {
        let asked = question.lowercased()
        let words = Set(asked.split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 && $0.allSatisfy(\.isASCII) })
        for source in sources {
            guard let url = URL(string: source.url),
                  url.host?.lowercased().hasSuffix("wikipedia.org") == true,
                  url.pathComponents.count == 3
            else { continue }
            let title = url.lastPathComponent.replacingOccurrences(of: "_", with: " ")
            guard !title.contains(":"),
                  !title.lowercased().contains("disambiguation")
            else { continue }
            let name = title.components(separatedBy: " (").first ?? title
            let isCJK = name.unicodeScalars.contains {
                (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
            }
            if isCJK {
                if name.count >= 3, asked.contains(name.lowercased()) { return url }
                continue
            }
            let parts = name.split(separator: " ")
            guard parts.count >= 2,
                  parts.allSatisfy({ $0.first?.isUppercase == true })
            else { continue }
            if parts.contains(where: { words.contains($0.lowercased()) }) { return url }
        }
        return nil
    }

    private static let timeout: TimeInterval = 5

    /// Whether the page is there, within `timeout` in all. Reads the response
    /// head and stops; the card fetches the page's details itself. A site that
    /// answers 401, 403, 429 or 503 exists and turns away scripts, not people,
    /// so it passes.
    static func check(_ url: URL) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await head(url) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw Refused(reason: "\(url.host ?? url.absoluteString) did not answer within "
                              + "\(Int(timeout)) seconds. No card will be shown")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private static func head(_ url: URL) async throws {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let response: URLResponse
        do {
            let (bytes, head) = try await ProxyConfig.urlSession.bytes(for: req)
            bytes.task.cancel()
            response = head
        } catch {
            throw Refused(reason: "\(url.host ?? url.absoluteString) did not open "
                          + "(\(error.localizedDescription)). No card will be shown")
        }
        guard let http = response as? HTTPURLResponse else { return }
        let code = http.statusCode
        if (200..<400).contains(code) || [401, 403, 429, 503].contains(code) { return }
        throw Refused(reason: "\(url.host ?? url.absoluteString) returned HTTP \(code). "
                      + "No card will be shown")
    }
}

/// Exact arithmetic. LLMs reliably mangle multi-step or large-number math
/// (carry errors, dropped digits), so any numeric computation the user asks for
/// should run through a deterministic evaluator rather than the model's "head".
/// The evaluator is a small hand-written recursive-descent parser (see
/// `ArithmeticParser`) — deliberately NOT `NSExpression`, whose `format:`
/// initializer throws *ObjC* exceptions on malformed input (uncatchable by Swift
/// `try`, so a crash) and exposes a far wider surface (keypaths, `FUNCTION()`,
/// casts) than a calculator needs. The parser only understands `+ - * / ^`,
/// parentheses, unary minus, `%` (as ÷100), and a fixed whitelist of functions;
/// anything else is a thrown Swift error, never a crash.
struct CalculateTool: NotchTool {
    let name = "calculate"
    let description = """
    Evaluates an arithmetic expression exactly. Call for any calculation instead \
    of doing it in your head. Supports + - * / ^, parentheses, %, and sqrt, abs, \
    ln, log, exp, sin, cos, tan, round, floor, ceil.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "expression": [
                "type": "string",
                "description": "The arithmetic expression to evaluate, e.g. \"1234 * 5.6 + sqrt(81)\" or \"18% * 240\".",
            ],
        ],
        "required": ["expression"],
    ]

    func execute(_ input: [String: Any]) async throws -> String {
        guard let expr = (input["expression"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expr.isEmpty else {
            return "Error: no expression given."
        }
        do {
            var parser = ArithmeticParser(expr)
            let value = try parser.evaluate()
            return Self.format(value)
        } catch let e as ArithmeticParser.ParseError {
            // A readable message the model can relay or recover from, not a crash.
            return "Error: \(e.message)"
        }
    }

    /// Render a `Double` without a trailing `.0` for whole numbers, and without
    /// floating-point noise (`0.1 + 0.2` → `0.3`, not `0.30000000000000004`).
    static func format(_ v: Double) -> String {
        guard v.isFinite else { return v.isNaN ? "not a number" : (v < 0 ? "-∞" : "∞") }
        if v == v.rounded() && abs(v) < 1e15 {
            return String(Int64(v))
        }
        // Up to 10 significant decimals, then strip trailing zeros.
        var s = String(format: "%.10g", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s
    }
}

/// A minimal recursive-descent arithmetic evaluator. Grammar (lowest→highest
/// precedence): `expr = term (('+'|'-') term)*`, `term = factor (('*'|'/') factor)*`,
/// `factor = power ('^' factor)?` (right-assoc), `power = ('-')? primary`,
/// `primary = number | '(' expr ')' | func '(' expr ')'`. A trailing/inline `%`
/// on a number means ÷100. Every failure is a thrown `ParseError` — nothing here
/// can throw an ObjC exception, so it cannot crash the app on bad input.
struct ArithmeticParser {
    struct ParseError: Error { let message: String }

    private let chars: [Character]
    private var pos = 0

    init(_ input: String) {
        // Normalize a few common unicode operators the model (or a paste) might emit.
        let normalized = input
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-") // U+2212 minus
            .replacingOccurrences(of: ",", with: "")  // thousands separators
        self.chars = Array(normalized)
    }

    mutating func evaluate() throws -> Double {
        let v = try parseExpr()
        skipSpaces()
        guard pos == chars.count else {
            throw ParseError(message: "unexpected '\(chars[pos])' in expression.")
        }
        return v
    }

    // MARK: grammar

    private mutating func parseExpr() throws -> Double {
        var value = try parseTerm()
        while true {
            skipSpaces()
            guard let op = peek(), op == "+" || op == "-" else { break }
            advance()
            let rhs = try parseTerm()
            value = (op == "+") ? value + rhs : value - rhs
        }
        return value
    }

    private mutating func parseTerm() throws -> Double {
        var value = try parseFactor()
        while true {
            skipSpaces()
            guard let op = peek(), op == "*" || op == "/" else { break }
            advance()
            let rhs = try parseFactor()
            if op == "/" {
                guard rhs != 0 else { throw ParseError(message: "division by zero.") }
                value /= rhs
            } else {
                value *= rhs
            }
        }
        return value
    }

    private mutating func parseFactor() throws -> Double {
        let base = try parseUnary()
        skipSpaces()
        if peek() == "^" {
            advance()
            let exp = try parseFactor() // right-associative
            return pow(base, exp)
        }
        return base
    }

    private mutating func parseUnary() throws -> Double {
        skipSpaces()
        if peek() == "-" { advance(); return -(try parseUnary()) }
        if peek() == "+" { advance(); return try parseUnary() }
        return try parsePrimary()
    }

    private mutating func parsePrimary() throws -> Double {
        skipSpaces()
        guard let c = peek() else { throw ParseError(message: "expression ended unexpectedly.") }

        if c == "(" {
            advance()
            let v = try parseExpr()
            skipSpaces()
            guard peek() == ")" else { throw ParseError(message: "missing closing parenthesis.") }
            advance()
            return try applyPercent(to: v)
        }

        if c.isLetter {
            let fn = readIdentifier()
            skipSpaces()
            guard peek() == "(" else { throw ParseError(message: "unknown name '\(fn)'.") }
            advance()
            let arg = try parseExpr()
            skipSpaces()
            guard peek() == ")" else { throw ParseError(message: "missing ')' after \(fn)().") }
            advance()
            return try applyPercent(to: try apply(function: fn, to: arg))
        }

        if c.isNumber || c == "." {
            let n = try readNumber()
            return try applyPercent(to: n)
        }

        throw ParseError(message: "unexpected '\(c)'.")
    }

    /// A trailing `%` after a value means "÷100" (so `18%` → 0.18, `50% * 200` → 100).
    private mutating func applyPercent(to v: Double) throws -> Double {
        skipSpaces()
        if peek() == "%" { advance(); return v / 100 }
        return v
    }

    private func apply(function fn: String, to x: Double) throws -> Double {
        switch fn {
        case "sqrt":
            guard x >= 0 else { throw ParseError(message: "sqrt of a negative number.") }
            return x.squareRoot()
        case "abs":   return abs(x)
        case "ln":    return Foundation.log(x)
        case "log":   return Foundation.log10(x)
        case "exp":   return Foundation.exp(x)
        case "sin":   return Foundation.sin(x)
        case "cos":   return Foundation.cos(x)
        case "tan":   return Foundation.tan(x)
        case "round": return x.rounded()
        case "floor": return x.rounded(.down)
        case "ceil":  return x.rounded(.up)
        default:      throw ParseError(message: "unknown function '\(fn)'.")
        }
    }

    // MARK: lexing

    private mutating func readNumber() throws -> Double {
        let start = pos
        var seenDot = false
        while let c = peek(), c.isNumber || (c == "." && !seenDot) {
            if c == "." { seenDot = true }
            advance()
        }
        // Optional exponent: 1e3, 2.5E-4
        if let c = peek(), c == "e" || c == "E" {
            advance()
            if let s = peek(), s == "+" || s == "-" { advance() }
            while let d = peek(), d.isNumber { advance() }
        }
        let text = String(chars[start..<pos])
        guard let value = Double(text) else { throw ParseError(message: "bad number '\(text)'.") }
        return value
    }

    private mutating func readIdentifier() -> String {
        let start = pos
        while let c = peek(), c.isLetter { advance() }
        return String(chars[start..<pos]).lowercased()
    }

    private func peek() -> Character? { pos < chars.count ? chars[pos] : nil }
    private mutating func advance() { pos += 1 }
    private mutating func skipSpaces() { while let c = peek(), c == " " || c == "\t" { advance() } }
}

/// Ask the *user* a clarifying multiple-choice question mid-answer. The one tool
/// whose "execution" is a conversation: `execute` publishes the question to the
/// panel (a card with tappable options under the streaming answer) and suspends
/// until the user picks one — the picked option text is the tool result the model
/// reads back. The suspension is bounded: the user tapping an option, the round
/// being cancelled, or a timeout (the user walked away) each resume it exactly
/// once — see `NotchModel.awaitUserChoice`, which owns that state. The tool itself
/// stays UI-agnostic: the bridge closure is injected at registry construction.
struct AskUserTool: NotchTool {
    let name = "ask_user"
    let description = """
    Shows one multiple-choice question and returns the option they pick. Call \
    only when a wrong guess would send, delete, spend, or change something that \
    cannot be undone; otherwise go with the most likely option yourself. At most \
    once per reply. 2-4 short options. If they do not pick, take no irreversible \
    action and put the question in your reply.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "question": [
                "type": "string",
                "description": "The single question to ask the user — short and specific.",
            ],
            "options": [
                "type": "array",
                "items": ["type": "string"],
                "minItems": 2,
                "maxItems": 4,
                "description": "2-4 short, mutually exclusive answer choices for the user to pick from.",
            ],
        ],
        "required": ["question", "options"],
    ]

    /// The UI bridge: present the question and suspend until an option is picked
    /// (or the wait ends another way). Injected by `NotchModel` when the registry
    /// is built for a round, capturing that round's answer turn.
    let present: @Sendable (_ question: String, _ options: [String]) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        guard let question = (input["question"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
            return "Error: no question given."
        }
        // Normalize the options: trimmed, non-empty, de-duplicated (the option
        // strings are ForEach ids in the card), capped at 4.
        var seen = Set<String>()
        let options = ((input["options"] as? [Any]) ?? [])
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard options.count >= 2 else {
            return "Error: give at least 2 distinct options for the user to choose from."
        }
        return try await present(question, Array(options.prefix(4)))
    }
}

// MARK: - App settings

/// Provider-neutral request passed from `manage_app_settings` into the live
/// `NotchModel`, which owns the handful of published settings that must update
/// immediately rather than only on the next launch.
struct AppSettingsRequest: Sendable {
    enum Action: String, Sendable { case list, shortcuts, update, open }

    struct Change: Sendable {
        let setting: String
        let value: String
        let scope: String?
        /// Free instruction text, used only by `prompt_shortcut` — that setting
        /// binds a chord *and* the sentence it runs, which no scalar value can
        /// carry without inventing an escaping scheme.
        let prompt: String?

        init(setting: String, value: String, scope: String?, prompt: String? = nil) {
            self.setting = setting
            self.value = value
            self.scope = scope
            self.prompt = prompt
        }
    }

    let action: Action
    let changes: [Change]
    let section: String?
}

/// Read or change Notch's own preferences from the chat composer. Reads are
/// generated live from `SettingsRegistry`; writes are routed through
/// `NotchModel` → `SettingsRegistry.applyBatch`.
struct ManageAppSettingsTool: NotchTool {
    let name = "manage_app_settings"
    let description = """
    Reads, opens, or changes this Notch app's settings. action=list returns current \
    values, allowed values, and localized titles for every supported setting; \
    action=shortcuts returns the live hotkey reference; \
    action=open opens a Settings page (section: \(AppSettingsSection.allTokens.joined(separator: ", "))); \
    action=update applies changes[] at once. \
    For a change, list first (shortcuts first when editing a hotkey) then update. \
    If a value is not supported, open that section instead of listing alternatives.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": [
                "type": "string",
                "enum": ["list", "shortcuts", "update", "open"],
                "description": "List current settings, return the shortcut reference, open a settings page, or apply an update.",
            ],
            "section": [
                "type": "string",
                "enum": AppSettingsSection.allTokens,
                "description": "The page to open when action=open.",
            ],
            "changes": [
                "type": "array",
                "minItems": 1,
                "maxItems": 12,
                "items": [
                    "type": "object",
                    "properties": [
                        "setting": ["type": "string", "description": "A supported setting id."],
                        "value": [
                            "oneOf": [["type": "string"], ["type": "boolean"]],
                            "description": "The new string or boolean value.",
                        ],
                        "scope": [
                            "type": "string",
                            "description": "Provider/backend, the action id for action_shortcut, or the binding selector for prompt_shortcut.",
                        ],
                        "prompt": [
                            "type": "string",
                            "description": "The instruction a prompt_shortcut runs on the selection. Only used by prompt_shortcut.",
                        ],
                    ],
                    "required": ["setting", "value"],
                ],
            ],
        ],
        "required": ["action"],
    ]

    let handle: @Sendable (AppSettingsRequest) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        guard let rawAction = input["action"] as? String,
              let action = AppSettingsRequest.Action(rawValue: rawAction) else {
            return "Error: action must be list, shortcuts, open, or update."
        }
        if action == .list {
            return try await handle(AppSettingsRequest(action: .list, changes: [], section: nil))
        }
        if action == .shortcuts {
            return try await handle(AppSettingsRequest(action: .shortcuts, changes: [], section: nil))
        }
        if action == .open {
            guard let section = (input["section"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !section.isEmpty else {
                return "Error: action=open requires a section."
            }
            return try await handle(AppSettingsRequest(action: .open, changes: [],
                                                       section: section))
        }

        guard let rawChanges = input["changes"] as? [Any], !rawChanges.isEmpty else {
            return "Error: action=update requires at least one change."
        }
        guard rawChanges.count <= 12 else {
            return "Error: one update can contain at most 12 changes."
        }
        var changes: [AppSettingsRequest.Change] = []
        for raw in rawChanges {
            guard let item = raw as? [String: Any],
                  let setting = (item["setting"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !setting.isEmpty,
                  let value = Self.stringValue(item["value"]) else {
                return "Error: every change needs a setting and a string or boolean value."
            }
            let scope = (item["scope"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // A prompt is user copy: trim nothing but the surrounding whitespace,
            // and let an explicitly empty string through as "no prompt given".
            let prompt = (item["prompt"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            changes.append(.init(setting: setting, value: value,
                                 scope: scope?.isEmpty == false ? scope : nil,
                                 prompt: prompt?.isEmpty == false ? prompt : nil))
        }
        return try await handle(AppSettingsRequest(action: .update, changes: changes,
                                                   section: nil))
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? Bool { return value ? "true" : "false" }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}

// MARK: - Notes & Reminders (create_note / create_reminder)

/// Provider-neutral request passed from `create_note` / `create_reminder` into
/// the live `NotchModel`, which owns the actual write.
/// Mirrors `AppSettingsRequest`: the tool stays UI-agnostic and knows nothing
/// about Apple Notes, EventKit, or the user's note destination.
struct CaptureRequest: Sendable {
    enum Kind: String, Codable, Sendable { case note, reminder, event, memory, reminderUpdate, mailDraft, copied }

    let kind: Kind
    let text: String
    /// For a reminder: the moment it should fire, as the model wrote it —
    /// `2026-08-20T15:00` (local) or a full ISO-8601 stamp. `nil` lets the model
    /// layer fall back to parsing the text itself, exactly as a typed capture does.
    let due: String?
    /// For an event: when it ends, in the same forms as `due` (its start).
    var end: String? = nil
    var location: String? = nil
    /// For an event: minutes before the start to alert; 0 for none.
    var alertMinutes: Int? = nil
    /// For a reminder: `daily`, `weekly` or `monthly`, when the user asked for a repeat.
    var repeatRule: String? = nil
    /// For a repeating reminder: the last day it repeats, `YYYY-MM-DD`.
    var repeatUntil: String? = nil
    /// For a reminder: the Reminders list to file it in, as the user named it.
    var list: String? = nil
    /// For a repeating event: how many times in all.
    var repeatCount: Int? = nil
    /// For an event or a reminder: the IANA time zone its `due` / `end` are
    /// written in ("America/Los_Angeles"); nil for this Mac's.
    var timeZone: String? = nil
}

/// `copy_to_clipboard`: put text on the user's clipboard so they can paste it.
/// `wrote` runs after the write, on the main actor: it marks the answer
/// "Copied" and keeps Copy Sense from treating the text as the user's copy.
struct CopyToClipboardTool: NotchTool {
    static let toolName = "copy_to_clipboard"
    let name = toolName
    let description = """
    Puts text on the user's clipboard, replacing what is there, so they can \
    paste it. Call when they ask to copy something ("copy the failing job's \
    name", "复制到剪贴板", "put the first line on my clipboard"). Pass exactly \
    the text to paste, nothing around it.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": ["text": ["type": "string", "description": "Exactly what to paste."]],
        "required": ["text"],
    ]

    let wrote: @Sendable () async -> Void

    func execute(_ input: [String: Any]) async throws -> String {
        guard let text = input["text"] as? String, !text.isEmpty else { return "Error: give the text to copy." }
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        await wrote()
        return "Copied \(text.count) characters to the clipboard."
    }
}

/// File a note from the chat composer. Advertised on every Ask round, so the
/// model decides whether a line is a question to answer or something to keep.
/// Unlike `manage_app_settings`, it has no Confirm card: the note is written as
/// soon as the model calls it, like a typed `:` capture.
struct CreateNoteTool: NotchTool {
    let name = "create_note"
    let description = """
    Saves a note (Apple Notes or their Markdown folder). Call when the user's \
    message is something to keep rather than a question or a request: a todo, an \
    idea, a fact to remember, a snippet, or an explicit "note this". Pass their \
    words as written. If it could be a question, answer instead. First line becomes \
    the title. Use create_reminder when the request names a time, and \
    create_event for a meeting or appointment.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "text": [
                "type": "string",
                "description": "The complete note text to file, in the user's language. The first line becomes the title.",
            ],
        ],
        "required": ["text"],
    ]

    let handle: @Sendable (CaptureRequest) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        guard let text = (input["text"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return "Error: give the note text to save."
        }
        return try await handle(CaptureRequest(kind: .note, text: text, due: nil))
    }
}

/// File a time-bound reminder (Apple Reminders, with an alarm). Written at once
/// like `create_note`; the due date is the one thing this tool adds, and it is
/// deliberately explicit rather than re-parsed from prose.
struct CreateReminderTool: NotchTool {
    let name = "create_reminder"
    let description = """
    Creates a Reminders alarm. Call when the user asks to be reminded or to save \
    something that names a time. Pass an absolute local `due` (YYYY-MM-DDTHH:MM); \
    call current_datetime first if "now" is unclear. Keep a repeat phrase in title. \
    Never claim it was created until the result says so. Use create_note when no \
    time is involved, and create_event for a meeting or appointment that takes up time.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": [
                "type": "string",
                "description": "What to remind the user about, in their language — one short line, keeping any repeat phrase such as \"every Monday\".",
            ],
            "due": [
                "type": "string",
                "description": "When it should fire, in the user's local time as YYYY-MM-DDTHH:MM (for example 2026-08-20T15:00). Must be in the future. Omit only for a reminder with genuinely no time.",
            ],
            "repeat": [
                "type": "string",
                "enum": ["daily", "weekly", "monthly"],
                "description": "When the user asks for it to repeat. Weekly repeats on the due date's weekday.",
            ],
            "repeat_until": [
                "type": "string",
                "description": "With repeat, when the user says until when (\"到年底为止\", \"until June\"): the last day it repeats, YYYY-MM-DD.",
            ],
            "list": [
                "type": "string",
                "description": "The Reminders list it goes in when the user names one (\"groceries\", \"买菜清单\", \"Work\"). Omit for their default list.",
            ],
            "time_zone": [
                "type": "string",
                "description": "When the user gives the time in another place's clock (\"8am Tokyo time\", \"旧金山时间上午 9 点\"): that IANA zone, e.g. Asia/Tokyo, and `due` written on that clock. Omit for this Mac's time.",
            ],
        ],
        "required": ["title"],
    ]

    let handle: @Sendable (CaptureRequest) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        guard let title = (input["title"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return "Error: give the reminder title."
        }
        let due = (input["due"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = (input["repeat"] as? String).flatMap { ["daily", "weekly", "monthly"].contains($0) ? $0 : nil }
        let until = (input["repeat_until"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = (input["list"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = (input["time_zone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await handle(CaptureRequest(kind: .reminder, text: title,
                                               due: due?.isEmpty == false ? due : nil,
                                               repeatRule: rule,
                                               repeatUntil: rule == nil || until?.isEmpty != false ? nil : until,
                                               list: list?.isEmpty == false ? list : nil,
                                               timeZone: zone?.isEmpty == false ? zone : nil))
    }
}

/// File an event in Apple Calendar. Written at once like `create_reminder`,
/// with no Confirm card; the answer shows a line that opens the event.
struct CreateEventTool: NotchTool {
    static let toolName = "create_event"
    let name = toolName
    let description = """
    Adds an event to the user's Apple Calendar. Call when the user names a \
    meeting, appointment, call, trip or anything else that takes up time at a set \
    moment ("周五下午三点和 Amy 开会", "dentist Tuesday 10am"). Pass an absolute \
    local `start` (YYYY-MM-DDTHH:MM, or YYYY-MM-DD for an all-day event); call \
    current_datetime first if "now" is unclear. Omit `end` unless the user gave \
    one or a length. Never claim it was added until the result says so. A bare \
    alert with nothing scheduled is create_reminder.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": [
                "type": "string",
                "description": "What the event is, in the user's language — a short line such as \"和 Amy 开会\". Leave the time out of it.",
            ],
            "start": [
                "type": "string",
                "description": "When it starts, in the user's local time as YYYY-MM-DDTHH:MM (for example 2026-10-16T15:00), or YYYY-MM-DD for an all-day event.",
            ],
            "end": [
                "type": "string",
                "description": "When it ends, in the same form as start. Omit for one hour (or one day, all-day).",
            ],
            "location": [
                "type": "string",
                "description": "Where, if the user said.",
            ],
            "alert_minutes": [
                "type": "integer",
                "minimum": 0,
                "description": "Minutes before the start to notify. Default 10; 0 when the user wants no alert.",
            ],
            "repeat": [
                "type": "string",
                "enum": ["daily", "weekdays", "weekly", "monthly"],
                "description": "When it repeats (\"every Tuesday\", \"weekly, three times\", \"每个工作日\"). Weekly repeats on the start's weekday.",
            ],
            "repeat_count": [
                "type": "integer",
                "minimum": 2,
                "maximum": 366,
                "description": "With repeat: how many times in all, when the user gave a number.",
            ],
            "repeat_until": [
                "type": "string",
                "description": "With repeat: the last day it happens, YYYY-MM-DD, when the user gave an end.",
            ],
            "time_zone": [
                "type": "string",
                "description": "IANA time zone that start and end are written in, when the user gives a time in another zone or where they will be (\"9am PT\" → America/Los_Angeles, \"21h en Barcelona\" → Europe/Madrid). Omit for this Mac's own time zone.",
            ],
        ],
        "required": ["title", "start"],
    ]

    let handle: @Sendable (CaptureRequest) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        func field(_ key: String) -> String? {
            let value = (input[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        guard let title = field("title") else { return "Error: give the event title." }
        guard let start = field("start") else {
            return "Error: give the start as YYYY-MM-DDTHH:MM in the user's local time."
        }
        let alert = (input["alert_minutes"] as? NSNumber)?.intValue
        let rule = field("repeat").flatMap { ["daily", "weekdays", "weekly", "monthly"].contains($0) ? $0 : nil }
        return try await handle(CaptureRequest(kind: .event, text: title, due: start,
                                               end: field("end"), location: field("location"),
                                               alertMinutes: alert, repeatRule: rule,
                                               repeatUntil: rule == nil ? nil : field("repeat_until"),
                                               repeatCount: rule == nil ? nil : (input["repeat_count"] as? NSNumber)?.intValue,
                                               timeZone: field("time_zone")))
    }
}

// MARK: - Loops (manage_loop)

/// Provider-neutral request passed from `manage_loop` into the live
/// `NotchModel`, which owns `ChatLoopManager`. Mirrors
/// `AppSettingsRequest`.
struct LoopRequest: Sendable {
    enum Action: String, Sendable {
        case list, start, stop, resume, delete, update, amend
        case setInterval = "set_interval"
    }

    let action: Action
    /// The instruction each round runs. `start` only.
    let prompt: String?
    let minutes: Int?
    /// From `list`; a unique prefix is enough. `stop` / `resume` / `delete` / `set_interval` / `update` / `amend`.
    let loopID: String?
    /// When round one runs. `start` only; nil runs it now.
    var firstRunAt: Date? = nil
    /// The last day rounds run (end of that day). `start` only; nil runs until stopped.
    var endsOn: Date? = nil
    /// Rounds skip Saturday and Sunday. `start` only.
    var weekdaysOnly = false
    /// `resume` only: run a round immediately instead of waiting for the next slot.
    var runNow = false
    /// `amend` only: the rule, in the user's terms.
    var rule: String? = nil
    /// `amend` only: the 1-based rule from `list` this one replaces; nil adds.
    var ruleIndex: Int? = nil
}

/// Start, list, stop or re-time an Ask loop from the chat — the same loop a
/// typed `/loop` starts, in the thread it was asked in. Each round is billed like a
/// question.
/// Never advertised on a loop round itself.
struct ManageLoopTool: NotchTool {
    static let toolName = "manage_loop"
    let name = toolName
    let description = """
    Runs a prompt again on a schedule, in this thread: every 1 minute to once \
    a day, until the user stops it, or until `ends_on` when the user names an \
    end ("until Dec 18", "到月底"). Do not set or mention an end the user did \
    not ask for. `weekdays_only` skips weekends. Each round is \
    a full answer (it can search, read \
    pages, compare with the last round) and is billed like a question. \
    action=start when the user wants something done repeatedly or watched over \
    time ("every hour check X", "tell me when Y happens"); write `prompt` as the \
    self-contained instruction one round runs, including when the job is done. \
    When the user names a time of day ("every morning at 9"), set first_run_at \
    to the next such time and interval_minutes to 1440; without it round one \
    runs now. \
    A plain alert at a set time, with no work to do, is a reminder instead. \
    action=list returns the user's loops with \
    ids, prompts and rules; stop, resume, amend, set_interval and update take \
    loop_id from list. \
    When the user changes how a loop should do its job (a budget, what to skip, what \
    counts, "要钱的都不要"), that is amend: one `rule` in the user's terms, added to the \
    loop. The loop, its thread and its rounds stay; every later round follows the rule. \
    Never stop, delete or restart a loop to change its rules. update replaces the whole \
    prompt, only when the job itself is a different job. stop pauses the loop, only when \
    the user asks for it to stop running; the user sees which of their words you acted \
    on. resume turns a paused or stopped loop back on, keeping its original schedule \
    (next scheduled slot) unless run_now=true is explicitly requested. Only the user \
    deletes a loop. A thread can hold several \
    loops; starting one never stops or replaces another.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": [
                "type": "string",
                "enum": ["list", "start", "amend", "stop", "resume", "set_interval", "update"],
                "description": "List loops, start one, add or replace a rule on one, pause one, resume a paused/stopped one, change one's interval, or replace a running one's prompt.",
            ],
            "prompt": [
                "type": "string",
                "description": "start / update: the instruction each round runs, in the user's language. Self-contained — a round sees this, the previous round, and what was said in the main conversation since the previous round. On update it replaces the old prompt in full.",
            ],
            "interval_minutes": [
                "type": "integer",
                "minimum": LoopInterval.typedRange.lowerBound,
                "maximum": LoopInterval.typedRange.upperBound,
                "description": "start / set_interval: minutes between rounds, 1 to 1440.",
            ],
            "loop_id": [
                "type": "string",
                "description": "stop / resume / amend / set_interval / update: the id from action=list.",
            ],
            "rule": [
                "type": "string",
                "description": "amend: one standing rule for the loop's rounds, in the user's language and terms (\"报名费不为 0 的悬赏一律不投\").",
            ],
            "rule_index": [
                "type": "integer",
                "minimum": 1,
                "description": "amend: the rule number from action=list that this rule replaces. Omit to add a rule.",
            ],
            "first_run_at": [
                "type": "string",
                "description": "start only: local time of round one, YYYY-MM-DDTHH:MM. Omit to run round one now.",
            ],
            "ends_on": [
                "type": "string",
                "description": "start only: the last day it runs, YYYY-MM-DD, only when the user named an end. Omit to run until stopped.",
            ],
            "weekdays_only": [
                "type": "boolean",
                "description": "start only: skip Saturdays and Sundays (\"weekdays at 6pm\", \"工作日每天\").",
            ],
            "run_now": [
                "type": "boolean",
                "description": "resume only: run a round immediately instead of waiting for the next scheduled slot. Omit or false to resume on the original schedule.",
            ],
        ],
        "required": ["action"],
    ]

    let handle: @Sendable (LoopRequest) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        guard let raw = input["action"] as? String,
              let action = LoopRequest.Action(rawValue: raw) else {
            return "Error: action must be list, start, amend, stop, resume, set_interval, or update."
        }
        let prompt = (input["prompt"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let minutes = (input["interval_minutes"] as? NSNumber)?.intValue
            ?? (input["interval_minutes"] as? String).flatMap { Int($0) }
        let loopID = (input["loop_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .list:
            break
        case .start:
            guard let prompt, !prompt.isEmpty else {
                return "Error: action=start needs the prompt each round runs."
            }
            guard let minutes, LoopInterval.typedRange.contains(minutes) else {
                return "Error: interval_minutes must be 1 to 1440."
            }
        case .stop, .resume, .delete, .setInterval, .update, .amend:
            guard let loopID, !loopID.isEmpty else {
                return "Error: give loop_id from action=list."
            }
            if action == .amend {
                guard let rule = (input["rule"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty else {
                    return "Error: action=amend needs rule."
                }
            }
            if action == .update {
                guard prompt?.isEmpty == false else {
                    return "Error: action=update needs a new prompt."
                }
            }
            if action == .setInterval {
                guard let minutes, LoopInterval.typedRange.contains(minutes) else {
                    return "Error: interval_minutes must be 1 to 1440."
                }
            }
        }
        var firstRunAt: Date?
        if action == .start, let raw = (input["first_run_at"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let date = Self.parseLocal(raw) else {
                return "Error: first_run_at must be local time as YYYY-MM-DDTHH:MM."
            }
            guard date > Date() else {
                return "Error: first_run_at must be in the future. Call current_datetime if unsure of today's date."
            }
            firstRunAt = date
        }
        var endsOn: Date?
        if action == .start, let raw = (input["ends_on"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let day = Self.parseLocal(raw + (raw.count == 10 ? "T23:59" : "")) else {
                return "Error: ends_on must be a local day as YYYY-MM-DD."
            }
            guard day > (firstRunAt ?? Date()) else { return "Error: ends_on is before the first round." }
            endsOn = day
        }
        return try await handle(LoopRequest(action: action,
                                             prompt: prompt?.isEmpty == false ? prompt : nil,
                                             minutes: minutes,
                                             loopID: loopID?.isEmpty == false ? loopID : nil,
                                             firstRunAt: firstRunAt, endsOn: endsOn,
                                             weekdaysOnly: action == .start && (input["weekdays_only"] as? Bool) == true,
                                             runNow: action == .resume && (input["run_now"] as? Bool) == true,
                                             rule: action == .amend
                                                ? (input["rule"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                                                : nil,
                                             ruleIndex: action == .amend
                                                ? ((input["rule_index"] as? NSNumber)?.intValue
                                                    ?? (input["rule_index"] as? String).flatMap { Int($0) })
                                                : nil))
    }

    /// Local wall-clock `YYYY-MM-DDTHH:MM` (or with a space), or a full ISO
    /// stamp.
    private static func parseLocal(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            f.dateFormat = format
            if let date = f.date(from: raw) { return date }
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}

// MARK: - The user's own archive (search_history)

/// One decoded `search_history` request, in the terms the archive is actually
/// filtered by. Provider-neutral and `Sendable` so the tool (off the main actor)
/// can hand it to the main-actor lookup that owns `NotchModel.history`.
struct HistoryQuery: Sendable {
    /// Keyword to match against a row's title, question, answer, and turn text.
    /// `nil` means "no text filter" — a pure date/kind listing, which is the
    /// shape of "what did I do today".
    var text: String? = nil
    /// `HistoryItem.Source.rawValue` to restrict to, or `nil` for all four kinds.
    var kind: String? = nil
    /// Inclusive window. `since` is snapped to the start of its day and `until`
    /// to the END of its day by the lookup, so "2026-07-26 → 2026-07-26" means
    /// all of that one day rather than an empty instant.
    var since: Date? = nil
    var until: Date? = nil
    /// Row cap, already clamped by the tool.
    var limit: Int = 30
}

/// One archive row, flattened to exactly what the model is shown. Deliberately
/// NOT `HistoryItem`: the digest crosses from the main actor into the tool, and
/// keeping it a small `Sendable` value means transcripts, image filenames and
/// resume handles never leave the model layer at all.
struct HistoryDigestRow: Sendable {
    /// Per-field caps applied at the main-actor mapping, so a single pathological
    /// row (a pasted wall of text filed as a note) can't dominate the budget.
    static let headlineCap = 220
    static let bodyCap = 160

    let date: Date
    /// Display kind: `ask` / `note` / `reminder` / `agent`, the last carrying its
    /// outcome when the run reported one (`agent·failure`).
    let kind: String

    /// The one line that identifies the row — for an Ask that's its generated
    /// title (already an AI summary of the exchange), for a capture the captured
    /// text itself.
    let headline: String
    /// The literal question behind an Ask row, when the headline is a generated
    /// title and so doesn't already say it. `nil` for captures.
    let body: String?
    /// The start of the answer, for one question of the main thread — that
    /// thread is a single row otherwise, and its title says nothing about
    /// what was asked on a given day.
    var answer: String? = nil
    static let answerCap = 360
}

/// The answer to one archive query: the rows that fit, plus how many actually
/// matched. `totalMatches` exists so a `limit`-truncated list can SAY it was
/// truncated — without it, "summarize my week" reads the newest 30 rows of a
/// 119-row week and presents them as the whole week, which is the one failure
/// mode of this tool that produces a confidently wrong answer rather than a
/// visibly thin one.
struct HistoryDigest: Sendable {
    let rows: [HistoryDigestRow]
    let totalMatches: Int

    static let empty = HistoryDigest(rows: [], totalMatches: 0)
}

/// Search the user's own Notch archive — the questions they asked, the notes and
/// reminders they captured, and the agent tasks they ran, all timestamped.
///
/// This is what closes the loop on the app's own record: the archive is already a
/// complete local log (`NotchModel.HistoryItem`), and this tool is the only thing
/// that was missing to let the assistant answer *from* it ("what did I work on
/// today", "what have I been recording", "what did I ask you last week").
///
/// Two deliberate properties:
///  • **On-demand, never injected.** The digest is only assembled when the model
///    asks for it, exactly like `read_clipboard` — no client-side heuristic
///    quietly ships the user's archive to the provider on every question.
///  • **Summaries, not transcripts.** Each Ask row already carries a generated
///    title (see `titleSystemPrompt`) and each capture is one short line, so a
///    day's worth of rows fits in a few hundred tokens without ever sending a
///    full conversation back over the wire.
struct SearchHistoryTool: NotchTool {
    let name = "search_history"
    let description = """
    Searches the user's own history in this app (questions, notes, reminders, \
    agent tasks). Call for their past activity, not the world. Use since/until \
    or days for "today / this week"; query for "did I ever mention X". Only the \
    current sitting of this conversation is visible; its earlier days are searchable \
    here, like everything outside it. \
    If it returns nothing, say so; never invent entries.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "query": [
                "type": "string",
                "description": "Keyword to match against the text of past entries. Omit to list everything in the date window, which is what a \"what did I do today\" question wants.",
            ],
            "since": [
                "type": "string",
                "description": "Start of the window, inclusive: \"YYYY-MM-DD\", or \"today\" / \"yesterday\".",
            ],
            "until": [
                "type": "string",
                "description": "End of the window, inclusive (whole day): \"YYYY-MM-DD\", or \"today\" / \"yesterday\".",
            ],
            "days": [
                "type": "integer",
                "description": "Alternative to since/until: the last N days counting today (1 = today only, 7 = this past week). Use this when you'd rather not compute calendar dates.",
            ],
            "kind": [
                "type": "string",
                "enum": ["ask", "note", "reminder", "agent"],
                "description": "Restrict to one kind: ask = a question they asked this app, note / reminder = something they captured through it, agent = a coding task they ran. Omit for all four.",
            ],
            "limit": [
                "type": "integer",
                "description": "Maximum entries to return, newest first. Defaults to 30, capped at 60.",
            ],
        ],
    ]

    /// Bridge to the archive. Injected per round by `NotchModel` (which owns
    /// `history` on the main actor) — the same pattern `ask_user` uses, and the
    /// reason this tool isn't in `ToolRegistry.standard(for:)`.
    let lookup: @Sendable (HistoryQuery) async -> HistoryDigest

    /// "Now", for resolving the relative arguments (`today` / `yesterday` /
    /// `days`). Injectable so the regression harness can anchor the whole tool to
    /// a fixed moment (see `scripts/history_eval`) — production always leaves it
    /// as the real clock.
    var now: @Sendable () -> Date = { Date() }

    /// Total characters the digest may occupy. The archive is unbounded, so
    /// without this one call could hand a small model tens of thousands of
    /// characters of its own past.
    private static let outputCap = 6000

    /// Room held back from `outputCap` for the trailing "N more omitted" note. The
    /// note is appended after the row loop, so without reserving its space the cap
    /// was overshot by exactly its length — caught by `scripts/history_eval`'s
    /// budget case. Comfortably longer than the note ever gets.
    private static let footerReserve = 128

    /// Fixed-locale so the dates the model reads never shift with the user's
    /// interface language — unlike `DateTimeTool`, which deliberately localizes
    /// because its output IS prose. Here they're data the model does arithmetic
    /// on, so `YYYY-MM-DD (Sun) HH:mm` is the same everywhere.
    private static let rowFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd (EEE) HH:mm"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Foundation.Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Parse one date argument: an ISO day, or the two relative words a model
    /// reaches for even when told to send a date. Anything else is `nil`, which
    /// simply drops that bound rather than failing the call.
    private static func parseDay(_ raw: Any?, now: Date) -> Date? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(), !s.isEmpty else { return nil }
        let cal = Calendar.current
        switch s {
        case "today":     return cal.startOfDay(for: now)
        case "yesterday": return cal.date(byAdding: .day, value: -1,
                                          to: cal.startOfDay(for: now))
        default: break
        }
        // Tolerate a full ISO-8601 timestamp too — some models send one anyway.
        if let day = dayFormatter.date(from: String(s.prefix(10))) { return day }
        return nil
    }

    func execute(_ input: [String: Any]) async throws -> String {
        var query = HistoryQuery()
        let clock = now()

        if let text = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            query.text = text
        }
        if let kind = (input["kind"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["ask", "note", "reminder", "agent"].contains(kind) {
            query.kind = kind
        }
        query.since = Self.parseDay(input["since"], now: clock)
        query.until = Self.parseDay(input["until"], now: clock)
        // `days` is the relative alternative: N days counting today. Only honoured
        // when the model didn't already name an explicit start, so the two ways of
        // saying it can't contradict each other.
        if query.since == nil, let days = intArgument(input["days"]), days > 0 {
            let cal = Calendar.current
            query.since = cal.date(byAdding: .day, value: -(min(days, 400) - 1),
                                   to: cal.startOfDay(for: clock))
        }
        // A window given backwards ("since tomorrow, until today") would silently
        // match nothing; read it as the window the model meant.
        if let since = query.since, let until = query.until, since > until {
            query.since = until
            query.until = since
        }
        query.limit = min(max(intArgument(input["limit"]) ?? 30, 1), 60)

        let digest = await lookup(query)
        return Self.render(digest, query: query)
    }

    /// Decode an integer argument that may arrive as a number OR as a string —
    /// both shapes show up across providers' function-calling JSON.
    private func intArgument(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double { return Int(d) }
        if let s = raw as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Render the digest the model reads. Newest first, one line per row, with a
    /// header that states the window and what the kinds mean — so the model can
    /// reason about coverage ("nothing on Tuesday") instead of guessing.
    private static func render(_ digest: HistoryDigest, query: HistoryQuery) -> String {
        let rows = digest.rows
        var scope: [String] = []
        if let since = query.since, let until = query.until {
            scope.append("\(dayFormatter.string(from: since)) → \(dayFormatter.string(from: until))")
        } else if let since = query.since {
            scope.append("since \(dayFormatter.string(from: since))")
        } else if let until = query.until {
            scope.append("up to \(dayFormatter.string(from: until))")
        }
        if let kind = query.kind { scope.append("kind \(kind)") }
        if let text = query.text { scope.append("matching “\(text)”") }
        let window = scope.isEmpty ? "the whole archive" : scope.joined(separator: ", ")

        guard !rows.isEmpty else {
            return """
            No entries found in the user's own archive (\(window)). Tell them you \
            have nothing recorded for that — do not invent entries, and do not \
            answer from your own memory as if it were their record.
            """
        }

        // The `limit` cut, stated up front: a model handed the newest 30 rows of a
        // 119-row week must know it is looking at a slice, or it will summarize the
        // slice as if it were the week.
        let capped = digest.totalMatches > rows.count
        let count = capped
            ? "The \(rows.count) most recent of \(digest.totalMatches) matching entries"
            : "\(rows.count) entr\(rows.count == 1 ? "y" : "ies")"
        var out = """
        \(count) from the user's own archive in this app (\(window)), newest first. \
        Kinds: ask = a question they asked this app, note / reminder = something \
        they captured through it, agent = a coding task they ran.
        """
        if capped {
            out += """
             Because this is only the newest slice, say so if you summarize it \
            ("of what I can see…"), or call again with a narrower date window or a \
            higher limit.
            """
        }
        out += "\n"
        var omitted = 0
        for (i, row) in rows.enumerated() {
            var line = "\(i + 1). [\(row.kind)] \(rowFormatter.string(from: row.date)) — \(row.headline)"
            if let body = row.body, !body.isEmpty { line += "\n   asked: \(body)" }
            if let answer = row.answer, !answer.isEmpty { line += "\n   answered: \(answer)" }
            // Budget check before appending, so the cap is never overshot and the
            // count of what didn't fit stays honest. The last row needs no footer,
            // so it may use the reserve — otherwise a digest that exactly fits
            // would drop its final row for a note it never prints.
            let allowance = outputCap - (i == rows.count - 1 ? 0 : footerReserve)
            guard out.count + line.count + 1 <= allowance else {
                omitted = rows.count - i
                break
            }
            out += line + "\n"
        }
        if omitted > 0 {
            out += "…(\(omitted) more entr\(omitted == 1 ? "y" : "ies") omitted to stay "
                + "within budget — narrow the date window or add a query keyword.)\n"
        }
        return out
    }
}

/// The description every client-side web-search tool advertises. One shared
/// string so the search backends never drift apart: the
/// model's search behavior should not change with the backend. Beyond the
/// when-to-search trigger it teaches the two habits that cut rounds and break
/// the re-search loop: batch independent queries into ONE turn (the harness
/// runs them concurrently — each extra round costs a full model round-trip),
/// and when snippets are close-but-not-quite, `read_page` the best result
/// instead of rewording the same query again.
let webSearchToolDescription = """
Searches the web for current information, with sources and dates. Call when \
the answer may have changed since training. Prefer a focused query. Independent \
facts: multiple search calls in the SAME turn (they run in parallel). If a \
snippet is close but thin, read_page that URL instead of searching again. If \
the results don't contain the answer, say so.
"""

/// Backend seam for web search. Providers own authentication, transport, and
/// response parsing; they never choose the tool name or schema exposed to a
/// model. Adding another search service only requires another implementation of
/// this protocol plus one case in `SearchBackend.searchProvider`.
protocol SearchProvider: Sendable {
    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource])
}

/// A search service failed: transport error, non-2xx status, or a reply it
/// flagged as an error. Providers throw this instead of returning failure text,
/// so the harness can tell a search-service failure from a model failure and
/// tell the user which one happened.
struct SearchServiceError: LocalizedError, Sendable {
    /// The service's display name ("Exa", "Keenable", "AnySearch", "DeepSeek", "GLM").
    let service: String
    /// What failed, e.g. "HTTP 401" or the transport error's description.
    let detail: String

    /// The user-facing reason, shown when the round ends without an answer.
    var errorDescription: String? { L("search.error.failed", service, detail) }

    /// The tool result the model reads in place of search results.
    var modelText: String {
        "Error: the \(service) web search service failed (\(detail)). No results "
        + "were retrieved. Answer from what you know and say the web search failed; "
        + "do not present anything as a search result."
    }

    /// Send a search request, mapping a transport failure or a non-2xx status to
    /// a `SearchServiceError` for `service`.
    static func fetch(_ request: URLRequest, service: String) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ProxyConfig.urlSession.data(for: request)
        } catch {
            throw SearchServiceError(service: service, detail: error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw SearchServiceError(service: service, detail: "HTTP \(status)")
        }
        return data
    }
}

/// One search result's snippet as the model reads it, for every search provider.
/// Some services return page text as Markdown, where navigation menus come out as
/// `* [Company](openai.com/news/company/) * [Research](…)`. The model gets nothing
/// from the link targets or the markup, and they take up the length limit, so
/// links keep only their text, images go, markup characters go, and whitespace
/// collapses to single spaces. Then the text is cut to `maxChars`.
enum SearchSnippet {
    static let maxChars = 1000

    private static let rules: [(NSRegularExpression, String)] = [
        (#"!\[[^\]]*\]\([^)]*\)"#, ""),                    // ![alt](src)
        (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),                 // [text](url) → text
        (#"\[([^\]]*)\]\[[^\]]*\]"#, "$1"),                // [text][ref] → text
        (#"<[^>\n]{1,200}>"#, ""),                         // stray HTML tags
        (#"(?:^|\s)#{1,6}\s+"#, " "),                     // # headings
        (#"(?m)^\s*(?:[*+\->]\s+)+"#, ""),                 // bullets, quotes
        (#"(?:^|\s)[*+•]\s+"#, " "),                       // inline " * " bullets
        (#"\*\*|__|`+|\\(?=[\p{P}\p{S}])"#, ""),           // bold, code, \. escapes
        (#"(?<![\p{L}\p{N}])_([^_\n]+)_(?![\p{L}\p{N}])"#, "$1"), // _italic_
        (#"\|"#, " "),                                     // table pipes
        (#"\s+"#, " "),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    static func clean(_ raw: String) -> String {
        var text = raw
        for (regex, template) in rules {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > maxChars ? String(text.prefix(maxChars)) + "…" : text
    }
}

/// The service answered, but with no hits. Distinct from `SearchServiceError`
/// (the service itself failed). The harness reports this to the user instead of
/// spending another model round on it, which can sit for tens of seconds and
/// then surface as a model 429.
enum SearchMiss {
    static func modelText(query: String) -> String {
        "The search returned no results for \"\(query)\". Do not fabricate "
        + "an answer — tell the user the search found nothing on this."
    }

    static func isMiss(_ text: String) -> Bool {
        text.hasPrefix("The search returned no results for")
    }
}

/// The one web-search capability exposed to models and consumed by the harness.
/// Its provider can change without changing the prompt-facing contract.
struct WebSearchTool: SourcedTool {
    static let toolName = "web_search"

    let name = toolName
    let description = webSearchToolDescription
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "query": ["type": "string", "description": "The search query."]
        ],
        "required": ["query"],
    ]
    let provider: any SearchProvider

    func execute(_ input: [String: Any]) async throws -> String {
        try await runSourced(input).text
    }

    func runSourced(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        try await provider.search(input)
    }
}

/// Kimi's `$web_search` is a *builtin* server tool with an unusual contract
/// (XII-118): the model emits a tool call, and the client must echo the call's
/// arguments back **unchanged** for Moonshot to actually run the search
/// server-side. There is no local search to perform — this "tool" exists only so
/// the harness's ordinary tool loop has something to dispatch to instead of
/// failing on an unknown name, and its provider returns its input re-encoded
/// as JSON, which is exactly the echo Kimi expects. Registered only for the Kimi
/// provider (see `ToolRegistry.standard(for:)`). The service boundary advertises
/// it with Moonshot's wire-level builtin name while the registry keeps the stable
/// capability identity.
struct KimiSearchProvider: SearchProvider {
    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        // Echo the model's arguments back verbatim as a JSON string — Moonshot
        // runs the real search on receiving this. Anything else (an error, a
        // summary, empty) means the search silently never happens.
        guard let data = try? JSONSerialization.data(withJSONObject: input),
              let json = String(data: data, encoding: .utf8) else {
            return ("{}", [])
        }
        return (json, [])
    }
}

/// Real web search for GLM, via Zhipu's **standalone** Web Search API
/// (`/paas/v4/web_search`). The in-chat `tools:[{web_search}]` entry silently
/// does NOT search on the current account/models (glm-4.5-air / glm-4.6 /
/// glm-4-air return training-cutoff answers with no `web_search` array), while
/// the standalone API returns real-time results. So GLM search is a real *client-side* tool: the
/// model calls it, the harness hits the standalone endpoint with the user's GLM
/// key, and feeds the results back. This DOES drive the "🔍 searching" activity
/// line (it goes through the harness tool loop), unlike a true server-side search.
struct GLMSearchProvider: SearchProvider {
    // The service sends this capability under the `lookup_web` wire alias because
    // `web_search` collides with GLM's own built-in server-side tool: glm-4.x
    // ignores the results we feed back and re-calls the tool in a loop until
    // the iteration cap, then answers from training data. A distinct name makes
    // the model treat it as an ordinary function: it reads the fed-back results
    // and answers from them.
    private static let endpoint = URL(string: "https://open.bigmodel.cn/api/paas/v4/web_search")!
    private static let timeout: TimeInterval = 15
    private static let maxResults = 6

    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard let query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        // The tool reads the GLM key itself (same source as the service), so the
        // NotchTool protocol stays key-agnostic.
        guard let key = APIKeyStore.current(for: .glm) else {
            return ("Error: no GLM API key configured, can't search.", [])
        }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "search_engine": "search_pro",
            "search_query": query,
        ])

        let data = try await SearchServiceError.fetch(req, service: "GLM")
        return Self.parse(data, query: query)
    }

    /// Parse the standalone API's `{ search_result: [{title, content, link,
    /// publish_date, …}] }` once into BOTH the model-facing text (a compact, dated,
    /// sourced block it grounds on — with an explicit "no results" so it never
    /// invents an answer) and the structured `[WebSource]` for the UI badge. Only
    /// results carrying a usable http(s) link become badge sources; the text still
    /// includes link-less results so the model can use them.
    private static func parse(_ data: Data, query: String) -> (text: String, sources: [WebSource]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["search_result"] as? [[String: Any]], !results.isEmpty else {
            return (SearchMiss.modelText(query: query), [])
        }
        let top = results.prefix(maxResults)
        let blocks = top.enumerated().map { (i, r) -> String in
            let title = (r["title"] as? String) ?? "(untitled)"
            let date = (r["publish_date"] as? String).map { " (\($0))" } ?? ""
            let link = (r["link"] as? String).flatMap { $0.isEmpty ? nil : "\n   \($0)" } ?? ""
            let snippet = SearchSnippet.clean((r["content"] as? String) ?? "")
            return "[\(i + 1)] \(title)\(date)\n   \(snippet)\(link)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = r["link"] as? String,
                  let scheme = URL(string: link)?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !seen.contains(link) else { return nil }
            seen.insert(link)
            let title = (r["title"] as? String) ?? link
            let date = (r["publish_date"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return WebSource(title: title, url: link, date: date)
        }
        return (text, sources)
    }
}

/// Web search for DeepSeek via its standalone Search API
/// (`POST /v1/tools/search`, https://api-docs.deepseek.com/zh-cn/guides/search).
/// A search backend the user picks in Settings, like Exa or Keenable; it is not
/// tied to the chat provider. It reuses the user's DeepSeek provider key
/// (`APIKeyStore.current(for: .deepseek)`), and searches are billed to that
/// DeepSeek account (5 RMB per 1,000 searches that return results).
/// Response: `results[]` with `title`, `url`, `summary` (600–800 chars, meant
/// for models), `snippet`, `site_name` and `date` (RFC 3339 or null).
struct DeepSeekSearchProvider: SearchProvider {
    private static let endpoint = URL(string: "https://api.deepseek.com/v1/tools/search")!
    private static let timeout: TimeInterval = 15
    private static let maxResults = 6
    /// The API rejects queries longer than 128 Unicode characters.
    private static let maxQueryLength = 128

    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard var query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        if query.count > Self.maxQueryLength { query = String(query.prefix(Self.maxQueryLength)) }
        guard let key = APIKeyStore.current(for: .deepseek) else {
            return ("Error: no DeepSeek API key configured, can't search.", [])
        }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "query": query,
            "count": Self.maxResults,
        ] as [String: Any])

        let data = try await SearchServiceError.fetch(req, service: "DeepSeek")
        return Self.parse(data, query: query)
    }

    static func parse(_ data: Data, query: String) -> (text: String, sources: [WebSource]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]], !results.isEmpty else {
            return (SearchMiss.modelText(query: query), [])
        }
        let top = results.prefix(maxResults)
        let blocks = top.enumerated().map { (i, r) -> String in
            let title = nonEmpty(r["title"]) ?? "(untitled)"
            let site = nonEmpty(r["site_name"]).map { " · \($0)" } ?? ""
            let date = day(r["date"]).map { " (\($0))" } ?? ""
            let link = nonEmpty(r["url"]).map { "\n   \($0)" } ?? ""
            let snippet = SearchSnippet.clean(nonEmpty(r["summary"]) ?? nonEmpty(r["snippet"]) ?? "")
            return "[\(i + 1)] \(title)\(site)\(date)\n   \(snippet)\(link)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = nonEmpty(r["url"]),
                  let scheme = URL(string: link)?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !seen.contains(link) else { return nil }
            seen.insert(link)
            return WebSource(title: nonEmpty(r["title"]) ?? link, url: link, date: day(r["date"]))
        }
        return (text, sources)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    /// `2026-10-17T08:00:00Z` → `2026-10-17`.
    private static func day(_ value: Any?) -> String? {
        nonEmpty(value).map { String($0.prefix(10)) }
    }
}

/// Provider-agnostic web search via **Exa** (`https://api.exa.ai/search`). Unlike
/// `GLMSearchProvider` (which reuses the GLM provider's key and only exists because
/// GLM's in-chat search silently no-ops), Exa is a standalone search backend with
/// its own key (`APIKeyStore.currentExaKey()` / `EXA_API_KEY`). When the user
/// picks it (`APIKeyStore.resolvedSearchBackend()`) it is registered for *every*
/// provider and the providers' own native server-side search is suppressed.
/// Like the GLM tool it is a `SourcedTool`: one call
/// yields both the model-facing grounded text and the `[WebSource]` badge data.
///
/// Request shape follows Exa's coding-agent guide: `type:"auto"` (balanced
/// relevance/speed), `numResults`, and `contents:{highlights:true}` for
/// token-efficient, query-relevant excerpts. Response: `results[]` each carrying
/// `title`, `url`, `publishedDate`, and a `highlights` string array (with `text`
/// as a fallback when a result has no highlights).
struct ExaSearchProvider: SearchProvider {

    private static let endpoint = URL(string: "https://api.exa.ai/search")!
    private static let timeout: TimeInterval = 15
    private static let maxResults = 6

    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard let query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        guard let key = APIKeyStore.currentExaKey() else {
            return ("Error: no Exa API key configured, can't search.", [])
        }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Exa authenticates with an `x-api-key` header, not a Bearer token.
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "query": query,
            "type": "auto",
            "numResults": Self.maxResults,
            "contents": ["highlights": true],
        ])

        let data = try await SearchServiceError.fetch(req, service: "Exa")
        return Self.parse(data, query: query)
    }

    /// Parse Exa's `{ results: [{title, url, publishedDate, highlights:[...],
    /// text}] }` once into BOTH the model-facing text (a compact, dated, sourced
    /// block it grounds on — with an explicit "no results" so it never invents an
    /// answer) and the structured `[WebSource]` for the UI badge. The snippet is
    /// the joined `highlights`, falling back to `text` when a result has none.
    private static func parse(_ data: Data, query: String) -> (text: String, sources: [WebSource]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]], !results.isEmpty else {
            return (SearchMiss.modelText(query: query), [])
        }
        let top = results.prefix(maxResults)
        let blocks = top.enumerated().map { (i, r) -> String in
            let title = (r["title"] as? String) ?? "(untitled)"
            let date = (r["publishedDate"] as? String).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            let link = (r["url"] as? String).flatMap { $0.isEmpty ? nil : "\n   \($0)" } ?? ""
            let snippet = SearchSnippet.clean(snippetText(from: r))
            return "[\(i + 1)] \(title)\(date)\n   \(snippet)\(link)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = r["url"] as? String,
                  let scheme = URL(string: link)?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !seen.contains(link) else { return nil }
            seen.insert(link)
            let title = (r["title"] as? String) ?? link
            let date = (r["publishedDate"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return WebSource(title: title, url: link, date: date)
        }
        return (text, sources)
    }

    /// The result's query-relevant excerpt: the joined `highlights` array, or the
    /// full `text` when highlights are absent (e.g. a result Exa couldn't excerpt).
    private static func snippetText(from r: [String: Any]) -> String {
        if let highlights = r["highlights"] as? [String] {
            let joined = highlights
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " … ")
            if !joined.isEmpty { return joined }
        }
        return (r["text"] as? String) ?? ""
    }
}

/// Web search via **Keenable** (`https://api.keenable.ai/v1/search`). A standalone
/// search backend keyed by `APIKeyStore.currentKeenableKey()` / `KEENABLE_API_KEY`.
/// NOTE: despite Keenable's "no API key required" marketing (which applies only to
/// its CLI/MCP, not the raw HTTP API), the `/v1/search` endpoint *always* requires
/// an `X-API-Key` header — a keyless call returns 401. So picking it only takes
/// effect when a Keenable key is configured (`APIKeyStore.resolvedSearchBackend()`).
///
/// Like the other client search tools it is a
/// `SourcedTool`: one call yields both the model-facing grounded text and the
/// `[WebSource]` badge data.
///
/// Request: `POST /v1/search` with `{ "query": ... }`. Response: `results[]` each
/// carrying `title`, `url`, `snippet` (query-relevant highlights, falling back to
/// `description`), and `published_at` (ISO 8601).
struct KeenableSearchProvider: SearchProvider {

    private static let endpoint = URL(string: "https://api.keenable.ai/v1/search")!
    private static let timeout: TimeInterval = 15
    // Keenable always returns ~10 results and ignores any count param (sending one
    // makes it return 0). Empirically its relevance ranking is solid for the first
    // few and then pads the tail with off-topic filler, so we keep only the top
    // (post-filtering) handful rather than feeding the model the noisy tail.
    private static let maxResults = 4

    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard let query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        guard let key = APIKeyStore.currentKeenableKey() else {
            return ("Error: no Keenable API key configured, can't search.", [])
        }

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The HTTP API mandates `X-API-Key` (a keyless call 401s, despite the
        // "no key" CLI/MCP marketing).
        req.setValue(key, forHTTPHeaderField: "X-API-Key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])

        let data = try await SearchServiceError.fetch(req, service: "Keenable")
        return Self.parse(data, query: query)
    }

    /// Parse Keenable's `{ results: [{title, url, snippet, description,
    /// published_at}] }` once into BOTH the model-facing text (a compact, dated,
    /// sourced block it grounds on — with an explicit "no results" so it never
    /// invents an answer) and the structured `[WebSource]` for the UI badge. The
    /// snippet is `snippet`, falling back to `description` when a result has none.
    private static func parse(_ data: Data, query: String) -> (text: String, sources: [WebSource]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else {
            return (SearchMiss.modelText(query: query), [])
        }
        // Drop empty-shell results (no usable excerpt — Keenable's tail padding is
        // often a bare title with no snippet/description, e.g. "- YouTube"), THEN
        // take the top few. Filtering before the cap keeps the kept count honest.
        let usable = results.filter { !snippetText(from: $0).isEmpty }
        guard !usable.isEmpty else {
            return (SearchMiss.modelText(query: query), [])
        }
        let top = usable.prefix(maxResults)
        let blocks = top.enumerated().map { (i, r) -> String in
            let title = (r["title"] as? String) ?? "(untitled)"
            let date = (r["published_at"] as? String).flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            let link = (r["url"] as? String).flatMap { $0.isEmpty ? nil : "\n   \($0)" } ?? ""
            let snippet = SearchSnippet.clean(snippetText(from: r, title: title))
            return "[\(i + 1)] \(title)\(date)\n   \(snippet)\(link)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = r["url"] as? String,
                  let scheme = URL(string: link)?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !seen.contains(link) else { return nil }
            seen.insert(link)
            let title = (r["title"] as? String) ?? link
            let date = (r["published_at"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return WebSource(title: title, url: link, date: date)
        }
        return (text, sources)
    }

    /// The result's query-relevant excerpt: `snippet`, falling back to the meta
    /// `description` when a result carries no snippet. Keenable often prefixes the
    /// snippet with the page title (and sometimes a date) — redundant once we print
    /// the title on its own line — so when a `title` is given we strip that leading
    /// echo. Called with no title from the empty-shell filter (pure presence check).
    private static func snippetText(from r: [String: Any], title: String? = nil) -> String {
        var text = (r["snippet"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            text = ((r["description"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let title, !title.isEmpty, text.hasPrefix(title) else { return text }
        // Strip the echoed title and any immediately-following date (e.g.
        // "Title 2025-09-13 actual summary…") plus leading separators.
        var rest = Substring(text.dropFirst(title.count))
        rest = rest.drop { " \t\n-–—:|·•".contains($0) }
        if let m = rest.range(of: #"^\d{4}-\d{2}-\d{2}\s*"#, options: .regularExpression) {
            rest = rest[m.upperBound...]
        }
        let cleaned = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only use the stripped version if something substantive remains.
        return cleaned.isEmpty ? text : cleaned
    }
}

/// Web search for Notchi Balance, run by the Notchi gateway (`POST /v1/search`)
/// and billed to the user's Notchi balance per search. The gateway runs Exa
/// through Cloudflare AI Gateway. Picked as `SearchBackend.notchi`.
struct NotchiSearchProvider: SearchProvider {
    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard let query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        // A failed Notchi search (no balance, gateway down) goes to the keyless
        // AnySearch, so the turn still gets results.
        let results: [NoNoAccount.SearchResult]
        do {
            results = try await NoNoAccount.shared.search(query)
        } catch {
            return try await AnySearchProvider().search(input)
        }
        guard !results.isEmpty else { return (SearchMiss.modelText(query: query), []) }

        let blocks = results.enumerated().map { (i, r) -> String in
            let date = r.date.map { " (\($0.prefix(10)))" } ?? ""
            let snippet = SearchSnippet.clean(r.description.trimmingCharacters(in: .whitespacesAndNewlines))
            return "[\(i + 1)] \(r.title)\(date)\n   \(snippet)\n   \(r.url)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = results.compactMap { r in
            guard !seen.contains(r.url) else { return nil }
            seen.insert(r.url)
            return WebSource(title: r.title, url: r.url, date: r.date.map { String($0.prefix(10)) })
        }
        return (text, sources)
    }
}

/// Provider-agnostic web search via **AnySearch**
/// (`https://api.anysearch.com/v1/search`). AnySearch supports anonymous REST
/// access, so this tool is active as soon as the backend is selected; an optional
/// `ANYSEARCH_API_KEY` / stored key is sent as a Bearer token for higher limits.
/// The unified endpoint routes an untagged query to the appropriate sources and
/// returns both compact snippets and cleaned page content.
///
/// When AnySearch fails or finds nothing, the same query goes to Parallel
/// (`ParallelSearchProvider`), which is also keyless. If Parallel fails too,
/// AnySearch's own result or error stands.
struct AnySearchProvider: SearchProvider {

    private static let endpoint = URL(string: "https://api.anysearch.com/v1/search")!
    private static let timeout: TimeInterval = 15
    private static let maxResults = 6

    func search(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        guard let query = (input["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        do {
            let result = try await anySearch(query)
            guard result.sources.isEmpty,
                  let backup = try? await ParallelSearchProvider.search(query),
                  !backup.sources.isEmpty else { return result }
            return backup
        } catch {
            guard let backup = try? await ParallelSearchProvider.search(query),
                  !backup.sources.isEmpty else { throw error }
            return backup
        }
    }

    private func anySearch(_ query: String) async throws -> (text: String, sources: [WebSource]) {
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = APIKeyStore.currentAnySearchKey() {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "query": query,
            "max_results": Self.maxResults,
            "format": "json",
        ])

        let data = try await SearchServiceError.fetch(req, service: "AnySearch")
        let dates = await Self.pageDates(data)
        return try Self.parse(data, query: query, dates: dates)
    }

    /// AnySearch results carry no date, so "today's AI news" was being dated
    /// from snippets. Each result page states its own (`ReadPageTool.publishedDate`);
    /// the pages are read side by side, each given 3 seconds, and one that
    /// doesn't answer in time simply has no date.
    private static func pageDates(_ data: Data) async -> [String: String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = (obj["data"] as? [String: Any])?["results"] as? [[String: Any]] else { return [:] }
        let urls = results.prefix(maxResults).compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
            .filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        return await withTaskGroup(of: (String, String?).self) { group in
            for url in urls {
                group.addTask {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 3
                    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                                 forHTTPHeaderField: "User-Agent")
                    guard let (body, _) = try? await ProxyConfig.urlSession.data(for: req) else { return (url.absoluteString, nil) }
                    let html = String(decoding: body.prefix(400_000), as: UTF8.self)
                    return (url.absoluteString, ReadPageTool.publishedDate(in: html))
                }
            }
            var out: [String: String] = [:]
            for await (url, date) in group { if let date { out[url] = date } }
            return out
        }
    }

    /// Parse `{ code, message, data: { results: [{title,url,snippet,content}] } }`
    /// into the same model text + source badges used by the other searchers.
    private static func parse(_ data: Data, query: String, dates: [String: String] = [:]) throws -> (text: String, sources: [WebSource]) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SearchServiceError(service: "AnySearch", detail: "unreadable response")
        }
        if let code = obj["code"] as? NSNumber, code.intValue != 0 {
            let message = (obj["message"] as? String) ?? "API error \(code.intValue)"
            throw SearchServiceError(service: "AnySearch", detail: message)
        }
        guard let payload = obj["data"] as? [String: Any],
              let results = payload["results"] as? [[String: Any]], !results.isEmpty else {
            return (SearchMiss.modelText(query: query), [])
        }

        let top = results.prefix(maxResults)
        let blocks = top.enumerated().map { (i, r) -> String in
            let title = (r["title"] as? String) ?? "(untitled)"
            let link = (r["url"] as? String).flatMap { $0.isEmpty ? nil : "\n   \($0)" } ?? ""
            let snippet = SearchSnippet.clean(snippetText(from: r))
            let date = (r["url"] as? String).flatMap { dates[$0] }.map { " (\($0))" } ?? ""
            return "[\(i + 1)] \(title)\(date)\n   \(snippet)\(link)"
        }
        let text = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = r["url"] as? String,
                  let scheme = URL(string: link)?.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !seen.contains(link) else { return nil }
            seen.insert(link)
            return WebSource(title: (r["title"] as? String) ?? link, url: link, date: dates[link])
        }
        return (text, sources)
    }

    private static func snippetText(from result: [String: Any]) -> String {
        for key in ["snippet", "content"] {
            if let value = result[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }
}

/// Keyless web search on Parallel's hosted MCP server
/// (`https://mcp.parallel.ai/mcp`), used only as AnySearch's backup.
/// The server answers a bare `tools/call` with no `initialize` and no session,
/// so one POST is one search. The reply is an SSE `message` event (or plain
/// JSON) whose `result.content[0].text` is a JSON string:
/// `{ results: [{ url, title, publish_date, excerpts: [String] }] }`.
/// Anonymous limits are not published.
enum ParallelSearchProvider {
    private static let endpoint = URL(string: "https://mcp.parallel.ai/mcp")!
    private static let timeout: TimeInterval = 15
    private static let maxResults = 6
    private static let service = "Parallel"

    static func search(_ query: String) async throws -> (text: String, sources: [WebSource]) {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "web_search",
                "arguments": ["objective": query, "search_queries": [query]],
            ],
        ])
        let data = try await SearchServiceError.fetch(req, service: service)
        return try parse(data, query: query)
    }

    /// The JSON-RPC message in an SSE body (the `data:` line carrying `"id"`),
    /// or the body itself when it is plain JSON.
    private static func rpcMessage(_ data: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return obj }
        let body = String(decoding: data, as: UTF8.self)
        for line in body.split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
               obj["id"] != nil {
                return obj
            }
        }
        return nil
    }

    static func parse(_ data: Data, query: String) throws -> (text: String, sources: [WebSource]) {
        guard let message = rpcMessage(data) else {
            throw SearchServiceError(service: service, detail: "unreadable response")
        }
        if let error = message["error"] as? [String: Any] {
            throw SearchServiceError(service: service, detail: (error["message"] as? String) ?? "JSON-RPC error")
        }
        guard let result = message["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else {
            throw SearchServiceError(service: service, detail: "unreadable response")
        }
        if (result["isError"] as? Bool) == true {
            throw SearchServiceError(service: service, detail: String(text.prefix(200)))
        }
        guard let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw SearchServiceError(service: service, detail: "unreadable response")
        }
        let results = (inner["results"] as? [[String: Any]]) ?? []
        let top = results.prefix(maxResults).filter {
            guard let link = $0["url"] as? String,
                  let scheme = URL(string: link)?.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        }
        guard !top.isEmpty else { return (SearchMiss.modelText(query: query), []) }

        let blocks = top.enumerated().map { (i, r) -> String in
            let title = (r["title"] as? String) ?? "(untitled)"
            let link = (r["url"] as? String) ?? ""
            let snippet = SearchSnippet.clean(((r["excerpts"] as? [String]) ?? []).joined(separator: "\n"))
            let date = (r["publish_date"] as? String).map { " (\($0.prefix(10)))" } ?? ""
            return "[\(i + 1)] \(title)\(date)\n   \(snippet)\n   \(link)"
        }
        let modelText = "Web search results for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = top.compactMap { r in
            guard let link = r["url"] as? String, seen.insert(link).inserted else { return nil }
            return WebSource(title: (r["title"] as? String) ?? link, url: link,
                             date: (r["publish_date"] as? String).map { String($0.prefix(10)) })
        }
        return (modelText, sources)
    }
}

extension APIKeyStore.SearchBackend {
    /// The only backend-to-implementation wiring point. Capability definition,
    /// prompts, registries, harness logic, and MCP exposure stay unchanged when
    /// another provider is added.
    var searchProvider: any SearchProvider {
        switch self {
        case .notchi:    return NotchiSearchProvider()
        case .exa:       return ExaSearchProvider()
        case .keenable:  return KeenableSearchProvider()
        case .anysearch: return AnySearchProvider()
        case .deepseek:  return DeepSeekSearchProvider()
        }
    }
}

/// Fetches one web page and returns its readable text. The companion to web
/// search: search surfaces *which* page has the answer (title + short snippet),
/// but the snippet often doesn't contain the specific fact the user asked for.
/// Rather than re-search with a reworded query (the runaway loop `runFacts`
/// fights), the model calls `read_page` on the most promising result and reads the
/// actual page. Input is a single `url` string — normally one the model just saw
/// in a search result. HTML is stripped to plain text and truncated to a few KB so
/// a long article doesn't blow the reply budget.
///
/// Read-only and same-shape as the rest of the surface: no cookies, no JS, a hard
/// timeout, and it only follows `http(s)` — a bad/blocked/oversized page comes back
/// as a short error string the model can adapt to, never a thrown turn-killer.
struct ReadPageTool: NotchTool {
    let name = "read_page"
    let description = """
    Fetches a page and returns its readable text. Use after a search when a \
    snippet is too short. Pass the http(s) URL. A page that needs JavaScript \
    (x.com, single-page apps) or answers with a browser check (Cloudflare) is \
    read in the cloud browser when the cloud machine is on, in the same call: \
    do not open it again with cloud_machine. A public GitHub Actions page (a run, or a \
    workflow's list of runs) comes back as each job's result and its error. \
    If it can't be fetched, say so.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "url": ["type": "string", "description": "The full http(s) URL of the page to read."]
        ],
        "required": ["url"],
    ]

    private static let timeout: TimeInterval = 15
    /// Cap the extracted text so one long article can't swallow the reply budget.
    /// ~8k characters is a few pages of prose — enough to hold the answer, small
    /// enough to leave the model room to actually respond.
    private static let maxChars = 8000
    /// Refuse to download an enormous body (a media file, a huge page) — we only
    /// want text, and streaming megabytes just to throw them away wastes time.
    private static let maxBytes = 2_000_000

    func execute(_ input: [String: Any]) async throws -> String {
        guard let raw = (input["url"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "Error: no url provided."
        }
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Error: \"\(raw)\" is not a valid http(s) URL."
        }

        if let actions = await Self.githubActions(url) { return "Content of \(raw):\n\n\(actions)" }

        var req = URLRequest(url: url)
        req.timeoutInterval = Self.timeout
        // A real UA — some sites 403 the default URLSession agent.
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await ProxyConfig.urlSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return "Error: no response from \(url.host ?? raw)."
            }
            guard (200..<300).contains(http.statusCode) else {
                // A 403 or 503 whose body is a browser-check page means the
                // site wants a script-running browser, not that the page is
                // gone or private. On 2026-12-08 linux.do answered this way and
                // the reply told the user the post "returned 403".
                if let wall = Self.browserCheck(data) {
                    // read_page owns the whole read: the cloud browser is
                    // tried here, in this call, as for pages that need
                    // JavaScript. On 2026-12-22 03:48 this branch returned an
                    // error that pointed to cloud_machine; the model opened
                    // linux.do there, waited out the check, and still had to
                    // find the facts elsewhere. `CloudBrowserCDP.run` skips a
                    // host whose check stopped it in the last day and returns
                    // that record instead.
                    if CloudMachineAccount.isAvailable {
                        return await Self.rendered(url, raw: raw, wall: wall)
                    }
                    return "Error: \(url.host ?? raw) answered with \(wall)'s browser check page "
                        + "(HTTP \(http.statusCode)), not the page: it was not read. The page is not known "
                        + "to be missing or private. Find the same facts another way (a search for the title "
                        + "or its words, another post or site), or give the user the link."
                }
                return "Error: \(url.host ?? raw) returned HTTP \(http.statusCode)."
            }
            if data.count > Self.maxBytes {
                return "Error: \(url.host ?? raw) is too large to read (\(data.count / 1000) KB)."
            }
            // Decode as UTF-8, falling back to Latin-1 so a mis-declared page still
            // yields *something* readable rather than an empty string.
            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""
            let text = Self.extractText(from: html)
            // A page that sends plain fetches nothing or only a "turn on
            // JavaScript" notice is read in the cloud browser here, in this
            // call. On 2026-12-20 12:37 six x.com profiles were asked for in
            // one round, all six came back as that error, and all six were
            // opened again with cloud_machine; at 18:14 one x.com post took
            // read_page, web_search and cloud_machine. The plain fetch decides
            // nothing about such a page, so the tool itself goes on.
            if text.isEmpty || Self.scriptRequired(text) != nil, CloudMachineAccount.isAvailable {
                return await Self.rendered(url, raw: raw)
            }
            guard !text.isEmpty else {
                return "The page at \(url.host ?? raw) had no readable text (it may be a "
                     + "media file or rendered entirely by JavaScript). Do not fabricate its "
                     + "contents."
            }
            // A page that sends plain fetches only a "turn on JavaScript"
            // notice was returned as content. On 2026-12-19 12:32 seven x.com
            // profiles came back as that notice; the model then opened all
            // seven again in the cloud browser, as it did every daily round.
            if let notice = Self.scriptRequired(text) {
                return "Error: \(url.host ?? raw) sent only its \"\(notice)\" notice to this plain fetch, "
                    + "not the page: it was not read here, and no other page on \(url.host ?? raw) will "
                    + "read here either. A browser that runs scripts reads it (cloud_machine action=browse "
                    + "when that tool is listed); open the rest of this site's pages there directly. "
                    + "Do not fabricate its contents."
            }
            let clipped = text.count > Self.maxChars
                ? String(text.prefix(Self.maxChars)) + "\n\n[…page truncated…]"
                : text
            // The page's own date, from its metadata: search results carry
            // none, and "today's news" was being dated from the snippet.
            let dated = Self.publishedDate(in: html).map { "Published: \($0) (from the page's metadata)\n" } ?? ""
            return "Content of \(raw):\n\(dated)\n\(clipped)"
        } catch {
            return "Error fetching \(url.host ?? raw): \(error.localizedDescription)"
        }
    }

    /// `/<owner>/<repo>/actions/runs/<id>` and `/actions/workflows/<file>` of
    /// github.com, as the API paths that hold what the page shows.
    static func githubActionsPath(_ url: URL) -> (repo: String, run: String?, workflow: String?)? {
        guard let host = url.host?.lowercased(), host == "github.com" || host == "www.github.com" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 5, parts[2] == "actions" else { return nil }
        let repo = "\(parts[0])/\(parts[1])"
        if parts[3] == "runs", parts[4].allSatisfy(\.isNumber) { return (repo, parts[4], nil) }
        if parts[3] == "workflows" { return (repo, nil, parts[4]) }
        return nil
    }

    /// A public GitHub Actions page. Its HTML draws the job list and the error
    /// lines with scripts, so a plain fetch has neither; GitHub's public API
    /// has both without a sign-in. Nil for any other page, a private
    /// repository or a failed request: the page is then fetched as usual.
    private static func githubActions(_ url: URL) async -> String? {
        guard let path = githubActionsPath(url) else { return nil }
        func get(_ suffix: String) async -> Any? {
            guard let api = URL(string: "https://api.github.com/repos/\(path.repo)/\(suffix)") else { return nil }
            var req = URLRequest(url: api)
            req.timeoutInterval = timeout
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await ProxyConfig.urlSession.data(for: req),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
        func result(_ item: [String: Any]) -> String {
            item["conclusion"] as? String ?? item["status"] as? String ?? "unknown"
        }
        if let workflow = path.workflow {
            guard let body = await get("actions/workflows/\(workflow)/runs?per_page=8") as? [String: Any],
                  let runs = body["workflow_runs"] as? [[String: Any]], !runs.isEmpty else { return nil }
            return "Latest runs of \(workflow), newest first. Read a run's own page for its jobs and errors:\n"
                + runs.map { run in
                    "- \(run["created_at"] as? String ?? "") \(result(run)): \(run["display_title"] as? String ?? "") "
                        + "\(run["html_url"] as? String ?? "")"
                }.joined(separator: "\n")
        }
        guard let id = path.run, let body = await get("actions/runs/\(id)/jobs?per_page=50") as? [String: Any],
              let jobs = body["jobs"] as? [[String: Any]], !jobs.isEmpty else { return nil }
        var lines = ["Jobs of this GitHub Actions run:"]
        for job in jobs {
            let outcome = result(job)
            lines.append("- \(job["name"] as? String ?? "job"): \(outcome)")
            guard !["success", "skipped", "neutral", "queued", "in_progress"].contains(outcome) else { continue }
            let steps = (job["steps"] as? [[String: Any]] ?? []).filter { $0["conclusion"] as? String == "failure" }
            lines += steps.map { "  failed step: \($0["name"] as? String ?? "")" }
            guard let jobID = job["id"] as? Int,
                  let notes = await get("check-runs/\(jobID)/annotations") as? [[String: Any]] else { continue }
            lines += notes.filter { $0["annotation_level"] as? String == "failure" }
                .compactMap { $0["message"] as? String }.prefix(5)
                .map { "  error: \($0.prefix(600))" }
        }
        return String(lines.joined(separator: "\n").prefix(maxChars))
    }

    /// One cloud-browser read at a time: calls in one round run in parallel,
    /// and parallel starts of the machine's Chromium stop each other.
    private actor RenderQueue {
        func run(_ job: [String: Any]) async throws -> String { try await CloudBrowserCDP.run(job) }
    }
    private static let renderQueue = RenderQueue()

    /// The page's whole text from the cloud browser (op `read`: a tab of its
    /// own, closed afterwards, so the tab a cloud_machine task works in stays).
    static func rendered(_ url: URL, raw: String, wall: String? = nil) async -> String {
        let host = url.host ?? raw
        let why = wall.map { "the plain fetch got \($0)'s browser check page" }
            ?? "the plain fetch got only its \"enable JavaScript\" notice"
        do {
            let out = try await renderQueue.run(["op": "read", "url": url.absoluteString])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("Error:") || out.hasPrefix("[stopped") {
                // The ledger's history goes with a check-page stop, so the
                // next round and other threads see the same facts.
                let history = out.contains("The cloud browser stayed on") ? "" : BrowserCheckLedger.note(host: host).map { " \($0)" } ?? ""
                return out + " (\(why).)\(history) Do not open it with cloud_machine either: that is the same "
                    + "browser. Find the same facts another way (a search for the title or its words, another "
                    + "post or site), or give the user the link. Do not fabricate its contents."
            }
            let body = out.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(2)
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else {
                return "The page at \(host) had no readable text in the cloud browser either. "
                    + "Do not fabricate its contents."
            }
            let clipped = body.count > maxChars * 2
                ? String(body.prefix(maxChars * 2)) + "\n\n[…page truncated…]"
                : body
            return "Content of \(raw) (read in the cloud browser; \(why)):\n\n" + clipped
        } catch {
            return "Error: \(host) was not read: \(why), and the cloud browser did not read it "
                + "(\(error.localizedDescription)). Do not fabricate its contents."
        }
    }

    /// The phrase of a page whose whole readable text asks for JavaScript
    /// (x.com, many single-page apps), or nil. Only short texts count: an
    /// article that mentions JavaScript in passing is content.
    static func scriptRequired(_ text: String) -> String? {
        guard text.count < 1500 else { return nil }
        let lower = text.lowercased()
        let phrases = ["javascript is not available", "javascript is disabled", "enable javascript",
                       "requires javascript", "turn on javascript", "javascript must be enabled",
                       "javascript to run this app", "enable js", "启用 javascript", "启用javascript",
                       "开启 javascript", "开启javascript"]
        return phrases.first { lower.contains($0) }.map { _ in "enable JavaScript" }
    }

    /// The service whose browser-check page this body is, or nil. Same markers
    /// as `interstitial` in the cloud browser script.
    static func browserCheck(_ data: Data) -> String? {
        let head = String(decoding: data.prefix(60_000), as: UTF8.self)
        let lower = head.lowercased()
        if lower.contains("_cf_chl_opt") || lower.contains("<title>just a moment")
            || lower.contains("<title>attention required") { return "Cloudflare" }
        if lower.contains("vercel security checkpoint") { return "Vercel" }
        if lower.contains("ddos-guard") && lower.contains("<title>") { return "DDoS-Guard" }
        return nil
    }

    /// The publication date a page states about itself — `article:published_time`
    /// and the like, JSON-LD `datePublished`, or the first `<time datetime>` —
    /// as YYYY-MM-DD. Nil when it states none.
    static func publishedDate(in html: String) -> String? {
        let head = String(html.prefix(400_000))
        let patterns = [
            #"<meta[^>]+(?:property|name|itemprop)=["'](?:article:published_time|og:published_time|datePublished|pubdate|publishdate|date|DC\.date\.issued|parsely-pub-date)["'][^>]*content=["']([^"']+)["']"#,
            #"<meta[^>]+content=["']([^"']+)["'][^>]*(?:property|name|itemprop)=["'](?:article:published_time|og:published_time|datePublished|pubdate|publishdate)["']"#,
            #""datePublished"\s*:\s*"([^"]+)""#,
            #"<time[^>]+datetime=["']([^"']+)["']"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
                  let r = Range(m.range(at: 1), in: head) else { continue }
            // Only the day: "2026-10-14T08:30:00+08:00" → "2026-10-14".
            let value = String(head[r])
            if let day = value.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) {
                return String(value[day])
            }
        }
        return nil
    }

    /// Strip HTML to readable plain text. Not a full parser — a pragmatic cleaner:
    /// drop `<script>`/`<style>`/`<head>` wholesale (their contents are never
    /// prose), turn block-level tags into newlines so paragraphs survive, remove the
    /// remaining tags, decode the handful of entities that actually show up, then
    /// collapse the runaway whitespace that stripping leaves behind.
    static func extractText(from html: String) -> String {
        var s = html
        // Remove whole non-content elements, contents and all. `(?s)` (dotall) is
        // load-bearing: these blocks span newlines in every real page, and without
        // it `.` stops at line breaks and the script/style innards leak into the
        // extracted text (verified against NSRegularExpression's default).
        for tag in ["script", "style", "head", "noscript", "svg", "template"] {
            s = s.replacingOccurrences(
                of: "(?s)<\(tag)\\b[^>]*>.*?</\(tag)>",
                with: " ",
                options: [.regularExpression, .caseInsensitive])
        }
        // Block-level tags → newline, so paragraph/heading/list structure survives
        // as line breaks instead of words running together.
        s = s.replacingOccurrences(
            of: "<(br|/p|/div|/li|/h[1-6]|/tr|/table|/section|/article|p|div|li|h[1-6]|tr)\\b[^>]*>",
            with: "\n",
            options: [.regularExpression, .caseInsensitive])
        // Strip every remaining tag.
        s = s.replacingOccurrences(
            of: "<[^>]+>", with: " ", options: .regularExpression)
        // Decode the entities that actually appear in prose. Ordered array, not a
        // dictionary: `&amp;` must decode LAST or a literal `&amp;lt;` (a page
        // displaying the text "&lt;") double-decodes into `<` — and a dictionary's
        // iteration order would make that a coin flip per run.
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&mdash;", "—"),
            ("&ndash;", "–"), ("&hellip;", "…"), ("&rsquo;", "'"), ("&lsquo;", "'"),
            ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}"),
            ("&amp;", "&"),
        ]
        for (ent, ch) in entities { s = s.replacingOccurrences(of: ent, with: ch) }
        // Numeric entities (&#123; / &#x1F600;) → their scalar.
        s = decodeNumericEntities(s)
        // Collapse whitespace: many spaces/tabs → one space; 3+ newlines → two
        // (keep a paragraph break, drop the rest). Trim each line's edges.
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        s = lines.joined(separator: "\n")
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Replace `&#NNN;` / `&#xHHH;` numeric character references with their scalar.
    private static func decodeNumericEntities(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        var out = ""
        var rest = Substring(s)
        while let amp = rest.range(of: "&#") {
            out += rest[..<amp.lowerBound]
            let after = rest[amp.upperBound...]
            guard let semi = after.firstIndex(of: ";") else {
                out += rest[amp.lowerBound...]; return out
            }
            let body = after[..<semi]
            let scalarValue: UInt32?
            if let f = body.first, f == "x" || f == "X" {
                scalarValue = UInt32(body.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(body, radix: 10)
            }
            if let v = scalarValue, let scalar = Unicode.Scalar(v) {
                out.append(Character(scalar))
            } else {
                out += "&#\(body);"  // not a valid ref — leave it be
            }
            rest = after[after.index(after: semi)...]
        }
        out += rest
        return out
    }
}

// MARK: - Shell (run_shell)

/// Which commands ask the user before they run. Everything else runs directly.
///
/// Only what carries a large risk asks: data destroyed for good, a credential
/// read, history rewritten on a remote, a message or mail sent, administrator
/// rights, disks and boot state. Network calls run without asking, uploads
/// included (`curl -X POST -d …`), unless they name a credential store; so does
/// a plain `git push`. A plain `rm`, `rmdir` or `unlink` runs without asking, because
/// `ShellRunner` defines them to move their files to the Trash; a deletion the
/// shell function does not catch (`xargs rm`, `/bin/rm`, `sh -c "rm …"`,
/// `find -delete`) still asks.
///
/// This is a lexical check on the command text, not a security boundary: a
/// command can hide a deletion inside `python -c` or a script file and pass.
enum ShellRisk {
    /// Commands that erase file contents outright.
    private static let fileErasers: Set<String> = ["srm", "shred", "truncate", "dd", "mkfs", "newfs"]
    /// Deletions the Trash functions in `ShellRunner.prelude` replace, when
    /// they are the command a segment runs.
    private static let deletions: Set<String> = ["rm", "rmdir", "unlink"]
    /// Prefixes that run the word after them.
    private static let wrappers: Set<String> = [
        "xargs", "env", "command", "builtin", "noglob", "nohup", "time", "exec", "nice",
    ]
    /// Credential stores. Reading one is as sensitive as deleting a file.
    static let credentialPaths = [
        ".ssh", ".aws", ".gnupg", ".netrc", ".config/gh", "keychains",
        "id_rsa", "id_ed25519",
    ]

    /// What an `osascript` command does to the world outside this Mac, when it
    /// does something that cannot be taken back: a message or mail sent, the
    /// Trash emptied, an item deleted.
    enum ScriptAction: Equatable {
        case message(to: String?, text: String?)
        case mail
        case emptyTrash
        case delete
    }

    /// Lexical, like the rest of this check: an AppleScript line that sends,
    /// empties the Trash or deletes. `do shell script` runs a shell command this
    /// check never sees, so it counts as `.delete`-grade too.
    static func scriptAction(_ command: String) -> ScriptAction? {
        let lowered = command.lowercased()
        guard lowered.contains("osascript") else { return nil }
        if lowered.contains("empty trash") || lowered.contains("empty the trash") { return .emptyTrash }
        if lowered.contains("send ") {
            if lowered.contains("\"messages\"") || lowered.contains("buddy") || lowered.contains("participant") {
                return messageAction(command)
            }
            return .mail
        }
        if lowered.contains("delete ") || lowered.contains("do shell script") { return .delete }
        return nil
    }

    /// Recipient and text from `send "…" to buddy|participant "…"`, when the
    /// script names them inline. The quotes inside `-e "…"` arrive escaped.
    private static func messageAction(_ command: String) -> ScriptAction {
        let plain = command.replacingOccurrences(of: "\\\"", with: "\"")
        let pattern = #"send\s+"((?:[^"\\]|\\.)*)"\s+to\s+(?:buddy|participant)\s+"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = regex.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)),
              let text = Range(m.range(at: 1), in: plain), let to = Range(m.range(at: 2), in: plain) else {
            return .message(to: nil, text: nil)
        }
        return .message(to: String(plain[to]), text: String(plain[text]))
    }

    /// What an `osascript` delete would remove, for its confirmation card: each
    /// `POSIX file "…"` it names, with a folder's first few items and sizes.
    /// The card used to show only the script, and a user approved the delete of
    /// a folder that held the presentation the model had just built (2026-10-25).
    static func deletionPreview(_ command: String) -> String {
        guard scriptAction(command) == .delete,
              let regex = try? NSRegularExpression(pattern: #"POSIX file \\?"([^"\\]+)\\?""#) else { return "" }
        let plain = command
        let fm = FileManager.default
        let sizes = ByteCountFormatter()
        sizes.countStyle = .file
        func size(_ url: URL) -> String {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sizes.string(fromByteCount: Int64(bytes))
        }
        var lines: [String] = []
        for match in regex.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).prefix(3) {
            guard let r = Range(match.range(at: 1), in: plain) else { continue }
            let path = (String(plain[r]) as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: path)
            let shown = (path as NSString).abbreviatingWithTildeInPath
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isFolder) else { continue }
            guard isFolder.boolValue else {
                lines.append("\(shown) (\(size(url)))")
                continue
            }
            let items = ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey],
                                                      options: [.skipsHiddenFiles])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            lines.append(shown + "/")
            for item in items.prefix(6) { lines.append("  \(item.lastPathComponent) (\(size(item)))") }
            if items.count > 6 { lines.append("  + \(items.count - 6)") }
        }
        return lines.joined(separator: "\n")
    }

    /// A refusal for an `osascript` that asks Mail for messages without a
    /// `date received >` bound. Mail answers one Apple event at a time and
    /// keeps working on a query after its caller gives up, so one scan of an
    /// 11,000-message inbox (`repeat with m in messages of inbox`, `whose read
    /// status is false`) held Mail for minutes, and every Mail call after it
    /// timed out too (2026-11-09).
    /// A refusal for an `osascript` that reads Mail's messages, applied only
    /// while the Gmail connector is connected. On 2026-11-27 a sign-up read its
    /// verification mail this way with the connector connected; read_mail
    /// reads Gmail through it in about 2 s. Without the connector, Apple Mail
    /// is the user's mail and osascript stays allowed.
    /// `connectors`: the mail connectors connected right now, by display name.
    static func mailByScript(_ command: String, connectors: [String]) -> String? {
        guard !connectors.isEmpty else { return nil }
        let lowered = command.lowercased()
        guard lowered.contains("osascript"), lowered.contains("\"mail\""),
              lowered.contains("message") || lowered.contains("inbox") else { return nil }
        let names = connectors.joined(separator: " and ")
        return """
        Not run: \(names) is connected, and Apple Mail only sees the accounts added to it. \
        mail action=codes reads \(names) \
        and Apple Mail together and returns the last minutes' codes and links in one call; \
        for other searches use the \(names) connector's tools.
        """
    }

    /// A refusal for a command that reads the keys Notchi stores or the
    /// passwords saved on this Mac.
    static func credentialHunt(_ command: String) -> String? {
        let lowered = command.lowercased()
        // Keys Notchi keeps in its own defaults (`api_key.*`). A model read the
        // InstaBox key this way and called the API around a missing tool
        // (2026-11-03), and the nono key to call the connector proxy itself
        // (2026-12-03).
        if lowered.contains("defaults"), lowered.contains("api_key") {
            return """
            Not run: this reads the keys Notchi stores. Use the tools that need them \
            (load_tools app=… for a connected app); they send the key themselves. If no tool \
            can do it, tell the user what is missing and go on with the rest.
            """
        }
        // The passwords the user saved on this Mac. On 2026-11-28 a sign-up on
        // the cloud machine ran `security find-internet-password -s outlook.com`
        // and copied Chrome's `Login Data` to /tmp.
        if readsSavedPasswords(lowered) {
            return """
            Not run: this reads passwords saved on this Mac. When you need a login, ask for it \
            with the credentials tool if you have it (the user types it and you get a \
            reference); otherwise ask the user to sign in themselves.
            """
        }
        return nil
    }

    static func unboundedMailQuery(_ command: String) -> String? {
        let lowered = command.lowercased()
        guard lowered.contains("osascript"), lowered.contains("\"mail\""),
              lowered.contains("messages"), !lowered.contains("date received >") else { return nil }
        return """
        Not run: this asks Mail about every message in a mailbox, which keeps Mail busy for \
        minutes and makes later Mail calls time out. Use the mail tool (action=codes for a \
        verification code, unread, search). In osascript, select by \
        `messages of inbox whose date received > ((current date) - 30 * minutes)` first, \
        and read properties of that list in one statement, not in a loop. If the mail is \
        not in Apple Mail (Gmail, Outlook), emit the connector card for that app so the \
        user can connect it; do not answer that you cannot read their mail.
        """
    }

    /// A refusal for an `osascript` that walks or clicks another app's window
    /// through System Events. On 2026-11-12 a model installed an app and spent
    /// 12 calls listing `entire contents` and `UI elements` of its windows to
    /// reach one button, then asked the user to click it anyway. Clicking menu
    /// items by name stays allowed.
    static func windowScripting(_ command: String) -> String? {
        let lowered = command.lowercased()
        guard lowered.contains("osascript"), lowered.contains("system events") else { return nil }
        let walks = ["entire contents", "ui element", "click button", "click checkbox",
                     "click radio button", "click pop up button"]
        guard walks.contains(where: lowered.contains) else { return nil }
        return """
        Not run: run_shell does not click or read controls inside another app's window. \
        Use mac_control (action=run with the steps); \
        load it with load_tools when it is not in your tools.
        """
    }

    /// True when the command deletes files on this Mac in a way the Trash
    /// functions in `ShellRunner.prelude` cannot catch. Everything else runs
    /// without a card.
    static func needsConfirmation(_ command: String) -> Bool {
        let lowered = command.lowercased()
        switch scriptAction(command) {
        case .emptyTrash: return true
        case .delete where lowered.contains("posix file") || lowered.contains("\"finder\""): return true
        default: break
        }
        let separators = CharacterSet(charactersIn: ";|&\n(){}`")
        // A heredoc body is input to the command before it, not shell. Python's
        // `int(dd)` in one read as `dd` and asked to run a calendar import
        // (2026-12-02).
        for segment in withoutHeredocBodies(command).components(separatedBy: separators) {
            let raw = segment.split(whereSeparator: { $0 == " " || $0 == "\t" })
            let words = raw.map(word)
            guard let at = commandIndex(in: words) else { continue }
            let name = words[at]
            let rest = words[(at + 1)...]
            // `dd` erases only what its `of=` names; without one it copies to stdout.
            if fileErasers.contains(name), name != "dd" || raw[(at + 1)...].contains(where: { $0.hasPrefix("of=") }) {
                return true
            }
            if name == "diskutil", rest.contains(where: { $0.hasPrefix("erase") || $0 == "partitiondisk" }) {
                return true
            }
            if deletions.contains(name),
               at > 0 && words[..<at].contains(where: wrappers.contains)
                || raw[at].contains("/") {
                return true
            }
            if name != "git", rest.contains(where: deletions.contains) { return true }
            if name == "git",
               rest.contains("clean") || (rest.contains("reset") && rest.contains("--hard")) {
                return true
            }
            if name == "find" {
                if rest.contains("-delete") { return true }
                for (i, w) in rest.enumerated() where ["-exec", "-execdir", "-ok"].contains(w) {
                    let next = rest.index(rest.startIndex, offsetBy: i + 1)
                    if next < rest.endIndex,
                       fileErasers.contains(rest[next]) || deletions.contains(rest[next]) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// The command with each heredoc body (`<<EOF` … `EOF`, `<<-'X'` … `X`)
    /// removed; the line that opens it stays.
    static func withoutHeredocBodies(_ command: String) -> String {
        guard command.contains("<<"),
              let opener = try? NSRegularExpression(pattern: #"(?<!<)<<(?!<)(-?)\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2"#)
        else { return command }
        var out: [Substring] = []
        var pending: [(word: String, tabs: Bool)] = []
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let open = pending.first {
                let text = open.tabs ? String(line.drop(while: { $0 == "\t" })) : String(line)
                if text == open.word { pending.removeFirst() }
                continue
            }
            out.append(line)
            let s = String(line)
            for m in opener.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                guard let w = Range(m.range(at: 3), in: s), let dash = Range(m.range(at: 1), in: s) else { continue }
                pending.append((String(s[w]), !s[dash].isEmpty))
            }
        }
        return out.joined(separator: "\n")
    }

    /// True when the command reads the passwords the user saved on this Mac:
    /// the keychain through `security`, or a browser's saved-login store.
    /// `credentialHunt` refuses these.
    static func readsSavedPasswords(_ lowered: String) -> Bool {
        let keychain = #"\bsecurity\s+(find-(internet|generic)-password|dump-keychain|export)\b"#
        if lowered.range(of: keychain, options: .regularExpression) != nil { return true }
        let stores = ["login data", "logins.json", "key4.db", "keychains/", "passwords.csv"]
        return stores.contains(where: lowered.contains)
    }

    /// The word a segment actually runs: past `VAR=value` assignments, and past
    /// a wrapper and its flags.
    private static func commandIndex(in words: [String]) -> Int? {
        var i = 0
        while i < words.count {
            let w = words[i]
            if w.contains("=") && !w.hasPrefix("-") { i += 1; continue }
            if wrappers.contains(w) {
                i += 1
                while i < words.count, words[i].hasPrefix("-") { i += 1 }
                continue
            }
            return i
        }
        return nil
    }

    /// A word without its quotes or directory: `"/bin/rm"` → `rm`.
    private static func word(_ raw: Substring) -> String {
        let bare = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\\"))
        return bare.hasPrefix("-") ? bare : (bare as NSString).lastPathComponent
    }
}

/// Runs one command in zsh and returns what the model reads: the exit code and
/// the combined stdout/stderr.
enum ShellRunner {
    static let defaultTimeout: TimeInterval = 30
    /// Long enough for a full build, a test suite or a dependency install.
    static let maxTimeout: TimeInterval = 600
    /// Characters of output passed on. Past `ToolOutputSpill.inlineLimit` the
    /// registry saves it to a file the model can read on.
    static let outputLimit = 800_000

    /// Defined before every command: `rm`, `rmdir` and `unlink` move their
    /// arguments to the Trash, so a deletion can be put back from Finder.
    /// Flags are dropped; a directory goes to the Trash whole. `ssh` gets
    /// options that make an unreachable or silent host fail within about 45
    /// seconds instead of holding the call to its timeout; `ssh railway.new`
    /// held one for 180 s (2026-11-09). ssh takes the first value of an
    /// option, so these win over the command's own `-o`.
    static let prelude: String = {
        let move = FileManager.default.isExecutableFile(atPath: "/usr/bin/trash")
            ? #"/usr/bin/trash "${f[@]}""#
            : #"local p; for p in "${f[@]}"; do [[ -e $p || -L $p ]] || { print -u2 "rm: $p: No such file or directory"; continue; }; mv -- "$p" ~/.Trash/"${p:t}-$(date +%s)$RANDOM"; done"#
        return """
        __notchi_trash() { local -a f; local a o=1; for a in "$@"; do if (( o )) && [[ $a == -- ]]; then o=0; elif (( o )) && [[ $a == -* ]]; then :; else f+=("$a"); fi; done; (( ${#f} )) || return 0; \(move); }
        rm() { __notchi_trash "$@"; }; rmdir() { __notchi_trash "$@"; }; unlink() { __notchi_trash "$@"; }
        ssh() { command ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 "$@"; }

        """
    }()

    /// Where background jobs write their output.
    static var jobFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi/jobs", isDirectory: true)
    }

    /// 128 and the signal's number when a signal ended it, as a shell gives it.
    private static func exitCode(_ process: Process) -> Int32 {
        process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
    }

    /// Start `command` without waiting for it. Its output goes to a log file;
    /// the result names the file and the process id.
    static func runInBackground(_ command: String) -> String {
        let fm = FileManager.default
        try? fm.createDirectory(at: jobFolder, withIntermediateDirectories: true)
        let log = jobFolder.appendingPathComponent("job-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).log")
        fm.createFile(atPath: log.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: log) else {
            return "Error: could not create the job's log file."
        }
        let process = ShellEnvironment.makeProcess(
            "/bin/zsh", ["-c", prelude + command],
            cwd: URL(fileURLWithPath: NSHomeDirectory()))
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { finished in
            let line = "\n[exit code: \(finished.terminationStatus)]\n"
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
            BackgroundJobs.shared.finish(pid: finished.processIdentifier, status: exitCode(finished))
        }
        do {
            try process.run()
        } catch {
            return "Error: the shell could not start: \(error.localizedDescription)"
        }
        BackgroundJobs.shared.register(pid: process.processIdentifier, log: log, command: command)
        // A command that ended before it was registered.
        if !process.isRunning {
            BackgroundJobs.shared.finish(pid: process.processIdentifier, status: exitCode(process))
        }
        return """
        Started in the background, pid \(process.processIdentifier). Output goes to \(log.path). \
        When it ends, its exit code and last lines come with your next tool result; to wait for it, \
        call wait_job (not sleep). If your answer is over by then, the app itself tells the user in this \
        conversation that it ended. Stop it with kill \(process.processIdentifier).
        """
    }

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var timedOut = false
        /// Bytes kept. A command that prints without end must not grow this
        /// until the timeout stops it.
        private static let cap = 1_000_000

        func append(_ chunk: Data) {
            lock.lock(); defer { lock.unlock() }
            if data.count < Self.cap { data.append(chunk.prefix(Self.cap - data.count)) }
        }
        func markTimedOut() { lock.lock(); timedOut = true; lock.unlock() }
        var snapshot: (text: String, timedOut: Bool) {
            lock.lock(); defer { lock.unlock() }
            return (String(decoding: data, as: UTF8.self), timedOut)
        }
    }

    static func run(_ command: String, timeout: TimeInterval) async -> String {
        // `-c`, not `-lc`: `makeProcess` already supplies the user's shell PATH,
        // and a login shell would print their rc banners into the output.
        let process = ShellEnvironment.makeProcess(
            "/bin/zsh", ["-c", prelude + command],
            cwd: URL(fileURLWithPath: NSHomeDirectory()))
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // No terminal: a command that prompts reads EOF and fails instead of hanging.
        process.standardInput = FileHandle.nullDevice
        let output = Output()
        let reader = pipe.fileHandleForReading
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { output.append(chunk) }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                if Task.isCancelled {
                    reader.readabilityHandler = nil
                    cont.resume(returning: "Cancelled before the command ran.")
                    return
                }
                process.terminationHandler = { finished in
                    // Resume on exit, not on the pipe closing: a child the command
                    // left running (`open`, `nohup … &`) holds the pipe open. The
                    // short wait lets the last chunk land.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                        reader.readabilityHandler = nil
                        let (text, timedOut) = output.snapshot
                        cont.resume(returning: render(text: text,
                                                      status: finished.terminationStatus,
                                                      timedOut: timedOut,
                                                      timeout: timeout))
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    reader.readabilityHandler = nil
                    cont.resume(returning: "Error: the shell could not start: \(error.localizedDescription)")
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    output.markTimedOut()
                    stop(process)
                }
            }
        } onCancel: {
            stop(process)
        }
    }

    /// Stop the shell and the children it started. `Process` puts the child in
    /// no process group of its own, so the children are signalled by parent id.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-P", "\(pid)"]
        try? pkill.run()
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    private static func render(text: String, status: Int32, timedOut: Bool,
                               timeout: TimeInterval) -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.count > outputLimit {
            let head = outputLimit * 3 / 8, tail = outputLimit - head
            let cut = body.count - outputLimit
            body = body.prefix(head) + "\n[… \(cut) characters omitted …]\n" + body.suffix(tail)
        }
        if body.isEmpty { body = "(no output)" }
        let header = timedOut
            ? "Stopped after \(Int(timeout))s without finishing."
            : "exit code: \(status)"
        return header + "\n" + body
    }
}

/// Run a shell command on the user's Mac. Runs directly unless `ShellRisk`
/// flags the command, in which case `confirm` shows the in-answer card and the
/// command runs only on the positive choice.
struct RunShellTool: NotchTool {
    static let toolName = "run_shell"
    let name = RunShellTool.toolName
    let description = """
    Runs a zsh command on the user's Mac and returns its exit code and output. \
    Use it to inspect or change things on this computer: files and folders, \
    processes and ports, system state, apps (open -a, osascript), defaults, git, \
    installed command-line tools — and to read the user's own data in Mac apps \
    through osascript: Calendar events, Reminders, Contacts, Notes, Mail, Music. \
    The working directory is the home folder. \
    There is no terminal: nothing can prompt for input, so sudo and interactive \
    programs fail. It runs as the user, not root: lsof leaves out the ports and \
    files of root's processes (VPN and proxy cores, system services) without an \
    error, so an empty result there does not mean closed; netstat -anv -p tcp lists \
    every listening port. rm, rmdir and unlink move files to the Trash. Long output \
    is saved to a file and the result shows its start, end and path. Chain \
    steps that belong together with && in one call. When analyzing large \
    spreadsheets or data files (.xlsx/.json) across multiple queries, convert \
    them once to a local CSV or SQLite cache instead of re-parsing the raw \
    file every turn. A command that runs for \
    minutes or does not end (a server, a long download, a watch) → \
    background=true: it returns at once, and its end is reported with your next \
    tool result; wait_job waits for it. Do not poll with sleep.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "command": [
                "type": "string",
                "description": "The zsh command line to run.",
            ],
            "timeout_seconds": [
                "type": "integer",
                "minimum": 1,
                "maximum": 600,
                "description": "Seconds before the command is stopped. Default 30. Builds, test suites and installs can take minutes: give them up to 600. Above 30, tell the user it is running and may take a while before you call.",
            ],
            "background": [
                "type": "boolean",
                "description": "Start it and return at once instead of waiting; the result gives the log file and pid. timeout_seconds does not apply.",
            ],
        ],
        "required": ["command"],
    ]

    /// Shows the confirmation card for a flagged command; true when the user
    /// chose to run it.
    /// Nil when nobody answered.
    let confirm: @Sendable (String) async throws -> Bool?
    static let unanswered = "The user did not answer the confirmation in time. It was not run. Do not run it, "
        + "retry it or work around it now. Say in your reply what was not done and is waiting for them."

    func execute(_ input: [String: Any]) async throws -> String {
        guard let command = (input["command"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return "Error: command is required."
        }
        var timeout = ShellRunner.defaultTimeout
        if let raw = input["timeout_seconds"] as? NSNumber {
            timeout = min(max(raw.doubleValue, 1), ShellRunner.maxTimeout)
        }
        let mailConnectors = await ConnectorMail.liveSources().map(\.title)
        if let refusal = ShellRisk.mailByScript(command, connectors: mailConnectors)
            ?? ShellRisk.unboundedMailQuery(command) { return refusal }
        if let refusal = ShellRisk.windowScripting(command) ?? ShellRisk.credentialHunt(command) { return refusal }
        if ShellRisk.needsConfirmation(command) || MessageRecipients.shared.mustAsk(command) {
            switch try await confirm(command) {
            case true?: break
            case false?: return "The user did not approve this command. It was not run. Do not retry it."
            case nil: return Self.unanswered
            }
        }
        if (input["background"] as? Bool) == true || (input["background"] as? String) == "true" {
            return ShellRunner.runInBackground(command)
        }
        return await ShellRunner.run(command, timeout: timeout)
    }
}

// MARK: - Default registry

extension ToolRegistry {
    /// The standard tool set handed to the agent for a given provider. Built once
    /// per submit; an unconfigured/offline session can be given `ToolRegistry([])`
    /// instead to force the plain non-agent path.
    ///
    /// For most providers, real web search is NOT a tool here — it's the
    /// provider's own server-side search, injected into the request by `streamTurn`
    /// off `Provider.serverSearch` (XII-118). Two providers are client-side
    /// exceptions, both added here per provider:
    ///  • **GLM** — its in-chat `tools:[{web_search}]` path silently doesn't search
    ///    on the current account/models, so GLM uses a real
    ///    client-side `GLMSearchProvider` that hits Zhipu's standalone search API.
    ///  • **Kimi** — its builtin search needs a client-side echo, so the
    ///    `$web_search` passthrough is added so the harness can echo the call back.
    ///
    /// **Unified searcher (optional, user-chosen).** A single client-side
    /// search tool can replace every provider's native search — the server-search
    /// gate in `streamTurn` and the GLM/Kimi client tools below all defer to it.
    /// Which one is the user's choice, not a hard-coded vendor preference:
    /// `APIKeyStore.resolvedSearchBackend()` maps their picked search backend
    /// (Keenable / Exa / AnySearch / DeepSeek) to the tool that runs and enforces key
    /// requirements where applicable. When it returns `nil`, the provider's own
    /// native search (GLM client tool / Kimi echo / server-side search) stays in play.
    static func standard(for provider: Provider) -> ToolRegistry {
        var tools: [NotchTool] = [
            DateTimeTool(),
            ReadClipboardTool(),
            CalculateTool(),
            ReadPageTool(),
            OpenURLTool(),
        ]
        if let backend = APIKeyStore.resolvedSearchBackend() {
            tools.append(WebSearchTool(provider: backend.searchProvider))
        } else {
            // No client searcher picked (or the pick has no key) — the provider's
            // own native search stays in play.
            if provider == .glm {
                tools.append(WebSearchTool(provider: GLMSearchProvider()))
            }
            if provider == .kimi {
                tools.append(WebSearchTool(provider: KimiSearchProvider()))
            }
            // A provider with no search of its own (Notchi's models, DeepSeek,
            // Gemini, …) gets the keyless AnySearch, so a question about today
            // is not answered from training data alone.
            if !provider.supportsWebSearch {
                tools.append(WebSearchTool(provider: AnySearchProvider()))
            }
        }
        // Posts and videos on social platforms, through the Notchi gateway:
        // only when the user picked Notchi as the search service, so a user on
        // their own search key sends no query to the gateway.
        if APIKeyStore.resolvedSearchBackend() == .notchi {
            tools.append(SocialSearchTool())
        }
        return ToolRegistry(tools)
    }

    /// Provider-agnostic default, kept for call sites that don't yet thread a
    /// provider through (it omits any provider-specific builtin like Kimi's echo).
    static var standard: ToolRegistry { ToolRegistry([
        DateTimeTool(), ReadClipboardTool(), CalculateTool(), ReadPageTool(),
        OpenURLTool(),
    ]) }
}

// MARK: - Background tasks

/// The main conversation hands work that takes more than a few steps to a
/// background task: a sub-thread with its own context that runs on its own and
/// reports back to the main conversation when it ends. The main conversation
/// stays free to answer the user meanwhile.
struct StartTaskTool: NotchTool {
    static let toolName = "start_task"
    let name = toolName
    let description = """
    Starts a background task that does a piece of work on its own, in its own \
    sub-thread, while you keep talking with the user. Use it for work that \
    takes more than a few tool calls: research across several sources, \
    writing or changing files, a multi-step job on this Mac or the cloud \
    machine, anything that would keep the user waiting. Do not use it for a \
    quick answer, small talk, or one or two tool calls: do those yourself. \
    The task does not see this conversation. Give it the goal, the context \
    (ids, links, paths, facts and limits the user gave) and done_when (the \
    result the user gets). Do not tell it how to work: which tools, sources, \
    commands or checks to use is the task's choice, from its own tools; name a \
    method only when the user asked for that method. To continue an \
    earlier task with new work, pass its id as `task_id`. After calling it, tell the user in one \
    short line that it is running. When the task ends, its report reaches you \
    and the user; do not wait for it and do not repeat its work.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": [
                "type": "string",
                "description": "The task's name, 2 to 6 words, in the user's language.",
            ],
            "goal": [
                "type": "string",
                "description": "What the user wants done, in one or two sentences.",
            ],
            "context": [
                "type": "string",
                "description": "Ids, links, file paths, facts and limits the user gave, and content to "
                    + "write as the result only (no reasons). Not the method: no tools, sources, "
                    + "commands or verification steps unless the user named them. A fact you have "
                    + "not checked is marked \"unverified\".",
            ],
            "done_when": [
                "type": "string",
                "description": "What exists when the work is done, as the user would check it: "
                    + "the file, sheet cells, page or answer, and what it holds.",
            ],
            "task_id": [
                "type": "string",
                "description": "Optional. The id of an earlier task to continue, from the task list.",
            ],
        ],
        "required": ["title", "goal", "done_when"],
    ]

    let start: @Sendable (_ title: String, _ brief: String, _ taskID: String?) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let title = (input["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (input["task_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = Self.delegation(input)
        guard !brief.isEmpty else { throw TaskToolError(message: "goal and done_when are required") }
        return try await start(String(title.prefix(40)), brief, id?.isEmpty == true ? nil : id)
    }

    /// The task's first message: goal, context and finish line under a header
    /// that says the main conversation wrote it and that the method is the
    /// task's. A call with the old free-text `brief` still works.
    static func delegation(_ input: [String: Any]) -> String {
        func field(_ key: String) -> String {
            (input[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let goal = field("goal"), context = field("context"), done = field("done_when"), legacy = field("brief")
        guard !goal.isEmpty || !legacy.isEmpty else { return "" }
        var parts = [delegationHeader]
        if !goal.isEmpty { parts.append("Goal: \(goal)") }
        if !legacy.isEmpty { parts.append(legacy) }
        if !context.isEmpty { parts.append("Context: \(context)") }
        if !done.isEmpty { parts.append("Done when: \(done)") }
        return parts.joined(separator: "\n\n")
    }

    static let delegationHeader = "[Delegated by the user's main conversation. The goal, context and "
        + "finish line come from the user. How to do the work is yours: choose tools from their own "
        + "descriptions. A tool, source or command named below is a suggestion unless the context "
        + "says the user asked for it.]"

    /// The brief as the user reads it: without `delegationHeader`.
    static func visibleBrief(_ text: String) -> String {
        guard text.hasPrefix(delegationHeader) else { return text }
        return String(text.dropFirst(delegationHeader.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Sends a running task more instructions, or gives a finished one its next
/// piece of work.
struct MessageTaskTool: NotchTool {
    static let toolName = "message_task"
    let name = toolName
    let description = """
    Sends a message to a background task, by the id from the task list: a \
    correction, a detail the user added, a change of plan. A running task \
    reads it after its current step; a finished task starts working again on \
    it. Use it when the user says something about a task that is in the list.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "task_id": ["type": "string", "description": "The task's id from the task list."],
            "message": ["type": "string", "description": "What to tell the task, complete on its own."],
        ],
        "required": ["task_id", "message"],
    ]

    let send: @Sendable (_ taskID: String, _ message: String) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let id = (input["task_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (input["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw TaskToolError(message: "task_id is required") }
        guard !message.isEmpty else { throw TaskToolError(message: "message is required") }
        return try await send(id, message)
    }
}

/// Stops a running task.
struct StopTaskTool: NotchTool {
    static let toolName = "stop_task"
    let name = toolName
    let description = """
    Stops a running background task, by the id from the task list. Use it \
    when the user asks to stop or cancel it, or when it is no longer needed.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "task_id": ["type": "string", "description": "The task's id from the task list."],
        ],
        "required": ["task_id"],
    ]

    let stop: @Sendable (_ taskID: String) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let id = (input["task_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw TaskToolError(message: "task_id is required") }
        return try await stop(id)
    }
}

/// Reads a task's progress and recent messages.
struct ReadTaskTool: NotchTool {
    static let toolName = "read_task"
    let name = toolName
    let description = """
    Reads a background task's status, what it is doing now and its recent \
    messages, by the id from the task list. Use it when the user asks how a \
    task is going or what it found, and the list line is not enough.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "task_id": ["type": "string", "description": "The task's id from the task list."],
        ],
        "required": ["task_id"],
    ]

    let read: @Sendable (_ taskID: String) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let id = (input["task_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw TaskToolError(message: "task_id is required") }
        return try await read(id)
    }
}

/// A background task's own voice in the user's main conversation, used on
/// its judgment, before its final report.
struct TellUserTool: NotchTool {
    static let toolName = "tell_user"
    let name = toolName
    let description = """
    Sends the user a message in their main conversation now, while you keep \
    working. You decide when, the way a capable employee decides what their \
    boss wants to hear before the work is done: something that cannot be \
    undone or that went outside (submitted, sent, paid, published, an account \
    made), a result they asked for, a change of plan, a problem or a long wait \
    they should know about, a decision only they can make, or where things \
    stand when they have heard nothing for a long time on work they care \
    about. Not routine steps. Write it to the user, in their language, short: \
    the fact first, with exact numbers, ids and links.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "message": ["type": "string", "description": "The message, complete on its own."],
            "interrupt": [
                "type": "boolean",
                "description": "true when the user should look now (a decision only they can make, "
                    + "something gone wrong they must act on): it also shows a notification. "
                    + "false otherwise.",
            ],
            "awaits_reply": [
                "type": "boolean",
                "description": "true when this is a question the work waits on: it shows under the task "
                    + "and the user's answer comes back to you.",
            ],
        ],
        "required": ["message"],
    ]

    let tell: @Sendable (_ message: String, _ interrupt: Bool) async throws -> String
    /// The task's thread, whose proposal records an open question.
    var threadID: UUID? = nil

    func execute(_ input: [String: Any]) async throws -> String {
        let message = (input["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { throw TaskToolError(message: "message is required") }
        let asks = (input["awaits_reply"] as? Bool) == true
        let sent = try await tell(message, (input["interrupt"] as? Bool ?? false) || asks)
        guard asks, let threadID else { return sent }
        await MainActor.run { TaskProposals.shared.setQuestion(threadID, message) }
        return sent + " Their answer comes back to you as a new message. Go on only with work the "
            + "question does not affect; otherwise end this round with where you stopped."
    }
}

/// A decision only the user can make, sent as its own message right after the
/// answer, so it is not lost at the end of a long reply. Unlike `ask_user`, the
/// round does not wait for it.
struct QuestionAfterAnswerTool: NotchTool {
    static let toolName = "question_after_answer"
    let name = toolName
    let description = """
    Puts a question to the user as its own message, sent right after your \
    answer; you do not wait for the reply. Use it for a decision that is the \
    user's to make and that the next step depends on: which option, whether \
    to submit, send, register or pay, which account. (To stop and wait for a \
    pick before going on, use ask_user.) At most 2 questions, each answerable \
    in a few words. Do not repeat the questions in your answer.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "questions": [
                "type": "array",
                "items": ["type": "string"],
                "description": "1 or 2 questions, each complete on its own, in the user's language.",
            ],
        ],
        "required": ["questions"],
    ]

    let ask: @Sendable (_ questions: [String]) async -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let questions = (input["questions"] as? [String] ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !questions.isEmpty else { throw TaskToolError(message: "questions is required") }
        guard questions.count <= 2 else { throw TaskToolError(message: "Ask at most 2 questions.") }
        return await ask(questions)
    }
}

/// An emoji under a message of this conversation, drawn as a chip under that
/// bubble like the user's own reactions (`Turn.modelReactions`).
struct ReactToMessageTool: NotchTool {
    static let toolName = "react_to_message"
    let name = toolName
    let description = """
    Puts one emoji under a message in this conversation, as a reaction. Use it \
    now and then, not on most messages: to acknowledge a message lightly, or to \
    answer a reaction the user put on a message (the same emoji on the same \
    message is fine). `ref` names the message: the ref on a user message's \
    [sent …] line, or the ref in the note about a user's reaction. When the \
    reaction says all there is to say, end your turn with no text.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "ref": ["type": "string", "description": "The message's ref, e.g. \"3fa2c1\" or \"3fa2c1/text/2\"."],
            "emoji": ["type": "string", "description": "Exactly one emoji."],
        ],
        "required": ["ref", "emoji"],
    ]

    let react: @Sendable (_ ref: String, _ emoji: String) async -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let ref = (input["ref"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji = (input["emoji"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, !emoji.isEmpty else { return "Error: ref and emoji are required." }
        guard Self.isOneEmoji(emoji) else { return "Error: emoji must be exactly one emoji." }
        return await react(ref, emoji)
    }

    static func isOneEmoji(_ text: String) -> Bool {
        guard text.count == 1, let first = text.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation
            || (first.properties.isEmoji && text.unicodeScalars.count > 1)
            || (first.properties.isEmoji && first.value > 0x238C)
    }
}

// MARK: - Credentials

/// Passwords and keys the user typed into a credential card, or that a task
/// made for a new account. Kept in UserDefaults (not the keychain: the app is
/// self-signed, and the keychain asks for the password after every update).
/// The model only ever holds a reference, `{{cred:REF.FIELD}}`; `cloud_machine`
/// swaps it for the value on this Mac, so the value never enters the
/// conversation, the trajectory or a chat app.
enum CredentialVault {
    private static let key = "credentialVault.v1"

    /// What the card's fields hold when the user taps save, by question id.
    @MainActor private static var staged: [UUID: [String: String]] = [:]

    @MainActor static func stage(_ questionID: UUID, values: [String: String]) {
        staged[questionID] = values
    }

    @MainActor static func takeStaged(_ questionID: UUID) -> [String: String]? {
        staged.removeValue(forKey: questionID)
    }

    private static func all() -> [String: [String: Any]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Any]] ?? [:]
    }

    /// Saves `values` for `site` and returns the reference.
    static func save(site: String, values: [String: String]) -> String {
        var store = all()
        var ref = String(UUID().uuidString.lowercased().prefix(8))
        while store[ref] != nil { ref = String(UUID().uuidString.lowercased().prefix(8)) }
        store[ref] = ["site": site, "savedAt": Date().timeIntervalSince1970, "values": values]
        UserDefaults.standard.set(store, forKey: key)
        return ref
    }

    static func value(ref: String, field: String) -> String? {
        (all()[ref]?["values"] as? [String: String])?[field]
    }

    /// A saved entry without its values, for the sidebar's list.
    struct Login: Identifiable {
        let id: String
        let site: String
        let savedAt: Date
    }

    /// Every saved entry, newest first.
    static func logins() -> [Login] {
        all().compactMap { ref, entry in
            guard let site = entry["site"] as? String else { return nil }
            return Login(id: ref, site: site,
                         savedAt: Date(timeIntervalSince1970: entry["savedAt"] as? Double ?? 0))
        }.sorted { $0.savedAt > $1.savedAt }
    }

    static func token(ref: String, field: String) -> String { "{{cred:\(ref).\(field)}}" }

    /// 20 random characters with at least one lowercase letter, uppercase
    /// letter, digit and symbol, from a set most sign-up forms accept.
    static func strongPassword() -> String {
        let sets = ["abcdefghijkmnpqrstuvwxyz", "ABCDEFGHJKLMNPQRSTUVWXYZ", "23456789", "!#%+-=?@_"].map(Array.init)
        let pool = sets.joined().map { $0 }
        var chars = sets.map { $0.randomElement()! }
        while chars.count < 20 { chars.append(pool.randomElement()!) }
        return String(chars.shuffled())
    }

    /// The tool result that hands the model a saved entry.
    static func usage(ref: String, site: String, fields: [String]) -> String {
        "Saved for \(site). The values are not shown to you. In cloud_machine arguments write "
            + fields.sorted().map { "\(token(ref: ref, field: $0)) for \($0)" }.joined(separator: ", ")
            + "; it is replaced with the value on this Mac. Never write the values in a reply. "
            + "To give one to the user, use credentials action=copy with ref \(ref)."
    }

    private static let pattern = try! NSRegularExpression(pattern: #"\{\{cred:([0-9a-f]{8})\.([^}]+)\}\}"#)

    /// `input` with every reference replaced by its value, and the values used.
    static func substitute(_ input: [String: Any]) -> (input: [String: Any], used: [String: String]) {
        var used: [String: String] = [:]
        func swap(_ text: String) -> String {
            let ns = text as NSString
            var out = text
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let ref = ns.substring(with: match.range(at: 1))
                let field = ns.substring(with: match.range(at: 2))
                guard let value = value(ref: ref, field: field),
                      let range = Range(match.range, in: out) else { continue }
                used[token(ref: ref, field: field)] = value
                out.replaceSubrange(range, with: value)
            }
            return out
        }
        func walk(_ any: Any) -> Any {
            if let text = any as? String { return text.contains("{{cred:") ? swap(text) : text }
            if let list = any as? [Any] { return list.map(walk) }
            if let dict = any as? [String: Any] { return dict.mapValues(walk) }
            return any
        }
        let out = input.mapValues(walk)
        return (out, used)
    }

    /// `text` with each value used replaced by its reference again.
    static func mask(_ text: String, values used: [String: String]) -> String {
        used.reduce(text) { out, pair in
            pair.value.isEmpty ? out : out.replacingOccurrences(of: pair.value, with: pair.key)
        }
    }
}

/// Asks the user for a login on a card in the panel, saves what a task made,
/// or copies a saved value to the clipboard. The model never sees a value.
struct CredentialsTool: NotchTool {
    static let toolName = "credentials"
    let name = toolName
    let description = """
    Handles passwords, API keys and other secrets without them entering the \
    chat. action=request: the user types the fields into a card on this Mac \
    (use it whenever you need a login or key from the user; never ask for one \
    in a message). action=generate: make a strong random password for an \
    account you are creating; you never see it. action=save: store a secret \
    a site gave you, such as an API key or a server's root password; never \
    a password you would make up, which is what generate is for. \
    action=copy: put one saved value on the clipboard for the user. request, \
    generate and save return references like \
    {{cred:ab12cd34.password}}; write them in cloud_machine arguments and \
    they are replaced with the value on this Mac.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["request", "generate", "save", "copy"]],
            "site": ["type": "string", "description": "request, generate, save: the site or service, e.g. \"github.com\"."],
            "fields": [
                "type": "array", "items": ["type": "string"],
                "description": "request: the field names to ask for, e.g. [\"email\", \"password\"].",
            ],
            "values": [
                "type": "object",
                "description": "save: field name to value, e.g. {\"email\": \"…\", \"password\": \"…\"}.",
            ],
            "ref": ["type": "string", "description": "copy: the reference id, e.g. \"ab12cd34\"."],
            "field": ["type": "string", "description": "copy: the field to copy."],
        ],
        "required": ["action"],
    ]

    let request: @Sendable (_ site: String, _ fields: [String]) async throws -> String

    func execute(_ input: [String: Any]) async throws -> String {
        let site = (input["site"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch input["action"] as? String {
        case "request":
            let fields = (input["fields"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.contains("}") && !$0.contains(".") }
            guard !site.isEmpty, !fields.isEmpty else {
                throw TaskToolError(message: "request needs site and fields (names without dots).")
            }
            return try await request(site, Array(NSOrderedSet(array: fields)) as? [String] ?? fields)
        case "generate":
            // On 2026-12-14 a NeoHeberg sign-up made up a password and passed
            // it to action=save, so the plain value sat in the call's arguments,
            // the thread history and the request log. The value is made here.
            guard !site.isEmpty else { throw TaskToolError(message: "generate needs site.") }
            let ref = CredentialVault.save(site: site, values: ["password": CredentialVault.strongPassword()])
            return CredentialVault.usage(ref: ref, site: site, fields: ["password"])
        case "save":
            var values: [String: String] = [:]
            for (k, v) in input["values"] as? [String: Any] ?? [:] {
                let name = k.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, !name.contains("."), !name.contains("}") { values[name] = "\(v)" }
            }
            guard !site.isEmpty, !values.isEmpty else {
                throw TaskToolError(message: "save needs site and values (field names without dots).")
            }
            let ref = CredentialVault.save(site: site, values: values)
            return CredentialVault.usage(ref: ref, site: site, fields: Array(values.keys))
        case "copy":
            let ref = (input["ref"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let field = (input["field"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = CredentialVault.value(ref: ref, field: field) else {
                throw TaskToolError(message: "No saved value for ref \(ref), field \(field).")
            }
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            return "Copied \(field) to the clipboard. Tell the user it is there; do not write it out."
        default:
            throw TaskToolError(message: "action must be request, generate, save or copy.")
        }
    }
}

struct TaskToolError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
