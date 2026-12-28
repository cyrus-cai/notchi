import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import IOKit.pwr_mgt
import SwiftUI

/// Notchi over Feishu / Lark via pure-Swift WebSocket long connection (PBBP2)
/// and one-click QR bot registration (`accounts.feishu.cn/oauth/v1/app/registration`),
/// with manual App ID + App Secret fallback.
///
/// Zero external servers and zero sidecar processes: Notchi connects directly to
/// Feishu's persistent WebSocket endpoint, acknowledges events within 3 seconds,
/// answers the paired owner's messages using `NotchModel`, and keeps the chat in
/// sync with the main thread via `ChannelLedger`.
@MainActor
final class FeishuBridge: ObservableObject {
    static let shared = FeishuBridge()

    enum Domain: String, CaseIterable, Identifiable {
        case feishu
        case lark

        var id: String { rawValue }

        var apiBase: String {
            switch self {
            case .feishu: return "https://open.feishu.cn"
            case .lark: return "https://open.larksuite.com"
            }
        }

        var accountsBase: String {
            switch self {
            case .feishu: return "https://accounts.feishu.cn"
            case .lark: return "https://accounts.larksuite.com"
            }
        }

        var consoleURL: URL {
            switch self {
            case .feishu: return URL(string: "https://open.feishu.cn/app")!
            case .lark: return URL(string: "https://open.larksuite.com/app")!
            }
        }

        var appSchemeURL: URL {
            switch self {
            case .feishu: return URL(string: "feishu://")!
            case .lark: return URL(string: "lark://")!
            }
        }
    }

    enum State: Equatable {
        case off
        /// Verifying credentials or requesting a QR registration session.
        case checking
        /// Waiting for the user to scan the QR code in Feishu / Lark to auto-create the bot.
        case qrLinking(uri: String)
        /// Credentials valid and WS connected; waiting for the owner's first DM to bind.
        case pairing(bot: String)
        /// Connected and listening for messages over WebSocket.
        case connected(bot: String, owner: String)
        /// Paused by the user; credentials and owner are kept for one-click reconnect.
        case paused(bot: String, owner: String)
        /// Setup or credential verification failed.
        case failed(String)
    }

    @Published private(set) var state: State = .off
    @Published private(set) var lastQRURI: String?
    @Published var domain: Domain {
        didSet {
            UserDefaults.standard.set(domain.rawValue, forKey: Self.domainKey) // internal-state: feishu bridge state
        }
    }
    /// True while Settings shows setup / QR linking so the panel stays open.
    var holdsPanel = false

    weak var model: NotchModel?

    // MARK: - Persistence Keys

    private static let domainKey = "FeishuDomain"
    private static let appIDKey = "aux_key.feishu.appID"
    private static let appSecretKey = "aux_key.feishu.appSecret"
    private static let botNameKey = "FeishuBotName"
    private static let ownerOpenIDKey = "FeishuOwnerOpenID"
    private static let ownerChatIDKey = "FeishuOwnerChatID"
    private static let ownerNameKey = "FeishuOwnerName"
    private static let pausedKey = "FeishuPaused"
    private static let threadKey = "FeishuCurrentThread"
    private static let messagesKey = "FeishuThreadByMessage"
    private static let seenMessagesKey = "FeishuSeenMessageIDs"
    private static let messagesCap = 500
    private static let pairingWindow: TimeInterval = 10 * 60
    private static let burstWait: UInt64 = 1_200_000_000
    private static let messageLimit = 3500

    /// Minimal permission JSON users can paste into Feishu Console when using manual setup.
    static let permissionsJSON = """
    {
      "scopes": {
        "tenant": [
          "im:message",
          "im:message:readonly",
          "im:message:send_as_bot",
          "im:resource",
          "im:chat:read"
        ]
      }
    }
    """

    // MARK: - Stored Credentials & Owner

