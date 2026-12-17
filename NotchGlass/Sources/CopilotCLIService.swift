import Foundation

/// A model backend that runs the user's locally installed **GitHub Copilot CLI**
/// (`copilot`) and streams its answer back. The same keyless pattern as
/// `GrokCLIService`: the user's own `copilot login` (or `gh` sign-in, or a
/// `COPILOT_GITHUB_TOKEN` / `GH_TOKEN` / `GITHUB_TOKEN`), billed to their Copilot
/// Pro / Pro+ / Business / Enterprise plan.
///
/// Only the official binary is run, through its documented non-interactive mode
/// (`copilot` with the prompt piped on stdin). Notch speaks no HTTP to GitHub and
/// never reads a token: sign-in detection looks for the environment variables, the
/// account list in `~/.copilot/config.json`, or a github.com entry in `gh`'s
/// `hosts.yml`.
///
/// One turn = one process. Copilot has no system-prompt flag, so the persona is
/// folded into the prompt ahead of the conversation (`CodexCLIService.composePrompt`).
/// `--available-tools web_fetch` leaves only web fetching (no shell, no files),
/// `--allow-all-urls` lets it fetch without a TTY prompt, custom instructions and
/// built-in MCP servers are off, and an ephemeral `-C` directory keeps it out of
/// the user's projects. Output is `--output-format json` JSONL: the
/// `assistant.message_delta` events carry the answer text.
struct CopilotCLIService: AIService {
    /// `--model` to pass; `nil` means the CLI's own default (its `model` setting).
    let model: String?

    /// The picker's default row: "use the CLI's configured model", no `--model`.
    static let defaultSentinel = "copilot"

    init(model: String? = nil) {
        let m = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (m.isEmpty || m == Self.defaultSentinel) ? nil : m
    }

    // MARK: - Availability

