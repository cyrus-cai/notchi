import Foundation

/// Reads public Telegram channels passively through Telegram's unauthenticated
/// web preview (`https://t.me/s/<channel>`): no login, no joining the channel,
/// no adding the bot, and zero visible footprint.
///
/// Tracks the highest seen message ID per channel in UserDefaults so callers
/// (and `/loop` rounds) can request `only_new: true` to read only posts newer
/// than the previous check.
enum TelegramChannelCursorStore {
    private static let key = "telegramChannel.lastSeenMessageID"
    private static let lock = NSLock()

    static func lastSeen(for handle: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let map = UserDefaults.standard.dictionary(forKey: key) as? [String: Int]
        return map?[handle.lowercased()]
    }

    static func record(handle: String, maxID: Int) {
        guard maxID > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        let lower = handle.lowercased()
        if let existing = map[lower], existing >= maxID { return }
        map[lower] = maxID
        UserDefaults.standard.set(map, forKey: key)
    }
}

struct TelegramChannelPost: Sendable {
    let channel: String
    let id: Int
    let date: Date?
    let dateString: String
    let text: String
    let forwardedFrom: String?
    let mediaTags: [String]
    let views: String?

    var url: String { "https://t.me/\(channel)/\(id)" }
}

enum TelegramChannelFetchError: Error, LocalizedError {
    case invalidHandle(String)
    case privateInviteLink(String)
    case previewUnavailable(String)
    case rateLimited(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidHandle(let raw):
            return "Invalid Telegram channel name or link: \(raw). Pass a public @username or https://t.me/<username> link."
        case .privateInviteLink(let raw):
            return "\(raw) is a private channel invite link. Private channels do not have a public web preview and cannot be read passively without joining; forward specific messages to Notchi instead."
        case .previewUnavailable(let handle):
            return "@\(handle) is private, does not exist, or has disabled Telegram's public web preview, so it cannot be read passively. Forward specific messages to Notchi if you want them analyzed."
        case .rateLimited(let handle):
            return "Telegram temporarily rate-limited requests to @\(handle). Try again in a moment."
        case .network(let detail):
            return "Could not reach t.me (\(detail)). Check your network or proxy settings."
        }
    }
}

enum TelegramChannelParser {
    enum HandleResult {
        case handle(String)
        case privateInvite
        case invalid
    }

