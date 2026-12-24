import Foundation

// MARK: - Tool groups and deferred tools
//
// What the model sees is smaller than what the app implements. Tools about one
// thing (the calendar, reminders, notes, mail, files, memory, the clipboard)
// are advertised as one tool each, with an `action` that picks the member that
// runs (`GroupedTool`). Each member keeps its own code; only its name and
// description leave the wire.
//
// The tools a question rarely needs are held back (`ToolCatalog.deferred`): the
// first turn advertises the rest plus `load_tools`, and a held tool joins the
// wire once the model loads it or calls it by name. The list a run starts with
// is the same on every question, so a provider's prompt cache keeps matching
// from one question to the next, and within a run the list only grows.

/// A group's schema can require only `action`, so every other argument reads
/// as optional to the model. Writes that carry a whole file (`memory_write`,
/// `write_file`) stay their own tools, where `content` is required: on
/// 2026-12-04 and 2026-12-09 DeepSeek V4.1 Flash called `files`/`memory`
/// action=write without `content` two and three times in a row, and the
/// memory file kept the rule the user had just corrected.
///
/// Several tools behind one name. `action` picks the member; the member gets
/// the input with `action` removed, or kept when it reads `action` itself.
struct GroupedTool: NotchTool {
    struct Route: Sendable {
        let action: String
        let tool: NotchTool
        /// The member reads `action` itself (`manage_event`, `read_mail`, …).
        let keepsAction: Bool
    }

    let name: String
    let description: String
    let schema: [String: Any]
    let routes: [Route]

