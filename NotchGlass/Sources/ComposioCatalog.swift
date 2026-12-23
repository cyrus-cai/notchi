import Foundation

/// What Notchi does with the Composio Tool Router's meta tools
/// (`COMPOSIO_SEARCH_TOOLS`, `COMPOSIO_GET_TOOL_SCHEMAS`,
/// `COMPOSIO_MULTI_EXECUTE_TOOL`) between the model and the server.
///
/// Measured on 2026-12-02/03 (Google Sheets runs): 229 model rounds did
/// nothing but look tools up, each search result averaged 15.7 KB (examples,
/// plans, the account's profile) and was cut at 12,000 characters mid-schema,
/// and 21 multi-execute calls failed because the model sent each `tools`
/// element as a JSON string. Here results are compacted before the cut,
/// every schema the server returns is cached on disk and answered locally the
/// next time, `load_tools(app:)` hands over the common schemas of a toolkit at
/// once, and multi-execute arguments are put in the shape the server takes.
enum ComposioCatalog {
    static let searchTool = "COMPOSIO_SEARCH_TOOLS"
    static let schemasTool = "COMPOSIO_GET_TOOL_SCHEMAS"
    static let executeTool = "COMPOSIO_MULTI_EXECUTE_TOOL"

    /// The slugs `load_tools(app:)` hands over with their schemas, per
    /// toolkit (the connector id). Writes that `sheets_patch` does in one
    /// request (formats, links, notes, row heights) are not listed for Sheets.
    static let commonSlugs: [String: [String]] = [
        "googlesheets": [
            "GOOGLESHEETS_BATCH_GET", "GOOGLESHEETS_VALUES_GET", "GOOGLESHEETS_UPDATE_VALUES_BATCH",
            "GOOGLESHEETS_SPREADSHEETS_VALUES_APPEND", "GOOGLESHEETS_GET_SHEET_NAMES",
            "GOOGLESHEETS_ADD_SHEET", "GOOGLESHEETS_CREATE_GOOGLE_SHEET1",
        ],
        "googledrive": [
            "GOOGLEDRIVE_FIND_FILE", "GOOGLEDRIVE_GET_FILE_METADATA", "GOOGLEDRIVE_CREATE_PERMISSION",
        ],
        "googledocs": [
            "GOOGLEDOCS_GET_DOCUMENT_PLAINTEXT", "GOOGLEDOCS_UPDATE_DOCUMENT_MARKDOWN",
            "GOOGLEDOCS_CREATE_DOCUMENT_MARKDOWN",
        ],
    ]

    // MARK: Compacting results

    /// Keys that carry nothing the model acts on.
    private static let droppedKeys: Set<String> = [
        "examples", "toolkit", "plan_id", "cached_plan_usecase", "difficulty", "current_user_info",
        "created_at", "account_type", "status_message", "recommended_plan_steps", "time_info",
        "reference_workbench_snippets", "index",
    ]

