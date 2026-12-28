import Contacts
import Foundation
import SQLite3

// iMessage External Agents (Quest, Instinct, Grok Bot, and any custom iMessage
// endpoint the user connects).
//
// Each endpoint is a real, stateful Messages thread (`~/Library/Messages/chat.db`)
// shared by three parties: the user (in Notchi or Messages.app), the external
// agent, and Notchi's main brain.
//
// Two ways to interact with the same shared thread:
//   1. Direct passthrough: `@instinct ...` / `@quest ...` / `@grok ...` or a
//      high-confidence Jev passthrough route — sends verbatim and streams
//      incoming bubbles back without waking the main LLM.
//   2. Orchestrated delegation: Notchi reads the agent's distilled routing
//      profile (L0) and recent thread messages (L1) and delegates via
//      `text_agent`.
//
// Routing rules are never hardcoded as static "exclusive capabilities"; instead
// `TextAgentRuleDistiller` periodically + incrementally distills each agent's
// real `chat.db` history into positive rules, negative boundaries, and active
// hot state, which Jev (`/v1/agentroute`) evaluates in real time.

// MARK: - Endpoint Registry

struct TextAgentEndpoint: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String          // lowercase identifier, e.g. "instinct", "quest", "grok"
    var title: String       // display name, e.g. "Instinct", "Quest", "Grok"
    var aliases: [String]   // lowercase contact/mention aliases

    private var savedHandleKey: String { "textAgent.handle.\(id)" }
    private var authorizedKey: String { "textAgent.authorized.\(id)" }
    private var disabledKey: String { "textAgent.disabled.\(id)" }

    var isAuthorized: Bool {
        UserDefaults.standard.bool(forKey: authorizedKey) // internal-state: one-time user authorization for this agent
    }

    func setAuthorized(_ allowed: Bool) {
        UserDefaults.standard.set(allowed, forKey: authorizedKey) // internal-state: one-time user authorization for this agent
    }

    var isDisabled: Bool {
        UserDefaults.standard.bool(forKey: disabledKey) // internal-state: user disabled this iMessage agent
    }

    func setDisabled(_ disabled: Bool) {
        UserDefaults.standard.set(disabled, forKey: disabledKey) // internal-state: user disabled this iMessage agent
    }

    func savedHandle() -> String? {
        guard let saved = UserDefaults.standard.string(forKey: savedHandleKey), // internal-state: agent number from action=connect
              !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return saved
    }

    func saveHandle(_ handle: String) {
        UserDefaults.standard.set(handle, forKey: savedHandleKey) // internal-state: agent number from action=connect
    }

    /// The saved number first, then a Contacts card matching the agent's title or alias.
    func handle(promptContacts: Bool = true) async -> String? {
        if let saved = savedHandle() { return saved }
        return await contactHandle(promptContacts: promptContacts)
    }

    /// Returns the contact's avatar image data (`thumbnailImageData` or `imageData`)
    /// from Contacts (the same avatar Messages.app displays), when Contacts is authorized.
    func avatarData(handle: String, promptContacts: Bool = false) async -> Data? {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        let store = CNContactStore()
        if status != .authorized {
            guard promptContacts else { return nil }
            guard (try? await PermissionPromptGate.during { try await store.requestAccess(for: .contacts) }) == true
            else { return nil }
        }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                    CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
                    CNContactThumbnailImageDataKey, CNContactImageDataKey] as [CNKeyDescriptor]
        // 1. Try matching directly by phone number or email handle.
        if handle.contains("@") {
            let pred = CNContact.predicateForContacts(matchingEmailAddress: handle)
            if let card = (try? store.unifiedContacts(matching: pred, keysToFetch: keys))?.first,
               let data = card.thumbnailImageData ?? card.imageData {
                return data
            }
        } else {
            let pred = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle))
            if let card = (try? store.unifiedContacts(matching: pred, keysToFetch: keys))?.first,
               let data = card.thumbnailImageData ?? card.imageData {
                return data
            }
        }
        // 2. Fall back to matching by agent title/alias.
        let wanted = Set(([title.lowercased(), id.lowercased()] + aliases.map { $0.lowercased() })
            .filter { !$0.isEmpty })
        for query in [title] + aliases {
            let predicate = CNContact.predicateForContacts(matchingName: query)
            guard let cards = try? store.unifiedContacts(matching: predicate, keysToFetch: keys) else { continue }
            if let card = cards.first(where: { card in
                let full = "\(card.givenName) \(card.familyName)".trimmingCharacters(in: .whitespaces).lowercased()
                return wanted.contains(full)
                    || wanted.contains(card.nickname.lowercased())
                    || wanted.contains(card.organizationName.lowercased())
            }), let data = card.thumbnailImageData ?? card.imageData {
                return data
            }
        }
        return nil
    }

    /// A card whose name, nickname or company matches the agent's title or alias.
    /// "Group Instinct" is a different number and does not count.
    private func contactHandle(promptContacts: Bool) async -> String? {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        let store = CNContactStore()
        if status != .authorized {
            guard promptContacts else { return nil }
            guard (try? await PermissionPromptGate.during { try await store.requestAccess(for: .contacts) }) == true
            else { return nil }
        }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                    CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
            as [CNKeyDescriptor]
        let wanted = Set(([title.lowercased(), id.lowercased()] + aliases.map { $0.lowercased() })
            .filter { !$0.isEmpty })
        for query in [title] + aliases {
            let predicate = CNContact.predicateForContacts(matchingName: query)
            guard let cards = try? store.unifiedContacts(matching: predicate, keysToFetch: keys) else { continue }
            let card = cards.first { card in
                let full = "\(card.givenName) \(card.familyName)".trimmingCharacters(in: .whitespaces).lowercased()
                return wanted.contains(full)
                    || wanted.contains(card.nickname.lowercased())
                    || wanted.contains(card.organizationName.lowercased())
            }
            if let card {
                if let phone = card.phoneNumbers.first?.value.stringValue {
                    return TextAgentStore.normalized(phone)
                }
                if let email = card.emailAddresses.first {
                    return String(email.value)
                }
            }
        }
        return nil
    }
}

