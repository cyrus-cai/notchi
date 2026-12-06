import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Saved Midea Meiju cloud session (account + password kept locally for auto-relogin
/// when the Meiju access token expires).
struct MideaCredentials: Codable, Sendable {
    var account: String
    var password: String
    var accessToken: String
    var aesKey: String
    var nickname: String?
}

enum MideaCredentialStore {
    private static let key = "mcp_midea.credentials"

    static func load() -> MideaCredentials? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil } // internal-state: Midea connector credentials
        return try? JSONDecoder().decode(MideaCredentials.self, from: data)
    }

    static func save(_ creds: MideaCredentials) {
        guard let data = try? JSONEncoder().encode(creds) else { return }
        UserDefaults.standard.set(data, forKey: key) // internal-state: Midea connector credentials
    }

    static func delete() {
        UserDefaults.standard.removeObject(forKey: key) // internal-state: Midea connector credentials
    }
}

/// Signing, password hashing, and AES-128-ECB helpers for Midea Meiju cloud (`mp-prod.smartmidea.net`).
enum MideaCrypto {
    static let appId = "900"
    static let appKey = "46579c15"
    static let loginKey = "ad0ee21d48a64bf49f4fb583ab76e799"
    static let iotKey = "prod_secret123@muc"
    static let hmacKey = "PROD_VnoClJI9aikS8dyy"
    static let fixedKey = "96c7acdfdb8af79a"
    static let apiBase = "https://mp-prod.smartmidea.net/mas/v5/app/proxy?alias="

