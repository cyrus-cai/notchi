import Contacts
import Foundation
import SQLite3

// `text_agent`: Quest and Instinct, the AI agents the user texts in Messages,
// as tools Notchi can call. A request goes out as an iMessage from the user's
// own account (the same AppleScript as `send_message`); the agent's replies are
// read back from Messages' database, ~/Library/Messages/chat.db, which needs
// Full Disk Access for Notchi.
//
// Each agent's number comes from the user's Contacts (a card named "Quest" or
// "Instinct"), or from a number the user gave, saved with action=connect.

enum TextAgent: String, CaseIterable, Sendable {
    case quest, instinct

    var title: String {
        switch self {
        case .quest: return "Quest"
        case .instinct: return "Instinct"
        }
    }

    private var savedKey: String { "textAgent.handle.\(rawValue)" }

    func saveHandle(_ handle: String) {
        UserDefaults.standard.set(handle, forKey: savedKey) // internal-state: agent number from action=connect
    }

    /// The saved number first, then the contact card named after the agent.
    func handle() async -> String? {
        if let saved = UserDefaults.standard.string(forKey: savedKey), !saved.isEmpty { return saved } // internal-state: agent number from action=connect
        return await contactHandle()
    }

    /// A card whose name, nickname or company is exactly the agent's name.
    /// "Group Instinct" is a different number and does not count.
    private func contactHandle() async -> String? {
        let store = CNContactStore()
        guard (try? await PermissionPromptGate.during { try await store.requestAccess(for: .contacts) }) == true
        else { return nil }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                    CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
            as [CNKeyDescriptor]
        let predicate = CNContact.predicateForContacts(matchingName: title)
        guard let cards = try? store.unifiedContacts(matching: predicate, keysToFetch: keys) else { return nil }
        let wanted = title.lowercased()
        let card = cards.first { card in
            let full = "\(card.givenName) \(card.familyName)".trimmingCharacters(in: .whitespaces).lowercased()
            return full == wanted || card.nickname.lowercased() == wanted
                || card.organizationName.lowercased() == wanted
        }
        guard let card else { return nil }
        if let phone = card.phoneNumbers.first?.value.stringValue {
            return TextAgentStore.normalized(phone)
        }
        return card.emailAddresses.first.map { String($0.value) }
    }
}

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
}

struct TextAgentTool: NotchTool {
    static let toolName = "text_agent"
    let name = toolName
    /// Shows the Messages card under the answer and waits for Full Disk
    /// Access; true once it is on.
    let requestAccess: @Sendable () async -> Bool
    let description = """
    Talks to the user's AI agents in Messages. instinct is a personal agent \
    with its own phone line, email and computer: it makes calls, books, \
    researches and runs errands, then texts back. quest is an advisor that \
    knows the user's goals and habits, and can direct Instinct and Muse. \
    Use when the user names one of them, or asks for something only they can \
    do (a phone call, an errand in the world); say you are handing it to them. \
    action=ask sends `message` from the user's iMessage and waits up to \
    `wait_seconds` for the reply; action=read returns replies that came in \
    since the last ask or read (give `wait_seconds` to wait for one); \
    action=history shows the last `limit` messages both ways; action=connect \
    saves the agent's number when it is not in Contacts. \
    Write the message the way the user would text the agent, in the user's \
    language, with every detail it needs; it cannot see this conversation. \
    For an errand that may take more than a few minutes, call this inside \
    start_task so the wait runs in the background. Report only what the \
    agent actually replied; never say it did something until its reply says so.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["ask", "read", "history", "connect"]],
            "agent": ["type": "string", "enum": TextAgent.allCases.map(\.rawValue)],
            "message": ["type": "string", "description": "ask: the text to send the agent."],
            "wait_seconds": ["type": "integer", "minimum": 0, "maximum": 600,
                             "description": "ask: default 120. read: default 0 (return what is there)."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 50, "description": "history: messages, default 12."],
            "handle": ["type": "string", "description": "connect: the agent's phone number with country code, or email."],
        ],
        "required": ["action", "agent"],
    ]

    private static let fullDiskAccess = """
    Error: Notchi cannot read Messages yet, so it cannot see the agent's \
    replies. Say so in one short sentence and put this card on its own line; \
    its Connect button gives Notchi access:

    ```connector
    {"type":"connector","id":"messages","reason":"<one short sentence in the user's language: read replies from Quest and Instinct>"}
    ```

