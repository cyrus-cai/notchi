import Carbon.HIToolbox
import Foundation

// MARK: - Notification

extension Notification.Name {
    /// Posted whenever `SettingsRegistry` applies a change via natural-language
    /// settings updates. `userInfo["id"]` carries the canonical setting id.
    static let appSettingChanged = Notification.Name("NotchGlass.appSettingChanged")
}

// MARK: - Settings Sections

/// Canonical section tokens shared by `manage_app_settings(action: "open")`,
/// `AppSetting.section`, and validation fallback navigation.
enum AppSettingsSection: String, CaseIterable, Sendable {
    case model
    case chat
    case memory
    case connectors
    case channels
    case general
    case appearance
    case shortcuts
    case stats
    case about

    static var allTokens: [String] { allCases.map(\.rawValue) }

    static func parse(_ raw: String) -> AppSettingsSection? {
        switch SettingsRegistry.token(raw) {
        case "model", "search":                  return .model
        case "chat", "proactive", "proactive_messages", "mail", "email": return .chat
        case "memory", "memories":               return .memory
        case "connect", "connectors":            return .connectors
        case "channels", "telegram", "signal", "feishu", "lark":   return .channels
        case "general", "notes":                 return .general
        case "appearance":                       return .appearance
        case "shortcuts":                        return .shortcuts
        case "stats", "usage", "statistics", "audit", "privacy": return .stats
        case "about":                            return .about
        default:                                 return nil
        }
    }

    @MainActor
    var uiSection: InlineSettingsView.Section {
        switch self {
        case .model:      return .model
        case .chat:       return .chat
        case .memory:     return .memories
        case .connectors: return .connect
        case .channels:   return .channels
        case .general:    return .general
        case .appearance: return .appearance
        case .shortcuts:  return .shortcuts
        case .stats:      return .privacy
        case .about:      return .about
        }
    }
}

// MARK: - Core Protocol & Types

enum AppSettingValidationError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        if case .message(let message) = self { return message }
        return nil
    }
}

enum AppSettingKind: Sendable {
    case bool
    case `enum`([String])
    /// The accepted range, as told to the agent.
    case number(String)
    case text
    case path
    case chord
    case secret

    var allowedSummary: String {
        switch self {
        case .bool:               return "true|false"
        case .enum(let tokens):   return tokens.joined(separator: "|")
        case .number(let range):  return range
        case .text:               return "text"
        case .path:               return "absolute_path"
        case .chord:              return "shortcut"
        case .secret:             return "secret (write-only)"
        }
    }
}

@MainActor
struct AppSettingBatchContext {
    let model: NotchModel
    let defaultProvider: Provider
}

@MainActor
struct PreparedAppSetting {
    let id: String
    let dedupKey: String
    let summary: String
    let isNoOp: Bool
    let fallible: Bool
    let needsAIRefresh: Bool
    let apply: @MainActor () throws -> Void

    init(
        id: String,
        dedupKey: String? = nil,
        summary: String,
        isNoOp: Bool,
        fallible: Bool = false,
        needsAIRefresh: Bool = false,
        apply: @escaping @MainActor () throws -> Void
    ) {
        self.id = id
        self.dedupKey = dedupKey ?? id
        self.summary = summary
        self.isNoOp = isNoOp
        self.fallible = fallible
        self.needsAIRefresh = needsAIRefresh
        self.apply = apply
    }
}

protocol AppSetting: Sendable {
    var id: String { get }
    var section: AppSettingsSection { get }
    var titleKey: String { get }
    var hint: String? { get }
    var kind: AppSettingKind { get }
    /// `UserDefaults` keys owned by this setting, used by `check-settings-registry.sh`.
    var defaultsKeys: [String] { get }
    /// Whether `prepare(read())` is expected to succeed as a no-op in round-trip tests.
    var supportsRoundTripTest: Bool { get }

    @MainActor func localizedTitle() -> String
    @MainActor func scopes(in model: NotchModel) -> [String]?
    @MainActor func read(scope: String?, in model: NotchModel) -> String
    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting
}

extension AppSetting {
    var hint: String? { nil }
    var defaultsKeys: [String] { [] }
    var supportsRoundTripTest: Bool {
        if case .secret = kind { return false }
        return true
    }

    @MainActor func localizedTitle() -> String { L(titleKey) }
    @MainActor func scopes(in model: NotchModel) -> [String]? { nil }
}

// MARK: - Declarative Scalar Setting

struct ScalarAppSetting: AppSetting {
    let id: String
    let section: AppSettingsSection
    let titleKey: String
    let fallbackTitle: String?
    let hint: String?
    let kind: AppSettingKind
    let defaultsKeys: [String]
    let supportsRoundTripTest: Bool
    let readValue: @Sendable @MainActor (NotchModel) -> String
    let prepareValue: @Sendable @MainActor (String, AppSettingBatchContext) throws -> PreparedAppSetting

    init(
        id: String,
        section: AppSettingsSection,
        titleKey: String,
        fallbackTitle: String? = nil,
        hint: String? = nil,
        kind: AppSettingKind,
        defaultsKeys: [String] = [],
        supportsRoundTripTest: Bool = true,
        read: @escaping @Sendable @MainActor (NotchModel) -> String,
        prepare: @escaping @Sendable @MainActor (String, AppSettingBatchContext) throws -> PreparedAppSetting
    ) {
        self.id = id
        self.section = section
        self.titleKey = titleKey
        self.fallbackTitle = fallbackTitle
        self.hint = hint
        self.kind = kind
        self.defaultsKeys = defaultsKeys
        self.supportsRoundTripTest = supportsRoundTripTest
        self.readValue = read
        self.prepareValue = prepare
    }

    @MainActor func localizedTitle() -> String {
        if let fallbackTitle, titleKey.isEmpty { return fallbackTitle }
        return L(titleKey)
    }

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        readValue(model)
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        try prepareValue(value, context)
    }
}

// MARK: - Scoped Settings

private struct ActionShortcutSetting: AppSetting {
    let id = "action_shortcut"
    let section: AppSettingsSection = .shortcuts
    let titleKey = "shortcuts.title"
    let hint: String? = "scope required: pin, new_chat, filter, picker, detach, dictate, quote, or sidebar; value is chord (e.g. command+shift+c) or default"
    let kind: AppSettingKind = .chord
    let defaultsKeys: [String] = ["appShortcuts"]

    @MainActor func scopes(in model: NotchModel) -> [String]? {
        AppShortcutAction.live.map(\.token)
    }

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        guard let scope, let action = AppShortcutAction.parse(scope) else { return "" }
        return AppShortcutStore.chord(for: action).displayString
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        guard let scope, let action = AppShortcutAction.parse(scope) else {
            throw AppSettingValidationError.message(
                "action_shortcut requires scope=pin, new_chat, filter, picker, detach, dictate, quote, or sidebar.")
        }
        let dedup = "\(id)[\(action.token)]"
        if ["default", "reset", "restore"].contains(SettingsRegistry.token(value)) {
            return PreparedAppSetting(
                id: id,
                dedupKey: dedup,
                summary: SettingsRegistry.changeSentence(action.label, action.defaultChord.displayString),
                isNoOp: AppShortcutStore.chord(for: action) == action.defaultChord
            ) {
                AppShortcutStore.reset(action)
                NotificationCenter.default.post(name: .appShortcutsChanged, object: nil)
            }
        }
        guard let chord = SettingsRegistry.parseChord(value) else {
            throw SettingsRegistry.invalidValue(id, "default or a chord like command+shift+c")
        }
        if let owner = AppShortcutStore.conflictOwner(for: chord, editingAction: action) {
            throw AppSettingValidationError.message("\(chord.displayString) is already used by \(owner).")
        }
        if let owner = SettingsRegistry.promptShortcutOwner(for: chord) {
            throw AppSettingValidationError.message(
                "\(chord.displayString) is already used by the prompt shortcut “\(owner)”.")
        }
        return PreparedAppSetting(
            id: id,
            dedupKey: dedup,
            summary: SettingsRegistry.changeSentence(action.label, chord.displayString),
            isNoOp: AppShortcutStore.chord(for: action) == chord
        ) {
            AppShortcutStore.set(chord, for: action)
            NotificationCenter.default.post(name: .appShortcutsChanged, object: nil)
        }
    }
}

private struct PromptShortcutSetting: AppSetting {
    let id = "prompt_shortcut"
    let section: AppSettingsSection = .shortcuts
    let titleKey = "shortcuts.promptAction"
    let hint: String? = "value is chord (e.g. option+a), keep, or remove; prompt is instruction on selection; omit scope to create, or set scope to chord/prompt text to edit/remove"
    let kind: AppSettingKind = .chord
    let defaultsKeys: [String] = ["promptShortcuts"]
    let supportsRoundTripTest = false

    @MainActor func scopes(in model: NotchModel) -> [String]? {
        PromptShortcutStore.current.map { $0.shortcut?.displayString ?? "unassigned" }
    }

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        guard let scope else { return "" }
        if let hit = PromptShortcutStore.current.first(where: { ($0.shortcut?.displayString ?? "unassigned") == scope }) {
            return hit.prompt
        }
        return ""
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        let list = PromptShortcutStore.current
        let existing = try scope.map { try SettingsRegistry.resolvePromptShortcut($0, in: list) }
        let token = SettingsRegistry.token(value)
        let label = L("shortcuts.promptAction")

