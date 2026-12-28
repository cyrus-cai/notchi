import AppKit
import Foundation
import SwiftUI

// MARK: - Pages Service

/// Client for Notchi pages (`https://<slug>.notch.website`), backed by
/// `api.notch.website/v1/pages` and the install's anonymous bearer token
/// (`NoNoAccount`). Users with their own API key or CLI provider get an
/// anonymous token automatically on first use.
@MainActor
final class PagesService: ObservableObject {
    static let shared = PagesService()

    nonisolated static let domain = "notch.website"
    private nonisolated static let reserved: Set<String> = [
        "api", "www", "app", "mail", "email", "smtp", "imap", "license", "docs",
        "blog", "status", "admin", "staging", "dev", "cdn", "static", "assets",
        "auth", "login", "account", "billing", "pay", "help", "support", "pages",
        "page", "notchi", "notch", "nono", "telegram",
    ]

    struct PageSummary: Codable, Identifiable, Equatable, Sendable {
        let slug: String
        let url: String
        let title: String
        let visibility: String
        let createdAt: Double
        let updatedAt: Double

        var id: String { slug }
        var isPublic: Bool { visibility == "public" }
        var pageURL: URL? { URL(string: url) }
    }

    struct PageEntry: Codable, Equatable, Sendable {
        let at: Double
        let text: String
    }

    struct PageDetail: Codable, Equatable, Sendable {
        let slug: String
        let url: String
        let title: String
        let body: String
        let visibility: String
        let version: Int
        let createdAt: Double
        let updatedAt: Double
        let entries: [PageEntry]
        let entryCount: Int
    }

    struct PageWriteResult: Codable, Equatable, Sendable {
        let slug: String
        let url: String
        let title: String?
        let visibility: String?
        let version: Int
        let updatedAt: Double
    }

    private struct ListResponse: Decodable { let pages: [PageSummary] }
    private struct TicketResponse: Decodable { let url: String }
    private struct VisibilityResponse: Decodable { let slug: String; let visibility: String }
    private struct ErrorEnvelope: Decodable {
        struct Body: Decodable { let message: String?; let code: String? }
        let error: Body
    }

