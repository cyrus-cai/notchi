import Accelerate
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

// MARK: - mac_control
//
// Works another app's window on this Mac. The main model writes a plan
// (action=run, `steps`); Notchi does it. Before each step it gathers the
// candidates at once from every channel that has them: the app's controls
// through Accessibility, the page's elements through the browser's DOM when
// Accessibility lists none, and the spot matching a picture the user gave.
// One Jev question then says whether the previous step worked and which
// candidate is this step's control; the step acts the way its candidate's
// channel does (AXPress, a DOM click, a posted click at the point). What Jev
// cannot settle goes back to the main model with the window as it is. Keys are
// posted to the app's own process, so the pointer never moves.
//
// action=look captures the app's window alone through ScreenCaptureKit, also
// when it is covered. A control that offers no press, and a point the model
// picks on a look image, get a mouse click posted to the app's process
// (CGEvent.postToPid with the window number set), so the user's pointer stays
// where it is. Notchi's own pointer (`MacControlCursor`) flies out of the
// "Controlling" capsule to the point and back. action=open starts an app without bringing it forward.
//
// Limits: the first touch of an app asks the user once (kept across threads); password
// fields, password managers, Keychain Access and Privacy & Security in System
// Settings are refused; a press on a send / delete / submit / buy control, and
// Return in a message box (text area), ask first. Esc stops the answer while Notchi is
// controlling an app.

/// What `mac_control` asks the user before it acts.
enum MacControlAsk: Sendable {
    /// The first action on an app in this thread.
    case grant(app: String)
    /// A press on a control whose name reads as send, delete, submit or buy.
    case press(app: String, control: String)
    /// A key that may send or submit what is typed (Return in a message box).
    case key(app: String, key: String)
}

/// How the user answered a `MacControlAsk` card.
enum MacControlAnswer: Sendable {
    case allowed
    case declined
    /// The card went unanswered until it timed out.
    case unanswered
}

/// Opens the Accessibility Settings pane + drag-to-authorize guide on demand
/// when `mac_control` is invoked without Accessibility permission, throttled
/// so rapid retries don't spam System Settings.
@MainActor
private enum MacControlPermission {
    private static var lastPrompted: Date?

    @discardableResult
    static func requestIfNeeded() -> Bool {
        if AXIsProcessTrusted() { return false }
        let now = Date()
        if let last = lastPrompted, now.timeIntervalSince(last) < 10 { return false }
        lastPrompted = now
        PermissionPromptGate.enter()
        ScreenPermissionGuideController.shared.showAccessibilityGuide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            PermissionPromptGate.exit()
        }
        return true
    }
}

