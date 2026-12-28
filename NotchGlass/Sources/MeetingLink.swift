import Foundation

/// A meeting a calendar reminder can open: "Join" on the reminder's banner and
/// under its message, until `until`.
struct MeetingJoin: Codable, Equatable, Hashable, Sendable {
    /// The invitation's own https link, as written.
    let url: URL
    let until: Date

    /// How long after the start the button stays.
    static let grace: TimeInterval = 5 * 60

    func open(at now: Date = Date()) -> Bool { now < until }
}

/// Finds the one meeting link in a calendar event, by fixed rules. The page's
/// host has to be the service's own, or under it, and its path a meeting's: a
/// calendar invitation can come from anyone.
enum MeetingLink {
    enum Service: String, CaseIterable { case zoom, meet, teams, webex, feishu, tencent }

    /// The event's own link field decides. Without one there, the location and
    /// the notes are read together: two different meetings in them (a repeating
    /// meeting whose notes keep an old link) leave no telling which, so none.
    static func find(url: URL?, location: String?, notes: String?) -> URL? {
        if let url, meeting(url) != nil { return url }
        var found: [(key: String, url: URL)] = []
        for text in [location, notes] {
            for url in links(in: text ?? "") {
                if let key = meeting(url) { found.append((key, url)) }
            }
        }
        guard let first = found.first, found.allSatisfy({ $0.key == first.key }) else { return nil }
        // The same meeting written twice: the one that carries its passcode.
        return (found.first { $0.url.query != nil } ?? first).url
    }

    /// Every https link written in `text`, plain or in HTML.
    static func links(in text: String) -> [URL] {
        guard text.range(of: "https://", options: .caseInsensitive) != nil else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range, in: text) else { return nil }
            var link = String(text[r]).replacingOccurrences(of: "&amp;", with: "&")
            while let last = link.last, ".,;:!?'*_~".contains(last) { link.removeLast() }
            return URL(string: link)
        }
    }

    /// Ends at a space, a quote, a bracket or anything outside ASCII: Chinese
    /// invitations put the next word right after the link. Only the scheme
    /// ignores case: folded, that range holds "s" and "k" too (ſ, K).
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?i:https://)[^\s<>"'`()\[\]{}|\\^\u0080-\uFFFF]+"#)

    /// Which meeting `url` opens, nil when it is not one of the services'
    /// meeting pages. Two links to one meeting have one key.
    static func meeting(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), let service = service(host) else { return nil }
        let path = parts.path
        func id(_ pattern: String) -> String? {
            guard let r = try? NSRegularExpression(pattern: "^(?:\(pattern))/?$", options: .caseInsensitive),
                  let m = r.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) else { return nil }
            for i in 1..<max(m.numberOfRanges, 1) {
                if let r = Range(m.range(at: i), in: path) { return path[r].lowercased() }
            }
            return path.lowercased()
        }
        let found: String?
        switch service {
        case .zoom:
            found = id(#"/(?:j|w|wc/join)/(\d{6,})|/wc/(\d{6,})/join|/my/([\w.\-]+)"#)
        case .meet:
            found = id(#"/([a-z]{3}-[a-z]{4}-[a-z]{3})|/(lookup/[\w\-]+)"#)
        case .teams:
            found = id(#"/l/meetup-join/([^/]+/.+)|/meet/(\w+)"#)
        case .webex:
            if let room = id(#"/(?:meet|join)/([^/]+)|/[^/]+/j\.php|/(?:wbxmjs/joinservice|webappng)/.*?/meeting/(?:download|info)/([^/]+)"#) {
                let mtid = parts.queryItems?.first { $0.name.lowercased() == "mtid" }?.value
                // `j.php` names its meeting in the query only.
                if room.hasSuffix("/j.php") { found = mtid.map { $0.lowercased() } } else { found = room }
            } else {
                found = nil
            }
        case .feishu:
            found = id(#"/j/(\d{6,})"#)
        case .tencent:
            found = id(#"/(?:dm|dw|s|p)/([\w\-]+)"#)
        }
        // A personal room or passcode link is its host's: two companies can
        // have a room of the same name.
        return found.map { service.rawValue + ":" + (service == .webex ? host + ":" : "") + $0 }
    }

    private static func service(_ host: String) -> Service? {
        func under(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if under("zoom.us") || under("zoom.com") || under("zoom.com.cn") || under("zoomgov.com") { return .zoom }
        if host == "meet.google.com" { return .meet }
        if under("teams.microsoft.com") || under("teams.live.com") || under("teams.microsoft.us") { return .teams }
        if under("webex.com") { return .webex }
        if under("feishu.cn") || under("larksuite.com") || under("larkoffice.com") { return .feishu }
        if under("meeting.tencent.com") || under("voovmeeting.com") { return .tencent }
        return nil
    }
}