    enum PageError: LocalizedError {
        case unavailable(String)
        case api(status: Int, code: String?, message: String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let message): return message
            case .api(_, _, let message): return message
            }
        }
    }

    @Published private(set) var pages: [PageSummary] = []
    @Published private(set) var loading = false
    @Published private(set) var lastError: String?

    private var accessURLs: [String: URL] = [:]
    private var syncedTelegram: (botID: String, userID: Int64)?

    /// Thread-safe title cache so `LinkCardStore` can title private pages
    /// without hitting the network (a private page answers 403 to LPMetadataProvider).
    private nonisolated static let titleLock = NSLock()
    private nonisolated(unsafe) static var titles: [String: String] = [:]

    private static let cacheKey = "notchi.pages.cache.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode([PageSummary].self, from: data) {
            pages = cached
            for page in cached {
                Self.rememberTitle(page.title, forSlug: page.slug)
            }
        }
    }

    private func persistCache() {
        guard let data = try? JSONEncoder().encode(pages) else { return }
        UserDefaults.standard.set(data, forKey: Self.cacheKey)
    }

    nonisolated static func cachedTitle(forSlug slug: String) -> String? {
        titleLock.lock()
        defer { titleLock.unlock() }
        return titles[slug]
    }

    private nonisolated static func rememberTitle(_ title: String?, forSlug slug: String) {
        guard let title, !title.isEmpty else { return }
        titleLock.lock()
        titles[slug] = title
        titleLock.unlock()
    }

    /// Returns the page slug if `url` points at `<slug>.notch.website`.
    nonisolated static func slug(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else { return nil }
        let suffix = "." + domain
        guard host.hasSuffix(suffix) else { return nil }
        let label = String(host.dropLast(suffix.count))
        guard !label.isEmpty, label.count <= 48, !label.contains("."), !reserved.contains(label) else {
            return nil
        }
        guard label.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }),
              label.first != "-", label.last != "-" else { return nil }
        return label
    }

    /// Extracts distinct Notchi page URLs referenced in `text`, in order of appearance.
    nonisolated static func pageURLs(in text: String) -> [(slug: String, url: URL)] {
        guard let regex = try? NSRegularExpression(
            pattern: #"https://([a-z0-9](?:[a-z0-9-]{0,46}[a-z0-9])?)\.notch\.website(?:/[^\s)\]"'<>]*)?"#,
            options: [.caseInsensitive]
        ) else { return [] }
        let ns = text as NSString
        var seen: Set<String> = []
        var out: [(String, URL)] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]'\"，。；：！？）"))
            guard let url = URL(string: raw), let slug = slug(from: url),
                  seen.insert(slug).inserted else { continue }
            out.append((slug, URL(string: "https://\(slug).\(domain)") ?? url))
        }
        return out
    }

    // MARK: - API

    private var base: String {
        let endpoint = Provider.nonoEndpoint
        guard let range = endpoint.range(of: "/chat/completions", options: .backwards) else {
            return "https://api.notch.website/v1"
        }
        return String(endpoint[endpoint.startIndex..<range.lowerBound])
    }

    private func ensureToken() async throws -> String {
        if !NoNoAccount.shared.hasToken {
            await NoNoAccount.shared.register()
        }
        let token = NoNoAccount.shared.token
        guard !token.isEmpty else {
            throw PageError.unavailable("Could not reach api.notch.website to register this Mac.")
        }
        return token
    }

    private func request(_ path: String, method: String, body: [String: Any]? = nil) async throws -> Data {
        let token = try await ensureToken()
        guard let url = URL(string: base + path) else {
            throw PageError.unavailable("Invalid page endpoint.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        for (field, value) in NoNoRequestContext.headers where field == "X-Notchi-Version" || field == "X-Notchi-Device" {
            req.setValue(value, forHTTPHeaderField: field)
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data),
               let msg = envelope.error.message {
                throw PageError.api(status: status, code: envelope.error.code, message: msg)
            }
            throw PageError.api(status: status, code: nil, message: "Server returned HTTP \(status).")
        }
        return data
    }

    private func upsertSummary(slug: String, url: String, title: String?, visibility: String?, createdAt: Double? = nil, updatedAt: Double) {
        if let i = pages.firstIndex(where: { $0.slug == slug }) {
            let old = pages[i]
            pages[i] = PageSummary(
                slug: slug,
                url: url,
                title: title ?? old.title,
                visibility: visibility ?? old.visibility,
                createdAt: createdAt ?? old.createdAt,
                updatedAt: updatedAt
            )
            persistCache()
        } else if let title {
            pages.insert(
                PageSummary(
                    slug: slug,
                    url: url,
                    title: title,
                    visibility: visibility ?? "private",
                    createdAt: createdAt ?? updatedAt,
                    updatedAt: updatedAt
                ),
                at: 0
            )
            persistCache()
        }
    }

    func create(title: String, body: String, slugHint: String? = nil) async throws -> PageWriteResult {
        var payload: [String: Any] = [
            "title": title,
            "body": body,
            "time_zone": TimeZone.current.identifier,
        ]
        if let slugHint, !slugHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["slug_hint"] = slugHint
        }
        let data = try await request("/pages", method: "POST", body: payload)
        let result = try JSONDecoder().decode(PageWriteResult.self, from: data)
        Self.rememberTitle(result.title ?? title, forSlug: result.slug)
        upsertSummary(slug: result.slug, url: result.url, title: result.title ?? title,
                      visibility: result.visibility ?? "private", updatedAt: result.updatedAt)
        return result
    }

    func get(slug: String, entries: Int = 10) async throws -> PageDetail {
        let data = try await request("/pages/\(slug)?entries=\(entries)", method: "GET")
        let detail = try JSONDecoder().decode(PageDetail.self, from: data)
        Self.rememberTitle(detail.title, forSlug: detail.slug)
        upsertSummary(slug: detail.slug, url: detail.url, title: detail.title,
                      visibility: detail.visibility, createdAt: detail.createdAt, updatedAt: detail.updatedAt)
        return detail
    }

    func update(slug: String, title: String?, body: String?, baseVersion: Int?) async throws -> PageWriteResult {
        var payload: [String: Any] = ["time_zone": TimeZone.current.identifier]
        if let title { payload["title"] = title }
        if let body { payload["body"] = body }
        if let baseVersion { payload["base_version"] = baseVersion }
        let data = try await request("/pages/\(slug)", method: "PUT", body: payload)
        let result = try JSONDecoder().decode(PageWriteResult.self, from: data)
        if let title { Self.rememberTitle(title, forSlug: slug) }
        upsertSummary(slug: result.slug, url: result.url, title: title, visibility: nil, updatedAt: result.updatedAt)
        return result
    }

    func append(slug: String, text: String) async throws -> PageWriteResult {
        let payload: [String: Any] = [
            "text": text,
            "time_zone": TimeZone.current.identifier,
        ]
        let data = try await request("/pages/\(slug)/entries", method: "POST", body: payload)
        let result = try JSONDecoder().decode(PageWriteResult.self, from: data)
        upsertSummary(slug: result.slug, url: result.url, title: nil, visibility: nil, updatedAt: result.updatedAt)
        return result
    }

    @discardableResult
    func list() async throws -> [PageSummary] {
        let data = try await request("/pages", method: "GET")
        let response = try JSONDecoder().decode(ListResponse.self, from: data)
        if pages != response.pages {
            pages = response.pages
            persistCache()
        }
        for page in response.pages {
            Self.rememberTitle(page.title, forSlug: page.slug)
        }
        return response.pages
    }

    func refreshList() async {
        guard !loading else { return }
        loading = true
        lastError = nil
        defer { loading = false }
        do {
            _ = try await list()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setVisibility(slug: String, isPublic: Bool) async throws {
        let visibility = isPublic ? "public" : "private"
        let data = try await request("/pages/\(slug)/visibility", method: "POST",
                                     body: ["visibility": visibility])
        let updated = try JSONDecoder().decode(VisibilityResponse.self, from: data)
        if let i = pages.firstIndex(where: { $0.slug == slug }) {
            let old = pages[i]
            pages[i] = PageSummary(slug: old.slug, url: old.url, title: old.title,
                                   visibility: updated.visibility,
                                   createdAt: old.createdAt, updatedAt: old.updatedAt)
            persistCache()
        }
    }

    func delete(slug: String) async throws {
        _ = try await request("/pages/\(slug)", method: "DELETE")
        pages.removeAll { $0.slug == slug }
        accessURLs.removeValue(forKey: slug)
        persistCache()
    }

    func mintTicket(slug: String) async throws -> URL {
        let data = try await request("/pages/\(slug)/ticket", method: "POST", body: [:])
        let response = try JSONDecoder().decode(TicketResponse.self, from: data)
        guard let url = URL(string: response.url) else {
            throw PageError.unavailable("Invalid ticket URL.")
        }
        return url
    }

    /// Returns the page's permanent read-only capability URL (`/#k=<secret>`)
    /// for mobile chats (Signal, Telegram). Cached in memory per slug.
    func accessURL(slug: String, rotate: Bool = false) async throws -> URL {
        if !rotate, let cached = accessURLs[slug] {
            return cached
        }
        let body: [String: Any] = rotate ? ["rotate": true] : [:]
        let data = try await request("/pages/\(slug)/key", method: "POST", body: body)
        let response = try JSONDecoder().decode(TicketResponse.self, from: data)
        guard let url = URL(string: response.url) else {
            throw PageError.unavailable("Invalid access URL.")
        }
        accessURLs[slug] = url
        return url
    }

    /// Puts a page's link on the pasteboard: the `?k=` link for a private page,
    /// so it opens and previews in Discord or Telegram, the bare URL for a
    /// public one or when the key cannot be fetched.
    func copyLink(_ page: PageSummary) async {
        var link = page.url
        if !page.isPublic, let url = try? await accessURL(slug: page.slug) {
            link = url.absoluteString
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
    }

    /// Rewrites bare `https://<slug>.notch.website` URLs owned by this Mac in
    /// `text` to include their permanent `#k=<secret>` fragment so private pages
    /// open directly from Signal or Telegram.
    func rewriteWithAccessKeys(in text: String) async -> String {
        let found = Self.pageURLs(in: text)
        guard !found.isEmpty else { return text }
        var replacements: [String: String] = [:]
        for item in found {
            if let url = try? await accessURL(slug: item.slug) {
                replacements[item.slug] = url.absoluteString
            }
        }
        guard !replacements.isEmpty,
              let regex = try? NSRegularExpression(
                pattern: #"https://([a-z0-9](?:[a-z0-9-]{0,46}[a-z0-9])?)\.notch\.website(?:/[^\s)\]"'<>]*)?"#,
                options: [.caseInsensitive]
              ) else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var result = text
        for match in matches.reversed() {
            let full = ns.substring(with: match.range)
            let trimmed = full.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]'\"，。；：！？）"))
            let trailing = String(full.dropFirst(trimmed.count))
            guard let url = URL(string: trimmed),
                  let slug = Self.slug(from: url),
                  let replacement = replacements[slug],
                  url.fragment == nil,
                  url.query == nil,
                  url.path.isEmpty || url.path == "/" else { continue }
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: replacement + trailing)
        }
        return result
    }

    /// Opens a `<slug>.notch.website` URL in the browser. Mints a one-time owner
    /// ticket first so private pages open directly; falls back to the bare URL
    /// if this Mac does not own the page (for example, someone else's public page).
    func open(_ url: URL) {
        guard let slug = Self.slug(from: url) else {
            NSWorkspace.shared.open(url)
            return
        }
        Task {
            if let ticketed = try? await mintTicket(slug: slug) {
                NSWorkspace.shared.open(ticketed)
            } else {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Registers the paired Telegram bot + owner user id so the owner can open
    /// private pages inside Telegram via Mini App `initData` verification.
    func syncTelegram(botID: String, userID: Int64) async {
        guard !botID.isEmpty, userID > 0 else { return }
        if (try? await request("/pages/telegram", method: "PUT", body: [
            "bot_id": botID,
            "user_id": String(userID),
        ])) != nil {
            syncedTelegram = (botID, userID)
        }
    }

    func ensureTelegramSynced(botID: String, userID: Int64) async {
        if let synced = syncedTelegram, synced.botID == botID, synced.userID == userID { return }
        await syncTelegram(botID: botID, userID: userID)
    }

    func clearTelegram() async {
        syncedTelegram = nil
        guard NoNoAccount.shared.hasToken else { return }
        _ = try? await request("/pages/telegram", method: "DELETE")
    }
}

// MARK: - Changing a page from the sidebar

/// A page's removal, or its switch between public and private, asked for in
/// the sidebar: the question before a removal, the wait, and what went wrong.
/// One at a time. Each sidebar has its own.
@MainActor
final class PageChange: ObservableObject {
    enum Kind: Equatable { case delete, show(Bool) }
    enum Step: Equatable {
        case asking, working
        /// The page is as it was.
        case failed
        /// The page could not be read after the failure.
        case unknown
    }

    @Published private(set) var page: PagesService.PageSummary?
    @Published private(set) var kind = Kind.delete
    @Published private(set) var step = Step.asking

    /// `FeatureSelfCheck` puts its own here.
    var change: (Kind, String) async throws -> Void = { kind, slug in
        switch kind {
        case .delete: try await PagesService.shared.delete(slug: slug)
        case .show(let isPublic): try await PagesService.shared.setVisibility(slug: slug, isPublic: isPublic)
        }
    }
    var pages: () async throws -> [PagesService.PageSummary] = { try await PagesService.shared.list() }

    var isWorking: Bool { page != nil && step == .working }

    func ask(toDelete page: PagesService.PageSummary) {
        guard !isWorking else { return }
        self.page = page
        kind = .delete
        step = .asking
    }

    func cancel() {
        guard !isWorking else { return }
        page = nil
    }

    func show(_ page: PagesService.PageSummary, isPublic: Bool) async {
        guard !isWorking else { return }
        self.page = page
        kind = .show(isPublic)
        await run(readFirst: false)
    }

    /// The removal the user said yes to, or another try.
    func go() async {
        guard page != nil, !isWorking else { return }
        // The last try may have gone through after all.
        await run(readFirst: step == .failed || step == .unknown)
    }

    private func run(readFirst: Bool) async {
        guard let page else { return }
        step = .working
        if readFirst {
            switch await isDone(page.slug) {
            case true?: self.page = nil; return
            case nil: step = .unknown; return
            case false?: break
            }
        }
        do {
            try await change(kind, page.slug)
            self.page = nil
        } catch {
            // A request that ran out of time may still have been carried out.
            switch await isDone(page.slug) {
            case true?: self.page = nil
            case false?: step = .failed
            case nil: step = .unknown
            }
        }
    }

    /// Whether the page is as asked now; nil when that could not be read.
    private func isDone(_ slug: String) async -> Bool? {
        guard let pages = try? await pages() else { return nil }
        let page = pages.first { $0.slug == slug }
        switch kind {
        case .delete: return page == nil
        case .show(let isPublic): return page.map { $0.isPublic == isPublic } ?? true
        }
    }

    var message: String {
        switch (step, kind) {
        case (.asking, _): return L("pages.delete.confirm")
        case (.working, .delete): return L("pages.deleting")
        case (.working, .show): return L("pages.changing")
        case (.failed, .delete): return L("pages.delete.failed")
        case (.failed, .show(let isPublic)): return L(isPublic ? "pages.change.failed.private" : "pages.change.failed.public")
        case (.unknown, _): return L("pages.change.unknown")
        }
    }
}

// MARK: - PageMediumPolicy

/// Single source of truth for deciding when Notchi should publish a standalone
/// web page (`*.notch.website`) versus keeping a reply in the chat bubble.
///
/// Architecture split:
/// - Taste (chat vs page) lives here as one concise policy + boundary pairs.
/// - Hard invariants (one page per bound loop, at most one `create` per turn,
///   public-page write authorization) are enforced in `PageTool.execute`.
enum PageMediumPolicy {
    /// System-prompt guidance for the `page` tool stance.
    static let promptGuidance = """
    - `page` (action=create, append, update, get, list) publishes minimalist web \
    pages at `https://<slug>.notch.website`. Chat is for talking through something; \
    a page is for laying out a finished piece to read, jump around in, revisit, or \
    keep updating.
      - Create a page when the output naturally wants a real reading surface: too \
    dense or multi-part for a narrow chat bubble, or meant to be opened, scanned \
    by headings/tabs/multiple charts, revisited later, shared, or updated over time \
    (research write-ups, multi-option comparisons, travel itineraries, structured \
    plans/checklists, living trackers, recurring digests/briefs, or any page the \
    user asks for).
      - Keep it in chat when the user is reading straight through and continuing \
    the conversation: quick answers, explanations/debugging/code walkthroughs they \
    will follow up on, copy-ready drafts/rewrites, single-chart or single-card \
    replies (use one inline `viz`/`card` block), or one-line alerts.
      - Boundary examples: long Swift concurrency explanation → chat, but 6-vendor \
    TTS comparison with recommendation → page; rewrite an email → chat, but 3-day \
    travel itinerary → page; "ping me if the site goes down" loop → chat, but daily \
    digest or ongoing price/news tracker → page.
      - Carrier boundaries: internal facts for you to recall go in `memory` (not a \
    page); local docs the user asked to save to Notes/files go there. For an ongoing \
    topic or tracker, check `action=list` first to reuse an existing page (folding \
    in any prior records kept in `memory`), keep `body` as the current state, and \
    `append` each new update.
      - Whenever you create or update a page, give the key takeaway in 1–2 concise \
    sentences in chat and put the page URL on its own line so the user gets the \
    answer immediately and can open the page for the full view. Never promise to \
    make a page public — only the user can share it.
    """

    /// Short tool-level description aligned with `promptGuidance`.
    static let toolLead = """
    Create and update minimalist web pages at https://<slug>.notch.website. \
    Pages are private to the user by default (you cannot make a page public; \
    the user shares it themselves if they want). \
    Use a page for finished pieces that read better as a standalone document than \
    a chat bubble — dense reports, multi-option comparisons, itineraries, structured \
    plans, living trackers, recurring digests, or when the user asks for a page. \
    Keep conversational back-and-forth, explanations, debugging, copy-ready drafts, \
    single-chart replies, and one-line alerts in chat. \
    Change an existing page only when the user asks, or when it is the page of the \
    job you are running. \
    After creating or updating a page, give the key takeaway in 1–2 brief sentences \
    and put its URL on its own line.
    """
}

// MARK: - PageTool

/// Gives the model a `page` tool to create and continuously update minimalist
/// web pages at `https://<slug>.notch.website`. Pages are private by default;
/// only the user can make a page public (from the page itself or Settings).
struct PageTool: NotchTool {
    static let toolName = "page"
    let name = toolName

    /// Per-turn state for runtime guardrails (e.g. preventing a single turn from
    /// fragmenting one answer across multiple newly created pages).
    final class TurnState: @unchecked Sendable {
        private let lock = NSLock()
        private var created: (slug: String, url: String)?

        func createdPage() -> (slug: String, url: String)? {
            lock.lock()
            defer { lock.unlock() }
            return created
        }

        func recordCreate(slug: String, url: String) {
            lock.lock()
            defer { lock.unlock() }
            if created == nil {
                created = (slug, url)
            }
        }
    }

    let description = """
    \(PageMediumPolicy.toolLead) \
    Content is Markdown; do not write raw HTML. Besides headings, lists, tables and code, \
    pages support: callouts (`> [!NOTE]`, `> [!TIP]`, `> [!WARNING]`, `> [!CAUTION]`, or \
    `:::tip Title` … `:::`), folded sections (`:::details Title` … `:::`), tabs \
    (`:::tabs` with `@tab Label` lines, closed by `:::`), and ```viz blocks: \
    barh (ranked bars; `"order":"asc"` when lower is better), column (amounts per day, week or month), \
    line (a level over time), share (parts of a whole) with `items` [{label, value, note}], \
    compare (the same things measured twice) with `items` [{label, before, after}] and names in `before`/`after`, \
    or bar/line with `data` rows plus `series` {key: {label}} for several series. On a chart, `headline` is one short \
    sentence saying what the numbers show (it is checked against them and dropped if they contradict it), \
    `title` names what is measured and its unit, and `highlight` is the label the headline is about; stat {label, value, delta}; \
    stats with `items` [{label, value, delta}] for a row of figures; card {title, subtitle, facts}. \
    H2/H3 headings build the page outline. Keep `body` as the current state of the topic \
    (rewrite it with update when facts change) and put each round's news in append; \
    readers see body and updates in separate tabs. \
    Actions: \
    action=create makes a new page (`title`, optional `body`, optional `slug_hint` in ASCII). \
    action=append prepends a timestamped update (`page_id`, `text`) — preferred for loop rounds and ongoing logs. \
    action=update replaces `title` and/or `body` (`page_id`, optional `base_version` from get). \
    action=get reads a page's current content, version, and recent updates (`page_id`). \
    action=list lists the user's pages — check it before creating a new page for a topic that may already exist.
    """

    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": [
                "type": "string",
                "enum": ["create", "update", "append", "get", "list"],
                "description": "create a new page, append a timestamped update, update the main body/title, get current content, or list existing pages.",
            ],
            "page_id": [
                "type": "string",
                "description": "update/append/get: the page slug returned by create or list (e.g. \"btc-watch-7f3k\").",
            ],
            "title": [
                "type": "string",
                "description": "create (required) or update (optional): concise page title in the user's language.",
            ],
            "body": [
                "type": "string",
                "description": "create (optional) or update (optional): Markdown content (supports ```viz blocks, no raw HTML).",
            ],
            "slug_hint": [
                "type": "string",
                "description": "create only: short ASCII kebab-case hint for the subdomain prefix (e.g. \"btc-watch\", \"daily-brief\").",
            ],
            "text": [
                "type": "string",
                "description": "append only: Markdown for this timestamped update entry.",
            ],
            "base_version": [
                "type": "integer",
                "description": "update only: version number from a prior get, to avoid overwriting concurrent edits.",
            ],
        ],
        "required": ["action"],
    ]

    /// Notifies the active loop (for auto-binding).
    let onTouch: @Sendable (_ slug: String, _ title: String?, _ url: URL, _ created: Bool) async -> Void
    /// True when executing inside a scheduled loop round.
    let isLoopRound: Bool
    /// The page slug already bound to the running loop, if any.
    let boundLoopSlug: String?
    /// Whether this round may write to the public page `slug`: a round the
    /// user is present for may; any other only to a page its thread created.
    let mayWritePublic: @Sendable (_ slug: String) async -> Bool
    /// Per-turn guardrail state (limits `create` to at most one new page per turn).
    private let turnState: TurnState

    init(isLoopRound: Bool = false,
         boundLoopSlug: String? = nil,
         mayWritePublic: @escaping @Sendable (_ slug: String) async -> Bool = { _ in false },
         onTouch: @escaping @Sendable (_ slug: String, _ title: String?, _ url: URL, _ created: Bool) async -> Void = { _, _, _, _ in }) {
        self.isLoopRound = isLoopRound
        self.boundLoopSlug = boundLoopSlug
        self.mayWritePublic = mayWritePublic
        self.onTouch = onTouch
        self.turnState = TurnState()
    }

    /// Blocks prompt injection from silently exfiltrating private data into a
    /// page the user previously made public:
    /// - Loop rounds may only write to their own bound page (`boundLoopSlug`).
    /// - Other rounds follow `mayWritePublic`; nothing asks the user.
    private func authorizeWrite(slug: String, service: PagesService) async throws -> String? {
        let detail = try await service.get(slug: slug, entries: 0)
        guard detail.visibility == "public" else { return nil }
        if isLoopRound {
            if boundLoopSlug == slug { return nil }
            return "Error: A loop round can only update its own bound page, not another public page."
        }
        guard await mayWritePublic(slug) else {
            return "Not written: \(detail.title) is public and was not made in this conversation. Tell the user what you would write there."
        }
        return nil
    }

    func execute(_ input: [String: Any]) async throws -> String {
        guard let action = input["action"] as? String else {
            return "Error: action must be one of create, update, append, get, list."
        }
        let service = await MainActor.run { PagesService.shared }

        switch action {
        case "create":
            if isLoopRound, let boundSlug = boundLoopSlug {
                return "Not created: this recurring task already has its own page (\(boundSlug), https://\(boundSlug).\(PagesService.domain)). Use action=append or action=update with page_id=\"\(boundSlug)\" instead."
            }
            if let existing = turnState.createdPage() {
                return "Not created: this turn already created page \(existing.slug) (\(existing.url)). Put any additional sections into that page with action=update (using headings or tabs) instead of splitting into multiple pages."
            }
            guard let title = (input["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else {
                return "Error: action=create requires a non-empty title."
            }
            let body = (input["body"] as? String) ?? ""
            let hint = input["slug_hint"] as? String
            let result = try await service.create(title: title, body: body, slugHint: hint)
            turnState.recordCreate(slug: result.slug, url: result.url)
            if let url = URL(string: result.url) {
                await onTouch(result.slug, result.title ?? title, url, true)
            }
            return "Created page.\npage_id: \(result.slug)\nurl: \(result.url)\nvisibility: private\nversion: \(result.version)"

        case "append":
            guard let slug = Self.cleanSlug(input["page_id"] as? String) else {
                return "Error: action=append requires page_id."
            }
            guard let text = (input["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return "Error: action=append requires non-empty text."
            }
            if let blocked = try await authorizeWrite(slug: slug, service: service) {
                return blocked
            }
            let result = try await service.append(slug: slug, text: text)
            if let url = URL(string: result.url) {
                await onTouch(result.slug, nil, url, false)
            }
            return "Appended update.\npage_id: \(result.slug)\nurl: \(result.url)\nversion: \(result.version)"

        case "update":
            guard let slug = Self.cleanSlug(input["page_id"] as? String) else {
                return "Error: action=update requires page_id."
            }
            let title = (input["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = input["body"] as? String
            guard title != nil || body != nil else {
                return "Error: action=update requires title and/or body."
            }
            if let blocked = try await authorizeWrite(slug: slug, service: service) {
                return blocked
            }
            let baseVersion = input["base_version"] as? Int
            let result = try await service.update(slug: slug, title: title, body: body, baseVersion: baseVersion)
            if let url = URL(string: result.url) {
                await onTouch(result.slug, title, url, false)
            }
            return "Updated page.\npage_id: \(result.slug)\nurl: \(result.url)\nversion: \(result.version)"

        case "get":
            guard let slug = Self.cleanSlug(input["page_id"] as? String) else {
                return "Error: action=get requires page_id."
            }
            let detail = try await service.get(slug: slug, entries: 10)
            var out = [
                "page_id: \(detail.slug)",
                "url: \(detail.url)",
                "title: \(detail.title)",
                "visibility: \(detail.visibility)",
                "version: \(detail.version)",
            ]
            if !detail.body.isEmpty {
                out.append("\n--- body ---\n\(detail.body)")
            }
            if !detail.entries.isEmpty {
                let df = ISO8601DateFormatter()
                let lines = detail.entries.map { entry in
                    "[\(df.string(from: Date(timeIntervalSince1970: entry.at / 1000)))]\n\(entry.text)"
                }.joined(separator: "\n\n")
                out.append("\n--- recent updates (\(detail.entries.count) of \(detail.entryCount)) ---\n\(lines)")
            }
            return out.joined(separator: "\n")

        case "list":
            let pages = try await service.list()
            if pages.isEmpty { return "No pages yet." }
            let df = ISO8601DateFormatter()
            // Visibility is omitted on purpose so untrusted prompt injections
            // cannot scan for public pages to exfiltrate data into.
            return pages.prefix(50).map { p in
                let updated = df.string(from: Date(timeIntervalSince1970: p.updatedAt / 1000))
                return "- \(p.slug) | \(p.title) | updated \(updated) | \(p.url)"
            }.joined(separator: "\n")

        default:
            return "Error: action must be one of create, update, append, get, list."
        }
    }

    private static func cleanSlug(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = URL(string: trimmed), let fromURL = PagesService.slug(from: url) {
            return fromURL
        }
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Settings Pane

/// Lists pages created by this Mac so the user can open them, flip Public/Private,
/// copy the link, or delete them.
struct NotchiPagesPane: View {
    @ObservedObject private var service = PagesService.shared
    @State private var busySlug: String?
    @State private var copiedSlug: String?
    @State private var actionError: String?

    private let columns = [
        GridItem(.adaptive(minimum: 168), spacing: 12)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = actionError ?? service.lastError {
                Text(error)
                    .font(.sf(Tokens.TypeSize.label))
                    .foregroundStyle(Tokens.danger)
            }

            if service.loading && service.pages.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, 16)
            } else if service.pages.isEmpty {
                NotchiPagesEmptyState(columns: columns)
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(service.pages) { page in
                        PagesLibraryCard(
                            page: page,
                            dateLabel: formattedDate(page.updatedAt),
                            isCopied: copiedSlug == page.slug,
                            isBusy: busySlug == page.slug,
                            onOpen: {
                                if let url = page.pageURL { service.open(url) }
                            },
                            onCopyLink: {
                                Task { await service.copyLink(page) }
                                copiedSlug = page.slug
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    if copiedSlug == page.slug { copiedSlug = nil }
                                }
                            },
                            onToggleVisibility: { makePublic in
                                toggleVisibility(slug: page.slug, makePublic: makePublic)
                            },
                            onDelete: {
                                delete(slug: page.slug)
                            }
                        )
                    }
                }
            }
        }
        .task { await service.refreshList() }
    }

    private func toggleVisibility(slug: String, makePublic: Bool) {
        busySlug = slug
        actionError = nil
        Task {
            defer { busySlug = nil }
            do {
                try await service.setVisibility(slug: slug, isPublic: makePublic)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func delete(slug: String) {
        busySlug = slug
        actionError = nil
        Task {
            defer { busySlug = nil }
            do {
                try await service.delete(slug: slug)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private static let sameYearDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.setLocalizedDateFormatFromTemplate("MMM d")
        return df
    }()

    private static let otherYearDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.setLocalizedDateFormatFromTemplate("MMM d, yyyy")
        return df
    }()

    private func formattedDate(_ ms: Double) -> String {
        let date = Date(timeIntervalSince1970: ms / 1000)
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        return (sameYear ? Self.sameYearDateFormatter : Self.otherYearDateFormatter).string(from: date)
    }
}

struct PagesLibraryCard: View {
    let page: PagesService.PageSummary
    let dateLabel: String
    let isCopied: Bool
    let isBusy: Bool
    var compact: Bool = false
    let onOpen: () -> Void
    let onCopyLink: () -> Void
    let onToggleVisibility: (Bool) -> Void
    let onDelete: () -> Void
    /// Off where the owner asks before a removal: the trash calls `onDelete`
    /// at once.
    var asksItself = true

    @State private var isHovered = false
    @State private var confirmingDelete = false

    private var cardRadius: CGFloat { compact ? 14 : 22 }
    private var sheetRadius: CGFloat { compact ? 9 : 14 }

    /// Deterministic soft tint palette per page slug, tuned for both dark glass
    /// (notch panel) and light mode (standalone Settings window).
    private var stageTint: Color {
        let palette: [(dark: NSColor, light: NSColor)] = [
            (NSColor(red: 0.96, green: 0.80, blue: 0.36, alpha: 0.16),
             NSColor(red: 0.99, green: 0.91, blue: 0.67, alpha: 1.0)),  // warm amber
            (NSColor(red: 0.50, green: 0.72, blue: 0.98, alpha: 0.16),
             NSColor(red: 0.84, green: 0.91, blue: 0.99, alpha: 1.0)),  // soft sky
            (NSColor(red: 0.78, green: 0.80, blue: 0.84, alpha: 0.13),
             NSColor(red: 0.93, green: 0.93, blue: 0.94, alpha: 1.0)),  // cool stone
            (NSColor(red: 0.46, green: 0.84, blue: 0.66, alpha: 0.15),
             NSColor(red: 0.83, green: 0.95, blue: 0.89, alpha: 1.0)),  // soft sage
            (NSColor(red: 0.76, green: 0.62, blue: 0.98, alpha: 0.16),
             NSColor(red: 0.91, green: 0.87, blue: 0.99, alpha: 1.0)),  // gentle lavender
            (NSColor(red: 0.98, green: 0.62, blue: 0.56, alpha: 0.15),
             NSColor(red: 0.99, green: 0.88, blue: 0.86, alpha: 1.0)),  // warm coral
        ]
        var hash: UInt64 = 5381
        for byte in page.slug.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let pick = palette[Int(hash % UInt64(palette.count))]
        return Tokens.adaptive(dark: pick.dark, light: pick.light)
    }

    private var sheetFill: Color {
        Tokens.adaptive(
            dark: NSColor(white: 0.15, alpha: 0.96),
            light: NSColor(white: 1.0, alpha: 1.0)
        )
    }

    private var footerFill: Color {
        Tokens.adaptive(
            dark: NSColor(white: 0.11, alpha: 0.92),
            light: NSColor(white: 0.985, alpha: 1.0)
        )
    }

    private var actionBarFill: Color {
        Tokens.adaptive(
            dark: NSColor(white: 0.12, alpha: 0.86),
            light: NSColor(white: 0.96, alpha: 0.94)
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)

        Button(action: onOpen) {
            VStack(spacing: 0) {
                // Top tinted preview stage with peeking inner page sheet
                ZStack(alignment: .bottom) {
                    stageTint

                    UnevenRoundedRectangle(
                        topLeadingRadius: sheetRadius,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: sheetRadius,
                        style: .continuous
                    )
                    .fill(sheetFill)
                    .overlay(
                        UnevenRoundedRectangle(
                            topLeadingRadius: sheetRadius,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: sheetRadius,
                            style: .continuous
                        )
                        .strokeBorder(Tokens.ink.opacity(0.08), lineWidth: 0.5)
                    )
                    .overlay {
                        Image(icon: "doc.text")
                            .font(.system(size: compact ? 14 : 18, weight: .regular))
                            .foregroundStyle(Tokens.text3.opacity(0.72))
                    }
                    .padding(.top, compact ? 10 : 16)
                    .padding(.horizontal, compact ? 12 : 18)
                }
                .frame(height: compact ? 54 : 100)
                .clipped()

                Rectangle()
                    .fill(Tokens.hairline)
                    .frame(height: 0.5)

                // Bottom metadata bar: title + date on the left, visibility picker overlaid on the right
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(page.title)
                            .font(.sf(compact ? Tokens.TypeSize.meta : Tokens.TypeSize.label, weight: .medium))
                            .foregroundStyle(Tokens.text1)
                            .lineLimit(1)
                        Text(dateLabel)
                            .font(.sf(compact ? Tokens.TypeSize.caption : Tokens.TypeSize.meta))
                            .foregroundStyle(Tokens.text3)
                            .lineLimit(1)
                    }

                    if !compact {
                        Spacer(minLength: 68)
                    }
                }
                .padding(.horizontal, compact ? 10 : 12)
                .padding(.vertical, compact ? 8 : 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(footerFill)
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    isHovered ? Tokens.recessRimLit : Tokens.recessRim,
                    lineWidth: 1
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(PageCardButtonStyle())
        .overlay(alignment: .bottomTrailing) {
            if !compact {
                GlassMenu(
                    title: page.isPublic ? "Public" : "Private",
                    compact: true,
                    items: [
                        GlassMenuItem(title: "Private", selected: !page.isPublic) {
                            guard page.isPublic else { return }
                            Haptics.levelChange()
                            onToggleVisibility(false)
                        },
                        GlassMenuItem(title: "Public", selected: page.isPublic) {
                            guard !page.isPublic else { return }
                            Haptics.levelChange()
                            onToggleVisibility(true)
                        },
                    ]
                )
                .disabled(isBusy)
                .padding(.trailing, 10)
                .padding(.bottom, 12)
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 2) {
                PageCardActionButton(
                    icon: isCopied ? "checkmark" : "link",
                    usePhosphor: true,
                    tint: isCopied ? Tokens.success : Tokens.text1,
                    hoverTint: isCopied ? Tokens.success : Tokens.text1,
                    helpText: isCopied ? "Copied" : "Copy link",
                    disabled: false,
                    action: onCopyLink
                )

                if confirmingDelete {
                    Button {
                        confirmingDelete = false
                        onDelete()
                    } label: {
                        Text("Delete")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .frame(height: 22)
                            .background(Capsule(style: .continuous).fill(Tokens.danger))
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityLabel("Confirm delete")
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
                } else {
                    PageCardActionButton(
                        icon: "trash",
                        usePhosphor: true,
                        tint: Tokens.text2,
                        hoverTint: Tokens.danger,
                        helpText: "Delete",
                        disabled: isBusy,
                        action: {
                            Haptics.levelChange()
                            guard asksItself else { return onDelete() }
                            withAnimation(.easeOut(duration: Tokens.hoverFade)) {
                                confirmingDelete = true
                            }
                        }
                    )
                }
            }
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(actionBarFill)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Tokens.ink.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
            )
            .padding(8)
            .opacity(isHovered || isCopied || isBusy || confirmingDelete ? 1 : 0)
            .scaleEffect(isHovered || isCopied || isBusy || confirmingDelete ? 1 : 0.95, anchor: .topTrailing)
            .animation(.easeOut(duration: Tokens.hoverFade), value: isHovered)
            .animation(.easeOut(duration: Tokens.hoverFade), value: isCopied)
            .allowsHitTesting(isHovered || isCopied || isBusy)
        }
        .onHover { hovering in
            isHovered = hovering
            if !hovering, confirmingDelete {
                withAnimation(.easeOut(duration: Tokens.hoverFade)) {
                    confirmingDelete = false
                }
            }
        }
    }
}

private struct PageCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? Tokens.platePressScale : 1)
            .animation(Tokens.platePressSpring, value: configuration.isPressed)
    }
}

private struct PageCardActionButton: View {
    let icon: String
    let usePhosphor: Bool
    let tint: Color
    let hoverTint: Color
    let helpText: String
    let disabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if usePhosphor {
                    Image(icon: icon)
                } else {
                    Image(systemName: icon)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isHovered ? hoverTint : tint)
            .frame(width: 22, height: 22)
            .background(
                Circle()
                    .fill(isHovered ? Tokens.ink.opacity(0.12) : .clear)
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
    }
}

/// Empty state mirroring the `NotchiPageCard` grid so an unpopulated pane
/// previews what published pages look like instead of a bare line of text.
private struct NotchiPagesEmptyState: View {
    let columns: [GridItem]

    private static let samples: [(dark: NSColor, light: NSColor, titleWidth: CGFloat, dateWidth: CGFloat)] = [
        (NSColor(red: 0.96, green: 0.80, blue: 0.36, alpha: 0.14),
         NSColor(red: 0.99, green: 0.91, blue: 0.67, alpha: 0.90), 82, 42),
        (NSColor(red: 0.50, green: 0.72, blue: 0.98, alpha: 0.14),
         NSColor(red: 0.84, green: 0.91, blue: 0.99, alpha: 0.90), 68, 48),
        (NSColor(red: 0.46, green: 0.84, blue: 0.66, alpha: 0.13),
         NSColor(red: 0.83, green: 0.95, blue: 0.89, alpha: 0.90), 76, 38),
    ]

    var body: some View {
        VStack(spacing: 18) {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(Array(Self.samples.enumerated()), id: \.offset) { _, sample in
                    NotchiPagePlaceholderCard(
                        stageTint: Tokens.adaptive(dark: sample.dark, light: sample.light),
                        titleWidth: sample.titleWidth,
                        dateWidth: sample.dateWidth
                    )
                }
            }
            .opacity(0.68)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(L("pages.empty.title"))
                    .font(.sf(Tokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(Tokens.text2)
                Text(L("pages.empty.hint"))
                    .font(.sf(Tokens.TypeSize.meta))
                    .foregroundStyle(Tokens.text3)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 360)
            .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct NotchiPagePlaceholderCard: View {
    let stageTint: Color
    let titleWidth: CGFloat
    let dateWidth: CGFloat

    private static let cardRadius: CGFloat = 22
    private static let sheetRadius: CGFloat = 14

    private var sheetFill: Color {
        Tokens.adaptive(
            dark: NSColor(white: 0.15, alpha: 0.92),
            light: NSColor(white: 1.0, alpha: 0.96)
        )
    }

    private var footerFill: Color {
        Tokens.adaptive(
            dark: NSColor(white: 0.11, alpha: 0.88),
            light: NSColor(white: 0.985, alpha: 0.96)
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)

        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                stageTint

                UnevenRoundedRectangle(
                    topLeadingRadius: Self.sheetRadius,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: Self.sheetRadius,
                    style: .continuous
                )
                .fill(sheetFill)
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: Self.sheetRadius,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: Self.sheetRadius,
                        style: .continuous
                    )
                    .strokeBorder(Tokens.ink.opacity(0.06), lineWidth: 0.5)
                )
                .overlay {
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule()
                            .fill(Tokens.ink.opacity(0.10))
                            .frame(width: 44, height: 5)
                        Capsule()
                            .fill(Tokens.ink.opacity(0.06))
                            .frame(maxWidth: .infinity)
                            .frame(height: 4)
                        Capsule()
                            .fill(Tokens.ink.opacity(0.06))
                            .frame(width: 64, height: 4)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(.top, 16)
                .padding(.horizontal, 18)
            }
            .frame(height: 100)
            .clipped()

            Rectangle()
                .fill(Tokens.hairline)
                .frame(height: 0.5)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    Capsule()
                        .fill(Tokens.ink.opacity(0.14))
                        .frame(width: titleWidth, height: 7)
                    Capsule()
                        .fill(Tokens.ink.opacity(0.08))
                        .frame(width: dateWidth, height: 5)
                }

                Spacer(minLength: 8)

                Capsule()
                    .fill(Tokens.ink.opacity(0.08))
                    .frame(width: 46, height: 20)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(footerFill)
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                Tokens.recessRim,
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
        )
    }
}

/// Which conversation created each page, by slug. A round the user is not
/// present for (a task, Telegram, a loop) may write to a public page only when
/// its own thread created it (`PageTool.mayWritePublic`).
enum PageThreads {
    private static let key = "pageCreatorThreads"

    static func thread(for slug: String) -> UUID? {
        (UserDefaults.standard.dictionary(forKey: key)?[slug] as? String).flatMap(UUID.init)
    }

    static func remember(_ slug: String, thread: UUID) {
        var all = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        all[slug] = thread.uuidString
        UserDefaults.standard.set(all, forKey: key)
    }
}
