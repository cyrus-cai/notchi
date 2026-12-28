import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import IOKit.pwr_mgt
import Network
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers

/// Notchi over Signal, backed by a local `signal-cli` JSON-RPC daemon.
///
/// Signal has no official Bot API: every client speaks the end-to-end encrypted
/// Signal protocol directly. `SignalBridge` links this Mac as a secondary
/// device (`signal-cli link -n "Notchi"`) with a QR code right in Settings,
/// then keeps `signal-cli -a <account> jsonRpc` running over stdio.
///
/// Messages sent to **Note to Self** on the linked account are answered here on
/// the Mac with the same model and tools as the notch, and land in Recent.
/// Messages to or from other people are ignored so Notchi never replies to a
/// friend's chat. Every timestamp Notchi sends is recorded to prevent
/// Note-to-Self echo loops.
@MainActor
final class SignalBridge: ObservableObject {
    static let shared = SignalBridge()

    enum State: Equatable {
        case off
        /// `signal-cli` is not installed on this Mac yet.
        case missingCLI
        /// Running `brew install signal-cli`.
        case installingCLI
        /// Probing `signal-cli` accounts or starting device linking.
        case checking
        /// Waiting for the user to scan the QR code in Signal on their phone.
        case linking(uri: String)
        /// Daemon running and listening on `account`.
        case connected(account: String)
        /// Paused by the user; account is kept so turning it back on is one click.
        case paused(account: String)
        /// Setup or launch failed.
        case failed(String)
    }

    @Published private(set) var state: State = .off
    /// True while creating/syncing the Notchi chat right after linking.
    @Published private(set) var settingUpChat = false
    /// True while Settings shows setup / QR linking so the panel stays open.
    var holdsPanel = false

    weak var model: NotchModel?