    /// Accepts `@durov`, `durov`, `t.me/durov`, `https://t.me/s/durov`,
    /// `https://t.me/durov/1234`, `telegram.me/durov`, etc.
    static func normalizeHandle(_ raw: String) -> HandleResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid }

        var candidate = trimmed
        if candidate.hasPrefix("@") {
            candidate.removeFirst()
        } else if let url = URL(string: candidate.contains("://") ? candidate : "https://\(candidate)"),
                  let host = url.host?.lowercased(),
                  host == "t.me" || host == "telegram.me" || host == "telegram.dog" {
            let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            guard let first = parts.first else { return .invalid }
            if first.hasPrefix("+") || first.lowercased() == "joinchat" || first.lowercased() == "c" {
                return .privateInvite
            }
            if first.lowercased() == "s" {
                guard parts.count >= 2 else { return .invalid }
                candidate = parts[1]
            } else {
                candidate = first
            }
        } else if candidate.hasPrefix("+") || candidate.lowercased().hasPrefix("joinchat/") {
            return .privateInvite
        }

        // Strip trailing query/fragment or slash if a bare path was given.
        if let cut = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            candidate = String(candidate[..<cut])
        }
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        // Telegram public usernames: 4–32 chars, letters/digits/underscore.
        let valid = candidate.range(of: #"^[A-Za-z][A-Za-z0-9_]{3,31}$"#, options: .regularExpression) != nil
        return valid ? .handle(candidate.lowercased()) : .invalid
    }

    struct PageResult {
        let title: String?
        let posts: [TelegramChannelPost]
        let hasMessagesWidget: Bool
    }

    static func parsePage(html: String, handle: String) -> PageResult {
        let title = extractChannelTitle(from: html)
        let blocks = splitMessageBlocks(html: html)
        guard !blocks.isEmpty else {
            return PageResult(title: title, posts: [], hasMessagesWidget: false)
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        var posts: [TelegramChannelPost] = []
        posts.reserveCapacity(blocks.count)

        for block in blocks {
            guard let (postChannel, msgID) = extractDataPost(from: block) else { continue }
            let resolvedChannel = postChannel.isEmpty ? handle : postChannel

            let rawDate = firstMatch(
                in: block,
                pattern: #"<time[^>]*\bdatetime="([^"]+)""#
            ) ?? ""
            let parsedDate = isoStandard.date(from: rawDate) ?? isoWithFractional.date(from: rawDate)

            let rawTextHTML = extractDivContent(
                in: block,
                marker: #"class="tgme_widget_message_text"#
            )
            let cleanedText = rawTextHTML.map(cleanMessageHTML) ?? ""

            let forwardedFrom = firstMatch(
                in: block,
                pattern: #"class="tgme_widget_message_forwarded_from_name"[^>]*>(.*?)</a>"#
            ).map(stripHTMLTags).flatMap { $0.isEmpty ? nil : $0 }

            let views = firstMatch(
                in: block,
                pattern: #"class="tgme_widget_message_views"[^>]*>([^<]+)<"#
            )?.trimmingCharacters(in: .whitespacesAndNewlines)

            let mediaTags = extractMediaTags(from: block)

            // Skip service / empty placeholder bubbles with neither text nor media.
            if cleanedText.isEmpty && mediaTags.isEmpty && forwardedFrom == nil { continue }

            posts.append(TelegramChannelPost(
                channel: resolvedChannel,
                id: msgID,
                date: parsedDate,
                dateString: rawDate,
                text: cleanedText,
                forwardedFrom: forwardedFrom,
                mediaTags: mediaTags,
                views: views
            ))
        }

        return PageResult(title: title, posts: posts, hasMessagesWidget: true)
    }

    private static func extractChannelTitle(from html: String) -> String? {
        if let raw = firstMatch(
            in: html,
            pattern: #"class="tgme_channel_info_header_title"[^>]*>([\s\S]*?)</div>"#
        ) {
            let cleaned = stripHTMLTags(raw)
            if !cleaned.isEmpty { return cleaned }
        }
        if let og = firstMatch(in: html, pattern: #"<meta\s+property="og:title"\s+content="([^"]+)""#) {
            let cleaned = decodeHTMLEntities(og).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    /// Splits HTML on each message wrapper `<div class="tgme_widget_message ... data-post="...`.
    private static func splitMessageBlocks(html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<div\s+class="tgme_widget_message\b[^"]*"[^>]*\bdata-post="[^"]+""#,
            options: []
        ) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }
        var blocks: [String] = []
        blocks.reserveCapacity(matches.count)
        for idx in matches.indices {
            let start = matches[idx].range.location
            let end = (idx + 1 < matches.count) ? matches[idx + 1].range.location : ns.length
            blocks.append(ns.substring(with: NSRange(location: start, length: end - start)))
        }
        return blocks
    }

    private static func extractDataPost(from block: String) -> (String, Int)? {
        guard let value = firstMatch(in: block, pattern: #"\bdata-post="([^/"]+)/(\d+)""#, groups: [1, 2]),
              value.count == 2,
              let id = Int(value[1]) else { return nil }
        return (value[0], id)
    }

    /// Extracts the inner HTML of a `<div>` whose opening tag contains `marker`,
    /// balancing nested `<div>...</div>` tags so inner divs do not cut it short.
    private static func extractDivContent(in html: String, marker: String) -> String? {
        guard let markerRange = html.range(of: marker) else { return nil }
        guard let openEnd = html.range(of: ">", range: markerRange.upperBound..<html.endIndex) else { return nil }
        let contentStart = openEnd.upperBound

        guard let tagRegex = try? NSRegularExpression(pattern: #"<(/?)div\b"#, options: .caseInsensitive) else {
            return nil
        }
        let tail = String(html[contentStart...])
        let ns = tail as NSString
        let matches = tagRegex.matches(in: tail, range: NSRange(location: 0, length: ns.length))
        var depth = 1
        for m in matches {
            let isClosing = ns.substring(with: m.range(at: 1)) == "/"
            depth += isClosing ? -1 : 1
            if depth == 0 {
                return ns.substring(to: m.range.location)
            }
        }
        return nil
    }

    private static func extractMediaTags(from block: String) -> [String] {
        var tags: [String] = []
        if block.contains("tgme_widget_message_photo_wrap") {
            tags.append("[photo]")
        }
        if block.contains("tgme_widget_message_video_player") || block.contains("tgme_widget_message_video_wrap") {
            tags.append("[video]")
        }
        if let docTitle = firstMatch(
            in: block,
            pattern: #"class="tgme_widget_message_document_title"[^>]*>([\s\S]*?)</div>"#
        ).map(stripHTMLTags), !docTitle.isEmpty {
            tags.append("[document: \(docTitle)]")
        }
        if block.contains("tgme_widget_message_poll") {
            if let q = firstMatch(
                in: block,
                pattern: #"class="tgme_widget_message_poll_question"[^>]*>([\s\S]*?)</div>"#
            ).map(stripHTMLTags), !q.isEmpty {
                tags.append("[poll: \(q)]")
            } else {
                tags.append("[poll]")
            }
        }
        if let linkURL = firstMatch(
            in: block,
            pattern: #"<a\s+class="tgme_widget_message_link_preview"[^>]*\bhref="([^"]+)""#
        ) {
            let previewTitle = firstMatch(
                in: block,
                pattern: #"class="link_preview_title"[^>]*>([\s\S]*?)</div>"#
            ).map(stripHTMLTags) ?? ""
            let decodedURL = decodeHTMLEntities(linkURL)
            if !previewTitle.isEmpty {
                tags.append("[link: \(previewTitle) (\(decodedURL))]")
            } else {
                tags.append("[link: \(decodedURL)]")
            }
        }
        return tags
    }

    private static func cleanMessageHTML(_ raw: String) -> String {
        var s = raw
        // Preserve line breaks.
        s = s.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        // Preserve inline links when anchor text differs from href (ignore t.me/?q= hashtag links).
        if let linkRegex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*\bhref="([^"]+)"[^>]*>([\s\S]*?)</a>"#,
            options: .caseInsensitive
        ) {
            let ns = s as NSString
            let matches = linkRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            var result = ""
            var cursor = 0
            for m in matches {
                result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                let href = decodeHTMLEntities(ns.substring(with: m.range(at: 1)))
                let label = stripHTMLTags(ns.substring(with: m.range(at: 2)))
                if href.hasPrefix("http"),
                   !href.contains("?q="),
                   !label.isEmpty,
                   !label.contains(href),
                   !href.lowercased().hasSuffix(label.lowercased()) {
                    result += "\(label) (\(href))"
                } else {
                    result += label.isEmpty ? href : label
                }
                cursor = m.range.location + m.range.length
            }
            result += ns.substring(from: cursor)
            s = result
        }
        s = stripHTMLTags(s)
        // Collapse excessive blank lines while keeping paragraph breaks.
        s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return decodeHTMLEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        var s = input
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&#039;", "'"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
        ]
        for (entity, replacement) in named {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        // Numeric decimal and hex entities (e.g. &#33; or &#x1F600;).
        if let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) {
            let ns = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var out = ""
                var cursor = 0
                for m in matches {
                    out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    let code = ns.substring(with: m.range(at: 1))
                    let scalarValue: UInt32?
                    if code.hasPrefix("x") || code.hasPrefix("X") {
                        scalarValue = UInt32(code.dropFirst(), radix: 16)
                    } else {
                        scalarValue = UInt32(code, radix: 10)
                    }
                    if let v = scalarValue, let scalar = UnicodeScalar(v) {
                        out += String(scalar)
                    } else {
                        out += ns.substring(with: m.range)
                    }
                    cursor = m.range.location + m.range.length
                }
                out += ns.substring(from: cursor)
                s = out
            }
        }
        return s
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        firstMatch(in: text, pattern: pattern, groups: [1])?.first
    }

    private static func firstMatch(in text: String, pattern: String, groups: [Int]) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return groups.map { idx in
            let r = match.range(at: idx)
            return r.location != NSNotFound ? ns.substring(with: r) : ""
        }
    }
}

