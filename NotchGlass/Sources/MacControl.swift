import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - mac_control
//
// Reads and works the controls in another app's window on this Mac through the
// Accessibility API. The interface is the cloud machine browser's: action=read
// returns the window as numbered elements, and click / fill / type / key /
// scroll act on those numbers. Buttons are pressed with AXPress, fields are
// set through AXValue, and keys are posted to the app's own process, so the
// pointer never moves and the user can keep working in another window.
//
// Limits: the first touch of an app in a thread asks the user; password
// fields, password managers, Keychain Access and Privacy & Security in System
// Settings are refused; a press on a send / delete / submit / buy control, and
// Return in a text field, ask first. Esc stops the answer while Notchi is
// controlling an app.

/// What `mac_control` asks the user before it acts.
enum MacControlAsk: Sendable {
    /// The first action on an app in this thread.
    case grant(app: String)
    /// A press on a control whose name reads as send, delete, submit or buy.
    case press(app: String, control: String)
    /// A key that may send or submit what is typed (Return in a text field).
    case key(app: String, key: String)
}

struct MacControlTool: NotchTool {
    static let toolName = "mac_control"
    let name = toolName
    let description = """
    Reads and works the controls in another app's window on this Mac (Finder, Mail, \
    Notes, System Settings, a browser, any app), through Accessibility; the user's \
    pointer does not move. action=read returns the app's front window as numbered \
    elements ([n role "name" value=…]) and its text. action=click presses element \
    `index` (a button, check box, tab, menu item, link, list row; for a check box the \
    result says whether it is now checked). action=fill puts `text` into field `index`, \
    replacing what is there. action=type types `text` into the focused field, and \
    action=key presses a key or combination (Return, Tab, Escape, cmd+s, cmd+shift+n) \
    in the app. action=scroll scrolls the area that holds `index` (or the window), and \
    action=open starts or brings forward an app. Every action returns the window as \
    it is afterwards; a number holds until the window changes. `app` names the app \
    (its name or bundle id); without it, the app the user is working in. Pass `find` \
    to get only the matching elements of a long window. Password fields, password \
    managers, Keychain Access and Privacy & Security in System Settings are refused: \
    tell the user the step to take there. Pressing send, delete, submit or buy \
    controls asks the user first.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string",
                       "enum": ["read", "click", "fill", "type", "key", "scroll", "open"]],
            "app": ["type": "string",
                    "description": "The app's name (Finder, Mail, 备忘录) or bundle id. Default: the app the user is working in."],
            "index": ["type": "integer",
                      "description": "click, fill, scroll: the element's number in the latest read."],
            "text": ["type": "string", "description": "fill: the field's new text. type: the text to type."],
            "key": ["type": "string",
                    "description": "action=key: a key or combination, e.g. Return, Tab, Escape, Down, cmd+s, cmd+shift+n."],
            "direction": ["type": "string", "enum": ["up", "down"], "description": "action=scroll. Default down."],
            "window": ["type": "string",
                       "description": "read: part of the title of the window to read, when the app has several."],
            "find": ["type": "string",
                     "description": "Return only the elements whose line contains this text instead of the whole window."],
        ],
        "required": ["action"],
    ]

    /// The thread the grants belong to.
    let threadID: UUID
    /// The answer this round writes; Esc stops it.
    let answerID: UUID
    /// Shows a card and returns true when the user allowed it.
    let ask: @Sendable (MacControlAsk) async throws -> Bool
    /// Stops this answer (Esc).
    let stop: @Sendable () async -> Void

    func execute(_ input: [String: Any]) async throws -> String {
        guard AXIsProcessTrusted() else {
            return """
            Not run: Notchi does not have Accessibility access. Tell the user to turn on \
            Notchi in System Settings > Privacy & Security > Accessibility \
            (x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility), \
            then ask again.
            """
        }
        let action = (input["action"] as? String ?? "").lowercased()
        let appName = Self.text(input, "app")
        if MacControlSession.shared.isStopped(answerID) {
            return "Not run: the user pressed Esc to stop Notchi controlling apps. Do not control apps again in this answer."
        }

        if action == "open" {
            guard let appName else { return "Error: action=open needs app." }
            return await open(appName)
        }

        guard let app = await resolve(appName) else {
            if let appName {
                return "Error: \(appName) is not running. Start it with action=open app=\(appName)."
            }
            return "Error: no app is in front. Name one with app."
        }
        let display = app.localizedName ?? app.bundleIdentifier ?? "the app"
        if let refusal = Self.refusal(for: app) { return refusal }

        // The first touch of an app in this thread asks the user.
        let bundle = app.bundleIdentifier ?? display
        if !MacControlSession.shared.isGranted(bundle, thread: threadID) {
            guard try await ask(.grant(app: display)) else {
                return "The user did not allow Notchi to control \(display). Do not try again; tell the user the step to take there."
            }
            MacControlSession.shared.grant(bundle, thread: threadID)
        }
        await MacControlSession.shared.arm(answerID: answerID, app: display, stop: stop)

        let find = Self.text(input, "find")
        let pid = app.processIdentifier
        switch action {
        case "read":
            let snap = await MacControlReader.read(pid: pid, window: Self.text(input, "window"))
            if let refusal = Self.windowRefusal(app: app, snapshot: snap) { return refusal }
            audit("read", app: display)
            return snap.render(app: display, find: find)

        case "click":
            guard let index = Self.int(input, "index") else { return "Error: action=click needs index." }
            guard let element = MacControlSession.shared.element(index, pid: pid) else {
                return Self.staleIndex(index)
            }
            let info = MacControlAX.describe(element)
            if info.secure { return Self.secureRefusal }
            if let control = MacControlRisk.riskyName(info.name) {
                guard try await ask(.press(app: display, control: control)) else {
                    return "The user did not allow pressing “\(control)”. It was not pressed. Do not press it another way."
                }
            }
            let result = MacControlAX.press(element, role: info.role)
            audit("click", app: display, details: ["element": info.name ?? info.role])
            return await after("\(result) [\(index)] \(info.label)", pid: pid, app: display, find: find,
                               checkBox: (info.role == kAXCheckBoxRole || info.role == kAXRadioButtonRole) ? element : nil)

        case "fill":
            guard let index = Self.int(input, "index") else { return "Error: action=fill needs index." }
            guard let text = input["text"] as? String else { return "Error: action=fill needs text." }
            guard let element = MacControlSession.shared.element(index, pid: pid) else {
                return Self.staleIndex(index)
            }
            let info = MacControlAX.describe(element)
            if info.secure { return Self.secureRefusal }
            let filled = MacControlAX.fill(element, text: text, pid: pid)
            audit("fill", app: display, details: ["element": info.name ?? info.role, "length": text.count])
            return await after(filled, pid: pid, app: display, find: find)

        case "type":
            guard let text = input["text"] as? String, !text.isEmpty else { return "Error: action=type needs text." }
            if MacControlAX.focusedIsSecure(pid: pid) { return Self.secureRefusal }
            // A line break types Return, which can send what is typed.
            if text.contains(where: \.isNewline),
               MacControlRisk.keyMaySubmit(.init(code: UInt16(kVK_Return), flags: []),
                                           focusedRole: MacControlAX.focusedRole(pid: pid)) {
                guard try await ask(.key(app: display, key: "Return")) else {
                    return "The user did not allow typing a line break (Return) here. Nothing was typed."
                }
            }
            MacControlKeys.type(text, pid: pid)
            audit("type", app: display, details: ["length": text.count])
            return await after("Typed \(text.count) characters into \(display).", pid: pid, app: display, find: find)

        case "key":
            guard let combo = Self.text(input, "key") else { return "Error: action=key needs key." }
            guard let stroke = MacControlKeys.parse(combo) else {
                return "Error: unknown key \(combo). Use names like Return, Tab, Escape, Down, cmd+s."
            }
            if MacControlRisk.keyMaySubmit(stroke, focusedRole: MacControlAX.focusedRole(pid: pid)) {
                guard try await ask(.key(app: display, key: combo)) else {
                    return "The user did not allow pressing \(combo). It was not pressed."
                }
            }
            if stroke.code == UInt16(kVK_Escape) { MacControlSession.shared.notePostedEscape() }
            MacControlKeys.post(stroke, pid: pid)
            audit("key", app: display, details: ["key": combo])
            return await after("Pressed \(combo) in \(display).", pid: pid, app: display, find: find)

        case "scroll":
            let down = (input["direction"] as? String ?? "down").lowercased() != "up"
            let element = Self.int(input, "index").flatMap { MacControlSession.shared.element($0, pid: pid) }
            let scrolled = MacControlAX.scroll(element ?? MacControlAX.window(pid: pid, title: nil), down: down)
            audit("scroll", app: display)
            return await after(scrolled, pid: pid, app: display, find: find)

        default:
            return "Error: action must be one of read, click, fill, type, key, scroll, open."
        }
    }

    // MARK: Steps

    /// Waits for the window to settle and reads it again.
    private func after(_ line: String, pid: pid_t, app: String, find: String?,
                       checkBox: AXUIElement? = nil) async -> String {
        try? await Task.sleep(nanoseconds: 450_000_000)
        var head = line
        if let checkBox, let state = MacControlAX.checkState(checkBox) {
            head += " It is now \(state)."
        }
        let snap = await MacControlReader.read(pid: pid, window: nil)
        return head + "\n\n" + snap.render(app: app, find: find)
    }

    private func open(_ name: String) async -> String {
        if let running = await resolve(name) {
            if let refusal = Self.refusal(for: running) { return refusal }
            await MainActor.run { _ = running.activate() }
            return "\(running.localizedName ?? name) is open and in front. Read it with action=read app=\(running.localizedName ?? name)."
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = name.contains(".") && !name.contains(" ") ? ["-b", name] : ["-a", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "Error: could not open \(name)." }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "Error: no app named \(name) on this Mac." }
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if let app = await resolve(name) {
                return "\(app.localizedName ?? name) is open. Read it with action=read app=\(app.localizedName ?? name)."
            }
        }
        return "\(name) was started but is not ready yet. Read it with action=read in a moment."
    }

    private func resolve(_ name: String?) async -> NSRunningApplication? {
        await MainActor.run {
            guard let name else { return FrontAppTracker.shared.current }
            let wanted = name.lowercased()
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            return apps.first { $0.bundleIdentifier?.lowercased() == wanted }
                ?? apps.first { $0.localizedName?.lowercased() == wanted }
                ?? apps.first { ($0.localizedName?.lowercased() ?? "").contains(wanted) }
        }
    }

    private func audit(_ action: String, app: String, details: [String: Any] = [:]) {
        RequestAudit.shared.recordPermission(.accessibility, action: "mac_control_\(action)",
                                             target: app, targetName: "app", details: details)
    }

    // MARK: Refusals

    private static let blockedBundles: Set<String> = [
        "com.apple.keychainaccess", "com.apple.Passwords",
        "com.agilebits.onepassword7", "com.1password.1password", "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal",
        "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
    ]

    private static let privacyWords = ["privacy", "security", "passwords", "隐私", "安全", "密码", "隱私",
                                       "密碼", "プライバシー", "セキュリティ", "パスワード", "개인정보", "보안",
                                       "암호", "confidentialité", "sécurité", "mots de passe", "privacidad",
                                       "seguridad", "contraseñas"]

    static func refusal(for app: NSRunningApplication) -> String? {
        let bundle = app.bundleIdentifier ?? ""
        if bundle == Bundle.main.bundleIdentifier || app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return "Not run: mac_control does not control Notchi itself."
        }
        if blockedBundles.contains(bundle) {
            return "Not run: Notchi does not control \(app.localizedName ?? bundle), which holds passwords. Tell the user the step to take there."
        }
        return nil
    }

    /// System Settings is allowed except its privacy, security and password panes.
    static func windowRefusal(app: NSRunningApplication, snapshot: MacControlSnapshot) -> String? {
        guard app.bundleIdentifier == "com.apple.systempreferences" else { return nil }
        let title = (snapshot.windowTitle ?? "").lowercased()
        guard privacyWords.contains(where: title.contains) else { return nil }
        MacControlSession.shared.forget()
        return """
        Not run: Notchi does not change Privacy & Security or Passwords in System Settings. \
        Tell the user the one switch to turn there, with its System Settings link.
        """
    }

    static let secureRefusal = "Not run: this is a password field. Notchi does not type passwords. Ask the user to type it there."

    static func staleIndex(_ index: Int) -> String {
        "Error: element \(index) is not in the latest read of this app. Call action=read and use a number from it."
    }

    static func text(_ input: [String: Any], _ key: String) -> String? {
        guard let raw = input[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func int(_ input: [String: Any], _ key: String) -> Int? {
        if let n = input[key] as? NSNumber { return n.intValue }
        if let s = input[key] as? String { return Int(s) }
        return nil
    }
}

// MARK: - Session state

/// The element numbers of the latest read, the apps each thread allowed, and
/// the Esc watch while Notchi is controlling an app.
final class MacControlSession: @unchecked Sendable {
    static let shared = MacControlSession()

    private let lock = NSLock()
    private var elements: [Int: AXUIElement] = [:]
    private var elementsPID: pid_t = 0
    private var grants: [UUID: Set<String>] = [:]
    private var stopped: Set<UUID> = []
    private var postedEscapeAt = Date.distantPast

    // Main thread only.
    private var monitor: Any?
    private var idle: DispatchWorkItem?
    private var armedAnswer: UUID?
    private var stopArmed: (@Sendable () async -> Void)?

    /// How long the Esc watch and the indicator stay after the last action.
    private static let linger: TimeInterval = 20

    func remember(_ map: [Int: AXUIElement], pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        elements = map
        elementsPID = pid
    }

    func forget() {
        lock.lock(); defer { lock.unlock() }
        elements = [:]
    }

    func element(_ index: Int, pid: pid_t) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        guard elementsPID == pid else { return nil }
        return elements[index]
    }

    func isGranted(_ bundle: String, thread: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return grants[thread]?.contains(bundle) == true
    }

    func grant(_ bundle: String, thread: UUID) {
        lock.lock(); defer { lock.unlock() }
        grants[thread, default: []].insert(bundle)
    }

    func isStopped(_ answer: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped.contains(answer)
    }

    func notePostedEscape() {
        lock.lock(); defer { lock.unlock() }
        postedEscapeAt = Date()
    }

    private func postedEscapeRecently() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(postedEscapeAt) < 0.6
    }

    /// Shows the indicator and watches for Esc until the actions stop.
    func arm(answerID: UUID, app: String, stop: @escaping @Sendable () async -> Void) async {
        await MainActor.run {
            armedAnswer = answerID
            stopArmed = stop
            ScreenWatchIndicator.shared.show(reason: L("macControl.escHint"),
                                             label: L("macControl.indicator", app))
            if monitor == nil {
                monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == UInt16(kVK_Escape) else { return }
                    MainActor.assumeIsolated { self?.escapePressed() }
                }
            }
            idle?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.disarm() }
            }
            idle = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.linger, execute: work)
        }
    }

    @MainActor
    private func escapePressed() {
        guard !postedEscapeRecently(), let answer = armedAnswer else { return }
        lock.lock(); stopped.insert(answer); lock.unlock()
        let stop = stopArmed
        disarm()
        if let stop { Task { await stop() } }
    }

    @MainActor
    private func disarm() {
        idle?.cancel()
        idle = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        armedAnswer = nil
        stopArmed = nil
        ScreenWatchIndicator.shared.finish(after: 0.6)
    }
}

// MARK: - Reading a window

struct MacControlSnapshot {
    var windowTitle: String?
    var otherWindows: [String] = []
    /// Element lines, numbered ones and text, in reading order.
    var lines: [String] = []
    var truncated = false
    var note: String?

    func render(app: String, find: String?) -> String {
        var out = "App: \(app)"
        if let windowTitle { out += "\nWindow: \(windowTitle)" }
        if !otherWindows.isEmpty { out += "\nOther windows: " + otherWindows.joined(separator: ", ") }
        if let note { return out + "\n" + note }
        var shown = lines
        if let find {
            let needle = find.lowercased()
            let matches = lines.filter { $0.lowercased().contains(needle) }
            if matches.isEmpty {
                out += "\nNothing matches “\(find)”; the whole window follows."
            } else {
                shown = matches
            }
        }
        if shown.isEmpty { return out + "\nThe window has no controls Notchi can read. Look at it with current_context and tell the user the step to take." }
        var body = shown.joined(separator: "\n")
        if body.count > 14_000 {
            body = String(body.prefix(14_000)) + "\n…"
            out += "\nThe window is long: pass find to get the part you need."
        } else if truncated {
            out += "\nNot every element is listed: pass find to get the part you need."
        }
        return out + "\n" + body
    }
}

enum MacControlReader {
    static let maxElements = 150
    static let maxText = 120
    static let maxNodes = 6000
    static let budget: TimeInterval = 2.5

    static func read(pid: pid_t, window: String?) async -> MacControlSnapshot {
        await Task.detached(priority: .userInitiated) { () -> MacControlSnapshot in
            var snap = MacControlSnapshot()
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1.0)
            let windows = MacControlAX.elements(app, kAXWindowsAttribute)
            guard let root = MacControlAX.window(pid: pid, title: window) else {
                snap.note = "It has no open window. Open one (action=key cmd+n, or action=open) and read again."
                MacControlSession.shared.remember([:], pid: pid)
                return snap
            }
            snap.windowTitle = MacControlAX.string(root, kAXTitleAttribute)
            snap.otherWindows = windows.compactMap { MacControlAX.string($0, kAXTitleAttribute) }
                .filter { !$0.isEmpty && $0 != snap.windowTitle }

            var map: [Int: AXUIElement] = [:]
            var texts = 0
            var nodes = 0
            var seenText = Set<String>()
            let started = Date()

            func walk(_ element: AXUIElement, depth: Int) {
                guard depth < 60, nodes < maxNodes, Date().timeIntervalSince(started) < budget else {
                    snap.truncated = true
                    return
                }
                nodes += 1
                let role = MacControlAX.string(element, kAXRoleAttribute) ?? ""
                if MacControlAX.bool(element, "AXHidden") == true { return }
                if MacControlAX.actionable.contains(role) {
                    if map.count >= maxElements {
                        snap.truncated = true
                    } else {
                        let info = MacControlAX.describe(element, role: role)
                        let n = map.count + 1
                        map[n] = element
                        snap.lines.append("[\(n)] " + info.line)
                    }
                    // Open menus live under their pop-up; rows carry their text in the line.
                    guard MacControlAX.descends.contains(role) else { return }
                } else if role == kAXStaticTextRole as String {
                    if let value = MacControlAX.string(element, kAXValueAttribute)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
                       texts < maxText, seenText.insert(value).inserted {
                        texts += 1
                        snap.lines.append("text \"\(MacControlAX.clip(value, 160))\"")
                    }
                    return
                }
                for child in MacControlAX.elements(element, kAXChildrenAttribute) {
                    walk(child, depth: depth + 1)
                }
            }
            walk(root, depth: 0)
            MacControlSession.shared.remember(map, pid: pid)
            return snap
        }.value
    }
}

// MARK: - Accessibility helpers

enum MacControlAX {
    /// Roles that get a number.
    static let actionable: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSliderRole, kAXIncrementorRole,
        kAXDisclosureTriangleRole, kAXMenuItemRole, kAXRowRole, "AXLink", "AXSearchField", "AXSwitch",
        "AXSegment", "AXDateField", "AXCell",
    ].reduce(into: Set<String>()) { $0.insert($1 as String) }

    /// Numbered roles whose children are read too.
    static let descends: Set<String> = [kAXPopUpButtonRole as String, kAXMenuButtonRole as String,
                                        kAXComboBoxRole as String, kAXMenuItemRole as String]

    struct Info {
        let role: String
        let name: String?
        let secure: Bool
        let line: String
        var label: String { name.map { "\"\($0)\"" } ?? role }
    }

    static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &ref) == .success else { return nil }
        return ref
    }

    static func string(_ e: AXUIElement, _ name: String) -> String? {
        guard let ref = attr(e, name) else { return nil }
        if let s = ref as? String { return s }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }

    static func bool(_ e: AXUIElement, _ name: String) -> Bool? {
        (attr(e, name) as? NSNumber)?.boolValue
    }

    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let ref = attr(e, name), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    static func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let ref = attr(e, name), let array = ref as? [AnyObject] else { return [] }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n)) + "…" : one
    }

    static func window(pid: pid_t, title: String?) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        let windows = elements(app, kAXWindowsAttribute)
        if let title {
            let wanted = title.lowercased()
            if let match = windows.first(where: { (string($0, kAXTitleAttribute) ?? "").lowercased().contains(wanted) }) {
                return match
            }
        }
        return element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) ?? windows.first
    }

    /// The words a control shows: its title, description, placeholder, or the
    /// text inside it.
    static func name(_ e: AXUIElement) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = string(e, key)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        if let titled = element(e, kAXTitleUIElementAttribute),
           let s = string(titled, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        if let s = string(e, kAXPlaceholderValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        let inner = innerText(e, depth: 0, limit: 4)
        if !inner.isEmpty { return inner.joined(separator: " ") }
        if let s = string(e, kAXHelpAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        return nil
    }

    private static func innerText(_ e: AXUIElement, depth: Int, limit: Int) -> [String] {
        guard depth < 4 else { return [] }
        var out: [String] = []
        for child in elements(e, kAXChildrenAttribute) {
            let role = string(child, kAXRoleAttribute) ?? ""
            if role == kAXStaticTextRole as String || role == kAXTextFieldRole as String,
               let s = string(child, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                out.append(s)
            } else if let s = string(child, kAXTitleAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                out.append(s)
            } else {
                out += innerText(child, depth: depth + 1, limit: limit - out.count)
            }
            if out.count >= limit { break }
        }
        return out
    }

    static func describe(_ e: AXUIElement, role known: String? = nil) -> Info {
        let role = known ?? string(e, kAXRoleAttribute) ?? "AXUnknown"
        let subrole = string(e, kAXSubroleAttribute) ?? ""
        let secure = subrole == kAXSecureTextFieldSubrole as String
        let name = name(e).map { clip($0, 120) }
        var kind = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        if subrole == "AXSearchField" { kind = "SearchField" }
        if subrole == "AXSwitch" { kind = "Switch" }
        if subrole == "AXTabButton" || (role == kAXRadioButtonRole as String && subrole == "AXTab") { kind = "Tab" }
        if secure { kind = "PasswordField" }
        // "TextField" → "text field"
        var words = ""
        for ch in kind {
            if ch.isUppercase, !words.isEmpty { words.append(" ") }
            words.append(contentsOf: ch.lowercased())
        }
        var line = words
        if let name { line += " \"\(name)\"" }
        if secure {
            line += " (Notchi does not type here)"
        } else if role == kAXCheckBoxRole as String || role == kAXRadioButtonRole as String {
            if let state = checkState(e) { line += " \(state)" }
        } else if let value = string(e, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value != name {
            line += " value=\"\(clip(value, 100))\""
        }
        if bool(e, kAXSelectedAttribute) == true { line += " selected" }
        if bool(e, kAXFocusedAttribute) == true { line += " focused" }
        if bool(e, kAXEnabledAttribute) == false { line += " disabled" }
        return Info(role: role, name: name, secure: secure, line: line)
    }

    static func checkState(_ e: AXUIElement) -> String? {
        guard let n = attr(e, kAXValueAttribute) as? NSNumber else { return nil }
        switch n.intValue {
        case 0: return "unchecked"
        case 1: return "checked"
        default: return "mixed"
        }
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var ref: CFArray?
        guard AXUIElementCopyActionNames(e, &ref) == .success, let names = ref as? [String] else { return [] }
        return names
    }

    static func settable(_ e: AXUIElement, _ name: String) -> Bool {
        var ok = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e, name as CFString, &ok) == .success && ok.boolValue
    }

    /// Presses the element without the pointer. Returns the result line.
    static func press(_ e: AXUIElement, role: String) -> String {
        let available = actions(e)
        if role == kAXRowRole as String || role == "AXCell",
           settable(e, kAXSelectedAttribute),
           AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
            return "Selected"
        }
        for action in [kAXPressAction, kAXConfirmAction, kAXPickAction, kAXShowMenuAction] as [String]
        where available.contains(action) {
            if AXUIElementPerformAction(e, action as CFString) == .success { return "Pressed" }
        }
        if settable(e, kAXSelectedAttribute),
           AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
            return "Selected"
        }
        if settable(e, kAXFocusedAttribute),
           AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
            return "Focused"
        }
        return "Could not press (the app offers no press for it; try action=key, or tell the user the step)"
    }

    static func fill(_ e: AXUIElement, text: String, pid: pid_t) -> String {
        if settable(e, kAXFocusedAttribute) {
            AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        if settable(e, kAXValueAttribute),
           AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, text as CFString) == .success {
            let now = string(e, kAXValueAttribute) ?? ""
            if now == text { return "Filled." }
            return "Filled; the field now reads \"\(clip(now, 100))\"."
        }
        // A field that takes no direct value gets the text typed into it.
        MacControlKeys.post(MacControlKeys.Stroke(code: UInt16(kVK_ANSI_A), flags: .maskCommand), pid: pid)
        MacControlKeys.type(text, pid: pid)
        let now = string(e, kAXValueAttribute)
        return now.map { "Typed into the field; it now reads \"\(clip($0, 100))\"." } ?? "Typed into the field."
    }

    static func focused(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        return element(app, kAXFocusedUIElementAttribute)
    }

    static func focusedRole(pid: pid_t) -> String? {
        guard let e = focused(pid: pid) else { return nil }
        let subrole = string(e, kAXSubroleAttribute) ?? ""
        if subrole == "AXSearchField" { return "AXSearchField" }
        return string(e, kAXRoleAttribute)
    }

    static func focusedIsSecure(pid: pid_t) -> Bool {
        guard let e = focused(pid: pid) else { return false }
        return string(e, kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String
    }

    /// Moves the scroll area that holds `e` by most of a page.
    static func scroll(_ e: AXUIElement?, down: Bool) -> String {
        guard let e else { return "Nothing to scroll." }
        var current: AXUIElement? = e
        var area: AXUIElement?
        for _ in 0..<12 {
            guard let node = current else { break }
            if string(node, kAXRoleAttribute) == kAXScrollAreaRole as String { area = node; break }
            current = element(node, kAXParentAttribute)
        }
        if area == nil { area = firstScrollArea(in: e, depth: 0) }
        guard let area else { return "No scrollable area there." }
        if let bar = element(area, kAXVerticalScrollBarAttribute),
           let value = (attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
           settable(bar, kAXValueAttribute) {
            let next = min(1, max(0, value + (down ? 0.3 : -0.3)))
            AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
            return next == value ? "Already at the \(down ? "bottom" : "top")." : "Scrolled \(down ? "down" : "up")."
        }
        let action = down ? "AXScrollDownByPage" : "AXScrollUpByPage"
        if actions(area).contains(action), AXUIElementPerformAction(area, action as CFString) == .success {
            return "Scrolled \(down ? "down" : "up")."
        }
        return "This area does not scroll through Accessibility. Use action=key with Page_Down or Down."
    }

    private static func firstScrollArea(in e: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth < 8 else { return nil }
        for child in elements(e, kAXChildrenAttribute) {
            if string(child, kAXRoleAttribute) == kAXScrollAreaRole as String { return child }
            if let found = firstScrollArea(in: child, depth: depth + 1) { return found }
        }
        return nil
    }
}

// MARK: - Risk

enum MacControlRisk {
    /// Latin words matched as whole words.
    private static let words = [
        "send", "delete", "remove", "erase", "submit", "buy", "purchase", "pay", "checkout",
        "check out", "place order", "publish", "post", "transfer", "sign out", "log out",
        "empty trash", "uninstall", "reset", "discard",
        "envoyer", "supprimer", "acheter", "payer", "publier", "effacer",
        "enviar", "eliminar", "borrar", "comprar", "pagar", "publicar",
    ]
    /// CJK fragments matched anywhere in the name.
    private static let fragments = [
        "发送", "删除", "移除", "抹掉", "提交", "购买", "支付", "付款", "下单", "发布", "转账",
        "退出登录", "清空", "卸载", "重置", "放弃",
        "傳送", "發送", "刪除", "購買", "發佈", "發布", "轉帳", "登出",
        "送信", "削除", "購入", "支払", "注文", "投稿", "送金",
        "전송", "보내기", "삭제", "구매", "결제", "주문", "게시", "송금",
    ]

    /// The control's name when pressing it may send, delete, submit or buy.
    static func riskyName(_ name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        let lowered = name.lowercased()
        if fragments.contains(where: lowered.contains) { return name }
        for word in words {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            if lowered.range(of: pattern, options: .regularExpression) != nil { return name }
        }
        return nil
    }

    /// Return in a text field can send what is typed; cmd+delete deletes.
    static func keyMaySubmit(_ stroke: MacControlKeys.Stroke, focusedRole: String?) -> Bool {
        let code = Int(stroke.code)
        if code == kVK_Delete || code == kVK_ForwardDelete, stroke.flags.contains(.maskCommand) { return true }
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            return focusedRole == kAXTextAreaRole as String || focusedRole == kAXTextFieldRole as String
                || focusedRole == kAXComboBoxRole as String
        }
        return false
    }
}

// MARK: - Keys

enum MacControlKeys {
    struct Stroke {
        let code: UInt16
        let flags: CGEventFlags
    }

    private static let named: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "escape": kVK_Escape, "esc": kVK_Escape, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home, "end": kVK_End,
        "pageup": kVK_PageUp, "page_up": kVK_PageUp, "pagedown": kVK_PageDown, "page_down": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
        "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
        "9": kVK_ANSI_9, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "`": kVK_ANSI_Grave,
        "\\": kVK_ANSI_Backslash,
    ]

    static func parse(_ combo: String) -> Stroke? {
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "")
            .split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let keyName = parts.last, !keyName.isEmpty else {
            // "cmd++" style: the key is "+", which has no ANSI code of its own.
            return nil
        }
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "shift", "⇧": flags.insert(.maskShift)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return nil
            }
        }
        guard let code = named[keyName] else { return nil }
        return Stroke(code: UInt16(code), flags: flags)
    }

    static func post(_ stroke: Stroke, pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: down) else { continue }
            event.flags = stroke.flags
            event.postToPid(pid)
            usleep(8_000)
        }
    }

    /// Types text into the app's focused field, without changing the keyboard layout.
    static func type(_ text: String, pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        let units = Array(text.utf16)
        var start = 0
        while start < units.count {
            let end = min(start + 16, units.count)
            var chunk = Array(units[start..<end])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                event.postToPid(pid)
            }
            usleep(12_000)
            start = end
        }
    }
}