        if ["remove", "delete", "off", "none", "clear"].contains(token) {
            guard let existing else {
                throw AppSettingValidationError.message(
                    "Removing a prompt shortcut needs scope set to its chord or a distinctive part of its prompt.")
            }
            let chord = existing.shortcut?.displayString ?? L("shortcuts.promptAction.set")
            let removedID = existing.id
            return PreparedAppSetting(
                id: id,
                dedupKey: "prompt_shortcut[\(removedID)]",
                summary: SettingsRegistry.removedSentence("\(label) \(chord)"),
                isNoOp: false
            ) {
                var current = PromptShortcutStore.current
                current.removeAll { $0.id == removedID }
                PromptShortcutStore.save(current)
                NotificationCenter.default.post(name: .promptShortcutsChanged, object: nil)
            }
        }

        var updated = existing ?? PromptShortcut()
        if !["keep", "same", "unchanged"].contains(token) {
            guard let chord = SettingsRegistry.parseChord(value) else {
                throw SettingsRegistry.invalidValue(id, "a chord like option+s, or keep, or remove")
            }
            if let owner = AppShortcutStore.conflictOwner(for: chord) {
                throw AppSettingValidationError.message("\(chord.displayString) is already used by \(owner).")
            }
            if let owner = SettingsRegistry.promptShortcutOwner(for: chord, excluding: updated.id) {
                throw AppSettingValidationError.message(
                    "\(chord.displayString) already runs the prompt shortcut \"\(owner)\".")
            }
            if existing?.shortcut != chord,
               !HotKey.isAvailable(keyCode: chord.keyCode, modifiers: chord.modifiers) {
                throw AppSettingValidationError.message(
                    "\(chord.displayString) is claimed by macOS or another app, so it cannot be registered.")
            }
            updated.shortcut = chord
        } else if existing == nil {
            throw AppSettingValidationError.message(
                "prompt_shortcut=keep only edits an existing binding; send a chord to create one.")
        }

        if let prompt { updated.prompt = prompt }
        guard !updated.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppSettingValidationError.message(
                "A new prompt shortcut needs `prompt`: the instruction the chord runs on the selected text.")
        }
        let chord = updated.shortcut?.displayString ?? L("shortcuts.promptAction.set")
        let finalBinding = updated
        let model = context.model
        return PreparedAppSetting(
            id: id,
            dedupKey: "prompt_shortcut[\(finalBinding.id)]",
            summary: SettingsRegistry.promptRunSentence(
                "\(label) \(chord)",
                SettingsRegistry.confirmationDisplay(finalBinding.prompt)
            ),
            isNoOp: existing == finalBinding
        ) {
            // Re-read per change so multiple prompt shortcut edits in one batch
            // never overwrite each other.
            var current = PromptShortcutStore.current
            if let index = current.firstIndex(where: { $0.id == finalBinding.id }) {
                current[index] = finalBinding
            } else {
                current.append(finalBinding)
            }
            PromptShortcutStore.save(current)
            NotificationCenter.default.post(name: .promptShortcutsChanged, object: nil)
            if finalBinding.isReady { model.ensurePromptShortcutName(finalBinding) }
        }
    }
}

private struct AIModelSetting: AppSetting {
    let id = "ai_model"
    let section: AppSettingsSection = .model
    let titleKey = "model.label"
    let hint: String? = "model id or default; optional scope is a provider"
    let kind: AppSettingKind = .text
    let defaultsKeys: [String] = []

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        let provider = scope.flatMap(SettingsRegistry.parseProvider) ?? APIKeyStore.selectedProvider
        let stored = APIKeyStore.storedModel(for: provider)
        return stored.isEmpty ? "default" : stored
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        // Read-only: only the current value passes, as a no-op.
        let provider = try SettingsRegistry.scopedProvider(scope, defaultProvider: context.defaultProvider)
        let stored = APIKeyStore.storedModel(for: provider)
        guard value == (stored.isEmpty ? "default" : stored) || value == stored else {
            throw SettingsRegistry.mainModelReadOnly
        }
        return PreparedAppSetting(
            id: id,
            dedupKey: "\(id)[\(provider.rawValue)]",
            summary: SettingsRegistry.changeSentence(L("model.label"), SettingsRegistry.confirmationDisplay(value)),
            isNoOp: true,
            needsAIRefresh: false
        ) {}
    }
}

private struct APIKeySetting: AppSetting {
    let id = "api_key"
    let section: AppSettingsSection = .model
    let titleKey = "model.apiKey"
    let hint: String? = "key text or empty to remove; scope is the provider. Never read keys back."
    let kind: AppSettingKind = .secret
    let defaultsKeys: [String] = []

    @MainActor func scopes(in model: NotchModel) -> [String]? {
        [SettingsRegistry.providerToken(APIKeyStore.selectedProvider)]
    }

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        let provider = scope.flatMap(SettingsRegistry.parseProvider) ?? APIKeyStore.selectedProvider
        return APIKeyStore.current(for: provider) == nil ? "not_configured" : "configured"
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        let provider = try SettingsRegistry.scopedProvider(scope, defaultProvider: context.defaultProvider)
        guard !provider.isCLI else {
            throw AppSettingValidationError.message(
                "\(provider.displayName) uses its signed-in CLI account, not an API key setting.")
        }
        guard !APIKeyStore.hasEnvOverride(for: provider) else {
            throw AppSettingValidationError.message(
                "\(provider.displayName)'s API key is controlled by \(provider.envVarName), so the app setting cannot override it.")
        }
        let key = SettingsRegistry.isClearToken(value) ? "" : value
        let keyLabel = "\(provider.displayName) \(L("model.apiKey"))"
        return PreparedAppSetting(
            id: id,
            dedupKey: "\(id)[\(provider.rawValue)]",
            summary: key.isEmpty ? SettingsRegistry.clearedSentence(keyLabel) : SettingsRegistry.keySetSentence(keyLabel),
            isNoOp: key == APIKeyStore.stored(for: provider),
            needsAIRefresh: true
        ) {
            APIKeyStore.save(key, for: provider)
        }
    }
}

private struct SearchAPIKeySetting: AppSetting {
    let id = "search_api_key"
    let section: AppSettingsSection = .model
    let titleKey = "search.backend"
    let hint: String? = "key text or empty; scope must be exa, keenable, anysearch, or deepseek. Never read keys back."
    let kind: AppSettingKind = .secret
    let defaultsKeys: [String] = []

    @MainActor func scopes(in model: NotchModel) -> [String]? {
        ["exa", "keenable", "anysearch"]
    }

    @MainActor func read(scope: String?, in model: NotchModel) -> String {
        switch SettingsRegistry.token(scope ?? "") {
        case "exa":       return APIKeyStore.currentExaKey() == nil ? "not_configured" : "configured"
        case "keenable":  return APIKeyStore.currentKeenableKey() == nil ? "not_configured" : "configured"
        case "anysearch": return APIKeyStore.currentAnySearchKey() == nil ? "not_configured" : "configured"
        case "deepseek":  return APIKeyStore.current(for: .deepseek) == nil ? "not_configured" : "configured"
        default:          return "not_configured"
        }
    }

    @MainActor func prepare(
        value: String,
        scope: String?,
        prompt: String?,
        context: AppSettingBatchContext
    ) throws -> PreparedAppSetting {
        guard let backend = SettingsRegistry.parseConcreteSearchBackend(scope ?? "") else {
            throw AppSettingValidationError.message(
                "search_api_key requires scope=exa, scope=keenable, scope=anysearch, or scope=deepseek.")
        }
        let hasEnv: Bool
        switch backend {
        case .notchi:    hasEnv = false
        case .exa:       hasEnv = APIKeyStore.hasExaEnvOverride()
        case .keenable:  hasEnv = APIKeyStore.hasKeenableEnvOverride()
        case .anysearch: hasEnv = APIKeyStore.hasAnySearchEnvOverride()
        case .deepseek:  hasEnv = APIKeyStore.hasEnvOverride(for: .deepseek)
        }
        guard !hasEnv else {
            throw AppSettingValidationError.message(
                "The \(backend.rawValue) key is controlled by an environment variable, so the app setting cannot override it.")
        }
        let key = SettingsRegistry.isClearToken(value) ? "" : value
        let stored: String
        switch backend {
        case .notchi:    stored = ""
        case .exa:       stored = APIKeyStore.storedExaKey()
        case .keenable:  stored = APIKeyStore.storedKeenableKey()
        case .anysearch: stored = APIKeyStore.storedAnySearchKey()
        case .deepseek:  stored = APIKeyStore.stored(for: .deepseek)
        }
        let keyLabel = "\(backend.rawValue.capitalized) API key"
        return PreparedAppSetting(
            id: id,
            dedupKey: "\(id)[\(backend.rawValue)]",
            summary: key.isEmpty ? SettingsRegistry.clearedSentence(keyLabel) : SettingsRegistry.keySetSentence(keyLabel),
            isNoOp: key == stored,
            needsAIRefresh: true
        ) {
            switch backend {
            case .notchi:    break
            case .exa:       APIKeyStore.saveExaKey(key)
            case .keenable:  APIKeyStore.saveKeenableKey(key)
            case .anysearch: APIKeyStore.saveAnySearchKey(key)
            case .deepseek:  APIKeyStore.save(key, for: .deepseek)
            }
        }
    }
}

