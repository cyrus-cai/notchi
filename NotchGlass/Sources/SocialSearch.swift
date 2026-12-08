import Foundation

/// Searches posts and videos on one social platform through the Notchi gateway
/// (`POST /v1/social`). Free to the user, offered for every provider beside
/// `web_search`, and independent of the chosen web search backend. Its results
/// go to the same source list a web search fills.
struct SocialSearchTool: SourcedTool {
    static let toolName = "social_search"

    static let platforms = ["reddit", "youtube", "tiktok", "xiaohongshu", "bilibili", "zhihu", "weibo", "douyin"]

    let name = toolName
    let description = """
    Searches posts and videos on one social platform for what people are \
    saying: opinions, reviews, experiences, tips, trends. Use Chinese platforms \
    (xiaohongshu, bilibili, zhihu, weibo, douyin) for Chinese-language topics and \
    reddit, youtube, tiktok otherwise. Plain facts, news and documentation stay \
    with web_search. One search takes 10 to 60 seconds; independent platforms \
    can be searched in the SAME turn. Cite the posts you use by their links.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "platform": [
                "type": "string",
                "enum": platforms,
                "description": "The platform to search.",
            ],
            "query": ["type": "string", "description": "The search query, in the platform's language."],
        ],
        "required": ["platform", "query"],
    ]

    /// The platform's name as the user reads it.
    static func displayName(_ platform: String) -> String {
        switch platform {
        case "reddit": return "Reddit"
        case "youtube": return "YouTube"
        case "tiktok": return "TikTok"
        default: return L("social.platform.\(platform)")
        }
    }

    func execute(_ input: [String: Any]) async throws -> String {
        try await runSourced(input).text
    }

    func runSourced(_ input: [String: Any]) async throws -> (text: String, sources: [WebSource]) {
        let platform = (input["platform"] as? String)?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        guard Self.platforms.contains(platform) else {
            return ("Error: `platform` must be one of \(Self.platforms.joined(separator: ", ")).", [])
        }
        guard let query = (input["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return ("Error: empty search query.", [])
        }
        let label = Self.displayName(platform)
        let results: [NoNoAccount.SocialResult]
        do {
            results = try await NoNoAccount.shared.socialSearch(platform: platform, query: query)
        } catch let failure as NoNoAccount.SocialSearchFailure {
            return ("Error: the \(label) search failed (\(failure.message)). No posts were retrieved. "
                    + "Say the social search failed; do not present anything as a post from \(label).", [])
        }
        guard !results.isEmpty else {
            return ("The \(label) search returned no posts for \"\(query)\".", [])
        }

        let blocks = results.enumerated().map { (i, r) -> String in
            var meta: [String] = []
            if let author = r.author, !author.isEmpty { meta.append(author) }
            if let date = r.date { meta.append(String(date.prefix(10))) }
            let stats = r.stats.sorted { $0.key < $1.key }.map { "\($0.key) \(Int($0.value))" }
            meta.append(contentsOf: stats)
            let header = meta.isEmpty ? r.title : "\(r.title) (\(meta.joined(separator: ", ")))"
            let body = r.text == r.title ? "" : "\n   \(r.text.replacingOccurrences(of: "\n", with: " "))"
            return "[\(i + 1)] \(header)\(body)\n   \(r.url)"
        }
        let text = "\(label) posts for \"\(query)\":\n\n" + blocks.joined(separator: "\n\n")

        var seen = Set<String>()
        let sources: [WebSource] = results.compactMap { r in
            guard seen.insert(r.url).inserted else { return nil }
            return WebSource(title: r.title, url: r.url, date: r.date.map { String($0.prefix(10)) })
        }
        return (text, sources)
    }
}