struct MacControlTool: VisualTool {
    static let toolName = "mac_control"
    let name = toolName
    let description = """
    Works another app's window on this Mac (Finder, Mail, Notes, System Settings, a \
    browser, any app) without moving the user's pointer or bringing the app forward. \
    action=drive lets Jev autonomously click through multi-page or repetitive UI flows \
    (surveys, questionnaires, wizards, forms) locally at ~1 step/sec without round-tripping \
    to you: pass `goal` (what to accomplish plus any profile/rules/answers to follow), \
    `stop_when` (when the run is done), and optional `max_steps` (default 30, max 60). \
    Jev stops and hands back to you with the page state and screenshot when `stop_when` \
    is reached or when it hits something it cannot click (open text field, CAPTCHA, visual \
    puzzle, stuck page). \
    action=run does a fixed plan: `steps`, in order, each {do, target, text, key, expect, \
    picture}. do=click presses the control `target` describes; do=fill puts `text` into \
    the field `target` describes, replacing what is there; do=type types `text` into the \
    focused field; do=key presses a key or combination (Return, Tab, Escape, cmd+s, \
    cmd+shift+t); do=scroll scrolls the area `target` describes, or the window \
    (direction up or down). `target` is the control in words, the user's own or as read \
    shows it ("the Access tab", "下一首", "搜索框"). `expect` is what the window should \
    show once the step worked ("a menu with Sign out opens"). `picture` is the path of a \
    picture the user attached that shows the control (the note on their message gives \
    the path); with it, Notchi finds that spot in the window. Notchi finds each step's \
    control itself, among the app's controls, the page's elements and the match of the \
    picture, checks that the previous step did what `expect` says, and acts. A step it \
    cannot settle stops the run: the result says which step and why, with the window as \
    it is, and you plan again from there. action=read returns the window's controls and \
    text, to learn what is there before planning. action=look returns a picture of the \
    window; then action=click with `x` and `y` (pixels in that picture, from its \
    top-left) clicks that point, for what run could not find. action=open starts an app \
    without bringing it forward. `app` names the app (its name or bundle id); without it, \
    the app the user is working in. Pass `find` to get only the matching part of a long \
    window. Password fields, password managers, Keychain Access and Privacy & Security in \
    System Settings are refused: tell the user the step to take there. Pressing send, \
    delete, submit or buy controls asks the user first.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "action": ["type": "string", "enum": ["drive", "run", "read", "look", "click", "open"]],
            "app": ["type": "string",
                    "description": "The app's name (Finder, Mail, 备忘录) or bundle id. Default: the app the user is working in."],
            "goal": ["type": "string",
                     "description": "action=drive: what Jev should accomplish, including persona/profile/rules to follow when picking options."],
            "stop_when": ["type": "string",
                          "description": "action=drive: what the page shows when the run is finished (e.g. survey completed, points awarded, disqualified, or returned to list)."],
            "max_steps": ["type": "integer",
                          "description": "action=drive: maximum clicks before handing back (default 30, max 60)."],
            "steps": ["type": "array",
                      "description": "action=run: the plan, in order (at most 12).",
                      "items": ["type": "object",
                                "properties": [
                                    "do": ["type": "string", "enum": ["click", "fill", "type", "key", "scroll"]],
                                    "target": ["type": "string", "description": "click, fill, scroll: the control in words."],
                                    "text": ["type": "string", "description": "fill, type: the text."],
                                    "key": ["type": "string", "description": "key: e.g. Return, Tab, Escape, Down, cmd+s."],
                                    "direction": ["type": "string", "enum": ["up", "down"], "description": "scroll. Default down."],
                                    "expect": ["type": "string", "description": "What the window shows once this step worked."],
                                    "picture": ["type": "string", "description": "Path of a picture the user attached that shows the control."],
                                ],
                                "required": ["do"]]],
            "x": ["type": "integer", "description": "click: the point's x in pixels in the latest look image."],
            "y": ["type": "integer", "description": "click: the point's y in pixels in the latest look image."],
            "window": ["type": "string",
                       "description": "Part of the title of the window to use, when the app has several."],
            "find": ["type": "string",
                     "description": "Return only the lines that contain this text instead of the whole window."],
        ],
        "required": ["action"],
    ]

    /// The thread this tool runs in.
    let threadID: UUID
    /// The answer this round writes; Esc stops it.
    let answerID: UUID
    /// Shows a card and returns true when the user allowed it.
    let ask: @Sendable (MacControlAsk) async throws -> MacControlAnswer
    /// Stops this answer (Esc).
    let stop: @Sendable () async -> Void
    /// Whether the model reads images; without it, action=look returns the
    /// window's text read from the picture.
    var supportsVision: Bool = true
    /// When set (on background UI tasks), `MacControlTool` automatically
    /// resumes Jev's `driveLoop` right after the main model fixes a stuck
    /// screen with `action=click` or `action=run`, so control flips straight
    /// back to Jev without extra `read`/`look` main-model turns.
    var autoDriveContext: AutoDriveContext? = nil

    struct AutoDriveContext: Sendable {
        let bundleID: String
        let goal: String
        let stopWhen: String
    }

    func execute(_ input: [String: Any]) async throws -> String {
        try await perform(input, images: nil)
    }

    func runVisual(_ input: [String: Any]) async throws -> (text: String, images: [ChatImage]) {
        let box = MacControlImages()
        let text = try await perform(input, images: box)
        return (text, box.images)
    }

    private func perform(_ input: [String: Any], images: MacControlImages?) async throws -> String {
        try await acting { try await run(input, images: images) }
    }

    /// Keeps Esc and its hint on for the whole of `work`: every step of a
    /// drive and every confirmation it waits for.
    private func acting<T>(_ work: () async throws -> T) async rethrows -> T {
        await MacControlSession.shared.actionBegan(answerID)
        do {
            let out = try await MacControlDOM.$answer.withValue(answerID) { try await work() }
            await MacControlSession.shared.actionEnded(answerID)
            return out
        } catch {
            await MacControlSession.shared.actionEnded(answerID)
            throw error
        }
    }

    private func run(_ input: [String: Any], images: MacControlImages?) async throws -> String {
        guard AXIsProcessTrusted() else {
            await MacControlPermission.requestIfNeeded()
            return """
            Not run: Notchi does not have Accessibility access yet. The System Settings \
            Accessibility pane and drag-to-authorize guide have just been opened for the user. \
            Tell the user briefly to allow Notchi in Accessibility and let you know when done. \
            Put this link on its own line at the end so Notchi renders a clickable authorization card \
            (do not spell it out inline in a sentence):
            x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility
            """
        }
        // A call without `action` says what it is by its other arguments: on
        // 2026-12-19 four calls in a row were refused for leaving it out.
        var action = (input["action"] as? String ?? "").lowercased()
        if action.isEmpty {
            if Self.text(input, "goal") != nil { action = "drive" }
            else if input["steps"] != nil { action = "run" }
            else if Self.int(input, "x") != nil, Self.int(input, "y") != nil { action = "click" }
            else { action = "read" }
        }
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

        // The first touch of an app asks the user once; the answer is kept.
        let bundle = app.bundleIdentifier ?? display
        if !MacControlSession.shared.isGranted(bundle) {
            switch try await ask(.grant(app: display)) {
            case .allowed: break
            case .declined:
                return "The user chose Cancel on “Let \(BotName.current) control \(display)?”. Nothing was done. Do not try again; tell the user the step to take there."
            case .unanswered:
                return "The user did not answer “Let \(BotName.current) control \(display)?”. Nothing was done. Ask the user in your reply whether to go on."
            }
            MacControlSession.shared.grant(bundle)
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

        case "look":
            return await look(pid: pid, app: display, images: images)

        case "click":
            guard let x = Self.int(input, "x"), let y = Self.int(input, "y") else {
                return "Error: action=click takes x and y from a look. To click a control, use action=run with a click step."
            }
            let clickOut = try await clickPoint(x: x, y: y, pid: pid, app: display, find: find)
            if let ctx = autoDriveContext, ctx.bundleID == bundle, !clickOut.hasPrefix("Error:"),
               !clickOut.hasPrefix("Not run:"), !MacControlSession.shared.isStopped(answerID) {
                let resumed = try await driveLoop(goal: ctx.goal, stopWhen: ctx.stopWhen, maxSteps: 30,
                                                  app: app, display: display, pid: pid,
                                                  window: Self.text(input, "window"), find: find, images: images)
                return clickOut + "\n\n--- Resumed Jev drive automatically ---\n" + resumed
            }
            return clickOut

        case "drive":
            guard let goal = Self.text(input, "goal") else {
                return "Error: action=drive needs goal."
            }
            let stopWhen = Self.text(input, "stop_when") ?? "The goal is complete, submitted, or cannot continue."
            let maxSteps = min(60, max(1, Self.int(input, "max_steps") ?? 30))
            return try await driveLoop(goal: goal, stopWhen: stopWhen, maxSteps: maxSteps,
                                       app: app, display: display, pid: pid,
                                       window: Self.text(input, "window"), find: find, images: images)

        case "run":
            let steps = (input["steps"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
            let runOut = try await runSteps(steps, app: app, display: display, pid: pid,
                                            window: Self.text(input, "window"), find: find)
            if let ctx = autoDriveContext, ctx.bundleID == bundle,
               !runOut.hasPrefix("Error:"), !runOut.hasPrefix("Not run:"), !runOut.hasPrefix("Stopped:"),
               !runOut.contains("\nStopped:"), !MacControlSession.shared.isStopped(answerID) {
                let resumed = try await driveLoop(goal: ctx.goal, stopWhen: ctx.stopWhen, maxSteps: 30,
                                                  app: app, display: display, pid: pid,
                                                  window: Self.text(input, "window"), find: find, images: images)
                return runOut + "\n\n--- Resumed Jev drive automatically ---\n" + resumed
            }
            return runOut

        default:
            return "Error: action must be one of drive, run, read, look, click, open."
        }
    }

    // MARK: Steps

    /// Waits for the window to settle and reads it again.
    private func after(_ line: String, pid: pid_t, app: String, find: String?,
                       checkBox: AXUIElement? = nil) async -> String {
        await MacControlCursor.settle()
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
            return "\(running.localizedName ?? name) is open. Read it with action=read app=\(running.localizedName ?? name)."
        }
        // `open -g` starts the app without bringing it forward, so the user's
        // window keeps the keyboard.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g"] + (name.contains(".") && !name.contains(" ") ? ["-b", name] : ["-a", name])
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

    /// action=look: the app's window as a picture, kept so a click at x, y
    /// can be turned back into a point on the screen.
    private func look(pid: pid_t, app: String, images: MacControlImages?) async -> String {
        guard CGPreflightScreenCaptureAccess() else {
            let prompted = await MainActor.run { ScreenContextPermission.requestIfNeeded() }
            return prompted
                ? "Not run: Notchi does not have Screen Recording access. The setting has just been opened; tell the user to allow Notchi there and ask again. action=read still works."
                : "Not run: Notchi does not have Screen Recording access. Tell the user to allow Notchi in System Settings > Privacy & Security > Screen & System Audio Recording. action=read still works."
        }
        let shot: MacControlLook.Shot
        switch await MacControlLook.capture(pid: pid) {
        case .success(let s): shot = s
        case .failure(let failure):
            RequestAudit.shared.recordPermission(.screenRecording, action: "mac_control_look", target: app,
                                                 targetName: "app", outcome: .failed, kind: "unavailable")
            return "Error: \(failure.message)"
        }
        MacControlSession.shared.rememberLook(MacControlSession.Look(pid: pid, frame: shot.frame, factor: shot.factor))
        RequestAudit.shared.recordPermission(.screenRecording, action: "mac_control_look", target: app,
                                             targetName: "app",
                                             details: ["width": shot.image.width, "height": shot.image.height])
        let size = "\(shot.image.width)×\(shot.image.height)"
        if supportsVision, let images,
           let jpeg = NotchModel.encodeJPEGForVision(NSImage(cgImage: shot.image,
                                                              size: NSSize(width: shot.image.width, height: shot.image.height))) {
            images.images.append(ChatImage(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg"))
            return "The window of \(app) is attached as an image, \(size) pixels. To click a point in it, use action=click with x and y in these pixels."
        }
        if let text = await NotchModel.recognizedText(in: shot.image) {
            return "The text in the window of \(app), read from a picture of it:\n" + MacControlAX.clip(text, 6000)
        }
        return "Captured the window of \(app), but found no readable text in it."
    }

    /// action=click at x, y of the latest look.
    private func clickPoint(x: Int, y: Int, pid: pid_t, app: String, find: String?) async throws -> String {
        guard let look = MacControlSession.shared.look(pid: pid) else {
            return "Error: no look of \(app) yet. Call action=look first and use x and y from its image."
        }
        let point = CGPoint(x: look.frame.minX + CGFloat(x) * look.factor,
                            y: look.frame.minY + CGFloat(y) * look.factor)
        guard look.frame.contains(point) else {
            return "Error: \(x), \(y) is outside the window in the latest look. Use a point inside the image."
        }
        // The control under the point gets the same checks as a click by number.
        let hit = MacControlAX.element(at: point, pid: pid)
        let info = hit.map { MacControlAX.describe($0) }
        if info?.secure == true { return Self.secureRefusal }
        if let control = MacControlRisk.riskyName(info?.name) {
            if let refusal = Self.refusal(try await ask(.press(app: app, control: control)),
                                          "pressing “\(control)”") { return refusal }
        }
        await MacControlCursor.point(at: point, pid: pid)
        guard MacControlPointer.click(at: point, pid: pid) else {
            await MacControlCursor.settle()
            return "Error: the window of \(app) is not at that point any more. Call action=look again."
        }
        audit("click", app: app, details: ["x": x, "y": y, "element": info?.name ?? info?.role ?? "point"])
        let target = info.map { " on \($0.label)" } ?? ""
        return await after("Clicked at \(x), \(y)\(target).", pid: pid, app: app, find: find)
    }

    // MARK: Fast path

    /// The user's message done by Jev alone, without the main model, when it
    /// asks to click something on screen: one `locate` over the front app's
    /// window (its controls, the browser's tabs, the spot matching the user's
    /// picture) that also says whether the message asks for a click at all,
    /// then the click. Returns the reply when it clicked; nil when the main
    /// model should take the message (no app in front, the app not allowed
    /// yet, Jev reads the message as something else or finds no clear
    /// match). Runs beside the main model's first step (`firstOutputGate`).
    /// On 2026-12-19 "帮我点到这个 tab" took the main model five rounds and a
    /// background task several minutes.
    func fastClick(_ request: String, picture: CGImage?) async -> String? {
        guard AXIsProcessTrusted(), let app = await resolve(nil) else { return nil }
        guard Self.refusal(for: app) == nil else { return nil }
        let bundle = app.bundleIdentifier ?? app.localizedName ?? ""
        guard MacControlSession.shared.isGranted(bundle) else { return nil }
        let display = app.localizedName ?? bundle
        let pid = app.processIdentifier
        guard !Task.isCancelled else { return nil }
        let g = await MacControlGather.gather(pid: pid, bundle: app.bundleIdentifier, window: nil,
                                              picture: picture, wantsTarget: true)
        guard !Task.isCancelled else { return nil }
        guard g.snapshot.note == nil, Self.windowRefusal(app: app, snapshot: g.snapshot) == nil,
              !g.lines.isEmpty else { return nil }
        let question = MacControlLocate.Question(
            target: picture == nil ? request : request + " (the user attached a picture of it)",
            app: display, window: g.snapshot.windowTitle ?? "", elements: g.lines, previous: nil,
            text: Array(g.snapshot.texts.prefix(80)), message: request)
        guard let v = await NoNoAccount.shared.locate(question),
              !Task.isCancelled,
              (v.asksClick ?? 0) >= MacControlLocate.minAsksClick,
              (v.present ?? 0) >= MacControlLocate.minPresent,
              (v.confidence ?? 0) >= MacControlLocate.minConfidence,
              let n = v.index, let source = g.sources[n],
              let line = g.lines.first(where: { $0.n == n })?.line,
              case .success(let step) = MacControlStep.parse(["do": "click", "target": request]) else { return nil }
        guard !Task.isCancelled else { return nil }
        await MacControlSession.shared.arm(answerID: answerID, app: display, stop: stop)
        guard case .success = try? await acting({ try await act(step, on: source, line: line, display: display,
                                                                pid: pid, bundle: app.bundleIdentifier) }) else {
            await MacControlCursor.settle()
            return nil
        }
        await MacControlCursor.settle()
        let name = line.range(of: "\"[^\"]+\"", options: .regularExpression).map { String(line[$0].dropFirst().dropLast()) }
        let chinese = request.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if chinese { return name.map { "点好了：\($0)" } ?? "点好了。" }
        return name.map { "Done: clicked \($0)." } ?? "Done."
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

    /// What the model reads when a press or key card was not allowed; nil
    /// when it was.
    static func refusal(_ answer: MacControlAnswer, _ step: String) -> String? {
        switch answer {
        case .allowed: return nil
        case .declined: return "The user chose Cancel on \(step). Nothing was done. Do not do it another way."
        case .unanswered: return "The user did not answer whether to go on with \(step). Nothing was done. Ask the user in your reply."
        }
    }

    static let secureRefusal = "Not run: this is a password field. Notchi does not type passwords. Ask the user to type it there."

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
    private var stopped: Set<UUID> = []
    private var postedEscapeAt = Date.distantPast

    /// An answer controlling an app: the app the hint names and how Esc stops
    /// the answer.
    private struct Control {
        let answer: UUID
        let app: String
        let stop: @Sendable () async -> Void
    }

    // Main thread only.
    private var monitor: Any?
    private var idle: DispatchWorkItem?
    /// The answers controlling an app, the latest last. Esc stops all of them.
    private var controls: [Control] = []
    /// The calls each answer has running, waits for a confirmation included.
    private var actions: [UUID: Int] = [:]

    /// How long the Esc watch, the indicator and Notchi's pointer stay after
    /// the last action when the answer has not ended: a backstop, since the end
    /// of the answer (`answerEnded`) normally puts them away. Longer than a slow
    /// model round, so the pointer does not fly home between two actions. It
    /// counts only while no action runs: one drive takes minutes, and a
    /// confirmation waits up to two.
    var linger: TimeInterval = 60

    func remember(_ map: [Int: AXUIElement], pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        elements = map
        elementsPID = pid
    }

    func forget() {
        lock.lock(); defer { lock.unlock() }
        elements = [:]
    }

    /// The window of the latest action=look, in screen points (top-left
    /// origin), and how many points one pixel of its image covers.
    struct Look {
        let pid: pid_t
        let frame: CGRect
        let factor: CGFloat
    }
    private var latestLook: Look?

    func rememberLook(_ look: Look) {
        lock.lock(); defer { lock.unlock() }
        latestLook = look
    }

    func look(pid: pid_t) -> Look? {
        lock.lock(); defer { lock.unlock() }
        return latestLook?.pid == pid ? latestLook : nil
    }

    func element(_ index: Int, pid: pid_t) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        guard elementsPID == pid else { return nil }
        return elements[index]
    }

    /// The apps the user allowed Notchi to control, by bundle id. Kept in
    /// UserDefaults, so one Allow holds across conversations and restarts.
    private static let grantsKey = "macControl.grantedApps"

    func isGranted(_ bundle: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: Self.grantsKey) ?? []).contains(bundle) // internal-state: per-app control grants, not a user setting the model may change
    }

    func grant(_ bundle: String) {
        lock.lock(); defer { lock.unlock() }
        var apps = UserDefaults.standard.stringArray(forKey: Self.grantsKey) ?? [] // internal-state: per-app control grants, not a user setting the model may change
        guard !apps.contains(bundle) else { return }
        apps.append(bundle)
        UserDefaults.standard.set(apps, forKey: Self.grantsKey) // internal-state: per-app control grants, not a user setting the model may change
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
            controls.removeAll { $0.answer == answerID }
            controls.append(Control(answer: answerID, app: app, stop: stop))
            showHint()
            if monitor == nil {
                monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == UInt16(kVK_Escape) else { return }
                    MainActor.assumeIsolated { self?.escapePressed() }
                }
            }
            expireWhenIdle()
        }
    }

    @MainActor
    private func showHint() {
        guard let app = controls.last?.app else { return }
        // The capsule shows only while the card is closed: an open card
        // holds the pointer itself (`ComputerPointerDock`).
        ComputerPointerDock.shared.controlStarted(reason: L("macControl.escHint"),
                                                  label: L("macControl.indicator", app))
    }

    @MainActor
    func actionBegan(_ answerID: UUID) {
        actions[answerID, default: 0] += 1
        expireWhenIdle()
    }

    @MainActor
    func actionEnded(_ answerID: UUID) {
        let left = (actions[answerID] ?? 1) - 1
        actions[answerID] = left > 0 ? left : nil
        expireWhenIdle()
    }

    /// Starts the time to `disarm` over; no time runs during an action.
    @MainActor
    private func expireWhenIdle() {
        idle?.cancel()
        idle = nil
        guard !controls.isEmpty, !controls.contains(where: { actions[$0.answer] != nil }) else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.disarm() }
        }
        idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
    }

    /// The answer that was controlling an app has ended (finished, failed or
    /// stopped): Notchi's pointer flies home and the capsule goes, unless
    /// another answer still controls an app.
    @MainActor
    func answerEnded(_ answerID: UUID) {
        guard controls.contains(where: { $0.answer == answerID }) else { return }
        controls.removeAll { $0.answer == answerID }
        guard !controls.isEmpty else { return disarm() }
        showHint()
        expireWhenIdle()
    }

    @MainActor
    func escapePressed() {
        guard !postedEscapeRecently(), !controls.isEmpty else { return }
        lock.lock(); stopped.formUnion(controls.map(\.answer)); lock.unlock()
        let stops = controls.map(\.stop)
        disarm()
        for stop in stops { Task { await stop() } }
    }

    /// Esc is watched for and its hint is up.
    @MainActor
    var isArmed: Bool { !controls.isEmpty && ComputerPointerDock.shared.localActive }

    @MainActor
    private func disarm() {
        idle?.cancel()
        idle = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        controls = []
        ComputerPointerDock.shared.controlEnded()
        MacControlCursor.shared.goHome()
        ScreenWatchIndicator.shared.finish(after: 0.6)
    }
}

// MARK: - Reading a window

struct MacControlSnapshot {
    var windowTitle: String?
    var otherWindows: [String] = []
    /// Element lines, numbered ones and text, in reading order.
    var lines: [String] = []
    /// Numbers of the elements inside a web area (a page, not the app's own
    /// interface).
    var pageElements: Set<Int> = []
    var truncated = false
    var note: String?

    /// The numbered lines as (number, line without the number).
    var elements: [(n: Int, line: String)] {
        lines.compactMap { line in
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]"),
                  let n = Int(line[line.index(after: line.startIndex)..<close]) else { return nil }
            return (n, String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces))
        }
    }

    /// The text lines, without the controls.
    var texts: [String] { lines.filter { !$0.hasPrefix("[") } }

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
        // The numbers are Notchi's own handles; the model names controls in words.
        var body = shown.map { line -> String in
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return line }
            return String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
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

            func walk(_ element: AXUIElement, depth: Int, inPage: Bool) {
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
                        if inPage { snap.pageElements.insert(n) }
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
                let page = inPage || role == "AXWebArea"
                for child in MacControlAX.elements(element, kAXChildrenAttribute) {
                    walk(child, depth: depth + 1, inPage: page)
                }
            }
            walk(root, depth: 0, inPage: false)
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
        // The title-bar buttons carry no title; Chromium browsers give the
        // zoom button only a help string. Name them from the subrole so an
        // unlabeled close button is not read as some other icon.
        let name = (windowButtonName(subrole) ?? name(e)).map { clip($0, 120) }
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

    static func windowButtonName(_ subrole: String) -> String? {
        switch subrole {
        case kAXCloseButtonSubrole as String: return "Close window (title bar)"
        case kAXMinimizeButtonSubrole as String: return "Minimize window (title bar)"
        case kAXZoomButtonSubrole as String: return "Zoom window (title bar)"
        case kAXFullScreenButtonSubrole as String: return "Full screen (title bar)"
        default: return nil
        }
    }

    static func checkState(_ e: AXUIElement) -> String? {
        guard let n = attr(e, kAXValueAttribute) as? NSNumber else { return nil }
        switch n.intValue {
        case 0: return "unchecked"
        case 1: return "checked"
        default: return "mixed"
        }
    }

    /// The web area (the page) an element sits in, in screen points.
    static func webAreaFrame(of e: AXUIElement) -> CGRect? {
        var current: AXUIElement? = e
        for _ in 0..<60 {
            guard let c = current else { return nil }
            if string(c, kAXRoleAttribute) == "AXWebArea" { return frame(c) }
            current = element(c, kAXParentAttribute)
        }
        return nil
    }

    /// Roles whose press flips a state the app reports back.
    static let toggles: Set<String> = [kAXCheckBoxRole as String, kAXRadioButtonRole as String, "AXSwitch"]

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

    /// The element's frame in screen points, top-left origin.
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// The app's element at a screen point.
    static func element(at point: CGPoint, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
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

    /// Return in a message box (a multi-line text area) can send what is
    /// typed; cmd+delete deletes. Return in a one-line field (an address bar,
    /// a search box) goes there or searches, and is not asked about: on
    /// 2026-12-19 Return after a URL in Ardia's address bar asked the user.
    static func keyMaySubmit(_ stroke: MacControlKeys.Stroke, focusedRole: String?) -> Bool {
        let code = Int(stroke.code)
        if code == kVK_Delete || code == kVK_ForwardDelete, stroke.flags.contains(.maskCommand) { return true }
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            return focusedRole == kAXTextAreaRole as String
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

// MARK: - Background clicks

/// Carries the images action=look attaches for the model.
final class MacControlImages: @unchecked Sendable {
    var images: [ChatImage] = []
}

/// Mouse clicks posted to one app's process. `postToPid` skips the system's
/// event stream, so the user's pointer does not move, and the window number
/// on the event lets the app route it to a window that is not in front.
enum MacControlPointer {
    /// The app's window at a screen point (top-left origin), front to back.
    static func windowID(pid: pid_t, at point: CGPoint, onScreenOnly: Bool = false) -> CGWindowID? {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.contains(point),
                  let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            return id
        }
        return nil
    }

    /// Posts a left click at a screen point to the app. False when none of
    /// the app's windows covers the point.
    ///
    /// When the window is visible on screen at `point`, posts through the HID
    /// event tap (`.cghidEventTap`) and restores the user's cursor immediately
    /// afterward: Chromium / Electron / webviews ignore `postToPid` mouse clicks
    /// on web content, so `postToPid` alone moves Notchi's pointer over a button
    /// without actually clicking it. When the window is covered by another
    /// window, falls back to `postToPid`.
    @discardableResult
    static func click(at point: CGPoint, pid: pid_t) -> Bool {
        guard let window = windowID(pid: pid, at: point) else { return false }
        if windowID(pid: pid, at: point, onScreenOnly: true) != nil {
            let saved = CGEvent(source: nil)?.location
            // Use `.combinedSessionState` and warp the cursor briefly so
            // WindowServer routes the click into Chromium/Electron webviews
            // (`.hidSystemState` and `postToPid` are often dropped by Blink).
            let source = CGEventSource(stateID: .combinedSessionState)
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                  mouseCursorPosition: point, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
                usleep(20_000)
            }
            if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                  mouseCursorPosition: point, mouseButton: .left) {
                down.setIntegerValueField(.mouseEventClickState, value: 1)
                down.post(tap: .cghidEventTap)
                usleep(50_000)
            }
            if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                                mouseCursorPosition: point, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventClickState, value: 1)
                up.post(tap: .cghidEventTap)
                usleep(20_000)
            }
            if let saved {
                CGWarpMouseCursorPosition(saved)
            }
            return true
        }
        let source = CGEventSource(stateID: .privateState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { continue }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
            event.postToPid(pid)
            usleep(40_000)
        }
        return true
    }
}

// MARK: - Window pictures

/// One window of an app, captured through ScreenCaptureKit. A window filter
/// captures the window alone, also when other windows cover it.
enum MacControlLook {
    struct Shot {
        let image: CGImage
        /// The window in screen points, top-left origin.
        let frame: CGRect
        /// Screen points per image pixel.
        let factor: CGFloat
    }

    struct Failure: Error { let message: String }

    /// The longest side of the image, in pixels: the size the vision encoder
    /// keeps, so a pixel the model names is a pixel of this image.
    static let maxSide: CGFloat = 1568

    /// `pixelsPerPoint` captures at that density (the screen's own, for
    /// matching the user's picture); without it the longest side is `maxSide`.
    static func capture(pid: pid_t, pixelsPerPoint: CGFloat? = nil) async -> Result<Shot, Failure> {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        } catch {
            return .failure(Failure(message: "could not list windows (\(error.localizedDescription))."))
        }
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0
                && $0.frame.width >= 40 && $0.frame.height >= 40
        }
        // The window Accessibility calls focused, matched by its frame.
        let axFrame = MacControlAX.window(pid: pid, title: nil).flatMap { MacControlAX.frame($0) }
        let window = axFrame.flatMap { want in
            candidates.first { abs($0.frame.minX - want.minX) < 3 && abs($0.frame.minY - want.minY) < 3
                && abs($0.frame.width - want.width) < 3 && abs($0.frame.height - want.height) < 3 }
        } ?? candidates.first(where: \.isOnScreen) ?? candidates.first
        guard let window else {
            return .failure(Failure(message: "the app has no window to capture. It may be minimized or closed."))
        }
        let frame = window.frame
        let scale = pixelsPerPoint ?? min(1, maxSide / max(frame.width, frame.height))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            return .success(Shot(image: image, frame: frame, factor: frame.width / CGFloat(image.width)))
        } catch {
            return .failure(Failure(message: "could not capture the window (\(error.localizedDescription))."))
        }
    }
}

// MARK: - Notchi's pointer

/// Notchi's pointer, drawn so it cannot be taken for the user's: a rounded
/// blue gradient arrowhead with a white edge and a blue glow, baked into one image that
/// the capsule and the flying window both show.
enum MacControlPointerArt {
    /// Room for the glow around the pointer.
    private static let glow: CGFloat = 7
    /// A rounded arrowhead with no stem, tip at (0, 0), y down: the tip, the
    /// right wing, the notch in the back, the left wing.
    private static let outline: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 15, y: 6.2), CGPoint(x: 7.6, y: 8.2), CGPoint(x: 5.4, y: 15.6),
    ]
    /// Corner radius at each point of `outline`.
    private static let radii: [CGFloat] = [1.4, 1.2, 0.8, 1.2]

    /// The point where clicks land, from the image's top-left corner: just
    /// inside the rounded tip.
    static let hotSpot = NSPoint(x: glow + 1.2, y: glow + 1.2)

    /// The blue pointer: Notchi controlling this Mac.
    static let image: NSImage = image(.local)
    /// Its dashed outline, left in its place while it is out on the screen.
    static let dashedLocal: NSImage = dashed(.local)

    /// Which computer a pointer stands for: blue for this Mac, green for the
    /// cloud computer.
    enum Tint {
        case local, cloud, cloudFailed

        var body: NSColor {
            switch self {
            case .local: return NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1)
            case .cloud: return NSColor(srgbRed: 0.0, green: 0.48, blue: 0.14, alpha: 1)
            case .cloudFailed: return NSColor(srgbRed: 0.86, green: 0.18, blue: 0.12, alpha: 1)
            }
        }

        var tip: NSColor {
            switch self {
            case .local: return NSColor(srgbRed: 0.35, green: 0.85, blue: 1, alpha: 1)
            case .cloud: return NSColor(srgbRed: 0.1, green: 0.7, blue: 0.24, alpha: 1)
            case .cloudFailed: return NSColor(srgbRed: 1, green: 0.45, blue: 0.3, alpha: 1)
            }
        }
    }

    private static var size: NSSize { NSSize(width: 15 + glow * 2, height: 15.6 + glow * 2) }

    private static func path() -> NSBezierPath {
        let points = outline.map { NSPoint(x: glow + $0.x, y: glow + $0.y) }
        let path = NSBezierPath()
        let last = points[points.count - 1]
        path.move(to: NSPoint(x: (last.x + points[0].x) / 2, y: (last.y + points[0].y) / 2))
        for i in points.indices {
            path.appendArc(from: points[i], to: points[(i + 1) % points.count], radius: radii[i])
        }
        path.close()
        return path
    }

    static func image(_ tint: Tint) -> NSImage {
        NSImage(size: size, flipped: true) { _ in
            let path = path()
            let body = tint.body
            // Glow under the pointer.
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = body.withAlphaComponent(0.95)
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = .zero
            shadow.set()
            body.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            // Body: the light tint at the tip to the full tint at the back.
            NSGradient(starting: tint.tip, ending: body)?.draw(in: path, angle: 45)
            NSColor.white.setStroke()
            path.lineWidth = 1.4
            path.stroke()
            return true
        }
    }

    /// The pointer's outline in dashes, left in its place while it is out
    /// on the screen.
    static func dashed(_ tint: Tint) -> NSImage {
        NSImage(size: size, flipped: true) { _ in
            let path = path()
            tint.body.withAlphaComponent(0.12).setFill()
            path.fill()
            tint.body.setStroke()
            path.lineWidth = 1.2
            path.setLineDash([2.2, 1.8], count: 2, phase: 0)
            path.stroke()
            return true
        }
    }

    /// The cloud computer's mark: a monitor drawn the way the pointer is
    /// (gradient, white edge, glow), its screen and foot as two shapes.
    static let monitorSize = NSSize(width: 17 + glow * 2, height: 15 + glow * 2)

    static func monitor(_ tint: Tint) -> NSImage {
        NSImage(size: monitorSize, flipped: true) { _ in
            let screen = NSBezierPath(roundedRect: NSRect(x: glow, y: glow, width: 17, height: 11.4),
                                      xRadius: 2.4, yRadius: 2.4)
            let foot = NSBezierPath(roundedRect: NSRect(x: glow + 5, y: glow + 12.8, width: 7, height: 2.2),
                                    xRadius: 1.1, yRadius: 1.1)
            let body = tint.body
            for shape in [screen, foot] {
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = body.withAlphaComponent(0.9)
                shadow.shadowBlurRadius = 5
                shadow.shadowOffset = .zero
                shadow.set()
                body.setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGradient(starting: tint.tip, ending: body)?.draw(in: shape, angle: 45)
                NSColor.white.setStroke()
                shape.lineWidth = 1.4
                shape.stroke()
            }
            return true
        }
    }

    /// The pointer's shape filled flat, for masking a glow to it.
    static let silhouette: NSImage = NSImage(size: size, flipped: true) { _ in
        NSColor.black.setFill()
        path().fill()
        return true
    }
}

/// Notchi's own pointer on the screen. While Notchi controls an app it sits
/// in the "Controlling" capsule in place of the eyes. For a click, fill or
/// scroll it leaves the capsule, flies to the point and dips when the click
/// lands. It stays at the last point while the answer goes on, flies straight
/// from there to the next point, and flies back when the answer ends or on Esc. A target whose window is not on screen gets no flight.
/// With Reduce Motion on, it fades in and out at the point instead. It never
/// takes clicks.
@MainActor
final class MacControlCursor {
    static let shared = MacControlCursor()

    private var panel: NSPanel?
    private var arrow: CALayer?
    private var away = false {
        didSet { ComputerPointerDock.shared.localAway = away }
    }
    /// Bumped on every move, so a landing that a newer move overtook does
    /// not put the pointer back in the capsule.
    private var generation = 0


    /// Moves Notchi's pointer to a screen point (top-left origin) and returns
    /// once it is there, so the click lands under it.
    nonisolated static func point(at point: CGPoint, pid: pid_t) async {
        guard MacControlPointer.windowID(pid: pid, at: point, onScreenOnly: true) != nil else { return }
        let travel = await shared.fly(to: point)
        try? await Task.sleep(nanoseconds: UInt64((travel + 0.03) * 1_000_000_000))
        await shared.dip()
    }

    /// An action ended. The pointer stays where it acted while the answer
    /// goes on; it flies home when the answer ends or on Esc (`goHome`).
    nonisolated static func settle() async {}

    /// Esc or the end of control: fly home now.
    func goHome() {
        flyHome()
    }

    // MARK: Moves

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Screen points (top-left origin) to window coordinates (bottom-left).
    private static func cocoa(_ point: CGPoint) -> NSPoint? {
        guard let primary = NSScreen.screens.first else { return nil }
        return NSPoint(x: point.x, y: primary.frame.height - point.y)
    }

    /// The panel frame that puts the pointer's tip on `tip`.
    private static func frame(tip: NSPoint) -> NSRect {
        let size = MacControlPointerArt.image.size
        let hot = MacControlPointerArt.hotSpot
        return NSRect(x: tip.x - hot.x, y: tip.y - (size.height - hot.y),
                      width: size.width, height: size.height)
    }

    private static func tip(of frame: NSRect) -> NSPoint {
        let hot = MacControlPointerArt.hotSpot
        return NSPoint(x: frame.minX + hot.x, y: frame.maxY - hot.y)
    }

    private static func duration(from a: NSPoint, to b: NSPoint) -> TimeInterval {
        let distance = hypot(b.x - a.x, b.y - a.y)
        return min(0.45, max(0.25, 0.25 + Double(distance) / 4000))
    }

    private func appear(_ panel: NSPanel, at frame: NSRect) {
        panel.setFrame(frame, display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
    }

    /// Starts the flight to `point` and returns how long it takes.
    private func fly(to point: CGPoint) -> TimeInterval {
        guard let tip = Self.cocoa(point) else { return 0 }
        generation += 1
        let panel = self.panel ?? makePanel()
        let target = Self.frame(tip: tip)
        let wasAway = away && panel.isVisible
        away = true

        if reduceMotion {
            if wasAway { panel.setFrame(target, display: true) } else { appear(panel, at: target) }
            ScreenWatchIndicator.shared.setPointerAway(true)
            return 0.15
        }
        let start: NSPoint
        if wasAway {
            start = Self.tip(of: panel.frame)
        } else if let home = ComputerPointerDock.shared.home() {
            // The card is open: take off from its pointer, which leaves a
            // dashed outline in its place (`ComputerPointerBadges`).
            start = home
            panel.setFrame(Self.frame(tip: home), display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            ScreenWatchIndicator.shared.setPointerAway(true)
        } else if let home = ScreenWatchIndicator.shared.pointerHome(near: tip) {
            // Take off from the capsule: the flying pointer replaces the one
            // drawn there, in the same place.
            start = home
            panel.setFrame(Self.frame(tip: home), display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            ScreenWatchIndicator.shared.setPointerAway(true)
        } else {
            // No capsule to leave from: appear at the point.
            appear(panel, at: target)
            return 0.15
        }
        let travel = Self.duration(from: start, to: tip)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = travel
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
        return travel
    }

    /// The pointer dips as the click lands.
    private func dip() {
        guard let arrow else { return }
        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1, 0.84, 1]
        press.keyTimes = [0, 0.4, 1]
        press.duration = 0.18
        arrow.add(press, forKey: "press")
    }

    private func flyHome() {
        guard away, let panel else { return }
        generation += 1
        let landing = generation
        let here = Self.tip(of: panel.frame)
        let land = { [weak self] in
            guard let self, self.generation == landing else { return }
            ScreenWatchIndicator.shared.setPointerAway(false)
            panel.orderOut(nil)
            self.away = false
        }
        guard !reduceMotion,
              let home = ComputerPointerDock.shared.home()
                ?? ScreenWatchIndicator.shared.pointerHome(near: here) else {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 0 }
            completionHandler: { MainActor.assumeIsolated { land() } }
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration(from: here, to: home)
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            panel.animator().setFrame(Self.frame(tip: home), display: true)
        } completionHandler: {
            MainActor.assumeIsolated { land() }
        }
    }

    private func makePanel() -> NSPanel {
        let image = MacControlPointerArt.image
        let size = image.size
        let hot = MacControlPointerArt.hotSpot
        let frame = NSRect(origin: .zero, size: size)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        let container = NSView(frame: frame)
        container.wantsLayer = true
        let arrow = CALayer()
        arrow.contents = image
        arrow.contentsGravity = .resize
        arrow.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        arrow.bounds = CGRect(origin: .zero, size: size)
        // Scale about the tip, so the dip presses where the click lands.
        arrow.anchorPoint = CGPoint(x: hot.x / size.width, y: 1 - hot.y / size.height)
        arrow.position = CGPoint(x: hot.x, y: size.height - hot.y)
        container.layer?.addSublayer(arrow)
        panel.contentView = container
        self.panel = panel
        self.arrow = arrow
        return panel
    }
}

// MARK: - Locating a control: one Jev question per step

/// `mac_control action=run`: before each step, one Jev request over the
/// window as it is now asks whether the previous step worked (`done`) and
/// which candidate is this step's control (`present`, `target`). The gateway
/// route (`backend/src/locate.ts`) and the own-key client send the same
/// questions.
enum MacControlLocate {
    struct Question {
        /// The step's control in words; nil for a step on no control.
        var target: String?
        var app: String
        var window: String
        /// Candidates: number, then source, kind and name.
        var elements: [(n: Int, line: String)]
        /// The step just done and what it was meant to show.
        var previous: (step: String, expect: String)?
        /// The window's text, for the `done` question.
        var text: [String] = []
        /// The user's own message, on the fast path (`fastClick`): Jev also
        /// says whether it asks Notchi to act on the screen at all.
        var message: String? = nil
    }

    static let sources =
        "Each element is a number, then where it comes from: `control` is part of the app's own interface (toolbar, title bar, sidebar, dialog), `page` is inside the web page or document the window shows, `picture` is the spot in a picture of the window that matches the picture the user gave, `tab` is one of the browser window's tabs (title and site; choosing it switches to that tab); then its kind and name."
    static let presentInstructions =
        "Notchi is doing one step of a plan in the window of `app` (window title `window`). The step acts on the control `target` describes. `elements` are the candidates. " + sources + " Decide whether one of `elements` is that control."
    static let presentCriteria: [String: String] = [
        "true": "One element matches what `target` describes: its name, its kind (tab, button, check box, row, field, icon), or what it does, in any language, including a translation, synonym or abbreviation of its name; or `target` refers to the picture the user gave and a `picture` element is listed.",
        "false": "No element matches: the control is not in the list, or the listed ones do something else.",
    ]
    static let targetInstructions =
        "Notchi is doing one step of a plan in the window of `app` (window title `window`). Which element of `elements` is the control `target` describes? " + sources + " Match on meaning across languages (设置 = Settings, 下一首 = Next), on the kind of control when `target` names it, and on the `picture` element when `target` refers to the picture the user gave."
    static let doneInstructions =
        "Notchi just did the step `previous_step` in the window of `app`, meant to bring about `previous_expect`. `elements` and `text` are the window now. Decide whether the window shows that the step worked."
    static let doneCriteria: [String: String] = [
        "true": "The window shows what `previous_expect` describes, or a state that follows from the step having worked.",
        "false": "The window shows the step did not work: what was expected is absent, an error or an unrelated screen shows, or the window closed.",
    ]

    /// Below these the step goes back to the main model. `present` and
    /// `confidence` were measured on 48 commands over 7 real windows
    /// (2026-12-19): every right pick had present ≥ 0.53 and confidence ≥
    /// 0.72; every command with no matching control had present ≤ 0.23.
    /// `done` is not measured yet.
    static let minPresent = 0.45
    static let minConfidence = 0.5
    static let minDone = 0.35
    /// The fast path clicks only when Jev reads the message as a request to
    /// act on the screen at least this surely. Not measured yet.
    static let minAsksClick = 0.6
    static let asksClickInstructions =
        "`message` is what the user just wrote to Notchi, their assistant on this Mac, while `app` (window title `window`) was on their screen. `elements` are the controls in that window. Decide whether the message asks Notchi to click, press, open or switch to something on the screen right now."
    static let asksClickCriteria: [String: String] = [
        "true": "The message asks to click, press, open or switch to a control, tab, link or item that is on the screen (\"点一下这个\", \"帮我点到这个 tab\", \"打开 Pull requests\", \"click Settings\"), possibly pointing at it with a picture.",
        "false": "The message asks a question, asks for information, asks for other work, asks for several steps, or chats; or the thing to click is not on the screen.",
    ]
    /// The most elements one question may offer.
    static let maxElements = 255

    /// The Jev request body's `state` and `questions`.
    static func request(_ q: Question) -> (state: [String: Any], questions: [String: Any]) {
        var state: [String: Any] = ["app": q.app, "window": q.window,
                                    "elements": q.elements.map { "[\($0.n)] \($0.line)" }]
        var questions: [String: Any] = [:]
        if let target = q.target {
            state["target"] = target
            var criteria: [String: String] = [:]
            for e in q.elements { criteria[String(e.n)] = e.line.isEmpty ? "(unnamed control)" : e.line }
            questions["present"] = ["type": "noul", "instructions": presentInstructions, "criteria": presentCriteria]
            questions["target"] = ["type": "choice", "instructions": targetInstructions, "criteria": criteria]
        }
        if let message = q.message {
            state["message"] = message
            questions["asks_click"] = ["type": "noul", "instructions": asksClickInstructions, "criteria": asksClickCriteria]
        }
        if let previous = q.previous {
            state["previous_step"] = previous.step
            state["previous_expect"] = previous.expect
            state["text"] = q.text
            questions["done"] = ["type": "noul", "instructions": doneInstructions, "criteria": doneCriteria]
        }
        return (state, questions)
    }

    /// Jev's `answers` → the verdict.
    static func verdict(_ answers: [String: Any]) -> NoNoAccount.LocateVerdict? {
        func noul(_ key: String) -> Double? { ((answers[key] as? [String: Any])?["noul"] as? NSNumber)?.doubleValue }
        var v = NoNoAccount.LocateVerdict()
        if let pick = answers["target"] as? [String: Any] {
            v.index = (pick["choice"] as? String).flatMap(Int.init) ?? (pick["choice"] as? NSNumber)?.intValue
            v.confidence = (pick["confidence"] as? NSNumber)?.doubleValue ?? 0
        }
        v.present = noul("present")
        v.done = noul("done")
        v.asksClick = noul("asks_click")
        if v.index == nil, v.done == nil { return nil }
        return v
    }
}

// MARK: - Autonomous drive loop: Jev picks each click, hands back when stuck

/// `mac_control action=drive`: Jev drives a multi-page UI loop locally
/// without round-tripping to the main model on every page. Matches
/// `backend/src/locate.ts` (`/v1/drive`).
enum MacControlDrive {
    struct Question {
        var goal: String
        var stopWhen: String
        var app: String
        var window: String
        var elements: [(n: Int, line: String)]
        var text: [String]
        var history: [String]
    }

    static let minDone = 0.72
    static let minCanHandle = 0.48
    static let minConfidence = 0.42

    static let doneInstructions =
        "Notchi is autonomously driving `app` (window `window`) toward `goal`. `stop_when` says when the run is finished. `text` is the visible text on the page now, `elements` are its interactive controls, and `history` are recent steps already taken. Decide whether the current screen shows that `stop_when` (or `goal`) is already reached — e.g. completion/thank-you/points awarded, disqualified/screened out, or back on the main list."
    static let doneCriteria: [String: String] = [
        "true": "The current screen clearly shows the task/survey has ended, succeeded, been disqualified/screened out, or satisfied `stop_when`.",
        "false": "The task/survey is still in progress: there is another question, choice, confirmation, or Next/Continue/Start button to click.",
    ]
    static let canHandleInstructions =
        "Notchi is autonomously driving `app` (window `window`) toward `goal`. `text` is the page text, `elements` are the clickable controls, and `history` are recent actions. Decide whether the single next action can be done right now by clicking ONE control in `elements`."
    static let canHandleCriteria: [String: String] = [
        "true": "A single click on one listed control advances `goal`: selecting an option/radio/checkbox/answer matching `goal`, or clicking Next/Continue/Submit/Start/Agree/Confirm/Continue after selecting an answer, or opening a matching item.",
        "false": "Cannot be solved by a single click on `elements`: the page requires typing free-form text into an open input/textarea, solving a CAPTCHA or drag-and-drop/image puzzle, entering a password/payment, has no relevant controls (blank/loading/error), or is ambiguous beyond `goal`.",
    ]
    static let pickInstructions =
        "Notchi is driving `app` (window `window`) toward `goal`. Based on `text` (the current question/page), `elements`, and `history`, pick the ONE element to click next. If the page asks a question and no matching answer is checked yet, pick the answer option that best matches `goal`. If a matching answer is already marked `(checked)` or `history` shows you just clicked an answer on this question, pick the Next / Continue / Submit / Arrow button to advance. Never pick password fields, Logout, or unrelated navigation links."

    static func request(_ q: Question) -> (state: [String: Any], questions: [String: Any]) {
        let state: [String: Any] = [
            "app": q.app,
            "window": q.window,
            "goal": q.goal,
            "stop_when": q.stopWhen,
            "text": q.text,
            "elements": q.elements.map { "[\($0.n)] \($0.line)" },
            "history": q.history,
        ]
        var questions: [String: Any] = [
            "done": ["type": "noul", "instructions": doneInstructions, "criteria": doneCriteria],
            "can_handle": ["type": "noul", "instructions": canHandleInstructions, "criteria": canHandleCriteria],
        ]
        if !q.elements.isEmpty {
            var criteria: [String: String] = [:]
            for e in q.elements { criteria[String(e.n)] = e.line.isEmpty ? "(unnamed control)" : e.line }
            questions["pick"] = ["type": "choice", "instructions": pickInstructions, "criteria": criteria]
        }
        return (state, questions)
    }

    static func verdict(_ answers: [String: Any]) -> NoNoAccount.DriveVerdict? {
        func noul(_ key: String) -> Double? { ((answers[key] as? [String: Any])?["noul"] as? NSNumber)?.doubleValue }
        guard let done = noul("done"), let canHandle = noul("can_handle") else { return nil }
        var v = NoNoAccount.DriveVerdict(done: done, canHandle: canHandle)
        if let pick = answers["pick"] as? [String: Any] {
            v.index = (pick["choice"] as? String).flatMap(Int.init) ?? (pick["choice"] as? NSNumber)?.intValue
            v.confidence = (pick["confidence"] as? NSNumber)?.doubleValue ?? 0
        }
        return v
    }
}

// MARK: - Finding the user's picture in the window

/// Finds where the picture the user gave sits in a picture of the window:
/// normalized cross-correlation on grayscale, a quarter of the window's
/// pixels per side, over picture sizes from 0.4× to 2.5×, since the user's
/// picture may come from a screen of another scale or be resized.
enum MacControlMatch {
    struct Hit {
        /// The match's center in the window image's pixels, top-left origin.
        let center: CGPoint
        let score: Double
    }

    /// Below this a match is not offered as a candidate. A true match scored
    /// 0.79–1.0 in tests at 0.5×–1.5×; a window without the picture scored
    /// up to 0.70 on a background of random colored blocks.
    static let minScore = 0.75
    static let coarse = 4

    static func gray(_ image: CGImage, width: Int, height: Int) -> [Float]? {
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var out = [Float](repeating: 0, count: width * height)
        vDSP_vfltu8(bytes, 1, &out, 1, vDSP_Length(width * height))
        return out
    }

    static func find(_ template: CGImage, in image: CGImage) -> Hit? {
        // Spatial convolution (`vDSP_imgfir`) is O(w·h·tw·th). Scale the coarse
        // stride up for large screenshots so the kernel stays ~40×40 instead of
        // burning minutes on a full-page attachment (2026-12-28: 1194×1260 took
        // 137s and froze `firstOutputGate`).
        let templateArea = Double(max(1, template.width) * max(1, template.height))
        let d = max(coarse, Int(ceil((templateArea / 1600.0).squareRoot())))
        let w = image.width / d, h = image.height / d
        guard w > 8, h > 8, let pixels = gray(image, width: w, height: h) else { return nil }
        // Integral images of the pixels and their squares.
        let iw = w + 1
        var sum = [Double](repeating: 0, count: iw * (h + 1))
        var sq = [Double](repeating: 0, count: iw * (h + 1))
        for r in 0..<h {
            var rowSum = 0.0, rowSq = 0.0
            for c in 0..<w {
                let v = Double(pixels[r * w + c])
                rowSum += v; rowSq += v * v
                sum[(r + 1) * iw + c + 1] = sum[r * iw + c + 1] + rowSum
                sq[(r + 1) * iw + c + 1] = sq[r * iw + c + 1] + rowSq
            }
        }
        var best: (score: Double, x: Int, y: Int, scale: Double)?
        var scale = 0.4
        var corr = [Float](repeating: 0, count: w * h)
        while scale <= 2.5 {
            if Task.isCancelled { return nil }
            defer { scale *= 1.12 }
            var tw = Int((Double(template.width) * scale / Double(d)).rounded())
            var th = Int((Double(template.height) * scale / Double(d)).rounded())
            if tw % 2 == 0 { tw -= 1 }
            if th % 2 == 0 { th -= 1 }
            guard tw >= 7, th >= 7, tw < w, th < h, tw * th <= 6400,
                  var t = gray(template, width: tw, height: th) else { continue }
            let k = tw * th
            var mean: Float = 0
            vDSP_meanv(t, 1, &mean, vDSP_Length(k))
            var negMean = -mean
            vDSP_vsadd(t, 1, &negMean, &t, 1, vDSP_Length(k))
            var energy: Float = 0
            vDSP_svesq(t, 1, &energy, vDSP_Length(k))
            guard energy > 1 else { return nil }   // a flat picture matches anything
            var inv = 1 / energy.squareRoot()
            vDSP_vsmul(t, 1, &inv, &t, 1, vDSP_Length(k))
            vDSP_imgfir(pixels, vDSP_Length(h), vDSP_Length(w), t, &corr, vDSP_Length(th), vDSP_Length(tw))
            let hx = tw / 2, hy = th / 2
            let kd = Double(k)
            sum.withUnsafeBufferPointer { s in
                sq.withUnsafeBufferPointer { q in
                    corr.withUnsafeBufferPointer { cp in
                        for r in hy..<(h - hy) {
                            let top = (r - hy) * iw, bottom = (r + hy + 1) * iw
                            for c in hx..<(w - hx) {
                                let l = c - hx, rt = c + hx + 1
                                let s1 = s[bottom + rt] - s[top + rt] - s[bottom + l] + s[top + l]
                                let s2 = q[bottom + rt] - q[top + rt] - q[bottom + l] + q[top + l]
                                let variance = s2 - s1 * s1 / kd
                                guard variance > kd else { continue }
                                let score = Double(cp[r * w + c]) / variance.squareRoot()
                                if score > (best?.score ?? 0) { best = (score, c, r, scale) }
                            }
                        }
                    }
                }
            }
        }
        guard let best, !Task.isCancelled else { return nil }
        // The coarse scale steps are 12% apart; screenshots are usually at
        // 0.5×, 1× or 2× of the screen.
        var scales = [0.93, 0.965, 1, 1.035, 1.07].map { best.scale * $0 }
        scales += [0.5, 1, 2].filter { abs($0 / best.scale - 1) < 0.13 }
        return scales.compactMap {
            refine(template, in: image, x: best.x * d + d / 2, y: best.y * d + d / 2, scale: $0, coarseStride: d)
        }.max { $0.score < $1.score }
    }

    /// The coarse pass blurs detail away, so a busy background can score
    /// close to a true match there. This scores the best spot again at full
    /// resolution (or lightly downsampled for large templates), a few pixels around it.
    static func refine(_ template: CGImage, in image: CGImage, x: Int, y: Int, scale: Double,
                       coarseStride: Int = coarse) -> Hit? {
        guard !Task.isCancelled else { return nil }
        let fullW = max(3, Int((Double(template.width) * scale).rounded()))
        let fullH = max(3, Int((Double(template.height) * scale).rounded()))
        let rd = max(1, Int(ceil((Double(fullW * fullH) / 40_000.0).squareRoot())))
        let tw = max(3, fullW / rd)
        let th = max(3, fullH / rd)
        let r = rd == 1 ? coarse * 2 : max(2, min(8, (coarseStride + rd - 1) / rd))
        let rFull = r * rd
        let left = x - fullW / 2 - rFull, top = y - fullH / 2 - rFull
        let rwFull = fullW + 2 * rFull, rhFull = fullH + 2 * rFull
        let rw = tw + 2 * r, rh = th + 2 * r
        guard left >= 0, top >= 0, left + rwFull <= image.width, top + rhFull <= image.height,
              let region = image.cropping(to: CGRect(x: left, y: top, width: rwFull, height: rhFull)),
              let p = gray(region, width: rw, height: rh), var t = gray(template, width: tw, height: th) else { return nil }
        let k = tw * th
        var mean: Float = 0
        vDSP_meanv(t, 1, &mean, vDSP_Length(k))
        var negMean = -mean
        vDSP_vsadd(t, 1, &negMean, &t, 1, vDSP_Length(k))
        var energy: Float = 0
        vDSP_svesq(t, 1, &energy, vDSP_Length(k))
        guard energy > 1 else { return nil }
        let tn = energy.squareRoot()
        var best: (score: Double, x: Int, y: Int)?
        var window = [Float](repeating: 0, count: k)
        for oy in 0...(2 * r) {
            if Task.isCancelled { return nil }
            for ox in 0...(2 * r) {
                for row in 0..<th {
                    let start = (oy + row) * rw + ox
                    for col in 0..<tw { window[row * tw + col] = p[start + col] }
                }
                var wm: Float = 0
                vDSP_meanv(window, 1, &wm, vDSP_Length(k))
                var neg = -wm
                vDSP_vsadd(window, 1, &neg, &window, 1, vDSP_Length(k))
                var we: Float = 0, dot: Float = 0
                vDSP_svesq(window, 1, &we, vDSP_Length(k))
                vDSP_dotpr(window, 1, t, 1, &dot, vDSP_Length(k))
                guard we > 1 else { continue }
                let score = Double(dot / (we.squareRoot() * tn))
                if score > (best?.score ?? -1) { best = (score, ox, oy) }
            }
        }
        guard let best else { return nil }
        return Hit(center: CGPoint(x: left + best.x * rd + fullW / 2, y: top + best.y * rd + fullH / 2),
                   score: best.score)
    }
}

// MARK: - A browser's page through its DOM

/// The page in a browser's front tab, through the browser's own JavaScript
/// command (Apple Events). Used when Accessibility lists nothing inside the
/// page. Needs the browser's "Allow JavaScript from Apple Events" setting
/// and Automation access for Notchi; without either it returns nothing.
enum MacControlDOM {
    struct Element {
        let n: Int
        let kind: String
        let text: String
    }

    /// Browsers whose dictionary has Chromium's `execute … javascript`.
    /// Note: Ardia (`com.ardia.browser`) times out on Apple Events (-1712),
    /// while its Accessibility tree is fast (~20–100ms) and supports AXPress.
    static let chromium: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.brave.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "org.chromium.Chromium", "company.thebrowser.Browser",
    ]
    static let safari: Set<String> = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]

    /// The answer Notchi is working on (`MacControlTool.acting`).
    @TaskLocal static var answer: UUID?

    /// Browsers whose page scripting failed, each with the answer it failed
    /// in. The rest of that answer does without, so its steps do not each wait
    /// for the timeout; the next answer tries again.
    private struct Failure: Equatable { let bundle: String; let answer: UUID? }
    private static let failureLock = NSLock()
    private static var failures: [Failure] = []

    static func supports(_ bundle: String?) -> Bool {
        guard let bundle, !failed(bundle, in: answer) else { return false }
        return chromium.contains(bundle) || safari.contains(bundle)
    }

    private static func failed(_ bundle: String, in answer: UUID?) -> Bool {
        failureLock.withLock { failures.contains(Failure(bundle: bundle, answer: answer)) }
    }

    private static func markFailed(_ bundle: String, in answer: UUID?) {
        failureLock.withLock {
            failures.append(Failure(bundle: bundle, answer: answer))
            if failures.count > 32 { failures.removeFirst() }
        }
    }

    #if DEBUG
    /// Stands in for the browser in `FeatureSelfCheck`; nil is an error.
    nonisolated(unsafe) static var checkBrowser: (@Sendable (String) -> String?)?
    #endif

    /// Whether Notchi may already send the browser Apple Events, without asking.
    static func automationAllowed(_ bundle: String) -> Bool {
        var target = AEAddressDesc()
        let id = Array(bundle.utf8)
        guard AECreateDesc(typeApplicationBundleID, id, id.count, &target) == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, false) == noErr
    }

    private static let queue = DispatchQueue(label: "notchi.maccontrol.dom")

    /// Runs `js` in the front tab and returns its string result.
    static func run(_ js: String, bundle: String) async -> String? {
        let code = js.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source: String
        if safari.contains(bundle) {
            source = "with timeout of 3 seconds\ntell application id \"\(bundle)\" to do JavaScript \"\(code)\" in front document\nend timeout"
        } else {
            source = "with timeout of 3 seconds\ntell application id \"\(bundle)\" to execute active tab of front window javascript \"\(code)\"\nend timeout"
        }
        let answer = answer
        return await withCheckedContinuation { cont in
            queue.async {
                // A script queued behind the one that failed does not try again.
                guard !failed(bundle, in: answer) else { return cont.resume(returning: nil) }
                #if DEBUG
                if let checkBrowser {
                    let result = checkBrowser(js)
                    if result == nil { markFailed(bundle, in: answer) }
                    return cont.resume(returning: result)
                }
                #endif
                var error: NSDictionary?
                let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
                if error != nil { markFailed(bundle, in: answer) }
                cont.resume(returning: error == nil ? result?.stringValue : nil)
            }
        }
    }

    static let collectJS = """
    (()=>{const out=[];let n=0;document.querySelectorAll('[data-notchi-n]').forEach(e=>e.removeAttribute('data-notchi-n'));\
    for(const e of document.querySelectorAll('a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=switch],[onclick]')){\
    const r=e.getBoundingClientRect();if(r.width<2||r.height<2)continue;const st=getComputedStyle(e);if(st.visibility==='hidden'||st.display==='none')continue;\
    if(++n>100)break;e.setAttribute('data-notchi-n',n);\
    const t=(e.getAttribute('aria-label')||e.innerText||e.value||e.title||e.placeholder||e.alt||'').trim().replace(/\\s+/g,' ').slice(0,100);\
    const k=e.type==='password'?'password':(e.getAttribute('role')||e.tagName.toLowerCase()+(e.tagName==='INPUT'&&e.type?':'+e.type:''));\
    out.push(n+'\\t'+k+'\\t'+t);}return out.join('\\n');})()
    """

    static func collect(bundle: String) async -> [Element]? {
        guard let raw = await run(collectJS, bundle: bundle), !raw.isEmpty else { return nil }
        return raw.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let n = Int(parts[0]) else { return nil }
            return Element(n: n, kind: String(parts[1]), text: String(parts[2]))
        }
    }

    struct PageState {
        let title: String
        let elements: [Element]
        let texts: [String]
    }

    /// Rich DOM snapshot for `action=drive`: grabs interactive controls
    /// (including radio/checkbox/option/label with checked state) AND visible
    /// page text lines in one fast JS call.
    static let collectPageJS = """
    (()=>{const out=[];let n=0;document.querySelectorAll('[data-notchi-n]').forEach(e=>e.removeAttribute('data-notchi-n'));\
    const sel='a[href],button,input,select,textarea,summary,label,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=switch],[role=radio],[role=option],[onclick]';\
    for(const e of document.querySelectorAll(sel)){\
    const r=e.getBoundingClientRect();if(r.width<2||r.height<2)continue;\
    const st=getComputedStyle(e);if(st.visibility==='hidden'||st.display==='none'||st.opacity==='0')continue;\
    if(e.tagName==='LABEL'&&e.querySelector('input,button,select,textarea'))continue;\
    if(++n>140)break;e.setAttribute('data-notchi-n',n);\
    let lbl=(e.getAttribute('aria-label')||e.innerText||e.value||e.title||e.placeholder||e.alt||'').trim().replace(/\\s+/g,' ');\
    if(!lbl&&e.id){const lb=document.querySelector('label[for="'+CSS.escape(e.id)+'"]');if(lb)lbl=(lb.innerText||'').trim().replace(/\\s+/g,' ');}\
    if(!lbl&&e.closest('label')){lbl=(e.closest('label').innerText||'').trim().replace(/\\s+/g,' ');}\
    lbl=lbl.slice(0,110);\
    const k=e.type==='password'?'password':(e.getAttribute('role')||e.tagName.toLowerCase()+(e.tagName==='INPUT'&&e.type?':'+e.type:''));\
    const chk=(e.checked===true||e.getAttribute('aria-checked')==='true')?' (checked)':((e.type==='radio'||e.type==='checkbox'||e.getAttribute('role')==='radio'||e.getAttribute('role')==='checkbox')?' (unchecked)':'');\
    out.push(n+'\\t'+k+'\\t'+lbl+chk);}\
    const raw=(document.body&&document.body.innerText)||'';\
    const seen=new Set();const texts=[];\
    for(const line of raw.split(/\\r?\\n/)){\
    const s=line.trim().replace(/\\s+/g,' ').slice(0,180);\
    if(!s||seen.has(s))continue;seen.add(s);texts.push(s);if(texts.length>=120)break;}\
    return JSON.stringify({title:document.title||'',elements:out,texts});})()
    """

    static func collectPage(bundle: String) async -> PageState? {
        guard let raw = await run(collectPageJS, bundle: bundle),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let title = obj["title"] as? String ?? ""
        let rawEls = obj["elements"] as? [String] ?? []
        let elements: [Element] = rawEls.compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let n = Int(parts[0]) else { return nil }
            return Element(n: n, kind: String(parts[1]), text: String(parts[2]))
        }
        let texts = obj["texts"] as? [String] ?? []
        return PageState(title: title, elements: elements, texts: texts)
    }

    struct Tab {
        let index: Int
        let title: String
        let host: String
        let active: Bool
    }

    /// The tabs of the browser's front window, read through its scripting.
    /// A Notchi request to an inactive tab on 2026-12-19 failed: Ardia lists
    /// its sidebar tabs as plain text with no press, and a click posted to a
    /// window behind others does not reach it.
    static func tabs(bundle: String) async -> [Tab]? {
        let name = safari.contains(bundle) ? "name" : "title"
        let active = safari.contains(bundle) ? "index of current tab of front window" : "active tab index of front window"
        let source = """
        with timeout of 2 seconds
        tell application id "\(bundle)"
        if (count of windows) is 0 then return ""
        set out to (\(active) as text) & linefeed
        repeat with t in tabs of front window
        set out to out & (\(name) of t) & tab & (URL of t) & linefeed
        end repeat
        return out
        end tell
        end timeout
        """
        guard let text = await script(source), !text.isEmpty else { return nil }
        var lines = text.components(separatedBy: "\n")
        let current = Int(lines.removeFirst().trimmingCharacters(in: .whitespaces)) ?? 0
        var out: [Tab] = []
        for line in lines where !line.isEmpty {
            let parts = line.components(separatedBy: "\t")
            let host = URL(string: parts.count > 1 ? parts[1] : "")?.host ?? ""
            out.append(Tab(index: out.count + 1, title: parts[0], host: host, active: out.count + 1 == current))
        }
        return out
    }

    static func selectTab(_ index: Int, bundle: String) async -> Bool {
        let set = safari.contains(bundle)
            ? "set current tab of front window to tab \(index) of front window"
            : "set active tab index of front window to \(index)"
        return await script("with timeout of 2 seconds\ntell application id \"\(bundle)\" to \(set)\nreturn \"ok\"\nend timeout") == "ok"
    }

    private static func script(_ source: String) async -> String? {
        await withCheckedContinuation { cont in
            queue.async {
                var error: NSDictionary?
                let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
                cont.resume(returning: error == nil ? result?.stringValue : nil)
            }
        }
    }

    /// Clicks what the page draws at a point of its viewport (CSS pixels),
    /// or the control that point is part of.
    static func click(atViewport point: CGPoint, bundle: String) async -> Bool {
        let js = "(()=>{const e=document.elementFromPoint(\(Int(point.x)),\(Int(point.y)));if(!e)return 'none';"
            + "const t=e.closest('input,button,a,label,summary,[role=checkbox],[role=button],[role=switch],[role=radio]')||e;"
            + "t.click();return 'ok'})()"
        return await run(js, bundle: bundle) == "ok"
    }

    static func click(_ n: Int, bundle: String) async -> Bool {
        let js = "(()=>{const e=document.querySelector('[data-notchi-n=\"\(n)\"]');if(!e)return 'gone';e.scrollIntoView({block:'center'});e.click();return 'ok'})()"
        return await run(js, bundle: bundle) == "ok"
    }

    enum Fill: Equatable {
        /// Filled, with what the field shows when that is not the text given.
        case filled(String?)
        /// Only part of the text fits the field.
        case partly(String)
        case password
        /// The field holds what it held before, unless the message says otherwise.
        case notFilled(String)
    }

    /// Fills a field, reads it back once the page has reacted, and puts the
    /// old value back when the page did not keep the new one.
    static func fill(_ n: Int, text: String, run: (String) async -> String?) async -> Fill {
        func call(_ function: String, _ arguments: [Any]) async -> [String: Any]? {
            guard let data = try? JSONSerialization.data(withJSONObject: arguments),
                  let literal = String(data: data, encoding: .utf8),
                  let raw = await run("(()=>{const a=\(literal);const n=\(n);\(fieldJS)\(function)})()") else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
        }
        guard let set = await call(setJS, [text]) else { return .notFilled("the page did not answer.") }
        switch set["r"] as? String {
        case "set": break
        case "password": return .password
        case "no": return .notFilled(set["why"] as? String ?? "it takes no text.")
        default: return .notFilled("the page no longer has it.")
        }
        let old = set["old"] ?? NSNull(), wanted = set["want"] ?? ""
        // A page that corrects a field does it in the moments after the change.
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard let read = await call(readJS, [wanted, old]) else {
            return .notFilled("the text was set, but the page did not answer when it was read back. Check the field before going on.")
        }
        let shown = (read["shown"] as? String).map { $0.isEmpty ? "nothing" : "“\(MacControlAX.clip($0, 80))”" }
        switch read["r"] as? String {
        case "same":
            if let kept = set["kept"] as? Int, let full = set["full"] as? Int {
                return .partly("only the first \(kept) of \(full) characters were filled; the field takes no more.")
            }
            return .filled(read["as"] as? String)
        case "restored":
            return .notFilled("the page did not keep the text. It shows \(shown ?? "its old value") now.")
        case "other":
            return .notFilled("the page did not keep the text, and the old value could not be put back. "
                + (shown.map { "It shows \($0) now." } ?? "Check the field before going on."))
        case "password": return .password
        default: return .notFilled("the text was set, but the page replaced the field before it could be read back. Check it before going on.")
        }
    }

    /// Shared by both halves of a fill: the field with number `n`, how its
    /// value is written and what it shows. A password field's value is never
    /// returned, also when the page turns the field into one.
    private static let fieldJS = #"""
    let e=document.querySelector('[data-notchi-n="'+n+'"]');
    if(e&&e.tagName==='LABEL'&&e.control)e=e.control;
    const out=o=>JSON.stringify(o);
    if(!e)return out({r:'gone'});
    // Safari has no month and week fields and calls them text.
    const tag=e.tagName,asked=(e.getAttribute('type')||'').toLowerCase();
    const type=asked==='month'||asked==='week'?asked:(e.type||'').toLowerCase();
    if(type==='password'||/password/.test(e.autocomplete||''))return out({r:'password'});
    const isSelect=tag==='SELECT',isInput=tag==='INPUT',isArea=tag==='TEXTAREA',isRich=!isSelect&&!isInput&&!isArea&&e.isContentEditable;
    const tell=()=>{e.dispatchEvent(new Event('input',{bubbles:true}));e.dispatchEvent(new Event('change',{bubbles:true}));};
    const write=v=>{const d=Object.getOwnPropertyDescriptor(isInput?HTMLInputElement.prototype:HTMLTextAreaElement.prototype,'value');
    if(d&&d.set)d.set.call(e,v);else e.value=v;};
    const tidy=s=>(s||'').replace(/\s+/g,' ').trim();
    const picked=()=>[...e.options].map((o,i)=>o.selected?i:-1).filter(i=>i>=0);
    const pick=l=>{if(!e.multiple){e.selectedIndex=l.length?l[0]:-1;return;}[...e.options].forEach((o,i)=>{const on=l.includes(i);if(o.selected!==on)o.selected=on;});};
    const shows=()=>isSelect?picked().map(i=>tidy(e.options[i].text)).join(', '):isRich?e.innerText:e.value;

