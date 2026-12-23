import Foundation

/// Where each provider's API key lives. Stored in `UserDefaults` — a plain plist
/// in the app's preferences. Every `Provider` gets its own entry, so switching
/// backends doesn't clobber the other one's key.
///
/// Lookup order per provider (see `current(for:)`):
///   1. The provider's env var (e.g. `MIMO_API_KEY`, `DEEPSEEK_API_KEY`) — handy
///      for local dev / debugging.
///   2. The `UserDefaults` entry the user typed into Settings.
///   3. A built-in default, if any (none ship by default — every provider's key
///      is supplied by the user).
/// The env var wins so you can run with a throwaway key without touching the
/// stored one.
///
/// Why not the Keychain? These are client-side keys anyway — anyone who can run
/// the app can recover them, so the Keychain's encryption buys little here. In
/// exchange it triggers the system "wants to use your confidential information"
/// authorization prompt (especially across rebuilds with changing ad-hoc
/// signatures), which is more annoying than it's worth for a personal local app.
/// `UserDefaults` keeps the key in a plist under the user's own account — low
/// real-world risk for this use case, and no prompts. nono's gateway token is
/// kept the same way, under `api_key.nono`.
///
/// ⚠️ The trade-off: the key is stored in plaintext, so any process that can read
/// your user defaults can read it. Fine for personal use; before distributing the
/// app to others, move the key behind a small backend so it never ships or sits
/// on disk in the clear.
enum APIKeyStore {
    private static let instaBoxDefaultsKey = "api_key.instabox"
    private static let daytonaDefaultsKey = "api_key.daytona"
    private static let modalTokenIDDefaultsKey = "api_key.modal_token_id"
    private static let modalTokenSecretDefaultsKey = "api_key.modal_token_secret"

    /// The InstaBox key: `INSTABOX_API_KEY`, then what connecting stored.
    static func currentInstaBoxKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["INSTABOX_API_KEY"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        return UserDefaults.standard.string(forKey: instaBoxDefaultsKey)
    }

    static func saveInstaBoxKey(_ key: String) {
        if key.isEmpty {
            UserDefaults.standard.removeObject(forKey: instaBoxDefaultsKey)
        } else {
            UserDefaults.standard.set(key, forKey: instaBoxDefaultsKey)
        }
    }