enum TextAgentRegistry {
    private static let customKey = "textAgent.customEndpoints.v1"
    private static let lock = NSLock()

    static let builtIn: [TextAgentEndpoint] = [
        TextAgentEndpoint(id: "quest", title: "Quest", aliases: ["quest"]),
        TextAgentEndpoint(id: "instinct", title: "Instinct", aliases: ["instinct"]),
        TextAgentEndpoint(id: "grok", title: "Grok", aliases: ["grok", "grok bot", "grokbot", "xai"]),
        TextAgentEndpoint(id: "chatgpt", title: "ChatGPT", aliases: ["chatgpt", "1-800-chatgpt", "openai"]),
        TextAgentEndpoint(id: "poke", title: "Poke", aliases: ["poke", "poke ai"]),
        TextAgentEndpoint(id: "perplexity", title: "Perplexity", aliases: ["perplexity", "perplexity ai"]),
        TextAgentEndpoint(id: "claude", title: "Claude", aliases: ["claude", "claude ai"]),
        TextAgentEndpoint(id: "muse", title: "Muse", aliases: ["muse"]),
        TextAgentEndpoint(id: "meta_ai", title: "Meta AI", aliases: ["meta ai"]),
    ]

    /// Known AI provider email domains used for generic Contacts discovery.
    private static let knownAIDomains: [String] = [
        "@x.ai", "@grok.", "@instinct.", "@quest.", "@poke.",
        "@openai.", "@anthropic.", "@perplexity.", "@linq.",
    ]

    /// Keywords in a contact's organization, job title, or nickname that mark
    /// an iMessage-capable AI agent.
    private static let agentTagMarkers: [String] = [
        "ai agent", "ai assistant", "imessage bot", "ai bot", "#agent", "#ai",
    ]

    static func customEndpoints() -> [TextAgentEndpoint] {
        lock.lock(); defer { lock.unlock() }
        guard let data = UserDefaults.standard.data(forKey: customKey), // internal-state: connected custom iMessage agents
              let decoded = try? JSONDecoder().decode([TextAgentEndpoint].self, from: data) else { return [] }
        return decoded
    }

    static func allEndpoints() -> [TextAgentEndpoint] {
        var result = builtIn
        var seen = Set(builtIn.map(\.id))
        for custom in customEndpoints() where !seen.contains(custom.id) {
            seen.insert(custom.id)
            result.append(custom)
        }
        return result
    }

    static func normalizeID(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = lower.map { c -> Character in
            (c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")) ? c : "_"
        }
        return String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
    }

    static func endpoint(named raw: String) -> TextAgentEndpoint? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return allEndpoints().first { ep in
            ep.id == key || ep.title.lowercased() == key || ep.aliases.contains(key)
        }
    }

