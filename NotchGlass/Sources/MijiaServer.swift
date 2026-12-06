import AppKit
import CoreImage
import CryptoKit
import Foundation
import Security

/// Saved Xiaomi / Mijia cloud session obtained via QR code sign-in.
struct MijiaCredentials: Codable, Sendable {
    var userId: String
    var cUserId: String?
    var ssecurity: String
    var serviceToken: String
    var passToken: String?
    var region: String = "cn"
}

enum MijiaCredentialStore {
    private static let key = "mcp_mijia.credentials"

    static func load() -> MijiaCredentials? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(MijiaCredentials.self, from: data)
    }

    static func save(_ creds: MijiaCredentials) {
        guard let data = try? JSONEncoder().encode(creds) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func delete() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// Cryptographic primitives for Xiaomi's MIoT cloud API (RC4-drop-1024 + SHA-1/SHA-256).
enum MijiaCrypto {
    static func generateNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &bytes)
        let minutes = UInt32(Date().timeIntervalSince1970 / 60).bigEndian
        withUnsafeBytes(of: minutes) { raw in
            for i in 0..<4 { bytes[8 + i] = raw[i] }
        }
        return Data(bytes).base64EncodedString()
    }

    static func signedNonce(ssecurity: String, nonce: String) throws -> String {
        guard let secData = Data(base64Encoded: ssecurity),
              let nonceData = Data(base64Encoded: nonce) else {
            throw MCPError("Invalid Mijia session key.")
        }
        var combined = Data()
        combined.append(secData)
        combined.append(nonceData)
        let digest = SHA256.hash(data: combined)
        return Data(digest).base64EncodedString()
    }

    static func rc4Drop1024(key: Data, data: Data) -> Data {
        let keyBytes = [UInt8](key)
        guard !keyBytes.isEmpty else { return data }
        var s = [UInt8](0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(s[i]) + Int(keyBytes[i % keyBytes.count])) & 0xFF
            s.swapAt(i, j)
        }
        var i = 0
        j = 0
        // Drop first 1024 bytes of keystream (Xiaomi MIoT requirement).
        for _ in 0..<1024 {
            i = (i + 1) & 0xFF
            j = (j + Int(s[i])) & 0xFF
            s.swapAt(i, j)
        }
        var out = [UInt8](repeating: 0, count: data.count)
        let inBytes = [UInt8](data)
        for idx in 0..<inBytes.count {
            i = (i + 1) & 0xFF
            j = (j + Int(s[i])) & 0xFF
            s.swapAt(i, j)
            let k = s[(Int(s[i]) + Int(s[j])) & 0xFF]
            out[idx] = inBytes[idx] ^ k
        }
        return Data(out)
    }

    static func encSignature(uri: String, method: String, signedNonce: String, orderedParams: [(String, String)]) -> String {
        var parts = [method.uppercased(), uri]
        for (k, v) in orderedParams {
            parts.append("\(k)=\(v)")
        }
        parts.append(signedNonce)
        let payload = parts.joined(separator: "&")
        let digest = Insecure.SHA1.hash(data: Data(payload.utf8))
        return Data(digest).base64EncodedString()
    }

    static func clientSign(nonce: String, ssecurity: String) -> String {
        let raw = "nonce=\(nonce)&\(ssecurity)"
        let digest = Insecure.SHA1.hash(data: Data(raw.utf8))
        return Data(digest).base64EncodedString()
    }

    static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

/// QR-code sign-in flow against Xiaomi Passport (`account.xiaomi.com`).
enum MijiaAuth {
    struct QRSession: Sendable {
        let loginURL: String
        let pollURL: String
        let timeout: TimeInterval
    }

    private static let userAgent = "APP/com.xiaomi.mihome APPV/6.0.103 iosPassportSDK/3.9.0 iOS/14.4 miHSTS"