    private var appID: String {
        get { UserDefaults.standard.string(forKey: Self.appIDKey) ?? "" } // internal-state: feishu bridge state
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.appIDKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.set(newValue, forKey: Self.appIDKey) } // internal-state: feishu bridge state
        }
    }

    private var appSecret: String {
        get { UserDefaults.standard.string(forKey: Self.appSecretKey) ?? "" } // internal-state: feishu bridge state
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.appSecretKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.set(newValue, forKey: Self.appSecretKey) } // internal-state: feishu bridge state
        }
    }

    private var botName: String {
        get { UserDefaults.standard.string(forKey: Self.botNameKey) ?? "Notchi" } // internal-state: feishu bridge state
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.botNameKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.set(newValue, forKey: Self.botNameKey) } // internal-state: feishu bridge state
        }
    }

    private var ownerOpenID: String? {
        get { UserDefaults.standard.string(forKey: Self.ownerOpenIDKey) } // internal-state: feishu bridge state
        set {
            if let newValue, !newValue.isEmpty { UserDefaults.standard.set(newValue, forKey: Self.ownerOpenIDKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.removeObject(forKey: Self.ownerOpenIDKey) } // internal-state: feishu bridge state
        }
    }

    private var ownerChatID: String? {
        get { UserDefaults.standard.string(forKey: Self.ownerChatIDKey) } // internal-state: feishu bridge state
        set {
            if let newValue, !newValue.isEmpty { UserDefaults.standard.set(newValue, forKey: Self.ownerChatIDKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.removeObject(forKey: Self.ownerChatIDKey) } // internal-state: feishu bridge state
        }
    }

    private var ownerName: String {
        get { UserDefaults.standard.string(forKey: Self.ownerNameKey) ?? "" } // internal-state: feishu bridge state
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.ownerNameKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.set(newValue, forKey: Self.ownerNameKey) } // internal-state: feishu bridge state
        }
    }

    private var paused: Bool {
        get { UserDefaults.standard.bool(forKey: Self.pausedKey) } // internal-state: feishu bridge state
        set { UserDefaults.standard.set(newValue, forKey: Self.pausedKey) } // internal-state: feishu bridge state
    }

    private var currentThread: UUID? {
        get { UserDefaults.standard.string(forKey: Self.threadKey).flatMap(UUID.init) } // internal-state: feishu bridge state
        set {
            if let newValue { UserDefaults.standard.set(newValue.uuidString, forKey: Self.threadKey) } // internal-state: feishu bridge state
            else { UserDefaults.standard.removeObject(forKey: Self.threadKey) } // internal-state: feishu bridge state
        }
    }

    private var threadByMessage: [String: UUID] = [:]
    private var messageOrder: [String] = []

    // MARK: - Runtime State

    private var qrTask: Task<Void, Never>?
    private var wsTask: Task<Void, Never>? {
        didSet {
            wsAwake = wsTask == nil ? nil : Awake(.listening)
            TelegramBridge.shared.applyLidSleep()
        }
    }
    var isPaired: Bool {
        !appID.isEmpty && !appSecret.isEmpty && ownerOpenID != nil
    }
    /// The connection that receives messages is up.
    var isListening: Bool { wsTask != nil && isPaired }

    /// The owner was just paired: the lid setting covers this channel from now on.
    private func coverLidAfterPairing() {
        Task {
            await TelegramBridge.shared.installLidRuleAfterPairing()
            TelegramBridge.shared.applyLidSleep()
        }
    }

    #if DEBUG
    /// Pairs and listens without a connection, or stops.
    func checkListen(paired: Bool, listening: Bool, justPaired: Bool = false) {
        appID = paired ? "sample" : ""
        appSecret = paired ? "sample" : ""
        ownerOpenID = paired ? "sample" : nil
        wsTask = listening ? Task {} : nil
        if justPaired { coverLidAfterPairing() }
    }
    #endif
    private var activeSocket: URLSessionWebSocketTask?
    private var pingTask: Task<Void, Never>?
    private var wsAwake: Awake?
    private var pairingUntil: Date?

    private var cachedToken: String?
    private var cachedTokenExpiry: Date = .distantPast

    private var seenEventIDs: Set<String> = []
    private var seenEventOrder: [String] = []
    private var seenMessageIDs: Set<String> = []
    private var seenMessageOrder: [String] = []
    private var chunkBuffers: [String: [Int: Data]] = [:]

    private struct IncomingMessage {
        let messageID: String
        let chatID: String
        let senderOpenID: String
        let parentID: String?
        /// The text of the message this one replies to.
        let quote: String?
        let text: String
        let images: [NSImage]
    }

    private var pendingBatches: [String: [IncomingMessage]] = [:]
    private var batchFlushTasks: [String: Task<Void, Never>] = [:]
    private var chains: [String: Task<Void, Never>] = [:]
    private var steered: [UUID: [Int: [IncomingMessage]]] = [:]
    /// Threads whose running round answers a Feishu message. Only such a round
    /// takes in more text; one started on the Mac sends no reply here.
    private var answering: Set<UUID> = []
    /// Batches that wait for their turn, by lane.
    private var waiting: [String: Int] = [:]
    /// Events are taken in one after another: a picture is downloaded first,
    /// and the text sent after it used to overtake it.
    private var intake: Task<Void, Never>?
    private var steerCounter = 0

    private let ledger = ChannelLedger(key: "feishu.channelLedger")

    private init() {
        let savedDomain = UserDefaults.standard.string(forKey: Self.domainKey) // internal-state: feishu bridge state
            .flatMap(Domain.init(rawValue:)) ?? .feishu
        self.domain = savedDomain
        loadMessageMap()
        loadSeenMessageIDs()
    }

    // MARK: - Logging

    nonisolated static func log(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("feishu.log")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 512 * 1024,
           let existing = try? Data(contentsOf: url), existing.count > 256 * 1024 {
            let tail = existing.suffix(256 * 1024)
            let trimmed: Data
            if let nl = tail.firstIndex(of: 0x0A) {
                trimmed = Data(tail[tail.index(after: nl)...])
            } else {
                trimmed = Data(tail)
            }
            try? trimmed.write(to: url, options: .atomic)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !appID.isEmpty, !appSecret.isEmpty else {
            state = .off
            return
        }
        if paused, let owner = ownerOpenID {
            state = .paused(bot: botName, owner: ownerDisplayName(owner))
            return
        }
        if let owner = ownerOpenID {
            state = .connected(bot: botName, owner: ownerDisplayName(owner))
            startWebSocket()
        } else {
            pairingUntil = Date().addingTimeInterval(Self.pairingWindow)
            state = .pairing(bot: botName)
            startWebSocket()
        }
    }

    func stop() {
        qrTask?.cancel()
        qrTask = nil
        stopWebSocket()
    }

    func disconnect() {
        qrTask?.cancel()
        qrTask = nil
        stopWebSocket()
        paused = true
        if let owner = ownerOpenID {
            state = .paused(bot: botName, owner: ownerDisplayName(owner))
        } else {
            state = .off
        }
    }

    func reconnect() {
        guard !appID.isEmpty, !appSecret.isEmpty else {
            state = .off
            return
        }
        paused = false
        if let owner = ownerOpenID {
            state = .connected(bot: botName, owner: ownerDisplayName(owner))
            startWebSocket()
        } else {
            pairingUntil = Date().addingTimeInterval(Self.pairingWindow)
            state = .pairing(bot: botName)
            startWebSocket()
        }
    }

    func forget(notify: Bool = false) {
        let farewell: (domain: Domain, appID: String, appSecret: String, token: String?, chatID: String?, openID: String?)? =
            (notify && !appID.isEmpty && !appSecret.isEmpty && (ownerChatID != nil || ownerOpenID != nil))
            ? (domain, appID, appSecret, (Date() < cachedTokenExpiry ? cachedToken : nil), ownerChatID, ownerOpenID)
            : nil

        qrTask?.cancel()
        qrTask = nil
        stopWebSocket()
        appID = ""
        appSecret = ""
        botName = ""
        ownerOpenID = nil
        ownerChatID = nil
        ownerName = ""
        paused = false
        currentThread = nil
        cachedToken = nil
        cachedTokenExpiry = .distantPast
        threadByMessage.removeAll()
        messageOrder.removeAll()
        seenEventIDs.removeAll()
        seenEventOrder.removeAll()
        seenMessageIDs.removeAll()
        seenMessageOrder.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.messagesKey) // internal-state: feishu bridge state
        UserDefaults.standard.removeObject(forKey: Self.seenMessagesKey) // internal-state: feishu bridge state
        ledger.reset()
        lastQRURI = nil
        state = .off

        if let farewell {
            let notice = L("feishu.removedNotice")
            Task {
                await Self.sendFarewell(
                    text: notice,
                    domain: farewell.domain,
                    appID: farewell.appID,
                    appSecret: farewell.appSecret,
                    cachedToken: farewell.token,
                    chatID: farewell.chatID,
                    openID: farewell.openID
                )
            }
        }
    }

    private nonisolated static func sendFarewell(
        text: String,
        domain: Domain,
        appID: String,
        appSecret: String,
        cachedToken: String?,
        chatID: String?,
        openID: String?
    ) async {
        let token: String?
        if let cachedToken, !cachedToken.isEmpty {
            token = cachedToken
        } else if let url = URL(string: "\(domain.apiBase)/open-apis/auth/v3/tenant_access_token/internal") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["app_id": appID, "app_secret": appSecret])
            if let (data, _) = try? await RequestAudit.shared.data(for: req, as: .feishuStatus),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["code"] as? Int) == 0 {
                token = json["tenant_access_token"] as? String
            } else {
                token = nil
            }
        } else {
            token = nil
        }

        guard let token, !token.isEmpty else { return }
        let receiveIDType: String
        let receiveID: String
        if let chatID, !chatID.isEmpty {
            receiveIDType = "chat_id"
            receiveID = chatID
        } else if let openID, !openID.isEmpty {
            receiveIDType = "open_id"
            receiveID = openID
        } else {
            return
        }

        guard let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages?receive_id_type=\(receiveIDType)"),
              let contentData = try? JSONSerialization.data(withJSONObject: ["text": text]),
              let contentString = String(data: contentData, encoding: .utf8) else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "receive_id": receiveID,
            "msg_type": "text",
            "content": contentString
        ])
        _ = try? await RequestAudit.shared.data(for: req, as: .feishuSend)
    }

    func reloadForProxyChange() {
        guard wsTask != nil else { return }
        stopWebSocket()
        startWebSocket()
    }

    func openFeishuApp() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: domain == .feishu ? "com.electron.lark" : "com.electron.lark.iron") {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        } else {
            NSWorkspace.shared.open(domain.appSchemeURL)
        }
    }

    // MARK: - One-Click QR Registration (RFC 8628 Device Flow)

    func startQRRegistration() {
        qrTask?.cancel()
        stopWebSocket()
        paused = false
        state = .checking

        let activeDomain = domain
        qrTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.initRegistration(domain: activeDomain)
                let begin = try await self.beginRegistration(domain: activeDomain)
                guard !Task.isCancelled else { return }
                self.lastQRURI = begin.uri
                self.state = .qrLinking(uri: begin.uri)
                Self.log("qr registration started (domain=\(activeDomain.rawValue), expires=\(begin.expiresIn)s)")

                let deadline = Date().addingTimeInterval(TimeInterval(begin.expiresIn))
                var interval = max(2, begin.interval)
                var pollDomain = activeDomain
                var domainSwitched = false

                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                    guard !Task.isCancelled else { return }

                    switch await self.pollRegistration(domain: pollDomain, deviceCode: begin.deviceCode) {
                    case .pending:
                        continue
                    case .switchDomain(let nextDomain):
                        if !domainSwitched && nextDomain != pollDomain {
                            pollDomain = nextDomain
                            domainSwitched = true
                            self.domain = nextDomain
                            Self.log("qr poll switched domain to \(nextDomain.rawValue)")
                        }
                        continue
                    case .slowDown:
                        interval = min(interval + 5, 60)
                        continue
                    case .completed(let clientID, let clientSecret, let openID):
                        Self.log("qr registration completed (app_id=\(clientID.prefix(10))..., domain=\(pollDomain.rawValue))")
                        if self.domain != pollDomain { self.domain = pollDomain }
                        await self.finishSetup(appID: clientID, appSecret: clientSecret, presetOpenID: openID)
                        return
                    case .failed(let message):
                        Self.log("qr registration failed: \(message)")
                        self.state = .failed(message)
                        return
                    }
                }
                if !Task.isCancelled {
                    self.state = .failed(L("feishu.qrExpired"))
                }
            } catch {
                guard !Task.isCancelled else { return }
                Self.log("qr begin error: \(error.localizedDescription)")
                self.state = .failed(L("feishu.qrUnavailable"))
            }
        }
    }

    private struct RegistrationBegin {
        let deviceCode: String
        let uri: String
        let interval: Int
        let expiresIn: Int
    }

    private enum RegistrationPoll {
        case pending
        case switchDomain(Domain)
        case slowDown
        case completed(clientID: String, clientSecret: String, openID: String?)
        case failed(String)
    }

    private func initRegistration(domain: Domain) async throws {
        guard let url = URL(string: "\(domain.accountsBase)/oauth/v1/app/registration") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([("action", "init")])

        let (data, response) = try await RequestAudit.shared.data(for: request, as: .feishuStatus)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let methods = json["supported_auth_methods"] as? [String],
              methods.contains("client_secret") else {
            throw URLError(.badServerResponse)
        }
    }

    private func beginRegistration(domain: Domain) async throws -> RegistrationBegin {
        guard let url = URL(string: "\(domain.accountsBase)/oauth/v1/app/registration") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([
            ("action", "begin"),
            ("archetype", "PersonalAgent"),
            ("auth_method", "client_secret"),
            ("request_user_info", "open_id")
        ])

        let (data, response) = try await RequestAudit.shared.data(for: request, as: .feishuStatus)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deviceCode = json["device_code"] as? String,
              let rawURI = (json["verification_uri_complete"] as? String) ?? (json["verification_uri"] as? String),
              !deviceCode.isEmpty, !rawURI.isEmpty else {
            throw URLError(.badServerResponse)
        }

        // Feishu's /page/launcher requires onboarding origin & template params
        // (`from=oc_onboard&tp=ob_cli_app`), otherwise the mobile page fails with "创建失败".
        let finalURI: String
        if var comps = URLComponents(string: rawURI) {
            var items = comps.queryItems ?? []
            items.removeAll { $0.name == "from" || $0.name == "tp" }
            items.append(URLQueryItem(name: "from", value: "oc_onboard"))
            items.append(URLQueryItem(name: "tp", value: "ob_cli_app"))
            comps.queryItems = items
            finalURI = comps.string ?? rawURI
        } else {
            finalURI = rawURI
        }

        let interval = (json["interval"] as? Int) ?? 5
        let expiresIn = (json["expire_in"] as? Int) ?? (json["expires_in"] as? Int) ?? 600
        return RegistrationBegin(deviceCode: deviceCode, uri: finalURI, interval: interval, expiresIn: expiresIn)
    }

    private func pollRegistration(domain: Domain, deviceCode: String) async -> RegistrationPoll {
        guard let url = URL(string: "\(domain.accountsBase)/oauth/v1/app/registration") else {
            return .failed(L("feishu.qrUnavailable"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([
            ("action", "poll"),
            ("device_code", deviceCode),
            ("tp", "ob_cli_app")
        ])

        guard let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuStatus),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .pending
        }

        let userInfo = json["user_info"] as? [String: Any]
        if let brandStr = userInfo?["tenant_brand"] as? String,
           let actualDomain = Domain(rawValue: brandStr),
           actualDomain != domain {
            return .switchDomain(actualDomain)
        }

        if let clientID = (json["client_id"] as? String) ?? (json["app_id"] as? String),
           let clientSecret = (json["client_secret"] as? String) ?? (json["app_secret"] as? String),
           !clientID.isEmpty, !clientSecret.isEmpty {
            let openID = (userInfo?["open_id"] as? String) ?? (json["open_id"] as? String)
            return .completed(clientID: clientID, clientSecret: clientSecret, openID: openID)
        }

        let err = (json["error"] as? String) ?? ""
        switch err {
        case "authorization_pending", "":
            return .pending
        case "slow_down":
            return .slowDown
        case "access_denied":
            return .failed(L("feishu.qrDenied"))
        case "expired_token", "invalid_grant":
            return .failed(L("feishu.qrExpired"))
        default:
            let desc = (json["error_description"] as? String) ?? err
            return .failed(desc.isEmpty ? L("feishu.qrUnavailable") : desc)
        }
    }

    // MARK: - Manual Credentials Connection

    func connect(appID rawID: String, appSecret rawSecret: String) async {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !secret.isEmpty else {
            state = .failed(L("feishu.invalidCredentials"))
            return
        }
        qrTask?.cancel()
        qrTask = nil
        stopWebSocket()
        paused = false
        state = .checking
        await finishSetup(appID: id, appSecret: secret, presetOpenID: nil)
    }

    private func finishSetup(appID id: String, appSecret secret: String, presetOpenID: String?) async {
        self.appID = id
        self.appSecret = secret
        self.cachedToken = nil
        self.cachedTokenExpiry = .distantPast

        guard let token = await fetchTenantAccessToken(forceRefresh: true) else {
            self.appID = ""
            self.appSecret = ""
            self.state = .failed(L("feishu.invalidCredentials"))
            return
        }

        let resolvedBotName = await fetchBotName(token: token) ?? "Feishu Bot"
        self.botName = resolvedBotName

        var resolvedOpenID = presetOpenID
        if resolvedOpenID == nil || resolvedOpenID?.isEmpty == true {
            resolvedOpenID = await fetchAppOwnerOpenID(appID: id, token: token)
        }

        if let resolvedOpenID, !resolvedOpenID.isEmpty {
            self.ownerOpenID = resolvedOpenID
            self.ownerName = ""
            self.state = .connected(bot: resolvedBotName, owner: ownerDisplayName(resolvedOpenID))
            startWebSocket()
            coverLidAfterPairing()
            return
        }

        if let existingOwner = self.ownerOpenID, !existingOwner.isEmpty {
            self.state = .connected(bot: resolvedBotName, owner: ownerDisplayName(existingOwner))
            startWebSocket()
            coverLidAfterPairing()
        } else {
            self.pairingUntil = Date().addingTimeInterval(Self.pairingWindow)
            self.state = .pairing(bot: resolvedBotName)
            startWebSocket()
        }
    }

    // MARK: - WebSocket Long Connection (PBBP2)

    private func startWebSocket() {
        stopWebSocket()
        guard !appID.isEmpty, !appSecret.isEmpty else { return }

        wsTask = Task { [weak self] in
            guard let self else { return }
            var backoff: UInt64 = 2
            while !Task.isCancelled {
                do {
                    let endpoint = try await self.fetchWSEndpoint()
                    backoff = 2
                    try await self.runWebSocketLoop(endpoint: endpoint)
                } catch is CancellationError {
                    break
                } catch {
                    Self.log("ws error: \(error.localizedDescription), reconnecting in \(backoff)s")
                }
                guard !Task.isCancelled else { break }
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 30)
            }
        }
    }

    private func stopWebSocket() {
        pingTask?.cancel()
        pingTask = nil
        activeSocket?.cancel(with: .normalClosure, reason: nil)
        activeSocket = nil
        wsTask?.cancel()
        wsTask = nil
    }

    private struct WSEndpoint {
        let url: URL
        let serviceID: Int32
        let pingInterval: Int
    }

    private func fetchWSEndpoint() async throws -> WSEndpoint {
        guard let url = URL(string: "\(domain.apiBase)/callback/ws/endpoint") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("zh", forHTTPHeaderField: "locale")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "AppID": appID,
            "AppSecret": appSecret
        ])

        let (data, response) = try await RequestAudit.shared.data(for: request, as: .feishuReceive)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let body = json["data"] as? [String: Any],
              let wsURLString = body["URL"] as? String,
              let wsURL = URL(string: wsURLString) else {
            throw URLError(.badServerResponse)
        }

        let comps = URLComponents(url: wsURL, resolvingAgainstBaseURL: false)
        let serviceID = comps?.queryItems?.first(where: { $0.name == "service_id" })?.value.flatMap(Int32.init) ?? 0
        let cfg = body["ClientConfig"] as? [String: Any]
        let pingInterval = (cfg?["PingInterval"] as? Int) ?? 120
        return WSEndpoint(url: wsURL, serviceID: serviceID, pingInterval: max(15, pingInterval))
    }

    private func runWebSocketLoop(endpoint: WSEndpoint) async throws {
        let socket = ProxyConfig.urlSession.webSocketTask(with: endpoint.url)
        activeSocket = socket
        socket.resume()
        Self.log("ws connected (service_id=\(endpoint.serviceID), ping=\(endpoint.pingInterval)s)")

        var currentPingInterval = endpoint.pingInterval
        pingTask?.cancel()
        pingTask = Task { [weak self, weak socket] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(currentPingInterval) * 1_000_000_000)
                guard !Task.isCancelled, let socket else { break }
                let ping = FeishuPBBP2.Frame(
                    seqID: 0,
                    logID: 0,
                    service: endpoint.serviceID,
                    method: 0,
                    headers: [.init(key: "type", value: "ping")],
                    payloadEncoding: "",
                    payloadType: "",
                    payload: Data(),
                    logIDNew: ""
                )
                do {
                    try await socket.send(.data(ping.encode()))
                } catch {
                    self?.activeSocket?.cancel(with: .goingAway, reason: nil)
                    break
                }
            }
        }

        defer {
            pingTask?.cancel()
            pingTask = nil
            socket.cancel(with: .normalClosure, reason: nil)
            if activeSocket === socket { activeSocket = nil }
        }

        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                RequestAudit.shared.record(.feishuReceive, host: endpoint.url.host, at: Date(), response: socket.response,
                                           error: error, cancelled: Task.isCancelled)
                throw error
            }
            if case .data(let raw) = message {
                RequestAudit.shared.record(.feishuReceive, host: endpoint.url.host, at: Date(),
                                           response: socket.response, received: raw.count)
            }
            switch message {
            case .data(let raw):
                guard let frame = FeishuPBBP2.Frame.decode(from: raw) else { continue }
                if frame.method == 0 {
                    if frame.headerValue("type") == "pong", !frame.payload.isEmpty,
                       let cfg = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                       let nextPing = cfg["PingInterval"] as? Int, nextPing >= 15 {
                        currentPingInterval = nextPing
                    }
                } else if frame.method == 1 {
                    if let assembled = assemblePayload(frame: frame) {
                        // Match official larkws Go SDK (`NewResponseByCode(200)`):
                        // `data` is `[]byte` (null or base64), NEVER `"{}"` (invalid base64 causes Feishu to reject ACK and retry).
                        let ackPayload = Data(#"{"code":200,"headers":null,"data":null}"#.utf8)
                        var ackHeaders = frame.headers
                        ackHeaders.append(.init(key: "biz_rt", value: "0"))
                        let ack = FeishuPBBP2.Frame(
                            seqID: frame.seqID,
                            logID: frame.logID,
                            service: frame.service,
                            method: frame.method,
                            headers: ackHeaders,
                            payloadEncoding: frame.payloadEncoding,
                            payloadType: frame.payloadType,
                            payload: ackPayload,
                            logIDNew: frame.logIDNew
                        )
                        Task { try? await socket.send(.data(ack.encode())) }

                        let type = frame.headerValue("type") ?? "event"
                        if type == "event" {
                            let previous = intake
                            intake = Task { [weak self] in
                                await previous?.value
                                await self?.handleEventPayload(assembled)
                            }
                        }
                    }
                }
            case .string:
                break
            @unknown default:
                break
            }
        }
    }

    private func assemblePayload(frame: FeishuPBBP2.Frame) -> Data? {
        let sum = frame.headerValue("sum").flatMap(Int.init) ?? 1
        let seq = frame.headerValue("seq").flatMap(Int.init) ?? 0
        if sum <= 1 { return frame.payload }
        guard let msgID = frame.headerValue("message_id"), !msgID.isEmpty else {
            return frame.payload
        }
        var parts = chunkBuffers[msgID] ?? [:]
        parts[seq] = frame.payload
        if parts.count < sum {
            chunkBuffers[msgID] = parts
            return nil
        }
        chunkBuffers.removeValue(forKey: msgID)
        var combined = Data()
        for i in 0..<sum {
            if let chunk = parts[i] { combined.append(chunk) }
        }
        return combined
    }

    // MARK: - Event Handling

    private func handleEventPayload(_ data: Data) async {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = json["header"] as? [String: Any],
              let eventType = header["event_type"] as? String else { return }

        if let eventID = header["event_id"] as? String, !eventID.isEmpty {
            if seenEventIDs.contains(eventID) { return }
            seenEventIDs.insert(eventID)
            seenEventOrder.append(eventID)
            if seenEventOrder.count > 500 {
                let oldest = seenEventOrder.removeFirst()
                seenEventIDs.remove(oldest)
            }
        }

        guard eventType == "im.message.receive_v1",
              let event = json["event"] as? [String: Any],
              let sender = event["sender"] as? [String: Any],
              let message = event["message"] as? [String: Any] else { return }

        // Ignore messages sent by bots/apps to avoid echo loops.
        if (sender["sender_type"] as? String) == "app" { return }

        let senderID = sender["sender_id"] as? [String: Any]
        guard let openID = senderID?["open_id"] as? String, !openID.isEmpty,
              let chatID = message["chat_id"] as? String, !chatID.isEmpty,
              let messageID = message["message_id"] as? String, !messageID.isEmpty else { return }

        // Deduplicate by message_id (persisted across restarts) so Feishu retries
        // or reconnect replays can never trigger a duplicate answer.
        guard markMessageSeen(messageID) else { return }

        let chatType = (message["chat_type"] as? String) ?? "p2p"
        // For personal assistant channel, only accept private DMs (p2p).
        guard chatType == "p2p" else { return }

        // Pairing flow (manual App ID/Secret setup)
        if case .pairing(let bot) = state {
            if let deadline = pairingUntil, Date() > deadline {
                Self.log("ignored DM after pairing window expired")
                return
            }
            ownerOpenID = openID
            ownerChatID = chatID
            ownerName = ""
            pairingUntil = nil
            state = .connected(bot: bot, owner: ownerDisplayName(openID))
            coverLidAfterPairing()
            Self.log("paired owner open_id=\(openID.prefix(10))...")
            _ = await replyText(L("feishu.paired"), toMessageID: messageID)
            return
        }

        guard case .connected = state, let allowedOwner = ownerOpenID, openID == allowedOwner else {
            return
        }
        if ownerChatID != chatID { ownerChatID = chatID }

        let msgType = (message["message_type"] as? String) ?? "text"
        let contentStr = (message["content"] as? String) ?? "{}"
        let parentID = message["parent_id"] as? String

        let (text, images) = await extractContent(type: msgType, content: contentStr, messageID: messageID)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty else {
            _ = await replyText(L("feishu.unsupported"), toMessageID: messageID)
            return
        }

        let incoming = IncomingMessage(
            messageID: messageID,
            chatID: chatID,
            senderOpenID: openID,
            parentID: parentID,
            quote: await quotedText(parentID),
            text: trimmed,
            images: images
        )

        enqueue(incoming)
    }

    /// The text of the message a reply answers, as Telegram gives it with the
    /// reply. Feishu's event carries only the id, so the bubble itself is asked
    /// for (an answer goes out as several); without an answer, the main thread's
    /// line that bubble came from. On 2026-12-25 12:56 "这个我没帐号吧 你能不能注册一下"
    /// came from Feishu as bare text, and a sign-up was started on the wrong site.
    private func quotedText(_ parentID: String?) async -> String? {
        guard let parentID, !parentID.isEmpty else { return nil }
        var text = await fetchMessageText(parentID) ?? ""
        if text.isEmpty, let turnID = ledger.turnID(sentAs: parentID) {
            text = model?.history.first(where: { $0.mainThread && $0.source == .ask })?
                .conversation.last(where: { $0.id == turnID })?.text ?? ""
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let limit = NotchModel.replyQuoteLimit
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private func fetchMessageText(_ messageID: String) async -> String? {
        guard let token = await fetchTenantAccessToken(),
              let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages/\(messageID)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await RequestAudit.shared.data(for: request, as: .feishuReceive),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let item = ((json["data"] as? [String: Any])?["items"] as? [[String: Any]])?.first,
              let content = (item["body"] as? [String: Any])?["content"] as? String,
              let body = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any]
        else { return nil }
        return (item["msg_type"] as? String) == "text" ? body["text"] as? String : extractPostText(from: body)
    }

    private func extractContent(type: String, content: String, messageID: String) async -> (String, [NSImage]) {
        guard let data = content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", [])
        }
        switch type {
        case "text":
            let raw = (json["text"] as? String) ?? ""
            return (raw, [])
        case "post":
            return (extractPostText(from: json), [])
        case "image":
            if let key = json["image_key"] as? String, !key.isEmpty,
               let img = await downloadImage(messageID: messageID, imageKey: key) {
                return ("", [img])
            }
            return ("", [])
        case "file":
            if let key = json["file_key"] as? String, !key.isEmpty,
               let name = json["file_name"] as? String,
               let fileData = await downloadResource(messageID: messageID, fileKey: key, type: "file"),
               let text = String(data: fileData, encoding: .utf8), !text.isEmpty {
                let snippet = String(text.prefix(12_000))
                return ("[\(name)]\n\(snippet)", [])
            }
            return ("", [])
        default:
            return ("", [])
        }
    }

    private func extractPostText(from json: [String: Any]) -> String {
        var lines: [String] = []
        if let title = json["title"] as? String, !title.isEmpty {
            lines.append(title)
        }
        let body: [[Any]]?
        if let direct = json["content"] as? [[Any]] {
            body = direct
        } else if let zh = (json["zh_cn"] as? [String: Any])?["content"] as? [[Any]] {
            body = zh
        } else if let en = (json["en_us"] as? [String: Any])?["content"] as? [[Any]] {
            body = en
        } else {
            body = nil
        }
        for row in body ?? [] {
            var line = ""
            for item in row {
                guard let dict = item as? [String: Any] else { continue }
                if let text = dict["text"] as? String { line += text }
                else if let href = dict["href"] as? String { line += href }
            }
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Batching & Answering

    #if DEBUG
    /// Takes what would be sent, in place of Feishu. Only `FeatureSelfCheck` sets it.
    var checkSent: ((_ text: String, _ replyTo: String?) -> Void)?

    func checkReceive(_ text: String, images: [NSImage] = [], id: String) {
        enqueue(IncomingMessage(messageID: id, chatID: "sample", senderOpenID: "sample", parentID: nil, quote: nil,
                                text: text, images: images))
    }
    #endif

    private func enqueue(_ message: IncomingMessage) {
        let repliedThread = message.parentID.flatMap { threadByMessage[$0] }
        let targetThread = model?.channelThread(repliedThread ?? defaultThread()) ?? repliedThread ?? defaultThread()

        // Text for a round that is answering Feishu joins it, unless earlier
        // messages are still waiting for their turn. Pictures wait.
        if let targetThread, let model, model.liveThread(targetThread) != nil, answering.contains(targetThread),
           pendingBatches[message.chatID, default: []].isEmpty, waiting[lane(for: repliedThread), default: 0] == 0,
           message.images.isEmpty, !message.text.isEmpty {
            steerCounter += 1
            let tag = steerCounter
            let steer = message.quote.map { NotchModel.replyEnvelope(line: message.text, quote: $0) } ?? message.text
            if model.steer(threadID: targetThread, text: steer, tag: tag) {
                steered[targetThread, default: [:]][tag] = [message]
                remember(messageID: message.messageID, thread: targetThread)
                return
            }
        }

        let key = message.chatID
        pendingBatches[key, default: []].append(message)
        batchFlushTasks[key]?.cancel()
        batchFlushTasks[key] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.burstWait)
            guard !Task.isCancelled, let self else { return }
            let batch = self.pendingBatches.removeValue(forKey: key) ?? []
            self.batchFlushTasks[key] = nil
            guard !batch.isEmpty else { return }
            let repliedThread = batch.lazy.compactMap { $0.parentID.flatMap { self.threadByMessage[$0] } }.first
            let laneKey = self.lane(for: repliedThread)
            let previous = self.chains[laneKey]
            self.waiting[laneKey, default: 0] += 1
            self.chains[laneKey] = Task { [weak self] in
                await previous?.value
                await self?.answer(batch, repliedThread: repliedThread, lane: laneKey)
            }
        }
    }

    /// Messages that land in the same thread wait in one line.
    private func lane(for thread: UUID?) -> String {
        guard let thread, let model else { return "main" }
        let target = model.channelThread(thread)
        return target == model.channelThread(defaultThread()) ? "main" : target?.uuidString ?? "main"
    }

    private func answer(_ batch: [IncomingMessage], repliedThread: UUID?, lane: String? = nil) async {
        var queued = lane
        func leaveQueue() {
            if let lane = queued { waiting[lane, default: 1] -= 1 }
            queued = nil
        }
        defer { leaveQueue() }
        guard let model, let last = batch.last else { return }
        var question = batch.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        if let quote = batch.lazy.compactMap(\.quote).first {
            question = NotchModel.replyEnvelope(line: question, quote: quote)
        }
        let images = batch.flatMap(\.images)

        // The thread can be answering the Mac, or a message from another lane.
        let existingThread = await model.freeChannelThread { repliedThread ?? defaultThread() }
        leaveQueue()
        guard let round = model.runChannelRound(
            threadID: existingThread,
            question: question,
            images: images,
            origin: .feishu
        ) else {
            _ = await replyText(L("feishu.failed"), toMessageID: last.messageID)
            return
        }

        let threadID = round.thread
        if repliedThread == nil { currentThread = threadID }
        model.openSteering(threadID: threadID)
        answering.insert(threadID)
        for msg in batch { remember(messageID: msg.messageID, thread: threadID) }

        await stream(thread: threadID, answer: round.answer, replyTo: last.messageID)

        answering.remove(threadID)
        let unreadTags = Set(model.closeSteering(threadID: threadID))
        let leftovers = (steered.removeValue(forKey: threadID) ?? [:])
            .filter { unreadTags.contains($0.key) }
            .sorted { $0.key < $1.key }
            .flatMap(\.value)
        if !leftovers.isEmpty {
            await answer(leftovers, repliedThread: repliedThread)
        }
    }

    private func stream(thread: UUID, answer answerID: UUID, replyTo: String) async {
        guard let model else { return }
        var sawLive = false
        var ticks = 0
        var sentLead: String? = nil

        while true {
            try? await Task.sleep(nanoseconds: 250_000_000)
            ticks += 1
            guard let live = model.liveThread(thread) else {
                let landed = model.history.first(where: { $0.id == thread })?.conversation
                    .contains(where: { $0.id == answerID }) ?? false
                if !sawLive && !landed && ticks < 60 { continue }
                break
            }
            sawLive = true
            if sentLead == nil, let lead = live.first(where: { $0.id == answerID })?.lead {
                sentLead = lead
                let line = lead.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty, let msgID = await sendBubble(line, replyTo: replyTo) {
                    remember(messageID: msgID, thread: thread)
                }
            }
        }

        let conversation = model.history.first(where: { $0.id == thread })?.conversation ?? []
        let turn = conversation.first(where: { $0.id == answerID })
        let askedQuestion = conversation.question(before: answerID)
        var whole = turn?.text ?? ""
        if let sentLead, whole.hasPrefix(sentLead) {
            whole.removeFirst(sentLead.count)
        } else if sentLead == nil, let lead = turn?.lead, !lead.isEmpty, whole.hasPrefix(lead) {
            let rest = String(whole.dropFirst(lead.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { whole = rest }
        }
        whole = ChannelBubbles.stripUntrustedLinks(
            whole,
            sources: turn?.sources ?? [],
            question: askedQuestion,
            shared: turn?.sharedLinks ?? []
        )

        let (withoutVisuals, charts) = TelegramBridge.renderVisuals(whole)
        let (shownText, photos) = TelegramBridge.localImages(withoutVisuals)
        let pictures = photos + charts
        defer { for chart in charts { try? FileManager.default.removeItem(at: chart) } }

        let rawBody = shownText.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = rawBody.isEmpty ? "" : await PagesService.shared.rewriteWithAccessKeys(in: rawBody)

        guard !body.isEmpty || !pictures.isEmpty else {
            _ = await replyText(
                L(LicenseLock.isLocked ? "service.error.licenseRequired" : "feishu.failed"),
                toMessageID: replyTo
            )
            return
        }

        if !body.isEmpty {
            let parts = ChannelBubbles.split(body, limit: Self.messageLimit)
            for (index, part) in parts.enumerated() {
                let sentID = await sendBubble(part, replyTo: index == 0 ? replyTo : nil)
                if let sentID { remember(messageID: sentID, thread: thread) }
            }
        }

        for picture in pictures {
            if let sentID = await sendImage(at: picture) {
                remember(messageID: sentID, thread: thread)
            }
        }
    }

    // MARK: - Main Thread Sync (ChannelLedger)

    func sync(threadID: UUID, lines: ChannelLines) {
        let mode: ChannelLedger.Mode
        switch state {
        case .connected: mode = .send
        case .checking: mode = .wait
        default: mode = .hold
        }
        let (send, _) = ledger.plan(threadID: threadID, lines: lines, mode: mode)
        for line in send {
            if line.askedFrom == .feishu { ledger.hold(line.turnID); continue }
            mirror(threadID: threadID,
                   question: line.askedFrom == nil ? line.question : "",
                   answer: ChannelBubbles.stripUntrustedLinks(
                       line.answer, sources: line.sources,
                       question: line.question, shared: line.sharedLinks
                   ),
                   turnID: line.turnID)
        }
    }

    private func mirror(threadID: UUID, question: String, answer: String, turnID: UUID) {
        guard case .connected = state,
              model?.channelAccepts(threadID) ?? true else { ledger.failed(turnID); return }
        let (withoutVisuals, charts) = TelegramBridge.renderVisuals(answer)
        let (shownText, photos) = TelegramBridge.localImages(withoutVisuals)
        let pictures = photos + charts
        let body = shownText.trimmingCharacters(in: .whitespacesAndNewlines)
        let asked = String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !body.isEmpty || !pictures.isEmpty else { ledger.hold(turnID); return }
        currentThread = threadID

        let previous = chains["main"]
        chains["main"] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var refs: [String] = []
            defer {
                for chart in charts { try? FileManager.default.removeItem(at: chart) }
                if refs.isEmpty { self.ledger.failed(turnID) } else { self.ledger.delivered(turnID, refs: refs) }
            }
            let rewritten = body.isEmpty ? "" : await PagesService.shared.rewriteWithAccessKeys(in: body)
            let parts = rewritten.isEmpty ? [] : ChannelBubbles.split(rewritten, limit: Self.messageLimit)
            for (index, part) in parts.enumerated() {
                let quote = (index == 0 && !asked.isEmpty) ? asked : nil
                if let msgID = await self.sendBubble(part, quote: quote) {
                    self.remember(messageID: msgID, thread: threadID)
                    refs.append(msgID)
                }
            }
            for picture in pictures {
                if let msgID = await self.sendImage(at: picture) {
                    self.remember(messageID: msgID, thread: threadID)
                    refs.append(msgID)
                }
            }
        }
    }

    // MARK: - Feishu REST API

    private func fetchTenantAccessToken(forceRefresh: Bool = false) async -> String? {
        if !forceRefresh, let cachedToken, Date() < cachedTokenExpiry {
            return cachedToken
        }
        guard !appID.isEmpty, !appSecret.isEmpty,
              let url = URL(string: "\(domain.apiBase)/open-apis/auth/v3/tenant_access_token/internal") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "app_id": appID,
            "app_secret": appSecret
        ])
        guard let (data, response) = try? await RequestAudit.shared.data(for: request, as: .feishuStatus),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let token = json["tenant_access_token"] as? String, !token.isEmpty else {
            return nil
        }
        let expire = (json["expire"] as? Int) ?? 7200
        cachedToken = token
        cachedTokenExpiry = Date().addingTimeInterval(TimeInterval(max(60, expire - 300)))
        return token
    }

    private func fetchBotName(token: String) async -> String? {
        guard let url = URL(string: "\(domain.apiBase)/open-apis/bot/v3/info") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuStatus),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bot = json["bot"] as? [String: Any],
              let name = bot["app_name"] as? String, !name.isEmpty else {
            return nil
        }
        return name
    }

    private func fetchAppOwnerOpenID(appID: String, token: String) async -> String? {
        guard let url = URL(string: "\(domain.apiBase)/open-apis/application/v6/applications/\(appID)?user_id_type=open_id") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuStatus),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let body = json["data"] as? [String: Any],
              let app = body["app"] as? [String: Any] else {
            return nil
        }
        let owner = app["owner"] as? [String: Any]
        let ownerType = (owner?["owner_type"] as? Int) ?? (owner?["type"] as? Int)
        if ownerType == 2, let ownerID = owner?["owner_id"] as? String, !ownerID.isEmpty {
            return ownerID
        }
        if let creatorID = app["creator_id"] as? String, !creatorID.isEmpty {
            return creatorID
        }
        return owner?["owner_id"] as? String
    }

    /// Sends a formatted bubble to Feishu:
    /// - Pure URL bubbles (one or more standalone http(s) URLs) render as a
    ///   compact Card 2.0 link preview card with fetched page titles, domains,
    ///   and (for single links) OG preview image when available.
    /// - Everything else renders via `msg_type: "post"` with the native `md`
    ///   tag so Feishu renders bold, inline code, fenced blocks, lists, links,
    ///   and tables inside a normal chat bubble.
    /// Falls back cleanly to plain `text` if the rich payload is rejected.
    private func sendBubble(_ text: String, quote: String? = nil, replyTo: String? = nil) async -> String? {
        #if DEBUG
        if let checkSent { checkSent(text, replyTo); return UUID().uuidString }
        #endif
        if let urls = Self.bareURLs(in: text) {
            if let id = await sendLinkCard(urls: urls, quote: quote, replyTo: replyTo) {
                return id
            }
        }
        let body: String
        if let quote, !quote.isEmpty {
            let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
            body = "\(quoted)\n\n\(text)"
        } else {
            body = text
        }
        if let id = await sendMarkdownPost(body, replyTo: replyTo) {
            return id
        }
        if let replyTo {
            return await replyText(body, toMessageID: replyTo)
        }
        return await sendText(body)
    }

    private static func bareURLs(in text: String) -> [URL]? {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty, lines.count <= 6 else { return nil }
        var urls: [URL] = []
        for line in lines {
            guard ChannelBubbles.isBareURL(line), let url = URL(string: line) else { return nil }
            urls.append(url)
        }
        return urls
    }

    private static func escapedLinkTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendLinkCard(urls: [URL], quote: String? = nil, replyTo: String? = nil) async -> String? {
        guard let token = await fetchTenantAccessToken() else { return nil }
        let single = urls.count == 1
        var detailsList: [(url: URL, details: LinkCardStore.CardDetails)] = []
        for url in urls {
            let details = await LinkCardStore.shared.details(url: url, title: nil, large: single)
            detailsList.append((url, details))
        }

        var elements: [[String: Any]] = []
        if let quote, !quote.isEmpty {
            let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
            elements.append([
                "tag": "markdown",
                "content": quoted
            ])
        }

        if single, let item = detailsList.first {
            if let preview = item.details.preview,
               let jpeg = Self.jpegData(from: preview),
               let imgKey = await uploadImage(data: jpeg, filename: "preview.jpg", token: token) {
                elements.append([
                    "tag": "img",
                    "img_key": imgKey,
                    "alt": ["tag": "plain_text", "content": item.details.title],
                    "preview": true
                ])
            }
            let title = Self.escapedLinkTitle(item.details.title)
            let displayTitle = title.isEmpty ? item.details.host : title
            elements.append([
                "tag": "markdown",
                "content": "**[\(displayTitle)](\(item.url.absoluteString))**\n<font color='grey'>\(item.details.host)</font>"
            ])
        } else {
            for (index, item) in detailsList.enumerated() {
                if index > 0 {
                    elements.append(["tag": "hr"])
                }
                let title = Self.escapedLinkTitle(item.details.title)
                let displayTitle = title.isEmpty ? item.details.host : title
                elements.append([
                    "tag": "markdown",
                    "content": "**[\(displayTitle)](\(item.url.absoluteString))**\n<font color='grey'>\(item.details.host)</font>"
                ])
            }
        }

        let card: [String: Any] = [
            "schema": "2.0",
            "config": [
                "width_mode": "compact",
                "enable_forward": true
            ],
            "body": [
                "elements": elements
            ]
        ]
        guard let contentData = try? JSONSerialization.data(withJSONObject: card),
              let contentString = String(data: contentData, encoding: .utf8) else { return nil }
        return await sendMessage(msgType: "interactive", content: contentString, replyTo: replyTo, token: token)
    }

    private func sendMarkdownPost(_ text: String, replyTo: String? = nil) async -> String? {
        guard let token = await fetchTenantAccessToken() else { return nil }
        let localeKey = domain == .lark ? "en_us" : "zh_cn"
        let payload: [String: Any] = [
            localeKey: [
                "content": [
                    [
                        ["tag": "md", "text": text]
                    ]
                ]
            ]
        ]
        guard let contentData = try? JSONSerialization.data(withJSONObject: payload),
              let contentString = String(data: contentData, encoding: .utf8) else { return nil }
        return await sendMessage(msgType: "post", content: contentString, replyTo: replyTo, token: token)
    }

    private func sendMessage(msgType: String, content: String, replyTo: String?, token: String) async -> String? {
        if let replyTo,
           let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages/\(replyTo)/reply") {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "msg_type": msgType,
                "content": content
            ])
            if let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuSend),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["code"] as? Int) == 0,
               let body = json["data"] as? [String: Any],
               let id = body["message_id"] as? String {
                return id
            }
        }

        let receiveIDType: String
        let receiveID: String
        if let chatID = ownerChatID, !chatID.isEmpty {
            receiveIDType = "chat_id"
            receiveID = chatID
        } else if let openID = ownerOpenID, !openID.isEmpty {
            receiveIDType = "open_id"
            receiveID = openID
        } else {
            return nil
        }

        guard let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages?receive_id_type=\(receiveIDType)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "receive_id": receiveID,
            "msg_type": msgType,
            "content": content
        ])

        guard let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuSend),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let body = json["data"] as? [String: Any] else { return nil }
        return body["message_id"] as? String
    }

    private static func jpegData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }

    private func sendText(_ text: String) async -> String? {
        guard let token = await fetchTenantAccessToken(),
              let contentData = try? JSONSerialization.data(withJSONObject: ["text": text]),
              let contentString = String(data: contentData, encoding: .utf8) else { return nil }
        return await sendMessage(msgType: "text", content: contentString, replyTo: nil, token: token)
    }

    private func replyText(_ text: String, toMessageID messageID: String) async -> String? {
        #if DEBUG
        if let checkSent { checkSent(text, messageID); return UUID().uuidString }
        #endif
        guard let token = await fetchTenantAccessToken(),
              let contentData = try? JSONSerialization.data(withJSONObject: ["text": text]),
              let contentString = String(data: contentData, encoding: .utf8) else { return nil }
        return await sendMessage(msgType: "text", content: contentString, replyTo: messageID, token: token)
    }

    private func sendImage(at fileURL: URL) async -> String? {
        guard let token = await fetchTenantAccessToken(),
              let imageData = try? Data(contentsOf: fileURL),
              let imageKey = await uploadImage(data: imageData, filename: fileURL.lastPathComponent, token: token) else {
            return nil
        }

        let receiveIDType: String
        let receiveID: String
        if let chatID = ownerChatID, !chatID.isEmpty {
            receiveIDType = "chat_id"
            receiveID = chatID
        } else if let openID = ownerOpenID, !openID.isEmpty {
            receiveIDType = "open_id"
            receiveID = openID
        } else {
            return nil
        }

        guard let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages?receive_id_type=\(receiveIDType)"),
              let contentData = try? JSONSerialization.data(withJSONObject: ["image_key": imageKey]),
              let contentString = String(data: contentData, encoding: .utf8) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "receive_id": receiveID,
            "msg_type": "image",
            "content": contentString
        ])

        guard let (data, _) = try? await RequestAudit.shared.data(for: request, as: .feishuSend),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["code"] as? Int) == 0,
              let body = json["data"] as? [String: Any] else { return nil }
        return body["message_id"] as? String
    }

    private func uploadImage(data: Data, filename: String, token: String) async -> String? {
        guard let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/images") else { return nil }
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image_type\"\r\n\r\nmessage\r\n".utf8))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        guard let (respData, _) = try? await RequestAudit.shared.data(for: request, as: .feishuSend),
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              (json["code"] as? Int) == 0,
              let payload = json["data"] as? [String: Any] else { return nil }
        return payload["image_key"] as? String
    }

    private func downloadImage(messageID: String, imageKey: String) async -> NSImage? {
        guard let data = await downloadResource(messageID: messageID, fileKey: imageKey, type: "image") else {
            return nil
        }
        return NSImage(data: data)
    }

    private func downloadResource(messageID: String, fileKey: String, type: String) async -> Data? {
        guard let token = await fetchTenantAccessToken(),
              let url = URL(string: "\(domain.apiBase)/open-apis/im/v1/messages/\(messageID)/resources/\(fileKey)?type=\(type)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await RequestAudit.shared.data(for: request, as: .feishuFile),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        return data
    }

    // MARK: - Helpers

    private func ownerDisplayName(_ openID: String) -> String {
        if !ownerName.isEmpty { return ownerName }
        return String(openID.prefix(12)) + (openID.count > 12 ? "…" : "")
    }

    private func defaultThread() -> UUID? {
        if let model, model.unifiedThreadsEnabled,
           let mainID = model.history.first(where: { $0.mainThread && $0.source == .ask })?.id {
            return mainID
        }
        return currentThread
    }

    private func remember(messageID: String, thread: UUID) {
        if threadByMessage[messageID] == nil {
            messageOrder.append(messageID)
        }
        threadByMessage[messageID] = thread
        while messageOrder.count > Self.messagesCap {
            let old = messageOrder.removeFirst()
            threadByMessage.removeValue(forKey: old)
        }
        let raw = threadByMessage.mapValues(\.uuidString)
        UserDefaults.standard.set(raw, forKey: Self.messagesKey) // internal-state: feishu bridge state
    }

    private func loadMessageMap() {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.messagesKey) as? [String: String] else { return } // internal-state: feishu bridge state
        for (k, v) in raw {
            if let uuid = UUID(uuidString: v) {
                threadByMessage[k] = uuid
                messageOrder.append(k)
            }
        }
    }

    private func markMessageSeen(_ messageID: String) -> Bool {
        guard !seenMessageIDs.contains(messageID) else { return false }
        seenMessageIDs.insert(messageID)
        seenMessageOrder.append(messageID)
        while seenMessageOrder.count > Self.messagesCap {
            let old = seenMessageOrder.removeFirst()
            seenMessageIDs.remove(old)
        }
        UserDefaults.standard.set(seenMessageOrder, forKey: Self.seenMessagesKey) // internal-state: feishu bridge state
        return true
    }

    private func loadSeenMessageIDs() {
        guard let saved = UserDefaults.standard.stringArray(forKey: Self.seenMessagesKey) else { return } // internal-state: feishu bridge state
        seenMessageOrder = saved
        seenMessageIDs = Set(saved)
    }

    private func formEncoded(_ pairs: [(String, String)]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let body = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func split(_ text: String, limit: Int = messageLimit) -> [String] {
        guard text.count > limit else { return [text] }
        var parts: [String] = []
        var remaining = text[...]
        while remaining.count > limit {
            let cutoff = remaining.index(remaining.startIndex, offsetBy: limit)
            let chunk = remaining[..<cutoff]
            if let nl = chunk.lastIndex(of: "\n"), chunk.distance(from: chunk.startIndex, to: nl) > limit / 2 {
                parts.append(String(remaining[..<nl]))
                remaining = remaining[remaining.index(after: nl)...]
            } else {
                parts.append(String(chunk))
                remaining = remaining[cutoff...]
            }
        }
        if !remaining.isEmpty { parts.append(String(remaining)) }
        return parts
    }

    static func qrImage(for uri: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(uri.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    private final class Awake {
        enum Kind { case listening }
        private var activity: NSObjectProtocol?
        private var assertion: IOPMAssertionID = 0

        init(_ kind: Kind) {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                reason: "Notchi Feishu WebSocket channel"
            )
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Notchi Feishu channel listening" as CFString,
                &assertion
            )
        }

        deinit {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            if assertion != 0 { IOPMAssertionRelease(assertion) }
        }
    }
}