    /// The Daytona key: `DAYTONA_API_KEY`, then what the user saved in Settings.
    static func currentDaytonaKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["DAYTONA_API_KEY"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        let stored = UserDefaults.standard.string(forKey: daytonaDefaultsKey)? // internal-state: user-supplied Daytona API key
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stored?.isEmpty == false) ? stored : nil
    }

    static func saveDaytonaKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: daytonaDefaultsKey) // internal-state: user-supplied Daytona API key
        } else {
            UserDefaults.standard.set(trimmed, forKey: daytonaDefaultsKey) // internal-state: user-supplied Daytona API key
        }
    }

    /// The Modal Token ID: `MODAL_TOKEN_ID`, then what the user saved in Settings.
    static func currentModalTokenID() -> String? {
        if let env = ProcessInfo.processInfo.environment["MODAL_TOKEN_ID"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stored = UserDefaults.standard.string(forKey: modalTokenIDDefaultsKey)? // internal-state: user-supplied Modal token ID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stored?.isEmpty == false) ? stored : nil
    }

    /// The Modal Token Secret: `MODAL_TOKEN_SECRET`, then what the user saved in Settings.
    static func currentModalTokenSecret() -> String? {
        if let env = ProcessInfo.processInfo.environment["MODAL_TOKEN_SECRET"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stored = UserDefaults.standard.string(forKey: modalTokenSecretDefaultsKey)? // internal-state: user-supplied Modal token secret
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stored?.isEmpty == false) ? stored : nil
    }

    static func currentModalCredentials() -> (tokenID: String, tokenSecret: String)? {
        guard let id = currentModalTokenID(), let secret = currentModalTokenSecret() else { return nil }
        return (id, secret)
    }

    static func saveModalCredentials(tokenID: String, tokenSecret: String) {
        let id = tokenID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = tokenSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty {
            UserDefaults.standard.removeObject(forKey: modalTokenIDDefaultsKey) // internal-state: user-supplied Modal token ID
        } else {
            UserDefaults.standard.set(id, forKey: modalTokenIDDefaultsKey) // internal-state: user-supplied Modal token ID
        }
        if secret.isEmpty {
            UserDefaults.standard.removeObject(forKey: modalTokenSecretDefaultsKey) // internal-state: user-supplied Modal token secret
        } else {
            UserDefaults.standard.set(secret, forKey: modalTokenSecretDefaultsKey) // internal-state: user-supplied Modal token secret
        }
    }

    private static let keyPrefix = "api_key."
    private static let modelKeyPrefix = "model."
    private static let selectedProviderKey = "selected_provider"
    private static let broughtProviderKey = "brought_provider"

    /// Built-in development keys, used only when no env var and no stored entry
    /// are present for that provider. None ship by default — every provider's key
    /// comes from the env var or the Settings entry.
    ///
    /// ⚠️ Anything returned here would ship inside the app bundle — anyone with
    /// the `.app` could extract it. Keep these empty for distribution; if you ever
    /// add one for local convenience, remove it before shipping and rotate it if
    /// it leaks.
    private static func bundledKey(for _: Provider) -> String {
        ""   // no bundled keys — every provider's key is user-supplied
    }

    // MARK: - Selected provider

    /// Which backend is active. Persisted in `UserDefaults`. When the user has
    /// never explicitly picked one, prefer a provider they already configured a
    /// key for (installs that predate this default never wrote the selection),
    /// and otherwise default to Notchi Balance — the only backend that needs no setup at
    /// all. Every install registers with the gateway at launch
    /// (see `AppDelegate`), so a fresh one already has an account and the welcome
    /// gift behind it, and the first question can be asked without connecting
    /// anything.
    static var selectedProvider: Provider {
        get {
            let raw = UserDefaults.standard.string(forKey: selectedProviderKey) ?? ""
            // A saved pick the app no longer offers still decodes — Command Code
            // while it is switched off (`CommandCodeCLIService.isRetired`), nono while
            // its gateway is gated off (`Provider.nonoIsLive`). Drop it here so it
            // resolves like "never picked one" instead of selecting a backend that
            // cannot answer and that no menu would let the user leave.
            if let chosen = Provider(rawValue: raw), Provider.offered.contains(chosen) {
                return chosen
            }
            if let configured = Provider.offered.first(where: { read($0) != nil }) {
                return configured
            }
            return Provider.offered.contains(.nono) ? .nono : .openrouter
        }
        set {
            let old = selectedProvider
            if old != newValue {
                ModelSwitchLog.write("provider \(old.rawValue) -> \(newValue.rawValue)")
            }
            UserDefaults.standard.set(newValue.rawValue, forKey: selectedProviderKey)
            // Every switch to a backend the user brought retargets the Settings
            // Model pane too (see `broughtProvider`) — whichever surface made it.
            if !newValue.isFirstParty { broughtProvider = newValue }
        }
    }

    /// The backend the user brought themselves: the one Settings' Model pane
    /// configures, and the only kind it can.
    ///
    /// Not the same question as `selectedProvider`. Notchi is picked on the panel,
    /// from the model menu there; it has no key to paste and no model to choose, so
    /// there is nothing about it for that pane to show. Selecting it therefore
    /// leaves the pane exactly as it was — still the vendor you set up, still its
    /// model — instead of replacing both rows with a backend they cannot describe.
    ///
    /// Resolves like `selectedProvider` when nothing is stored: the active backend
    /// if it is one of theirs, then any provider with a key, then OpenRouter.
    static var broughtProvider: Provider {
        get {
            let raw = UserDefaults.standard.string(forKey: broughtProviderKey) ?? ""
            if let chosen = Provider(rawValue: raw),
               Provider.offered.contains(chosen), !chosen.isFirstParty {
                return chosen
            }
            let active = selectedProvider
            if !active.isFirstParty { return active }
            if let configured = Provider.offered.first(where: {
                !$0.isFirstParty && read($0) != nil
            }) {
                return configured
            }
            return .openrouter
        }
        set {
            guard !newValue.isFirstParty else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: broughtProviderKey)
        }
    }

    // MARK: - Effective / stored key

    /// The effective key to use right now for `provider`:
    /// env var → stored entry → bundled default. `nil` when none is available.
    static func current(for provider: Provider) -> String? {
        // `getenv`, not `ProcessInfo.environment`: that builds the whole
        // environment dictionary per call, and model menus call this per render.
        if let raw = getenv(provider.envVarName), case let env = String(cString: raw),
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        if let stored = read(provider) { return stored }
        if provider == .deeprelay, let cli = deepRelayCLIToken() { return cli }
        let bundled = bundledKey(for: provider)
        return bundled.isEmpty ? nil : bundled
    }

    // MARK: - DeepRelay CLI credentials (`deeprelay login`)

    private static let deepRelayCLILock = NSLock()
    /// Cached token from `deeprelay auth token` when `credentials.json` wasn't
    /// directly readable or didn't match known keys. Double-optional: `nil` = not
    /// probed yet; `.some(nil)` = probed and unavailable.
    private static var cachedDeepRelayCLIToken: String??
    private static var warmingDeepRelayCLI = false

    /// Paths where `deeprelay login` stores its credentials file.
    private static func deepRelayCredentialsPaths() -> [String] {
        var paths: [String] = []
        if let raw = getenv("XDG_CONFIG_HOME") {
            let xdg = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !xdg.isEmpty { paths.append("\(xdg)/deeprelay/credentials.json") }
        }
        paths.append("\(NSHomeDirectory())/.config/deeprelay/credentials.json")
        return paths
    }

    /// Read the CLI inference key from `deeprelay login`'s credentials file, or
    /// the cached `deeprelay auth token` output. Render-safe (never spawns).
    static func deepRelayCLIToken() -> String? {
        if let fileToken = readDeepRelayCredentialsFile() { return fileToken }
        deepRelayCLILock.lock()
        let cached = cachedDeepRelayCLIToken
        deepRelayCLILock.unlock()
        if let cached { return cached }
        warmDeepRelayCLIToken()
        return nil
    }

    /// True when the local `deeprelay login` CLI provides a usable token.
    static func hasDeepRelayCLICredentials() -> Bool {
        deepRelayCLIToken() != nil
    }

    /// Probe `deeprelay auth token` off the main thread when the credentials file
    /// wasn't found or parsed. Idempotent per launch.
    static func warmDeepRelayCLIToken() {
        if readDeepRelayCredentialsFile() != nil { return }
        deepRelayCLILock.lock()
        guard cachedDeepRelayCLIToken == nil, !warmingDeepRelayCLI else {
            deepRelayCLILock.unlock()
            return
        }
        warmingDeepRelayCLI = true
        deepRelayCLILock.unlock()

        DispatchQueue.global(qos: .utility).async {
            let token = probeDeepRelayAuthToken()
            deepRelayCLILock.lock()
            cachedDeepRelayCLIToken = .some(token)
            warmingDeepRelayCLI = false
            deepRelayCLILock.unlock()
            if token != nil {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .cliAvailabilityResolved, object: nil)
                }
            }
        }
    }

    /// Manual re-detection from Settings: re-reads the credentials file and, if
    /// needed, re-runs `deeprelay auth token` off the main thread.
    static func redetectDeepRelayCLIToken(completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let token = readDeepRelayCredentialsFile() ?? probeDeepRelayAuthToken()
            deepRelayCLILock.lock()
            cachedDeepRelayCLIToken = .some(token)
            warmingDeepRelayCLI = false
            deepRelayCLILock.unlock()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .cliAvailabilityResolved, object: nil)
                NotificationCenter.default.post(name: .aiBackendChanged, object: nil)
                completion()
            }
        }
    }

    private static func readDeepRelayCredentialsFile() -> String? {
        let fm = FileManager.default
        for path in deepRelayCredentialsPaths() where fm.fileExists(atPath: path) {
            guard let data = fm.contents(atPath: path),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let token = extractDeepRelayToken(from: obj)
            else { continue }
            return token
        }
        return nil
    }

    /// Extract the CLI inference key from `credentials.json`. DeepRelay stores a
    /// login key plus a CLI inference key (`deeprelay_live_...`); prefer any
    /// inference-named key, then generic api_key/token fields, then any non-login
    /// `deeprelay_` key.
    private static func extractDeepRelayToken(from json: Any) -> String? {
        var pairs: [(key: String, value: String)] = []
        func walk(_ node: Any, path: String) {
            if let dict = node as? [String: Any] {
                for (k, v) in dict {
                    let next = path.isEmpty ? k.lowercased() : "\(path).\(k.lowercased())"
                    if let s = v as? String {
                        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { pairs.append((next, trimmed)) }
                    } else {
                        walk(v, path: next)
                    }
                }
            } else if let arr = node as? [Any] {
                for item in arr { walk(item, path: path) }
            }
        }
        walk(json, path: "")
        if let hit = pairs.first(where: { $0.key.contains("inference") && $0.value.hasPrefix("deeprelay_") }) {
            return hit.value
        }
        if let hit = pairs.first(where: { $0.key.contains("inference") && $0.key.contains("key") }) {
            return hit.value
        }
        if let hit = pairs.first(where: { $0.key.contains("inference") }) {
            return hit.value
        }
        let standardKeys: Set<String> = ["api_key", "apikey", "token", "access_token"]
        if let hit = pairs.first(where: {
            let leaf = $0.key.split(separator: ".").last.map(String.init) ?? $0.key
            return standardKeys.contains(leaf) && !$0.key.contains("login")
        }) {
            return hit.value
        }
        if let hit = pairs.first(where: { !$0.key.contains("login") && $0.value.hasPrefix("deeprelay_") }) {
            return hit.value
        }
        if let hit = pairs.first(where: { $0.value.hasPrefix("deeprelay_") }) {
            return hit.value
        }
        return nil
    }

    /// Spawn `deeprelay auth token` as a fallback when `credentials.json` isn't
    /// directly readable.
    private static func probeDeepRelayAuthToken() -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/deeprelay",
            "/opt/homebrew/bin/deeprelay",
            "/usr/local/bin/deeprelay",
        ]
        let binary = candidates.first(where: { fm.isExecutableFile(atPath: $0) })
            ?? ShellEnvironment.which(["deeprelay"])
        guard let binary else { return nil }

        let p = ShellEnvironment.makeProcess(binary, ["auth", "token"])
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: deadline)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        deadline.cancel()
        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// The key the user saved in Settings for `provider` (ignores the env
    /// override), so the Settings field shows what's actually stored.
    static func stored(for provider: Provider) -> String { read(provider) ?? "" }

    /// True when the provider's env var is forcing a key — then the Settings field
    /// is informational only, since the env override wins.
    static func hasEnvOverride(for provider: Provider) -> Bool {
        let env = getenv(provider.envVarName).map { String(cString: $0) }
        return env?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Save (or clear, when empty) the user's key for `provider` in `UserDefaults`.
    static func save(_ key: String, for provider: Provider) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { delete(provider); return }
        UserDefaults.standard.set(trimmed, forKey: defaultsKey(for: provider))
    }

    // MARK: - Auxiliary (non-provider) service keys

    // Exa is a *search backend*, not an LLM provider, so its key lives outside the
    // per-`Provider` namespace above. When it is the picked search backend
    // (`resolvedSearchBackend()`), it replaces every provider's native web search.
    private static let exaDefaultsKey = "aux_key.exa"
    private static let exaEnvVar = "EXA_API_KEY"

    /// The effective Exa key right now: `EXA_API_KEY` env var → stored entry.
    /// `nil` when neither is set (then no provider uses Exa).
    static func currentExaKey() -> String? {
        if let env = ProcessInfo.processInfo.environment[exaEnvVar],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        let stored = storedExaKey()
        return stored.isEmpty ? nil : stored
    }

    /// The Exa key the user saved in Settings (ignores the env override), so the
    /// field shows what's actually stored.
    static func storedExaKey() -> String {
        UserDefaults.standard.string(forKey: exaDefaultsKey) ?? ""
    }

    /// True when `EXA_API_KEY` is forcing a key — then the Settings field is
    /// informational only, since the env override wins.
    static func hasExaEnvOverride() -> Bool {
        let env = ProcessInfo.processInfo.environment[exaEnvVar]
        return env?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Whether an Exa key is available from env or Settings.
    static var exaActive: Bool { currentExaKey() != nil }

    /// Save (or clear, when empty) the user's Exa key in `UserDefaults`.
    static func saveExaKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: exaDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: exaDefaultsKey)
        }
    }

    // Keenable is an optional standalone search backend (`KeenableSearchProvider`).
    // Its HTTP API REQUIRES a key (a keyless `/v1/search` call 401s — the "no key"
    // claim applies only to Keenable's CLI/MCP, not the raw API), so like Exa it's
    // only the active searcher when a key is configured.
    private static let keenableDefaultsKey = "aux_key.keenable"
    private static let keenableEnvVar = "KEENABLE_API_KEY"

    /// The effective Keenable key right now: `KEENABLE_API_KEY` env var → stored
    /// entry. `nil` when neither is set.
    static func currentKeenableKey() -> String? {
        if let env = ProcessInfo.processInfo.environment[keenableEnvVar],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        let stored = storedKeenableKey()
        return stored.isEmpty ? nil : stored
    }

    /// The Keenable key the user saved in Settings (ignores the env override), so
    /// the field shows what's actually stored.
    static func storedKeenableKey() -> String {
        UserDefaults.standard.string(forKey: keenableDefaultsKey) ?? ""
    }

    /// True when `KEENABLE_API_KEY` is forcing a key — then the Settings field is
    /// informational only, since the env override wins.
    static func hasKeenableEnvOverride() -> Bool {
        let env = ProcessInfo.processInfo.environment[keenableEnvVar]
        return env?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Save (or clear, when empty) the user's Keenable key in `UserDefaults`.
    static func saveKeenableKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: keenableDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: keenableDefaultsKey)
        }
    }

    /// Whether a Keenable key is available from env or Settings.
    static var keenableActive: Bool { currentKeenableKey() != nil }

    // AnySearch is a standalone search backend whose REST API also supports an
    // anonymous free tier. A key is therefore optional: when present it raises
    // the quota/concurrency limits, and when absent requests simply omit the
    // Authorization header.
    private static let anySearchDefaultsKey = "aux_key.anysearch"
    private static let anySearchEnvVar = "ANYSEARCH_API_KEY"

    /// The effective AnySearch key right now: `ANYSEARCH_API_KEY` env var →
    /// stored entry. `nil` means the selected backend uses anonymous access.
    static func currentAnySearchKey() -> String? {
        if let env = ProcessInfo.processInfo.environment[anySearchEnvVar],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        let stored = storedAnySearchKey()
        return stored.isEmpty ? nil : stored
    }

    static func storedAnySearchKey() -> String {
        UserDefaults.standard.string(forKey: anySearchDefaultsKey) ?? ""
    }

    static func hasAnySearchEnvOverride() -> Bool {
        let env = ProcessInfo.processInfo.environment[anySearchEnvVar]
        return env?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func saveAnySearchKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: anySearchDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: anySearchDefaultsKey)
        }
    }

    /// Which web-search backend the user picks. Like the model picker, you choose
    /// one and that's the one that runs (no cross-backend fallback or automatic
    /// tiebreaker). `nil` means "use the provider's own native search".
    enum SearchBackend: String, CaseIterable, Identifiable {
        /// Exa through the Notchi gateway (`POST /v1/search`), billed per
        /// search to the Notchi balance. Needs a Notchi account, no key.
        case notchi
        case keenable
        case exa
        case anysearch
        /// DeepSeek's Search API. Has no key of its own: it reuses the DeepSeek
        /// provider key.
        case deepseek
        var id: String { rawValue }
    }

    private static let searchBackendKey = "searchBackend"
    private static let lastOwnSearchBackendKey = "searchBackend.lastOwn"

    /// The last "Use Your Key" search backend, restored when the source goes
    /// from Notchi back to the user's own key.
    static var lastOwnSearchBackend: SearchBackend {
        UserDefaults.standard.string(forKey: lastOwnSearchBackendKey).flatMap(SearchBackend.init)
            .flatMap { $0 == .notchi ? nil : $0 } ?? .keenable
    }

    /// The user's chosen search backend, or `nil` for the provider's native search
    /// (the default — nothing stored, or a stale value that no longer parses).
    static var preferredSearchBackend: SearchBackend? {
        get {
            UserDefaults.standard.string(forKey: searchBackendKey)
                .flatMap(SearchBackend.init)
        }
        set {
            if let newValue {
                // A pick saved before the own-key memory existed is remembered
                // on the way to Notchi, so "Use Your Key" brings it back.
                if newValue == .notchi,
                   UserDefaults.standard.string(forKey: lastOwnSearchBackendKey) == nil,
                   let old = preferredSearchBackend, old != .notchi {
                    UserDefaults.standard.set(old.rawValue, forKey: lastOwnSearchBackendKey)
                }
                UserDefaults.standard.set(newValue.rawValue, forKey: searchBackendKey)
                if newValue != .notchi {
                    UserDefaults.standard.set(newValue.rawValue, forKey: lastOwnSearchBackendKey)
                }
            } else {
                UserDefaults.standard.removeObject(forKey: searchBackendKey)
            }
        }
    }

    /// The backend that actually runs. Exa, Keenable and DeepSeek require a configured key;
    /// AnySearch is usable anonymously and therefore resolves without one. A
    /// keyless keyed-backend pick hands back to the provider's native search.
    static func resolvedSearchBackend() -> SearchBackend? {
        switch preferredSearchBackend {
        case .notchi:   return stored(for: .nono).isEmpty ? nil : .notchi
        case .exa:      return exaActive ? .exa : nil
        case .keenable: return keenableActive ? .keenable : nil
        // AnySearch explicitly supports anonymous REST requests, so selecting it
        // is enough to make it the unified backend; a key only upgrades limits.
        case .anysearch: return .anysearch
        case .deepseek: return current(for: .deepseek) != nil ? .deepseek : nil
        case nil:       return nil
        }
    }

    /// Whether a unified client-side searcher is standing in for
    /// every provider's native search. Gates the server-search suppression in
    /// `streamTurn`: when false, the provider's own native search stays in play.
    static var unifiedSearchActive: Bool { resolvedSearchBackend() != nil }

    // MARK: - OCR service (BYOK)

    // Google Cloud Vision OCR — auxiliary BYOK OCR backend. When a key is set,
    // OCR requests go to Google Cloud Vision (`DOCUMENT_TEXT_DETECTION`) and
    // fall back to macOS on-device Vision on failure.
    private static let googleOCRDefaultsKey = "aux_key.google_ocr"
    private static let googleOCREnvVar = "GOOGLE_CLOUD_VISION_API_KEY"

    static func currentGoogleOCRKey() -> String? {
        if let env = ProcessInfo.processInfo.environment[googleOCREnvVar],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env
        }
        let stored = storedGoogleOCRKey()
        return stored.isEmpty ? nil : stored
    }

    static func storedGoogleOCRKey() -> String {
        UserDefaults.standard.string(forKey: googleOCRDefaultsKey) ?? ""
    }

    static func hasGoogleOCREnvOverride() -> Bool {
        let env = ProcessInfo.processInfo.environment[googleOCREnvVar]
        return env?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static var googleOCRActive: Bool { currentGoogleOCRKey() != nil }

    static func saveGoogleOCRKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: googleOCRDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: googleOCRDefaultsKey)
        }
    }

    /// Which cloud OCR backend the user picks. `.notchi` runs Moondream 3.1
    /// through the Notchi gateway (`POST /v1/ocr`); `.google` uses the user's
    /// own Google Cloud Vision API key.
    enum OCRBackend: String, CaseIterable, Identifiable {
        case notchi
        case google
        var id: String { rawValue }
    }

    private static let ocrBackendKey = "ocrBackend"
    private static let lastOwnOCRBackendKey = "ocrBackend.lastOwn"

    /// The last "Use Your Key" OCR backend, restored when switching back from
    /// Notchi to BYOK.
    static var lastOwnOCRBackend: OCRBackend {
        UserDefaults.standard.string(forKey: lastOwnOCRBackendKey).flatMap(OCRBackend.init)
            .flatMap { $0 == .notchi ? nil : $0 } ?? .google
    }

    static var preferredOCRBackend: OCRBackend {
        get {
            UserDefaults.standard.string(forKey: ocrBackendKey)
                .flatMap(OCRBackend.init) ?? .notchi
        }
        set {
            if newValue == .notchi,
               UserDefaults.standard.string(forKey: lastOwnOCRBackendKey) == nil,
               let old = UserDefaults.standard.string(forKey: ocrBackendKey).flatMap(OCRBackend.init),
               old != .notchi {
                UserDefaults.standard.set(old.rawValue, forKey: lastOwnOCRBackendKey)
            }
            UserDefaults.standard.set(newValue.rawValue, forKey: ocrBackendKey)
            if newValue != .notchi {
                UserDefaults.standard.set(newValue.rawValue, forKey: lastOwnOCRBackendKey)
            }
        }
    }

    /// The cloud OCR backend that actually runs when configured, or `nil` when
    /// neither a Notchi account nor a BYOK key is available (callers fall back
    /// to macOS on-device Vision OCR).
    static func resolvedOCRBackend() -> OCRBackend? {
        switch preferredOCRBackend {
        case .notchi: return stored(for: .nono).isEmpty ? nil : .notchi
        case .google: return googleOCRActive ? .google : nil
        }
    }

    /// Which speech-to-text engine dictation uses.
    /// - `.notchi`: Deepgram Nova-3 real-time streaming through Notchi's
    ///   official gateway (`GET /v1/voice/listen`, free).
    /// - `.system`: macOS built-in `SFSpeechRecognizer`.
    enum VoiceBackend: String, CaseIterable, Identifiable {
        case notchi
        case system
        var id: String { rawValue }
    }

    private static let voiceBackendKey = "voiceBackend"

    static var preferredVoiceBackend: VoiceBackend {
        get {
            UserDefaults.standard.string(forKey: voiceBackendKey) // internal-state: selected voice dictation backend
                .flatMap(VoiceBackend.init) ?? .notchi
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: voiceBackendKey) // internal-state: selected voice dictation backend
        }
    }

    // MARK: - Optional per-provider model override

    /// The model id the user typed in Settings for `provider` (empty when none),
    /// so the Settings field shows what's actually stored. An empty value means
    /// "use the provider's `defaultModel`".
    static func storedModel(for provider: Provider) -> String {
        let stored = UserDefaults.standard.string(forKey: modelDefaultsKey(for: provider)) ?? ""
        // Blend1 is retired: a saved pick of it reads as no pick, so it runs
        // the provider's default, `auto-us`.
        if provider == .nono, ModelRatings.isNonoID(stored) { return "" }
        return stored
    }

    /// Save (or clear, when empty) the user's model override for `provider`.
    static func saveModel(_ model: String, for provider: Provider) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = modelDefaultsKey(for: provider)
        let previous = UserDefaults.standard.string(forKey: key) ?? "" // internal-state: read for the switch log
        if previous != trimmed {
            ModelSwitchLog.write("model[\(provider.rawValue)] \(previous) -> \(trimmed)")
        }
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(trimmed, forKey: key)
        }
    }

    /// The model to actually use for `provider`: the user's override if set,
    /// otherwise `nil` so the client falls back to `provider.defaultModel`.
    static func effectiveModel(for provider: Provider) -> String? {
        let stored = storedModel(for: provider)
        // Codex: an empty override — or the legacy "codex" sentinel a pre-real-model
        // selection stored — both mean "use the configured model", so resolve them to
        // the real model read from ~/.codex/config.toml (keeps display and the `-m`
        // actually run in sync).
        if provider == .codex, stored.isEmpty || stored == "codex" {
            return provider.defaultModel
        }
        // Grok: same shape — an empty override or the "grok" sentinel both mean
        // "use the account's default model" (read from the CLI's model cache).
        if provider == .grokCode, stored.isEmpty || stored == "grok" {
            return provider.defaultModel
        }
        if provider == .copilotCode,
           stored.isEmpty || stored == CopilotCLIService.defaultSentinel {
            return provider.defaultModel
        }
        // Command Code: same shape once more — an empty override or the
        // "commandcode" sentinel both mean "use the CLI's own default model"
        // (read from the catalog `cmd --list-models` prints).
        if provider == .commandCode,
           stored.isEmpty || stored == CommandCodeCLIService.defaultSentinel {
            return provider.defaultModel
        }
        // pi: same shape again — an empty override or the "pi" sentinel both mean
        // "whatever pi itself is configured to run" (its own settings.json pair,
        // resolved against the catalog).
        if provider == .piCode, stored.isEmpty || stored == PiCLIService.defaultSentinel {
            return provider.defaultModel
        }
        // dsh: an empty override, the old "dsh" sentinel, or an id that left the
        // catalog all mean the catalog's default.
        if provider == .dshCode, !DshCLIService.models.contains(stored) {
            return provider.defaultModel
        }
        // Cursor: same shape again — an empty override or the "cursor" sentinel both
        // mean "whatever the CLI itself is configured to run" (the row its own
        // catalog marks as default).
        if provider == .cursorCode,
           stored.isEmpty || stored == CursorCLIService.defaultSentinel {
            return provider.defaultModel
        }
        // Claude Code: same shape again. "claude" is the retired account-default
        // sentinel a pre-0.3.1 selection may still hold; it no longer appears in
        // the picker, so resolve it (and an empty override) to the provider's own
        // default alias — the run then names the model the UI names.
        if provider == .claudeCode, stored.isEmpty || stored == "claude" {
            return provider.defaultModel
        }
        return stored.isEmpty ? nil : stored
    }

    // MARK: - Custom endpoint

    /// The key to send for `provider`, empty when there is none. Only meaningful
    /// for providers that can run keyless (`.custom`); everywhere else the caller
    /// still gates on `current(for:)` being non-nil first.
    static func keyOrEmpty(for provider: Provider) -> String {
        current(for: provider) ?? ""
    }

    // MARK: - UserDefaults plumbing

    private static func defaultsKey(for provider: Provider) -> String {
        keyPrefix + provider.rawValue
    }

    private static func modelDefaultsKey(for provider: Provider) -> String {
        modelKeyPrefix + provider.rawValue
    }

    private static func read(_ provider: Provider) -> String? {
        guard let key = UserDefaults.standard.string(forKey: defaultsKey(for: provider)),
              !key.isEmpty
        else { return nil }
        return key
    }

    private static func delete(_ provider: Provider) {
        UserDefaults.standard.removeObject(forKey: defaultsKey(for: provider))
    }
}