    /// Strips Xiaomi's `&&&START&&&` XSSI prefix before JSON decoding.
    private static func parseXiaomiJSON(_ data: Data) throws -> [String: Any] {
        guard var text = String(data: data, encoding: .utf8) else {
            throw MCPError("Invalid response from Xiaomi.")
        }
        if let range = text.range(of: "&&&START&&&") {
            text = String(text[range.upperBound...])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let clean = text.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: clean) as? [String: Any] else {
            throw MCPError("Could not parse Xiaomi response.")
        }
        return obj
    }

    static func startQRSession() async throws -> QRSession {
        // 1. Fetch current serviceLogin parameters for sid=xiaomiio.
        var qs = "%3Fsid%3Dxiaomiio%26_json%3Dtrue"
        var callback = "https://sts.api.io.mi.com/sts"
        var serviceParam = ""
        if let initURL = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=xiaomiio&_json=true") {
            var req = URLRequest(url: initURL, timeoutInterval: 15)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await ProxyConfig.urlSession.data(for: req),
               let json = try? parseXiaomiJSON(data) {
                if let q = json["qs"] as? String, !q.isEmpty { qs = q }
                if let cb = json["callback"] as? String, !cb.isEmpty { callback = cb }
                if let sp = json["serviceParam"] as? String { serviceParam = sp }
            }
        }