// MARK: - Minimal Pure-Swift Protobuf Codec for Feishu PBBP2

enum FeishuPBBP2 {
    struct Header: Equatable {
        var key: String
        var value: String

        func encode() -> Data {
            var out = Data()
            if !key.isEmpty { ProtoWire.writeString(field: 1, key, to: &out) }
            if !value.isEmpty { ProtoWire.writeString(field: 2, value, to: &out) }
            return out
        }

        static func decode(from data: Data) -> Header {
            var r = ProtoReader(data)
            var key = ""
            var value = ""
            while let (field, wire) = r.readTag() {
                switch (field, wire) {
                case (1, 2): key = r.readString() ?? ""
                case (2, 2): value = r.readString() ?? ""
                default: r.skip(wire: wire)
                }
            }
            return Header(key: key, value: value)
        }
    }

    struct Frame: Equatable {
        var seqID: UInt64
        var logID: UInt64
        var service: Int32
        var method: Int32
        var headers: [Header]
        var payloadEncoding: String
        var payloadType: String
        var payload: Data
        var logIDNew: String

        func headerValue(_ key: String) -> String? {
            headers.first(where: { $0.key == key })?.value
        }

        func encode() -> Data {
            var out = Data()
            if seqID != 0 { ProtoWire.writeVarint(field: 1, seqID, to: &out) }
            if logID != 0 { ProtoWire.writeVarint(field: 2, logID, to: &out) }
            if service != 0 { ProtoWire.writeVarint(field: 3, UInt64(bitPattern: Int64(service)), to: &out) }
            if method != 0 { ProtoWire.writeVarint(field: 4, UInt64(bitPattern: Int64(method)), to: &out) }
            for h in headers {
                ProtoWire.writeBytes(field: 5, h.encode(), to: &out)
            }
            if !payloadEncoding.isEmpty { ProtoWire.writeString(field: 6, payloadEncoding, to: &out) }
            if !payloadType.isEmpty { ProtoWire.writeString(field: 7, payloadType, to: &out) }
            if !payload.isEmpty { ProtoWire.writeBytes(field: 8, payload, to: &out) }
            if !logIDNew.isEmpty { ProtoWire.writeString(field: 9, logIDNew, to: &out) }
            return out
        }