    func execute(_ input: [String: Any]) async throws -> String {
        let actions = routes.map(\.action)
        // A call without `action` and a call with an unknown one get different
        // errors: on 2026-12-19 14:47–14:56 mac_control was called nine times
        // with steps or find and no action; the one shared error read as "the
        // action I passed is wrong", and the model kept changing the other fields.
        let given = (input["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if given.isEmpty {
            let sent = input.keys.filter { $0 != "action" }.sorted()
            return "Error: this call has no `action`"
                + (sent.isEmpty ? "" : " (it sent: \(sent.joined(separator: ", ")))")
                + ". Call \(name) again with action set to one of \(actions.joined(separator: ", ")), "
                + "plus the same fields."
        }
        guard let route = routes.first(where: { $0.action == given }) else {
            return "Error: action=\"\(given)\" is not one of \(actions.joined(separator: ", "))."
        }
        let action = given
        // The group's schema can only require `action`; the member's own schema
        // says what this action needs, so check it before the member runs.
        let required = (route.tool.schema["required"] as? [String] ?? []).filter { $0 != "action" }
        let missing = required.filter { key in
            guard let value = input[key] else { return true }
            if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        if !missing.isEmpty {
            return "Error: action=\(action) needs \(missing.joined(separator: ", ")). Call again with them."
        }
        var inner = input
        if !route.keepsAction { inner.removeValue(forKey: "action") }
        return try await route.tool.execute(inner)
    }
}

enum ToolCatalog {
    /// One member of a group: the tool it wraps, the actions that reach it, and
    /// its sentence in the group's description.
    struct Part {
        let member: String
        let actions: [String]
        let keepsAction: Bool
        let copy: String
        /// The group properties this member reads.
        let properties: [String]
    }

    struct Group {
        let name: String
        let intro: String
        let parts: [Part]
        let outro: String
        let properties: [String: [String: Any]]
    }

    /// Held back until the model loads them, with the line `load_tools` lists
    /// for each. Empty from 2026-10-29 to 2026-12-17, to save the extra
    /// `load_tools` round. In the 12-01 to 12-17 trajectories (about 12,000
    /// model turns) each of these was called five times or fewer, and together
    /// their schemas were 37,000 characters, about 10,000 input tokens on every
    /// request; a turn that needs one now pays one `load_tools` step instead.
    /// The connectors' MCP tools always wait here as well.
    static let deferred: [(name: String, summary: String)] = [
        ("calendar", "Read or add events in the user's Apple Calendar"),
        ("notes", "Save or read the user's notes (Apple Notes or their Markdown folder)"),
        ("weather", "Current weather and the forecast for up to 16 days"),
        ("travel_time", "How long a trip between two places takes, by car, on foot or by transit"),
        ("read_photos", "Photos from the user's Photos library in a date range, with the text in them"),
        ("recent_songs", "Songs the user played recently in the Music app"),
        ("wifi_status", "The Wi-Fi network this Mac is on, signal and speed"),
        ("account_usage", "The user's Notchi Balance: credit left and what it was spent on"),
        ("schedule_action", "Run one shell command on this Mac once, minutes from now"),
        ("send_message", "Send an iMessage or SMS from this Mac"),
        ("text_agent", "Talk to the user's AI agents in Messages"),
        ("react_to_message", "Put an emoji reaction under a message in this conversation"),
        ("question_after_answer", "Send the user a question as its own message right after your answer"),
        ("open_url", "Open a URL in the user's browser, only when they ask to open a page"),
        ("mac_control", "Click, type and read the controls in another app's window on this Mac"),
        ("recent_projects", "The project folders the user last ran agent tasks in"),
        ("mailbox", "Notchi's own email address: receive codes, send mail, sign up for sites"),
        ("phone", "Notchi's own phone number: claim one, receive texted codes, send a text"),
        ("credentials", "Get a password, API key or other secret from the user without it entering the chat; use it instead of asking for one in a message"),
    ]

    static var deferredNames: Set<String> { Set(deferred.map(\.name)) }

    static func summary(of name: String) -> String? {
        deferred.first { $0.name == name }?.summary
    }

    /// A description's first sentence, cut to one line for `load_tools`.
    static func brief(_ description: String) -> String {
        let line = description.split(whereSeparator: \.isNewline).first.map(String.init) ?? description
        let sentence = line.range(of: ". ").map { String(line[..<$0.lowerBound]) } ?? line
        return sentence.count > 160 ? sentence.prefix(160) + "…" : sentence
    }

    /// Members replaced by their group, which takes the place of the first
    /// member in the list. A group with no member present is left out; one
    /// with some members present offers only their actions.
    static func assemble(_ tools: [NotchTool]) -> [NotchTool] {
        let byName = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var placed = Set<String>()
        var out: [NotchTool] = []
        for tool in tools {
            guard let group = groups.first(where: { g in g.parts.contains { $0.member == tool.name } }) else {
                out.append(tool)
                continue
            }
            guard !placed.contains(group.name) else { continue }
            placed.insert(group.name)
            out.append(build(group, from: byName))
        }
        return out
    }

    private static func build(_ group: Group, from tools: [String: NotchTool]) -> NotchTool {
        let present = group.parts.filter { tools[$0.member] != nil }
        let routes = present.flatMap { part in
            part.actions.map { GroupedTool.Route(action: $0, tool: tools[part.member]!, keepsAction: part.keepsAction) }
        }
        var properties: [String: Any] = [
            "action": ["type": "string", "enum": routes.map(\.action)],
        ]
        for key in present.flatMap(\.properties) {
            properties[key] = group.properties[key]
        }
        let description = ([group.intro] + present.map(\.copy) + [group.outro])
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return GroupedTool(name: group.name, description: description,
                           schema: ["type": "object", "properties": properties, "required": ["action"]],
                           routes: routes)
    }

    /// The member a call reaches: `create_event` for `calendar` action=create.
    /// A call that is not to a group, or names no action yet, keeps its name.
    static func member(of name: String, input: [String: Any]) -> String {
        guard let group = groups.first(where: { $0.name == name }),
              let action = input["action"] as? String,
              let part = group.parts.first(where: { $0.actions.contains(action) })
        else { return name }
        return part.member
    }

    // MARK: Groups

    static let groups: [Group] = [calendar, reminders, notes, files, memory, clipboard]

    private static let timeZone: [String: Any] = [
        "type": "string",
        "description": "When the user gives the time on another place's clock (\"9am PT\", \"东京时间 10 点\"): that IANA zone, e.g. America/Los_Angeles, with the time written on that clock. Omit for this Mac's time.",
    ]

    static let calendar = Group(
        name: "calendar",
        intro: "The user's Apple Calendar on this Mac.",
        parts: [
            Part(member: ReadCalendarTool.toolName, actions: ["list"], keepsAction: false,
                 copy: "action=list reads the events from `from` for `days`, for questions about their schedule: what's on a day, when they are free, when a meeting is.",
                 properties: ["from", "days", "query"]),
            Part(member: CreateEventTool.toolName, actions: ["create"], keepsAction: false,
                 copy: "action=create adds an event: a meeting, appointment, call, trip or anything else that takes up time at a set moment (\"周五下午三点和 Amy 开会\"). Give `title` and an absolute local `start`; omit `end` unless the user gave one or a length.",
                 properties: ["title", "start", "end", "location", "alert_minutes", "repeat", "repeat_count", "repeat_until", "time_zone"]),
            Part(member: ManageEventTool.toolName, actions: ["move", "update", "delete"], keepsAction: true,
                 copy: "action=move gives an existing event a new `start` and keeps its length, action=update changes its `title` or `location`, action=delete removes it. Identify it by `id` from action=list, or by `query` (text in its title) within the next 60 days; if several match, the result lists them with ids. For a repeating event, span=future changes this and every later one; ask the user which they mean.",
                 properties: ["id", "query", "start", "title", "location", "time_zone", "span"]),
        ],
        outro: "Never say an event was added or changed until the result says so.",
        properties: [
            "from": ["type": "string", "description": "list: first day, local YYYY-MM-DD. Omit for today."],
            "days": ["type": "integer", "minimum": 1, "maximum": 31,
                     "description": "list: how many days from `from`, 1 to 31. Default 1."],
            "query": ["type": "string", "description": "list: only events whose title, location or notes contain this. move/update/delete: text in the event's title, when there is no id."],
            "id": ["type": "string", "description": "move/update/delete: the event's id from action=list."],
            "title": ["type": "string", "description": "create: what the event is, a short line in the user's language without the time. update: the new title."],
            "start": ["type": "string", "description": "create/move: the local start, YYYY-MM-DDTHH:MM (for example 2026-10-16T15:00), or YYYY-MM-DD for an all-day event."],
            "end": ["type": "string", "description": "create: when it ends, in the same form as start. Omit for one hour (or one day, all-day)."],
            "location": ["type": "string", "description": "create/update: where, if the user said."],
            "alert_minutes": ["type": "integer", "minimum": 0,
                              "description": "create: minutes before the start to notify. Default 10; 0 when the user wants no alert."],
            "repeat": ["type": "string", "enum": ["daily", "weekdays", "weekly", "monthly"],
                       "description": "create: when it repeats (\"every Tuesday\", \"每个工作日\"). Weekly repeats on the start's weekday."],
            "repeat_count": ["type": "integer", "minimum": 2, "maximum": 366,
                             "description": "create, with repeat: how many times in all, when the user gave a number."],
            "repeat_until": ["type": "string", "description": "create, with repeat: the last day it happens, YYYY-MM-DD."],
            "time_zone": timeZone,
            "span": ["type": "string", "enum": ["this", "future"],
                     "description": "move/update/delete on a repeating event: this one only (default) or this and all later ones."],
        ])

    static let reminders = Group(
        name: "reminders",
        intro: "The user's Apple Reminders on this Mac.",
        parts: [
            Part(member: ReadRemindersTool.toolName, actions: ["list"], keepsAction: false,
                 copy: "action=list reads the open reminders, overdue included: \"what's left to do\", \"what's due this week\", \"what's on my shopping list\". `due_within_days` keeps those due within that many days; `completed_days` lists what they completed instead; `list` keeps one Reminders list. Each line names its list, and the result ends with the list names.",
                 properties: ["due_within_days", "completed_days", "query", "list"]),
            Part(member: "create_reminder", actions: ["create"], keepsAction: false,
                 copy: "action=create sets a reminder when the user asks to be reminded or to save something that names a time: `title`, and an absolute local `due`. Something that takes up time at a set moment is a calendar event instead.",
                 properties: ["title", "due", "repeat", "repeat_until", "list", "time_zone"]),
            Part(member: ManageReminderTool.toolName, actions: ["complete", "reschedule", "delete", "move", "rename"], keepsAction: true,
                 copy: "To change one: action=complete marks it done, reschedule moves it to a new `due`, delete removes it (also for \"cancel the reminder\"), move puts it in another `list`, rename changes its `title` and keeps its time. Identify it by `id` from action=list, or by `query` (text in its title); if several match, the result lists them with ids.",
                 properties: ["id", "query", "due", "title", "list", "time_zone"]),
        ],
        outro: "Never say a reminder was saved or changed until the result says so.",
        properties: [
            "due_within_days": ["type": "integer", "minimum": 0, "maximum": 365,
                                "description": "list: open reminders due from now through this many days (0 = today), overdue included."],
            "completed_days": ["type": "integer", "minimum": 1, "maximum": 90,
                               "description": "list: reminders completed in this many past days instead of open ones."],
            "query": ["type": "string", "description": "list: only reminders whose title or notes contain this. Changes: text in its title, when there is no id."],
            "list": ["type": "string", "description": "The Reminders list, as the user names it (\"groceries\", \"买菜\", \"Work\"). list: only this one. create: the one it goes in; omit for their default. move: the one it goes to."],
            "id": ["type": "string", "description": "The reminder's id from action=list."],
            "title": ["type": "string", "description": "create: what to remind them about, one short line in their language, keeping a repeat phrase such as \"every Monday\". rename: the new title."],
            "due": ["type": "string", "description": "create/reschedule: when it fires, local YYYY-MM-DDTHH:MM (for example 2026-08-20T15:00), in the future. Omit only for a reminder with genuinely no time."],
            "repeat": ["type": "string", "enum": ["daily", "weekly", "monthly"],
                       "description": "create: when the user asks for it to repeat. Weekly repeats on the due date's weekday."],
            "repeat_until": ["type": "string", "description": "create, with repeat: the last day it repeats, YYYY-MM-DD, when the user says until when."],
            "time_zone": timeZone,
        ])

    static let notes = Group(
        name: "notes",
        intro: "The user's notes (Apple Notes or their Markdown folder).",
        parts: [
            Part(member: "create_note", actions: ["create"], keepsAction: false,
                 copy: "action=create saves a note when the message is something to keep rather than a question or a request: a todo, an idea, a fact to remember, a snippet, an explicit \"note this\". Pass their words as `text`; the first line becomes the title. If it could be a question, answer instead. A named time is a reminder; a meeting is a calendar event.",
                 properties: ["text"]),
            Part(member: ReadNotesTool.toolName, actions: ["list"], keepsAction: false,
                 copy: "action=list reads the most recently edited notes, or those containing `query`, for questions about what they wrote down; a `query` also searches Apple Notes when Notchi keeps its own notes elsewhere.",
                 properties: ["query", "limit"]),
            Part(member: EditNoteTool.toolName, actions: ["add_tag", "replace", "delete"], keepsAction: true,
                 copy: "To change a saved note: action=add_tag appends a #tag, replace rewrites its `text` (Markdown notes only), delete removes it. Find it by `query`; when several match, the result lists them, and you call again with `pick`.",
                 properties: ["query", "tag", "text", "pick"]),
        ],
        outro: "Never say a note was saved or changed until the result says so.",
        properties: [
            "text": ["type": "string", "description": "create: the complete note text, in the user's language. replace: the note's new text."],
            "query": ["type": "string", "description": "list: only notes whose title or text contains this; omit for the most recent. add_tag/replace/delete: text the note contains."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 10,
                      "description": "list: how many notes, 1 to 10. Default 5."],
            "tag": ["type": "string", "description": "add_tag: the tag, without #."],
            "pick": ["type": "integer", "minimum": 1, "description": "Which of several matches, from the list a previous call returned."],
        ])

    static let mail = Group(
        name: "mail",
        intro: "The user's Apple Mail.",
        parts: [
            Part(member: ReadMailTool.toolName, actions: ["codes", "unread", "search", "read"], keepsAction: true,
                 copy: "action=codes returns the messages from the last `minutes` minutes with the one-time codes found in them: use it for a verification code a site just sent. action=unread lists unread messages from the last 7 days; action=search lists messages from the last `days` days whose sender or subject contains `query`, then those from the last 14 days whose text contains it (an order or tracking number, an error message, an invoice number), with the line it was found in; action=read returns one message's text by `id`. Newest first. One call at a time: Mail answers slowly, and a call made while another runs is refused.",
                 properties: ["query", "id", "limit", "days", "minutes"]),
            Part(member: DraftMailTool.toolName, actions: ["draft"], keepsAction: false,
                 copy: "action=draft saves a draft in Mail's Drafts: a reply (`reply_to_id`) or a new message (`to`, `subject`), with `body` in the language and tone the user asked for. It is never sent; the user reviews and sends it.",
                 properties: ["body", "reply_to_id", "to", "subject"]),
        ],
        outro: "",
        properties: [
            "query": ["type": "string", "description": "search: text in the sender, subject or message body."],
            "id": ["type": "string", "description": "read: the message id from a list."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 30, "description": "codes/unread/search: how many, default 10."],
            "days": ["type": "integer", "minimum": 1, "maximum": 365,
                     "description": "search: how far back to look. Default 30; widen it for \"last March\", \"上个月\"."],
            "minutes": ["type": "integer", "minimum": 1, "maximum": 180,
                        "description": "codes: how far back to look. Default 30."],
            "body":["type": "string", "description": "draft: the message text."],
            "reply_to_id": ["type": "string", "description": "draft: reply to this inbox message (id from a list)."],
            "to": ["type": "string", "description": "draft, new message: the recipient address."],
            "subject": ["type": "string", "description": "draft, new message: the subject."],
        ])

    static let files = Group(
        name: "files",
        intro: "Files on this Mac.",
        parts: [
            Part(member: ListFilesTool.toolName, actions: ["list"], keepsAction: false,
                 copy: "action=list finds files, most recently changed first, with size and date (\"the latest PDF in Downloads\", \"that contract on my Desktop\"); it searches subfolders when `query` or `content` is given. Use `content` when they describe what is IN the file (\"the screenshot with the 快充 times\"): it searches the text inside documents and the text macOS recognized in screenshots and photos. It matches exact words, so put other wordings in `content_any`: synonyms and the term in Chinese and English, e.g. 押金 → [\"押金\", \"保证金\", \"deposit\"]. Use folder=all when unsure where it is.",
                 properties: ["folder", "query", "content", "content_any", "kind", "limit"]),
            Part(member: ReadFileTool.toolName, actions: ["read"], keepsAction: false,
                 copy: "action=read returns the numbered lines of one PDF or text file, or the text in an image, by `path`, anywhere on this Mac; for a long file pass `offset` and `lines`.",
                 properties: ["path", "offset", "lines"]),
            Part(member: FindFilesTool.toolName, actions: ["find"], keepsAction: false,
                 copy: "action=find lists files anywhere under `folder` (default home) whose name or path matches the glob `pattern` (*.pdf, src/**/*.swift), newest first.",
                 properties: ["folder", "pattern", "limit"]),
            Part(member: GrepFilesTool.toolName, actions: ["grep"], keepsAction: false,
                 copy: "action=grep finds lines matching the regular expression `pattern` in text files under `path` (a folder or a file), with file and line number; `include` keeps files matching a glob.",
                 properties: ["pattern", "path", "include", "ignore_case", "limit"]),
            Part(member: EditFileTool.toolName, actions: ["edit"], keepsAction: false,
                 copy: "action=edit replaces `old_text`, copied exactly from action=read without the line numbers, with `new_text` in the file at `path`; set replace_all for every occurrence.",
                 properties: ["path", "old_text", "new_text", "replace_all"]),
        ],
        outro: "To create or replace a whole file, use write_file. Edit keeps a copy of the file as it was and says where. Never say a file changed until the result says so.",
        properties: [
            "folder": ["type": "string",
                       "description": "list: downloads, desktop, documents or all (the three). find: any folder path, default ~."],
            "query": ["type": "string", "description": "list: only files whose name contains this."],
            "content": ["type": "string",
                        "description": "list: words that appear inside the file, including text in a screenshot; several words must all appear."],
            "content_any": ["type": "array", "items": ["type": "string"], "maxItems": 10,
                            "description": "list: alternative wordings of what is inside the file; a file matches if it contains any one."],
            "kind": ["type": "string", "enum": ["pdf", "image", "text", "any"],
                     "description": "list: only this kind of file. Default any."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 1000,
                      "description": "list: how many, up to 50, default 15. find: up to 500, default 100. grep: most lines, up to 1000, default 200."],
            "path": ["type": "string", "description": "read/edit: the file's path, e.g. ~/Downloads/report.pdf. grep: a folder or file, default ~."],
            "offset": ["type": "integer", "minimum": 1, "description": "read: first line, 1-based."],
            "lines": ["type": "integer", "minimum": 1, "description": "read: how many lines."],
            "pattern": ["type": "string", "description": "find: a glob such as *.md or **/invoice*.pdf. grep: a regular expression (grep -E)."],
            "include": ["type": "string", "description": "grep: only files whose name matches this glob, e.g. *.swift."],
            "ignore_case": ["type": "boolean", "description": "grep: match regardless of case."],
            "old_text": ["type": "string", "description": "edit: the exact text to replace."],
            "new_text": ["type": "string", "description": "edit: what replaces it."],
            "replace_all": ["type": "boolean", "description": "edit: replace every occurrence."],
        ])

    static let memory = Group(
        name: "memory",
        intro: "Your memory folder (~/Library/Application Support/Notchi/Memory): Markdown files you "
            + "keep across conversations on this Mac. To find a word across all of them, grep that "
            + "folder with the files tool or run_shell.",
        parts: [
            Part(member: MemoryListTool.toolName, actions: ["list"], keepsAction: false,
                 copy: "action=list lists the files with size and last update. The prompt already shows each file's opening lines, so call it only when it says there are more; with no memory folder in the prompt, the folder is empty.",
                 properties: []),
            Part(member: MemoryReadTool.toolName, actions: ["read"], keepsAction: false,
                 copy: "action=read returns one `file` in full, when its opening lines suggest it holds what the answer needs, or before rewriting it with memory_write.",
                 properties: ["file"]),
            Part(member: MemoryDeleteTool.toolName, actions: ["delete"], keepsAction: false,
                 copy: "action=delete removes a file when the user asks you to forget what it holds, or when it is no longer true or useful; to drop part of a file, rewrite it with memory_write instead. Creating or rewriting a file is memory_write.",
                 properties: ["file"]),
        ],
        outro: "",
        properties: [
            "file": ["type": "string", "description": "The file name, e.g. \"projects.md\"."],
        ])

    static let clipboard = Group(
        name: "clipboard",
        intro: "The user's clipboard.",
        parts: [
            Part(member: "read_clipboard", actions: ["read"], keepsAction: false,
                 copy: "action=read returns the text on it now, when the user refers to \"this\", \"what I copied\", or content that is not already in the conversation.",
                 properties: []),
            Part(member: ClipboardHistoryTool.toolName, actions: ["history"], keepsAction: false,
                 copy: "action=history lists text they copied recently on this Mac (up to the last 50, newest first, with when and from which app), for something copied earlier (\"the link I copied\", \"那段我刚复制的报错\").",
                 properties: ["query", "limit"]),
            Part(member: CopyToClipboardTool.toolName, actions: ["copy"], keepsAction: false,
                 copy: "action=copy puts `text` on the clipboard, replacing what is there, when they ask to copy something (\"复制到剪贴板\"); pass exactly the text to paste.",
                 properties: ["text"]),
        ],
        outro: "",
        properties: [
            "query": ["type": "string", "description": "history: only copies containing this text."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 50,
                      "description": "history: how many, 1 to 50. Default 10."],
            "text": ["type": "string", "description": "copy: exactly what to paste."],
        ])
}

extension ToolInvocation {
    /// The tool that runs for this call: the group member for a grouped call.
    var capability: String { ToolCatalog.member(of: name, input: input) }
}

// MARK: - load_tools

/// Which held-back tools a run has loaded so far, in load order. Shared by the
/// registry and its `load_tools`, and read on every turn.
final class ToolLoadout: @unchecked Sendable {
    let held: [String]
    private var order: [String] = []
    private let lock = NSLock()

    /// Hears the names each load adds (`ThreadApps`).
    var onLoad: (@Sendable ([String]) -> Void)?

    init(held: [String]) { self.held = held }

    var loaded: [String] { lock.lock(); defer { lock.unlock() }; return order }

    private var apps: Set<String> = []

    /// True the first time `app` is loaded in this run.
    func firstLoad(app: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return apps.insert(app).inserted
    }

    func isHeld(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return held.contains(name) && !order.contains(name)
    }

    /// Loads the held names among `names`; returns the ones newly loaded.
    @discardableResult
    func load(_ names: [String]) -> [String] {
        lock.lock()
        var added: [String] = []
        for name in names where held.contains(name) && !order.contains(name) {
            order.append(name)
            added.append(name)
        }
        let listener = onLoad
        lock.unlock()
        if !added.isEmpty { listener?(added) }
        return added
    }
}

/// A connected app's MCP tools, as `load_tools` offers them: the context names
/// the app only, and loading it puts its default tools on the wire.
struct ConnectedApp: Sendable {
    let title: String
    /// Every tool's wire name, in the server's order.
    let tools: [String]
    /// The wire names loaded by `load_tools(app:)`.
    let defaults: [String]
    /// The MCP server behind it, whose common tool schemas `load_tools`
    /// hands over (`ComposioCatalog.primer`).
    var server: String? = nil
    /// What the app connects to, in one line: the devices a smart-home app
    /// last listed (`ConnectorReach`), or the connector's summary.
    var reach: String? = nil
    /// Why the app cannot be used now; nil when it is ready.
    var unavailable: String? = nil

    /// The same app with its tools under their merged names
    /// (`ComposioRouter.merge`).
    func renamed(_ map: [String: String]) -> ConnectedApp {
        guard !map.isEmpty else { return self }
        func names(_ list: [String]) -> [String] {
            var seen = Set<String>()
            return list.map { map[$0] ?? $0 }.filter { seen.insert($0).inserted }
        }
        return ConnectedApp(title: title, tools: names(tools), defaults: names(defaults),
                            server: server, reach: reach, unavailable: unavailable)
    }
}

/// The line a connected app's own tools last gave about what it reaches,
/// kept so `load_tools` can name it before any call. On 2026-12-04 22:05 the
/// user asked for the PM2.5 at home; the model saw only "Midea", did not
/// take it for the purifier connected that day, and spent 93 seconds on the
/// outdoor reading.
enum ConnectorReach {
    static let limit = 300

    private static func key(_ server: String) -> String { "connector.reach.\(server)" }

    static func save(_ server: String, _ line: String) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        UserDefaults.standard.set(String(text.prefix(limit)), forKey: key(server)) // internal-state: device list cache for load_tools
    }

    static func load(_ server: String) -> String? {
        UserDefaults.standard.string(forKey: key(server)) // internal-state: device list cache for load_tools
    }
}

/// `load_tools`: puts held-back tools on the wire for the rest of this run.
/// Connected apps are listed by name only; loading one adds its default tools
/// and names the rest, which load by name.
struct LoadToolsTool: NotchTool {
    static let toolName = "load_tools"
    let name = toolName
    let description: String
    let schema: [String: Any]
    let loadout: ToolLoadout
    let apps: [ConnectedApp]