    /// Registers (or updates) an endpoint with its handle. Works for built-in
    /// agents as well as any new custom iMessage bot.
    @discardableResult
    static func connect(id rawID: String, title rawTitle: String? = nil, handle rawHandle: String) -> TextAgentEndpoint? {
        let id = normalizeID(rawID)
        guard !id.isEmpty, id != "notchi" else { return nil }
        let normalizedHandle = TextAgentStore.normalized(rawHandle)
        guard !normalizedHandle.isEmpty else { return nil }

        if let existing = builtIn.first(where: { $0.id == id }) {
            existing.saveHandle(normalizedHandle)
            return existing
        }

        let title = (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? id.prefix(1).uppercased() + id.dropFirst()
        let ep = TextAgentEndpoint(id: id, title: title, aliases: [id, title.lowercased()])
        ep.saveHandle(normalizedHandle)

        lock.lock()
        var list = (UserDefaults.standard.data(forKey: customKey) // internal-state: connected custom iMessage agents
            .flatMap { try? JSONDecoder().decode([TextAgentEndpoint].self, from: $0) }) ?? []
        list.removeAll { $0.id == id }
        list.append(ep)
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: customKey) // internal-state: connected custom iMessage agents
        }
        lock.unlock()
        return ep
    }

    /// Removes a manually added custom endpoint and its saved handle/state.
    static func removeCustom(id rawID: String) {
        let id = normalizeID(rawID)
        guard !id.isEmpty, !builtIn.contains(where: { $0.id == id }) else { return }
        lock.lock()
        var list = (UserDefaults.standard.data(forKey: customKey) // internal-state: connected custom iMessage agents
            .flatMap { try? JSONDecoder().decode([TextAgentEndpoint].self, from: $0) }) ?? []
        list.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: customKey) // internal-state: connected custom iMessage agents
        }
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: "textAgent.handle.\(id)") // internal-state: agent number from action=connect
        UserDefaults.standard.removeObject(forKey: "textAgent.disabled.\(id)") // internal-state: user disabled this iMessage agent
        UserDefaults.standard.removeObject(forKey: "textAgent.authorized.\(id)") // internal-state: one-time user authorization for this agent
    }

    static func isCustom(_ id: String) -> Bool {
        !builtIn.contains { $0.id == id }
    }

    /// One iMessage agent detected on this Mac (from saved handles or Contacts),
    /// for display in Settings.
    struct DetectedAgent: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let handle: String
        let avatarData: Data?
        let hasRules: Bool
        let hasActiveHot: Bool
        let isDisabled: Bool
        let isCustom: Bool
    }

    /// Detects available iMessage agents on this Mac:
    /// 1. Built-in & manually added endpoints whose handle is saved or in Contacts.
    /// 2. Generic Contacts discovery for any other contact tagged as an AI agent
    ///    or using a known AI provider email domain.
    /// Pass `promptContacts: false` when opening Settings passively so no OS
    /// permission dialog pops up unexpectedly.
    static func detectAvailable(promptContacts: Bool = false) async -> [DetectedAgent] {
        var found: [DetectedAgent] = []
        var seenHandles: Set<String> = []
        var seenIDs: Set<String> = []

        for ep in allEndpoints() {
            guard let handle = await ep.handle(promptContacts: promptContacts) else { continue }
            let norm = TextAgentStore.normalized(handle)
            guard !norm.isEmpty, !seenHandles.contains(norm) else { continue }
            seenHandles.insert(norm)
            seenIDs.insert(ep.id)
            let avatar = await ep.avatarData(handle: handle, promptContacts: promptContacts)
            let profile = TextAgentRoutingStore.shared.profile(for: ep.id)
            found.append(DetectedAgent(
                id: ep.id,
                title: ep.title,
                handle: handle,
                avatarData: avatar,
                hasRules: profile.map { !$0.positiveRules.isEmpty } ?? false,
                hasActiveHot: profile?.activeHotText != nil,
                isDisabled: ep.isDisabled,
                isCustom: isCustom(ep.id)
            ))
        }

        // Generic discovery in Contacts (only if Contacts is already authorized,
        // or if the caller explicitly opted in to prompting).
        for discovered in discoverContactAgents(promptContacts: promptContacts) {
            let norm = TextAgentStore.normalized(discovered.handle)
            guard !norm.isEmpty, !seenHandles.contains(norm), !seenIDs.contains(discovered.endpoint.id) else { continue }
            seenHandles.insert(norm)
            seenIDs.insert(discovered.endpoint.id)
            let ep = discovered.endpoint
            let profile = TextAgentRoutingStore.shared.profile(for: ep.id)
            found.append(DetectedAgent(
                id: ep.id,
                title: ep.title,
                handle: discovered.handle,
                avatarData: discovered.avatarData,
                hasRules: profile.map { !$0.positiveRules.isEmpty } ?? false,
                hasActiveHot: profile?.activeHotText != nil,
                isDisabled: ep.isDisabled,
                isCustom: false
            ))
        }
        return found
    }

    private struct DiscoveredContactAgent {
        let endpoint: TextAgentEndpoint
        let handle: String
        let avatarData: Data?
    }

    private static func discoverContactAgents(promptContacts: Bool) -> [DiscoveredContactAgent] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return [] }
        let store = CNContactStore()
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                    CNContactOrganizationNameKey, CNContactJobTitleKey,
                    CNContactPhoneNumbersKey, CNContactEmailAddressesKey,
                    CNContactThumbnailImageDataKey, CNContactImageDataKey] as [CNKeyDescriptor]
        let req = CNContactFetchRequest(keysToFetch: keys)
        var results: [DiscoveredContactAgent] = []
        try? store.enumerateContacts(with: req) { card, _ in
            let meta = [card.organizationName, card.jobTitle, card.nickname]
                .joined(separator: " ").lowercased()
            let emails = card.emailAddresses.map { String($0.value).lowercased() }
            let hasTag = agentTagMarkers.contains { meta.contains($0) }
            let hasDomain = emails.contains { email in knownAIDomains.contains { email.contains($0) } }
            guard hasTag || hasDomain else { return }

            let handle: String? = card.phoneNumbers.first.map { TextAgentStore.normalized($0.value.stringValue) }
                ?? emails.first
            guard let handle, !handle.isEmpty else { return }

            let fullName = "\(card.givenName) \(card.familyName)".trimmingCharacters(in: .whitespaces)
            let title = !fullName.isEmpty ? fullName
                : (!card.nickname.isEmpty ? card.nickname : card.organizationName)
            let id = normalizeID(title)
            guard !id.isEmpty, id != "notchi" else { return }
            let ep = TextAgentEndpoint(id: id, title: title, aliases: [id, title.lowercased()])
            results.append(DiscoveredContactAgent(
                endpoint: ep,
                handle: handle,
                avatarData: card.thumbnailImageData ?? card.imageData
            ))
        }
        return results
    }

    /// Resolves every enabled endpoint that currently has a usable handle (saved or in Contacts).
    static func connectedEndpoints() async -> [(endpoint: TextAgentEndpoint, handle: String)] {
        var connected: [(TextAgentEndpoint, String)] = []
        var seenHandles: Set<String> = []
        for ep in allEndpoints() where !ep.isDisabled {
            if let handle = await ep.handle(promptContacts: false) {
                let norm = TextAgentStore.normalized(handle)
                if !norm.isEmpty, !seenHandles.contains(norm) {
                    seenHandles.insert(norm)
                    connected.append((ep, handle))
                }
            }
        }
        for discovered in discoverContactAgents(promptContacts: false) where !discovered.endpoint.isDisabled {
            let norm = TextAgentStore.normalized(discovered.handle)
            if !norm.isEmpty, !seenHandles.contains(norm) {
                seenHandles.insert(norm)
                connected.append((discovered.endpoint, discovered.handle))
            }
        }
        return connected
    }

    /// Parses a leading `@agent <message>` direct passthrough mention.
    /// Never matches `@issue`, `@loop`, disabled agents, or unregistered tokens.
    static func parseDirectMention(_ raw: String) -> (endpoint: TextAgentEndpoint, body: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return nil }
        let afterAt = trimmed.dropFirst()
        guard let splitIdx = afterAt.firstIndex(where: { $0.isWhitespace || $0 == ":" || $0 == "：" || $0 == "," || $0 == "，" }) else {
            return nil
        }
        let token = String(afterAt[..<splitIdx]).lowercased()
        guard let ep = endpoint(named: token), !ep.isDisabled else { return nil }
        let rest = afterAt[splitIdx...].drop(while: { $0.isWhitespace || $0 == ":" || $0 == "：" || $0 == "," || $0 == "，" })
        let body = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return (ep, body)
    }
}