    private static let candidatePaths: [String] = {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            "\(home)/.local/bin/copilot",
            "\(home)/.npm-global/bin/copilot",
        ]
    }()

    private static let resolveLock = NSLock()
    /// `nil` = never resolved; `.some(nil)` = resolved to "no binary".
    private static var cachedBinary: String??
    private static let warmLock = NSLock()
    private static var warmingUp = false

    /// The resolved binary path. Blocking on a cold cache; never call on main.
    static func resolveBinary() -> String? {
        resolveLock.lock(); defer { resolveLock.unlock() }
        if let cached = cachedBinary { return cached }
        let resolved = locateBinary()
        cachedBinary = .some(resolved)
        return resolved
    }

    /// The resolved binary without waiting: `nil` (and a warm-up started) until
    /// the resolution lands.
    static func resolvedBinaryIfReady() -> String? {
        var known: String?? = nil
        if resolveLock.try() {
            known = cachedBinary
            resolveLock.unlock()
        }
        if let known { return known }
        warmUp()
        return nil
    }

    static var isAvailabilityResolved: Bool {
        guard resolveLock.try() else { return false }
        defer { resolveLock.unlock() }
        return cachedBinary != nil
    }

    /// Resolve the binary and read the model list off the main thread.
    static func warmUp() {
        warmLock.lock()
        guard !warmingUp else { warmLock.unlock(); return }
        warmingUp = true
        warmLock.unlock()
        DispatchQueue.global(qos: .utility).async {
            _ = resolveBinary()
            warmLock.lock(); warmingUp = false; warmLock.unlock()
            refreshModels()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .cliAvailabilityResolved, object: nil)
            }
        }
    }

    private static func locateBinary() -> String? {
        let fm = FileManager.default
        for p in candidatePaths where fm.isExecutableFile(atPath: p) {
            if smokeTest(p) { return p }
        }
        if let p = ShellEnvironment.which(["copilot"]), smokeTest(p) { return p }
        return nil
    }

    private static func smokeTest(_ path: String) -> Bool {
        let p = ShellEnvironment.makeProcess(path, ["--version"])
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private static var copilotHome: String {
        if let home = ProcessInfo.processInfo.environment["COPILOT_HOME"], !home.isEmpty { return home }
        return "\(NSHomeDirectory())/.copilot"
    }

    /// Whether a credential the CLI will use is present. Reads only markers:
    /// whether the token variables are set, whether `config.json` lists a
    /// signed-in account, whether `gh` has a github.com entry. Never a token.
    static func authExists() -> Bool {
        let env = ProcessInfo.processInfo.environment
        for name in ["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"] {
            if let v = env[name], !v.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        }
        if let text = try? String(contentsOfFile: "\(copilotHome)/config.json", encoding: .utf8),
           text.contains("\"logged_in_users\"") || text.contains("\"last_logged_in_user\"") {
            return true
        }
        let ghConfig = env["GH_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(NSHomeDirectory())/.config/gh"
        if let hosts = try? String(contentsOfFile: "\(ghConfig)/hosts.yml", encoding: .utf8),
           hosts.split(separator: "\n").contains(where: { $0.hasPrefix("github.com:") }) {
            return true
        }
        return false
    }

    static var isAvailable: Bool { resolvedBinaryIfReady() != nil && authExists() }

    // MARK: - Models

    private static let modelLock = NSLock()
    private static var cachedModels: [String]?

    /// The model ids the CLI accepts, from `copilot help config`; the default
    /// sentinel until that read lands.
    static var availableModelIDs: [String] {
        modelLock.lock(); defer { modelLock.unlock() }
        let models = cachedModels ?? []
        return models.isEmpty ? [defaultSentinel] : models
    }

    static var defaultModel: String {
        readConfiguredModel() ?? defaultSentinel
    }

    static func refreshModels(force: Bool = false) {
        modelLock.lock()
        let alreadyHave = (cachedModels?.isEmpty == false)
        modelLock.unlock()
        if alreadyHave, !force { return }
        guard let binary = resolveBinary() else { return }
        let models = listModels(binary)
        if force, models.isEmpty { return }
        modelLock.lock(); cachedModels = models; modelLock.unlock()
    }

    /// `copilot help config` lists every value its `model` setting takes, one
    /// `- "id"` line each, right under the `model` entry.
    private static func listModels(_ binary: String) -> [String] {
        let p = ShellEnvironment.makeProcess(binary, ["help", "config"])
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return parseModelList(text)
    }

    static func parseModelList(_ text: String) -> [String] {
        var out: [String] = []
        var inModel = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !inModel {
                if line.hasPrefix("`model`:") { inModel = true }
                continue
            }
            guard line.hasPrefix("- \"") else {
                if out.isEmpty { continue }   // the entry's own description lines
                break
            }
            let id = line.dropFirst(3).prefix { $0 != "\"" }
            if !id.isEmpty { out.append(String(id)) }
        }
        return out
    }

    /// The `model` the user set in `~/.copilot/settings.json`, if any.
    private static func readConfiguredModel() -> String? {
        guard let text = try? String(contentsOfFile: "\(copilotHome)/settings.json", encoding: .utf8)
        else { return nil }
        // settings.json may carry `//` comments; drop them before parsing.
        let stripped = text.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        guard let obj = try? JSONSerialization.jsonObject(with: Data(stripped.utf8)) as? [String: Any],
              let model = obj["model"] as? String, !model.isEmpty
        else { return nil }
        return model
    }

    // MARK: - Sign in

    /// Spawn `copilot login`, which opens the browser sign-in on a desktop. Output
    /// is discarded so a full pipe can't block the child.
    @discardableResult
    static func reauthorize() -> Bool {
        guard let binary = resolveBinary() else { return false }
        let p = ShellEnvironment.makeProcess(binary, ["login", "--web-flow"])
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        return true
    }

    // MARK: - Streaming

    private static let timeout: TimeInterval = 180

    func stream(system: String, messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            guard let binary = Self.resolveBinary() else {
                continuation.finish(throwing: CopilotError.notInstalled); return
            }
            guard Self.authExists() else {
                continuation.finish(throwing: CopilotError.notSignedIn); return
            }

            let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("notch-copilot-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            let cleanup = { try? FileManager.default.removeItem(at: workDir) }

            let prompt = CodexCLIService.composePrompt(system: system, messages: messages)

            var args = ["--output-format", "json",
                        "--stream", "on",
                        "--no-auto-update",
                        "--no-ask-user",
                        "--no-custom-instructions",
                        "--disable-builtin-mcps",
                        "--available-tools", "web_fetch",
                        "--allow-all-urls",
                        "-C", workDir.path]
            if let model { args += ["--model", model] }

            let process = ShellEnvironment.makeProcess(binary, args, cwd: workDir)
            let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
            process.standardInput = inPipe
            process.standardOutput = outPipe
            process.standardError = errPipe

            let audit = RequestAudit.shared.begin(provider: Provider.copilotCode.displayName,
                                                  model: model ?? "",
                                                  host: "copilot",
                                                  transport: .cli)
            audit.attempt()
            audit.command(binary, args, stdin: prompt, files: [:])
            let state = CopilotStreamState()
            state.audit = audit

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                for text in state.ingest(data) {
                    audit.firstToken()
                    continuation.yield(text)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { state.appendStderr(data) }
            }

            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeout, execute: watchdog)

            process.terminationHandler = { proc in
                watchdog.cancel()
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                // Lines still buffered when the pipe closed.
                for text in state.ingest(outPipe.fileHandleForReading.readDataToEndOfFile()) {
                    continuation.yield(text)
                }
                let snapshot = state.finish()
                cleanup()

                if let msg = snapshot.failure {
                    audit.finish(.failed, kind: "cli")
                    continuation.finish(throwing: CopilotError.classify(msg, type: snapshot.failureType))
                } else if !snapshot.yieldedAny {
                    audit.finish(.failed, kind: "cli")
                    if proc.terminationStatus != 0 || !snapshot.stderrError.isEmpty {
                        continuation.finish(throwing: CopilotError.classify(snapshot.stderrError, type: nil))
                    } else {
                        continuation.finish(throwing: CopilotError.noOutput)
                    }
                } else {
                    audit.finish(.ok)
                    continuation.finish()
                }
            }

            continuation.onTermination = { _ in
                if process.isRunning {
                    audit.finish(.cancelled)
                    process.terminate()
                }
            }

            do {
                try process.run()
                let handle = inPipe.fileHandleForWriting
                DispatchQueue.global(qos: .userInitiated).async {
                    try? handle.write(contentsOf: Data(prompt.utf8))
                    try? handle.close()
                }
            } catch {
                cleanup()
                audit.finish(.failed, kind: "spawn")
                continuation.finish(throwing: CopilotError.spawnFailed(error.localizedDescription))
            }
        }
    }
}