    /// Appends one line to ~/Library/Logs/Notchi/signal.log: what the bridge
    /// decided about the chat and why each incoming message was taken or
    /// dropped. Message text is not written.
    nonisolated static func log(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("signal.log")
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

    // MARK: - Persistence Keys

    private static let accountKey = "SignalAccountNumber"
    private static let uuidKey = "SignalAccountUUID"
    private static let groupIDKey = "SignalNotchiGroupID"
    private static let avatarVersionKey = "SignalNotchiAvatarVersion"
    private static let currentAvatarVersion = 4
    private static let pausedKey = "SignalPaused"
    private static let threadKey = "SignalCurrentThread"
    private static let messagesKey = "SignalThreadByTimestamp"
    private static let sentTimestampsKey = "SignalSentTimestamps"
    private static let messagesCap = 500
    private static let sentTimestampsCap = 300
    private static let burstWait: UInt64 = 350_000_000
    private static let reactionMinProbability = 0.5

    // MARK: - Runtime State

    private var account: String? {
        get { UserDefaults.standard.string(forKey: Self.accountKey) }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: Self.accountKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.accountKey)
            }
        }
    }

    private var accountUUID: String? {
        get { UserDefaults.standard.string(forKey: Self.uuidKey) }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: Self.uuidKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.uuidKey)
            }
        }
    }

    /// Dedicated solo Signal group named "Notchi" with Notchi's two-eyes avatar.
    private var notchiGroupID: String? {
        get { UserDefaults.standard.string(forKey: Self.groupIDKey) }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: Self.groupIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.groupIDKey)
            }
        }
    }

    var isPaired: Bool {
        if let account, !account.isEmpty { return true }
        return false
    }

    var isListening: Bool {
        daemonTask != nil && isPaired
    }

    private var daemonTask: Task<Void, Never>? {
        didSet {
            daemonAwake = daemonTask == nil ? nil : Awake()
            TelegramBridge.shared.applyLidSleep()
        }
    }
    private var daemonAwake: Awake?
    /// Every Notchi chat on the account, from the last `listGroups` (`ensureNotchiGroup`).
    private var knownChats: Set<String> = []
    private var daemonProcess: Process?
    private var daemonStdin: FileHandle?
    private var activeProxyURL: String?
    private var proxyStore: SCDynamicStore?
    private var proxyReloadTask: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    private var installProcess: Process?

    /// Active `subscribeReceive` ID in `--receive-mode=manual`, so we can tear
    /// down and rebuild a stale WebSocket stream without restarting the JVM.
    private var receiveSubscriptionID: Int?
    private var lastReceiveActivityAt = Date()
    private var lastReceiveRefreshAt = Date.distantPast
    private var refreshingReceive = false
    private var receiveWatchdogTask: Task<Void, Never>?
    private var receiveRefreshTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var networkMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?

    private static let receiveIdleRefreshSeconds: TimeInterval = 15 * 60
    private static let stderrRefreshCooldownSeconds: TimeInterval = 30

    private var nextRpcID = 1
    private var pendingRPC: [Int: CheckedContinuation<[String: Any], Never>] = [:]
    private var supportsNoteToSelf = true
    /// Set after a fresh pairing so the Notchi chat surfaces at the top of the
    /// user's Signal chat list (even if they previously deleted the thread).
    private var announceReadyOnConnect = false

    /// Timestamps of messages Notchi sent itself, so Note-to-Self sync echoes
    /// never trigger a loop.
    private var sentTimestamps: Set<Int64> = {
        let saved = UserDefaults.standard.array(forKey: SignalBridge.sentTimestampsKey) as? [NSNumber] ?? []
        return Set(saved.map(\.int64Value))
    }()

    /// Messages queued for burst merging before starting a round.
    private var burstQueue: [IncomingMessage] = []
    private var burstFlush: Task<Void, Never>?
    /// Serial execution chains per lane ("main" or a replied-to thread UUID).
    private var chains: [String: Task<Void, Never>] = [:]
    /// Threads stopped via `/stop`.
    private var stoppedThreads: Set<UUID> = []
    /// Steered follow-ups by thread and timestamp.
    private var steered: [UUID: [Int: [IncomingMessage]]] = [:]
    /// Threads whose running round answers a Signal message. Only such a round
    /// takes in more text; one started on the Mac sends no reply here.
    private var answering: Set<UUID> = []
    /// Batches that wait for their turn, by lane.
    private var waiting: [String: Int] = [:]
    /// Active `pendingQuestion` waiting for the user's reply in Signal.
    private var activeQuestion: (id: UUID, options: [String])?
    /// Bare command waiting for the next message (or folder/action pick).
    private var pendingMode: Mode?
    /// Agent tasks started from Signal, by report message timestamp (reply to continue).
    private var agentReports: [Int64: UUID] = [:]
    /// Latest resumable / retryable / undoable state for quick text commands.
    private var lastInterrupted: (thread: UUID, turn: UUID)?
    private var lastFailedThread: UUID?
    private var lastUndoCapture: NotchModel.Turn.Capture?

    private enum Mode: Equatable {
        case note, remind, code, loop, issue, actions
        case action(UUID)
        case pickAction(ids: [UUID], input: String?)
        case pickFolder(task: String, folders: [URL])
    }

    // MARK: - CLI Discovery

    static func findCLI() -> String? {
        let fm = FileManager.default
        let fixed = [
            "/opt/homebrew/bin/signal-cli",
            "/usr/local/bin/signal-cli",
            "\(NSHomeDirectory())/.local/bin/signal-cli",
        ]
        for path in fixed where fm.isExecutableFile(atPath: path) {
            return path
        }
        return ShellEnvironment.which(["signal-cli"])
    }

    static func findBrew() -> String? {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] where fm.isExecutableFile(atPath: path) {
            return path
        }
        return ShellEnvironment.which(["brew"])
    }

    /// True when Homebrew is available on this Mac for one-click install.
    static var hasBrew: Bool { findBrew() != nil }

    /// Renders a `sgnl://linkdevice?...` URI into a crisp QR code image.
    static func qrImage(for uri: String) -> NSImage? {
        guard let data = uri.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    // MARK: - Lifecycle

    /// At app launch: resume daemon if an account was paired and not paused.
    func start() {
        guard let account, !account.isEmpty else { return }
        if UserDefaults.standard.bool(forKey: Self.pausedKey) {
            state = .paused(account: account)
            return
        }
        guard Self.findCLI() != nil else {
            state = .missingCLI
            return
        }
        state = .connected(account: account)
        startDaemon(ensureGroup: true)
    }

    /// At app quit: terminate any running child processes cleanly.
    func stop() {
        stopWatchingSystemProxy()
        stopWatchingWakeAndNetwork()
        cancelLink()
        stopDaemon()
        if let p = installProcess, p.isRunning { p.terminate() }
        installProcess = nil
    }

    /// Restarts the running `signal-cli` daemon when the resolved proxy changes
    /// (Settings → General proxy field or macOS system proxy toggle). Debounced
    /// so transient `SCDynamicStore` bursts do not thrash the daemon.
    func reloadForProxyChange() {
        guard daemonTask != nil else { return }
        let next = ProxyConfig.resolved()?.url
        guard next != activeProxyURL else { return }
        proxyReloadTask?.cancel()
        proxyReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, self.daemonTask != nil else { return }
            let latest = ProxyConfig.resolved()?.url
            guard latest != self.activeProxyURL else { return }
            Self.log("daemon: proxy changed \(self.activeProxyURL ?? "direct") -> \(latest ?? "direct"), restarting")
            self.startDaemon(ensureGroup: self.isPaired, reason: "proxyChange")
        }
    }

    /// Begins setup: ensures the single multi-account `signal-cli jsonRpc`
    /// daemon is warm, then runs `startLink` / `finishLink` over JSON-RPC.
    func beginSetup() async {
        cancelLink()
        guard Self.findCLI() != nil else {
            state = .missingCLI
            return
        }
        state = .checking
        startLinkingViaRPC()
    }

    /// Starts a fresh QR code link on the existing warm `signal-cli jsonRpc` daemon.
    func startNewLink() {
        cancelLink()
        guard Self.findCLI() != nil else {
            state = .missingCLI
            return
        }
        state = .checking
        startLinkingViaRPC()
    }

    /// Runs `brew install signal-cli` in the background, then proceeds to setup.
    func installCLI() async {
        guard let brew = Self.findBrew() else {
            state = .missingCLI
            return
        }
        if case .installingCLI = state { return }
        state = .installingCLI
        let exitCode: Int32 = await withCheckedContinuation { continuation in
            let p = ShellEnvironment.makeProcess(brew, ["install", "signal-cli"])
            let errPipe = Pipe()
            p.standardOutput = FileHandle.nullDevice
            p.standardError = errPipe
            p.standardInput = FileHandle.nullDevice
            self.installProcess = p
            p.terminationHandler = { proc in
                DispatchQueue.main.async {
                    if self.installProcess === proc { self.installProcess = nil }
                    continuation.resume(returning: proc.terminationStatus)
                }
            }
            do {
                try p.run()
            } catch {
                self.installProcess = nil
                continuation.resume(returning: -1)
            }
        }
        guard exitCode == 0, Self.findCLI() != nil else {
            state = .failed(L("signal.installFailed"))
            return
        }
        await beginSetup()
    }

    /// Pauses the daemon while keeping the linked account for one-click resume.
    func disconnect() {
        cancelLink()
        stopDaemon()
        guard let account, !account.isEmpty else {
            state = .off
            return
        }
        UserDefaults.standard.set(true, forKey: Self.pausedKey)
        state = .paused(account: account)
    }

    /// Resumes a paused Signal connection.
    func reconnect() {
        guard let account, !account.isEmpty else {
            Task { await beginSetup() }
            return
        }
        guard Self.findCLI() != nil else {
            state = .missingCLI
            return
        }
        announceReadyOnConnect = true
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
        state = .connected(account: account)
        startDaemon(ensureGroup: true)
    }

    /// Forgets the saved account and clears its local `signal-cli` data.
    /// When `relink` is true, keeps the warm `signal-cli jsonRpc` daemon alive
    /// so `deleteLocalAccountData` and `startLink` run back-to-back with zero
    /// extra JVM cold starts.
    func forget(relink: Bool = false) {
        let oldAccount = account
        cancelLink()
        // The chat's group id stays: relinking the same number finds the
        // same chat (checked in `ensureNotchiGroup`), and another number
        // does not list it, so it is replaced there.
        for key in [Self.accountKey, Self.uuidKey,
                    Self.pausedKey, Self.threadKey, Self.messagesKey, Self.sentTimestampsKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        sentTimestamps.removeAll()
        ledger.reset()
        settingUpChat = false
        state = relink ? .checking : .off

        if let oldAccount, !oldAccount.isEmpty, daemonProcess?.isRunning == true {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.rpc("deleteLocalAccountData", [
                    "account": oldAccount,
                    "ignoreRegistered": true,
                ], timeoutSeconds: 15)
                if relink {
                    self.startLinkingViaRPC()
                } else {
                    self.stopDaemon()
                }
            }
        } else if relink {
            if let oldAccount, !oldAccount.isEmpty, let cli = Self.findCLI() {
                Task { @MainActor [weak self] in
                    await Self.deleteLocalAccountData(cli: cli, account: oldAccount)
                    self?.startLinkingViaRPC()
                }
            } else {
                startLinkingViaRPC()
            }
        } else {
            stopDaemon()
            if let oldAccount, !oldAccount.isEmpty, let cli = Self.findCLI() {
                Task { await Self.deleteLocalAccountData(cli: cli, account: oldAccount) }
            }
        }
    }

    nonisolated private static func deleteLocalAccountData(cli: String, account: String) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = ShellEnvironment.makeProcess(cli, ["-a", account, "deleteLocalAccountData", "--ignore-registered"])
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
                done.resume()
            }
        }
    }

    // MARK: - Linking & Account Discovery

    private struct AccountInfo {
        let number: String
        let uuid: String?
    }

    private func listAccounts(cli: String) async -> [AccountInfo] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = ShellEnvironment.makeProcess(cli, ["-o", "json", "listAccounts"])
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    continuation.resume(returning: [])
                    return
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard let text = String(data: data, encoding: .utf8) else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: Self.parseAccounts(text))
            }
        }
    }

    nonisolated private static func parseAccounts(_ output: String) -> [AccountInfo] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // JSON array: [{"number": "+...", "uuid": "..."}]
        if let data = trimmed.data(using: .utf8),
           let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            return array.compactMap { item in
                guard let number = (item["number"] as? String) ?? (item["username"] as? String),
                      !number.isEmpty else { return nil }
                return AccountInfo(number: number, uuid: item["uuid"] as? String)
            }
        }
        // NDJSON lines or plain text fallback ("Number: +1234567890")
        var results: [AccountInfo] = []
        for line in trimmed.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("{"), let d = l.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let number = (obj["number"] as? String) ?? (obj["username"] as? String),
               !number.isEmpty {
                results.append(AccountInfo(number: number, uuid: obj["uuid"] as? String))
            } else if l.hasPrefix("Number:") {
                let number = l.dropFirst("Number:".count).trimmingCharacters(in: .whitespaces)
                if !number.isEmpty { results.append(AccountInfo(number: number, uuid: nil)) }
            }
        }
        return results
    }

    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func appendLines(_ chunk: Data) -> [Data] {
            lock.lock()
            defer { lock.unlock() }
            data.append(chunk)
            var lines: [Data] = []
            while let nl = data.firstIndex(of: 0x0A) {
                lines.append(data.prefix(upTo: nl))
                data.removeSubrange(...nl)
            }
            return lines
        }
    }

    /// Runs `startLink` + `finishLink` inside the already-running multi-account
    /// `signal-cli jsonRpc` daemon — zero extra JVM cold starts between Remove,
    /// QR linking, group setup, and sending `Connected.`.
    private func startLinkingViaRPC(retriedStale: Bool = false) {
        cancelLink()
        if daemonTask == nil {
            startDaemon(ensureGroup: false)
        }
        linkTask = Task { [weak self] in
            guard let self else { return }
            // Wait briefly for the daemon process to spawn if it just started.
            for _ in 0..<40 where self.daemonProcess?.isRunning != true {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if Task.isCancelled { return }
            let started = await self.rpc("startLink", [:], timeoutSeconds: 30)
            if Task.isCancelled { return }
            guard let result = started["result"] as? [String: Any],
                  let uri = result["deviceLinkUri"] as? String, !uri.isEmpty else {
                let msg = ((started["error"] as? [String: Any])?["message"] as? String) ?? ""
                self.state = .failed(Self.friendlyLinkError(msg))
                return
            }
            self.state = .linking(uri: uri)

            let finished = await self.rpc("finishLink", [
                "deviceLinkUri": uri,
                "deviceName": "Notchi",
            ], timeoutSeconds: 120)
            if Task.isCancelled { return }

            if let error = finished["error"] as? [String: Any] {
                let msg = (error["message"] as? String) ?? ""
                let lower = msg.lowercased()
                if lower.contains("timed out"), self.holdsPanel {
                    self.startLinkingViaRPC()
                } else if lower.contains("already") && lower.contains("exist"), !retriedStale {
                    // signal-cli still holds this number from an earlier link
                    // that Notchi no longer has saved, and refuses to link it
                    // again. The number was just scanned to link it to
                    // Notchi, so its old local data goes and a new QR code
                    // takes the old one's place.
                    await self.deleteStaleAccounts(named: msg)
                    if Task.isCancelled { return }
                    self.startLinkingViaRPC(retriedStale: true)
                } else {
                    self.state = .failed(Self.friendlyLinkError(msg))
                }
                return
            }

            let number: String?
            if let str = finished["result"] as? String, !str.isEmpty {
                number = str
            } else if let obj = finished["result"] as? [String: Any] {
                number = (obj["number"] as? String) ?? (obj["username"] as? String)
            } else {
                number = nil
            }
            guard let number, !number.isEmpty else {
                self.state = .failed(L("signal.linkFailed"))
                return
            }
            self.finishPairing(account: number, uuid: nil)
        }
    }

    /// Deletes the local `signal-cli` data of the number an "already exists"
    /// error names, or, when it names none, of every local account but the
    /// one Notchi has saved.
    private func deleteStaleAccounts(named message: String) async {
        var numbers: [String] = []
        if let range = message.range(of: #"\+\d{6,15}"#, options: .regularExpression) {
            numbers = [String(message[range])]
        } else if let cli = Self.findCLI() {
            numbers = await listAccounts(cli: cli).map(\.number).filter { $0 != account }
        }
        for number in numbers {
            // Through the running daemon, which holds the account's lock; the
            // CLI only when there is no daemon to ask.
            if daemonProcess?.isRunning == true {
                _ = await rpc("deleteLocalAccountData", [
                    "account": number,
                    "ignoreRegistered": true,
                ], timeoutSeconds: 15)
            } else if let cli = Self.findCLI() {
                await Self.deleteLocalAccountData(cli: cli, account: number)
            }
        }
    }

    /// Turns raw `signal-cli` error text (which may include Java `INFO`/`WARN`
    /// lines) into a concise user-facing message.
    private static func friendlyLinkError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("411") || lower.contains("device limit") || lower.contains("too many") {
            return L("signal.linkDeviceLimit")
        }
        if lower.contains("already") && lower.contains("exist") {
            return L("signal.linkAlreadyExists")
        }
        let meaningful = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("INFO ") && !$0.hasPrefix("DEBUG ") && !$0.hasPrefix("WARN ") }
        if let last = meaningful.last, !last.isEmpty {
            return String(last.prefix(140))
        }
        return L("signal.linkFailed")
    }

    private func cancelLink() {
        linkTask?.cancel()
        linkTask = nil
    }

    private func finishPairing(account number: String, uuid: String?) {
        account = number
        accountUUID = uuid
        announceReadyOnConnect = true
        settingUpChat = true
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
        state = .connected(account: number)
        Task { await TelegramBridge.shared.installLidRuleAfterPairing() }
        // Daemon is already warm in the same JVM — set up the Notchi chat immediately.
        if daemonProcess?.isRunning == true {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.ensureNotchiGroup()
                await self.ensureReceiveSubscription(reason: "paired")
            }
        } else {
            startDaemon(ensureGroup: true, reason: "paired")
        }
    }

    // MARK: - JSON-RPC Daemon (Single Multi-Account JVM)

    private func startDaemon(ensureGroup: Bool, reason: String = "start") {
        stopDaemon()
        startWatchingSystemProxy()
        startWatchingWakeAndNetwork()
        startReceiveWatchdog()
        Self.log("daemon: starting reason=\(reason)")
        daemonTask = Task { [weak self] in
            var backoff: UInt64 = 2
            var shouldEnsure = ensureGroup
            while !Task.isCancelled {
                guard let self else { return }
                guard let cli = Self.findCLI() else {
                    self.state = .missingCLI
                    return
                }
                let startedAt = Date()
                await self.runDaemonSession(cli: cli, ensureGroup: shouldEnsure)
                shouldEnsure = true
                if Task.isCancelled { return }
                // Reset backoff if the daemon stayed healthy for > 30s.
                if Date().timeIntervalSince(startedAt) > 30 { backoff = 2 }
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 60)
            }
        }
    }

    private func stopDaemon() {
        proxyReloadTask?.cancel()
        proxyReloadTask = nil
        receiveWatchdogTask?.cancel()
        receiveWatchdogTask = nil
        receiveRefreshTask?.cancel()
        receiveRefreshTask = nil
        daemonTask?.cancel()
        daemonTask = nil
        activeProxyURL = nil
        terminateDaemonProcess()
    }

    private func terminateDaemonProcess() {
        daemonStdin = nil
        receiveSubscriptionID = nil
        refreshingReceive = false
        if let p = daemonProcess {
            if p.isRunning { p.terminate() }
            daemonProcess = nil
        }
        let inflight = pendingRPC
        pendingRPC.removeAll()
        for (_, cont) in inflight {
            cont.resume(returning: ["error": ["message": "stopped"]])
        }
    }

    private func runDaemonSession(cli: String, ensureGroup: Bool) async {
        // Multi-account JSON-RPC mode with manual receive subscription:
        // one process handles linking, cleanup, groups, and messaging, and we
        // can explicitly tear down / rebuild the Signal receive WebSocket via
        // `unsubscribeReceive` + `subscribeReceive` whenever a proxy or wake
        // leaves the stream silently stuck.
        await ShellEnvironment.ready()
        guard !Task.isCancelled else { return }
        let proxy = ProxyConfig.resolved()
        activeProxyURL = proxy?.url
        let p = Self.makeSignalProcess(cli, ["jsonRpc", "--receive-mode=manual"], proxy: proxy)
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        daemonProcess = p
        daemonStdin = inPipe.fileHandleForWriting
        receiveSubscriptionID = nil
        lastReceiveActivityAt = Date()

        let outBuffer = LineBuffer()
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            for lineData in outBuffer.appendLines(chunk) where !lineData.isEmpty {
                Task { @MainActor [weak self] in
                    self?.handleRPCLine(lineData)
                }
            }
        }

        let errBuffer = LineBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            for lineData in errBuffer.appendLines(chunk) where !lineData.isEmpty {
                guard let text = String(data: lineData, encoding: .utf8) else { continue }
                Task { @MainActor [weak self] in
                    self?.handleStderrLine(text)
                }
            }
        }

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            p.terminationHandler = { [weak self] proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                let status = proc.terminationStatus
                let reason = proc.terminationReason.rawValue
                Task { @MainActor [weak self] in
                    Self.log("daemon: exited status=\(status) reason=\(reason)")
                    if self?.daemonProcess === proc {
                        self?.terminateDaemonProcess()
                    }
                    done.resume()
                }
            }
            do {
                try ShellEnvironment.runService(p)
                if let acc = self.account, !acc.isEmpty {
                    Task { @MainActor [weak self] in
                        guard let self, self.daemonProcess === p else { return }
                        if ensureGroup {
                            await self.ensureNotchiGroup()
                        }
                        guard self.daemonProcess === p else { return }
                        await self.ensureReceiveSubscription(reason: "startup")
                    }
                }
            } catch {
                Self.log("daemon: launch failed error=\(error.localizedDescription)")
                self.terminateDaemonProcess()
                done.resume()
            }
        }
    }

    // MARK: - Proxy Support

    /// Builds a `signal-cli` process configured with Java/GraalVM proxy system
    /// properties. `signal-cli`'s underlying `libsignal` ignores `HTTP(S)_PROXY`
    /// and macOS system proxy settings, so HTTP/SOCKS proxies must be passed as
    /// `-D...` properties (leading CLI args for Homebrew's GraalVM native binary,
    /// or `JAVA_OPTS` for JVM wrapper script installs).
    private static func makeSignalProcess(_ cli: String, _ arguments: [String],
                                          proxy: ProxyConfig.Resolved?) -> Process {
        let props = proxyProperties(for: proxy)
        guard !props.isEmpty else {
            return ShellEnvironment.makeProcess(cli, arguments)
        }
        if isShellScript(cli) {
            let p = ShellEnvironment.makeProcess(cli, arguments)
            var env = p.environment ?? [:]
            let existing = env["JAVA_OPTS"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let joined = props.joined(separator: " ")
            env["JAVA_OPTS"] = existing.isEmpty ? joined : "\(existing) \(joined)"
            p.environment = env
            return p
        }
        return ShellEnvironment.makeProcess(cli, props + arguments)
    }

    private static func proxyProperties(for proxy: ProxyConfig.Resolved?) -> [String] {
        guard let proxy,
              let url = URL(string: proxy.url),
              let host = url.host, !host.isEmpty
        else { return [] }
        let port = url.port ?? (proxy.isSOCKS ? 1080 : 80)
        var props: [String] = []
        if proxy.isSOCKS {
            props.append("-DsocksProxyHost=\(host)")
            props.append("-DsocksProxyPort=\(port)")
            if let user = url.user, !user.isEmpty {
                props.append("-Djava.net.socks.username=\(user)")
            }
            if let pass = url.password, !pass.isEmpty {
                props.append("-Djava.net.socks.password=\(pass)")
            }
        } else {
            props.append("-Dhttp.proxyHost=\(host)")
            props.append("-Dhttp.proxyPort=\(port)")
            props.append("-Dhttps.proxyHost=\(host)")
            props.append("-Dhttps.proxyPort=\(port)")
            if let user = url.user, !user.isEmpty {
                props.append("-Dhttp.proxyUser=\(user)")
                props.append("-Dhttps.proxyUser=\(user)")
            }
            if let pass = url.password, !pass.isEmpty {
                props.append("-Dhttp.proxyPassword=\(pass)")
                props.append("-Dhttps.proxyPassword=\(pass)")
            }
        }
        return props
    }

    private static func isShellScript(_ path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 2), head.count == 2 else { return false }
        return head[0] == 0x23 && head[1] == 0x21 // "#!"
    }

    private func startWatchingSystemProxy() {
        guard proxyStore == nil else { return }
        var context = SCDynamicStoreContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "com.notchglass.signal.proxy" as CFString, { _, _, _ in
            Task { @MainActor in
                SignalBridge.shared.reloadForProxyChange()
            }
        }, &context) else { return }
        SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/Proxies" as CFString] as CFArray, nil)
        SCDynamicStoreSetDispatchQueue(store, DispatchQueue.main)
        proxyStore = store
    }

    private func stopWatchingSystemProxy() {
        proxyReloadTask?.cancel()
        proxyReloadTask = nil
        if let store = proxyStore {
            SCDynamicStoreSetDispatchQueue(store, nil)
            proxyStore = nil
        }
    }

    // MARK: - Receive Subscription Health & Recovery

    /// Tears down any existing `subscribeReceive` subscription and creates a
    /// fresh one so `signal-cli` opens a new Signal WebSocket and drains any
    /// messages queued behind a dead proxy tunnel. Falls back to restarting the
    /// daemon if the RPC itself fails or times out.
    private func ensureReceiveSubscription(reason: String) async {
        guard let account, !account.isEmpty, daemonProcess?.isRunning == true else { return }
        guard !refreshingReceive else { return }
        refreshingReceive = true
        defer { refreshingReceive = false }

        if let existing = receiveSubscriptionID {
            receiveSubscriptionID = nil
            let unsub = await rpc("unsubscribeReceive", [
                "account": account,
                "subscription": existing,
            ], timeoutSeconds: 10)
            if let err = unsub["error"] as? [String: Any] {
                let msg = (err["message"] as? String) ?? "unknown"
                Self.log("receive: unsubscribe id=\(existing) failed (\(msg)) reason=\(reason)")
            }
        }

        guard daemonProcess?.isRunning == true else { return }
        let sub = await rpc("subscribeReceive", ["account": account], timeoutSeconds: 15)
        if let id = (sub["result"] as? NSNumber)?.intValue {
            receiveSubscriptionID = id
            let now = Date()
            lastReceiveActivityAt = now
            lastReceiveRefreshAt = now
            Self.log("receive: subscribed id=\(id) reason=\(reason)")
        } else {
            let msg = ((sub["error"] as? [String: Any])?["message"] as? String) ?? "unknown"
            Self.log("receive: subscribe failed (\(msg)) reason=\(reason), restarting daemon")
            if daemonTask != nil {
                startDaemon(ensureGroup: isPaired, reason: "subscribeFailed")
            }
        }
    }

    private func scheduleReceiveRefresh(reason: String, delaySeconds: Double) {
        guard isPaired, daemonProcess?.isRunning == true else { return }
        receiveRefreshTask?.cancel()
        receiveRefreshTask = Task { @MainActor [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            await self.ensureReceiveSubscription(reason: reason)
        }
    }

    /// Periodically refreshes the receive subscription when no incoming Signal
    /// traffic (messages, receipts, sync events) has arrived for 15 minutes,
    /// recovering from proxies that silently drop idle WebSockets.
    private func startReceiveWatchdog() {
        receiveWatchdogTask?.cancel()
        receiveWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.isPaired, self.daemonProcess?.isRunning == true else { continue }
                let idle = Date().timeIntervalSince(self.lastReceiveActivityAt)
                if self.receiveSubscriptionID == nil {
                    await self.ensureReceiveSubscription(reason: "watchdogMissing")
                } else if idle >= Self.receiveIdleRefreshSeconds {
                    await self.ensureReceiveSubscription(reason: "idleWatchdog")
                }
            }
        }
    }

    private func startWatchingWakeAndNetwork() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReceiveRefresh(reason: "wake", delaySeconds: 3)
                }
            }
        }
        if networkMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let ifaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
                let sig = "\(path.status)-\(ifaces)"
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let prev = self.lastNetworkSignature
                    self.lastNetworkSignature = sig
                    guard let prev, prev != sig, path.status == .satisfied else { return }
                    self.scheduleReceiveRefresh(reason: "networkChange", delaySeconds: 3)
                }
            }
            monitor.start(queue: DispatchQueue(label: "com.notchglass.signal.network"))
            networkMonitor = monitor
        }
    }

    private func stopWatchingWakeAndNetwork() {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let monitor = networkMonitor {
            monitor.cancel()
            networkMonitor = nil
        }
        lastNetworkSignature = nil
    }

    private func handleStderrLine(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lower = trimmed.lowercased()
        let isDiagnostic = trimmed.hasPrefix("WARN ") || trimmed.hasPrefix("ERROR ")
            || lower.contains("exception") || lower.contains("websocket")
            || lower.contains("timeout") || lower.contains("connection reset")
            || lower.contains("broken pipe") || lower.contains("unable to connect")
        if isDiagnostic {
            Self.log("stderr: \(String(trimmed.prefix(300)))")
        }
        let isStreamFailure = lower.contains("websocket") && (lower.contains("closed") || lower.contains("error") || lower.contains("fail") || lower.contains("disconnect") || lower.contains("timeout"))
            || lower.contains("connection reset") || lower.contains("broken pipe")
            || lower.contains("sockettimeoutexception")
        if isStreamFailure,
           Date().timeIntervalSince(lastReceiveRefreshAt) >= Self.stderrRefreshCooldownSeconds {
            scheduleReceiveRefresh(reason: "stderr", delaySeconds: 3)
        }
    }

    // MARK: - Dedicated "Notchi" Chat (Solo Group + Two-Eyes Avatar)

    /// Which Signal group is the Notchi chat.
    ///
    /// The answer used to live only on this Mac (`SignalNotchiGroupID`) and,
    /// when that was missing, was guessed from the group's name. Relinking
    /// cleared the saved id, a renamed chat no longer matched "Notchi", and a
    /// list taken before Signal finished syncing the groups looked empty. Each
    /// of those made a new group, and the chat the user kept writing in was
    /// silently ignored: one account ended up with five "Notchi" groups while
    /// its messages went to a sixth, renamed "Nono".
    ///
    /// Now the identity lives in Signal, on the group itself: every chat Notchi
    /// makes or adopts carries `chatMarker` at the end of its description,
    /// which the user does not see and which survives renaming, relinking,
    /// reinstalling and moving to another Mac. The rules:
    ///
    ///  1. The saved chat, when it is listed and the user is its only member.
    ///  2. Otherwise a marked chat (the newest), or on a first setup an
    ///     unmarked solo group named "Notchi" from an older version. Either is
    ///     marked when adopted.
    ///  3. A new chat only when nothing is known to exist: a first setup with
    ///     no candidate, or a saved chat the user left, blocked or shared.
    ///  4. Anything else (no list, or a saved chat that is not listed after a
    ///     sync) is an error shown in Settings. No chat is created on a guess.
    ///
    /// Incoming messages are taken from every Notchi chat (`knownChats`), and
    /// the chat the user last wrote in becomes the one Notchi writes to, so a
    /// leftover duplicate never swallows messages.
    ///
    /// `forceCreate`: the send path found the saved chat gone; make a new one.
    private func ensureNotchiGroup(forceCreate: Bool = false) async {
        guard let account, !account.isEmpty else { return }
        let shouldAnnounce = announceReadyOnConnect
        announceReadyOnConnect = false
        if shouldAnnounce || notchiGroupID == nil { settingUpChat = true }
        defer { settingUpChat = false }

        if !forceCreate {
            let saved = notchiGroupID
            // Groups reach a newly linked Mac through Signal's storage sync,
            // some seconds after the link. When the chat is not listed yet,
            // ask the phone for a sync and look again for up to half a minute.
            var groups: [[String: Any]]?
            for attempt in 0..<7 {
                let listed = await rpc("listGroups", ["account": account], timeoutSeconds: 30)
                if listed["error"] == nil, let result = listed["result"] as? [[String: Any]] {
                    groups = result
                    let found = saved.map { id in result.contains { Self.groupID($0) == id } }
                        ?? result.contains(where: { Self.isMarked($0) || Self.isLegacyNotchi($0) })
                    if found { break }
                }
                if attempt == 0 { _ = await rpc("sendSyncRequest", ["account": account], timeoutSeconds: 15) }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
            }

            guard let groups else {
                Self.log("ensureGroup: listGroups failed")
                state = .failed(L("signal.chatMissing"))
                return
            }
            let savedEntry = groups.first { Self.groupID($0) == saved }
            knownChats = Set(groups.filter { g in
                Self.isActiveSolo(g) && (Self.isMarked(g) || Self.isLegacyNotchi(g) || Self.groupID(g) == saved)
            }.compactMap(Self.groupID))
            Self.log("ensureGroup: listed=\(groups.count) saved=\(saved ?? "nil") savedListed=\(savedEntry != nil) savedActive=\(savedEntry.map(Self.isActiveSolo) ?? false) chats=\(knownChats.count)")

            // 1. The saved chat.
            if let saved, let g = savedEntry, Self.isActiveSolo(g) {
                await adoptChat(saved, g, announce: shouldAnnounce)
                return
            }
            // 2. A marked chat, or on a first setup an older "Notchi" chat.
            if let g = groups.last(where: { Self.isActiveSolo($0) && Self.isMarked($0) })
                ?? (saved == nil ? groups.last(where: Self.isLegacyNotchi) : nil),
               let id = Self.groupID(g) {
                await adoptChat(id, g, announce: shouldAnnounce)
                return
            }
            // 4. The saved chat is not listed even after a sync: it may still
            // exist on the phone, and a new one would make two.
            if saved != nil, savedEntry == nil {
                Self.log("ensureGroup: saved chat not listed, nothing created")
                state = .failed(L("signal.chatMissing"))
                return
            }
            // 3. Nothing exists: first setup, or the user left the saved chat.
        }

        var params: [String: Any] = [
            "account": account,
            "name": BotName.current,
            "description": L("telegram.description") + Self.chatMarker,
        ]
        let avatarID = BotAvatar.shared.id
        let avatarURL = renderNotchiAvatarFile()
        if let avatarURL { params["avatar"] = avatarURL.path }
        Self.log("ensureGroup: creating a new chat (forceCreate=\(forceCreate))")
        let created = await rpc("updateGroup", params, timeoutSeconds: 30)
        if let avatarURL { try? FileManager.default.removeItem(at: avatarURL) }
        if let result = created["result"] as? [String: Any],
           let groupID = result["groupId"] as? String, !groupID.isEmpty {
            notchiGroupID = groupID
            writtenChatName = params["name"] as? String ?? BotName.standard
            knownChats.insert(groupID)
            if case .failed = state { state = .connected(account: account) }
            avatarWritten(avatarID)
            if !forceCreate {
                // Send a short connected message so the new chat immediately appears
                // in Signal's conversation list on the phone.
                _ = await sendNoteToSelf(L("telegram.paired"))
            }
        } else {
            Self.log("ensureGroup: create failed")
            state = .failed(L("signal.chatMissing"))
        }
    }

    /// Makes `id` the chat Notchi writes to, and marks it in Signal when it
    /// does not carry the marker yet.
    private func adoptChat(_ id: String, _ group: [String: Any], announce: Bool) async {
        guard let account else { return }
        notchiGroupID = id
        knownChats.insert(id)
        if !Self.isMarked(group) {
            let description = (group["description"] as? String) ?? ""
            let resp = await rpc("updateGroup", [
                "account": account,
                "groupId": id,
                "description": description + Self.chatMarker,
            ], timeoutSeconds: 30)
            Self.log("ensureGroup: marked \(id) ok=\(resp["error"] == nil)")
        }
        await syncChatName(id, group)
        if [BotName.standard, writtenChatName].contains(group["name"] as? String ?? ""),
           avatarIsStale {
            await refreshGroupAvatar(groupID: id)
        }
        if case .failed = state { state = .connected(account: account) }
        if announce {
            _ = await sendNoteToSelf(L("telegram.paired"))
        }
    }

    /// The name this app last gave the chat. A chat with another name was
    /// renamed by the user in Signal and keeps that name.
    private var writtenChatName: String {
        get { UserDefaults.standard.string(forKey: "SignalChatWrittenName") ?? BotName.standard } // internal-state: last name written to the Signal chat
        set { UserDefaults.standard.set(newValue, forKey: "SignalChatWrittenName") } // internal-state: last name written to the Signal chat
    }

    /// Gives the chat the bot's current name.
    private func syncChatName(_ id: String, _ group: [String: Any]) async {
        let name = BotName.current
        guard let account, name != writtenChatName,
              (group["name"] as? String) == writtenChatName else { return }
        let resp = await rpc("updateGroup", ["account": account, "groupId": id, "name": name], timeoutSeconds: 30)
        if resp["error"] == nil { writtenChatName = name }
        Self.log("syncChatName: ok=\(resp["error"] == nil)")
    }

    /// The bot was renamed. When Signal is off, `adoptChat` does this on the
    /// next connect.
    func botNameChanged() async {
        guard case .connected = state, let account, let id = notchiGroupID else { return }
        let listed = await rpc("listGroups", ["account": account], timeoutSeconds: 30)
        guard let group = (listed["result"] as? [[String: Any]])?.first(where: { Self.groupID($0) == id }) else { return }
        await syncChatName(id, group)
    }

    /// Whether a message in group `gid` is for Notchi. A Notchi chat other
    /// than the saved one becomes the saved one: replies go where the user
    /// wrote.
    private func takesChat(_ gid: String) -> Bool {
        if gid == notchiGroupID { return true }
        guard knownChats.contains(gid) else { return false }
        Self.log("receive: user wrote in Notchi chat \(gid); it is now the chat Notchi writes to")
        notchiGroupID = gid
        return true
    }

    /// Invisible characters (INVISIBLE SEPARATOR, INVISIBLE PLUS, INVISIBLE
    /// SEPARATOR) at the end of a Notchi chat's description.
    private static let chatMarker = "\u{2063}\u{2064}\u{2063}"

    private static func groupID(_ g: [String: Any]) -> String? {
        (g["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func isActiveSolo(_ g: [String: Any]) -> Bool {
        let isMember = g["isMember"] as? Bool ?? false
        let isBlocked = g["isBlocked"] as? Bool ?? false
        guard isMember, !isBlocked else { return false }
        return (g["members"] as? [[String: Any]] ?? []).count <= 1
    }

    private static func isMarked(_ g: [String: Any]) -> Bool {
        ((g["description"] as? String) ?? "").contains(chatMarker)
    }

    /// A chat made by a version before the marker: solo and still named
    /// "Notchi".
    private static func isLegacyNotchi(_ g: [String: Any]) -> Bool {
        isActiveSolo(g) && (g["name"] as? String) == "Notchi"
    }

    /// The picture this app last gave the chat; empty is the eyes.
    private static let writtenAvatarKey = "SignalChatWrittenAvatar"

    private var avatarIsStale: Bool {
        UserDefaults.standard.integer(forKey: Self.avatarVersionKey) < Self.currentAvatarVersion // internal-state: avatar render version
            || (UserDefaults.standard.string(forKey: Self.writtenAvatarKey) ?? "") != BotAvatar.shared.id // internal-state: last picture written to the Signal chat
    }

    private func avatarWritten(_ id: String) {
        UserDefaults.standard.set(Self.currentAvatarVersion, forKey: Self.avatarVersionKey) // internal-state: avatar render version
        UserDefaults.standard.set(id, forKey: Self.writtenAvatarKey) // internal-state: last picture written to the Signal chat
    }

    /// The bot got another picture. When Signal is off, `adoptChat` does this
    /// on the next connect.
    func botAvatarChanged() async {
        guard case .connected = state, let id = notchiGroupID, avatarIsStale else { return }
        await refreshGroupAvatar(groupID: id)
    }

    private func refreshGroupAvatar(groupID: String) async {
        let avatarID = BotAvatar.shared.id
        guard let account, !account.isEmpty, let avatarURL = renderNotchiAvatarFile() else { return }
        defer { try? FileManager.default.removeItem(at: avatarURL) }
        let resp = await rpc("updateGroup", [
            "account": account,
            "groupId": groupID,
            "avatar": avatarURL.path,
        ], timeoutSeconds: 30)
        if resp["error"] == nil { avatarWritten(avatarID) }
    }

    /// Renders the user's picture, or the two-eyes mark (`NotchiMarkEyes`) on black,
    /// as a 320×320 JPEG for the Signal avatar. Forces dark appearance so
    /// `NotchiMarkPose.ink` is always crisp white regardless of macOS Light Mode.
    private func renderNotchiAvatarFile() -> URL? {
        let side: CGFloat = 320
        let renderer = ImageRenderer(content:
            ZStack {
                if let picture = BotAvatar.shared.image {
                    Color.white
                    Image(decorative: picture, scale: 1).resizable().scaledToFill()
                } else {
                    Color.black
                    NotchiMarkEyes(pose: NotchiMarkPose(), eyeHeight: 105)
                }
            }
            .frame(width: side, height: side)
            .environment(\.colorScheme, .dark))
        renderer.scale = 1
        guard let cg = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: cg)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.82])
        else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchi-signal-avatar-\(UUID().uuidString).jpg")
        guard (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    private func handleRPCLine(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        // Response to an outgoing RPC request
        if let id = (json["id"] as? NSNumber)?.intValue, let cont = pendingRPC.removeValue(forKey: id) {
            cont.resume(returning: json)
            return
        }
        // Incoming notification
        if json["method"] as? String == "receive", let params = json["params"] as? [String: Any] {
            handleReceive(params)
        }
    }

    @discardableResult
    private func rpc(_ method: String, _ params: [String: Any], timeoutSeconds: UInt64 = 20) async -> [String: Any] {
        guard let stdin = daemonStdin, daemonProcess?.isRunning == true else {
            return ["error": ["message": "daemon not running"]]
        }
        let id = nextRpcID
        nextRpcID += 1
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            return ["error": ["message": "encode failed"]]
        }
        data.append(0x0A)

        return await withCheckedContinuation { cont in
            pendingRPC[id] = cont
            do {
                try stdin.write(contentsOf: data)
            } catch {
                if let c = pendingRPC.removeValue(forKey: id) {
                    c.resume(returning: ["error": ["message": error.localizedDescription]])
                }
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                if let c = self?.pendingRPC.removeValue(forKey: id) {
                    c.resume(returning: ["error": ["message": "timeout"]])
                }
            }
        }
    }

    // MARK: - Sending Messages

    @discardableResult
    private func sendStyled(_ styled: SignalStyledText, attachments: [String] = [],
                            quoteTimestamp: Int64? = nil,
                            linkPreview: SignalLinkPreview? = nil,
                            allowGroupRecreate: Bool = true) async -> Int64? {
        await sendNoteToSelf(
            styled.text,
            attachments: attachments,
            quoteTimestamp: quoteTimestamp,
            textStyles: styled.rpcStyles,
            linkPreview: linkPreview,
            allowGroupRecreate: allowGroupRecreate
        )
    }

    @discardableResult
    private func sendNoteToSelf(_ text: String, attachments: [String] = [],
                                quoteTimestamp: Int64? = nil,
                                textStyles: [String] = [],
                                linkPreview: SignalLinkPreview? = nil,
                                allowGroupRecreate: Bool = true) async -> Int64? {
        #if DEBUG
        if let checkSent { checkSent(text, quoteTimestamp); return Int64(Date().timeIntervalSince1970 * 1000) }
        #endif
        guard let account else { return nil }
        var params: [String: Any] = ["account": account, "message": text]
        if let groupID = notchiGroupID, !groupID.isEmpty {
            params["groupId"] = groupID
            params["notifySelf"] = true
        } else if supportsNoteToSelf {
            params["noteToSelf"] = true
        } else {
            params["recipient"] = [account]
        }
        if !attachments.isEmpty { params["attachments"] = attachments }
        if let quoteTimestamp, quoteTimestamp > 0 {
            params["quoteTimestamp"] = quoteTimestamp
            params["quoteAuthor"] = account
        }
        let hadRichParams: Bool
        if !textStyles.isEmpty {
            params["textStyle"] = textStyles
        }
        if let preview = linkPreview, !preview.url.isEmpty, text.contains(preview.url) {
            params["previewUrl"] = preview.url
            params["previewTitle"] = preview.title.isEmpty ? preview.url : preview.title
            if let desc = preview.description, !desc.isEmpty {
                params["previewDescription"] = desc
            }
        }
        hadRichParams = params["textStyle"] != nil || params["previewUrl"] != nil

        var response = await rpc("send", params)
        // If sending to the Notchi group failed because the group itself is gone
        // or invalid (not a transient network/timeout error), recreate a fresh
        // Notchi group and retry once.
        if let error = response["error"] as? [String: Any],
           notchiGroupID != nil, allowGroupRecreate,
           Self.isGroupInvalidError(error) {
            await ensureNotchiGroup(forceCreate: true)
            if let freshGroup = notchiGroupID, !freshGroup.isEmpty {
                params["groupId"] = freshGroup
                params.removeValue(forKey: "quoteTimestamp")
                params.removeValue(forKey: "quoteAuthor")
                response = await rpc("send", params)
            }
        }
        if response["error"] != nil, notchiGroupID == nil, supportsNoteToSelf {
            // Older signal-cli versions expect `recipient: [self]` instead of `noteToSelf: true`.
            supportsNoteToSelf = false
            params.removeValue(forKey: "noteToSelf")
            params["recipient"] = [account]
            response = await rpc("send", params)
        }
        if response["error"] != nil, hadRichParams {
            // Fall back to plain text if signal-cli rejects textStyle or previewUrl.
            params.removeValue(forKey: "textStyle")
            params.removeValue(forKey: "previewUrl")
            params.removeValue(forKey: "previewTitle")
            params.removeValue(forKey: "previewDescription")
            response = await rpc("send", params)
        }
        if let error = response["error"] as? [String: Any] {
            let msg = (error["message"] as? String) ?? "unknown"
            Self.log("send: failed error=\(String(msg.prefix(200)))")
        }
        if let result = response["result"] as? [String: Any],
           let ts = (result["timestamp"] as? NSNumber)?.int64Value {
            if let results = result["results"] as? [[String: Any]] {
                let failures = results.compactMap { item -> String? in
                    let t = (item["type"] as? String) ?? ""
                    return (t.isEmpty || t == "SUCCESS") ? nil : t
                }
                if !failures.isEmpty {
                    Self.log("send: partial/delivery failure ts=\(ts) types=\(failures)")
                }
            }
            recordSentTimestamp(ts)
            return ts
        }
        return nil
    }

    private static func isGroupInvalidError(_ error: [String: Any]) -> Bool {
        let msg = ((error["message"] as? String) ?? "").lowercased()
        // Only errors that say the chat itself is gone. A permission or
        // network error is not one, and must not make a new chat.
        let hints = ["group not found", "unknown group", "not a member", "invalid group"]
        return hints.contains(where: { msg.contains($0) })
    }

    private func sendTyping() async {
        guard let account else { return }
        if let groupID = notchiGroupID, !groupID.isEmpty {
            _ = await rpc("sendTyping", ["account": account, "groupId": groupID])
        } else {
            _ = await rpc("sendTyping", ["account": account, "recipient": [account]])
        }
    }

    private func sendReaction(emoji: String, targetTimestamp: Int64) async {
        guard let account, targetTimestamp > 0 else { return }
        var params: [String: Any] = [
            "account": account,
            "emoji": emoji,
            "targetAuthor": account,
            "targetTimestamp": targetTimestamp,
        ]
        if let groupID = notchiGroupID, !groupID.isEmpty {
            params["groupId"] = groupID
            params["notifySelf"] = true
        } else {
            params["recipient"] = [account]
        }
        _ = await rpc("sendReaction", params)
    }

    private func recordSentTimestamp(_ ts: Int64) {
        sentTimestamps.insert(ts)
        var saved = UserDefaults.standard.array(forKey: Self.sentTimestampsKey) as? [NSNumber] ?? []
        saved.append(NSNumber(value: ts))
        if saved.count > Self.sentTimestampsCap {
            saved = Array(saved.suffix(Self.sentTimestampsCap))
            sentTimestamps = Set(saved.map(\.int64Value))
        }
        UserDefaults.standard.set(saved, forKey: Self.sentTimestampsKey)
    }

    // MARK: - Receiving & Routing

    private struct IncomingAttachment {
        let id: String
        let contentType: String
        let filename: String?
    }

    private struct IncomingMessage {
        let timestamp: Int64
        let text: String
        let attachments: [IncomingAttachment]
        let quoteTimestamp: Int64?
        let quoteText: String?
    }

    private func handleReceive(_ params: [String: Any]) {
        lastReceiveActivityAt = Date()
        // In `--receive-mode=manual`, notifications arrive wrapped as
        // `{subscription: N, result: {envelope: {...}, account: "..."}}`.
        let payload = (params["result"] as? [String: Any]) ?? params
        guard let account, let envelope = payload["envelope"] as? [String: Any] else {
            Self.log("receive: no account or envelope")
            return
        }
        if let receiveAccount = (payload["account"] as? String) ?? (params["account"] as? String),
           receiveAccount != account {
            Self.log("receive: other account")
            return
        }
        Self.log("receive: keys=\(envelope.keys.sorted()) saved=\(notchiGroupID ?? "nil")")

        // 1. Linked device sync: messages sent from the user's phone arrive as
        //    syncMessage.sentMessage.
        if let sync = envelope["syncMessage"] as? [String: Any],
           let sent = sync["sentMessage"] as? [String: Any] {
            if let group = sent["groupInfo"] as? [String: Any],
               let gid = group["groupId"] as? String {
                guard takesChat(gid) else {
                    Self.log("receive: sync sent to other group \(gid), dropped")
                    return
                }
                if (group["type"] as? String)?.uppercased() == "QUIT" {
                    knownChats.remove(gid)
                    self.notchiGroupID = nil
                    return
                }
                if let msg = parseMessageBody(sent) { Self.log("receive: taken"); enqueue(msg) }
                else { Self.log("receive: empty or own message, dropped") }
                return
            }
            // Fallback to Note-to-Self only when no dedicated Notchi group is set up.
            guard notchiGroupID == nil else { return }
            let destNum = (sent["destinationNumber"] as? String) ?? (sent["destination"] as? String)
            let destUUID = sent["destinationUuid"] as? String
            let isSelf = (destNum == account) || (accountUUID != nil && destUUID == accountUUID)
            guard isSelf else { return }
            if let msg = parseMessageBody(sent) { enqueue(msg) }
            return
        }

        // 2. Direct dataMessage from self (group or Note-to-Self depending on signal-cli version).
        if let data = envelope["dataMessage"] as? [String: Any] {
            let srcNum = (envelope["sourceNumber"] as? String) ?? (envelope["source"] as? String)
            let srcUUID = envelope["sourceUuid"] as? String
            let isSelf = (srcNum == account) || (accountUUID != nil && srcUUID == accountUUID)
            guard isSelf else { return }
            if let group = data["groupInfo"] as? [String: Any],
               let gid = group["groupId"] as? String {
                guard takesChat(gid) else {
                    Self.log("receive: data to other group \(gid), dropped")
                    return
                }
            } else {
                guard notchiGroupID == nil else { return }
            }
            if let msg = parseMessageBody(data, fallbackTimestamp: (envelope["timestamp"] as? NSNumber)?.int64Value) {
                enqueue(msg)
            }
        }
    }

    private func parseMessageBody(_ body: [String: Any], fallbackTimestamp: Int64? = nil) -> IncomingMessage? {
        guard let ts = (body["timestamp"] as? NSNumber)?.int64Value ?? fallbackTimestamp else { return nil }
        // Loop guard: skip anything Notchi itself sent.
        if sentTimestamps.contains(ts) { return nil }

        let text = (body["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAttachments = body["attachments"] as? [[String: Any]] ?? []
        let attachments: [IncomingAttachment] = rawAttachments.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            let ct = (item["contentType"] as? String) ?? "application/octet-stream"
            return IncomingAttachment(id: id, contentType: ct, filename: item["filename"] as? String)
        }
        guard !text.isEmpty || !attachments.isEmpty else { return nil }

        let quote = body["quote"] as? [String: Any]
        let quoteTS = (quote?["id"] as? NSNumber)?.int64Value
        let quoteText = quote?["text"] as? String

        return IncomingMessage(timestamp: ts, text: text, attachments: attachments,
                               quoteTimestamp: quoteTS, quoteText: quoteText)
    }

    #if DEBUG
    /// Takes what would be sent, in place of Signal. Only `FeatureSelfCheck` sets it.
    var checkSent: ((_ text: String, _ replyTo: Int64?) -> Void)?

    func checkReceive(_ text: String, file: String? = nil, at timestamp: Int64) {
        enqueue(IncomingMessage(timestamp: timestamp, text: text,
                                attachments: file.map { [IncomingAttachment(id: $0, contentType: "text/plain", filename: "sample.txt")] } ?? [],
                                quoteTimestamp: nil, quoteText: nil))
    }
    #endif

    private func enqueue(_ message: IncomingMessage) {
        // 1. If a tool/model question is awaiting an answer, route this reply directly to it.
        if let q = activeQuestion, message.attachments.isEmpty, !message.text.isEmpty {
            activeQuestion = nil
            let chosen: String
            if let idx = Int(message.text), q.options.indices.contains(idx - 1) {
                chosen = q.options[idx - 1]
            } else {
                chosen = message.text
            }
            model?.chooseUserOption(chosen, questionID: q.id)
            if let thread = defaultThread() {
                TelegramBridge.shared.mirrorSignalMessage(threadID: thread, text: message.text, images: [])
            }
            return
        }

        // 2. Commands run immediately without waiting for burst merge.
        if message.attachments.isEmpty, let (cmd, rest) = Self.command(in: message.text) {
            if handleCommand(cmd, rest: rest, message: message) { return }
        }

        // 3. Armed bare command / folder pick / action pick takes the next message.
        if let mode = pendingMode, message.attachments.isEmpty, !message.text.isEmpty {
            pendingMode = nil
            Task { await runPendingMode(mode, text: message.text, replyTo: message.timestamp) }
            return
        }

        // 4. Reply to an Agent report continues that Agent session.
        if let qts = message.quoteTimestamp, let taskID = agentReports[qts],
           message.attachments.isEmpty, !message.text.isEmpty {
            Task { await continueAgent(taskID: taskID, prompt: message.text, replyTo: message.timestamp) }
            return
        }

        // 5. If a round is answering Signal on the target thread, steer it instead of
        //    queuing, unless earlier messages are still waiting for their turn.
        let quotedThread = message.quoteTimestamp.flatMap { threadForTimestamp($0) }
        let targetThread = model?.channelThread(quotedThread) ?? quotedThread ?? defaultThread()
        if let targetThread, let model, model.liveThread(targetThread) != nil, answering.contains(targetThread),
           burstQueue.isEmpty, waiting[lane(for: quotedThread), default: 0] == 0,
           message.attachments.isEmpty, !message.text.isEmpty {
            let tag = Int(message.timestamp % Int64(Int.max))
            let quote = message.quoteText.flatMap(Self.clippedQuote)
            let steer = quote.map { "[Replying to: \($0)]\n\n\(message.text)" } ?? message.text
            if model.steer(threadID: targetThread, text: steer, tag: tag) {
                steered[targetThread, default: [:]][tag, default: []].append(message)
                TelegramBridge.shared.mirrorSignalMessage(threadID: targetThread, text: message.text, images: [])
                return
            }
        }

        burstQueue.append(message)
        burstFlush?.cancel()
        burstFlush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.burstWait)
            guard !Task.isCancelled, let self else { return }
            let batch = self.burstQueue
            self.burstQueue.removeAll()
            self.burstFlush = nil
            guard !batch.isEmpty else { return }
            self.dispatch(batch)
        }
    }

    private static func clippedQuote(_ raw: String) -> String? {
        let quote = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return nil }
        let limit = NotchModel.replyQuoteLimit
        return quote.count > limit ? String(quote.prefix(limit)) + "…" : quote
    }

    private func dispatch(_ batch: [IncomingMessage], action: PromptShortcut? = nil) {
        let repliedThread = batch.compactMap { $0.quoteTimestamp.flatMap { threadForTimestamp($0) } }.first
        let laneKey = lane(for: repliedThread)
        let previous = chains[laneKey]
        waiting[laneKey, default: 0] += 1
        chains[laneKey] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.answer(batch, repliedThread: repliedThread, action: action, lane: laneKey)
        }
    }

    /// Messages that land in the same thread wait in one line.
    private func lane(for thread: UUID?) -> String {
        guard let thread, let model else { return "main" }
        let target = model.channelThread(thread)
        return target == model.channelThread(defaultThread()) ? "main" : target?.uuidString ?? "main"
    }

    // MARK: - Answering via NotchModel

    /// `lane` is the line the batch waited in; `mirrored` says that Telegram
    /// already has its text.
    private func answer(_ batch: [IncomingMessage], repliedThread: UUID?,
                        action: PromptShortcut? = nil, lane: String? = nil, mirrored: Bool = false) async {
        var queued = lane
        func leaveQueue() {
            if let lane = queued { waiting[lane, default: 1] -= 1 }
            queued = nil
        }
        defer { leaveQueue() }
        guard let model, let last = batch.last else { return }

        var textParts: [String] = []
        var images: [NSImage] = []

        // Also when the thread is known: the main thread holds every matter, so
        // the thread alone does not say which message this answers.
        if let clipped = batch.lazy.compactMap({ $0.quoteText.flatMap(Self.clippedQuote) }).first {
            textParts.append("[Replying to: \(clipped)]")
        }

        for msg in batch {
            if !msg.text.isEmpty { textParts.append(msg.text) }
            for att in msg.attachments {
                guard let url = Self.attachmentURL(id: att.id) else { continue }
                let ct = att.contentType.lowercased()
                if ct.hasPrefix("image/"), let img = NSImage(contentsOf: url) {
                    images.append(img)
                } else if ct.hasPrefix("video/") {
                    let stills = await TelegramBridge.frames(of: url, count: 4)
                    images.append(contentsOf: stills)
                    if let transcript = await TelegramBridge.transcript(of: url) {
                        textParts.append(transcript)
                    } else if stills.isEmpty {
                        textParts.append("[Video]")
                    }
                } else if ct.hasPrefix("audio/") {
                    if let transcript = await TelegramBridge.transcript(of: url) {
                        textParts.append(transcript)
                    } else {
                        textParts.append("[Voice message]")
                    }
                } else if let docText = Self.readTextAttachment(url, filename: att.filename) {
                    textParts.append(docText)
                }
            }
        }

        let sentText = textParts.filter { !$0.hasPrefix("[Replying to: ") }
            .joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var question = textParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty || !images.isEmpty else {
            _ = await sendNoteToSelf(L("signal.unsupported"), quoteTimestamp: last.timestamp)
            return
        }
        if let action {
            question = """
            \(action.prompt.trimmingCharacters(in: .whitespacesAndNewlines))

            <selected_text>
            \(question)
            </selected_text>
            """
        }

        // The thread can be answering the Mac, or a message from another lane.
        let existingThread = await model.freeChannelThread { action != nil ? nil : (repliedThread ?? defaultThread()) }
        leaveQueue()
        let previousAnswer = existingThread.flatMap { id in
            model.history.first(where: { $0.id == id })?.conversation.last(where: { $0.role == "assistant" })?.text
        } ?? ""

        guard let round = model.runChannelRound(
            threadID: existingThread,
            question: question,
            images: images,
            origin: .signal,
            pin: action?.pin
        ) else {
            _ = await sendNoteToSelf(L("signal.failed"), quoteTimestamp: last.timestamp)
            return
        }
        let threadID = round.thread

        if !mirrored { TelegramBridge.shared.mirrorSignalMessage(threadID: threadID, text: sentText, images: images) }
        if repliedThread == nil && action == nil { currentThread = threadID }
        model.openSteering(threadID: threadID)
        answering.insert(threadID)
        // A stop of an earlier round, one started on the Mac, is not of this one.
        stoppedThreads.remove(threadID)
        for msg in batch { remember(timestamp: msg.timestamp, thread: threadID) }

        react(to: question, previous: previousAnswer, thread: threadID, targetTimestamp: last.timestamp)
        Task { [weak self] in await self?.sendTyping() }
        await stream(thread: threadID, answer: round.answer, replyTo: last.timestamp)

        // Answer any steered messages that arrived too late to be read by the round.
        answering.remove(threadID)
        let unreadTags = Set(model.closeSteering(threadID: threadID))
        let leftovers = (steered.removeValue(forKey: threadID) ?? [:])
            .filter { unreadTags.contains($0.key) }
            .sorted { $0.key < $1.key }
            .flatMap(\.value)
        if !leftovers.isEmpty {
            await answer(leftovers, repliedThread: repliedThread, mirrored: true)
        }
    }

    /// Follows `answer`, the one turn this round writes. Other turns that land
    /// on the thread meanwhile (sub-thread reports, another device's round)
    /// are not this reply.
    private func stream(thread: UUID, answer answerID: UUID, replyTo: Int64) async {
        guard let model else { return }
        var sawLive = false
        var askedQuestions: Set<UUID> = []
        var ticks = 0
        // The answer's opening sentence, once sent on its own (`Turn.lead`).
        var sentLead: String? = nil
        while true {
            try? await Task.sleep(nanoseconds: 200_000_000)
            ticks += 1
            guard let live = model.liveThread(thread) else {
                let landed = model.history.first(where: { $0.id == thread })?.conversation
                    .contains(where: { $0.id == answerID }) ?? false
                if !sawLive && !landed && ticks < 75 { continue }
                break
            }
            sawLive = true
            if let answer = live.first(where: { $0.id == answerID }),
               let question = answer.pendingQuestion, !askedQuestions.contains(question.id),
               question.accessCard == nil {  // the access card is answered on the Mac
                askedQuestions.insert(question.id)
                await askPendingQuestion(question)
            }
            if sentLead == nil, let lead = live.first(where: { $0.id == answerID })?.lead {
                sentLead = lead
                let line = lead.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty,
                   let ts = await sendStyled(SignalFormat.render(line), quoteTimestamp: replyTo) {
                    remember(timestamp: ts, thread: thread)
                }
            }
            if ticks % 20 == 0 {
                Task { [weak self] in await self?.sendTyping() }
            }
        }
        activeQuestion = nil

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
        let rawBody = shownText.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = rawBody.isEmpty ? "" : await PagesService.shared.rewriteWithAccessKeys(in: rawBody)

        defer {
            for chart in charts { try? FileManager.default.removeItem(at: chart) }
        }

        let wasStopped = stoppedThreads.remove(thread) != nil
        guard !body.isEmpty || !pictures.isEmpty else {
            if wasStopped { return }
            lastFailedThread = thread
            _ = await sendNoteToSelf(
                L(LicenseLock.isLocked ? "service.error.licenseRequired" : "signal.failed"),
                quoteTimestamp: replyTo
            )
            return
        }

        let head = turn.map(Self.captureHeader(of:)) ?? ""
        let sources = turn?.sources ?? []
        var hints: [String] = []
        if let turn {
            if turn.isError {
                lastFailedThread = thread
                hints.append("/retry")
            }
            if turn.interrupted {
                lastInterrupted = (thread: thread, turn: turn.id)
                hints.append("/continue")
            }
            if let mem = turn.captures.last(where: { $0.kind == .memory }) {
                lastUndoCapture = mem
                hints.append("/undo")
            }
        }
        var tailStyled = SignalStyledText()
        if !hints.isEmpty {
            for (idx, hint) in hints.enumerated() {
                if idx > 0 { tailStyled.append("  ·  ") }
                tailStyled.append(hint, styles: ["MONOSPACE"])
            }
        }

        let parts = body.isEmpty ? [] : ChannelBubbles.split(body)
        if parts.isEmpty {
            var message = SignalStyledText()
            if !head.isEmpty { message.append(head, styles: ["ITALIC"]) }
            if !tailStyled.isEmpty {
                if !message.isEmpty { message.append("\n\n") }
                message.append(tailStyled)
            }
            let preview = SignalFormat.resolveLinkPreview(in: message, sources: sources)
            if let ts = await sendStyled(message, attachments: pictures.map(\.path),
                                         quoteTimestamp: replyTo, linkPreview: preview) {
                remember(timestamp: ts, thread: thread)
            }
            return
        }

        var sentPreview = false
        for (index, part) in parts.enumerated() {
            var message = SignalStyledText()
            if index == 0, !head.isEmpty {
                message.append(head, styles: ["ITALIC"])
                message.append("\n\n")
            }
            message.append(SignalFormat.render(part))
            if index == parts.count - 1, !tailStyled.isEmpty {
                message.append("\n\n")
                message.append(tailStyled)
            }
            let atts = (index == parts.count - 1) ? pictures.map(\.path) : []
            let preview: SignalLinkPreview? = sentPreview ? nil : SignalFormat.resolveLinkPreview(in: message, sources: sources)
            if preview != nil { sentPreview = true }
            if let ts = await sendStyled(message, attachments: atts,
                                         quoteTimestamp: index == 0 ? replyTo : nil,
                                         linkPreview: preview) {
                remember(timestamp: ts, thread: thread)
            }
        }
    }

    private func askPendingQuestion(_ question: NotchModel.PendingUserQuestion) async {
        // A secret is typed on the Mac's card, never into a chat app.
        if !question.secureFields.isEmpty {
            var message = SignalStyledText()
            message.append(L("credential.enterOnMac"))
            _ = await sendStyled(message)
            return
        }
        activeQuestion = (id: question.id, options: question.options)
        var message = SignalStyledText()
        message.append(question.question, styles: ["BOLD"])
        if !question.options.isEmpty {
            message.append("\n\n")
            for (idx, option) in question.options.enumerated() {
                if idx > 0 { message.append("\n") }
                message.append("\(idx + 1).", styles: ["MONOSPACE"])
                message.append(" \(option)")
            }
        }
        _ = await sendStyled(message)
    }

    /// One line of the main thread, sent to Signal with the question it answers
    /// quoted above it. Called only by `NotchModel.syncChannels`. A line that
    /// later leaves the main thread stays in Signal: Signal shows a deleted
    /// message as "deleted this message", so retracting it adds a line.
    /// Which main-thread lines the Notchi chat holds (`ChannelLedger`).
    private let ledger = ChannelLedger(key: "signal.channelLedger")

    /// Keeps the Notchi chat a copy of the main thread. Called only by
    /// `NotchModel.syncChannels`. A line that left the main thread stays in
    /// Signal, where a deleted message still shows as "deleted this message".
    func sync(threadID: UUID, lines: ChannelLines) {
        let mode: ChannelLedger.Mode
        switch state {
        case .connected: mode = .send
        case .checking: mode = .wait
        default: mode = .hold
        }
        let (send, _) = ledger.plan(threadID: threadID, lines: lines, mode: mode)
        for line in send {
            // A question asked in Signal was answered here as it ran.
            if line.askedFrom == .signal { ledger.hold(line.turnID); continue }
            mirror(threadID: threadID,
                   question: line.askedFrom == .telegram ? "" : line.question,
                   answer: ChannelBubbles.stripUntrustedLinks(
                       line.answer, sources: line.sources,
                       question: line.question, shared: line.sharedLinks
                   ),
                   turnID: line.turnID)
        }
    }

    /// One line of the main thread, sent to the Notchi chat with the question
    /// it answers quoted above it. Recorded in the ledger once signal-cli
    /// took a message of it; a send that failed is tried again.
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
            let parts = rewritten.isEmpty ? [] : ChannelBubbles.split(rewritten)
            if parts.isEmpty {
                var message = SignalStyledText()
                if !asked.isEmpty { message.append("› \(asked)", styles: ["ITALIC"]) }
                if let ts = await self.sendStyled(message, attachments: pictures.map(\.path)) {
                    self.remember(timestamp: ts, thread: threadID)
                    refs.append(String(ts))
                }
                return
            }
            var sentPreview = false
            for (index, part) in parts.enumerated() {
                var message = SignalStyledText()
                if index == 0, !asked.isEmpty {
                    message.append("› \(asked)", styles: ["ITALIC"])
                    message.append("\n\n")
                }
                message.append(SignalFormat.render(part))
                let atts = (index == parts.count - 1) ? pictures.map(\.path) : []
                let preview: SignalLinkPreview? = sentPreview ? nil : SignalFormat.resolveLinkPreview(in: message)
                if preview != nil { sentPreview = true }
                if let ts = await self.sendStyled(message, attachments: atts, linkPreview: preview) {
                    self.remember(timestamp: ts, thread: threadID)
                    refs.append(String(ts))
                }
            }
        }
    }

    /// A message the user sent Notchi in Telegram, shown in the Signal chat
    /// as it arrives, so the chat holds both sides of the conversation. The
    /// answer follows later through `mirror` without quoting it again.
    func mirrorTelegramMessage(threadID: UUID, text: String, images: [NSImage]) {
        guard case .connected = state else { return }
        guard model?.channelAccepts(threadID) ?? true else { return }
        let shown = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3500))
        guard !shown.isEmpty || !images.isEmpty else { return }
        currentThread = threadID
        let files: [URL] = images.compactMap { image in
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
            else { return nil }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("notchi-telegram-\(UUID().uuidString).jpg")
            return (try? jpeg.write(to: url)) != nil ? url : nil
        }
        var body = SignalStyledText()
        body.append(shown.isEmpty ? "telegram:" : "telegram: " + shown)

        let previous = chains["main"]
        chains["main"] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { for file in files { try? FileManager.default.removeItem(at: file) } }
            if let ts = await self.sendStyled(body, attachments: files.map(\.path)) {
                self.remember(timestamp: ts, thread: threadID)
            }
        }
    }

    // MARK: - Reactions

    private func react(to text: String, previous: String, thread: UUID, targetTimestamp: Int64) {
        let account = NoNoAccount.shared
        guard ChatSwitch.emojiReactions, account.canDecide, targetTimestamp > 0 else { return }
        let message = String(text.prefix(1500))
        guard !message.isEmpty, !ClipPrivacy.containsSecret(message) else { return }
        let prior = ClipPrivacy.containsSecret(previous) ? "" : String(previous.suffix(1500))
        Task { [weak self] in
            guard let verdict = await account.react(to: message, previous: prior),
                  verdict.probability >= Self.reactionMinProbability,
                  let emoji = verdict.emoji,
                  let self, self.model?.liveThread(thread) != nil else { return }
            await self.sendReaction(emoji: emoji, targetTimestamp: targetTimestamp)
        }
    }

    // MARK: - Commands

    private static func command(in text: String) -> (String, String)? {
        guard text.hasPrefix("/") else { return nil }
        let end = text.firstIndex(where: { $0.isWhitespace || $0.isNewline }) ?? text.endIndex
        let cmd = String(text[text.index(after: text.startIndex)..<end]).lowercased()
        guard !cmd.isEmpty, cmd.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        let rest = String(text[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (cmd, rest)
    }

    private func handleCommand(_ cmd: String, rest: String, message: IncomingMessage) -> Bool {
        let input = rest.isEmpty ? (message.quoteText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : rest
        switch cmd {
        case "new", "reset", "clear":
            pendingMode = nil
            currentThread = nil
            Task { _ = await sendNoteToSelf(L("telegram.newThread"), quoteTimestamp: message.timestamp) }
            return true
        case "stop", "cancel":
            pendingMode = nil
            let thread = message.quoteTimestamp.flatMap { threadForTimestamp($0) } ?? defaultThread()
            if let thread, let model, model.stopTelegramRound(threadID: thread) {
                stoppedThreads.insert(thread)
                Task { _ = await sendNoteToSelf(L("telegram.stopped"), quoteTimestamp: message.timestamp) }
            } else {
                Task { _ = await sendNoteToSelf(L("telegram.nothingToStop"), quoteTimestamp: message.timestamp) }
            }
            return true
        case "model":
            Task { await handleModelCommand(rest, replyTo: message.timestamp) }
            return true
        case "note", "notes", "capture":
            if input.isEmpty {
                pendingMode = .note
                Task { _ = await sendNoteToSelf(L("note.placeholder"), quoteTimestamp: message.timestamp) }
            } else {
                Task { await runPendingMode(.note, text: input, replyTo: message.timestamp) }
            }
            return true
        case "remind", "reminder", "todo":
            if input.isEmpty {
                pendingMode = .remind
                Task { _ = await sendNoteToSelf(L("remind.placeholder"), quoteTimestamp: message.timestamp) }
            } else {
                Task { await runPendingMode(.remind, text: input, replyTo: message.timestamp) }
            }
            return true
        case "code", "agent", "task":
            if input.isEmpty {
                pendingMode = .code
                Task { _ = await sendNoteToSelf(L("agent.placeholder"), quoteTimestamp: message.timestamp) }
            } else {
                Task { await runPendingMode(.code, text: input, replyTo: message.timestamp) }
            }
            return true
        case "loop", "repeat", "every":
            if input.isEmpty {
                pendingMode = .loop
                Task { _ = await sendNoteToSelf(L("loop.placeholder"), quoteTimestamp: message.timestamp) }
            } else {
                Task { await runPendingMode(.loop, text: input, replyTo: message.timestamp) }
            }
            return true
        case "issue", "feedback", "bug":
            if input.isEmpty {
                pendingMode = .issue
                Task { _ = await sendNoteToSelf(L("issue.placeholder"), quoteTimestamp: message.timestamp) }
            } else {
                Task { await runPendingMode(.issue, text: input, replyTo: message.timestamp) }
            }
            return true
        case "actions", "action", "shortcuts", "shortcut":
            Task { await offerActions(input: input.isEmpty ? nil : input, replyTo: message.timestamp) }
            return true
        case "continue", "resume":
            guard let target = lastInterrupted, let model else { return true }
            lastInterrupted = nil
            Task {
                guard let round = model.continueTelegramAnswer(threadID: target.thread, turnID: target.turn) else { return }
                await sendTyping()
                await stream(thread: round.thread, answer: round.answer, replyTo: message.timestamp)
            }
            return true
        case "retry":
            let thread = lastFailedThread ?? defaultThread()
            lastFailedThread = nil
            guard let thread, let model else { return true }
            Task {
                guard let round = model.retryTelegramRound(threadID: thread) else {
                    if model.retryImagesGone(threadID: thread) {
                        _ = await sendNoteToSelf(L("ask.retryImagesGone"), quoteTimestamp: message.timestamp)
                    }
                    return
                }
                currentThread = round.thread
                await sendTyping()
                await stream(thread: round.thread, answer: round.answer, replyTo: message.timestamp)
            }
            return true
        case "undo":
            guard let capture = lastUndoCapture else { return true }
            lastUndoCapture = nil
            model?.undoTurnCapture(capture)
            Task { _ = await sendNoteToSelf(L("agent.process.undo"), quoteTimestamp: message.timestamp) }
            return true
        case "help":
            let help = """
            /new — \(L("telegram.command.new"))
            /stop — \(L("telegram.command.stop"))
            /model — \(L("telegram.command.model"))
            /note — \(L("telegram.command.note"))
            /remind — \(L("telegram.command.remind"))
            /code — \(L("telegram.command.code"))
            /loop — \(L("telegram.command.loop"))
            /actions — \(L("telegram.command.actions"))
            /issue — \(L("telegram.command.issue"))
            """
            Task { _ = await sendNoteToSelf(help, quoteTimestamp: message.timestamp) }
            return true
        default:
            return false
        }
    }

    private func runPendingMode(_ mode: Mode, text: String, replyTo: Int64) async {
        guard let model else { return }
        switch mode {
        case .note:
            Task { [weak self] in await self?.sendTyping() }
            let reply = await model.captureFromTelegram(text, reminder: false)
            if !reply.isEmpty { _ = await sendNoteToSelf(reply, quoteTimestamp: replyTo) }
        case .remind:
            Task { [weak self] in await self?.sendTyping() }
            let reply = await model.captureFromTelegram(text, reminder: true)
            if !reply.isEmpty { _ = await sendNoteToSelf(reply, quoteTimestamp: replyTo) }
        case .issue:
            Task { [weak self] in await self?.sendTyping() }
            let reply = await model.submitIssueFromTelegram(text)
            if !reply.isEmpty { _ = await sendNoteToSelf(reply, quoteTimestamp: replyTo) }
        case .loop:
            model.startTelegramLoop(prompt: text, minutes: 60)
            _ = await sendNoteToSelf(L("signal.loopStarted"), quoteTimestamp: replyTo)
        case .code:
            await startAgentFlow(task: text, replyTo: replyTo)
        case .actions:
            await offerActions(input: text, replyTo: replyTo)
        case .action(let id):
            guard let action = PromptShortcutStore.current.first(where: { $0.id == id }) else { return }
            let msg = IncomingMessage(timestamp: replyTo, text: text, attachments: [],
                                      quoteTimestamp: nil, quoteText: nil)
            dispatch([msg], action: action)
        case .pickAction(let ids, let savedInput):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let idx = Int(trimmed), ids.indices.contains(idx - 1),
                  let action = PromptShortcutStore.current.first(where: { $0.id == ids[idx - 1] }) else {
                _ = await sendNoteToSelf(L("telegram.actions.empty"), quoteTimestamp: replyTo)
                return
            }
            if let savedInput, !savedInput.isEmpty {
                let msg = IncomingMessage(timestamp: replyTo, text: savedInput, attachments: [],
                                          quoteTimestamp: nil, quoteText: nil)
                dispatch([msg], action: action)
            } else {
                pendingMode = .action(action.id)
                _ = await sendNoteToSelf(L("telegram.action.armed", action.displayName), quoteTimestamp: replyTo)
            }
        case .pickFolder(let task, let folders):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let idx = Int(trimmed), folders.indices.contains(idx - 1) else {
                _ = await sendNoteToSelf(L("telegram.agent.noFolder"), quoteTimestamp: replyTo)
                return
            }
            await startAgent(task: task, folder: folders[idx - 1], replyTo: replyTo)
        }
    }

    private func offerActions(input: String?, replyTo: Int64) async {
        let actions = PromptShortcutStore.current
        guard !actions.isEmpty else {
            _ = await sendNoteToSelf(L("telegram.actions.empty"), quoteTimestamp: replyTo)
            return
        }
        // Support `/actions 1 <text>` directly
        if let input, !input.isEmpty {
            let parts = input.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || $0.isNewline })
            if let first = parts.first, let idx = Int(first), actions.indices.contains(idx - 1) {
                let action = actions[idx - 1]
                if parts.count == 2 {
                    let body = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = IncomingMessage(timestamp: replyTo, text: body, attachments: [],
                                              quoteTimestamp: nil, quoteText: nil)
                    dispatch([msg], action: action)
                } else {
                    pendingMode = .action(action.id)
                    _ = await sendNoteToSelf(L("telegram.action.armed", action.displayName), quoteTimestamp: replyTo)
                }
                return
            }
        }
        pendingMode = .pickAction(ids: actions.map(\.id), input: input)
        var message = SignalStyledText()
        message.append(L("telegram.command.actions"), styles: ["BOLD"])
        message.append("\n\n")
        for (idx, action) in actions.enumerated() {
            if idx > 0 { message.append("\n") }
            message.append("\(idx + 1).", styles: ["MONOSPACE"])
            message.append(" \(action.displayName)")
        }
        _ = await sendStyled(message, quoteTimestamp: replyTo)
    }

    // MARK: - Agent (/code)

    private func startAgentFlow(task: String, replyTo: Int64) async {
        guard let model else { return }
        guard model.telegramAgentArming != nil else {
            _ = await sendNoteToSelf(L("telegram.agent.none"), quoteTimestamp: replyTo)
            return
        }
        if let folder = model.telegramArmedAgentFolder {
            await startAgent(task: task, folder: folder, replyTo: replyTo)
            return
        }
        let folders = model.telegramAgentFolders
        guard !folders.isEmpty else {
            _ = await sendNoteToSelf(L("telegram.agent.noFolder"), quoteTimestamp: replyTo)
            return
        }
        pendingMode = .pickFolder(task: task, folders: folders)
        var message = SignalStyledText()
        message.append(L("agent.folder.choose"), styles: ["BOLD"])
        message.append("\n\n")
        for (idx, folder) in folders.enumerated() {
            if idx > 0 { message.append("\n") }
            message.append("\(idx + 1).", styles: ["MONOSPACE"])
            message.append(" \(folder.lastPathComponent)")
        }
        _ = await sendStyled(message, quoteTimestamp: replyTo)
    }

    private func startAgent(task: String, folder: URL, replyTo: Int64) async {
        guard let arming = model?.telegramAgentArming else { return }
        AgentModelMRU.record(engine: arming.engine, model: arming.model)
        AgentFolderMRU.record(folder)
        guard let taskID = AgentTaskManager.shared.start(folder: folder, prompt: task, engine: arming.engine,
                                                         model: arming.model, effort: arming.effort) else {
            _ = await sendNoteToSelf(L("signal.failed"), quoteTimestamp: replyTo)
            return
        }
        let header = L("telegram.agent.working", arming.engine.displayName, folder.lastPathComponent)
        await followAgent(taskID: taskID, header: header, replyTo: replyTo)
    }

    private func continueAgent(taskID: UUID, prompt: String, replyTo: Int64) async {
        guard let task = AgentTaskManager.shared.tasks.first(where: { $0.id == taskID }) else { return }
        AgentTaskManager.shared.followUp(taskID: taskID, prompt: prompt)
        let header = L("telegram.agent.working", task.engine.displayName, task.folder.lastPathComponent)
        await followAgent(taskID: taskID, header: header, replyTo: replyTo)
    }

    private func followAgent(taskID: UUID, header: String, replyTo: Int64) async {
        var headerStyled = SignalStyledText()
        headerStyled.append(header, styles: ["ITALIC"])
        if let ts = await sendStyled(headerStyled, quoteTimestamp: replyTo) {
            agentReports[ts] = taskID
        }
        var ticks = 0
        while true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            ticks += 1
            guard let task = AgentTaskManager.shared.tasks.first(where: { $0.id == taskID }),
                  task.isRunning else { break }
            if ticks % 4 == 0 {
                Task { [weak self] in await self?.sendTyping() }
            }
        }
        let task = AgentTaskManager.shared.tasks.first(where: { $0.id == taskID })
        let report: String
        switch task?.outcome {
        case .cancelled?:
            return
        case .success?:
            report = task?.result ?? ""
        case .failure?:
            report = task?.failureReason ?? ""
        case nil:
            report = model?.history.first(where: { $0.id == taskID })?.conversation
                .last(where: { $0.role == "assistant" })?.text ?? ""
        }
        let (withoutVisuals, charts) = TelegramBridge.renderVisuals(report)
        let (text, photos) = TelegramBridge.localImages(withoutVisuals)
        let pictures = photos + charts
        defer { for chart in charts { try? FileManager.default.removeItem(at: chart) } }
        let rawBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = rawBody.isEmpty ? "" : await PagesService.shared.rewriteWithAccessKeys(in: rawBody)
        guard !body.isEmpty || !pictures.isEmpty else {
            _ = await sendNoteToSelf(L("signal.failed"), quoteTimestamp: replyTo)
            return
        }
        let parts = body.isEmpty ? [] : ChannelBubbles.split(body)
        if parts.isEmpty {
            if let ts = await sendNoteToSelf("", attachments: pictures.map(\.path), quoteTimestamp: replyTo) {
                agentReports[ts] = taskID
            }
            return
        }
        var sentPreview = false
        for (index, part) in parts.enumerated() {
            let styled = SignalFormat.render(part)
            let atts = (index == parts.count - 1) ? pictures.map(\.path) : []
            let preview: SignalLinkPreview? = sentPreview ? nil : SignalFormat.resolveLinkPreview(in: styled)
            if preview != nil { sentPreview = true }
            if let ts = await sendStyled(styled, attachments: atts,
                                         quoteTimestamp: index == 0 ? replyTo : nil,
                                         linkPreview: preview) {
                agentReports[ts] = taskID
            }
        }
    }

    private func handleModelCommand(_ query: String, replyTo: Int64) async {
        let currentProvider = APIKeyStore.selectedProvider
        let currentModel = APIKeyStore.effectiveModel(for: currentProvider) ?? currentProvider.defaultModel
        var rows: [AskModelMRU.Entry] = []
        if ModelCatalogStore.ready(currentProvider), !currentModel.isEmpty {
            rows.append(.init(provider: currentProvider, model: currentModel))
        }
        for entry in AskModelMRU.entries where ModelCatalogStore.ready(entry.provider) {
            if !rows.contains(entry) { rows.append(entry) }
        }
        rows = Array(rows.prefix(AskModelMRU.capacity))
        guard let first = rows.first else {
            _ = await sendNoteToSelf(L("menuBar.noModel"), quoteTimestamp: replyTo)
            return
        }
        func label(_ entry: AskModelMRU.Entry) -> String {
            "\(ModelRatings.prettyName(for: entry.model, provider: entry.provider)) (\(entry.provider.displayName))"
        }
        if query.isEmpty {
            let header = String(format: L("telegram.model.current"), label(first))
            var message = SignalStyledText()
            message.append(header, styles: ["BOLD"])
            message.append("\n")
            for (idx, r) in rows.enumerated() {
                if idx > 0 { message.append("\n") }
                message.append("\(idx + 1).", styles: ["MONOSPACE"])
                message.append(" \(label(r))")
            }
            _ = await sendStyled(message, quoteTimestamp: replyTo)
            return
        }
        let lower = query.lowercased()
        if let idx = Int(lower), rows.indices.contains(idx - 1) {
            let picked = rows[idx - 1]
            ModelCatalogStore.select(provider: picked.provider, model: picked.model)
            _ = await sendNoteToSelf(String(format: L("telegram.model.current"), label(picked)), quoteTimestamp: replyTo)
        } else if let match = rows.first(where: {
            label($0).lowercased().contains(lower) || $0.model.lowercased().contains(lower)
        }) {
            ModelCatalogStore.select(provider: match.provider, model: match.model)
            _ = await sendNoteToSelf(String(format: L("telegram.model.current"), label(match)), quoteTimestamp: replyTo)
        } else {
            let header = String(format: L("telegram.model.current"), label(first))
            _ = await sendNoteToSelf(header, quoteTimestamp: replyTo)
        }
    }

    // MARK: - Threads & Formatting

    /// The thread a Signal message lands in when not replying to a specific
    /// earlier message: follows Notchi's unified main thread when enabled,
    /// falling back to Signal's own current thread.
    private func defaultThread() -> UUID? {
        if let model, model.unifiedThreadsEnabled,
           let mainID = model.history.first(where: { $0.mainThread && $0.source == .ask })?.id {
            return mainID
        }
        return currentThread
    }

    private var currentThread: UUID? {
        get { UserDefaults.standard.string(forKey: Self.threadKey).flatMap(UUID.init(uuidString:)) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.uuidString, forKey: Self.threadKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.threadKey)
            }
        }
    }

    private func threadForTimestamp(_ ts: Int64) -> UUID? {
        let list = UserDefaults.standard.array(forKey: Self.messagesKey) as? [[String]] ?? []
        let key = String(ts)
        return list.last(where: { $0.first == key }).flatMap { $0.count == 2 ? UUID(uuidString: $0[1]) : nil }
    }

    private func remember(timestamp ts: Int64, thread: UUID) {
        var list = UserDefaults.standard.array(forKey: Self.messagesKey) as? [[String]] ?? []
        list.append([String(ts), thread.uuidString])
        UserDefaults.standard.set(Array(list.suffix(Self.messagesCap)), forKey: Self.messagesKey)
    }

    private static func captureHeader(of turn: NotchModel.Turn) -> String {
        var seen = Set<String>()
        let labels = turn.captures.map(TelegramBridge.captureLabel).filter { seen.insert($0).inserted }
        return labels.joined(separator: "\n")
    }

    // MARK: - Attachments

    private static func attachmentURL(id: String) -> URL? {
        let fm = FileManager.default
        let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
            ?? "\(NSHomeDirectory())/.local/share"
        let candidates = [
            URL(fileURLWithPath: "\(xdg)/signal-cli/attachments/\(id)"),
            URL(fileURLWithPath: "\(NSHomeDirectory())/.local/share/signal-cli/attachments/\(id)"),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private static func readTextAttachment(_ url: URL, filename: String?) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size > 0, size <= 64 * 1024 else { return nil }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let name = filename ?? url.lastPathComponent
        return "[\(name)]\n\(text)"
    }

    // MARK: - Power Assertion

    private final class Awake {
        private var assertion: IOPMAssertionID = 0
        private let activity: NSObjectProtocol

        init() {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Notchi Signal channel listening" as CFString,
                &assertion
            )
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Notchi Signal channel listening"
            )
        }

        deinit {
            if assertion != 0 { IOPMAssertionRelease(assertion) }
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}