    /// A meta tool's result as compact JSON, with long text cut down. Any
    /// tool schemas in it are cached. Text that is not JSON is returned as is.
    static func compactResult(tool: String, text: String) -> String {
        guard tool == searchTool || tool == schemasTool,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return text
        }
        let compacted = compact(object, key: nil)
        SchemaCache.shared.harvest(compacted)
        return json(compacted) ?? text
    }

    private static func compact(_ value: Any, key: String?) -> Any {
        switch value {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict where !droppedKeys.contains(k) {
                out[k] = compact(v, key: k)
            }
            return out
        case let list as [Any]:
            if key == "known_pitfalls" { return list.prefix(3).map { compact($0, key: "description") } }
            return list.map { compact($0, key: key) }
        case let text as String:
            let cap: Int
            switch key {
            case "description": cap = 220
            case "execution_guidance": cap = 160
            default: cap = 2_000
            }
            return text.count > cap ? String(text.prefix(cap)) + "…" : text
        default:
            return value
        }
    }

    static func json(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Cached schemas

    /// `COMPOSIO_GET_TOOL_SCHEMAS` answered from the cache, when every slug it
    /// asks for is there.
    static func cachedSchemas(_ input: [String: Any]) -> String? {
        let slugs = (input["tool_slugs"] as? [String]) ?? []
        guard !slugs.isEmpty, let found = SchemaCache.shared.schemas(slugs) else { return nil }
        return json(["successful": true, "data": ["success": true, "tool_schemas": found]])
    }

    /// The common tools of one toolkit with their schemas, for `load_tools`.
    /// Schemas not cached yet are fetched once through the server.
    static func primer(server: String) async -> String? {
        guard let slugs = commonSlugs[server] else { return nil }
        if SchemaCache.shared.schemas(slugs) == nil,
           let connection = await MCPHub.shared.connection(named: server) {
            let missing = slugs.filter { SchemaCache.shared.schemas([$0]) == nil }
            _ = try? await connection.call(schemasTool, arguments: ["tool_slugs": missing])
        }
        let found = SchemaCache.shared.schemas(slugs, partial: true) ?? [:]
        guard !found.isEmpty else { return nil }
        let execute = MCPTool.wireName(server: ComposioRouter.server, tool: executeTool)
        var lines = [
            "Common tools of this app, with complete argument schemas. Run them through \(execute) "
                + "as {\"app\":\"\(server)\",\"tools\":[{\"tool_slug\":\"…\",\"arguments\":{…}}]}, several in one call. "
                + "Use the search and schema tools only for an action not listed here.",
        ]
        if server == "googlesheets" {
            lines.append("Writes with formats, links inside text, notes, row heights or column widths go "
                + "through sheets_patch in one request, not through these tools.")
        }
        for slug in slugs {
            guard let schema = found[slug] as? [String: Any] else { continue }
            var description = (schema["description"] as? String) ?? ""
            if description.count > 160 { description = String(description.prefix(160)) + "…" }
            let args = (schema["input_schema"] as? [String: Any]).map(argumentSummary) ?? "{}"
            lines.append("- \(slug): \(description)\n  arguments: \(args)")
        }
        return lines.joined(separator: "\n")
    }

    /// An input schema as one line: required names, then each property's
    /// type, enum and short description.
    private static func argumentSummary(_ schema: [String: Any]) -> String {
        var slim: [String: Any] = [:]
        if let required = schema["required"] { slim["required"] = required }
        if let properties = schema["properties"] as? [String: Any] {
            slim["properties"] = properties.mapValues { slimProperty($0) }
        }
        return json(slim) ?? "{}"
    }

    private static func slimProperty(_ value: Any) -> Any {
        guard let dict = value as? [String: Any] else { return value }
        var out: [String: Any] = [:]
        for key in ["type", "enum", "items", "properties", "required"] {
            guard let v = dict[key] else { continue }
            switch key {
            case "items": out[key] = slimProperty(v)
            case "properties": out[key] = (v as? [String: Any])?.mapValues { slimProperty($0) } ?? v
            default: out[key] = v
            }
        }
        if let description = dict["description"] as? String {
            out["description"] = description.count > 70 ? String(description.prefix(70)) + "…" : description
        }
        return out
    }

    // MARK: Multi-execute arguments

    /// `tools` as an array of objects, each with `arguments` as an object:
    /// the model sometimes sends the array, an element, or the arguments as a
    /// JSON string, which the server rejects.
    static func normalizedExecute(_ input: [String: Any]) -> [String: Any] {
        var out = input
        var tools: [Any]
        switch input["tools"] {
        case let list as [Any]: tools = list
        case let text as String:
            guard let parsed = parse(text) as? [Any] else { return input }
            tools = parsed
        default: return input
        }
        tools = tools.map { element -> Any in
            var item: Any = element
            if let text = element as? String, let parsed = parse(text) { item = parsed }
            guard var dict = item as? [String: Any] else { return item }
            if let args = dict["arguments"] as? String, let parsed = parse(args) as? [String: Any] {
                dict["arguments"] = parsed
            }
            return dict
        }
        out["tools"] = tools
        return out
    }

    private static func parse(_ text: String) -> Any? {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

/// Composio tool schemas by slug, kept on disk for a week. A schema changes
/// rarely; the cost of one going stale is one failed call, which the server
/// answers with what was wrong.
final class SchemaCache: @unchecked Sendable {
    static let shared = SchemaCache()

    private let lock = NSLock()
    private var entries: [String: (schema: [String: Any], at: Date)] = [:]
    private let maxAge: TimeInterval = 7 * 86_400

    private static var file: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi/composio-schemas.json")
    }

    private init() {
        guard let data = try? Data(contentsOf: Self.file),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return }
        for (slug, entry) in raw {
            guard let schema = entry["schema"] as? [String: Any], let at = entry["at"] as? Double else { continue }
            entries[slug] = (schema, Date(timeIntervalSince1970: at))
        }
    }

    /// Stores every schema found under a `tool_schemas` key.
    func harvest(_ object: Any) {
        var found: [String: [String: Any]] = [:]
        collect(object, into: &found)
        guard !found.isEmpty else { return }
        lock.lock()
        for (slug, schema) in found where schema["input_schema"] != nil {
            entries[slug] = (schema, Date())
        }
        let snapshot = entries
        lock.unlock()
        save(snapshot)
    }

    private func collect(_ object: Any, into found: inout [String: [String: Any]]) {
        if let dict = object as? [String: Any] {
            if let schemas = dict["tool_schemas"] as? [String: Any] {
                for (slug, value) in schemas { if let schema = value as? [String: Any] { found[slug] = schema } }
            }
            for value in dict.values { collect(value, into: &found) }
        } else if let list = object as? [Any] {
            for value in list { collect(value, into: &found) }
        }
    }

    /// The cached schemas for `slugs`: all of them, or nil when one is missing
    /// (`partial` returns those found).
    func schemas(_ slugs: [String], partial: Bool = false) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Any] = [:]
        for slug in slugs {
            if let entry = entries[slug], Date().timeIntervalSince(entry.at) < maxAge {
                out[slug] = entry.schema
            } else if !partial {
                return nil
            }
        }
        return out
    }

    private func save(_ snapshot: [String: (schema: [String: Any], at: Date)]) {
        let raw = snapshot.mapValues { ["schema": $0.schema, "at": $0.at.timeIntervalSince1970] as [String: Any] }
        guard JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw) else { return }
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.file, options: .atomic)
    }
}