// MARK: - chat.db Read-Only Store

/// One message in an agent's thread, as Messages stored it.
struct TextAgentMessage: Sendable {
    let rowID: Int64
    let fromMe: Bool
    let date: Date
    let text: String
    let attachments: [String]
}

enum TextAgentStoreError: Error {
    case noAccess
    case failed(String)
}

/// Read-only access to the one-to-one thread with an agent in chat.db.
enum TextAgentStore {
    static let databasePath = NSHomeDirectory() + "/Library/Messages/chat.db"

    /// "+1 (650) 709-6957" → "+16507096957". Email handles pass through.
    static func normalized(_ handle: String) -> String {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") { return trimmed.lowercased() }
        let digits = trimmed.filter(\.isNumber)
        return trimmed.hasPrefix("+") ? "+" + digits : digits
    }

    /// The handle's digits without a country code guess, for matching a
    /// number saved without one.
    private static func matchPattern(_ handle: String) -> String {
        if handle.contains("@") { return handle }
        return "%" + String(handle.filter(\.isNumber).suffix(10))
    }

    private static func open() throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2("file:\(databasePath)?mode=ro", &db, flags | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            throw TextAgentStoreError.noAccess
        }
        sqlite3_busy_timeout(db, 2000)
        // Opening succeeds without Full Disk Access; the first read fails.
        if sqlite3_exec(db, "SELECT 1 FROM message LIMIT 1", nil, nil, nil) != SQLITE_OK {
            sqlite3_close(db)
            throw TextAgentStoreError.noAccess
        }
        return db
    }

    /// Whether Notchi can read chat.db, i.e. has Full Disk Access.
    static func canRead() -> Bool {
        guard let db = try? open() else { return false }
        sqlite3_close(db)
        return true
    }

    /// The newest message ROWID in the agent's thread, 0 when there is none.
    static func lastRowID(handle: String) throws -> Int64 {
        try messages(handle: handle, after: 0, limit: 1, newestFirst: true).first?.rowID ?? 0
    }

    /// Messages in the agent's one-to-one thread with ROWID > `after`.
    static func messages(handle: String, after: Int64, limit: Int, newestFirst: Bool = false,
                         onlyIncoming: Bool = false) throws -> [TextAgentMessage] {
        let db = try open()
        defer { sqlite3_close(db) }
        let sql = """
        SELECT m.ROWID, m.is_from_me, m.date, m.text, m.attributedBody,
               (SELECT group_concat(COALESCE(a.filename, a.transfer_name), char(31))
                  FROM message_attachment_join maj JOIN attachment a ON a.ROWID = maj.attachment_id
                 WHERE maj.message_id = m.ROWID)
          FROM message m
          JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
          JOIN chat c ON c.ROWID = cmj.chat_id
         WHERE (c.chat_identifier = ?1 OR c.chat_identifier LIKE ?2)
           AND c.style = 45
           AND m.ROWID > ?3
           AND m.associated_message_type = 0
           AND m.item_type = 0
           \(onlyIncoming ? "AND m.is_from_me = 0" : "")
         ORDER BY m.ROWID \(newestFirst ? "DESC" : "ASC")
         LIMIT ?4
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw TextAgentStoreError.failed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, handle, -1, transient)
        sqlite3_bind_text(statement, 2, matchPattern(handle), -1, transient)
        sqlite3_bind_int64(statement, 3, after)
        sqlite3_bind_int(statement, 4, Int32(limit))

        var rows: [TextAgentMessage] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let rowID = sqlite3_column_int64(statement, 0)
            let fromMe = sqlite3_column_int(statement, 1) != 0
            // Nanoseconds since 2001-01-01 (seconds on very old databases).
            let raw = Double(sqlite3_column_int64(statement, 2))
            let date = Date(timeIntervalSinceReferenceDate: raw > 1e12 ? raw / 1e9 : raw)
            var text = ""
            if let cText = sqlite3_column_text(statement, 3) { text = String(cString: cText) }
            if text.isEmpty, let blob = sqlite3_column_blob(statement, 4) {
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 4)))
                text = attributedBodyText(data) ?? ""
            }
            text = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            var files: [String] = []
            if let cFiles = sqlite3_column_text(statement, 5) {
                files = String(cString: cFiles).split(separator: "\u{1F}").map {
                    ($0 as NSString).expandingTildeInPath
                }
            }
            if text.isEmpty && files.isEmpty { continue }
            rows.append(TextAgentMessage(rowID: rowID, fromMe: fromMe, date: date, text: text, attachments: files))
        }
        return rows
    }

    /// The plain string inside an `attributedBody` typedstream, where newer
    /// macOS keeps the text when `message.text` is NULL: "NSString", a few
    /// class bytes, '+', a length, then UTF-8.
    static func attributedBodyText(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard let marker = "NSString".data(using: .utf8),
              let found = data.range(of: marker) else { return nil }
        var i = found.upperBound - data.startIndex
        let limit = min(i + 12, bytes.count)
        while i < limit, bytes[i] != 0x2B { i += 1 }
        guard i < limit else { return nil }
        i += 1
        guard i < bytes.count else { return nil }
        var length = 0
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8
            i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3]) << 16 | Int(bytes[i + 4]) << 24
            i += 5
        default:
            length = Int(bytes[i])
            i += 1
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(data: Data(bytes[i..<(i + length)]), encoding: .utf8)
    }

    static func format(_ rows: [TextAgentMessage], title: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return rows.map { row in
            var line = "[\(f.string(from: row.date))] \(row.fromMe ? "User" : title): \(row.text)"
            for file in row.attachments { line += "\n  attachment: \(file)" }
            return line
        }.joined(separator: "\n")
    }
}

// MARK: - Auto-Distilled Dynamic Routing Profiles

/// Per-agent routing profile automatically distilled from real `chat.db` history
/// and periodically refreshed. Never hardcoded.
struct TextAgentRouteProfile: Codable, Equatable, Sendable {
    var agentID: String
    var title: String
    /// Learned positive routing rule: what the user actually uses this agent for.
    var positiveRules: String
    /// Learned boundaries & user corrections: what NOT to route here.
    var negativeRules: String
    /// Short-lived active thread state (ongoing errand, pending question).
    var hotState: String
    /// True when the newest message is recent and from the agent waiting on user input.
    var awaitingReply: Bool
    /// Highest `chat.db` ROWID seen when this profile was distilled.
    var lastRowID: Int64
    var lastMessageDate: Date?
    var updatedAt: Date

    /// Compact rule string fed to Jev (`/v1/agentroute`).
    var jevRuleText: String {
        var parts: [String] = []
        if !positiveRules.isEmpty { parts.append("Use for: \(positiveRules)") }
        if !negativeRules.isEmpty { parts.append("Do not use for: \(negativeRules)") }
        return String(parts.joined(separator: " ").prefix(760))
    }

    /// Active hot state only stays hot when fresh (within 24 hours).
    var activeHotText: String? {
        guard !hotState.isEmpty else { return nil }
        if let last = lastMessageDate, Date().timeIntervalSince(last) > 24 * 3600 { return nil }
        let prefix = awaitingReply ? "[Awaiting user reply] " : ""
        return String((prefix + hotState).prefix(380))
    }
}

final class TextAgentRoutingStore: @unchecked Sendable {
    static let shared = TextAgentRoutingStore()

    private let lock = NSLock()
    private var profiles: [String: TextAgentRouteProfile] = [:]

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("NotchGlass", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("text-agent-routes.json")
    }

    private init() {
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.fileURL),
              let decoded = try? JSONDecoder().decode([String: TextAgentRouteProfile].self, from: data) else { return }
        profiles = decoded
    }

    private func persistLocked() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    func profile(for agentID: String) -> TextAgentRouteProfile? {
        lock.lock(); defer { lock.unlock() }
        return profiles[agentID.lowercased()]
    }

    func allProfiles() -> [TextAgentRouteProfile] {
        lock.lock(); defer { lock.unlock() }
        return Array(profiles.values).sorted { $0.agentID < $1.agentID }
    }

    func save(_ profile: TextAgentRouteProfile) {
        lock.lock()
        profiles[profile.agentID.lowercased()] = profile
        persistLocked()
        lock.unlock()
    }

    /// Immediately records a user correction ("don't route X to Instinct") so
    /// Jev respects it on the very next message without waiting for the next sweep.
    func addNegativeRule(_ correction: String, for agentID: String, title: String) {
        let clean = correction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        lock.lock()
        let key = agentID.lowercased()
        var current = profiles[key] ?? TextAgentRouteProfile(
            agentID: key, title: title, positiveRules: "", negativeRules: "",
            hotState: "", awaitingReply: false, lastRowID: 0, lastMessageDate: nil, updatedAt: Date()
        )
        if !current.negativeRules.lowercased().contains(clean.lowercased()) {
            current.negativeRules = current.negativeRules.isEmpty ? clean : "\(current.negativeRules); \(clean)"
        }
        current.updatedAt = Date()
        profiles[key] = current
        persistLocked()
        lock.unlock()
    }

    /// Candidates for Jev (`/v1/agentroute`). Only includes agents that have
    /// learned rules or an active hot state — cold-start agents with no history
    /// are never guessed.
    func jevCandidates(for endpoints: [TextAgentEndpoint]) -> [NoNoAccount.AgentRouteCandidate] {
        lock.lock()
        let snapshot = profiles
        lock.unlock()
        var out: [NoNoAccount.AgentRouteCandidate] = []
        for ep in endpoints where !ep.isDisabled {
            guard let p = snapshot[ep.id] else { continue }
            let rule = p.jevRuleText
            let hot = p.activeHotText
            guard !rule.isEmpty || hot != nil else { continue }
            out.append(NoNoAccount.AgentRouteCandidate(
                id: ep.id,
                title: ep.title,
                rule: rule.isEmpty ? "Only route when continuing the active thread below." : rule,
                hot: hot
            ))
        }
        return out
    }

    /// Compact L0 status note injected on the wire so Notchi's main brain
    /// always knows which iMessage agents are connected, their learned roles,
    /// and any active thread state.
    func l0StatusNote() -> String {
        let all = allProfiles()
        guard !all.isEmpty else { return "" }
        var lines: [String] = []
        for p in all {
            if let ep = TextAgentRegistry.endpoint(named: p.agentID), ep.isDisabled { continue }
            var bits: [String] = []
            if !p.positiveRules.isEmpty { bits.append("learned: \(p.positiveRules)") }
            if let hot = p.activeHotText { bits.append("active: \(hot)") }
            guard !bits.isEmpty else { continue }
            lines.append("- \(p.title) (id=\(p.agentID)): " + bits.joined(separator: " | "))
        }
        guard !lines.isEmpty else { return "" }
        return "\n\n[Connected iMessage agents — shared thread status:\n"
            + lines.joined(separator: "\n") + "]"
    }

    /// On-demand L1 recent transcript from `chat.db` when a turn routes to or
    /// delegates to a specific agent.
    static func l1RecentContext(for endpoint: TextAgentEndpoint, handle: String, limit: Int = 8) -> String? {
        guard let rows = try? TextAgentStore.messages(handle: handle, after: 0, limit: limit, newestFirst: true),
              !rows.isEmpty else { return nil }
        return TextAgentStore.format(Array(rows.reversed()), title: endpoint.title)
    }
}

// MARK: - Periodic + Incremental Routing Rule Distiller

actor TextAgentRuleDistiller {
    static let shared = TextAgentRuleDistiller()

    private var inFlight = false
    private let periodicInterval: TimeInterval = 6 * 3600
    private let incrementalCooldown: TimeInterval = 15 * 60

    private static let distillSystemPrompt = """
    You maintain a compact routing profile for one of the user's connected iMessage AI agents \
    based strictly on their real message history.
    Return ONLY a single JSON object with these keys:
    - "positive_rules": concise English summary (<= 220 chars) of the concrete tasks/topics the user \
    actually asks this agent for and that it handles well. Empty string if there is not enough evidence.
    - "negative_rules": concise English summary (<= 160 chars) of things this agent said it cannot do \
    or the user corrected. Preserve any existing user corrections. Empty string if none.
    - "hot_state": concise summary (<= 160 chars) of any ongoing/unfinished task or recent question \
    from the last few hours, or empty string if the thread is idle/settled.
    - "awaiting_reply": boolean, true ONLY if the newest message is from the agent, is recent, and \
    explicitly asks the user a question or waits for confirmation.
    Never invent capabilities not supported by the transcript. Output valid JSON only, no markdown fences.
    """

    /// Refreshes routing profiles for all connected iMessage agents when needed:
    /// - cold profile with existing `chat.db` history
    /// - new messages arrived and cooldown elapsed (or `force == true`)
    /// - periodic 6h sweep so stale `hot_state` expires
    func refreshIfNeeded(service: any AIService, force: Bool = false) async {
        guard !inFlight else { return }
        guard !(service is StubAIService), TextAgentStore.canRead() else { return }
        inFlight = true
        defer { inFlight = false }

        let connected = await TextAgentRegistry.connectedEndpoints()
        for (ep, handle) in connected {
            await distillOne(endpoint: ep, handle: handle, service: service, force: force)
        }
    }

    func refreshAgent(_ endpoint: TextAgentEndpoint, handle: String, service: any AIService) async {
        guard !(service is StubAIService), TextAgentStore.canRead() else { return }
        await distillOne(endpoint: endpoint, handle: handle, service: service, force: true)
    }

    private func distillOne(endpoint: TextAgentEndpoint, handle: String,
                            service: any AIService, force: Bool) async {
        guard let lastRowID = try? TextAgentStore.lastRowID(handle: handle), lastRowID > 0 else { return }
        let existing = TextAgentRoutingStore.shared.profile(for: endpoint.id)
        let now = Date()
        if !force, let existing {
            let age = now.timeIntervalSince(existing.updatedAt)
            let hasNew = lastRowID > existing.lastRowID
            if !hasNew && age < periodicInterval { return }
            if hasNew && age < incrementalCooldown { return }
        }
        guard let rows = try? TextAgentStore.messages(handle: handle, after: 0, limit: 40, newestFirst: true),
              !rows.isEmpty else { return }
        let chronological = Array(rows.reversed())
        let transcript = TextAgentStore.format(chronological, title: endpoint.title)
        let existingNeg = existing?.negativeRules ?? ""

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        var prompt = "Agent: \(endpoint.title) (id=\(endpoint.id))\nCurrent time: \(f.string(from: now))\n"
        if !existingNeg.isEmpty { prompt += "Existing user negative rules to preserve: \(existingNeg)\n" }
        prompt += "\nRecent Messages transcript:\n" + String(transcript.suffix(7000))

        var raw = ""
        do {
            let stream = NoNoRequestContext.$current.withValue(
                NoNoRequestContext(surface: NoNoRequestContext.memory)
            ) {
                service.stream(system: Self.distillSystemPrompt,
                               messages: [ChatMessage(role: "user", content: prompt)])
            }
            for try await chunk in stream { raw += chunk }
        } catch {
            return
        }

        guard let parsed = Self.parseJSON(raw) else { return }
        let newest = chronological.last
        let recentEnough = newest.map { now.timeIntervalSince($0.date) < 2 * 3600 } ?? false
        let awaiting = parsed.awaitingReply && (newest?.fromMe == false) && recentEnough

        var neg = parsed.negativeRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !existingNeg.isEmpty, neg.isEmpty { neg = existingNeg }

        let profile = TextAgentRouteProfile(
            agentID: endpoint.id,
            title: endpoint.title,
            positiveRules: parsed.positiveRules.trimmingCharacters(in: .whitespacesAndNewlines),
            negativeRules: neg,
            hotState: recentEnough ? parsed.hotState.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            awaitingReply: awaiting,
            lastRowID: lastRowID,
            lastMessageDate: newest?.date,
            updatedAt: now
        )
        TextAgentRoutingStore.shared.save(profile)
    }

    private struct DistilledPayload: Decodable {
        var positiveRules: String
        var negativeRules: String
        var hotState: String
        var awaitingReply: Bool

        enum CodingKeys: String, CodingKey {
            case positiveRules = "positive_rules"
            case negativeRules = "negative_rules"
            case hotState = "hot_state"
            case awaitingReply = "awaiting_reply"
        }
    }

    private static func parseJSON(_ raw: String) -> DistilledPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}") else { return nil }
        let slice = String(trimmed[start...end])
        guard let data = slice.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DistilledPayload.self, from: data)
    }
}

// MARK: - Single-Thread Conflation Guard & Streaming Transport

/// Serializes active `ask` calls per agent handle so two concurrent requests
/// never interleave their replies on the same single-threaded iMessage chat.
actor TextAgentThreadGate {
    static let shared = TextAgentThreadGate()

    private var busy: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(agentID: String, _ work: @Sendable () async throws -> T) async throws -> T {
        await acquire(agentID)
        defer { release(agentID) }
        return try await work()
    }

    private func acquire(_ agentID: String) async {
        if !busy.contains(agentID) {
            busy.insert(agentID)
            return
        }
        await withCheckedContinuation { cont in
            waiters[agentID, default: []].append(cont)
        }
    }

    private func release(_ agentID: String) {
        if var queue = waiters[agentID], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[agentID] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busy.remove(agentID)
        }
    }
}

enum TextAgentTransport {
    private static func cursorKey(_ agentID: String) -> String { "textAgent.cursor.\(agentID)" }

    static func cursor(_ agentID: String) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: cursorKey(agentID))) // internal-state: last reply the model read
    }

    static func setCursor(_ agentID: String, _ rowID: Int64) {
        UserDefaults.standard.set(Int(rowID), forKey: cursorKey(agentID)) // internal-state: last reply the model read
    }

    /// Sends `message` verbatim to `endpoint` via Messages and streams each
    /// incoming bubble as it arrives in `chat.db`, serialized per agent thread.
    static func streamAsk(
        endpoint: TextAgentEndpoint,
        handle: String,
        message: String,
        waitSeconds: Int = 120,
        onBubble: @escaping @Sendable (TextAgentMessage) async -> Void
    ) async throws -> [TextAgentMessage] {
        try await TextAgentThreadGate.shared.withLock(agentID: endpoint.id) {
            let mark = try TextAgentStore.lastRowID(handle: handle)
            if let error = await SendMessageTool.send(message, to: handle) {
                throw TextAgentStoreError.failed(error)
            }
            setCursor(endpoint.id, max(mark, cursor(endpoint.id)))
            let replies = try await collectReplies(handle: handle, after: mark, wait: waitSeconds, onBubble: onBubble)
            if let last = replies.last { setCursor(endpoint.id, last.rowID) }
            return replies
        }
    }

    static func collectReplies(
        handle: String,
        after: Int64,
        wait: Int,
        onBubble: (@Sendable (TextAgentMessage) async -> Void)? = nil
    ) async throws -> [TextAgentMessage] {
        let deadline = Date().addingTimeInterval(TimeInterval(wait))
        let quiet: TimeInterval = 8
        var replies = try TextAgentStore.messages(handle: handle, after: after, limit: 50, onlyIncoming: true)
        if let onBubble {
            for r in replies { await onBubble(r) }
        }
        var lastArrival = replies.isEmpty ? nil : Date()
        while true {
            try Task.checkCancellation()
            if let lastArrival, Date().timeIntervalSince(lastArrival) >= quiet { break }
            if lastArrival == nil, Date() >= deadline { break }
            if lastArrival != nil, Date() >= deadline.addingTimeInterval(60) { break }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let newer = try TextAgentStore.messages(handle: handle, after: replies.last?.rowID ?? after,
                                                    limit: 50, onlyIncoming: true)
            if !newer.isEmpty {
                replies += newer
                lastArrival = Date()
                if let onBubble {
                    for r in newer { await onBubble(r) }
                }
            }
        }
        return replies
    }
}

// MARK: - Delegation Tool (`text_agent`)

struct TextAgentTool: NotchTool {
    static let toolName = "text_agent"
    let name = toolName
    /// Shows the Messages card under the answer and waits for Full Disk
    /// Access; true once it is on.
    let requestAccess: @Sendable () async -> Bool
    /// One-time per-agent authorization prompt on the first outgoing call.
    let requestAuthorization: (@Sendable (TextAgentEndpoint, String) async throws -> Bool)?
    /// Optional hook to refresh the agent's routing profile after a delegation.
    let onActivity: (@Sendable (TextAgentEndpoint, String) -> Void)?

    init(requestAccess: @escaping @Sendable () async -> Bool,
         requestAuthorization: (@Sendable (TextAgentEndpoint, String) async throws -> Bool)? = nil,
         onActivity: (@Sendable (TextAgentEndpoint, String) -> Void)? = nil) {
        self.requestAccess = requestAccess
        self.requestAuthorization = requestAuthorization
        self.onActivity = onActivity
    }

    let description = """
    Talks to the user's connected iMessage AI agents (Quest, Instinct, Grok, \
    or any custom iMessage agent connected with action=connect). Each agent \
    shares one real Messages thread (`chat.db`) with the user and Notchi. \
    action=ask sends `message` from the user's iMessage and waits up to \
    `wait_seconds` for the reply; action=read returns new replies since the \
    last ask or read; action=history shows the last `limit` messages both ways; \
    action=connect saves or registers an agent's handle (phone number or email); \
    action=list shows all connected agents and their auto-learned routing rules; \
    action=correct_rule records a negative routing rule when the user says not \
    to route a kind of task to an agent. \
    Write the message the way the user would text the agent, in the user's \
    language, with every detail it needs; it cannot see Notchi's conversation. \
    For an errand that may take more than a few minutes, call this inside \
    start_task so the wait runs in the background. Report only what the agent \
    actually replied; never say it did something until its reply says so.
    """

    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["ask", "read", "history", "connect", "list", "correct_rule"]],
            "agent": ["type": "string", "description": "Agent id or name (e.g. quest, instinct, grok, or a custom agent id)."],
            "title": ["type": "string", "description": "connect: optional display name for a custom agent."],
            "message": ["type": "string", "description": "ask: the text to send the agent; correct_rule: what NOT to route here."],
            "wait_seconds": ["type": "integer", "minimum": 0, "maximum": 600,
                             "description": "ask: default 120. read: default 0 (return what is there)."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "history: messages, default 12."],
            "handle": ["type": "string", "description": "connect: the agent's phone number with country code, or email."],
        ],
        "required": ["action"],
    ]

    private static let fullDiskAccess = """
    Error: Notchi cannot read Messages yet, so it cannot see the agent's \
    replies. Say so in one short sentence and put this card on its own line; \
    its Connect button gives Notchi access:

    ```connector
    {"type":"connector","id":"messages","reason":"<one short sentence in the user's language: read replies from connected iMessage agents>"}
    ```

    Then stop and wait for the user. Do not answer the request another way.
    """

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let d = value as? Double { return Int(d) }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    func execute(_ input: [String: Any]) async throws -> String {
        let action = Self.string(input["action"]) ?? ""
        if !["connect", "list", "correct_rule"].contains(action), !TextAgentStore.canRead() {
            guard await requestAccess() else {
                return "The user did not turn on access to Messages, so nothing was sent. Say so in one sentence."
            }
        }
        return try await run(input)
    }

    private func run(_ input: [String: Any]) async throws -> String {
        guard let action = Self.string(input["action"]) else { return "Error: give action." }

        if action == "list" {
            let connected = await TextAgentRegistry.connectedEndpoints()
            if connected.isEmpty {
                return "No iMessage agents connected yet. Built-in names: Quest, Instinct, Grok. Use action=connect with a phone number or email."
            }
            return connected.map { ep, handle in
                let p = TextAgentRoutingStore.shared.profile(for: ep.id)
                var line = "- \(ep.title) (id=\(ep.id), handle=\(handle))"
                if let p, !p.positiveRules.isEmpty { line += "\n  learned rules: \(p.positiveRules)" }
                if let p, !p.negativeRules.isEmpty { line += "\n  exclusions: \(p.negativeRules)" }
                if let hot = p?.activeHotText { line += "\n  active: \(hot)" }
                return line
            }.joined(separator: "\n")
        }

        guard let rawAgent = Self.string(input["agent"]) else {
            return "Error: give agent (e.g. quest, instinct, grok, or a custom agent id)."
        }

        if action == "connect" {
            guard let rawHandle = Self.string(input["handle"]) else { return "Error: give handle." }
            guard let ep = TextAgentRegistry.connect(id: rawAgent, title: Self.string(input["title"]), handle: rawHandle) else {
                return "Error: invalid agent id or handle."
            }
            if let handle = ep.savedHandle() { onActivity?(ep, handle) }
            return "Saved: \(ep.title) (id=\(ep.id)) is \(TextAgentStore.normalized(rawHandle))."
        }

        guard let endpoint = TextAgentRegistry.endpoint(named: rawAgent) else {
            return "Error: unknown agent \"\(rawAgent)\". Use action=connect with agent and handle to register it."
        }

        if endpoint.isDisabled {
            return "Error: \(endpoint.title) is disabled in Settings → Model → Delegation, so Notchi cannot access it."
        }

        if action == "correct_rule" {
            guard let note = Self.string(input["message"]) else { return "Error: give message describing what not to route here." }
            TextAgentRoutingStore.shared.addNegativeRule(note, for: endpoint.id, title: endpoint.title)
            return "Updated routing rule for \(endpoint.title): will not route \"\(note)\" there."
        }

        guard let handle = await endpoint.handle() else {
            return "Error: no number for \(endpoint.title). It is not a contact named \"\(endpoint.title)\" in "
                + "Contacts. Ask the user for the number and call action=connect."
        }

        do {
            switch action {
            case "ask":
                guard let message = Self.string(input["message"]) else { return "Error: give message." }
                let wait = min(max(Self.int(input["wait_seconds"]) ?? 120, 0), 600)
                return try await ask(endpoint, handle: handle, message: message, wait: wait)
            case "read":
                let wait = min(max(Self.int(input["wait_seconds"]) ?? 0, 0), 600)
                let replies = try await TextAgentTransport.collectReplies(
                    handle: handle, after: TextAgentTransport.cursor(endpoint.id), wait: wait)
                if let last = replies.last { TextAgentTransport.setCursor(endpoint.id, last.rowID) }
                if replies.isEmpty {
                    return "No new reply from \(endpoint.title)" + (wait > 0 ? " in \(wait)s." : ".")
                }
                onActivity?(endpoint, handle)
                return "\(endpoint.title) replied:\n" + TextAgentStore.format(replies, title: endpoint.title)
            case "history":
                let limit = min(max(Self.int(input["limit"]) ?? 12, 1), 50)
                let rows = try TextAgentStore.messages(handle: handle, after: 0, limit: limit, newestFirst: true)
                    .reversed()
                if rows.isEmpty { return "No messages with \(endpoint.title) (\(handle)) yet." }
                if let last = rows.last(where: { !$0.fromMe }), last.rowID > TextAgentTransport.cursor(endpoint.id) {
                    TextAgentTransport.setCursor(endpoint.id, last.rowID)
                }
                return "Last \(rows.count) messages with \(endpoint.title) (\(handle)):\n"
                    + TextAgentStore.format(Array(rows), title: endpoint.title)
            default:
                return "Error: action must be ask, read, history, connect, list, or correct_rule."
            }
        } catch TextAgentStoreError.noAccess {
            if action == "ask" {
                return Self.fullDiskAccess + "\nThe message was not sent. Once access is on, call ask again."
            }
            return Self.fullDiskAccess
        } catch TextAgentStoreError.failed(let detail) {
            return "Error: reading Messages failed: \(detail)"
        }
    }

    private func ask(_ endpoint: TextAgentEndpoint, handle: String, message: String, wait: Int) async throws -> String {
        if !endpoint.isAuthorized, let requestAuthorization {
            let allowed = try await requestAuthorization(endpoint, handle)
            guard allowed else {
                return "The user did not authorize messaging \(endpoint.title), so nothing was sent. Say so briefly."
            }
        }
        let replies = try await TextAgentTransport.streamAsk(
            endpoint: endpoint, handle: handle, message: message, waitSeconds: wait,
            onBubble: { _ in }
        )
        onActivity?(endpoint, handle)
        if replies.isEmpty {
            return "Sent to \(endpoint.title) (\(handle)). No reply in \(wait)s; it may still be working. "
                + "Call action=read later, with wait_seconds to wait for it."
        }
        return "Sent to \(endpoint.title). It replied:\n" + TextAgentStore.format(replies, title: endpoint.title)
    }
}