        // 2. Request QR loginUrl + long-polling endpoint.
        var comps = URLComponents(string: "https://account.xiaomi.com/longPolling/loginUrl")!
        comps.queryItems = [
            URLQueryItem(name: "_qrsize", value: "480"),
            URLQueryItem(name: "qs", value: qs),
            URLQueryItem(name: "callback", value: callback),
            URLQueryItem(name: "_hasLogo", value: "false"),
            URLQueryItem(name: "sid", value: "xiaomiio"),
            URLQueryItem(name: "serviceParam", value: serviceParam),
            URLQueryItem(name: "_locale", value: "zh_CN"),
            URLQueryItem(name: "_dc", value: "\(Int(Date().timeIntervalSince1970 * 1000))"),
        ]
        var req = URLRequest(url: comps.url!, timeoutInterval: 15)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw MCPError("Could not start Mijia QR login (HTTP \(status)).")
        }
        let json = try parseXiaomiJSON(data)
        guard let loginURL = json["loginUrl"] as? String, !loginURL.isEmpty,
              let lp = json["lp"] as? String, !lp.isEmpty else {
            let desc = (json["desc"] as? String) ?? "Missing QR login URL."
            throw MCPError("Mijia QR login failed: \(desc)")
        }
        let timeout = (json["timeout"] as? TimeInterval)
            ?? (json["timeout"] as? Int).map(TimeInterval.init)
            ?? 300
        return QRSession(loginURL: loginURL, pollURL: lp, timeout: min(max(timeout, 60), 300))
    }

    static func pollForCredentials(_ session: QRSession) async throws -> MijiaCredentials {
        guard let pollURL = URL(string: session.pollURL) else {
            throw MCPError("Invalid Mijia poll URL.")
        }
        let deadline = Date().addingTimeInterval(session.timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            var req = URLRequest(url: pollURL, timeoutInterval: 45)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await ProxyConfig.urlSession.data(for: req)
            } catch let urlError as URLError where urlError.code == .timedOut {
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 408 || status == 504 { continue }
            guard (200..<300).contains(status) else {
                throw MCPError("Mijia QR polling failed (HTTP \(status)).")
            }
            guard let json = try? parseXiaomiJSON(data) else { continue }
            let code = (json["code"] as? Int) ?? -1
            if code != 0 {
                // 70016 / timeout-like codes mean keep waiting if time remains.
                if code == 70016 || code == 70022 {
                    throw MCPError("QR code expired. Click Connect to try again.")
                }
                continue
            }
            guard let ssecurity = json["ssecurity"] as? String, !ssecurity.isEmpty,
                  let location = json["location"] as? String, !location.isEmpty else {
                throw MCPError("Mijia login response was incomplete.")
            }
            let userId = stringify(json["userId"])
            let nonce = stringify(json["nonce"])
            guard !userId.isEmpty else {
                throw MCPError("Mijia login returned no userId.")
            }
            let cUserId = json["cUserId"] as? String
            let passToken = json["passToken"] as? String
            let serviceToken = try await fetchServiceToken(location: location, nonce: nonce, ssecurity: ssecurity)
            return MijiaCredentials(
                userId: userId,
                cUserId: cUserId,
                ssecurity: ssecurity,
                serviceToken: serviceToken,
                passToken: passToken,
                region: "cn"
            )
        }
        throw MCPError("QR code expired. Click Connect to try again.")
    }

    private static func fetchServiceToken(location: String, nonce: String, ssecurity: String) async throws -> String {
        var finalLocation = location
        if !finalLocation.contains("clientSign="), !nonce.isEmpty {
            let sign = MijiaCrypto.clientSign(nonce: nonce, ssecurity: ssecurity)
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let encoded = sign.addingPercentEncoding(withAllowedCharacters: allowed) ?? sign
            let sep = finalLocation.contains("?") ? "&" : "?"
            finalLocation += "\(sep)clientSign=\(encoded)"
        }
        guard let url = URL(string: finalLocation) else {
            throw MCPError("Invalid Mijia STS URL.")
        }

        let config = URLSessionConfiguration.ephemeral
        let cookieStorage = HTTPCookieStorage()
        config.httpCookieStorage = cookieStorage
        config.httpShouldSetCookies = true
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (_, response) = try await session.data(for: req)

        // Check cookies captured by the ephemeral cookie storage first.
        if let cookies = cookieStorage.cookies {
            if let token = cookies.first(where: { $0.name == "serviceToken" && !$0.value.isEmpty })?.value {
                return token
            }
        }
        // Fallback: parse Set-Cookie directly from the final HTTP response.
        if let http = response as? HTTPURLResponse,
           let fields = http.allHeaderFields as? [String: String],
           let respURL = http.url {
            let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: respURL)
            if let token = parsed.first(where: { $0.name == "serviceToken" && !$0.value.isEmpty })?.value {
                return token
            }
        }
        throw MCPError("Signed in, but Xiaomi did not return a serviceToken.")
    }

    private static func stringify(_ value: Any?) -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    /// Renders a crisp monochrome QR code image for SwiftUI display.
    static func qrImage(from text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator"),
              let data = text.data(using: .utf8) else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Signed RC4 client for Xiaomi's MIoT cloud API (`api.io.mi.com/app/...`).
enum MijiaCloudClient {
    private static let userAgent = "APP/com.xiaomi.mihome APPV/6.0.103 iosPassportSDK/3.9.0 iOS/14.4 miHSTS"

    static func post(_ uri: String, data payload: [String: Any]) async throws -> [String: Any] {
        guard let creds = MijiaCredentialStore.load() else {
            throw MCPError("Mijia is not connected. Scan the QR code in Settings → Connect.")
        }
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let dataJSON = String(data: jsonData, encoding: .utf8) else {
            throw MCPError("Could not encode Mijia request payload.")
        }

        let nonce = MijiaCrypto.generateNonce()
        let signedNonce = try MijiaCrypto.signedNonce(ssecurity: creds.ssecurity, nonce: nonce)
        guard let snKey = Data(base64Encoded: signedNonce) else {
            throw MCPError("Invalid Mijia signed nonce.")
        }

        let rc4Hash = MijiaCrypto.encSignature(
            uri: uri,
            method: "POST",
            signedNonce: signedNonce,
            orderedParams: [("data", dataJSON)]
        )
        let encData = MijiaCrypto.rc4Drop1024(key: snKey, data: Data(dataJSON.utf8)).base64EncodedString()
        let encHash = MijiaCrypto.rc4Drop1024(key: snKey, data: Data(rc4Hash.utf8)).base64EncodedString()
        let signature = MijiaCrypto.encSignature(
            uri: uri,
            method: "POST",
            signedNonce: signedNonce,
            orderedParams: [("data", encData), ("rc4_hash__", encHash)]
        )

        let host = creds.region == "cn" ? "api.io.mi.com" : "\(creds.region).api.io.mi.com"
        guard let url = URL(string: "https://\(host)/app\(uri)") else {
            throw MCPError("Invalid Mijia API URL.")
        }

        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("PROTOCAL-HTTP2", forHTTPHeaderField: "x-xiaomi-protocal-flag-cli")
        req.setValue("ENCRYPT-RC4", forHTTPHeaderField: "MIOT-ENCRYPT-ALGORITHM")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(
            "userId=\(creds.userId); serviceToken=\(creds.serviceToken); yetAnotherServiceToken=\(creds.serviceToken); locale=zh_CN; timezone=GMT+08:00; is_daylight=0; dst_offset=0; channel=MI_APP_STORE",
            forHTTPHeaderField: "Cookie"
        )
        req.httpBody = MijiaCrypto.formEncode([
            ("data", encData),
            ("rc4_hash__", encHash),
            ("signature", signature),
            ("ssecurity", creds.ssecurity),
            ("_nonce", nonce),
        ])

        let (respData, response) = try await ProxyConfig.urlSession.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw MCPError("Mijia session expired (HTTP \(status)). Disconnect and scan the QR code again in Settings.")
        }
        guard (200..<300).contains(status) else {
            throw MCPError("Mijia API failed (HTTP \(status)).")
        }

        let plainData: Data
        if let b64 = String(data: respData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let cipher = Data(base64Encoded: b64) {
            plainData = MijiaCrypto.rc4Drop1024(key: snKey, data: cipher)
        } else {
            plainData = respData
        }

        guard let obj = try JSONSerialization.jsonObject(with: plainData) as? [String: Any] else {
            throw MCPError("Could not decode Mijia API response.")
        }
        if let code = obj["code"] as? Int, code != 0 {
            let msg = (obj["message"] as? String) ?? "error code \(code)"
            if code == -7 || code == -8 || code == 401 {
                throw MCPError("Mijia session expired (\(msg)). Reconnect in Settings.")
            }
            throw MCPError("Mijia API error (\(code)): \(msg)")
        }
        return obj
    }
}

/// Caches public MIoT-Spec definitions from `miot-spec.org` so the model can look up
/// exact `siid` / `piid` / `aiid` values for any Mijia device model.
actor MijiaSpecCache {
    static let shared = MijiaSpecCache()

    private var modelToURN: [String: String]?
    private var specCache: [String: [String: Any]] = [:]

    func resolveURN(for model: String) async throws -> String {
        if model.hasPrefix("urn:miot-spec-v2:") { return model }
        if modelToURN == nil {
            guard let url = URL(string: "https://miot-spec.org/miot-spec-v2/instances?status=all") else {
                throw MCPError("Invalid MIoT spec index URL.")
            }
            let (data, _) = try await ProxyConfig.urlSession.data(for: URLRequest(url: url, timeoutInterval: 25))
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let instances = root["instances"] as? [[String: Any]] else {
                throw MCPError("Could not parse MIoT spec index.")
            }
            var map: [String: (urn: String, version: Int, released: Bool)] = [:]
            for item in instances {
                guard let m = item["model"] as? String,
                      let urn = item["type"] as? String else { continue }
                let version = (item["version"] as? Int) ?? 0
                let released = (item["status"] as? String) == "released"
                if let prev = map[m] {
                    if (released && !prev.released) || (released == prev.released && version >= prev.version) {
                        map[m] = (urn, version, released)
                    }
                } else {
                    map[m] = (urn, version, released)
                }
            }
            modelToURN = map.mapValues(\.urn)
        }
        guard let urn = modelToURN?[model] else {
            throw MCPError("No MIoT spec found for model “\(model)”.")
        }
        return urn
    }

    func spec(for urnOrModel: String) async throws -> [String: Any] {
        let urn = try await resolveURN(for: urnOrModel)
        if let hit = specCache[urn] { return hit }
        var comps = URLComponents(string: "https://miot-spec.org/miot-spec-v2/instance")!
        comps.queryItems = [URLQueryItem(name: "type", value: urn)]
        let (data, response) = try await ProxyConfig.urlSession.data(for: URLRequest(url: comps.url!, timeoutInterval: 20))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPError("Could not fetch MIoT spec for \(urn) (HTTP \(status)).")
        }
        specCache[urn] = obj
        return obj
    }
}