/// The user's **own** OpenAI-compatible backend, behind `Provider.custom`: a local
/// server (Ollama, LM Studio, vLLM, llama.cpp), a self-hosted gateway (one-api,
/// LiteLLM, New API), or any vendor Notch doesn't bundle. Everything the bundled
/// providers get from a hardcoded `ProviderSpec` — name, endpoint, model — this
/// one reads out of `UserDefaults` instead, so `Provider.custom.spec` is built at
/// read time from whatever the user typed in Settings.
///
/// One slot, not a list: the app answers with a single selected provider, and a
/// second custom endpoint would only ever be a second thing to switch between —
/// which is what the provider menu already is.
///
/// The **key is optional** here (unlike every hosted vendor): a local server
/// authenticates nobody, and some reject a blank `Authorization` header outright,
/// so an empty key means the header is left off entirely (see `URLRequest.setBearer`).
enum CustomProvider {
    private static let nameKey = "custom_provider.name"
    private static let urlKey  = "custom_provider.url"

    /// The label shown in the provider menu. Empty ⇒ the generic fallback name.
    static var name: String {
        get { UserDefaults.standard.string(forKey: nameKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { UserDefaults.standard.removeObject(forKey: nameKey) }
            else { UserDefaults.standard.set(trimmed, forKey: nameKey) }
        }
    }

    /// The base URL exactly as the user typed it — that's what the Settings field
    /// shows back to them. `chatEndpoint` does the normalizing.
    static var baseURL: String {
        get { UserDefaults.standard.string(forKey: urlKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { UserDefaults.standard.removeObject(forKey: urlKey) }
            else { UserDefaults.standard.set(trimmed, forKey: urlKey) }
        }
    }

    /// Simple mode: questions go to this endpoint with a short system prompt,
    /// the last few messages, and web search plus the file tools; no title or
    /// memory requests follow the answer. On by default, for small self-hosted models.
    static var simpleMode: Bool {
        get { UserDefaults.standard.object(forKey: simpleKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: simpleKey) }
    }
    private static let simpleKey = "custom_provider.simple"

    /// The tools simple mode sends. write_file and edit_file only reach the
    /// run while "Run commands" is on.
    static let simpleTools: Set<String> = [
        WebSearchTool.toolName,
        ListFilesTool.toolName, ReadFileTool.toolName, FindFilesTool.toolName,
        GrepFilesTool.toolName, WriteFileTool.toolName, EditFileTool.toolName,
    ]

    /// Whether `service` is the custom endpoint running in simple mode.
    static func isSimple(_ service: AIService) -> Bool {
        simpleMode && (service as? OpenAICompatAIService)?.provider == .custom
    }

    /// How many messages simple mode sends: the question and the two exchanges
    /// before it.
    static let simpleContextMessages = 5

    /// The whole system prompt in simple mode. `tools` is what the run advertises.
    static func simpleSystemPrompt(customInstructions: String?, tools: Set<String>) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = .full
        fmt.timeStyle = .none
        var prompt = "You are \(BotName.persona), an assistant on the user's Mac. Answer briefly "
            + "and directly, in the language the user writes in. Today is "
            + fmt.string(from: Date()) + "."
        if tools.contains(WebSearchTool.toolName) {
            prompt += " Use web_search for news, prices, schedules and other facts that "
                + "change; otherwise answer from what you know."
        }
        if tools.contains(ReadFileTool.toolName) {
            prompt += "\n\nYou can work with files on this Mac. Find a file with "
                + "find_files, list_files or grep_files, and read it with read_file."
            if tools.contains(EditFileTool.toolName) {
                prompt += " To change a file, read it first, then call edit_file with "
                    + "old_text copied exactly from it; use write_file to create a file "
                    + "or replace all of it. Never say a file changed until the tool "
                    + "result says so."
            } else {
                prompt += " Changing files is turned off in Settings; say so when "
                    + "the user asks for an edit."
            }
        }
        if let custom = customInstructions?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            prompt += "\n\nThe user's preferences:\n" + custom
        }
        return prompt
    }

