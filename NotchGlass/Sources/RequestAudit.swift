import AppKit

/// Settings → **Audit**: one line per model request the app sent, newest first,
/// and per request to the services in `Service` (text recognition, voice input,
/// updates, Telegram, Feishu). Of those it keeps the time, purpose, host, sizes
/// and outcome, never the address or anything that was sent.
///
/// Local-only. A record says which part of the app sent the request, which
/// provider, model and endpoint were asked, what came back (an HTTP status, or
/// the CLI process's outcome), how long it took, how long the first token took,
/// and the token counts the provider itself reported. Beside it, in a file of
/// its own, is what was sent: the HTTP method, URL, headers and body, or the CLI
/// command line and its stdin. Keys are left out of that copy — credential
/// headers and query items are dropped — and inline image data is replaced by
/// its type and size. It never holds an answer or a response body.
///
/// Stored as JSON under Application Support/Notchi — the same folder
/// `DiagnosticsLog` uses — and capped at `maxEntries` so it can't grow without
/// bound. Nothing here is ever sent anywhere.
final class RequestAudit: @unchecked Sendable {
    static let shared = RequestAudit()

    /// Posted on the main queue after a request is recorded, so an open
    /// Settings → Audit pane redraws without polling.
    static let didChange = Notification.Name("notch.requestAudit.didChange")

    /// One finished request.
    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        /// When the request started.
        let at: Date
        let provider: String
        let model: String
        /// Endpoint host for an HTTP request, the binary name for a CLI one.
        let host: String
        let transport: Transport
        let outcome: Outcome
        /// The HTTP status when the request reached a response, else nil (a
        /// timeout never does; neither does a CLI run).
        let status: Int?
        /// Short failure category, in `DiagnosticsLog`'s vocabulary — "timeout",
        /// "offline", "cutOff", "cli", … Nil on success.
        let kind: String?
        let milliseconds: Int
        /// Send → first streamed token. `nil` when nothing streamed at all.
        let firstToken: Int?
        let inputTokens: Int
        let outputTokens: Int
        /// How many times the request went out. Above 1 when a transient
        /// failure was retried behind the scenes.
        let attempts: Int
        /// Which part of the app sent it: `NoNoRequestContext`'s surface ("ask",
        /// "shortcut", "title", "memory", …), or the Jev route. Nil on records
        /// from before it was kept, and on a request sent outside any surface.
        var surface: String? = nil
        /// The full URL without credential query items, for an HTTP request.
        var url: String? = nil
        /// The failure's own words, when there are any — a provider's error
        /// message, cut to 300 characters.
        var error: String? = nil
        /// Whether a copy of what was sent is on disk (`RequestAudit.payload(for:)`).
        var hasPayload: Bool? = nil
        /// A tool call's own argument, on one line: the search query, the page,
        /// the command, the file. Kept on the record itself, not only in the
        /// payload file, so the card can say what the call did without a read.
        var call: String? = nil
        /// That argument's name as the tool spelled it ("query", "url", "command"),
        /// so the card can label the value the way the call did.
        var callName: String? = nil
        /// Whether the request went to Notchi's gateway, decided when it was
        /// recorded from the host it was actually sent to (`sentHost`), not
        /// from the provider or transport label. Nil on records from before it
        /// was kept; `servedByNotchi` falls back to the stored host for those.
        var viaNotchi: Bool? = nil
        /// Input tokens the provider read from its prompt cache, when its usage
        /// said (Command Code's `cacheReadTokens`); part of `inputTokens`.
        var cachedInputTokens: Int? = nil
        /// What a request that was not to a model was for (`Service`). Its
        /// `transport` is `http`, the value builds from before services were
        /// logged can read.
        var service: String? = nil
        var sentBytes: Int? = nil
        var receivedBytes: Int? = nil
        /// How many requests this record stands for, and when the last of them
        /// was, when requests of its kind share one (`mergeWindow`).
        var count: Int? = nil
        var lastAt: Date? = nil

        var tokens: Int { inputTokens + outputTokens }