/// Local MCP server exposing Xiaomi / Mijia smart home devices and scenes.
struct MijiaServer: MCPLocalServer {
    var tools: [[String: Any]] {
        [
            [
                "name": "list_homes",
                "description": "Lists the user's Mijia homes and rooms (with home_id, room names, and device IDs in each room).",
                "inputSchema": ["type": "object", "properties": [String: Any]()],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "list_devices",
                "description": "Lists Mijia smart home devices with their did, name, model, online status, room, and spec_type. Optional query filters by name, room, or model.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Optional substring filter matched against device name, room, or model."],
                    ],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "get_device_spec",
                "description": "Fetches the MIoT-Spec services, properties (siid, piid, access, format, value-range/value-list) and actions (siid, aiid) for a device model or spec_type URN. Call this before get_properties, set_properties, or call_action.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "model": ["type": "string", "description": "Device model (e.g. yeelink.light.lamp4) or spec_type URN from list_devices."],
                    ],
                    "required": ["model"],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "get_properties",
                "description": "Reads one or more MIoT device properties. Each item needs did, siid, and piid.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "params": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "did": ["type": "string"],
                                    "siid": ["type": "integer"],
                                    "piid": ["type": "integer"],
                                ],
                                "required": ["did", "siid", "piid"],
                            ],
                        ],
                    ],
                    "required": ["params"],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "set_properties",
                "description": "Sets one or more MIoT device properties (e.g. power on/off, brightness, target temperature). Each item needs did, siid, piid, and value.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "params": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "did": ["type": "string"],
                                    "siid": ["type": "integer"],
                                    "piid": ["type": "integer"],
                                    "value": ["description": "Property value matching the spec format (boolean, integer, number, or string)."],
                                ],
                                "required": ["did", "siid", "piid", "value"],
                            ],
                        ],
                    ],
                    "required": ["params"],
                ],
                "annotations": ["readOnlyHint": false],
            ],
            [
                "name": "call_action",
                "description": "Invokes a MIoT action on a device (e.g. start cleaning, XiaoAi TTS, IR command).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "did": ["type": "string"],
                        "siid": ["type": "integer"],
                        "aiid": ["type": "integer"],
                        "in": ["type": "array", "description": "Optional action input arguments matching the spec."],
                    ],
                    "required": ["did", "siid", "aiid"],
                ],
                "annotations": ["readOnlyHint": false],
            ],
            [
                "name": "list_scenes",
                "description": "Lists Mijia scenes (manual tap-to-run and automations) with their scene_id and name. Optional home_id filters to one home.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "home_id": ["type": "string", "description": "Optional home_id from list_homes. If omitted, lists scenes across all homes."],
                    ],
                ],
                "annotations": ["readOnlyHint": true],
            ],
            [
                "name": "run_scene",
                "description": "Triggers a Mijia scene by scene_id (from list_scenes).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "scene_id": ["type": "string"],
                    ],
                    "required": ["scene_id"],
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
            return try await listDevices(query: arguments["query"] as? String)
        case "get_device_spec":
            guard let model = arguments["model"] as? String, !model.isEmpty else {
                throw MCPError("Missing required parameter: model.")
            }
            return try await getDeviceSpec(model: model)
        case "get_properties":
            guard let params = arguments["params"] as? [[String: Any]], !params.isEmpty else {
                throw MCPError("Missing required parameter: params.")
            }
            return try await getProperties(params: params)
        case "set_properties":
            guard let params = arguments["params"] as? [[String: Any]], !params.isEmpty else {
                throw MCPError("Missing required parameter: params.")
            }
            return try await setProperties(params: params)
        case "call_action":
            guard let did = arguments["did"] as? String,
                  let siid = (arguments["siid"] as? NSNumber)?.intValue,
                  let aiid = (arguments["aiid"] as? NSNumber)?.intValue else {
                throw MCPError("Missing required parameters: did, siid, aiid.")
            }
            let input = (arguments["in"] as? [Any]) ?? []
            return try await callAction(did: did, siid: siid, aiid: aiid, input: input)
        case "list_scenes":
            return try await listScenes(homeID: arguments["home_id"] as? String)
        case "run_scene":
            guard let sceneID = arguments["scene_id"] as? String, !sceneID.isEmpty else {
                throw MCPError("Missing required parameter: scene_id.")
            }
            return try await runScene(sceneID: sceneID)
        default:
            throw MCPError("Unknown Mijia tool: \(name)")
        }
    }

    // MARK: - Tool implementations

    private func fetchHomesRaw() async throws -> [[String: Any]] {
        let resp = try await MijiaCloudClient.post("/v2/homeroom/gethome", data: [
            "fg": true,
            "fetch_share": true,
            "fetch_share_dev": true,
            "limit": 300,
            "app_ver": 7,
        ])
        let result = resp["result"] as? [String: Any]
        return (result?["homelist"] as? [[String: Any]]) ?? []
    }

    private func listHomes() async throws -> String {
        let homes = try await fetchHomesRaw()
        if homes.isEmpty { return "No Mijia homes found." }
        let compact: [[String: Any]] = homes.map { h in
            let rooms = (h["roomlist"] as? [[String: Any]] ?? []).map { r in
                [
                    "room_id": r["id"] ?? "",
                    "name": r["name"] ?? "",
                    "dids": r["dids"] ?? [],
                ] as [String: Any]
            }
            return [
                "home_id": h["id"] ?? "",
                "name": h["name"] ?? "",
                "rooms": rooms,
            ]
        }
        return prettyJSON(compact)
    }

    private func listDevices(query: String?) async throws -> String {
        async let homesTask = try? fetchHomesRaw()
        let resp = try await MijiaCloudClient.post("/home/device_list", data: [
            "getVirtualModel": false,
            "getHuamiDevices": 0,
        ])
        let homes = (await homesTask) ?? []
        var didToLocation: [String: (home: String, room: String)] = [:]
        for h in homes {
            let homeName = (h["name"] as? String) ?? ""
            for r in (h["roomlist"] as? [[String: Any]] ?? []) {
                let roomName = (r["name"] as? String) ?? ""
                for did in (r["dids"] as? [String] ?? []) {
                    didToLocation[did] = (homeName, roomName)
                }
            }
        }

        let result = resp["result"] as? [String: Any]
        let list = (result?["list"] as? [[String: Any]]) ?? []
        let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var devices: [[String: Any]] = []
        for d in list {
            let did = (d["did"] as? String) ?? ""
            let name = (d["name"] as? String) ?? ""
            let model = (d["model"] as? String) ?? ""
            let loc = didToLocation[did]
            if let filter, !filter.isEmpty {
                let hay = "\(name) \(model) \(loc?.room ?? "") \(loc?.home ?? "")".lowercased()
                if !hay.contains(filter) { continue }
            }
            var entry: [String: Any] = [
                "did": did,
                "name": name,
                "model": model,
                "isOnline": (d["isOnline"] as? Bool) ?? false,
            ]
            if let loc {
                if !loc.home.isEmpty { entry["home"] = loc.home }
                if !loc.room.isEmpty { entry["room"] = loc.room }
            }
            if let specType = d["spec_type"] as? String, !specType.isEmpty {
                entry["spec_type"] = specType
            }
            devices.append(entry)
        }
        if devices.isEmpty {
            return filter?.isEmpty == false ? "No Mijia devices matched “\(query ?? "")”." : "No Mijia devices found."
        }
        if filter?.isEmpty ?? true {
            ConnectorReach.save("mijia", devices.map { d in
                let room = (d["room"] as? String).map { " in \($0)" } ?? ""
                return "\(d["name"] as? String ?? "")\(room)"
            }.joined(separator: "; "))
        }
        return prettyJSON(devices)
    }

    private func getDeviceSpec(model: String) async throws -> String {
        let raw = try await MijiaSpecCache.shared.spec(for: model)
        let services = (raw["services"] as? [[String: Any]] ?? []).map { svc -> [String: Any] in
            let props = (svc["properties"] as? [[String: Any]] ?? []).map { p -> [String: Any] in
                var entry: [String: Any] = [
                    "piid": p["iid"] ?? 0,
                    "description": p["description"] ?? "",
                    "format": p["format"] ?? "",
                    "access": p["access"] ?? [],
                ]
                if let unit = p["unit"] as? String, unit != "none" { entry["unit"] = unit }
                if let range = p["value-range"] { entry["value-range"] = range }
                if let list = p["value-list"] { entry["value-list"] = list }
                return entry
            }
            let actions = (svc["actions"] as? [[String: Any]] ?? []).map { a -> [String: Any] in
                [
                    "aiid": a["iid"] ?? 0,
                    "description": a["description"] ?? "",
                    "in": a["in"] ?? [],
                ] as [String: Any]
            }
            var s: [String: Any] = [
                "siid": svc["iid"] ?? 0,
                "description": svc["description"] ?? "",
            ]
            if !props.isEmpty { s["properties"] = props }
            if !actions.isEmpty { s["actions"] = actions }
            return s
        }
        return prettyJSON([
            "type": raw["type"] ?? model,
            "description": raw["description"] ?? "",
            "services": services,
        ])
    }

    private func getProperties(params: [[String: Any]]) async throws -> String {
        let resp = try await MijiaCloudClient.post("/miotspec/prop/get", data: ["params": params])
        return prettyJSON(resp["result"] ?? resp)
    }

    private func setProperties(params: [[String: Any]]) async throws -> String {
        let resp = try await MijiaCloudClient.post("/miotspec/prop/set", data: ["params": params])
        return prettyJSON(resp["result"] ?? resp)
    }

    private func callAction(did: String, siid: Int, aiid: Int, input: [Any]) async throws -> String {
        let resp = try await MijiaCloudClient.post("/miotspec/action", data: [
            "params": [
                "did": did,
                "siid": siid,
                "aiid": aiid,
                "in": input,
            ] as [String: Any],
        ])
        return prettyJSON(resp["result"] ?? resp)
    }

    private func listScenes(homeID: String?) async throws -> String {
        var homeIDs: [String] = []
        if let homeID, !homeID.isEmpty {
            homeIDs = [homeID]
        } else {
            let homes = try await fetchHomesRaw()
            homeIDs = homes.compactMap { ($0["id"] as? String) ?? ($0["id"] as? NSNumber)?.stringValue }
        }
        var allScenes: [[String: Any]] = []
        for hid in homeIDs {
            if let resp = try? await MijiaCloudClient.post(
                "/appgateway/miot/appsceneservice/AppSceneService/GetSceneList",
                data: ["home_id": hid]
            ),
               let result = resp["result"] as? [String: Any],
               let list = result["scene_info_list"] as? [[String: Any]] {
                for s in list {
                    allScenes.append([
                        "scene_id": s["scene_id"] ?? "",
                        "name": s["name"] ?? "",
                        "home_id": hid,
                        "enable": s["enable"] ?? true,
                    ])
                }
            }
        }
        if allScenes.isEmpty { return "No Mijia scenes found." }
        return prettyJSON(allScenes)
    }

    private func runScene(sceneID: String) async throws -> String {
        let resp = try await MijiaCloudClient.post(
            "/appgateway/miot/appsceneservice/AppSceneService/RunScene",
            data: ["scene_id": sceneID, "trigger_key": "user.click"]
        )
        return prettyJSON(resp["result"] ?? ["ok": true])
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