// MARK: - Signal Text Styling & Link Preview

struct SignalTextStyle {
    let start: Int   // UTF-16 code units
    let length: Int  // UTF-16 code units
    let style: String // BOLD, ITALIC, MONOSPACE, STRIKETHROUGH, SPOILER

    var rpcValue: String { "\(start):\(length):\(style)" }
}

struct SignalLinkPreview {
    let url: String
    let title: String
    let description: String?
}

struct SignalStyledText {
    var text: String = ""
    var styles: [SignalTextStyle] = []
    var firstLink: SignalLinkPreview? = nil

    var isEmpty: Bool { text.isEmpty }
    var rpcStyles: [String] { styles.map(\.rpcValue) }

    mutating func append(_ raw: String, styles styleNames: [String] = []) {
        guard !raw.isEmpty else { return }
        let start = text.utf16.count
        let length = raw.utf16.count
        text += raw
        guard length > 0 else { return }
        for name in styleNames {
            styles.append(SignalTextStyle(start: start, length: length, style: name))
        }
    }

    mutating func append(_ other: SignalStyledText) {
        guard !other.text.isEmpty else { return }
        let offset = text.utf16.count
        text += other.text
        for s in other.styles {
            styles.append(SignalTextStyle(start: s.start + offset, length: s.length, style: s.style))
        }
        if firstLink == nil { firstLink = other.firstLink }
    }
}