struct TelegramChannelTool: NotchTool {
    static let toolName = "telegram_channel"
    let name = toolName
    let description = """
    Read posts from one or more public Telegram channels passively via Telegram's public web preview \
    (https://t.me/s/<channel>) — no login, no joining, and zero visible footprint. \
    Accepts @username, username, or t.me URLs. Supports fetching the latest posts, filtering by recent hours, \
    keyword filtering, or incremental polling with `only_new: true` (tracks the last seen message ID per channel). \
    Only works for public channels with web preview enabled; private channels cannot be read this way.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "channel": [
                "type": "string",
                "description": "Single public Telegram channel (@username, username, or t.me URL).",
            ],
            "channels": [
                "type": "array",
                "items": ["type": "string"],
                "description": "Multiple public Telegram channels to fetch in parallel.",
            ],
            "limit": [
                "type": "integer",
                "description": "Max posts to return per channel (default 15, max 50).",
            ],
            "since_hours": [
                "type": "number",
                "description": "Only return posts from the last N hours (pages back automatically up to 5 pages).",
            ],
            "only_new": [
                "type": "boolean",
                "description": "When true, only return posts newer than the last seen message ID for each channel. Ideal for recurring /loop checks.",
            ],
            "query": [
                "type": "string",
                "description": "Optional case-insensitive keyword filter applied to post text, forwarded source, and link previews.",
            ],
        ],
    ]

    private static let maxPagesPerChannel = 5
    private static let maxChannelsPerCall = 12
    private static let maxPostChars = 900

    func execute(_ input: [String: Any]) async throws -> String {
        var rawInputs: [String] = []
        if let single = input["channel"] as? String, !single.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawInputs.append(single)
        }
        if let many = input["channels"] as? [String] {
            rawInputs.append(contentsOf: many.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
        guard !rawInputs.isEmpty else {
            return "Error: pass `channel` (or `channels`) with at least one public Telegram channel handle or t.me link."
        }
        let limitedInputs = Array(rawInputs.prefix(Self.maxChannelsPerCall))

        let limit = min(max((input["limit"] as? Int) ?? 15, 1), 50)
        let sinceHours: Double? = {
            if let d = input["since_hours"] as? Double, d > 0 { return d }
            if let i = input["since_hours"] as? Int, i > 0 { return Double(i) }
            return nil
        }()
        let onlyNew = (input["only_new"] as? Bool) ?? false
        let query = (input["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterQuery = (query?.isEmpty == false) ? query : nil

        let cutoffDate = sinceHours.map { Date().addingTimeInterval(-$0 * 3600) }

        // Deduplicate normalized handles while keeping invalid ones so we can report clear errors.
        var seen = Set<String>()
        var targets: [String] = []
        for item in limitedInputs {
            switch TelegramChannelParser.normalizeHandle(item) {
            case .handle(let h):
                if seen.insert(h).inserted { targets.append(item) }
            case .privateInvite, .invalid:
                targets.append(item)
            }
        }

        let results: [(Int, ChannelOutcome)] = await withTaskGroup(of: (Int, ChannelOutcome).self) { group in
            for (idx, raw) in targets.enumerated() {
                group.addTask {
                    let outcome = await Self.fetchChannel(
                        raw: raw,
                        limit: limit,
                        cutoffDate: cutoffDate,
                        onlyNew: onlyNew,
                        query: filterQuery
                    )
                    return (idx, outcome)
                }
            }
            var collected: [(Int, ChannelOutcome)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }

        let outcomes = results.map(\.1)
        if onlyNew {
            let anyPosts = outcomes.contains {
                if case .ok(let data) = $0 { return !data.posts.isEmpty }
                return false
            }
            let anyErrors = outcomes.contains {
                if case .error = $0 { return true }
                return false
            }
            if !anyPosts && !anyErrors {
                let names = outcomes.compactMap { outcome -> String? in
                    if case .ok(let data) = outcome { return "@\(data.handle)" }
                    return nil
                }
                return "No new messages in \(names.joined(separator: ", ")) since the last check."
            }
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = .current

        var sections: [String] = []
        for outcome in outcomes {
            switch outcome {
            case .error(let message):
                sections.append("Error: \(message)")
            case .ok(let data):
                var lines: [String] = []
                let titlePart = data.title.map { " (\($0))" } ?? ""
                var header = "### @\(data.handle)\(titlePart)"
                if data.firstCursorSeed {
                    header += " [first check — cursor saved]"
                }
                lines.append(header)

                if data.posts.isEmpty {
                    if onlyNew {
                        lines.append("No new messages since last check.")
                    } else if let filterQuery {
                        lines.append("No recent messages matching \"\(filterQuery)\".")
                    } else if let sinceHours {
                        lines.append("No messages in the last \(Self.formatHours(sinceHours))h.")
                    } else {
                        lines.append("No messages found.")
                    }
                } else {
                    for post in data.posts {
                        let timeText = post.date.map { formatter.string(from: $0) } ?? post.dateString
                        var meta = "[\(timeText)] \(post.url)"
                        if let views = post.views, !views.isEmpty { meta += " (\(views) views)" }
                        lines.append("- \(meta)")
                        if let fwd = post.forwardedFrom {
                            lines.append("  Forwarded from: \(fwd)")
                        }
                        if !post.text.isEmpty {
                            let body = post.text.count > Self.maxPostChars
                                ? String(post.text.prefix(Self.maxPostChars)) + "…"
                                : post.text
                            for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
                                lines.append("  \(line)")
                            }
                        }
                        if !post.mediaTags.isEmpty {
                            lines.append("  Media: \(post.mediaTags.joined(separator: " "))")
                        }
                    }
                }
                sections.append(lines.joined(separator: "\n"))
            }
        }

        return sections.joined(separator: "\n\n")
    }

    private struct ChannelData: Sendable {
        let handle: String
        let title: String?
        let posts: [TelegramChannelPost]
        let firstCursorSeed: Bool
    }

    private enum ChannelOutcome: Sendable {
        case ok(ChannelData)
        case error(String)
    }

    private static func fetchChannel(
        raw: String,
        limit: Int,
        cutoffDate: Date?,
        onlyNew: Bool,
        query: String?
    ) async -> ChannelOutcome {
        let handle: String
        switch TelegramChannelParser.normalizeHandle(raw) {
        case .handle(let h): handle = h
        case .privateInvite:
            return .error(TelegramChannelFetchError.privateInviteLink(raw).localizedDescription)
        case .invalid:
            return .error(TelegramChannelFetchError.invalidHandle(raw).localizedDescription)
        }

        let previousCursor = TelegramChannelCursorStore.lastSeen(for: handle)
        let effectiveCursor = onlyNew ? previousCursor : nil
        let firstCursorSeed = onlyNew && previousCursor == nil

        var allByID: [Int: TelegramChannelPost] = [:]
        var channelTitle: String?
        var beforeID: Int? = nil

        for pageIndex in 0..<Self.maxPagesPerChannel {
            let page: TelegramChannelParser.PageResult
            do {
                page = try await fetchPage(handle: handle, beforeID: beforeID)
            } catch {
                if pageIndex == 0 {
                    return .error(error.localizedDescription)
                }
                break
            }

            if channelTitle == nil { channelTitle = page.title }
            if pageIndex == 0 && !page.hasMessagesWidget {
                return .error(TelegramChannelFetchError.previewUnavailable(handle).localizedDescription)
            }
            guard !page.posts.isEmpty else { break }

            for post in page.posts {
                allByID[post.id] = post
            }

            let minID = page.posts.map(\.id).min() ?? 0
            if minID <= 1 { break }

            // Stop paging once we have crossed the cursor or cutoff date, or collected enough.
            if let cursor = effectiveCursor, minID <= cursor { break }
            if let cutoff = cutoffDate {
                let oldestDate = page.posts.compactMap(\.date).min()
                if let oldestDate, oldestDate < cutoff { break }
            }
            if cutoffDate == nil && effectiveCursor == nil && query == nil && allByID.count >= limit {
                break
            }
            if beforeID == minID { break }
            beforeID = minID
        }

        if let maxSeen = allByID.keys.max() {
            TelegramChannelCursorStore.record(handle: handle, maxID: maxSeen)
        }

        var filtered = allByID.values.sorted { $0.id < $1.id }
        if let cursor = effectiveCursor {
            filtered = filtered.filter { $0.id > cursor }
        }
        if let cutoff = cutoffDate {
            filtered = filtered.filter { post in
                guard let d = post.date else { return true }
                return d >= cutoff
            }
        }
        if let query {
            let needle = query.lowercased()
            filtered = filtered.filter { post in
                post.text.lowercased().contains(needle)
                    || (post.forwardedFrom?.lowercased().contains(needle) ?? false)
                    || post.mediaTags.contains { $0.lowercased().contains(needle) }
            }
        }

        // Keep the newest `limit` posts, ordered chronologically (oldest -> newest) for natural reading.
        if filtered.count > limit {
            filtered = Array(filtered.suffix(limit))
        }

        return .ok(ChannelData(
            handle: handle,
            title: channelTitle,
            posts: filtered,
            firstCursorSeed: firstCursorSeed
        ))
    }

    private static func fetchPage(handle: String, beforeID: Int?) async throws -> TelegramChannelParser.PageResult {
        var urlString = "https://t.me/s/\(handle)"
        if let beforeID { urlString += "?before=\(beforeID)" }
        guard let url = URL(string: urlString) else {
            throw TelegramChannelFetchError.invalidHandle(handle)
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await ProxyConfig.urlSession.data(for: request)
        } catch {
            throw TelegramChannelFetchError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 429 {
                throw TelegramChannelFetchError.rateLimited(handle)
            }
            if http.statusCode == 404 {
                throw TelegramChannelFetchError.previewUnavailable(handle)
            }
            if !(200...299).contains(http.statusCode) {
                throw TelegramChannelFetchError.network("HTTP \(http.statusCode)")
            }
            // If Telegram redirected /s/<handle> back to /<handle>, web preview is unavailable.
            if let finalPath = http.url?.path.lowercased(), !finalPath.hasPrefix("/s/") {
                throw TelegramChannelFetchError.previewUnavailable(handle)
            }
        }

        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw TelegramChannelFetchError.network("unreadable response")
        }
        return TelegramChannelParser.parsePage(html: html, handle: handle)
    }

    private static func formatHours(_ hours: Double) -> String {
        hours.rounded() == hours ? String(Int(hours)) : String(format: "%.1f", hours)
    }
}
