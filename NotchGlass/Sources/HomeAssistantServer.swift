import Foundation

/// Saved Home Assistant instance URL + Long-Lived Access Token.
struct HomeAssistantCredentials: Codable, Sendable {
    var baseURL: String
    var token: String
    var locationName: String?
}

enum HomeAssistantCredentialStore {
    private static let key = "mcp_homeassistant.credentials"

    static func load() -> HomeAssistantCredentials? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil } // internal-state: Home Assistant connector credentials
        return try? JSONDecoder().decode(HomeAssistantCredentials.self, from: data)
    }

    static func save(_ creds: HomeAssistantCredentials) {
        guard let data = try? JSONEncoder().encode(creds) else { return }
        UserDefaults.standard.set(data, forKey: key) // internal-state: Home Assistant connector credentials
    }

    static func delete() {
        UserDefaults.standard.removeObject(forKey: key) // internal-state: Home Assistant connector credentials
    }
}

/// REST API client for Home Assistant (`/api/...` with Long-Lived Access Token).
enum HomeAssistantClient {
    static func normalizeBaseURL(_ raw: String) throws -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.contains("://") {
            trimmed = "http://" + trimmed
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host?.isEmpty == false else {
            throw MCPError("Enter a valid Home Assistant URL (e.g. http://homeassistant.local:8123).")
        }
        return trimmed
    }

    static func verify(baseURL rawURL: String, token rawToken: String) async throws -> HomeAssistantCredentials {
        let baseURL = try normalizeBaseURL(rawURL)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw MCPError("Enter your Home Assistant Long-Lived Access Token.")
        }
        guard let url = URL(string: "\(baseURL)/api/config") else {
            throw MCPError("Invalid Home Assistant URL.")
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw MCPError("Home Assistant rejected the token (HTTP \(status)). Check your Long-Lived Access Token.")
        }
        guard (200..<300).contains(status) else {
            throw MCPError("Could not reach Home Assistant (HTTP \(status)).")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let locationName = json?["location_name"] as? String
        return HomeAssistantCredentials(baseURL: baseURL, token: token, locationName: locationName)
    }

    static func request(method: String, path: String, body: Any? = nil) async throws -> Any {
        guard let creds = HomeAssistantCredentialStore.load() else {
            throw MCPError("Home Assistant is not connected. Add your URL and token in Settings → Connectors.")
        }
        guard let url = URL(string: "\(creds.baseURL)\(path)") else {
            throw MCPError("Invalid Home Assistant API path: \(path)")
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = method
        req.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        }

        let (data, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw MCPError("Home Assistant token was rejected (HTTP \(status)). Reconnect in Settings.")
        }
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw MCPError("Home Assistant API error (HTTP \(status))\(text.isEmpty ? "" : ": \(text.prefix(200))")")
        }
        if data.isEmpty { return ["ok": true] }
        return (try? JSONSerialization.jsonObject(with: data)) ?? (String(data: data, encoding: .utf8) ?? "")
    }
}