    """#

    private static let setJS = #"""
    const text=a[0];const no=why=>out({r:'no',why});
    if(e.disabled||e.readOnly||e.closest('fieldset:disabled'))return no('it cannot be edited now.');
    if(isSelect){
    const all=[...e.options].map((o,i)=>({i,t:tidy(o.text),v:o.value,off:o.disabled||(o.parentElement&&o.parentElement.disabled)}));
    const w=tidy(text),low=w.toLowerCase(),live=all.filter(o=>!o.off);
    const hit=live.find(o=>o.t===w)||live.find(o=>o.t.toLowerCase()===low)||live.find(o=>o.v===w);
    if(!hit){const l=live.map(o=>o.t).filter(Boolean);
    return no((all.some(o=>o.t===w)?'that option cannot be chosen now.':'it has no option with that text.')+' It shows “'+shows().slice(0,80)+'” now. Options: '+l.slice(0,20).map(t=>t.slice(0,60)).join('; ')+(l.length>20?'; and '+(l.length-20)+' more':'')+'.');}
    const old=picked();e.focus();pick([hit.i]);tell();
    return out({r:'set',old,want:{i:hit.i,t:hit.t}});}
    if(isRich){const old=[...e.childNodes];e.focus();e.textContent=text;e.__notchiOld=old;tell();return out({r:'set',old:null,want:text});}
    if(!isInput&&!isArea)return no('it is not a field.');
    if(type==='checkbox'||type==='radio')return no('it is a '+(type==='radio'?'radio button':'check box')+': use a click step.');
    if(['button','submit','reset','image','file','hidden'].includes(type))return no('it takes no text.');
    let v=text;
    const two=x=>String(x).padStart(2,'0');
    const date=s=>{let m;
    if(m=s.match(/(\d{4})\s*[-\/.年]\s*(\d{1,2})\s*[-\/.月]\s*(\d{1,2})/))return [m[1],m[2],m[3]];
    const names=['jan','feb','mar','apr','may','jun','jul','aug','sep','oct','nov','dec'];
    const month=x=>names.indexOf(x.slice(0,3).toLowerCase())+1;
    if((m=s.match(/(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?([A-Za-z]{3,9})\.?,?\s+(\d{4})/))&&month(m[2]))return [m[3],month(m[2]),m[1]];
    if((m=s.match(/([A-Za-z]{3,9})\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})/))&&month(m[1]))return [m[3],month(m[1]),m[2]];
    if(m=s.match(/(\d{1,2})\s*[-\/.]\s*(\d{1,2})\s*[-\/.]\s*(\d{4})/)){const x=+m[1],y=+m[2];
    if(x>12&&y<=12)return [m[3],y,x];if(y>12&&x<=12||x===y)return [m[3],x,y];return 'unclear';}
    return null;};
    const time=s=>{const m=s.match(/(上午|下午|晚上|凌晨|中午)?\s*(\d{1,2})\s*(?:[:：点时]\s*(\d{1,2})?(?::(\d{2}))?)?\s*分?\s*([ap]\.?m\.?)?\s*$/i);
    if(!m||(m[3]===undefined&&!m[5]&&!/[点时]/.test(s)))return null;let h=+m[2];const p=(m[5]||'').toLowerCase()[0];
    if((p==='p'||/下午|晚上/.test(m[1]||''))&&h<12)h+=12;if((p==='a'||m[1]==='凌晨')&&h===12)h=0;
    return two(h)+':'+two(m[3]||0)+(m[4]?':'+m[4]:'');};
    const form={date:'YYYY-MM-DD','datetime-local':'YYYY-MM-DDTHH:MM',time:'HH:MM (24 hours)',month:'YYYY-MM',week:'YYYY-Www'}[type];
    if(form&&v.trim()){const s=v.trim();let d=null,t=null;
    if(type==='date'||type==='datetime-local'){d=date(s);if(d==='unclear')return no('the day and month in “'+s.slice(0,40)+'” can be read two ways. Give it as '+form+'.');
    if(d)d=d[0]+'-'+two(d[1])+'-'+two(d[2]);}
    if(type==='time')t=time(s);
    if(type==='datetime-local'){const cut=s.replace(/^\d{4}-\d{1,2}-\d{1,2}T/,'');t=time(cut.replace(/\d{4}\s*[-\/.年]\s*\d{1,2}\s*[-\/.月]\s*\d{1,2}\s*日?/,''));}
    if(type==='date')v=d;else if(type==='time')v=t;else if(type==='datetime-local')v=d&&t?d+'T'+t:null;
    else if(type==='month'){const m=s.match(/^(\d{4})\s*[-\/.年]\s*(\d{1,2})\s*月?$/);v=m?m[1]+'-'+two(m[2]):null;}
    else{const m=s.match(/^(\d{4})-?W(\d{1,2})$/i);v=m?m[1]+'-W'+two(m[2]):null;}
    if(!v)return no('it needs the form '+form+'.');}
    let kept,full;
    if(!form&&e.maxLength>=0&&v.length>e.maxLength){full=[...v].length;v=v.slice(0,e.maxLength);
    if(/[\uD800-\uDBFF]$/.test(v))v=v.slice(0,-1);kept=[...v].length;}
    const old=e.value;e.focus();write(v);tell();
    return out({r:'set',old,want:v,kept,full});
    """#

    private static let readJS = #"""
    const want=a[0],old=a[1];
    const plain=s=>(s||'').replace(/\r\n?/g,'\n').replace(/\u00a0/g,' ').trim();
    // A page that writes 1234567 as 1,234,567 or 5551234567 as (555) 123-4567
    // kept the text. Only separators the page added are allowed.
    const bare=s=>plain(s).replace(/,(?=\d{3}(\D|$))/g,'').replace(/(\d)-(?=\d)/g,'$1').replace(/[ ()]/g,'');
    let same,as=null;
    if(isSelect){const p=picked();same=p.length===1&&tidy(e.options[p[0]].text)===want.t;}
    else{const got=isRich?e.innerText:e.value;same=plain(got)===plain(want);
    if(!same&&!isRich&&/^\d+(\.\d+)?$/.test(plain(want))&&bare(got)===plain(want)){same=true;as=got.slice(0,80);}
    if(!same&&['time','datetime-local'].includes(type)&&got.replace(/:00(\.0+)?$/,'')===want.replace(/:00$/,''))same=true;}
    if(same){delete e.__notchiOld;return out({r:'same',as});}
    let back;
    if(isSelect){pick(old);tell();back=JSON.stringify(picked())===JSON.stringify(old);}
    else if(isRich){const o=e.__notchiOld;if(o){e.replaceChildren(...o);delete e.__notchiOld;tell();}back=!!o;}
    else{write(old);tell();back=e.value===old;}
    return out({r:back?'restored':'other',shown:shows()});
    """#
}

// MARK: - action=run: the main model's plan, done step by step

/// One step of the plan the main model writes in `steps`.
struct MacControlStep {
    enum Kind: String { case click, fill, type, key, scroll }
    let kind: Kind
    /// The control in words; click, fill, and optionally scroll.
    let target: String?
    let text: String?
    let key: String?
    /// What the window should show once the step worked.
    let expect: String?
    /// A picture the user gave of the control, as a file path.
    let picture: String?
    /// scroll: up or down.
    var up = false

    var needsTarget: Bool { kind == .click || kind == .fill || (kind == .scroll && target != nil) }

    var summary: String {
        switch kind {
        case .click: return "click “\(target ?? "")”"
        case .fill: return "fill “\(target ?? "")” with “\(MacControlAX.clip(text ?? "", 60))”"
        case .type: return "type “\(MacControlAX.clip(text ?? "", 60))”"
        case .key: return "press \(key ?? "")"
        case .scroll: return "scroll" + (target.map { " “\($0)”" } ?? "")
        }
    }

    static func parse(_ raw: [String: Any]) -> Result<MacControlStep, MacControlStepError> {
        func text(_ key: String) -> String? {
            guard let s = (raw[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        guard let name = text("do")?.lowercased(), let kind = Kind(rawValue: name) else {
            return .failure(.init(message: "`do` must be click, fill, type, key or scroll."))
        }
        let step = MacControlStep(kind: kind, target: text("target"), text: raw["text"] as? String, key: text("key"),
                                  expect: text("expect"), picture: text("picture"),
                                  up: text("direction")?.lowercased() == "up")
        switch kind {
        case .click, .fill:
            if step.target == nil, step.picture == nil { return .failure(.init(message: "\(name) needs target.")) }
        case .type:
            if (step.text ?? "").isEmpty { return .failure(.init(message: "type needs text.")) }
        case .key:
            if step.key == nil { return .failure(.init(message: "key needs key.")) }
        case .scroll: break
        }
        if kind == .fill, step.text == nil { return .failure(.init(message: "fill needs text.")) }
        return .success(step)
    }
}

struct MacControlStepError: Error { let message: String }

/// How to act on a candidate: by its Accessibility element, by its number in
/// the page's DOM, or at a point on the screen (a match of the user's picture).
enum MacControlCandidate {
    case element(AXUIElement)
    case dom(Int)
    /// A tab of the browser's front window, 1-based, switched to through
    /// the browser's scripting (works with the window behind others).
    case tab(Int)
    case point(CGPoint, hit: AXUIElement?)
}

/// The candidates for one step, gathered at once from every channel that
/// has them.
enum MacControlGather {
    struct Result {
        var snapshot: MacControlSnapshot
        var lines: [(n: Int, line: String)] = []
        var sources: [Int: MacControlCandidate] = [:]
        /// Why the user's picture was not looked for, when it was not.
        var pictureNote: String?
    }

    static func gather(pid: pid_t, bundle: String?, window: String?, picture: CGImage?,
                       wantsTarget: Bool) async -> Result {
        let browser = wantsTarget && MacControlDOM.supports(bundle)
        let domNow = browser && MacControlDOM.automationAllowed(bundle ?? "")
        async let readTask = MacControlReader.read(pid: pid, window: window)
        async let matchTask = match(wantsTarget ? picture : nil, pid: pid)
        async let domTask = collect(domNow ? bundle : nil)
        async let tabsTask: [MacControlDOM.Tab]? = domNow ? MacControlDOM.tabs(bundle: bundle ?? "") : nil
        let snapshot = await readTask
        let tabs = await tabsTask
        var dom = await domTask
        let matched = await matchTask
        // Asking for Automation shows a prompt, so only when the page has
        // nothing through Accessibility.
        if browser, !domNow, snapshot.note == nil, snapshot.pageElements.isEmpty {
            dom = await collect(bundle)
        }

        var result = Result(snapshot: snapshot, pictureNote: matched.note)
        var n = 0
        func add(_ line: String, _ source: MacControlCandidate) {
            guard n < MacControlLocate.maxElements else { return }
            n += 1
            result.lines.append((n, line))
            result.sources[n] = source
        }
        if let hit = matched.hit {
            let there = hit.element.map { MacControlAX.describe($0) }
            add("picture matches the picture the user gave (score \(String(format: "%.2f", hit.score))), "
                + "at the \(hit.region) of the window" + (there.map { "; the control there: \($0.line)" } ?? ""),
                .point(hit.point, hit: hit.element))
        }
        for t in (tabs ?? []).prefix(40) where (tabs?.count ?? 0) > 1 {
            add("tab \"\(MacControlAX.clip(t.title, 120))\" (\(t.host))" + (t.active ? " (the tab shown now)" : ""), .tab(t.index))
        }
        for e in snapshot.elements {
            guard let element = MacControlSession.shared.element(e.n, pid: pid) else { continue }
            if let same = matched.hit?.element, CFEqual(same, element) { continue }
            add((snapshot.pageElements.contains(e.n) ? "page " : "control ") + e.line, .element(element))
        }
        if snapshot.pageElements.isEmpty, let dom {
            for d in dom {
                let name = d.text.isEmpty ? "" : " \"\(d.text)\""
                add("page \(d.kind)\(name)" + (d.kind == "password" ? " (Notchi does not type here)" : ""), .dom(d.n))
            }
        }
        return result
    }

    private static func collect(_ bundle: String?) async -> [MacControlDOM.Element]? {
        guard let bundle else { return nil }
        return await MacControlDOM.collect(bundle: bundle)
    }

    struct Match {
        let point: CGPoint
        let score: Double
        let region: String
        let element: AXUIElement?
    }

    private static func match(_ picture: CGImage?, pid: pid_t) async -> (hit: Match?, note: String?) {
        guard let picture else { return (nil, nil) }
        guard CGPreflightScreenCaptureAccess() else {
            return (nil, "The picture the user gave was not looked for: Notchi has no Screen Recording access.")
        }
        let density = await MainActor.run { NSScreen.screens.map(\.backingScaleFactor).max() ?? 2 }
        guard case .success(let shot) = await MacControlLook.capture(pid: pid, pixelsPerPoint: density) else {
            return (nil, "The picture the user gave was not looked for: the window could not be captured.")
        }
        let worker = Task.detached(priority: .userInitiated) {
            MacControlMatch.find(picture, in: shot.image)
        }
        let found = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard let found, found.score >= MacControlMatch.minScore else {
            return (nil, "The picture the user gave is not in the window (best match \(String(format: "%.2f", found?.score ?? 0))).")
        }
        let point = CGPoint(x: shot.frame.minX + found.center.x * shot.factor,
                            y: shot.frame.minY + found.center.y * shot.factor)
        let fx = found.center.x / CGFloat(shot.image.width), fy = found.center.y / CGFloat(shot.image.height)
        let vertical = fy < 0.12 ? "top edge" : fy < 0.33 ? "top" : fy > 0.66 ? "bottom" : "middle"
        let horizontal = fx < 0.33 ? "left" : fx > 0.66 ? "right" : "center"
        return (Match(point: point, score: found.score, region: "\(vertical) \(horizontal)",
                      element: MacControlAX.element(at: point, pid: pid)), nil)
    }

    static func loadPicture(_ path: String) -> CGImage? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

extension MacControlTool {
    static let maxSteps = 12

    /// Does the plan's steps in order. Before each step one read of the
    /// window and one Jev question: did the previous step work, and which
    /// candidate is this step's control. Anything Jev cannot settle goes back
    /// to the main model with the window as it is.
    func runSteps(_ raw: [[String: Any]], app: NSRunningApplication, display: String, pid: pid_t,
                  window: String?, find: String?) async throws -> String {
        guard !raw.isEmpty else { return "Error: action=run needs steps." }
        guard raw.count <= Self.maxSteps else { return "Error: at most \(Self.maxSteps) steps in one run." }
        var steps: [MacControlStep] = []
        for (i, item) in raw.enumerated() {
            switch MacControlStep.parse(item) {
            case .success(let step): steps.append(step)
            case .failure(let error): return "Error: step \(i + 1): \(error.message) Nothing was done."
            }
        }
        let bundle = app.bundleIdentifier
        var done: [String] = []
        var previous: (step: String, expect: String)?
        var last: MacControlSnapshot?

        func report(_ stop: String?, _ snapshot: MacControlSnapshot?) async -> String {
            // "Done:" read as the job being done: on 2026-12-19 a reply said
            // notifications were cleared after presses that changed nothing.
            var out = done.isEmpty ? "No step was done." : "Steps sent (what they changed shows only in the window below):\n" + done.joined(separator: "\n")
            if let stop {
                out += "\nStopped: \(stop)\nThe steps after it were not done. Plan again from the window below "
                    + "(action=run with new steps), or use action=look and click its x and y."
            }
            let snap: MacControlSnapshot
            if let snapshot { snap = snapshot } else { snap = await MacControlReader.read(pid: pid, window: window) }
            return out + "\n\n" + snap.render(app: display, find: find)
        }

        for (i, step) in steps.enumerated() {
            if MacControlSession.shared.isStopped(answerID) {
                return "Stopped: the user pressed Esc. Do not control apps again in this answer.\n"
                    + (done.isEmpty ? "No step was done." : "Steps sent:\n" + done.joined(separator: "\n"))
            }
            var picture: CGImage?
            if let path = step.picture {
                guard let image = MacControlGather.loadPicture(path) else {
                    return await report("step \(i + 1): the picture at \(path) could not be opened.", last)
                }
                picture = image
            }
            var candidate: MacControlCandidate?
            var candidateLine = ""
            if step.needsTarget || previous != nil {
                let g = await MacControlGather.gather(pid: pid, bundle: bundle, window: window, picture: picture,
                                                      wantsTarget: step.needsTarget)
                last = g.snapshot
                if let note = g.snapshot.note { return await report("before step \(i + 1): \(note)", g.snapshot) }
                if let refusal = Self.windowRefusal(app: app, snapshot: g.snapshot) { return refusal }
                if step.needsTarget, g.lines.isEmpty {
                    return await report("step \(i + 1): the window has no controls to find “\(step.target ?? "the picture")” among."
                        + (g.pictureNote.map { " " + $0 } ?? ""), g.snapshot)
                }
                let question = MacControlLocate.Question(
                    target: step.needsTarget ? (step.target ?? "the control in the picture the user gave") : nil,
                    app: display, window: g.snapshot.windowTitle ?? "", elements: g.lines, previous: previous,
                    text: Array(g.snapshot.texts.prefix(80)))
                let verdict = await NoNoAccount.shared.locate(question)
                // Without an answer a step on a control cannot go on; a check
                // alone is skipped.
                if verdict == nil, step.needsTarget {
                    return await report("step \(i + 1): Jev could not be reached to find “\(step.target ?? "the picture")”.", g.snapshot)
                }
                if let previous, let d = verdict?.done, d < MacControlLocate.minDone {
                    return await report("step \(i) (\(previous.step)) did not bring about “\(previous.expect)” "
                        + "(Jev: \(String(format: "%.2f", d))).", g.snapshot)
                }
                if step.needsTarget {
                    guard let present = verdict?.present, present >= MacControlLocate.minPresent,
                          (verdict?.confidence ?? 0) >= MacControlLocate.minConfidence,
                          let n = verdict?.index, let source = g.sources[n],
                          let line = g.lines.first(where: { $0.n == n })?.line else {
                        return await report("step \(i + 1): no control in the window is clearly “\(step.target ?? "the picture")”."
                            + (g.pictureNote.map { " " + $0 } ?? ""), g.snapshot)
                    }
                    candidate = source
                    candidateLine = line
                }
            }
            switch try await act(step, on: candidate, line: candidateLine, display: display, pid: pid, bundle: bundle) {
            case .success(let line): done.append("\(i + 1). \(line)")
            case .failure(let error): return await report("step \(i + 1): \(error.message)", nil)
            }
            previous = step.expect.map { (step.summary, $0) }
            await MacControlCursor.settle()
            try? await Task.sleep(nanoseconds: 450_000_000)
        }

        // The last step's own check.
        if let previous {
            let g = await MacControlGather.gather(pid: pid, bundle: bundle, window: window, picture: nil, wantsTarget: false)
            if g.snapshot.note == nil,
               let d = await NoNoAccount.shared.locate(.init(target: nil, app: display, window: g.snapshot.windowTitle ?? "",
                                                             elements: g.lines, previous: previous,
                                                             text: Array(g.snapshot.texts.prefix(80))))?.done,
               d < MacControlLocate.minDone {
                return await report("the last step (\(previous.step)) did not bring about “\(previous.expect)” "
                    + "(Jev: \(String(format: "%.2f", d))).", g.snapshot)
            }
            return await report(nil, g.snapshot)
        }
        return await report(nil, nil)
    }

    /// Does one step on the candidate Jev picked. Success is the line for the
    /// report; failure stops the run.
    private func act(_ step: MacControlStep, on candidate: MacControlCandidate?, line: String,
                     display: String, pid: pid_t, bundle: String?) async throws -> Result<String, MacControlStepError> {
        func refuse(_ name: String?) async throws -> MacControlStepError? {
            guard let control = MacControlRisk.riskyName(name) else { return nil }
            return Self.refusal(try await ask(.press(app: display, control: control)), "pressing “\(control)”")
                .map { MacControlStepError(message: $0) }
        }
        // Esc pressed while the control was being picked.
        if MacControlSession.shared.isStopped(answerID) {
            return .failure(.init(message: "the user pressed Esc. Do not control apps again in this answer."))
        }
        switch step.kind {
        case .click:
            switch candidate {
            case .element(let e):
                let info = MacControlAX.describe(e)
                if info.secure { return .failure(.init(message: Self.secureRefusal)) }
                if let no = try await refuse(info.name) { return .failure(no) }
                let center = MacControlAX.frame(e).map { CGPoint(x: $0.midX, y: $0.midY) }
                if let center { await MacControlCursor.point(at: center, pid: pid) }
                // A check box, radio button or switch says whether the press
                // took: on 2026-12-19 GitHub's "Select all" stayed unchecked
                // after AXPress, the step read "Pressed", and the reply said
                // 44 notifications were cleared when none were.
                let before = MacControlAX.toggles.contains(info.role) ? MacControlAX.checkState(e) : nil
                // Prefer `AXPress` first: it works cleanly and silently even on
                // unfocused browser windows on secondary displays (~25ms). Only
                // fall back to pointer click when the element offers no press.
                var result = MacControlAX.press(e, role: info.role)
                if result.hasPrefix("Could not press"), let center {
                    guard MacControlPointer.click(at: center, pid: pid) else { return .failure(.init(message: result)) }
                    result = "Clicked at its center"
                }
                if result.hasPrefix("Could not press") { return .failure(.init(message: result)) }
                if let before {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    var after = MacControlAX.checkState(e)
                    // In a page, the page's own click on the same spot.
                    if after == before, let bundle, MacControlDOM.supports(bundle),
                       MacControlDOM.automationAllowed(bundle),
                       let page = MacControlAX.webAreaFrame(of: e), let center,
                       await MacControlDOM.click(atViewport: CGPoint(x: center.x - page.minX, y: center.y - page.minY),
                                                 bundle: bundle) {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        after = MacControlAX.checkState(e)
                    }
                    if after == before {
                        return .failure(.init(message: "pressed \(info.label), but it is still \(before): the press did not take effect. Nothing that needed it was done."))
                    }
                    audit("click", app: display, details: ["element": info.name ?? info.role])
                    return .success("\(info.label) is now \(after ?? "changed") (was \(before))")
                }
                audit("click", app: display, details: ["element": info.name ?? info.role])
                return .success("\(result) \(line)")
            case .tab(let index):
                guard let bundle, await MacControlDOM.selectTab(index, bundle: bundle) else {
                    return .failure(.init(message: "could not switch to \(line)."))
                }
                audit("click", app: display, details: ["element": line, "via": "tab"])
                return .success("Switched to \(line)")
            case .dom(let n):
                if let no = try await refuse(line) { return .failure(no) }
                guard let bundle, await MacControlDOM.click(n, bundle: bundle) else {
                    return .failure(.init(message: "the page no longer has \(line)."))
                }
                audit("click", app: display, details: ["element": line, "via": "dom"])
                return .success("Clicked \(line)")
            case .point(let point, let hit):
                let info = hit.map { MacControlAX.describe($0) }
                if info?.secure == true { return .failure(.init(message: Self.secureRefusal)) }
                if let no = try await refuse(info?.name) { return .failure(no) }
                await MacControlCursor.point(at: point, pid: pid)
                guard MacControlPointer.click(at: point, pid: pid) else {
                    return .failure(.init(message: "the window is not at the matched spot any more."))
                }
                audit("click", app: display, details: ["element": info?.name ?? "picture match", "via": "picture"])
                return .success("Clicked the spot matching the user's picture" + (info.map { " (\($0.line))" } ?? ""))
            case nil:
                return .failure(.init(message: "no control was picked."))
            }
        case .fill:
            let text = step.text ?? ""
            switch candidate {
            case .element(let e):
                let info = MacControlAX.describe(e)
                if info.secure { return .failure(.init(message: Self.secureRefusal)) }
                if let frame = MacControlAX.frame(e) {
                    await MacControlCursor.point(at: CGPoint(x: frame.midX, y: frame.midY), pid: pid)
                }
                let filled = MacControlAX.fill(e, text: text, pid: pid)
                audit("fill", app: display, details: ["element": info.name ?? info.role, "length": text.count])
                return .success("\(filled) \(line)")
            case .tab:
                return .failure(.init(message: "a tab takes no text; pick a field."))
            case .dom(let n):
                guard let bundle else { return .failure(.init(message: "could not fill \(line).")) }
                switch await MacControlDOM.fill(n, text: text, run: { await MacControlDOM.run($0, bundle: bundle) }) {
                case .filled(let shown):
                    audit("fill", app: display, details: ["element": line, "length": text.count, "via": "dom"])
                    return .success("Filled \(line)" + (shown.map { ", which now shows “\($0)”" } ?? ""))
                case .partly(let message):
                    audit("fill", app: display, details: ["element": line, "length": text.count, "via": "dom"])
                    return .failure(.init(message: "\(line): \(message)"))
                case .password:
                    return .failure(.init(message: Self.secureRefusal))
                case .notFilled(let message):
                    return .failure(.init(message: "\(line) was not filled: \(message)"))
                }
            case .point(let point, let hit):
                if hit.map({ MacControlAX.describe($0).secure }) == true { return .failure(.init(message: Self.secureRefusal)) }
                await MacControlCursor.point(at: point, pid: pid)
                guard MacControlPointer.click(at: point, pid: pid) else {
                    return .failure(.init(message: "the window is not at the matched spot any more."))
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
                if MacControlAX.focusedIsSecure(pid: pid) { return .failure(.init(message: Self.secureRefusal)) }
                MacControlKeys.post(MacControlKeys.Stroke(code: UInt16(kVK_ANSI_A), flags: .maskCommand), pid: pid)
                MacControlKeys.type(text, pid: pid)
                audit("fill", app: display, details: ["element": "picture match", "length": text.count, "via": "picture"])
                return .success("Typed into the spot matching the user's picture")
            case nil:
                return .failure(.init(message: "no field was picked."))
            }
        case .type:
            let text = step.text ?? ""
            if MacControlAX.focusedIsSecure(pid: pid) { return .failure(.init(message: Self.secureRefusal)) }
            if text.contains(where: \.isNewline),
               MacControlRisk.keyMaySubmit(.init(code: UInt16(kVK_Return), flags: []),
                                           focusedRole: MacControlAX.focusedRole(pid: pid)),
               let no = Self.refusal(try await ask(.key(app: display, key: "Return")), "typing a line break (Return) here") {
                return .failure(.init(message: no))
            }
            MacControlKeys.type(text, pid: pid)
            audit("type", app: display, details: ["length": text.count])
            return .success("Typed \(text.count) characters")
        case .key:
            let combo = step.key ?? ""
            guard let stroke = MacControlKeys.parse(combo) else {
                return .failure(.init(message: "unknown key \(combo). Use names like Return, Tab, Escape, Down, cmd+s."))
            }
            if MacControlRisk.keyMaySubmit(stroke, focusedRole: MacControlAX.focusedRole(pid: pid)),
               let no = Self.refusal(try await ask(.key(app: display, key: combo)), "pressing \(combo)") {
                return .failure(.init(message: no))
            }
            if stroke.code == UInt16(kVK_Escape) { MacControlSession.shared.notePostedEscape() }
            MacControlKeys.post(stroke, pid: pid)
            audit("key", app: display, details: ["key": combo])
            return .success("Pressed \(combo)")
        case .scroll:
            var area: AXUIElement?
            if case .element(let e) = candidate { area = e }
            let target = area ?? MacControlAX.window(pid: pid, title: nil)
            if let frame = target.flatMap({ MacControlAX.frame($0) }) {
                await MacControlCursor.point(at: CGPoint(x: frame.midX, y: frame.midY), pid: pid)
            }
            let scrolled = MacControlAX.scroll(target, down: !step.up)
            audit("scroll", app: display)
            return .success(scrolled + (line.isEmpty ? "" : " \(line)"))
        }
    }

    // MARK: Autonomous Jev drive loop

    /// Runs a fast local UI loop driven by Jev (`/v1/drive`) without calling
    /// the main model on every page. Hands back to the main model only when
    /// `stopWhen` is reached, Jev cannot handle the page (open text input,
    /// CAPTCHA, visual puzzle), the page stalls, or `maxSteps` is hit.
    /// On handoff (when not done), attaches a window screenshot automatically
    /// if the main model supports vision so zero extra `action=look` turns are needed.
    func driveLoop(goal: String, stopWhen: String, maxSteps: Int,
                   app: NSRunningApplication, display: String, pid: pid_t,
                   window: String?, find: String?, images: MacControlImages?) async throws -> String {
        let bundle = app.bundleIdentifier
        var doneLog: [String] = []
        var history: [String] = []
        var lastFingerprint = ""
        var lastPickedLine = ""
        var stallCount = 0

        func attachWindowShot() async -> Bool {
            guard supportsVision, let images, CGPreflightScreenCaptureAccess() else { return false }
            guard case .success(let shot) = await MacControlLook.capture(pid: pid) else { return false }
            MacControlSession.shared.rememberLook(MacControlSession.Look(pid: pid, frame: shot.frame, factor: shot.factor))
            let nsImage = NSImage(cgImage: shot.image, size: NSSize(width: shot.image.width, height: shot.image.height))
            guard let jpeg = NotchModel.encodeJPEGForVision(nsImage) else { return false }
            images.images.append(ChatImage(base64: jpeg.base64EncodedString(), mediaType: "image/jpeg"))
            return true
        }

        func finish(_ reason: String, title: String, texts: [String], elements: [(n: Int, line: String)],
                    attachShot: Bool) async -> String {
            var out = doneLog.isEmpty
                ? "Jev drive took 0 steps."
                : "Jev drive completed \(doneLog.count) step(s):\n" + doneLog.joined(separator: "\n")
            out += "\n\nHandoff: \(reason)"
            if attachShot, await attachWindowShot() {
                out += "\n(Current window screenshot is attached — use action=click x,y or action=run/fill to handle this screen, then call action=drive again to resume.)"
            }
            out += "\n\nWindow: \(display)" + (title.isEmpty ? "" : " — \(title)")
            if !texts.isEmpty {
                out += "\nVisible text:\n" + texts.prefix(40).joined(separator: "\n")
            }
            if !elements.isEmpty {
                out += "\nControls:\n" + elements.prefix(50).map { "[\($0.n)] \($0.line)" }.joined(separator: "\n")
            }
            return out
        }

        for stepNum in 1...maxSteps {
            if MacControlSession.shared.isStopped(answerID) {
                return "Stopped: the user pressed Esc. Do not control apps again in this answer.\n"
                    + (doneLog.isEmpty ? "No step was done." : "Steps:\n" + doneLog.joined(separator: "\n"))
            }

            // Gather page state. If the page is mid-transition (showing a
            // "Loading…" spinner or 0 page controls right after a click),
            // wait briefly (up to ~2.8s) instead of waking the slow main model
            // on a transient loading screen.
            var title = ""
            var texts: [String] = []
            var lines: [(n: Int, line: String)] = []
            var sources: [Int: MacControlCandidate] = [:]

            for waitAttempt in 0..<8 {
                if MacControlSession.shared.isStopped(answerID) {
                    return "Stopped: the user pressed Esc. Do not control apps again in this answer.\n"
                        + (doneLog.isEmpty ? "No step was done." : "Steps:\n" + doneLog.joined(separator: "\n"))
                }
                title = ""
                texts = []
                lines = []
                sources = [:]

                if let bundle, MacControlDOM.supports(bundle), let page = await MacControlDOM.collectPage(bundle: bundle),
                   (!page.elements.isEmpty || !page.texts.isEmpty) {
                    title = page.title
                    texts = page.texts
                    var n = 0
                    for d in page.elements {
                        guard n < MacControlLocate.maxElements else { break }
                        n += 1
                        let name = d.text.isEmpty ? "" : " \"\(d.text)\""
                        lines.append((n, "page \(d.kind)\(name)" + (d.kind == "password" ? " (Notchi does not type here)" : "")))
                        sources[n] = .dom(d.n)
                    }
                } else {
                    let g = await MacControlGather.gather(pid: pid, bundle: bundle, window: window,
                                                          picture: nil, wantsTarget: true)
                    if let note = g.snapshot.note {
                        return await finish("could not read window (\(note)).", title: "", texts: [], elements: [], attachShot: true)
                    }
                    if let refusal = Self.windowRefusal(app: app, snapshot: g.snapshot) { return refusal }
                    title = g.snapshot.windowTitle ?? ""
                    texts = Array(g.snapshot.texts.prefix(120))
                    lines = g.lines
                    sources = g.sources
                }

                let pageLines = lines.filter { $0.line.hasPrefix("page ") }
                let joinedHead = texts.prefix(5).joined(separator: " ").lowercased()
                let looksLoading = (texts.count <= 4 && (joinedHead.contains("loading") || joinedHead.contains("please wait") || joinedHead.contains("加载")))
                    || (stepNum > 1 && pageLines.isEmpty && texts.count <= 2)
                if !looksLoading || waitAttempt == 7 { break }
                try? await Task.sleep(nanoseconds: 350_000_000)
            }

            let checkedSummary = lines.filter { $0.line.contains("(checked)") }.map(\.line).joined(separator: "|")
            let fingerprint = "\(title)|\(texts.prefix(25).joined(separator: "|"))|\(lines.count)|\(checkedSummary)"

            let q = MacControlDrive.Question(
                goal: goal,
                stopWhen: stopWhen,
                app: display,
                window: title,
                elements: lines,
                text: texts,
                history: Array(history.suffix(8))
            )
            guard let verdict = await NoNoAccount.shared.drive(q) else {
                return await finish("Jev could not be reached.", title: title, texts: texts, elements: lines, attachShot: true)
            }

            if verdict.done >= MacControlDrive.minDone {
                return await finish("goal/stop condition reached (Jev done=\(String(format: "%.2f", verdict.done))).",
                                    title: title, texts: texts, elements: lines, attachShot: false)
            }

            guard verdict.canHandle >= MacControlDrive.minCanHandle,
                  (verdict.confidence ?? 0) >= MacControlDrive.minConfidence,
                  let idx = verdict.index, let candidate = sources[idx],
                  let pickedLine = lines.first(where: { $0.n == idx })?.line else {
                let detail = "canHandle=\(String(format: "%.2f", verdict.canHandle)), conf=\(String(format: "%.2f", verdict.confidence ?? 0))"
                return await finish("Jev cannot handle this screen with a single click (\(detail)).",
                                    title: title, texts: texts, elements: lines, attachShot: true)
            }

            // Detect stall: same page state and same target clicked repeatedly.
            if fingerprint == lastFingerprint && pickedLine == lastPickedLine {
                stallCount += 1
                if stallCount >= 2 {
                    return await finish("page did not change after clicking \(pickedLine) twice.",
                                        title: title, texts: texts, elements: lines, attachShot: true)
                }
            } else {
                stallCount = 0
            }
            lastFingerprint = fingerprint
            lastPickedLine = pickedLine

            let clickStep = MacControlStep(kind: .click, target: pickedLine, text: nil, key: nil, expect: nil, picture: nil)
            switch try await act(clickStep, on: candidate, line: pickedLine, display: display, pid: pid, bundle: bundle) {
            case .success(let summary):
                doneLog.append("\(stepNum). \(summary)")
                history.append(summary)
            case .failure(let err):
                return await finish("click failed on \(pickedLine): \(err.message)",
                                    title: title, texts: texts, elements: lines, attachShot: true)
            }
            await MacControlCursor.settle()
            try? await Task.sleep(nanoseconds: 450_000_000)
        }

        return await finish("reached max_steps (\(maxSteps)); call action=drive again to continue.",
                            title: "", texts: [], elements: [], attachShot: false)
    }

    // MARK: Jev-first background task entry

    /// UI-interaction cues required alongside a granted running app name so
    /// non-Computer-Use tasks (coding, web search, mail/calendar API, file
    /// work) never trigger Jev pre-drive.
    private static let autoDriveCues = [
        "问卷", "survey", "点击", "点开", "点一下", "填写", "填表", "勾选", "表单",
        "页面", "按钮", "浏览器", "窗口", "答题", "作答", "翻页", "提交",
        "click", "press", "fill", "form", "button", "browser", "webpage", "mac_control",
    ]

    /// Detects whether a background task brief targets an already-granted
    /// running desktop app (e.g. Ardia, Chrome, Safari) for UI interaction so
    /// Notchi can run Jev's local drive loop BEFORE waking up the main model.
    static func detectAutoDriveContext(for brief: String) async -> (app: NSRunningApplication, context: AutoDriveContext)? {
        guard AXIsProcessTrusted() else { return nil }
        let lowered = brief.lowercased()
        guard autoDriveCues.contains(where: { lowered.contains($0) }) else { return nil }
        let app: NSRunningApplication? = await MainActor.run {
            let own = ProcessInfo.processInfo.processIdentifier
            let running = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.processIdentifier != own
            }
            return running.first { candidate in
                guard Self.refusal(for: candidate) == nil,
                      let bundle = candidate.bundleIdentifier,
                      MacControlSession.shared.isGranted(bundle),
                      let name = candidate.localizedName, name.count >= 3 else { return false }
                return lowered.contains(name.lowercased())
            }
        }
        guard let app, let bundle = app.bundleIdentifier else { return nil }
        let goal = String(brief.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
        var stopWhen = "The goal is complete, points awarded, disqualified, or returned to the main list."
        if let range = brief.range(of: "Done when:", options: .caseInsensitive) {
            let tail = brief[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { stopWhen = String(tail.prefix(400)) }
        }
        return (app, AutoDriveContext(bundleID: bundle, goal: goal, stopWhen: stopWhen))
    }

    /// Runs Jev's local drive loop immediately at the start of a background UI
    /// task (before the main model is called). Returns the handoff report and
    /// any attached screenshot for the main model to pick up from.
    func preDrive(app: NSRunningApplication, context: AutoDriveContext) async throws -> (report: String, images: [ChatImage]) {
        let display = app.localizedName ?? context.bundleID
        let pid = app.processIdentifier
        await MacControlSession.shared.arm(answerID: answerID, app: display, stop: stop)
        let box = MacControlImages()
        let report = try await acting {
            try await driveLoop(goal: context.goal, stopWhen: context.stopWhen, maxSteps: 30,
                                app: app, display: display, pid: pid,
                                window: nil, find: nil, images: box)
        }
        return (report, box.images)
    }
}