    /// The model id to call. Stored in the same per-provider slot every other
    /// provider's override uses, so nothing downstream needs a special case.
    static var model: String {
        get { APIKeyStore.storedModel(for: .custom) }
        set { APIKeyStore.saveModel(newValue, for: .custom) }
    }

    /// Name for the provider menu: the user's label, else a generic one.
    static var displayName: String {
        let n = name
        return n.isEmpty ? L("model.custom.defaultName") : n
    }

    /// The full chat URL to POST to, derived from `baseURL`. Users paste any of the
    /// three shapes these servers document, so all three are accepted:
    ///   `http://localhost:11434`              → `…:11434/v1/chat/completions`
    ///   `http://localhost:1234/v1`            → `…/v1/chat/completions`
    ///   `https://host/v1/chat/completions`    → unchanged
    /// A scheme-less host gets `https://`. `nil` when nothing usable is stored —
    /// the provider then reads as unconfigured everywhere.
    static var chatEndpoint: URL? { normalized(baseURL) }

    static func normalized(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return nil }
        if s.hasSuffix("/chat/completions") { return url }
        // A trailing API-version segment (`/v1`, `/v1beta`, `/v4`) means the user
        // gave the OpenAI-compatible base — only the method path is missing.
        let last = url.lastPathComponent
        if last.hasPrefix("v"), last.dropFirst().first?.isNumber == true {
            return URL(string: s + "/chat/completions")
        }
        return URL(string: s + "/v1/chat/completions")
    }

    /// A never-nil endpoint for `ProviderSpec`, which needs a concrete URL even
    /// before anything is configured. The placeholder host doesn't resolve, so a
    /// request that somehow escapes the readiness gates fails as "offline" rather
    /// than reaching anyone.
    static var endpointString: String {
        chatEndpoint?.absoluteString ?? "https://custom.invalid/v1/chat/completions"
    }

    /// Whether this endpoint can actually serve a request: a usable URL **and** a
    /// model id. There's no catalog to fall back on for someone else's server, so
    /// without a model id there is nothing to ask for.
    static var isConfigured: Bool { chatEndpoint != nil && !model.isEmpty }

    /// The model list `Provider.custom` offers before any live `/v1/models` fetch
    /// lands: just the id the user typed. The sentinel stands in while that field
    /// is still empty — `isConfigured` is false then, so it never reaches the wire.
    static var bundledModels: [String] { model.isEmpty ? ["custom"] : [model] }
}


/// Temporary: every change to the main model, with the call stack, appended to
/// `~/Library/Application Support/Notchi/model-switch.log`, to find what moves
/// the main model to Auto. Remove once found.
enum ModelSwitchLog {
    static func write(_ change: String) {
        let stack = Thread.callStackSymbols.dropFirst(2).prefix(14).joined(separator: "\n  ")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(change)\n  \(stack)\n"
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchi", isDirectory: true)
        let url = dir.appendingPathComponent("model-switch.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