        /// Whether Notchi served this request. Tool and permission runs never leave the app.
        var servedByNotchi: Bool {
            guard transport != .tool, transport != .permission else { return false }
            return viaNotchi ?? (host == RequestAudit.notchiHost)
        }
    }

    /// How the request left the app: an HTTP call, a local agent CLI run, a
    /// tool the turn ran, or a local sensitive permission access. Tools and
    /// permissions share the record shape so the flow chart can draw them on the
    /// same clock; they are never sent anywhere, so they carry no endpoint or
    /// token counts.
    enum Transport: String, Codable { case http, cli, tool, jev, permission }

    enum Outcome: String, Codable { case ok, failed, cancelled }

    /// A service other than a model that the app sends requests to.
    enum Service: String, CaseIterable {
        case ocr, voice
        case updateCheck = "update.check"
        case updateDownload = "update.download"
        case telegramReceive = "telegram.receive"
        case telegramSend = "telegram.send"
        case telegramFile = "telegram.file"
        case telegramStatus = "telegram.status"
        case feishuReceive = "feishu.receive"
        case feishuSend = "feishu.send"
        case feishuFile = "feishu.file"
        case feishuStatus = "feishu.status"

        /// How long requests of this kind share one record. A channel polls and
        /// edits all day; a record each would fill the log.
        var mergeWindow: TimeInterval? {
            switch self {
            case .ocr, .voice, .updateCheck, .updateDownload: return nil
            default: return 3600
            }
        }

        /// What a Telegram Bot API method is for.
        static func telegram(_ method: String) -> Service {
            switch method {
            case "getUpdates": return .telegramReceive
            case "getFile": return .telegramFile
            case "answerCallbackQuery": return .telegramSend
            default:
                return ["send", "edit", "deleteMessage"].contains { method.hasPrefix($0) } ? .telegramSend : .telegramStatus
            }
        }
    }

    /// The ticket of the request a wrapper is running, for code below it that
    /// builds the actual `URLRequest` (Jev's shared `send`).
    @TaskLocal static var current: Ticket?

    /// A finer name for the call site than the gateway surface, for this log
    /// only. The surface also decides billing, so a request that bills as
    /// "memory" but is a reply to a copy is labeled here instead of there.
    @TaskLocal static var purpose: String?

    /// One request in flight. Every method is callable from any queue; `finish`
    /// is idempotent, so a cancellation racing a completion still logs once.
    final class Ticket: @unchecked Sendable {
        let id = UUID()
        private let provider: String
        private let model: String
        private let host: String
        private let transport: Transport
        private let surface: String?
        private let started = Date()
        /// The task thread whose record this request's token counts go to
        /// (`ThreadTrajectory`), when it was sent for a harness turn there.
        private let trajectoryThread: UUID? = ThreadTrajectory.current

        private let lock = NSLock()
        private var firstTokenAt: Int?
        private var status: Int?
        private var input = 0
        private var output = 0
        private var cachedInput: Int?
        private var attempts = 0
        private var finished = false
        private var url: String?
        /// The HTTP request as sent. Its body is parsed into the kept copy only
        /// when the record is written, off the request's own path.
        private var sentRequest: URLRequest?
        private var payload: [String: Any]?
        private var call: (name: String, value: String)?

        init(provider: String, model: String, host: String, transport: Transport,
             surface: String? = RequestAudit.purpose ?? NoNoRequestContext.current?.surface) {
            self.provider = provider
            self.model = model
            self.host = host
            self.transport = transport
            self.surface = surface
        }

        /// Keep a copy of the HTTP request about to go out. A retry calls this
        /// again with the same request; the last copy wins.
        func request(_ request: URLRequest) {
            let url = request.url.flatMap(RequestAudit.publicURL)
            lock.lock(); self.url = url; sentRequest = request; lock.unlock()
        }

        /// Keep a copy of a CLI run: the binary, its arguments, its stdin, and
        /// any file written for it to read (path → contents).
        func command(_ binary: String, _ arguments: [String], stdin: String?,
                     files: [String: String] = [:]) {
            var payload: [String: Any] = ["command": binary, "arguments": arguments]
            if let stdin { payload["stdin"] = stdin }
            if !files.isEmpty { payload["files"] = files }
            lock.lock(); self.payload = payload; lock.unlock()
        }

        /// Keep a copy of a tool call's arguments.
        func input(_ input: [String: Any]) {
            let payload: [String: Any] = ["tool": model,
                                          "input": RequestAudit.scrub(input)]
            let call = RequestAudit.callSummary(in: input)
            lock.lock(); self.payload = payload; self.call = call; lock.unlock()
        }

        /// Keep metadata for a sensitive permission access (never raw screen
        /// pixels, selected text, or personal content).
        func permissionPayload(_ payload: [String: Any], callName: String? = nil, call: String? = nil) {
            lock.lock()
            self.payload = payload
            if let call { self.call = (callName ?? "target", call) }
            lock.unlock()
        }

        /// One request going out on the wire. A retry calls this again.
        func attempt() {
            lock.lock(); attempts += 1; lock.unlock()
        }

        func status(_ code: Int) {
            lock.lock(); status = code; lock.unlock()
        }

        func tokens(input: Int, output: Int) {
            let i = max(0, input), o = max(0, output)
            guard i > 0 || o > 0 else { return }
            lock.lock(); self.input += i; self.output += o; lock.unlock()
        }

        /// Input tokens served from the provider's prompt cache.
        func cached(_ tokens: Int) {
            lock.lock(); cachedInput = (cachedInput ?? 0) + max(0, tokens); lock.unlock()
        }

        /// Mark the first streamed token. Safe to call on every chunk.
        func firstToken() {
            lock.lock()
            if firstTokenAt == nil {
                firstTokenAt = Int(Date().timeIntervalSince(started) * 1000)
            }
            lock.unlock()
        }

        /// Close the ticket and file the record. Only the first call has an
        /// effect.
        func finish(_ outcome: Outcome,
                    error: Error? = nil,
                    status explicitStatus: Int? = nil,
                    kind explicitKind: String? = nil) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let code = explicitStatus ?? status
            let (inTokens, outTokens, tries) = (input, output, attempts)
            let cachedTokens = cachedInput
            let ttft = firstTokenAt
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            let (sentURL, sentRequest, sent) = (url, self.sentRequest, payload)
            let sentCall = call
            lock.unlock()

            let kind: String?
            switch outcome {
            case .ok, .cancelled: kind = nil
            case .failed:         kind = explicitKind ?? (code != nil ? "http"
                                                              : DiagnosticsLog.categorize(error))
            }

            RequestAudit.shared.append(Entry(id: id,
                                             at: started,
                                             provider: provider,
                                             model: model,
                                             host: host,
                                             transport: transport,
                                             outcome: outcome,
                                             status: code,
                                             kind: kind,
                                             milliseconds: elapsed,
                                             firstToken: ttft,
                                             inputTokens: inTokens,
                                             outputTokens: outTokens,
                                             attempts: max(1, tries),
                                             surface: surface,
                                             url: sentURL,
                                             error: outcome == .failed
                                                 ? RequestAudit.message(for: error) : nil,
                                             hasPayload: sent != nil || sentRequest != nil,
                                             call: sentCall?.value,
                                             callName: sentCall?.name,
                                             viaNotchi: (transport == .tool || transport == .permission) ? false
                                                 : (sentRequest?.url?.host ?? host) == RequestAudit.notchiHost,
                                             cachedInputTokens: cachedTokens),
                                       request: sentRequest,
                                       payload: sent)
            if let trajectoryThread, transport != .tool, transport != .permission, transport != .jev, outcome == .ok {
                ThreadTrajectory.shared.record(.init(
                    kind: "usage", at: started.addingTimeInterval(Double(elapsed) / 1000),
                    model: model, provider: provider, inputTokens: inTokens,
                    outputTokens: outTokens, cachedTokens: cachedTokens,
                    milliseconds: elapsed), thread: trajectoryThread)
            }
        }
    }

    /// The host of Notchi's gateway, local override included. A request counts
    /// as Notchi's only when it was sent there.
    static var notchiHost: String? { URL(string: Provider.nonoEndpoint)?.host }

    /// What the log keeps: the most recent 1,000 records, and nothing older than
    /// 90 days. A count alone makes "how long does history last" depend on how
    /// busy the week was; an age alone lets a runaway loop grow an unbounded
    /// file. The pair bounds both the file and how far back the chart can page.
    private let maxEntries = 1000
    private let maxAge: TimeInterval = 90 * 24 * 60 * 60
    /// Service records have a cap of their own, so they never push out the
    /// record of a model request.
    private let maxServiceEntries = 200
    /// How many of the newest records keep their copy of what was sent. A chat
    /// body is the whole conversation, so a copy per record for all 1,000 runs
    /// past 60 MB; older records keep their line and lose the copy.
    private let maxPayloads = 200
    /// Serial queue that owns all reads and writes of `requests.json` so the
    /// full 1,000-entry array never needs to stay resident in memory.
    private let writes = DispatchQueue(label: "com.notchglass.request-audit")

    /// Same directory, same best-effort write as `DiagnosticsLog`.
    let fileURL: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                                 in: .userDomainMask).first
        else { return nil }
        let appDir = dir.appendingPathComponent("Notchi", isDirectory: true)
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        return appDir.appendingPathComponent("requests.json")
    }()

    /// One file per record holding what was sent, named by the record's id.
    /// Kept apart from `requests.json` so the list stays small to rewrite.
    let payloadDirectory: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                                 in: .userDomainMask).first
        else { return nil }
        let payloads = dir.appendingPathComponent("Notchi/requests", isDirectory: true)
        try? FileManager.default.createDirectory(at: payloads, withIntermediateDirectories: true)
        return payloads
    }()

    private init() {
        writes.async { self.sweepPayloads() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.writes.sync { self?.flush() }
        }
    }

    // MARK: - Services

    /// Merged records being added to, by kind. Used on `writes`. They reach the
    /// disk when they start, then every ten minutes, when Audit is read and on quit.
    private var open: [String: Entry] = [:]
    private var unsaved: Set<String> = []

    /// Sends `request` and files what it was for, how large, and how it went.
    /// `mergedOver` puts it in one record with the others of its kind.
    func data(for request: URLRequest, as service: Service,
              mergedOver window: TimeInterval? = nil) async throws -> (Data, URLResponse) {
        let started = Date()
        do {
            let (data, response) = try await ProxyConfig.urlSession.data(for: request)
            record(service, host: request.url?.host, at: started, response: response,
                   refused: Self.refused(data, by: service),
                   sent: request.httpBody?.count ?? 0, received: data.count, mergedOver: window)
            return (data, response)
        } catch {
            record(service, host: request.url?.host, at: started, error: error,
                   sent: request.httpBody?.count ?? 0, mergedOver: window)
            throw error
        }
    }

    /// Feishu answers a refused request with 200 and a code in the body.
    private static func refused(_ data: Data, by service: Service) -> Bool {
        guard service.rawValue.hasPrefix("feishu"), data.count < 65_536,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["code"] as? Int else { return false }
        return code != 0
    }

    func record(_ service: Service, host: String?, at started: Date, ended: Date = Date(),
                response: URLResponse? = nil, error: Error? = nil, refused: Bool = false,
                cancelled: Bool = false, sent: Int = 0, received: Int = 0,
                mergedOver window: TimeInterval? = nil) {
        let status = (response as? HTTPURLResponse)?.statusCode
        let outcome: Outcome
        if cancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            outcome = .cancelled
        } else {
            // 101: a WebSocket.
            outcome = error == nil && !refused && (status.map { (200..<300).contains($0) || $0 == 101 } ?? true)
                ? .ok : .failed
        }
        // Never reached the host: nothing was sent.
        let unreached: [URLError.Code] = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed]
        let sent = (error as? URLError).map { unreached.contains($0.code) } == true ? 0 : sent
        let host = host ?? ""
        let window = window ?? service.mergeWindow
        let provider: String
        switch service {
        case .updateCheck, .updateDownload: provider = host
        case .ocr: provider = host == Self.notchiHost ? "Notchi" : "Google"
        case .voice: provider = "Notchi"
        case .telegramReceive, .telegramSend, .telegramFile, .telegramStatus: provider = "Telegram"
        case .feishuReceive, .feishuSend, .feishuFile, .feishuStatus: provider = "Feishu"
        }
        // The outcome's kind only: an error's own words can hold the address,
        // and a Telegram address holds the bot's token.
        let entry = Entry(id: UUID(), at: started, provider: provider, model: "", host: host,
                          transport: .http, outcome: outcome, status: status,
                          kind: outcome == .failed ? (error == nil ? "http" : DiagnosticsLog.categorize(error)) : nil,
                          milliseconds: Int(ended.timeIntervalSince(started) * 1000), firstToken: nil,
                          inputTokens: 0, outputTokens: 0, attempts: 1,
                          viaNotchi: host == Self.notchiHost, service: service.rawValue,
                          sentBytes: sent, receivedBytes: received,
                          count: window == nil ? nil : 1, lastAt: window == nil ? nil : started)
        writes.async { self.file(entry, window: window) }
    }

    private func file(_ entry: Entry, window: TimeInterval?) {
        guard let window else { return store(entry) }
        let key = "\(entry.service ?? "") \(entry.host) \(entry.outcome.rawValue) \(entry.status ?? 0)"
        func takes(_ kept: Entry) -> Bool {
            entry.at.timeIntervalSince(kept.at) < window && Calendar.current.isDate(entry.at, inSameDayAs: kept.at)
        }
        // After a restart the record started before it goes on.
        if open[key] == nil {
            open[key] = loadFromDisk().last {
                $0.count != nil && $0.service == entry.service && $0.host == entry.host
                    && $0.outcome == entry.outcome && $0.status == entry.status
            }
        }
        guard var kept = open[key], takes(kept) else {
            flush()
            open[key] = entry
            return store(entry)
        }
        kept.count = (kept.count ?? 1) + 1
        kept.lastAt = entry.at
        kept.sentBytes = (kept.sentBytes ?? 0) + (entry.sentBytes ?? 0)
        kept.receivedBytes = (kept.receivedBytes ?? 0) + (entry.receivedBytes ?? 0)
        open[key] = kept
        if unsaved.isEmpty { writes.asyncAfter(deadline: .now() + 600) { self.flush() } }
        unsaved.insert(key)
    }

    private func store(_ entry: Entry) {
        var current = loadFromDisk()
        current.append(entry)
        prune(&current, now: entry.at)
        save(current)
    }

    private func flush() {
        guard !unsaved.isEmpty else { return }
        var current = loadFromDisk()
        for entry in unsaved.compactMap({ open[$0] }) {
            if let i = current.lastIndex(where: { $0.id == entry.id }) { current[i] = entry }
        }
        unsaved = []
        save(current)
    }

    private func save(_ entries: [Entry]) {
        if let url = fileURL, let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: RequestAudit.didChange, object: nil)
        }
    }

    // MARK: - Recording

    func begin(provider: String, model: String, host: String,
               transport: Transport) -> Ticket {
        Ticket(provider: provider, model: model, host: host, transport: transport)
    }

    /// One tool run inside a turn. `model` holds the tool's name, which is what
    /// the chart's tool lane labels it with.
    func beginTool(_ name: String) -> Ticket {
        Ticket(provider: "Tool", model: name, host: "", transport: .tool)
    }

    /// One Jev call — the app's own gateway-side classifier (`/sense`, `/react`,
    /// `/linkcheck`, `/followup`). `model` holds the surface's route name. These
    /// are model calls in the chart's sense, so they ride its model lane.
    func beginJev(surface: String, host: String) -> Ticket {
        Ticket(provider: "Jev", model: surface, host: host, transport: .jev, surface: surface)
    }

    enum SensitivePermission: String {
        case screenRecording = "Screen Recording"
        case accessibility = "Accessibility"
    }

    /// One sensitive permission access (Screen Recording, Accessibility, …).
    /// `model` holds the permission name and `provider` holds the action
    /// (`capture`, `window_title`, `selected_text`, …).
    func beginPermission(_ permission: SensitivePermission,
                         action: String,
                         surface: String? = nil) -> Ticket {
        Ticket(provider: action,
               model: permission.rawValue,
               host: "",
               transport: .permission,
               surface: surface ?? RequestAudit.purpose ?? NoNoRequestContext.current?.surface)
    }

    /// Convenience for quick or synchronous permission accesses.
    func recordPermission(_ permission: SensitivePermission,
                          action: String,
                          surface: String? = nil,
                          target: String? = nil,
                          targetName: String = "target",
                          details: [String: Any] = [:],
                          outcome: Outcome = .ok,
                          kind: String? = nil,
                          error: Error? = nil) {
        let ticket = beginPermission(permission, action: action, surface: surface)
        var payload: [String: Any] = [
            "permission": permission.rawValue,
            "action": action,
        ]
        if let target { payload[targetName] = target }
        for (k, v) in details { payload[k] = v }
        ticket.permissionPayload(payload, callName: target != nil ? targetName : nil, call: target)
        ticket.finish(outcome, error: error, kind: kind)
    }

    fileprivate func append(_ entry: Entry, request: URLRequest?, payload: [String: Any]?) {
        writes.async { [fileURL, payloadDirectory] in
            var current = self.loadFromDisk()
            self.addToLedger(entry)
            let before = self.withCopies(current)
            current.append(entry)
            self.prune(&current, now: entry.at)
            let dropped = before.subtracting(self.withCopies(current))
            self.markPayloadless(&current)

            if let dir = payloadDirectory {
                // Parsed and pretty-printed here, on the write queue: a chat body
                // is the whole conversation, and the request that sent it, or
                // the main thread finishing it, shouldn't pay for the copy.
                let kept = request.map(RequestAudit.describe) ?? payload
                if let kept, let payloadData = try? JSONSerialization.data(
                    withJSONObject: kept,
                    options: [.sortedKeys, .withoutEscapingSlashes]) {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? payloadData.write(to: dir.appendingPathComponent("\(entry.id.uuidString).json"),
                                           options: .atomic)
                }
                for id in dropped {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id.uuidString).json"))
                }
            }
            self.save(current)
        }
    }

    /// The newest `maxPayloads` records that can have a copy.
    private func withCopies(_ list: [Entry]) -> Set<UUID> {
        Set(list.lazy.filter { $0.service == nil }.suffix(maxPayloads).map(\.id))
    }

    /// Oldest first, newest last. Loaded on demand from disk so the audit log
    /// costs zero resident RAM while Settings → Audit is closed.
    var recent: [Entry] {
        writes.sync { flush(); return loadFromDisk() }
    }

    /// Async variant for UI callers (such as `AuditPane` inside SwiftUI's
    /// `.onReceive` / `UpdateGroup` lock) so the main thread never blocks on
    /// `writes.sync` or disk decoding.
    func loadRecent(_ completion: @escaping @MainActor ([Entry]) -> Void) {
        writes.async {
            self.flush()
            let list = self.loadFromDisk()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(list) }
            }
        }
    }

    /// Summary of proactive token usage over a rolling window.
    struct ProactiveUsageSummary: Equatable, Sendable {
        let proactiveTokens: Int
        let totalTokens: Int
        /// Proactive checks (agent runs), not model requests: one check makes
        /// a request per tool round.
        let proactiveRuns: Int
        /// Tokens by source, largest first. Adds up to `totalTokens`.
        var sources: [UsageShare] = []
        /// Share (0...1) of total tokens spent on proactive runs, or `nil` when
        /// there is no proactive (or total) token data recorded in that window.
        var share: Double? {
            guard totalTokens > 0, proactiveTokens > 0 else { return nil }
            return Double(proactiveTokens) / Double(totalTokens)
        }
    }

    /// What the tokens were spent on, as the usage breakdown groups it.
    enum UsageSource: String, CaseIterable, Sendable {
        case chats, proactive, copy, suggest, memory, upkeep, other

        init(surface: String) {
            switch surface {
            case NoNoRequestContext.ask, NoNoRequestContext.shortcut, NoNoRequestContext.forceTouch,
                 NoNoRequestContext.window, NoNoRequestContext.telegram, NoNoRequestContext.signal,
                 NoNoRequestContext.feishu, NoNoRequestContext.task:
                self = .chats
            case "proactive": self = .proactive
            case "copy": self = .copy
            case NoNoRequestContext.suggest: self = .suggest
            case NoNoRequestContext.memory: self = .memory
            case NoNoRequestContext.title, NoNoRequestContext.naming, "reply-check", "ack":
                self = .upkeep
            default: self = .other
            }
        }
    }

    struct UsageShare: Equatable, Identifiable, Sendable {
        let source: UsageSource
        let tokens: Int
        /// 0...1 of the day's tokens.
        let share: Double
        var id: UsageSource { source }
    }

    // MARK: - Daily usage ledger

    /// Per-day token totals and proactive check counts, kept apart from the
    /// 1,000-record log. That log fills in about a day on a busy Mac, so a
    /// 7-day figure read from it covered far less than 7 days.
    /// `day -> ["total": tokens, "proactive": tokens, "runs": checks,
    /// "by.<surface>": tokens]`. Proactive has only its own key.
    private static let ledgerKey = "requestAudit.usageByDay"
    private static let surfacePrefix = "by."
    /// Set once the ledger holds per-surface counts.
    private static let ledgerSurfacesKey = "requestAudit.usageBySurface"
    private static let ledgerDays = 8

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static func dayKey(_ date: Date) -> String { dayFormatter.string(from: date) }

    /// In-memory ledger cache on `writes`. Keeps `UserDefaults.standard.set`
    /// off the serial write queue: writing `UserDefaults` synchronously posts
    /// `didChangeNotification`, which SwiftUI's `UserDefaultObserver` handles
    /// by locking `UpdateGroup` — deadlocking if the main thread is inside
    /// `UpdateGroup` waiting on `writes.sync`.
    private var cachedLedger: [String: [String: Int]]?

    /// Called on `writes`.
    private func loadLedger(seedingRunsBefore cutoff: Date = .distantFuture) -> [String: [String: Int]] {
        if let cachedLedger { return cachedLedger }
        let loaded: [String: [String: Int]]
        if let ledger = UserDefaults.standard.dictionary(forKey: Self.ledgerKey) as? [String: [String: Int]] { // internal-state: usage ledger
            if UserDefaults.standard.bool(forKey: Self.ledgerSurfacesKey) { // internal-state: usage ledger
                loaded = ledger
            } else {
                loaded = addSurfaces(to: ledger)
            }
        } else {
            loaded = seedLedger(runsBefore: cutoff)
        }
        cachedLedger = loaded
        return loaded
    }

    /// A ledger from before per-surface counts: take them from the records the
    /// log still holds. What the log no longer has is reported as `other`.
    private func addSurfaces(to ledger: [String: [String: Int]]) -> [String: [String: Int]] {
        var logged: [String: [String: Int]] = [:]
        for entry in loadFromDisk() {
            Self.add(entry, to: &logged)
        }
        var ledger = ledger
        for (day, row) in logged where ledger[day] != nil {
            for (key, tokens) in row where key.hasPrefix(Self.surfacePrefix) {
                ledger[day]?[key] = tokens
            }
        }
        persistLedgerToDefaults(ledger)
        return ledger
    }

    /// First run with the ledger: start it from the records the log still
    /// holds, and the proactive run log (last 24 hours), so the card doesn't
    /// open empty.
    private func seedLedger(runsBefore cutoff: Date) -> [String: [String: Int]] {
        var ledger: [String: [String: Int]] = [:]
        for entry in loadFromDisk() {
            Self.add(entry, to: &ledger)
        }
        let runs = UserDefaults.standard.array(forKey: "proactive.generations") as? [Date] ?? [] // internal-state: run log
        for at in runs where at < cutoff {
            ledger[Self.dayKey(at), default: [:]]["runs", default: 0] += 1
        }
        return ledger
    }

    private static func add(_ entry: Entry, to ledger: inout [String: [String: Int]]) {
        guard entry.transport == .http || entry.transport == .cli else { return }
        guard entry.tokens > 0 else { return }
        // Weight cached prompt reads at 1/10 so multi-turn cache hits reflect
        // real token cost rather than inflating proactive share.
        let cached = min(entry.inputTokens, max(0, entry.cachedInputTokens ?? 0))
        let effectiveTokens = max(1, (entry.inputTokens - cached) + (cached / 10) + entry.outputTokens)
        let key = dayKey(entry.at)
        ledger[key, default: [:]]["total", default: 0] += effectiveTokens
        if entry.surface == "proactive" {
            ledger[key, default: [:]]["proactive", default: 0] += effectiveTokens
        } else if let surface = entry.surface, !surface.isEmpty {
            ledger[key, default: [:]][surfacePrefix + surface, default: 0] += effectiveTokens
        }
    }

    /// Called on `writes`.
    private func saveLedger(_ ledger: [String: [String: Int]], now: Date) {
        let oldest = Self.dayKey(now.addingTimeInterval(-Double(Self.ledgerDays) * 24 * 60 * 60))
        let kept = ledger.filter { $0.key >= oldest }
        cachedLedger = kept
        persistLedgerToDefaults(kept)
    }

    /// Persist the ledger to `UserDefaults` on the main queue, never on `writes`.
    private func persistLedgerToDefaults(_ ledger: [String: [String: Int]]) {
        DispatchQueue.main.async {
            UserDefaults.standard.set(ledger, forKey: Self.ledgerKey) // internal-state: usage ledger
            UserDefaults.standard.set(true, forKey: Self.ledgerSurfacesKey) // internal-state: usage ledger
        }
    }

    fileprivate func addToLedger(_ entry: Entry) {
        var ledger = loadLedger()
        Self.add(entry, to: &ledger)
        saveLedger(ledger, now: entry.at)
    }

    /// One proactive check started (`ProactiveEngine.maybeRun`).
    func noteProactiveRun(at date: Date = Date()) {
        writes.async {
            var ledger = self.loadLedger(seedingRunsBefore: date)
            ledger[Self.dayKey(date), default: [:]]["runs", default: 0] += 1
            self.saveLedger(ledger, now: date)
        }
    }

    /// Token usage breakdown for proactive runs over the last `days` calendar
    /// days, today included.
    func proactiveUsageSummary(days: Int = 1, now: Date = Date()) -> ProactiveUsageSummary {
        let ledger = writes.sync { loadLedger() }
        let oldest = Self.dayKey(now.addingTimeInterval(-Double(days - 1) * 24 * 60 * 60))
        var total = 0, proactive = 0, runs = 0
        var bySource: [UsageSource: Int] = [:]
        for (day, row) in ledger where day >= oldest {
            total += row["total"] ?? 0
            proactive += row["proactive"] ?? 0
            runs += row["runs"] ?? 0
            for (key, tokens) in row where key.hasPrefix(Self.surfacePrefix) {
                let source = UsageSource(surface: String(key.dropFirst(Self.surfacePrefix.count)))
                bySource[source, default: 0] += tokens
            }
        }
        bySource[.proactive] = proactive
        // Requests with no surface, and days the log no longer covered.
        bySource[.other, default: 0] += max(0, total - bySource.values.reduce(0, +))
        let sources = UsageSource.allCases.compactMap { source -> UsageShare? in
            guard total > 0, let tokens = bySource[source], tokens > 0 else { return nil }
            return UsageShare(source: source, tokens: tokens, share: Double(tokens) / Double(total))
        }.sorted { $0.tokens > $1.tokens }
        return ProactiveUsageSummary(proactiveTokens: proactive, totalTokens: total,
                                     proactiveRuns: runs, sources: sources)
    }

    /// Share (0...1) of model tokens spent on proactive runs over the last
    /// `days` days, or `nil` when there is no proactive (or total) token data
    /// recorded in that window.
    func proactiveUsageShare(days: Int = 1, now: Date = Date()) -> Double? {
        proactiveUsageSummary(days: days, now: now).share
    }

    /// What was sent for one record, pretty-printed JSON. Nil when no copy was
    /// kept (an older record) or it has been pruned.
    func payload(for id: UUID) -> String? {
        guard let dir = payloadDirectory,
              let data = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).json"))
        else { return nil }
        // Stored compact; pretty-printed only here, when someone reads it.
        if let object = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(
               withJSONObject: object,
               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            return String(data: pretty, encoding: .utf8)
        }
        return String(data: data, encoding: .utf8)
    }

    func clear() {
        writes.async { [fileURL, payloadDirectory] in
            self.open = [:]
            self.unsaved = []
            if let dir = payloadDirectory { try? FileManager.default.removeItem(at: dir) }
            if let url = fileURL { try? FileManager.default.removeItem(at: url) }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: RequestAudit.didChange, object: nil)
            }
        }
    }

    // MARK: - What was sent

    /// Header and query names that carry a credential. Matched as substrings,
    /// lowercased, so `x-api-key`, `x-goog-api-key` and `Authorization` all go.
    private static let secretNames = ["authorization", "api-key", "apikey", "api_key",
                                      "token", "cookie", "secret", "password"]

    private static func isSecret(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "key" || secretNames.contains { lower.contains($0) }
    }

    /// The one argument that says what a tool call did, named the way the tool
    /// named it. Ordered by how much it tells the reader: a search's query, a
    /// page, a command, a file, a pattern. A tool that spelled its argument
    /// something else falls back to its only string argument, and a call whose
    /// shape can't be put in one line is left without one.
    private static let callArguments = ["query", "command", "url", "file_path", "path",
                                        "pattern", "prompt", "text", "name"]

    fileprivate static func callSummary(in input: [String: Any]) -> (name: String, value: String)? {
        func line(_ raw: String) -> String? {
            let text = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return text.count > 240 ? String(text.prefix(240)) + "…" : text
        }
        for name in callArguments {
            if let raw = input[name] as? String, let value = line(raw) {
                return (name, value)
            }
        }
        let strings = input.values.compactMap { ($0 as? String).flatMap(line) }
        guard strings.count == 1,
              let name = input.first(where: { ($0.value as? String).flatMap(line) != nil })?.key
        else { return nil }
        return (name, strings[0])
    }

    /// The request's URL without credential query items, and (`describe`) the copy to keep:
    /// method, URL, the non-credential headers, and the body — parsed when it
    /// is JSON, so the copy reads as the structure it was, else as text.
    fileprivate static func publicURL(_ raw: URL) -> String? {
        guard var parts = URLComponents(url: raw, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = parts.queryItems?.filter { !isSecret($0.name) }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        return parts.string
    }

    fileprivate static func describe(_ request: URLRequest) -> [String: Any] {
        let url = request.url.flatMap(publicURL)
        var payload: [String: Any] = ["method": request.httpMethod ?? "GET"]
        if let url { payload["url"] = url }
        let headers = (request.allHTTPHeaderFields ?? [:]).filter { !isSecret($0.key) }
        if !headers.isEmpty { payload["headers"] = headers }
        if let body = request.httpBody, !body.isEmpty {
            if let json = try? JSONSerialization.jsonObject(with: body) {
                payload["body"] = scrub(json)
            } else {
                payload["body"] = String(data: body, encoding: .utf8) ?? "<\(body.count) bytes>"
            }
        }
        return payload
    }

    /// Replace inline image data with a short note of what it was. A data URL
    /// keeps its media type; a bare base64 string over 4 KB (Anthropic's and
    /// Gemini's image blocks) keeps only its size. Everything else is kept as is.
    fileprivate static func scrub(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { scrub($0) }
        case let list as [Any]:
            return list.map { scrub($0) }
        case let text as String:
            if text.hasPrefix("data:"), let comma = text.firstIndex(of: ","),
               text[..<comma].hasSuffix(";base64") {
                let type = text.dropFirst(5).prefix { $0 != ";" }
                return "<\(type), \(text.count - text.distance(from: text.startIndex, to: comma)) base64 characters>"
            }
            if text.count > 4096, !text.contains(" "), !text.contains("\n"),
               text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=" }) {
                return "<\(text.count) base64 characters>"
            }
            return text
        default:
            return value
        }
    }

    /// A failure's own words, when it has any: a provider's error message, or
    /// the error's description. Cut to 300 characters.
    fileprivate static func message(for error: Error?) -> String? {
        guard let error, !(error is CancellationError) else { return nil }
        var text: String
        if case let .http(_, _, body, _) = error as? OpenAICompatAIService.ServiceError,
           let detail = OpenAICompatAIService.ServiceError.detail(from: body) {
            text = detail
        } else {
            text = error.localizedDescription
        }
        text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    // MARK: - Persistence

    private func loadFromDisk() -> [Entry] {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              var kept = try? JSONDecoder().decode([Entry].self, from: data)
        else { return [] }
        prune(&kept, now: Date())
        return kept
    }

    /// Records older than the newest `maxPayloads` no longer have a copy on
    /// disk; say so, so Details doesn't offer one.
    private func markPayloadless(_ list: inout [Entry]) {
        let copies = withCopies(list)
        for i in list.indices where list[i].hasPayload == true && !copies.contains(list[i].id) {
            list[i].hasPayload = false
        }
    }

    /// Once per launch: delete every payload file that no record among the
    /// newest `maxPayloads` points to — copies left behind by records pruned
    /// before files were deleted with them, and copies past the window. The
    /// list is rewritten when that changes which records have a copy.
    private func sweepPayloads() {
        guard let dir = payloadDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir, includingPropertiesForKeys: nil)
        else { return }
        var current = loadFromDisk()
        let keep = Set(withCopies(current).map(\.uuidString))
        for file in files where file.pathExtension == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            if !keep.contains(name) { try? FileManager.default.removeItem(at: file) }
        }
        let flagged = current.filter { $0.hasPayload == true }.count
        markPayloadless(&current)
        if current.filter({ $0.hasPayload == true }).count != flagged,
           let url = fileURL, let data = try? JSONEncoder().encode(current) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Drop the tail past the count cap and anything past the age cap. Oldest
    /// first, so both cuts are from the front.
    private func prune(_ list: inout [Entry], now: Date) {
        var services = list.lazy.filter { $0.service != nil }.count - maxServiceEntries
        if services > 0 {
            list.removeAll { entry in
                guard services > 0, entry.service != nil else { return false }
                services -= 1
                return true
            }
        }
        var requests = list.lazy.filter { $0.service == nil }.count - maxEntries
        if requests > 0 {
            list.removeAll { entry in
                guard requests > 0, entry.service == nil else { return false }
                requests -= 1
                return true
            }
        }
        let cutoff = now.addingTimeInterval(-maxAge)
        if let firstKept = list.firstIndex(where: { $0.at >= cutoff }) {
            if firstKept > 0 { list.removeFirst(firstKept) }
        } else {
            list.removeAll()
        }
    }
}