    init(loadout: ToolLoadout, summaries: [String: String] = [:], apps: [ConnectedApp] = []) {
        self.loadout = loadout
        // A fixed order: the servers connect in any order, and a description
        // that changes between requests misses the provider's prompt cache
        // (GitHub and Gmail swapped places between two requests on 2026-12-17).
        let apps = apps.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        self.apps = apps
        let appTools = Set(apps.flatMap(\.tools))
        let lines = loadout.held.filter { !appTools.contains($0) }
            .map { "- \($0): \(summaries[$0] ?? ToolCatalog.summary(of: $0) ?? $0)" }
        var text = "Adds tools you do not have yet; they can be called from your next step."
        if !apps.isEmpty {
            let named = apps.map { app in app.reach.map { "\(app.title) (\($0))" } ?? app.title }
            text += " Connected apps: \(named.joined(separator: ", ")). "
                + "When the request involves one, call load_tools with its app."
        }
        if !lines.isEmpty {
            text += " Other tools to load by name:\n" + lines.joined(separator: "\n")
        }
        description = text
        var properties: [String: Any] = [
            "tools": ["type": "array", "items": ["type": "string"],
                      "description": "Tool names to add, from a list load_tools gave."],
        ]
        if !apps.isEmpty {
            properties["app"] = ["type": "string", "enum": apps.map(\.title),
                                 "description": "The connected app whose tools to add."]
        }
        schema = ["type": "object", "properties": properties]
    }