    static func sign(bodyJSON: String, random: String) -> String {
        let msg = iotKey + bodyJSON + random
        let key = SymmetricKey(data: Data(hmacKey.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func encryptPassword(loginId: String, password: String) -> String {
        sha256Hex(loginId + sha256Hex(password) + loginKey)
    }

    static func encryptIamPassword(_ password: String) -> String {
        md5Hex(md5Hex(password))
    }

    static func deviceId(for account: String) -> String {
        String(md5Hex("Hello, \(account)!").prefix(16))
    }

    static func randomHex(bytes count: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func stamp() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        fmt.dateFormat = "yyyyMMddHHmmss"
        return fmt.string(from: Date())
    }

    static func hexToData(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    static func aesECBDecrypt(hexCipher: String, keyString: String) -> String? {
        guard let cipher = hexToData(hexCipher) else { return nil }
        let keyBytes = [UInt8](keyString.utf8)
        guard keyBytes.count == kCCKeySizeAES128 || keyBytes.count == kCCKeySizeAES192 || keyBytes.count == kCCKeySizeAES256 else {
            return nil
        }
        var outLength: size_t = 0
        var outBuffer = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        let status = cipher.withUnsafeBytes { cipherPtr in
            CCCrypt(
                CCOperation(kCCDecrypt),
                CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                keyBytes,
                keyBytes.count,
                nil,
                cipherPtr.baseAddress,
                cipher.count,
                &outBuffer,
                outBuffer.count,
                &outLength
            )
        }
        guard status == kCCSuccess else { return nil }
        return String(bytes: outBuffer[0..<outLength], encoding: .utf8)
    }
}

/// Midea Meiju cloud API client with automatic session refresh.
enum MideaCloudClient {
    private static func rawRequest(
        endpoint: String,
        body: [String: Any],
        accessToken: String?
    ) async throws -> [String: Any] {
        var payload = body
        if payload["reqId"] == nil { payload["reqId"] = MideaCrypto.randomHex(bytes: 16) }
        if payload["stamp"] == nil { payload["stamp"] = MideaCrypto.stamp() }

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let bodyStr = String(data: jsonData, encoding: .utf8) else {
            throw MCPError("Could not encode Midea request.")
        }
        let random = "\(Int(Date().timeIntervalSince1970))"
        let sign = MideaCrypto.sign(bodyJSON: bodyStr, random: random)

        guard let url = URL(string: MideaCrypto.apiBase + endpoint) else {
            throw MCPError("Invalid Midea API endpoint.")
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "content-type")
        req.setValue("1", forHTTPHeaderField: "secretVersion")
        req.setValue(sign, forHTTPHeaderField: "sign")
        req.setValue(random, forHTTPHeaderField: "random")
        if let accessToken, !accessToken.isEmpty {
            req.setValue(accessToken, forHTTPHeaderField: "accesstoken")
        }
        req.httpBody = Data(bodyStr.utf8)

        let (respData, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw MCPError("Midea cloud HTTP \(status).")
        }
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw MCPError("Could not parse Midea cloud response.")
        }
        return obj
    }

    private static func isTokenInvalid(_ obj: [String: Any]) -> Bool {
        let code = (obj["code"] as? Int) ?? Int(obj["code"] as? String ?? "") ?? -1
        if code == 40002 || code == 7400 { return true }
        let msg = ((obj["msg"] as? String) ?? (obj["message"] as? String) ?? "").lowercased()
        return msg.contains("token") && (msg.contains("not exist") || msg.contains("校验不通过"))
    }

    static func login(account: String, password: String) async throws -> MideaCredentials {
        let cleanAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAccount.isEmpty, !password.isEmpty else {
            throw MCPError("Enter your Meiju account and password.")
        }

        // 1. Get loginId
        let idResp = try await rawRequest(
            endpoint: "/v1/user/login/id/get",
            body: ["loginAccount": cleanAccount, "type": "1"],
            accessToken: nil
        )
        let idCode = (idResp["code"] as? Int) ?? Int(idResp["code"] as? String ?? "") ?? -1
        guard idCode == 0,
              let idData = idResp["data"] as? [String: Any],
              let loginId = idData["loginId"] as? String, !loginId.isEmpty else {
            let msg = (idResp["msg"] as? String) ?? "code \(idCode)"
            throw MCPError("Meiju account lookup failed: \(msg)")
        }

        // 2. Login with hashed password + iampwd
        let stamp = MideaCrypto.stamp()
        let devId = MideaCrypto.deviceId(for: cleanAccount)
        let loginBody: [String: Any] = [
            "iotData": [
                "clientType": 1,
                "deviceId": devId,
                "iampwd": MideaCrypto.encryptIamPassword(password),
                "iotAppId": MideaCrypto.appId,
                "loginAccount": cleanAccount,
                "password": MideaCrypto.encryptPassword(loginId: loginId, password: password),
                "reqId": MideaCrypto.randomHex(bytes: 16),
                "stamp": stamp,
            ] as [String: Any],
            "data": [
                "appKey": MideaCrypto.appKey,
                "deviceId": devId,
                "platform": 2,
            ] as [String: Any],
            "timestamp": stamp,
            "stamp": stamp,
        ]
        let loginResp = try await rawRequest(endpoint: "/mj/user/login", body: loginBody, accessToken: nil)
        let loginCode = (loginResp["code"] as? Int) ?? Int(loginResp["code"] as? String ?? "") ?? -1
        guard loginCode == 0,
              let data = loginResp["data"] as? [String: Any],
              let mdata = data["mdata"] as? [String: Any],
              let accessToken = mdata["accessToken"] as? String, !accessToken.isEmpty else {
            let msg = (loginResp["msg"] as? String) ?? "code \(loginCode)"
            throw MCPError("Meiju sign-in failed: \(msg)")
        }
        let encKey = (data["key"] as? String) ?? ""
        let aesKey = MideaCrypto.aesECBDecrypt(hexCipher: encKey, keyString: MideaCrypto.fixedKey) ?? ""
        let nickname = (data["userInfo"] as? [String: Any])?["nickName"] as? String

        return MideaCredentials(
            account: cleanAccount,
            password: password,
            accessToken: accessToken,
            aesKey: aesKey,
            nickname: nickname
        )
    }

    static func post(_ endpoint: String, body: [String: Any]) async throws -> Any {
        guard var creds = MideaCredentialStore.load() else {
            throw MCPError("Midea is not connected. Sign in with your Meiju account in Settings → Connectors.")
        }
        var resp = try await rawRequest(endpoint: endpoint, body: body, accessToken: creds.accessToken)
        if isTokenInvalid(resp) {
            creds = try await login(account: creds.account, password: creds.password)
            MideaCredentialStore.save(creds)
            resp = try await rawRequest(endpoint: endpoint, body: body, accessToken: creds.accessToken)
        }
        let code = (resp["code"] as? Int) ?? Int(resp["code"] as? String ?? "") ?? -1
        guard code == 0 else {
            let msg = (resp["msg"] as? String) ?? (resp["message"] as? String) ?? "error \(code)"
            throw MCPError("Midea API error (\(code)): \(msg)")
        }
        return resp["data"] ?? ["ok": true]
    }
}

/// Local MCP server exposing Midea Meiju smart home appliances via Midea's cloud Lua JSON API.
struct MideaServer: MCPLocalServer {
    var tools: [[String: Any]] {
        [
            [
                "name": "list_homes",
                "description": "Lists the user's Midea Meiju homes (homegroupId and name).",
                "inputSchema": ["type": "object", "properties": [String: Any]()],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "list_devices",
                "description": "Lists Midea smart appliances across all homes (or one home_id) with appliance_code, name, room, type (e.g. 0xFC for air purifier, 0xAC for AC), model, and online status.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "home_id": ["type": "string", "description": "Optional homegroupId from list_homes."],
                        "query": ["type": "string", "description": "Optional substring filter matched against device name, room, or model."],
                    ],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "get_device_status",
                "description": "Queries the current live status of a Midea appliance (returns decoded JSON attributes such as power, mode, wind_speed, pm25, filter_life, etc.). Call this before control_device to see the exact attribute names and values supported by the device.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "appliance_code": ["type": "string", "description": "appliance_code from list_devices."],
                    ],
                    "required": ["appliance_code"],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "control_device",
                "description": "Sends control attributes to a Midea appliance via Meiju cloud (e.g. {\"power\": \"on\", \"mode\": \"auto\"} or {\"wind_speed\": 3}). Use the exact attribute names and value types returned by get_device_status.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "appliance_code": ["type": "string", "description": "appliance_code from list_devices."],
                        "control": [
                            "type": "object",
                            "description": "Dictionary of attributes to set on the device (matching keys from get_device_status).",
                        ],
                    ],
                    "required": ["appliance_code", "control"],
                ],
                "annotations": ["readOnlyHint": false],
            ],
        ]
    }

    func call(_ name: String, _ arguments: [String: Any]) async throws -> String {
        switch name {
        case "list_homes":
            return try await listHomes()
        case "list_devices":
            return try await listDevices(
                homeID: arguments["home_id"] as? String,
                query: arguments["query"] as? String
            )
        case "get_device_status":
            guard let code = stringify(arguments["appliance_code"]), !code.isEmpty else {
                throw MCPError("Missing required parameter: appliance_code.")
            }
            return try await getDeviceStatus(applianceCode: code)
        case "control_device":
            guard let code = stringify(arguments["appliance_code"]), !code.isEmpty else {
                throw MCPError("Missing required parameter: appliance_code.")
            }
            guard let control = arguments["control"] as? [String: Any], !control.isEmpty else {
                throw MCPError("Missing required parameter: control (non-empty object).")
            }
            return try await controlDevice(applianceCode: code, control: control)
        default:
            throw MCPError("Unknown Midea tool: \(name)")
        }
    }

    // MARK: - Implementations

    private func fetchHomesRaw() async throws -> [[String: Any]] {
        let data = try await MideaCloudClient.post("/v1/homegroup/list/get", body: [:])
        guard let dict = data as? [String: Any],
              let list = dict["homeList"] as? [[String: Any]] else {
            return []
        }
        return list
    }

    private func listHomes() async throws -> String {
        let homes = try await fetchHomesRaw()
        if homes.isEmpty { return "No Midea Meiju homes found." }
        let compact: [[String: Any]] = homes.map { h in
            [
                "home_id": stringify(h["homegroupId"]) ?? "",
                "name": (h["name"] as? String) ?? "",
            ]
        }
        return prettyJSON(compact)
    }

    private func listDevices(homeID: String?, query: String?) async throws -> String {
        var homeIDs: [String] = []
        if let homeID, !homeID.isEmpty {
            homeIDs = [homeID]
        } else {
            let homes = try await fetchHomesRaw()
            homeIDs = homes.compactMap { stringify($0["homegroupId"]) }
        }
        let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var devices: [[String: Any]] = []

        for hid in homeIDs {
            let hidValue: Any = Int64(hid) ?? hid
            let data = try await MideaCloudClient.post("/v1/appliance/home/list/get", body: [
                "homegroupId": hidValue,
            ])
            guard let dict = data as? [String: Any],
                  let homeList = dict["homeList"] as? [[String: Any]] else { continue }
            for home in homeList {
                let homeName = (home["name"] as? String) ?? ""
                for room in (home["roomList"] as? [[String: Any]] ?? []) {
                    let roomName = (room["name"] as? String) ?? ""
                    for app in (room["applianceList"] as? [[String: Any]] ?? []) {
                        let code = stringify(app["applianceCode"]) ?? ""
                        let name = (app["name"] as? String) ?? ""
                        let model = (app["productModel"] as? String) ?? (app["sn8"] as? String) ?? ""
                        let rawType = (app["type"] as? String) ?? ""
                        let online = (stringify(app["onlineStatus"]) == "1")
                        if let filter, !filter.isEmpty {
                            let hay = "\(name) \(model) \(roomName) \(homeName) \(rawType)".lowercased()
                            if !hay.contains(filter) { continue }
                        }
                        var entry: [String: Any] = [
                            "appliance_code": code,
                            "name": name,
                            "type": rawType,
                            "model": model,
                            "online": online,
                        ]
                        if !homeName.isEmpty { entry["home"] = homeName }
                        if !roomName.isEmpty { entry["room"] = roomName }
                        if let sn8 = app["sn8"] as? String, !sn8.isEmpty { entry["sn8"] = sn8 }
                        if let cat = app["category"] as? String, !cat.isEmpty { entry["category"] = cat }
                        devices.append(entry)
                    }
                }
            }
        }
        if devices.isEmpty {
            return filter?.isEmpty == false ? "No Midea devices matched “\(query ?? "")”." : "No Midea devices found."
        }
        if filter?.isEmpty ?? true {
            ConnectorReach.save("midea", devices.map { d in
                let room = (d["room"] as? String).map { " in \($0)" } ?? ""
                return "\(d["name"] as? String ?? "") \(d["appliance_code"] as? String ?? "")\(room)"
            }.joined(separator: "; "))
        }
        return prettyJSON(devices)
    }

    private func getDeviceStatus(applianceCode: String) async throws -> String {
        let data = try await MideaCloudClient.post("/mjl/v1/device/status/lua/get", body: [
            "applianceCode": applianceCode,
            "command": ["query": [String: Any]()],
        ])
        return prettyJSON(data)
    }

    private func controlDevice(applianceCode: String, control: [String: Any]) async throws -> String {
        // Fetch current status so Lua scripts that expect full status context alongside
        // the delta `control` dictionary can serialize the command cleanly.
        let currentStatus = (try? await MideaCloudClient.post("/mjl/v1/device/status/lua/get", body: [
            "applianceCode": applianceCode,
            "command": ["query": [String: Any]()],
        ])) as? [String: Any]

        var command: [String: Any] = ["control": control]
        if let currentStatus, !currentStatus.isEmpty {
            command["status"] = currentStatus
        }
        let result = try await MideaCloudClient.post("/mjl/v1/device/lua/control", body: [
            "applianceCode": applianceCode,
            "command": command,
        ])
        return prettyJSON(result)
    }

    private func stringify(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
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