/// Local MCP server exposing Home Assistant entities, states, and services.
struct HomeAssistantServer: MCPLocalServer {
    var tools: [[String: Any]] {
        [
            [
                "name": "list_entities",
                "description": "Lists Home Assistant entities with entity_id, friendly_name, state, and domain. Filter by domain (e.g. light, switch, climate, fan, sensor, cover, scene, script, vacuum, lock, media_player) and/or query substring.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "domain": ["type": "string", "description": "Optional domain prefix filter (e.g. light, climate, fan, sensor, scene)."],
                        "query": ["type": "string", "description": "Optional substring matched against entity_id or friendly_name."],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Max entities to return (default 80)."],
                    ],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "get_state",
                "description": "Returns the full state and attributes of a single Home Assistant entity by entity_id (e.g. light.living_room, climate.bedroom, fan.air_purifier).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "entity_id": ["type": "string", "description": "Exact entity_id from list_entities."],
                    ],
                    "required": ["entity_id"],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "call_service",
                "description": "Calls any Home Assistant service to control devices or trigger scenes/scripts (e.g. domain='light', service='turn_on', data={'entity_id': 'light.desk', 'brightness_pct': 60}; or domain='scene', service='turn_on', data={'entity_id': 'scene.movie_night'}).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "domain": ["type": "string", "description": "Service domain (e.g. light, switch, climate, fan, cover, scene, script, homeassistant)."],
                        "service": ["type": "string", "description": "Service name (e.g. turn_on, turn_off, toggle, set_temperature, set_percentage)."],
                        "data": [
                            "type": "object",
                            "description": "Service payload including entity_id / area_id and any service parameters.",
                        ],
                    ],
                    "required": ["domain", "service"],
                ],
                "annotations": ["readOnlyHint": false],
            ],
            [
                "name": "list_services",
                "description": "Lists available Home Assistant services and their field schemas for a given domain (e.g. climate, fan, light, vacuum).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "domain": ["type": "string", "description": "Domain to inspect (e.g. climate, fan, light)."],
                    ],
                    "required": ["domain"],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "get_config",
                "description": "Returns Home Assistant instance overview (location_name, version, unit_system, time_zone).",
                "inputSchema": ["type": "object", "properties": [String: Any]()],
                "annotations": ["readOnlyHint": true],
            ],
        ]
    }

    func call(_ name: String, _ arguments: [String: Any]) async throws -> String {
        switch name {
        case "list_entities":
            let domain = (arguments["domain"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let limit = min(max((arguments["limit"] as? NSNumber)?.intValue ?? 80, 1), 200)
            return try await listEntities(domain: domain, query: query, limit: limit)
        case "get_state":
            guard let entityID = arguments["entity_id"] as? String, !entityID.isEmpty else {
                throw MCPError("Missing required parameter: entity_id.")
            }
            return try await getState(entityID: entityID)
        case "call_service":
            guard let domain = arguments["domain"] as? String, !domain.isEmpty,
                  let service = arguments["service"] as? String, !service.isEmpty else {
                throw MCPError("Missing required parameters: domain, service.")
            }
            let data = (arguments["data"] as? [String: Any]) ?? [:]
            return try await callService(domain: domain, service: service, data: data)
        case "list_services":
            guard let domain = arguments["domain"] as? String, !domain.isEmpty else {
                throw MCPError("Missing required parameter: domain.")
            }
            return try await listServices(domain: domain.lowercased())
        case "get_config":
            return try await getConfig()
        default:
            throw MCPError("Unknown Home Assistant tool: \(name)")
        }
    }

    // MARK: - Implementations

    private func listEntities(domain: String?, query: String?, limit: Int) async throws -> String {
        let raw = try await HomeAssistantClient.request(method: "GET", path: "/api/states")
        guard let list = raw as? [[String: Any]] else {
            return "No Home Assistant entities found."
        }
        var results: [[String: Any]] = []
        for item in list {
            guard let entityID = item["entity_id"] as? String else { continue }
            let entityDomain = entityID.split(separator: ".").first.map(String.init) ?? ""
            if let domain, !domain.isEmpty, entityDomain != domain { continue }
            let attrs = item["attributes"] as? [String: Any] ?? [:]
            let friendlyName = (attrs["friendly_name"] as? String) ?? ""
            if let query, !query.isEmpty {
                let hay = "\(entityID) \(friendlyName)".lowercased()
                if !hay.contains(query) { continue }
            }
            var entry: [String: Any] = [
                "entity_id": entityID,
                "state": item["state"] ?? "",
                "domain": entityDomain,
            ]
            if !friendlyName.isEmpty { entry["name"] = friendlyName }
            if let unit = attrs["unit_of_measurement"] as? String, !unit.isEmpty { entry["unit"] = unit }
            if let deviceClass = attrs["device_class"] as? String, !deviceClass.isEmpty { entry["device_class"] = deviceClass }
            results.append(entry)
            if results.count >= limit { break }
        }
        if results.isEmpty {
            return "No Home Assistant entities matched."
        }
        if (domain ?? "").isEmpty, (query ?? "").isEmpty {
            var counts: [String: Int] = [:]
            for r in results { counts[r["domain"] as? String ?? "", default: 0] += 1 }
            let named = results.compactMap { $0["name"] as? String }.prefix(12)
            ConnectorReach.save("homeassistant",
                counts.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                    + (named.isEmpty ? "" : ": " + named.joined(separator: "; ")))
        }
        return prettyJSON(results)
    }

    private func getState(entityID: String) async throws -> String {
        let encoded = entityID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? entityID
        let raw = try await HomeAssistantClient.request(method: "GET", path: "/api/states/\(encoded)")
        return prettyJSON(raw)
    }

    private func callService(domain: String, service: String, data: [String: Any]) async throws -> String {
        let d = domain.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? domain
        let s = service.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? service
        let raw = try await HomeAssistantClient.request(method: "POST", path: "/api/services/\(d)/\(s)", body: data)
        if let changed = raw as? [[String: Any]] {
            let compact: [[String: Any]] = changed.map { item in
                [
                    "entity_id": item["entity_id"] ?? "",
                    "state": item["state"] ?? "",
                ]
            }
            return compact.isEmpty ? "{\"ok\": true}" : prettyJSON(["ok": true, "changed": compact])
        }
        return prettyJSON(raw)
    }

    private func listServices(domain: String) async throws -> String {
        let raw = try await HomeAssistantClient.request(method: "GET", path: "/api/services")
        guard let list = raw as? [[String: Any]],
              let match = list.first(where: { ($0["domain"] as? String)?.lowercased() == domain }),
              let services = match["services"] as? [String: Any] else {
            return "No services found for domain “\(domain)”."
        }
        return prettyJSON(services)
    }

    private func getConfig() async throws -> String {
        let raw = try await HomeAssistantClient.request(method: "GET", path: "/api/config")
        if let dict = raw as? [String: Any] {
            let summary: [String: Any] = [
                "location_name": dict["location_name"] ?? "",
                "version": dict["version"] ?? "",
                "time_zone": dict["time_zone"] ?? "",
                "unit_system": dict["unit_system"] ?? [:],
            ]
            return prettyJSON(summary)
        }
        return prettyJSON(raw)
    }

    private func prettyJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return text
    }
}