/// Converts Markdown into plain text plus Signal `textStyle` UTF-16 ranges
/// (`BOLD`, `ITALIC`, `MONOSPACE`, `STRIKETHROUGH`, `SPOILER`) and extracts
/// link preview metadata.
enum SignalFormat {
    static func render(_ markdown: String) -> SignalStyledText {
        var out = SignalStyledText()
        let lines = markdown.components(separatedBy: "\n")
        var inCode = false
        var codeLines: [String] = []
        var needsNewline = false

        func emitLineSeparator() {
            if needsNewline { out.append("\n") }
            needsNewline = true
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    emitLineSeparator()
                    out.append(codeLines.joined(separator: "\n"), styles: ["MONOSPACE"])
                    codeLines = []
                }
                inCode.toggle()
                continue
            }
            if inCode {
                codeLines.append(line)
                continue
            }

            emitLineSeparator()

            if isHorizontalRule(trimmed) {
                out.append("────────")
                continue
            }

            if let headingRange = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                let content = String(line[headingRange.upperBound...])
                appendInline(content, baseStyles: ["BOLD"], into: &out)
                continue
            }

            if let quoteRange = line.range(of: #"^>\s?"#, options: .regularExpression) {
                let content = String(line[quoteRange.upperBound...])
                out.append("│ ")
                appendInline(content, baseStyles: ["ITALIC"], into: &out)
                continue
            }

            if let listRange = line.range(of: #"^(\s*)[-*]\s+"#, options: .regularExpression) {
                let prefix = String(line[line.startIndex..<listRange.upperBound])
                let indent = prefix.prefix(while: { $0 == " " || $0 == "\t" })
                let content = String(line[listRange.upperBound...])
                out.append("\(indent)• ")
                appendInline(content, baseStyles: [], into: &out)
                continue
            }

            appendInline(line, baseStyles: [], into: &out)
        }

        if inCode, !codeLines.isEmpty {
            emitLineSeparator()
            out.append(codeLines.joined(separator: "\n"), styles: ["MONOSPACE"])
        }

        return out
    }

    /// Picks the best link preview whose URL appears verbatim in `styled.text`
    /// (required by Signal clients so the preview card is not dropped).
    static func resolveLinkPreview(in styled: SignalStyledText,
                                   sources: [WebSource] = []) -> SignalLinkPreview? {
        for item in PagesService.pageURLs(in: styled.text) {
            let urlString = item.url.absoluteString
            if styled.text.contains(urlString) {
                let title = PagesService.cachedTitle(forSlug: item.slug) ?? item.slug
                return SignalLinkPreview(url: urlString, title: title, description: "Notchi Page")
            }
        }
        if let link = styled.firstLink, styled.text.contains(link.url) {
            return link
        }
        for source in sources {
            let title = source.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, styled.text.contains(source.url) {
                return SignalLinkPreview(url: source.url, title: title, description: source.host)
            }
        }
        return nil
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first,
              first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func mergedStyles(_ base: [String], adding extra: [String]) -> [String] {
        var result = base
        for style in extra where !result.contains(style) {
            result.append(style)
        }
        return result
    }

    private static func appendInline(_ input: String, baseStyles: [String], into out: inout SignalStyledText) {
        var idx = input.startIndex
        var plainStart = idx

        func flushPlain(upTo end: String.Index) {
            if plainStart < end {
                out.append(String(input[plainStart..<end]), styles: baseStyles)
            }
        }

        while idx < input.endIndex {
            let ch = input[idx]

            // Inline code: `...`
            if ch == "`" {
                let afterOpen = input.index(after: idx)
                if let close = input[afterOpen...].firstIndex(of: "`"), close > afterOpen {
                    flushPlain(upTo: idx)
                    out.append(String(input[afterOpen..<close]),
                               styles: mergedStyles(baseStyles, adding: ["MONOSPACE"]))
                    idx = input.index(after: close)
                    plainStart = idx
                    continue
                }
            }

            // Markdown link: [label](https://...)
            if ch == "[", let match = parseMarkdownLink(in: input, from: idx) {
                flushPlain(upTo: idx)
                let label = match.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if label.isEmpty || label == match.url {
                    out.append(match.url, styles: baseStyles)
                } else {
                    appendInline(label, baseStyles: mergedStyles(baseStyles, adding: ["BOLD"]), into: &out)
                    out.append(" (\(match.url))", styles: baseStyles)
                    if out.firstLink == nil {
                        out.firstLink = SignalLinkPreview(
                            url: match.url,
                            title: label,
                            description: URL(string: match.url)?.host
                        )
                    }
                }
                idx = match.endIndex
                plainStart = idx
                continue
            }

            // Bold + italic: ***...***
            if input[idx...].hasPrefix("***"),
               let (inner, after) = delimitedSpan(in: input, from: idx, delimiter: "***") {
                flushPlain(upTo: idx)
                appendInline(inner, baseStyles: mergedStyles(baseStyles, adding: ["BOLD", "ITALIC"]), into: &out)
                idx = after
                plainStart = idx
                continue
            }

            // Bold: **...**
            if input[idx...].hasPrefix("**"),
               let (inner, after) = delimitedSpan(in: input, from: idx, delimiter: "**") {
                flushPlain(upTo: idx)
                appendInline(inner, baseStyles: mergedStyles(baseStyles, adding: ["BOLD"]), into: &out)
                idx = after
                plainStart = idx
                continue
            }

            // Strikethrough: ~~...~~
            if input[idx...].hasPrefix("~~"),
               let (inner, after) = delimitedSpan(in: input, from: idx, delimiter: "~~") {
                flushPlain(upTo: idx)
                appendInline(inner, baseStyles: mergedStyles(baseStyles, adding: ["STRIKETHROUGH"]), into: &out)
                idx = after
                plainStart = idx
                continue
            }

            // Spoiler: ||...||
            if input[idx...].hasPrefix("||"),
               let (inner, after) = delimitedSpan(in: input, from: idx, delimiter: "||") {
                flushPlain(upTo: idx)
                appendInline(inner, baseStyles: mergedStyles(baseStyles, adding: ["SPOILER"]), into: &out)
                idx = after
                plainStart = idx
                continue
            }

            // Italic: *...* (avoid mid-word asterisks and spaced list markers)
            if ch == "*", !input[idx...].hasPrefix("**") {
                let prevIsWord: Bool = idx > input.startIndex && {
                    let prev = input[input.index(before: idx)]
                    return prev.isLetter || prev.isNumber || prev == "*"
                }()
                let afterOpen = input.index(after: idx)
                if !prevIsWord, afterOpen < input.endIndex, !input[afterOpen].isWhitespace,
                   let close = findSingleAsteriskClose(in: input, from: afterOpen) {
                    flushPlain(upTo: idx)
                    let inner = String(input[afterOpen..<close])
                    appendInline(inner, baseStyles: mergedStyles(baseStyles, adding: ["ITALIC"]), into: &out)
                    idx = input.index(after: close)
                    plainStart = idx
                    continue
                }
            }

            idx = input.index(after: idx)
        }

        flushPlain(upTo: input.endIndex)
    }

    private static func delimitedSpan(in input: String, from start: String.Index,
                                      delimiter: String) -> (String, String.Index)? {
        let contentStart = input.index(start, offsetBy: delimiter.count)
        guard contentStart < input.endIndex else { return nil }
        guard let closeRange = input.range(of: delimiter, range: contentStart..<input.endIndex),
              closeRange.lowerBound > contentStart else { return nil }
        let inner = String(input[contentStart..<closeRange.lowerBound])
        if inner.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        return (inner, closeRange.upperBound)
    }

    private static func findSingleAsteriskClose(in input: String, from start: String.Index) -> String.Index? {
        var cur = start
        while cur < input.endIndex {
            if input[cur] == "*" {
                let next = input.index(after: cur)
                let isDouble = next < input.endIndex && input[next] == "*"
                let prev = input[input.index(before: cur)]
                let nextIsWord = next < input.endIndex && (input[next].isLetter || input[next].isNumber)
                if !isDouble && !prev.isWhitespace && !nextIsWord && cur > start {
                    return cur
                }
                if isDouble {
                    cur = input.index(after: next)
                    continue
                }
            }
            cur = input.index(after: cur)
        }
        return nil
    }

    private static func parseMarkdownLink(in input: String, from start: String.Index)
        -> (label: String, url: String, endIndex: String.Index)? {
        let labelStart = input.index(after: start)
        guard let closeBracket = input[labelStart...].firstIndex(of: "]") else { return nil }
        let afterBracket = input.index(after: closeBracket)
        guard afterBracket < input.endIndex, input[afterBracket] == "(" else { return nil }
        let urlStart = input.index(after: afterBracket)
        guard let closeParen = input[urlStart...].firstIndex(of: ")") else { return nil }
        let url = String(input[urlStart..<closeParen])
        guard (url.hasPrefix("https://") || url.hasPrefix("http://")),
              !url.contains(where: { $0.isWhitespace }) else { return nil }
        let label = String(input[labelStart..<closeBracket])
        return (label, url, input.index(after: closeParen))
    }
}