        static func decode(from data: Data) -> Frame? {
            var r = ProtoReader(data)
            var seqID: UInt64 = 0
            var logID: UInt64 = 0
            var service: Int32 = 0
            var method: Int32 = 0
            var headers: [Header] = []
            var payloadEncoding = ""
            var payloadType = ""
            var payload = Data()
            var logIDNew = ""

            while let (field, wire) = r.readTag() {
                switch (field, wire) {
                case (1, 0): seqID = r.readVarint() ?? 0
                case (2, 0): logID = r.readVarint() ?? 0
                case (3, 0): service = Int32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (4, 0): method = Int32(truncatingIfNeeded: r.readVarint() ?? 0)
                case (5, 2):
                    if let sub = r.readBytes() { headers.append(Header.decode(from: sub)) }
                case (6, 2): payloadEncoding = r.readString() ?? ""
                case (7, 2): payloadType = r.readString() ?? ""
                case (8, 2): payload = r.readBytes() ?? Data()
                case (9, 2): logIDNew = r.readString() ?? ""
                default: r.skip(wire: wire)
                }
            }
            return Frame(
                seqID: seqID,
                logID: logID,
                service: service,
                method: method,
                headers: headers,
                payloadEncoding: payloadEncoding,
                payloadType: payloadType,
                payload: payload,
                logIDNew: logIDNew
            )
        }
    }