// MARK: - Stream state

/// Line-buffers the CLI's JSONL. `assistant.message_delta` carries answer text in
/// `data.deltaContent`; `assistant.message` carries a whole message, used only when
/// that message streamed no deltas; `assistant.usage` reports tokens;
/// `session.error` is a failure. Lock-guarded: the handlers run on different queues.
private final class CopilotStreamState {
    var audit: RequestAudit.Ticket?
    private let lock = NSLock()
    private var stdoutBuffer = Data()
    private var stderrText = ""
    private var yieldedAny = false
    private var deltaMessageIDs: Set<String> = []
    /// Set when a message ends; the next text starts on a new paragraph.
    private var pendingBreak = false
    private var failure: String?
    private var failureType: String?

    struct Snapshot {
        let yieldedAny: Bool
        let failure: String?
        let failureType: String?
        /// The CLI's own `Error: …` line from stderr, else its last line.
        let stderrError: String
    }

    func ingest(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        stdoutBuffer.append(data)
        var out: [String] = []
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let line = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String
            else { continue }
            let payload = obj["data"] as? [String: Any] ?? [:]
            switch type {
            case "assistant.message_delta":
                if let id = payload["messageId"] as? String { deltaMessageIDs.insert(id) }
                if let text = payload["deltaContent"] as? String, !text.isEmpty {
                    out.append(emit(text))
                }
            case "assistant.message":
                let id = payload["messageId"] as? String ?? ""
                if !deltaMessageIDs.contains(id),
                   let text = payload["content"] as? String, !text.isEmpty {
                    out.append(emit(text))
                }
                if yieldedAny { pendingBreak = true }
            case "assistant.usage":
                let input = payload["inputTokens"] as? Int ?? 0
                let output = payload["outputTokens"] as? Int ?? 0
                if input > 0 || output > 0 {
                    TokenMeter.shared.record(input: input, output: output)
                    audit?.tokens(input: input, output: output)
                }
            case "session.error":
                failure = payload["message"] as? String ?? "unknown error"
                failureType = payload["errorType"] as? String
            default:
                break
            }
        }
        return out
    }

    /// `text`, preceded by a paragraph break when it starts a later message.
    private func emit(_ text: String) -> String {
        defer { yieldedAny = true; pendingBreak = false }
        return pendingBreak && yieldedAny ? "\n\n" + text : text
    }

    func appendStderr(_ data: Data) {
        guard let s = String(data: data, encoding: .utf8) else { return }
        lock.lock(); defer { lock.unlock() }
        stderrText += s
        if stderrText.count > 4000 { stderrText = String(stderrText.suffix(4000)) }
    }

    func finish() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let lines = stderrText.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        let errorLine = lines.first(where: { $0.hasPrefix("Error:") })
            .map { String($0.dropFirst("Error:".count)).trimmingCharacters(in: .whitespaces) }
            ?? lines.last ?? ""
        return Snapshot(yieldedAny: yieldedAny, failure: failure,
                        failureType: failureType, stderrError: errorLine)
    }
}

// MARK: - Errors

enum CopilotError: LocalizedError {
    case notInstalled
    case notSignedIn
    case authExpired
    case noAccess(String)
    case spawnFailed(String)
    case runFailed(String)
    case noOutput

    static func classify(_ message: String, type: String?) -> CopilotError {
        let m = message.lowercased()
        if type == "authentication" || m.contains("copilot login") || m.contains("not authenticated")
            || m.contains("no authentication") || m.contains("bad credentials") {
            return .authExpired
        }
        if type == "authorization" || type == "policy" || m.contains("access denied by policy")
            || m.contains("not have access") || m.contains("subscription") {
            return .noAccess(message)
        }
        return .runFailed(message)
    }

    var errorDescription: String? {
        switch self {
        case .notInstalled: return L("copilot.error.notInstalled")
        case .notSignedIn:  return L("copilot.error.notSignedIn")
        case .authExpired:  return L("copilot.error.authExpired")
        case .noOutput:     return L("copilot.error.noOutput")
        case .noAccess(let d):
            let base = L("copilot.error.noAccess")
            return d.isEmpty ? base : "\(base) (\(d))"
        case .spawnFailed(let d):
            let base = L("copilot.error.spawnFailed")
            return d.isEmpty ? base : "\(base) (\(d))"
        case .runFailed(let d):
            let base = L("copilot.error.runFailed")
            return d.isEmpty ? base : "\(base) \(d)"
        }
    }
}