// MARK: - One set of meta tools for every Composio app

/// Every Composio connector is its own MCP server with the same three meta
/// tools, so a thread with Gmail, Outlook and Drive loaded sent nine schemas,
/// about 44,000 characters, on every request (the largest request on
/// 2026-12-17: 142,000 characters of tools). `merge` replaces them with one
/// tool per meta tool, `mcp_composio_COMPOSIO_…`, whose `app` argument picks
/// the server: about 15,000 characters whatever the number of apps.
struct ComposioRouterTool: NotchTool {
    let name: String
    let description: String
    let schema: [String: Any]
    /// The app's tool, by connector id.
    let routes: [String: MCPTool]

    func execute(_ input: [String: Any]) async throws -> String {
        let apps = routes.keys.sorted()
        guard let raw = input["app"] as? String else {
            return "Error: give app, one of \(apps.joined(separator: ", "))."
        }
        let wanted = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let tool = routes[wanted] ?? routes.first { _, tool in
            MCPConnector.find(tool.server)?.title.lowercased() == wanted
        }?.value
        guard let tool else {
            return "Error: \(raw) is not connected right now. Connected: \(apps.joined(separator: ", "))."
        }
        var rest = input
        rest.removeValue(forKey: "app")
        return try await tool.execute(rest)
    }
}

enum ComposioRouter {
    /// The server name in the merged tools' wire names.
    static let server = "composio"
    /// What `load_tools(app:)` reports to `ThreadApps` for a Composio app,
    /// whose tools no longer name their server.
    static let appMarker = "composio-app:"

    /// The tool a Composio app's MCP tool goes on the wire as.
    static func routedName(_ tool: MCPTool) -> String? {
        guard tool.info.name.hasPrefix("COMPOSIO_"),
              MCPConnector.find(tool.server)?.composio == true else { return nil }
        return MCPTool.wireName(server: server, tool: tool.info.name)
    }

    /// `tools` with each Composio meta tool merged across apps, and the new
    /// name of every MCP tool that was merged.
    /// `pending` names the Composio apps that are set up but not ready, so the
    /// tools read the same while an app reconnects.
    static func merge(_ tools: [NotchTool], pending: [String] = []) -> (tools: [NotchTool], rename: [String: String]) {
        var groups: [String: [MCPTool]] = [:]
        var rename: [String: String] = [:]
        for case let tool as MCPTool in tools {
            guard let routed = routedName(tool) else { continue }
            groups[routed, default: []].append(tool)
            rename[tool.name] = routed
        }
        guard !groups.isEmpty else { return (tools, [:]) }
        var out: [NotchTool] = []
        var placed = Set<String>()
        for tool in tools {
            guard let routed = rename[tool.name] else { out.append(tool); continue }
            guard placed.insert(routed).inserted, let members = groups[routed],
                  let first = members.first else { continue }
            out.append(router(routed, members: members, first: first, pending: pending))
        }
        return (out, rename)
    }

    private static func router(_ name: String, members: [MCPTool], first: MCPTool,
                               pending: [String]) -> ComposioRouterTool {
        var routes: [String: MCPTool] = [:]
        for tool in members where routes[tool.server] == nil { routes[tool.server] = tool }
        let apps = Set(routes.keys).union(pending).sorted()
        let named = apps.map { id in MCPConnector.find(id).map { "\(id) (\($0.title))" } ?? id }
        var text = first.info.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = first.info.title ?? first.info.name }
        if text.count > 1000 { text = text.prefix(1000) + "…" }
        text += "\n\n(A tool of the user's connected apps through Composio. `app` picks the app: "
            + named.joined(separator: ", ") + ".)"
        var schema = first.schema
        var properties = schema["properties"] as? [String: Any] ?? [:]
        properties["app"] = ["type": "string", "enum": apps,
                             "description": "The connected app this call is for."]
        schema["properties"] = properties
        var required = schema["required"] as? [String] ?? []
        if !required.contains("app") { required.insert("app", at: 0) }
        schema["required"] = required
        return ComposioRouterTool(name: name, description: text, schema: schema, routes: routes)
    }
}