    Then stop and wait for the user. Do not answer the request another way.
    """

    /// The last reply ROWID the model has seen, per agent, so action=read
    /// returns only new ones.
    private static func cursorKey(_ agent: TextAgent) -> String { "textAgent.cursor.\(agent.rawValue)" }
    private static func cursor(_ agent: TextAgent) -> Int64 {
        Int64(UserDefaults.standard.integer(forKey: cursorKey(agent))) // internal-state: last reply the model read
    }
    private static func setCursor(_ agent: TextAgent, _ rowID: Int64) {
        UserDefaults.standard.set(Int(rowID), forKey: cursorKey(agent)) // internal-state: last reply the model read
    }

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
        // Access is asked for before anything runs, so the card comes first
        // and the call carries on once the user turns it on.
        if action != "connect", !TextAgentStore.canRead() {
            guard await requestAccess() else {
                return "The user did not turn on access to Messages, so nothing was sent. Say so in one sentence."
            }
        }
        return try await run(input)
    }

    private func run(_ input: [String: Any]) async throws -> String {
        guard let action = Self.string(input["action"]) else { return "Error: give action." }
        guard let agent = Self.string(input["agent"]).flatMap({ TextAgent(rawValue: $0.lowercased()) }) else {
            return "Error: agent must be quest or instinct."
        }
        if action == "connect" {
            guard let raw = Self.string(input["handle"]) else { return "Error: give handle." }
            let handle = TextAgentStore.normalized(raw)
            agent.saveHandle(handle)
            return "Saved: \(agent.title) is \(handle)."
        }
        guard let handle = await agent.handle() else {
            return "Error: no number for \(agent.title). It is not a contact named \"\(agent.title)\" in "
                + "Contacts. Ask the user for the number and call action=connect."
        }
        do {
            switch action {
            case "ask":
                guard let message = Self.string(input["message"]) else { return "Error: give message." }
                let wait = min(max(Self.int(input["wait_seconds"]) ?? 120, 0), 600)
                return try await ask(agent, handle: handle, message: message, wait: wait)
            case "read":
                let wait = min(max(Self.int(input["wait_seconds"]) ?? 0, 0), 600)
                let replies = try await waitForReplies(handle: handle, after: Self.cursor(agent), wait: wait)
                if let last = replies.last { Self.setCursor(agent, last.rowID) }
                if replies.isEmpty {
                    return "No new reply from \(agent.title)" + (wait > 0 ? " in \(wait)s." : ".")
                }
                return "\(agent.title) replied:\n" + Self.format(replies, agent: agent)
            case "history":
                let limit = min(max(Self.int(input["limit"]) ?? 12, 1), 50)
                let rows = try TextAgentStore.messages(handle: handle, after: 0, limit: limit, newestFirst: true)
                    .reversed()
                if rows.isEmpty { return "No messages with \(agent.title) (\(handle)) yet." }
                if let last = rows.last(where: { !$0.fromMe }), last.rowID > Self.cursor(agent) {
                    Self.setCursor(agent, last.rowID)
                }
                return "Last \(rows.count) messages with \(agent.title) (\(handle)):\n"
                    + Self.format(Array(rows), agent: agent)
            default:
                return "Error: action must be ask, read, history or connect."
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

    private func ask(_ agent: TextAgent, handle: String, message: String, wait: Int) async throws -> String {
        // The mark is taken before sending, so a fast reply is not missed.
        // Without access to chat.db nothing is sent: the reply could not be read.
        let mark = try TextAgentStore.lastRowID(handle: handle)
        if let error = await SendMessageTool.send(message, to: handle) { return error }
        Self.setCursor(agent, max(mark, Self.cursor(agent)))
        let replies = try await waitForReplies(handle: handle, after: mark, wait: wait)
        if let last = replies.last { Self.setCursor(agent, last.rowID) }
        if replies.isEmpty {
            return "Sent to \(agent.title) (\(handle)). No reply in \(wait)s; it may still be working. "
                + "Call action=read later, with wait_seconds to wait for it."
        }
        return "Sent to \(agent.title). It replied:\n" + Self.format(replies, agent: agent)
    }

    /// Polls for incoming messages after `after`. Once one arrives, keeps
    /// collecting until the agent has been quiet for a few seconds, since
    /// agents answer in several bubbles.
    private func waitForReplies(handle: String, after: Int64, wait: Int) async throws -> [TextAgentMessage] {
        let deadline = Date().addingTimeInterval(TimeInterval(wait))
        let quiet: TimeInterval = 8
        var replies = try TextAgentStore.messages(handle: handle, after: after, limit: 50, onlyIncoming: true)
        var lastArrival = replies.isEmpty ? nil : Date()
        while true {
            if let lastArrival, Date().timeIntervalSince(lastArrival) >= quiet { break }
            if lastArrival == nil, Date() >= deadline { break }
            // A reply that started near the deadline still gets its quiet window.
            if lastArrival != nil, Date() >= deadline.addingTimeInterval(60) { break }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let newer = try TextAgentStore.messages(handle: handle, after: replies.last?.rowID ?? after,
                                                    limit: 50, onlyIncoming: true)
            if !newer.isEmpty {
                replies += newer
                lastArrival = Date()
            }
        }
        return replies
    }

    private static func format(_ rows: [TextAgentMessage], agent: TextAgent) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return rows.map { row in
            var line = "[\(f.string(from: row.date))] \(row.fromMe ? "User" : agent.title): \(row.text)"
            for file in row.attachments { line += "\n  attachment: \(file)" }
            return line
        }.joined(separator: "\n")
    }
}