    func execute(_ input: [String: Any]) async throws -> String {
        var asked = (input["tools"] as? [String]) ?? (input["tools"] as? String).map { [$0] } ?? []
        var others: [String] = []
        var appTitle: String?
        var appServer: String?
        if let wanted = input["app"] as? String {
            guard let app = apps.first(where: { $0.title.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                return "Error: no connected app named \(wanted). Connected: \(apps.map(\.title).joined(separator: ", "))."
            }
            if let reason = app.unavailable {
                return "Error: \(app.title) is unavailable now (\(reason)). Tell the user; do not reach its data another way."
            }
            appTitle = app.title
            let picks = app.defaults.isEmpty && app.tools.count <= 10 ? app.tools : app.defaults
            asked += picks
            others = app.tools.filter { !picks.contains($0) }
            appServer = app.server
        }
        guard !asked.isEmpty || appTitle != nil else {
            return "Error: give an app or tool names."
        }
        let unknown = asked.filter { !loadout.held.contains($0) }
        let added = loadout.load(asked)
        let ready = asked.filter { loadout.held.contains($0) }
        var out = ready.isEmpty ? "" : "Loaded \(ready.joined(separator: ", ")). Call them now."
        if !unknown.isEmpty { out += " Not available: \(unknown.joined(separator: ", "))." }
        let more = others.filter { loadout.isHeld($0) }
        if let appTitle, !more.isEmpty {
            out += (out.isEmpty ? "" : "\n\n")
                + "More \(appTitle) tools, added with load_tools tools=[…]: \(more.joined(separator: ", "))."
        }
        // The app's common tool schemas, the first time it loads in this run,
        // so its first call needs no search round.
        // Composio apps share their tools (`ComposioRouter`), so the second app
        // adds none: the primer goes by the app, and the app is reported to
        // `ThreadApps` by name.
        if let appServer, loadout.firstLoad(app: appServer) {
            loadout.onLoad?([ComposioRouter.appMarker + appServer])
            if let primer = await ComposioCatalog.primer(server: appServer) {
                out += "\n\n" + primer
            }
        }
        let guide = notchToolStances(for: Set(added))
        if !guide.isEmpty { out += "\n\nHow to use them:\n" + guide }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