    private enum ProtoWire {
        static func writeRawVarint(_ value: UInt64, to out: inout Data) {
            var v = value
            while v >= 0x80 {
                out.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            out.append(UInt8(v))
        }

        static func writeTag(field: Int, wire: Int, to out: inout Data) {
            writeRawVarint(UInt64((field << 3) | wire), to: &out)
        }

        static func writeVarint(field: Int, _ value: UInt64, to out: inout Data) {
            writeTag(field: field, wire: 0, to: &out)
            writeRawVarint(value, to: &out)
        }

        static func writeBytes(field: Int, _ bytes: Data, to out: inout Data) {
            writeTag(field: field, wire: 2, to: &out)
            writeRawVarint(UInt64(bytes.count), to: &out)
            out.append(bytes)
        }

        static func writeString(field: Int, _ string: String, to out: inout Data) {
            writeBytes(field: field, Data(string.utf8), to: &out)
        }
    }

    private struct ProtoReader {
        let bytes: [UInt8]
        var offset: Int = 0

        init(_ data: Data) {
            self.bytes = [UInt8](data)
        }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < bytes.count {
                let b = bytes[offset]
                offset += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        mutating func readTag() -> (Int, Int)? {
            guard offset < bytes.count, let tag = readVarint() else { return nil }
            return (Int(tag >> 3), Int(tag & 0x07))
        }

        mutating func readBytes() -> Data? {
            guard let len = readVarint() else { return nil }
            let count = Int(len)
            guard count >= 0, offset + count <= bytes.count else { return nil }
            let slice = Data(bytes[offset..<(offset + count)])
            offset += count
            return slice
        }

        mutating func readString() -> String? {
            guard let data = readBytes() else { return nil }
            return String(data: data, encoding: .utf8)
        }

        mutating func skip(wire: Int) {
            switch wire {
            case 0: _ = readVarint()
            case 1: offset = min(bytes.count, offset + 8)
            case 2: _ = readBytes()
            case 5: offset = min(bytes.count, offset + 4)
            default: offset = bytes.count
            }
        }
    }
}