// MARK: - SettingsRegistry (Single Source of Truth)

enum SettingsRegistry {
    /// Every setting manageable through natural-language chat. Adding a setting
    /// here automatically exposes it in `manage_app_settings(action: "list")`
    /// and `action: "update"`.
    static let all: [any AppSetting] = [
        // MARK: General
        ScalarAppSetting(
            id: "bot_name",
            section: .general,
            titleKey: "general.botName",
            hint: "your own name, what the user calls you, up to \(BotName.maxLength) characters (empty restores Notchi)",
            kind: .text,
            defaultsKeys: ["botName"],
            read: { _ in BotName.current },
            prepare: { value, _ in
                let name = BotName.cleaned(value)
                return PreparedAppSetting(
                    id: "bot_name",
                    summary: changeSentence(L("general.botName"), name),
                    isNoOp: name == BotName.current
                ) {
                    BotName.set(name)
                }
            }
        ),
        ScalarAppSetting(
            id: "app_language",
            section: .general,
            titleKey: "general.appLanguage",
            kind: .enum(["system", "english", "chinese_simplified", "chinese_traditional", "japanese", "korean", "french", "spanish"]),
            defaultsKeys: ["appLanguage"],
            read: { _ in languageToken(AppLanguage.current) },
            prepare: { value, _ in
                guard let newValue = parseLanguage(value) else {
                    throw invalidValue("app_language", "system, english, chinese_simplified, chinese_traditional, japanese, korean, french, or spanish")
                }
                return PreparedAppSetting(
                    id: "app_language",
                    summary: changeSentence(L("general.appLanguage"), newValue.label),
                    isNoOp: newValue == AppLanguage.current
                ) {
                    Localization.shared.language = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "launch_at_login",
            section: .general,
            titleKey: "general.launchAtLogin",
            kind: .bool,
            read: { _ in String(LaunchAtLogin.isEnabled) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("launch_at_login") }
                return PreparedAppSetting(
                    id: "launch_at_login",
                    summary: changeSentence(L("general.launchAtLogin"), localizedToggle(enabled)),
                    isNoOp: enabled == LaunchAtLogin.isEnabled,
                    fallible: true
                ) {
                    try LaunchAtLogin.setEnabled(enabled)
                }
            }
        ),
        ScalarAppSetting(
            id: "auto_update",
            section: .general,
            titleKey: "general.autoUpdate",
            kind: .bool,
            defaultsKeys: ["updater.autoUpdate"],
            read: { _ in String(UpdaterService.autoUpdateEnabled) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("auto_update") }
                return PreparedAppSetting(
                    id: "auto_update",
                    summary: changeSentence(L("general.autoUpdate"), localizedToggle(enabled)),
                    isNoOp: enabled == UpdaterService.autoUpdateEnabled
                ) {
                    UserDefaults.standard.set(enabled, forKey: UpdaterService.autoUpdateKey)
                }
            }
        ),
        ScalarAppSetting(
            id: "note_destination",
            section: .general,
            titleKey: "general.noteDestination",
            kind: .enum(["apple_notes", "markdown_folder"]),
            defaultsKeys: ["noteDestination"],
            read: { _ in noteDestinationToken(NoteDestination.current) },
            prepare: { value, _ in
                guard let newValue = parseNoteDestination(value) else {
                    throw invalidValue("note_destination", "apple_notes or markdown_folder")
                }
                return PreparedAppSetting(
                    id: "note_destination",
                    summary: changeSentence(L("general.noteDestination"), newValue.label),
                    isNoOp: newValue == NoteDestination.current
                ) {
                    NoteDestination.current = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "notes_folder",
            section: .general,
            titleKey: "",
            fallbackTitle: "Notes folder",
            kind: .path,
            defaultsKeys: ["notesFolderPath"],
            read: { _ in FileNotesService.folderPath },
            prepare: { value, _ in
                let path = (value as NSString).expandingTildeInPath
                guard path.hasPrefix("/") else {
                    throw AppSettingValidationError.message("notes_folder must be an absolute path.")
                }
                return PreparedAppSetting(
                    id: "notes_folder",
                    summary: changeSentence("Notes folder", confirmationDisplay((path as NSString).abbreviatingWithTildeInPath)),
                    isNoOp: path == FileNotesService.folderPath
                ) {
                    FileNotesService.folderPath = path
                }
            }
        ),
        ScalarAppSetting(
            id: "output_folder",
            section: .general,
            titleKey: "general.outputFolder",
            fallbackTitle: "Save files to",
            kind: .path,
            defaultsKeys: ["outputFolderPath"],
            read: { _ in OutputFolder.path },
            prepare: { value, _ in
                let path = (value as NSString).expandingTildeInPath
                guard path.hasPrefix("/") else {
                    throw AppSettingValidationError.message("output_folder must be an absolute path.")
                }
                return PreparedAppSetting(
                    id: "output_folder",
                    summary: changeSentence("Save files to", confirmationDisplay((path as NSString).abbreviatingWithTildeInPath)),
                    isNoOp: path == OutputFolder.path
                ) {
                    OutputFolder.path = path
                }
            }
        ),
        ScalarAppSetting(
            id: "proxy",
            section: .general,
            titleKey: "network.proxy",
            hint: "URL/host, or auto to clear",
            kind: .text,
            defaultsKeys: ["proxyURL"],
            read: { model in model.proxyURL.isEmpty ? "auto" : model.proxyURL },
            prepare: { value, context in
                let cleared = ["", "auto", "automatic", "system", "default"].contains(token(value))
                guard cleared || ProxyConfig.normalize(value) != nil else {
                    throw AppSettingValidationError.message(
                        "proxy must be auto or a valid HTTP/HTTPS/SOCKS proxy host or URL.")
                }
                let proxy = cleared ? "" : value
                let model = context.model
                return PreparedAppSetting(
                    id: "proxy",
                    summary: changeSentence(L("network.proxy"), confirmationDisplay(proxy.isEmpty ? "Auto" : proxy)),
                    isNoOp: proxy == model.proxyURL
                ) {
                    model.proxyURL = proxy
                }
            }
        ),
        ScalarAppSetting(
            id: "weather_city",
            section: .general,
            titleKey: "weather.city",
            hint: "city used when Location access is off (empty clears it)",
            kind: .text,
            defaultsKeys: ["weather.city"],
            read: { _ in WeatherCity.value },
            prepare: { value, _ in
                let city = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return PreparedAppSetting(
                    id: "weather_city",
                    summary: city.isEmpty
                        ? clearedSentence(L("weather.city"))
                        : changeSentence(L("weather.city"), confirmationDisplay(city)),
                    isNoOp: city == WeatherCity.value
                ) {
                    WeatherCity.value = city
                }
            }
        ),

        // MARK: Appearance
        ScalarAppSetting(
            id: "appearance",
            section: .appearance,
            titleKey: "appearance.theme",
            kind: .enum(AppTheme.allCases.map(\.rawValue)),
            defaultsKeys: ["appearanceTheme"],
            read: { _ in AppearanceStore.shared.theme.rawValue },
            prepare: { value, _ in
                guard let newValue = AppTheme(rawValue: token(value)) else {
                    throw invalidValue("appearance", AppTheme.allCases.map(\.rawValue).joined(separator: ", "))
                }
                return PreparedAppSetting(
                    id: "appearance",
                    summary: changeSentence(L("appearance.theme"), newValue.label),
                    isNoOp: newValue == AppearanceStore.shared.theme
                ) {
                    AppearanceStore.shared.theme = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "theme",
            section: .appearance,
            titleKey: "appearance.accent",
            kind: .enum(AccentChoice.allCases.map(\.rawValue)),
            defaultsKeys: ["appearanceAccent"],
            read: { _ in AppearanceStore.shared.accent.rawValue },
            prepare: { value, _ in
                guard let newValue = AccentChoice(rawValue: token(value)) else {
                    throw invalidValue("theme", AccentChoice.allCases.map(\.rawValue).joined(separator: ", "))
                }
                return PreparedAppSetting(
                    id: "theme",
                    summary: changeSentence(L("appearance.accent"), newValue.label),
                    isNoOp: newValue == AppearanceStore.shared.accent
                ) {
                    AppearanceStore.shared.accent = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "text_size",
            section: .appearance,
            titleKey: "appearance.textSize",
            kind: .enum(TextSizeChoice.allCases.map(\.rawValue)),
            defaultsKeys: ["appearanceTextSize"],
            read: { _ in AppearanceStore.shared.textSize.rawValue },
            prepare: { value, _ in
                guard let newValue = TextSizeChoice(rawValue: token(value)) else {
                    throw invalidValue("text_size", TextSizeChoice.allCases.map(\.rawValue).joined(separator: ", "))
                }
                return PreparedAppSetting(
                    id: "text_size",
                    summary: changeSentence(L("appearance.textSize"), newValue.label),
                    isNoOp: newValue == AppearanceStore.shared.textSize
                ) {
                    AppearanceStore.shared.textSize = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "glass",
            section: .appearance,
            titleKey: "appearance.glass",
            kind: .number("0-100 (0 clear, 50 balance, 100 smoked)"),
            defaultsKeys: ["appearanceGlass"],
            read: { _ in String(GlassStore.shared.chosen.percent) },
            prepare: { value, _ in
                let raw = token(value).replacingOccurrences(of: "%", with: "")
                let parsed = raw == "clear" ? GlassLevel(amount: 0) : raw == "balance" ? .balance : raw == "smoked" ? GlassLevel(amount: 1)
                    : Double(raw).flatMap { (0...100).contains($0) ? GlassLevel(amount: $0 / 100) : nil }
                guard let newValue = parsed else {
                    throw invalidValue("glass", "0-100")
                }
                return PreparedAppSetting(
                    id: "glass",
                    summary: changeSentence(L("appearance.glass"), "\(newValue.percent)%"),
                    isNoOp: newValue == GlassStore.shared.chosen
                ) {
                    GlassStore.shared.choose(newValue)
                }
            }
        ),
        ScalarAppSetting(
            id: "notch_mode",
            section: .appearance,
            titleKey: "appearance.notchMode",
            hint: "enable or disable the notch island",
            kind: .bool,
            defaultsKeys: ["notchModeEnabled"],
            read: { _ in String(NotchMode.isEnabled) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("notch_mode") }
                return PreparedAppSetting(
                    id: "notch_mode",
                    summary: changeSentence(L("appearance.notchMode"), localizedToggle(enabled)),
                    isNoOp: enabled == NotchMode.isEnabled
                ) {
                    NotchMode.isEnabled = enabled
                    NotificationCenter.default.post(name: .notchModeChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "display_placement",
            section: .appearance,
            titleKey: "general.showOn",
            kind: .enum(["all", "built_in"]),
            defaultsKeys: ["displayPlacement"],
            read: { _ in placementToken(DisplayPlacement.current) },
            prepare: { value, _ in
                guard let newValue = parsePlacement(value) else {
                    throw invalidValue("display_placement", "all or built_in")
                }
                return PreparedAppSetting(
                    id: "display_placement",
                    summary: changeSentence(L("general.showOn"), newValue.label),
                    isNoOp: newValue == DisplayPlacement.current
                ) {
                    DisplayPlacement.current = newValue
                    NotificationCenter.default.post(name: .displayPlacementChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "notchless_style",
            section: .appearance,
            titleKey: "appearance.notchlessStyle",
            kind: .enum(["notch", "capsule"]),
            defaultsKeys: ["notchlessStyle"],
            read: { _ in NotchlessStyle.current.rawValue },
            prepare: { value, _ in
                guard let newValue = NotchlessStyle(rawValue: token(value)) else {
                    throw invalidValue("notchless_style", "notch or capsule")
                }
                return PreparedAppSetting(
                    id: "notchless_style",
                    summary: changeSentence(L("appearance.notchlessStyle"), newValue.label),
                    isNoOp: newValue == NotchlessStyle.current
                ) {
                    NotchlessStyle.current = newValue
                    NotificationCenter.default.post(name: .notchlessStyleChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "hover_sensitivity",
            section: .appearance,
            titleKey: "general.hoverSensitivity",
            kind: .enum(["click", "balanced", "instant"]),
            defaultsKeys: ["hoverSensitivity"],
            read: { _ in HoverSensitivity.current.rawValue },
            prepare: { value, context in
                let tok = token(value)
                // `low` was merged into `balanced`.
                guard let newValue = HoverSensitivity(rawValue: tok == "low" ? "balanced" : tok) else {
                    throw invalidValue("hover_sensitivity", "click, balanced, or instant")
                }
                let model = context.model
                return PreparedAppSetting(
                    id: "hover_sensitivity",
                    summary: changeSentence(L("general.hoverSensitivity"), newValue.label),
                    isNoOp: newValue == HoverSensitivity.current
                ) {
                    model.applyHoverSensitivity(newValue)
                }
            }
        ),
        ScalarAppSetting(
            id: "menu_bar_icon",
            section: .appearance,
            titleKey: "general.menuBarIcon",
            kind: .enum(["shown", "hidden"]),
            defaultsKeys: ["menuBarIconVisibility"],
            read: { _ in MenuBarIconVisibility.current.rawValue },
            prepare: { value, _ in
                guard let newValue = parseMenuBarVisibility(value) else {
                    throw invalidValue("menu_bar_icon", "shown or hidden")
                }
                return PreparedAppSetting(
                    id: "menu_bar_icon",
                    summary: changeSentence(L("general.menuBarIcon"), newValue.label),
                    isNoOp: newValue == MenuBarIconVisibility.current
                ) {
                    MenuBarIconVisibility.current = newValue
                    NotificationCenter.default.post(name: .menuBarIconVisibilityChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "menu_bar_card_position",
            section: .appearance,
            titleKey: "menuBarCard.position",
            hint: "where the menu bar card opens: under_icon or right",
            kind: .enum(["under_icon", "right"]),
            defaultsKeys: ["menuBarCardPlacement"],
            read: { _ in menuBarCardPlacementToken(MenuBarCardPlacement.current) },
            prepare: { value, _ in
                guard let newValue = parseMenuBarCardPlacement(value) else {
                    throw invalidValue("menu_bar_card_position", "under_icon or right")
                }
                return PreparedAppSetting(
                    id: "menu_bar_card_position",
                    summary: changeSentence(L("menuBarCard.position"), newValue.label),
                    isNoOp: newValue == MenuBarCardPlacement.current
                ) {
                    MenuBarCardPlacement.current = newValue
                }
            }
        ),
        ScalarAppSetting(
            id: "jev_auto_pin",
            section: .appearance,
            titleKey: "general.jevAutoPin",
            hint: "keep the menu bar card open for answers you might come back to",
            kind: .bool,
            defaultsKeys: ["jev.autoPin"],
            read: { _ in String(NotchModel.jevAutoPinEnabled) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("jev_auto_pin") }
                return PreparedAppSetting(
                    id: "jev_auto_pin",
                    summary: changeSentence(L("general.jevAutoPin"), localizedToggle(enabled)),
                    isNoOp: enabled == NotchModel.jevAutoPinEnabled
                ) {
                    UserDefaults.standard.set(enabled, forKey: NotchModel.jevAutoPinKey)
                }
            }
        ),
        ScalarAppSetting(
            id: "force_click_pressure",
            section: .appearance,
            titleKey: "general.forceClickPressure",
            hint: "hover/hold-click selected-text gesture: off disables hover mode; low, balanced, or instant sets hold speed",
            kind: .enum(["off", "low", "balanced", "instant"]),
            defaultsKeys: ["forceClickPressure", "forceClickPressure.lastEnabled"],
            read: { model in model.forceClickPressure.rawValue },
            prepare: { value, context in
                guard let newValue = parseForceClickPressure(value) else {
                    throw invalidValue("force_click_pressure", "off, low, balanced, or instant")
                }
                let model = context.model
                return PreparedAppSetting(
                    id: "force_click_pressure",
                    summary: changeSentence(L("general.forceClickPressure"), newValue.label),
                    isNoOp: newValue == model.forceClickPressure
                ) {
                    model.selectForceClickPressure(newValue)
                }
            }
        ),
        ScalarAppSetting(
            id: "app_icon",
            section: .appearance,
            titleKey: "appearance.appIcon",
            kind: .enum(AppIconStyle.selectable.map(\.rawValue)),
            defaultsKeys: ["appIconStyle"],
            read: { _ in AppIconStyle.current.rawValue },
            prepare: { value, _ in
                let allowed = AppIconStyle.selectable
                guard let newValue = allowed.first(where: { $0.rawValue == token(value) }) else {
                    throw invalidValue("app_icon", allowed.map(\.rawValue).joined(separator: " or "))
                }
                return PreparedAppSetting(
                    id: "app_icon",
                    summary: changeSentence(L("appearance.appIcon"), newValue.label),
                    isNoOp: newValue == AppIconStyle.current
                ) {
                    AppIconStyle.current = newValue
                    NotificationCenter.default.post(name: .appIconStyleChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "dock_icon",
            section: .appearance,
            titleKey: "general.dockIcon",
            kind: .enum(["shown", "hidden"]),
            defaultsKeys: ["dockIconVisibility"],
            read: { _ in DockIconVisibility.current.rawValue },
            prepare: { value, _ in
                guard let newValue = parseDockVisibility(value) else {
                    throw invalidValue("dock_icon", "shown or hidden")
                }
                return PreparedAppSetting(
                    id: "dock_icon",
                    summary: changeSentence(L("general.dockIcon"), newValue.label),
                    isNoOp: newValue == DockIconVisibility.current
                ) {
                    DockIconVisibility.current = newValue
                    NotificationCenter.default.post(name: .dockIconVisibilityChanged, object: nil)
                }
            }
        ),
        ScalarAppSetting(
            id: "message_sounds",
            section: .appearance,
            titleKey: "messageSounds",
            kind: .bool,
            defaultsKeys: ["messageSoundsEnabled"],
            read: { model in String(model.messageSoundsEnabled) },
            prepare: { value, context in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("message_sounds") }
                let model = context.model
                return PreparedAppSetting(
                    id: "message_sounds",
                    summary: changeSentence(L("messageSounds"), localizedToggle(enabled)),
                    isNoOp: enabled == model.messageSoundsEnabled
                ) {
                    model.messageSoundsEnabled = enabled
                }
            }
        ),

        // MARK: Chat
        ScalarAppSetting(
            id: "custom_instructions",
            section: .chat,
            titleKey: "general.customInstructions",
            hint: "text (empty clears it)",
            kind: .text,
            defaultsKeys: ["customInstructions"],
            read: { model in model.customInstructions },
            prepare: { value, context in
                let model = context.model
                return PreparedAppSetting(
                    id: "custom_instructions",
                    summary: value.isEmpty
                        ? clearedSentence(L("general.customInstructions"))
                        : changeSentence(L("general.customInstructions"), confirmationDisplay(value)),
                    isNoOp: value == model.customInstructions
                ) {
                    model.customInstructions = value
                }
            }
        ),
        ScalarAppSetting(
            id: "suggest_follow_up",
            section: .chat,
            titleKey: "chat.suggestFollowUp",
            kind: .bool,
            defaultsKeys: ["suggestFollowUpEnabled"],
            read: { model in String(model.suggestFollowUpEnabled) },
            prepare: { value, context in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("suggest_follow_up") }
                let model = context.model
                return PreparedAppSetting(
                    id: "suggest_follow_up",
                    summary: changeSentence(L("chat.suggestFollowUp"), localizedToggle(enabled)),
                    isNoOp: enabled == model.suggestFollowUpEnabled
                ) {
                    model.suggestFollowUpEnabled = enabled
                }
            }
        ),
        ScalarAppSetting(
            id: "proactive_level",
            section: .chat,
            titleKey: "proactive.title",
            hint: "off, minimal (explicit only), balanced (secretary), or active (collaborator)",
            kind: .enum(ProactiveLevel.allCases.map(\.rawValue)),
            defaultsKeys: ["proactive.level", "proactive.disabledSources"],
            read: { _ in ProactiveEngine.shared.level.rawValue },
            prepare: { value, _ in
                guard let level = parseProactiveLevel(value) else {
                    throw invalidValue("proactive_level", "off, minimal, balanced, or active")
                }
                return PreparedAppSetting(
                    id: "proactive_level",
                    summary: changeSentence(L("proactive.title"), level.label),
                    isNoOp: level == ProactiveEngine.shared.level
                ) {
                    ProactiveEngine.shared.level = level
                    if level != .off { ProactiveEngine.shared.requestAccess() }
                }
            }
        ),
        ScalarAppSetting(
            id: "copy_sense",
            section: .memory,
            titleKey: "general.copySense",
            kind: .bool,
            defaultsKeys: ["copySenseEnabled"],
            read: { model in String(model.copySenseEnabled) },
            prepare: { value, context in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("copy_sense") }
                let model = context.model
                return PreparedAppSetting(
                    id: "copy_sense",
                    summary: changeSentence(L("general.copySense"), localizedToggle(enabled)),
                    isNoOp: enabled == model.copySenseEnabled
                ) {
                    model.copySenseEnabled = enabled
                }
            }
        ),
        ScalarAppSetting(
            id: "emoji_reactions",
            section: .chat,
            titleKey: "chat.emojiReactions",
            hint: "chat-only switch (no row in Settings)",
            kind: .bool,
            defaultsKeys: ["chatSwitch.emojiReactions"],
            read: { _ in String(ChatSwitch.emojiReactions) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("emoji_reactions") }
                return PreparedAppSetting(
                    id: "emoji_reactions",
                    summary: changeSentence(L("chat.emojiReactions"), localizedToggle(enabled)),
                    isNoOp: enabled == ChatSwitch.emojiReactions
                ) {
                    ChatSwitch.emojiReactions = enabled
                }
            }
        ),
        ScalarAppSetting(
            id: "link_check",
            section: .chat,
            titleKey: "chat.linkPrecheck",
            hint: "chat-only switch (no row in Settings)",
            kind: .bool,
            defaultsKeys: ["chatSwitch.linkCheck"],
            read: { _ in String(ChatSwitch.linkCheck) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("link_check") }
                return PreparedAppSetting(
                    id: "link_check",
                    summary: changeSentence(L("chat.linkPrecheck"), localizedToggle(enabled)),
                    isNoOp: enabled == ChatSwitch.linkCheck
                ) {
                    ChatSwitch.linkCheck = enabled
                }
            }
        ),
        ScalarAppSetting(
            id: "run_commands",
            section: .chat,
            titleKey: "lab.runCommands",
            hint: "chat-only switch (no row in Settings)",
            kind: .bool,
            defaultsKeys: ["chatSwitch.runCommands"],
            read: { _ in String(ChatSwitch.runCommands) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("run_commands") }
                return PreparedAppSetting(
                    id: "run_commands",
                    summary: changeSentence(L("lab.runCommands"), localizedToggle(enabled)),
                    isNoOp: enabled == ChatSwitch.runCommands
                ) {
                    ChatSwitch.runCommands = enabled
                }
            }
        ),

        // MARK: Memory & Clipboard History
        ScalarAppSetting(
            id: "memory_enabled",
            section: .memory,
            titleKey: "memory.toggle",
            hint: "destructive when turned off: deletes saved memories; only disable if explicitly requested",
            kind: .bool,
            defaultsKeys: ["memory.enabled"],
            read: { _ in String(UserMemory.shared.enabled) },
            prepare: { value, context in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("memory_enabled") }
                let model = context.model
                return PreparedAppSetting(
                    id: "memory_enabled",
                    summary: changeSentence(L("memory.toggle"), localizedToggle(enabled)),
                    isNoOp: enabled == UserMemory.shared.enabled
                ) {
                    UserMemory.shared.enabled = enabled
                    if enabled { model.scanHistoryForMemories() }
                }
            }
        ),
        ScalarAppSetting(
            id: "clipboard_history",
            section: .memory,
            titleKey: "clipboardHistory.toggle",
            hint: "destructive when turned off: deletes all saved copies; only disable if explicitly requested",
            kind: .bool,
            defaultsKeys: ["clipboardHistory.enabled"],
            read: { _ in String(ClipboardHistory.shared.enabled) },
            prepare: { value, _ in
                guard let enabled = parseBoolean(value) else { throw invalidBoolean("clipboard_history") }
                return PreparedAppSetting(
                    id: "clipboard_history",
                    summary: changeSentence(L("clipboardHistory.toggle"), localizedToggle(enabled)),
                    isNoOp: enabled == ClipboardHistory.shared.enabled
                ) {
                    ClipboardHistory.shared.enabled = enabled
                }
            }
        ),
        ScalarAppSetting(
            id: "clipboard_retention",
            section: .memory,
            titleKey: "clipboardHistory.retention",
            hint: "forever disables auto-delete; week/month/quarter/year enables auto-delete and immediately prunes older copies",
            kind: .enum(["week", "month", "quarter", "year", "forever"]),
            defaultsKeys: ["clipboardHistory.retentionDays"],
            read: { _ in clipboardRetentionToken(ClipboardHistory.shared.retention) },
            prepare: { value, _ in
                guard let retention = parseClipboardRetention(value) else {
                    throw invalidValue("clipboard_retention", "week, month, quarter, year, or forever")
                }
                return PreparedAppSetting(
                    id: "clipboard_retention",
                    summary: changeSentence(L("clipboardHistory.retention"), retention.label),
                    isNoOp: retention == ClipboardHistory.shared.retention
                ) {
                    ClipboardHistory.shared.retention = retention
                }
            }
        ),

        // MARK: Shortcuts
        ScalarAppSetting(
            id: "summon_shortcut",
            section: .shortcuts,
            titleKey: "general.shortcut",
            hint: "disabled, default, double_option, double_command, double_control, double_shift, double_left_command, double_right_command, or a chord like command+shift+k",
            kind: .chord,
            defaultsKeys: ["summonHotKey"],
            read: { _ in shortcutToken(SummonHotKey.current) },
            prepare: { value, _ in
                guard let shortcut = parseShortcut(value) else {
                    throw invalidValue("summon_shortcut", "disabled, default, double_option, double_command, double_control, double_shift, double_left_command, double_right_command, or a chord like command+shift+k")
                }
                return PreparedAppSetting(
                    id: "summon_shortcut",
                    summary: changeSentence(
                        L("general.shortcut"),
                        shortcut.enabled ? shortcut.displayString : L("general.shortcut.off")
                    ),
                    isNoOp: shortcut == SummonHotKey.current
                ) {
                    SummonHotKey.current = shortcut
                    NotificationCenter.default.post(name: .summonHotKeyChanged, object: nil)
                }
            }
        ),
        ActionShortcutSetting(),
        PromptShortcutSetting(),
        ScalarAppSetting(
            id: "primary_mode",
            section: .appearance,
            titleKey: "appearance.primaryMode",
            hint: "default mode for shortcuts, screenshots, and notifications when both Notch and Menu bar are on: notch or menu_bar",
            kind: .enum(["notch", "menu_bar"]),
            defaultsKeys: ["primaryMode"],
            read: { _ in primaryModeToken(PrimaryMode.current) },
            prepare: { value, _ in
                guard let mode = parsePrimaryMode(value) else {
                    throw invalidValue("primary_mode", "notch or menu_bar")
                }
                return PreparedAppSetting(
                    id: "primary_mode",
                    summary: changeSentence(L("appearance.primaryMode"), mode.label),
                    isNoOp: mode == PrimaryMode.current
                ) {
                    PrimaryMode.current = mode
                }
            }
        ),

        // MARK: Model & Search
        ScalarAppSetting(
            id: "ai_provider",
            section: .model,
            titleKey: "model.provider",
            // Every provider the model menu offers, from the same list: a
            // hand-written list missed command_code on 2026-12-04 and the
            // model told the user it was not set up.
            hint: "signed-in CLI, no key: "
                + Provider.offered.filter(\.isCLI).map(providerToken).joined(separator: ", "),
            kind: .enum(Provider.offered.map(providerToken)),
            defaultsKeys: ["selectedProvider"],
            read: { _ in providerToken(APIKeyStore.selectedProvider) },
            prepare: { value, _ in
                // Read-only: only the current value passes, as a no-op.
                guard parseProvider(value) == APIKeyStore.selectedProvider else {
                    throw SettingsRegistry.mainModelReadOnly
                }
                return PreparedAppSetting(
                    id: "ai_provider",
                    summary: changeSentence(L("model.provider"), APIKeyStore.selectedProvider.displayName),
                    isNoOp: true,
                    needsAIRefresh: false
                ) {}
            }
        ),
        AIModelSetting(),
        APIKeySetting(),
        ScalarAppSetting(
            id: "search_backend",
            section: .model,
            titleKey: "search.backend",
            hint: "notchi uses Exa via Notchi balance; deepseek uses the DeepSeek provider key",
            kind: .enum(["native", "notchi", "keenable", "exa", "anysearch", "deepseek"]),
            defaultsKeys: ["preferredSearchBackend"],
            read: { _ in APIKeyStore.preferredSearchBackend?.rawValue ?? "native" },
            prepare: { value, _ in
                guard let backend = parseSearchBackend(value) else {
                    throw invalidValue("search_backend", "native, notchi, keenable, exa, anysearch, or deepseek")
                }
                let shown: String
                switch backend {
                case .notchi:    shown = L("search.backend.notchi")
                case .exa:       shown = "Exa"
                case .keenable:  shown = "Keenable"
                case .anysearch: shown = "AnySearch"
                case .deepseek:  shown = "DeepSeek"
                case nil:        shown = L("search.backend.native")
                }
                return PreparedAppSetting(
                    id: "search_backend",
                    summary: changeSentence(L("search.backend"), shown),
                    isNoOp: backend == APIKeyStore.preferredSearchBackend,
                    needsAIRefresh: true
                ) {
                    APIKeyStore.preferredSearchBackend = backend
                }
            }
        ),
        SearchAPIKeySetting(),
        ScalarAppSetting(
            id: "custom_provider_name",
            section: .model,
            titleKey: "model.custom.name",
            hint: "text (empty clears it)",
            kind: .text,
            read: { _ in CustomProvider.name },
            prepare: { value, _ in
                PreparedAppSetting(
                    id: "custom_provider_name",
                    summary: value.isEmpty
                        ? clearedSentence(L("model.custom.name"))
                        : changeSentence(L("model.custom.name"), confirmationDisplay(value)),
                    isNoOp: value == CustomProvider.name,
                    needsAIRefresh: true
                ) {
                    CustomProvider.name = value
                }
            }
        ),
        ScalarAppSetting(
            id: "custom_provider_url",
            section: .model,
            titleKey: "model.custom.url",
            hint: "endpoint URL (empty clears it)",
            kind: .text,
            read: { _ in CustomProvider.baseURL },
            prepare: { value, _ in
                guard value.isEmpty || CustomProvider.normalized(value) != nil else {
                    throw AppSettingValidationError.message("custom_provider_url is not a valid endpoint URL.")
                }
                return PreparedAppSetting(
                    id: "custom_provider_url",
                    summary: value.isEmpty
                        ? clearedSentence(L("model.custom.url"))
                        : changeSentence(L("model.custom.url"), confirmationDisplay(value)),
                    isNoOp: value == CustomProvider.baseURL,
                    needsAIRefresh: true
                ) {
                    CustomProvider.baseURL = value
                }
            }
        ),
        ScalarAppSetting(
            id: "custom_provider_model",
            section: .model,
            titleKey: "model.custom.model",
            hint: "text (empty clears it)",
            kind: .text,
            read: { _ in CustomProvider.model },
            prepare: { value, _ in
                PreparedAppSetting(
                    id: "custom_provider_model",
                    dedupKey: "ai_model[custom]",
                    summary: value.isEmpty
                        ? clearedSentence(L("model.custom.model"))
                        : changeSentence(L("model.custom.model"), confirmationDisplay(value)),
                    isNoOp: value == CustomProvider.model,
                    needsAIRefresh: true
                ) {
                    CustomProvider.model = value
                }
            }
        ),
    ]

    private static let byID: [String: any AppSetting] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.id, $0) }
    )

    /// The main model is chosen only in the notch's model menu. The agent can
    /// read it, never change it.
    static let mainModelReadOnly = AppSettingValidationError.message(
        "The main model (ai_provider, ai_model) can only be changed by the user in the notch's model menu. Tell the user to pick it there.")

    static func setting(for rawID: String) -> (any AppSetting)? {
        byID[token(rawID)]
    }

    static func section(for rawID: String) -> AppSettingsSection? {
        if let setting = setting(for: rawID) { return setting.section }
        if let direct = AppSettingsSection.parse(rawID) { return direct }
        switch token(rawID) {
        case "capture", "selection_context": return .chat
        case "force_click":                  return .appearance
        default:                             return nil
        }
    }

    // MARK: - Snapshot (`action=list`)

    /// Live, secret-safe snapshot generated directly from `SettingsRegistry.all`.
    /// Every row carries `id | current | allowed | localized title` so the model
    /// can match user-language names onto canonical ids without a hand-written catalog.
    @MainActor
    static func snapshot(in model: NotchModel) -> String {
        var lines: [String] = ["Settings (id | current | allowed | title):"]
        for setting in all {
            let title = setting.localizedTitle()
            let allowed = setting.kind.allowedSummary
            let hintSuffix = setting.hint.map { " — \($0)" } ?? ""

            if let scopes = setting.scopes(in: model) {
                if scopes.isEmpty {
                    lines.append("\(setting.id) | (none) | \(allowed) | \(title)\(hintSuffix)")
                } else {
                    for (index, scope) in scopes.enumerated() {
                        let current = displaySnapshotValue(setting.read(scope: scope, in: model))
                        let suffix = index == 0 ? hintSuffix : ""
                        lines.append("\(setting.id)[\(scope)] | \(current) | \(allowed) | \(title)\(suffix)")
                    }
                }
            } else {
                let current = displaySnapshotValue(setting.read(scope: nil, in: model))
                lines.append("\(setting.id) | \(current) | \(allowed) | \(title)\(hintSuffix)")
            }
        }

        // Read-only status for non-registry entities that own dedicated setup flows.
        let telegramStatus = TelegramBridge.shared.state == .off ? "off" : "enabled"
        let signalStatus = SignalBridge.shared.state == .off ? "off" : "enabled"
        let feishuStatus = FeishuBridge.shared.state == .off ? "off" : "enabled"
        lines.append("")
        lines.append("Read-only status (use action=open to configure):")
        lines.append("- channels: telegram=\(telegramStatus), signal=\(signalStatus), feishu=\(feishuStatus) [section=channels]")
        lines.append("- openable sections: \(AppSettingsSection.allTokens.joined(separator: ", "))")
        return lines.joined(separator: "\n")
    }

    private static func displaySnapshotValue(_ raw: String) -> String {
        raw.isEmpty ? "(empty)" : raw
    }

    // MARK: - Two-Phase Batch Commit (`action=update`)

    @MainActor
    static func applyBatch(
        _ changes: [AppSettingsRequest.Change],
        in model: NotchModel
    ) throws -> String {
        let batchProvider = changes
            .first { token($0.setting) == "ai_provider" }
            .flatMap { parseProvider($0.value) }
            ?? APIKeyStore.selectedProvider
        let context = AppSettingBatchContext(model: model, defaultProvider: batchProvider)

        var prepared: [PreparedAppSetting] = []
        var seen = Set<String>()

        for raw in changes {
            let settingID = token(raw.setting)
            guard let setting = byID[settingID] else {
                let error = AppSettingValidationError.message("Unsupported app setting: \(raw.setting).")
                if let fallback = section(for: raw.setting) {
                    model.openAppSettingsSection(fallback)
                    return "\(error.localizedDescription) Opened the \(fallback.rawValue) settings page so the user can review the available choices."
                }
                throw error
            }
            let value = raw.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let scope = raw.scope?.trimmingCharacters(in: .whitespacesAndNewlines)
            let item: PreparedAppSetting
            do {
                item = try setting.prepare(value: value, scope: scope, prompt: raw.prompt, context: context)
            } catch {
                model.openAppSettingsSection(setting.section)
                return "\(error.localizedDescription) Opened the \(setting.section.rawValue) settings page so the user can review the available choices."
            }
            guard seen.insert(item.dedupKey).inserted else {
                throw AppSettingValidationError.message(
                    "The same setting appears more than once in this update: \(item.dedupKey).")
            }
            prepared.append(item)
        }

        let effective = prepared.filter { !$0.isNoOp }
        guard !effective.isEmpty else {
            return "No change was needed; those settings already have the requested values."
        }

        // Phase 2a: commit fallible items (e.g. SMAppService login-item registration)
        // before infallible writes so a refusal cannot leave half a batch applied.
        for item in effective where item.fallible {
            try item.apply()
        }
        // Phase 2b: commit remaining items.
        for item in effective where !item.fallible {
            try item.apply()
        }

        if effective.contains(where: \.needsAIRefresh) {
            NotificationCenter.default.post(name: .aiBackendChanged, object: nil)
        }
        for item in effective {
            NotificationCenter.default.post(
                name: .appSettingChanged,
                object: nil,
                userInfo: ["id": item.id]
            )
        }
        return "Settings updated: " + effective.map(\.summary).joined(separator: "; ") + "."
    }

    // MARK: - Debug Round-Trip Self-Test

    #if DEBUG
    /// Verifies that for every round-trip-eligible setting, `prepare(read())`
    /// parses cleanly and reports `isNoOp == true`.
    @MainActor
    static func verifyRoundTrip(in model: NotchModel) -> [String] {
        var failures: [String] = []
        let context = AppSettingBatchContext(model: model, defaultProvider: APIKeyStore.selectedProvider)

        for setting in all where setting.supportsRoundTripTest {
            let scopes: [String?] = setting.scopes(in: model)?.map(Optional.some) ?? [nil]
            for scope in scopes {
                let current = setting.read(scope: scope, in: model)
                let label = scope.map { "\(setting.id)[\($0)]" } ?? setting.id
                do {
                    let prepared = try setting.prepare(
                        value: current,
                        scope: scope,
                        prompt: nil,
                        context: context
                    )
                    if !prepared.isNoOp {
                        failures.append("\(label): prepare(read()=\"\(current)\") returned isNoOp=false")
                    }
                } catch {
                    failures.append("\(label): prepare(read()=\"\(current)\") threw: \(error.localizedDescription)")
                }
            }
        }
        return failures
    }
    #endif

    // MARK: - Token & Parsing Helpers

    static func token(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    static func parseBoolean(_ raw: String) -> Bool? {
        switch token(raw) {
        case "true", "on", "yes", "enabled", "enable", "show", "shown":     return true
        case "false", "off", "no", "disabled", "disable", "hide", "hidden": return false
        default: return nil
        }
    }

    static func parseLanguage(_ raw: String) -> AppLanguage? {
        switch token(raw) {
        case "system", "auto", "default":                       return .system
        case "english", "en":                                   return .english
        case "chinese_simplified", "simplified_chinese", "zh_hans": return .chineseSimplified
        case "chinese_traditional", "traditional_chinese", "zh_hant": return .chineseTraditional
        case "japanese", "ja":                                  return .japanese
        case "korean", "ko":                                    return .korean
        case "french", "fr":                                    return .french
        case "spanish", "es":                                   return .spanish
        default:                                                return nil
        }
    }

    static func languageToken(_ language: AppLanguage) -> String {
        switch language {
        case .system:             return "system"
        case .english:            return "english"
        case .chineseSimplified:  return "chinese_simplified"
        case .chineseTraditional: return "chinese_traditional"
        case .japanese:           return "japanese"
        case .korean:             return "korean"
        case .french:             return "french"
        case .spanish:            return "spanish"
        }
    }

    static func parseDockVisibility(_ raw: String) -> DockIconVisibility? {
        switch token(raw) {
        case "shown", "show", "visible", "on", "true":     return .shown
        case "hidden", "hide", "invisible", "off", "false": return .hidden
        default: return nil
        }
    }

    static func parseMenuBarVisibility(_ raw: String) -> MenuBarIconVisibility? {
        switch token(raw) {
        case "shown", "show", "visible", "on", "true":     return .shown
        case "hidden", "hide", "invisible", "off", "false": return .hidden
        default: return nil
        }
    }

    static func parsePlacement(_ raw: String) -> DisplayPlacement? {
        switch token(raw) {
        case "all", "all_screens", "every_screen":       return .all
        case "built_in", "builtin", "main", "main_screen": return .builtIn
        default: return nil
        }
    }

    static func placementToken(_ placement: DisplayPlacement) -> String {
        placement == .all ? "all" : "built_in"
    }

    static func parseMenuBarCardPlacement(_ raw: String) -> MenuBarCardPlacement? {
        switch token(raw) {
        case "under_icon", "undericon", "icon", "below_icon": return .underIcon
        case "right", "right_edge", "edge":                   return .right
        default: return nil
        }
    }

    static func menuBarCardPlacementToken(_ placement: MenuBarCardPlacement) -> String {
        placement == .underIcon ? "under_icon" : "right"
    }

    static func parseForceClickPressure(_ raw: String) -> ForceClickPressure? {
        switch token(raw) {
        case "off", "false", "disabled", "none": return .off
        case "low", "slow":                      return .low
        case "balanced", "medium", "default":    return .balanced
        case "instant", "fast", "high":          return .instant
        default: return nil
        }
    }

    static func parseProactiveLevel(_ raw: String) -> ProactiveLevel? {
        switch token(raw) {
        case "off", "false", "disabled", "none":                     return .off
        case "minimal", "low", "explicit", "reminders":              return .minimal
        case "balanced", "medium", "default", "secretary":           return .balanced
        case "active", "high", "genius", "collaborator", "partner":  return .active
        default: return nil
        }
    }

    static func parseClipboardRetention(_ raw: String) -> ClipboardRetention? {
        switch token(raw) {
        case "week", "7", "7d", "7_days", "1_week":       return .week
        case "month", "30", "30d", "30_days", "1_month":  return .month
        case "quarter", "90", "90d", "90_days", "3_months": return .quarter
        case "year", "365", "365d", "365_days", "1_year": return .year
        case "forever", "0", "never", "off", "none":      return .forever
        default: return nil
        }
    }

    static func clipboardRetentionToken(_ retention: ClipboardRetention) -> String {
        switch retention {
        case .week:    return "week"
        case .month:   return "month"
        case .quarter: return "quarter"
        case .year:    return "year"
        case .forever: return "forever"
        }
    }

    static func parsePrimaryMode(_ raw: String) -> PrimaryMode? {
        switch token(raw) {
        case "notch", "island":                    return .notch
        case "menu_bar", "menubar", "menu", "card": return .menuBar
        default: return nil
        }
    }

    static func primaryModeToken(_ mode: PrimaryMode) -> String {
        switch mode {
        case .notch:   return "notch"
        case .menuBar: return "menu_bar"
        }
    }

    static func parseNoteDestination(_ raw: String) -> NoteDestination? {
        switch token(raw) {
        case "apple_notes", "notes", "apple":           return .appleNotes
        case "markdown_folder", "markdown", "folder", "files": return .markdownFolder
        default: return nil
        }
    }

    static func noteDestinationToken(_ value: NoteDestination) -> String {
        value == .appleNotes ? "apple_notes" : "markdown_folder"
    }

    static func parseProvider(_ raw: String) -> Provider? {
        switch token(raw) {
        case "nono", "notchi": return .nono
        case "openrouter", "open_router": return .openrouter
        case "vercel": return .vercel
        case "deeprelay", "deep_relay": return .deeprelay
        case "ollama", "ollama_cloud": return .ollama
        case "opencodego", "opencode_go", "opencode": return .opencodeGo
        case "openai", "open_ai": return .openai
        case "codex": return .codex
        case "claudecode", "claude_code": return .claudeCode
        case "grokcode", "grok_code": return .grokCode
        case "copilot", "copilotcode", "copilot_code", "github_copilot": return .copilotCode
        case "pi", "picode", "pi_code": return .piCode
        case "dsh", "dshcode", "dsh_code": return .dshCode
        case "cursor", "cursorcode", "cursor_code": return .cursorCode
        case "commandcode", "command_code": return .commandCode
        case "anthropic", "claude": return .anthropic
        case "gemini", "google": return .gemini
        case "deepseek", "deep_seek": return .deepseek
        case "qwen": return .qwen
        case "glm", "zhipu": return .glm
        case "glmcoding", "glm_coding", "glm_coding_plan", "glmcodingplan": return .glmCoding
        case "kimi", "moonshot": return .kimi
        case "minimax", "mini_max": return .minimax
        case "mimo", "xiaomi": return .mimo
        case "custom", "custom_provider": return .custom
        default: return nil
        }
    }

    static func providerToken(_ provider: Provider) -> String {
        switch provider {
        case .claudeCode:  return "claude_code"
        case .grokCode:    return "grok_code"
        case .copilotCode: return "copilot_code"
        case .opencodeGo:  return "opencode_go"
        case .piCode:      return "pi_code"
        case .dshCode:     return "dsh_code"
        case .cursorCode:  return "cursor_code"
        case .commandCode: return "command_code"
        case .glmCoding:   return "glm_coding"
        default:           return provider.rawValue
        }
    }

    static func scopedProvider(_ scope: String?, defaultProvider: Provider) throws -> Provider {
        guard let scope, !scope.isEmpty else { return defaultProvider }
        guard let provider = parseProvider(scope) else {
            throw AppSettingValidationError.message("Unknown provider scope: \(scope).")
        }
        return provider
    }

    static func parseSearchBackend(_ raw: String) -> APIKeyStore.SearchBackend?? {
        switch token(raw) {
        case "native", "default", "provider", "auto": return .some(nil)
        case "notchi": return .some(.notchi)
        case "exa": return .some(.exa)
        case "keenable": return .some(.keenable)
        case "anysearch", "any_search": return .some(.anysearch)
        case "deepseek": return .some(.deepseek)
        default: return nil
        }
    }

    static func parseConcreteSearchBackend(_ raw: String) -> APIKeyStore.SearchBackend? {
        switch token(raw) {
        case "exa": return .exa
        case "keenable": return .keenable
        case "anysearch", "any_search": return .anysearch
        case "deepseek": return .deepseek
        default: return nil
        }
    }

    static func isClearToken(_ raw: String) -> Bool {
        let tok = token(raw)
        return tok.isEmpty || ["clear", "remove", "delete", "none"].contains(tok)
    }

    static func shortcutToken(_ shortcut: SummonHotKey) -> String {
        guard shortcut.enabled else { return "disabled" }
        if shortcut.isDoubleTap {
            switch shortcut.doubleTapModifier {
            case UInt32(optionKey):  return "double_option"
            case UInt32(controlKey): return "double_control"
            case UInt32(shiftKey):   return "double_shift"
            case UInt32(cmdKey):
                switch shortcut.doubleTapSide {
                case .left:   return "double_left_command"
                case .right:  return "double_right_command"
                case .either: return "double_command"
                case .both:   return "double_both_command"
                }
            default: break
            }
        }
        return shortcut.displayString
    }

    static func parseShortcut(_ raw: String) -> SummonHotKey? {
        let tok = token(raw)
        if ["disabled", "disable", "off", "none"].contains(tok) {
            var shortcut = SummonHotKey.current
            shortcut.enabled = false
            return shortcut
        }
        if tok == "default" {
            return .defaultConfig
        }
        if ["double_option", "double_alt", "option_option"].contains(tok) {
            return .legacyDefaultConfig
        }
        let doubles: [String: UInt32] = [
            "double_command": UInt32(cmdKey), "double_cmd": UInt32(cmdKey),
            "double_control": UInt32(controlKey), "double_ctrl": UInt32(controlKey),
            "double_shift": UInt32(shiftKey),
        ]
        if let modifier = doubles[tok] {
            return SummonHotKey(keyCode: 0, modifiers: 0,
                                doubleTapModifier: modifier, enabled: true)
        }
        let sided: [String: ModifierSide] = [
            "double_left_command": .left, "double_left_cmd": .left,
            "double_right_command": .right, "double_right_cmd": .right,
            "double_both_command": .both, "double_both_cmd": .both,
        ]
        if let side = sided[tok] {
            return SummonHotKey(keyCode: 0, modifiers: 0, doubleTapModifier: UInt32(cmdKey),
                                doubleTapSide: side, enabled: true)
        }

        guard let chord = parseChord(raw) else { return nil }
        guard AppShortcutStore.conflictOwner(for: chord, editingSummon: true) == nil else {
            return nil
        }
        return SummonHotKey(keyCode: chord.keyCode, modifiers: chord.modifiers,
                            doubleTapModifier: 0, enabled: true)
    }

    static func parseChord(_ raw: String) -> ShortcutChord? {
        var chord = raw.lowercased()
        let replacements = [
            "⌘": "command+", "⌥": "option+", "⌃": "control+", "⇧": "shift+",
            "cmd": "command", "alt": "option", "ctrl": "control",
        ]
        for (from, to) in replacements { chord = chord.replacingOccurrences(of: from, with: to) }
        chord = chord.replacingOccurrences(of: "-", with: "+")
        chord = chord.replacingOccurrences(of: " ", with: "+")
        let parts = chord.split(separator: "+").map(String.init).filter { !$0.isEmpty }
        guard let keyName = parts.last, let keyCode = shortcutKeyCode(keyName) else { return nil }
        var modifiers: UInt32 = 0
        for part in parts.dropLast() {
            switch part {
            case "command": modifiers |= UInt32(cmdKey)
            case "option":  modifiers |= UInt32(optionKey)
            case "control": modifiers |= UInt32(controlKey)
            case "shift":   modifiers |= UInt32(shiftKey)
            default: return nil
            }
        }
        let real = UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey)
        guard modifiers & real != 0 else { return nil }
        return ShortcutChord(keyCode: keyCode, modifiers: modifiers)
    }

    static func promptShortcutOwner(for chord: ShortcutChord,
                                    excluding id: UUID? = nil) -> String? {
        PromptShortcutStore.current
            .first { $0.id != id && $0.shortcut == chord }
            .map { $0.prompt.isEmpty ? L("shortcuts.promptAction") : $0.prompt }
            .map { $0.count > 40 ? String($0.prefix(39)) + "…" : $0 }
    }

    static func resolvePromptShortcut(_ selector: String,
                                      in list: [PromptShortcut]) throws -> PromptShortcut {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: trimmed), let hit = list.first(where: { $0.id == id }) {
            return hit
        }
        if let chord = parseChord(trimmed), let hit = list.first(where: { $0.shortcut == chord }) {
            return hit
        }
        let needle = trimmed.lowercased()
        let matches = list.filter { $0.prompt.lowercased().contains(needle) }
        if let only = matches.first, matches.count == 1 { return only }
        if matches.count > 1 {
            throw AppSettingValidationError.message(
                "scope \"\(trimmed)\" matches \(matches.count) prompt shortcuts; use the chord of the one you mean.")
        }
        throw AppSettingValidationError.message(
            "No prompt shortcut matches scope \"\(trimmed)\". Call action=shortcuts to see the existing ones.")
    }

    private static func shortcutKeyCode(_ raw: String) -> UInt32? {
        let named: [String: Int] = [
            "space": kVK_Space, "return": kVK_Return, "enter": kVK_Return,
            "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape,
            "delete": kVK_Delete, "backspace": kVK_Delete,
            "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "up": kVK_UpArrow, "down": kVK_DownArrow,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
            "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
            "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        ]
        if let code = named[raw] { return UInt32(code) }
        let ansi: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "`": kVK_ANSI_Grave,
        ]
        return ansi[raw].map(UInt32.init)
    }

    // MARK: - Error & Summary Formatting

    static func invalidValue(_ setting: String, _ expected: String) -> AppSettingValidationError {
        .message("Invalid value for \(setting); expected \(expected).")
    }

    static func invalidBoolean(_ setting: String) -> AppSettingValidationError {
        invalidValue(setting, "true or false")
    }

    static func confirmationDisplay(_ raw: String) -> String {
        let singleLine = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard singleLine.count > 120 else { return singleLine }
        return String(singleLine.prefix(119)) + "…"
    }

    @MainActor
    static func localizedToggle(_ enabled: Bool) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return enabled ? "开启" : "关闭"
        case .zhHant: return enabled ? "開啟" : "關閉"
        case .ja:     return enabled ? "オン" : "オフ"
        case .ko:     return enabled ? "켬" : "끔"
        case .fr:     return enabled ? "Activé" : "Désactivé"
        case .es:     return enabled ? "Activado" : "Desactivado"
        case .en:     return enabled ? "On" : "Off"
        }
    }

    @MainActor
    static func changeSentence(_ label: String, _ value: String) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return "\(label)已改为\(value)"
        case .zhHant: return "\(label)已改為\(value)"
        case .ja:     return "\(label)を\(value)に変更しました"
        case .ko:     return "\(label)을 \(value)(으)로 변경했습니다"
        case .fr:     return "\(label) changé en \(value)"
        case .es:     return "\(label) cambiado a \(value)"
        case .en:     return "\(label) changed to \(value)"
        }
    }

    @MainActor
    static func clearedSentence(_ label: String) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return "\(label)已清空"
        case .zhHant: return "\(label)已清空"
        case .ja:     return "\(label)を消去しました"
        case .ko:     return "\(label)을 비웠습니다"
        case .fr:     return "\(label) effacé"
        case .es:     return "\(label) borrado"
        case .en:     return "\(label) cleared"
        }
    }

    @MainActor
    static func removedSentence(_ label: String) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return "\(label)已删除"
        case .zhHant: return "\(label)已刪除"
        case .ja:     return "\(label)を削除しました"
        case .ko:     return "\(label)을 삭제했습니다"
        case .fr:     return "\(label) supprimé"
        case .es:     return "\(label) eliminado"
        case .en:     return "\(label) removed"
        }
    }

    @MainActor
    static func keySetSentence(_ label: String) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return "\(label)已设置（密钥不会显示）"
        case .zhHant: return "\(label)已設定（金鑰不會顯示）"
        case .ja:     return "\(label)を設定しました（キーは表示しません）"
        case .ko:     return "\(label)을 설정했습니다(키는 표시하지 않음)"
        case .fr:     return "\(label) enregistrée (clé masquée)"
        case .es:     return "\(label) guardada (clave oculta)"
        case .en:     return "\(label) set (key hidden)"
        }
    }

    @MainActor
    static func promptRunSentence(_ label: String, _ prompt: String) -> String {
        switch Localization.shared.language.resolved {
        case .zhHans: return "\(label) 将运行：\(prompt)"
        case .zhHant: return "\(label) 將執行：\(prompt)"
        case .ja:     return "\(label) は次を実行します：\(prompt)"
        case .ko:     return "\(label) 이(가) 다음을 실행합니다: \(prompt)"
        case .fr:     return "\(label) exécutera : \(prompt)"
        case .es:     return "\(label) ejecutará: \(prompt)"
        case .en:     return "\(label) will run: \(prompt)"
        }
    }
}
