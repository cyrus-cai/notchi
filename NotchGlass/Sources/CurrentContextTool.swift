import SwiftUI
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// The last app other than Notchi that was frontmost. Opening the panel and
/// typing in it can make Notchi the frontmost app, so "what the user is looking
/// at" is the app before it. Started at launch (`AppDelegate`).
@MainActor
final class FrontAppTracker {
    static let shared = FrontAppTracker()
    /// Apps other than Notchi and the screenshot tools, most recently
    /// activated first. More than one: on 2026-12-19 the user took a
    /// screenshot of Chrome before each "点一下这个"; the screenshot process
    /// became the last app and quit, so seven messages reached the model with
    /// no screen at all, and Notchi clicked in Ardia instead of Chrome.
    private var recent: [NSRunningApplication] = []
    private var observer: NSObjectProtocol?

    /// The last app other than Notchi that was frontmost and is still running.
    var lastExternal: NSRunningApplication? { recent.first { !$0.isTerminated } }

    /// Screenshot tools: in front only while the user captures what they
    /// are looking at, which is the app before them (16:19 the same day the
    /// screen read "in front Snipaste").
    static let captureTools: Set<String> = [
        "com.apple.screencaptureui", "com.apple.screenshot.launcher", "com.apple.Screenshot",
        "cn.better365.Snipaste", "com.snipaste.mac", "pl.maketheweb.cleanshotx",
        "cc.ffitch.shottr", "com.xnipapp.xnip",
    ]

    private static func counts(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            && !captureTools.contains(app.bundleIdentifier ?? "")
    }

    private func note(_ app: NSRunningApplication) {
        guard Self.counts(app) else { return }
        recent.removeAll { $0.processIdentifier == app.processIdentifier || $0.isTerminated }
        recent.insert(app, at: 0)
        if recent.count > 8 { recent.removeLast(recent.count - 8) }
    }

    private init() {
        if let front = NSWorkspace.shared.frontmostApplication { note(front) }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            MainActor.assumeIsolated { FrontAppTracker.shared.note(app) }
        }
    }

    /// The app the user is working in: the frontmost one, or, when Notchi or
    /// a screenshot tool is in front, the last other app still running.
    var current: NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, Self.counts(front) {
            return front
        }
        return lastExternal
    }

    /// What is on the user's screen right now, for the model: the app in
    /// front and its window, then the other windows visible on the current
    /// desktop (every display), front to back. Window titles of other apps
    /// come from the window server and need Screen Recording; without it the
    /// app names alone are listed.
    func describeDesktop() -> String? {
        guard let app = current else { return nil }
        let own = ProcessInfo.processInfo.processIdentifier
        let name = app.localizedName ?? app.bundleIdentifier ?? "an app"
        var front = name
        if let title = Self.focusedWindowTitle(app) { front += ", window “\(Self.clip(title))”" }
        var others: [String] = []
        var seen = Set<String>()
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]]) ?? []
        for w in list {
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != own, pid != app.processIdentifier,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let owner = w[kCGWindowOwnerName as String] as? String,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 200, rect.height >= 150 else { continue }
            let title = (w[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let line = title.isEmpty ? owner : "\(owner) “\(Self.clip(title))”"
            guard seen.insert(line).inserted else { continue }
            others.append(line)
            if others.count == 6 { break }
        }
        return others.isEmpty ? front : front + "; also visible on this desktop: " + others.joined(separator: ", ")
    }

    private static func focusedWindowTitle(_ app: NSRunningApplication) -> String? {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        var t: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ref as! AXUIElement, kAXTitleAttribute as CFString, &t) == .success,
              let title = (t as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }

    private static func clip(_ s: String) -> String { s.count > 100 ? String(s.prefix(100)) + "…" : s }
}

/// Requests Screen Recording permission on demand (once per session), holding
/// Notchi's panel open via `PermissionPromptGate` while the user allows it.
@MainActor
enum ScreenContextPermission {
    private static var prompted = false

    /// Returns true if the guide was just opened in this call.
    static func requestIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() { return false }
        guard !prompted else { return false }
        prompted = true
        PermissionPromptGate.enter()
        ScreenPermissionGuideController.shared.showScreenRecordingGuide()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            PermissionPromptGate.exit()
        }
        return true
    }
}

/// `current_context`: captures what is currently on the user's screen (excluding
/// Notchi's own windows) via `ScreenCaptureKit`. Vision-capable models receive
/// the screenshot directly; text-only models receive OCR text. Works across any
/// browser or app with a single on-demand Screen Recording permission.
struct CurrentContextTool: VisualTool {
    static let toolName = "current_context"
    let name = toolName
    let description = """
    Captures all connected screens at once (excluding Notchi's own windows) \
    together with the frontmost app name and visible windows on each display. \
    Works for any browser, web page, document, image, terminal, or app. Call \
    whenever the user points at something on screen they did not paste or \
    attach — "this", "what is this", "this page", "this error", "这个干嘛用的", \
    "这篇", "这个页面" — and answer directly from what you see. Never run \
    screencapture per display via shell; this tool already captures every screen in one call.
    """
    let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "reason": [
                "type": "string",
                "description": "Why you are looking, in a few words in the user's language: at most 5 words or 10 Chinese characters, e.g. \"Reading the terminal error\" or \"看终端报错\". The user sees it while you look."
            ]
        ],
        "required": ["reason"]
    ]

    /// Whether the active model accepts image inputs directly.
    let supportsVision: Bool

    init(supportsVision: Bool = true) {
        self.supportsVision = supportsVision
    }

    private static let textLimit = 8000

    func execute(_ input: [String: Any]) async throws -> String {
        try await runVisual(input).text
    }

    func runVisual(_ input: [String: Any]) async throws -> (text: String, images: [ChatImage]) {
        let app = await MainActor.run { FrontAppTracker.shared.current }
        var lines: [String] = []
        if let app {
            let appName = app.localizedName ?? "an app"
            let bundleID = app.bundleIdentifier ?? ""
            lines.append("App in front: \(appName)" + (bundleID.isEmpty ? "" : " (\(bundleID))"))
            if AXIsProcessTrusted() {
                let axTicket = RequestAudit.shared.beginPermission(.accessibility, action: "window_title")
                let title = Self.windowTitle(pid: app.processIdentifier)
                axTicket.permissionPayload(
                    ["permission": RequestAudit.SensitivePermission.accessibility.rawValue,
                     "action": "window_title",
                     "app": appName,
                     "bundleID": bundleID,
                     "hasTitle": title != nil],
                    callName: "app",
                    call: appName
                )
                axTicket.finish(.ok)
                if let title {
                    lines.append("Window: \(title)")
                }
            }
        }

        guard CGPreflightScreenCaptureAccess() else {
            RequestAudit.shared.recordPermission(
                .screenRecording,
                action: "capture_screen",
                target: app?.localizedName,
                targetName: "app",
                details: ["reason": "permission_not_granted"],
                outcome: .failed,
                kind: "denied"
            )
            let promptedNow = await MainActor.run { ScreenContextPermission.requestIfNeeded() }
            if promptedNow {
                lines.append("Screen Recording permission is not granted yet. Notchi just opened the Screen Recording permission settings so the user can allow it — tell them to enable Screen Recording for Notchi and ask again.")
            } else {
                lines.append("Screen Recording permission is not granted, so Notchi cannot see the screen. Ask the user to enable Notchi in System Settings → Privacy & Security → Screen & System Audio Recording.")
            }
            return (lines.joined(separator: "\n"), [])
        }

        let captured = await Self.captureAllScreens(reason: Self.reason(from: input), frontPID: app?.processIdentifier)
        guard !captured.isEmpty else {
            lines.append("Failed to capture the current screens.")
            return (lines.joined(separator: "\n"), [])
        }

        if supportsVision {
            var chatImages: [ChatImage] = []
            var imageLines: [String] = []
            for screen in captured {
                let nsImage = NSImage(cgImage: screen.image, size: screen.logicalSize)
                if let jpegData = NotchModel.encodeJPEGForVision(nsImage) {
                    chatImages.append(ChatImage(
                        base64: jpegData.base64EncodedString(),
                        mediaType: "image/jpeg"
                    ))
                    let tag = screen.isFront ? ", front app" : ""
                    let size = "\(Int(screen.logicalSize.width))×\(Int(screen.logicalSize.height))"
                    let wins = screen.windows.isEmpty ? "" : ": " + screen.windows.joined(separator: ", ")
                    imageLines.append("Image \(chatImages.count) — Display \(screen.index + 1) (\(size)\(tag))\(wins)")
                }
            }
            if !chatImages.isEmpty {
                if chatImages.count == 1 {
                    lines.append("Current screen attached as an image (Notchi's own windows excluded). Answer based on what is shown on screen.")
                } else {
                    lines.append("Attached \(chatImages.count) screen images (all displays captured at once, Notchi's own windows excluded):")
                    lines.append(contentsOf: imageLines)
                }
                return (lines.joined(separator: "\n"), chatImages)
            }
        }

        // Fallback for text-only models (or if JPEG encoding failed): OCR all screens concurrently.
        let ocrResults = await withTaskGroup(of: (Int, String?).self, returning: [(Int, String?)].self) { group in
            for screen in captured {
                group.addTask {
                    let text = await NotchModel.recognizedText(in: screen.image)
                    return (screen.index, text)
                }
            }
            var out: [(Int, String?)] = []
            for await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }
        }
        let perLimit = max(2000, Self.textLimit / max(1, captured.count))
        var sections: [String] = []
        for (idx, text) in ocrResults {
            guard let text, !text.isEmpty else { continue }
            let clipped = text.count > perLimit ? String(text.prefix(perLimit)) + "…" : text
            if captured.count > 1 {
                sections.append("--- Display \(idx + 1) ---\n" + clipped)
            } else {
                sections.append(clipped)
            }
        }
        if !sections.isEmpty {
            lines.append("Visible text on screen:\n" + sections.joined(separator: "\n\n"))
        } else {
            lines.append("Captured \(captured.count) screen(s), but found no readable text.")
        }
        return (lines.joined(separator: "\n"), [])
    }

    private static func reason(from input: [String: Any]) -> String? {
        guard let text = (input["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func cut(_ text: String) -> String {
        text.count > textLimit ? String(text.prefix(textLimit)) + "…" : text
    }

    // MARK: ScreenCaptureKit direct screen capture

    private struct CapturedDisplay: Sendable {
        let index: Int
        let displayID: CGDirectDisplayID
        let image: CGImage
        let logicalSize: NSSize
        let isFront: Bool
        let windows: [String]
    }

    private static func captureAllScreens(reason: String?, frontPID: pid_t?) async -> [CapturedDisplay] {
        let ticket = RequestAudit.shared.beginPermission(.screenRecording, action: "capture_screen")
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let ownPID = ProcessInfo.processInfo.processIdentifier

            let frontDisplayID: CGDirectDisplayID? = {
                guard let frontPID,
                      let win = content.windows.first(where: {
                          $0.owningApplication?.processID == frontPID
                              && $0.isOnScreen
                              && $0.windowLayer == 0
                              && $0.frame.width >= 100
                              && $0.frame.height >= 100
                      }) else { return nil }
                let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
                return content.displays.first(where: { $0.frame.contains(center) })?.displayID
            }()

            // Frontmost app's display first, then remaining displays left-to-right.
            let orderedDisplays = content.displays.sorted { a, b in
                let aFront = a.displayID == frontDisplayID
                let bFront = b.displayID == frontDisplayID
                if aFront != bFront { return aFront }
                return a.frame.minX < b.frame.minX
            }

            await MainActor.run { ScreenWatchIndicator.shared.show(reason: reason) }
            defer { Task { @MainActor in ScreenWatchIndicator.shared.finish() } }

            guard !orderedDisplays.isEmpty else {
                ticket.permissionPayload(
                    ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                     "action": "capture_screen",
                     "reason": "no_display"],
                    callName: "action",
                    call: "capture_screen"
                )
                ticket.finish(.failed, kind: "unavailable")
                return []
            }

            let ownApps = content.applications.filter { $0.processID == ownPID }
            let scaleMap: [CGDirectDisplayID: CGFloat] = await MainActor.run {
                var map: [CGDirectDisplayID: CGFloat] = [:]
                for screen in NSScreen.screens {
                    if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                        map[id] = screen.backingScaleFactor
                    }
                }
                return map
            }
            let fallbackScale: CGFloat = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }

            // Collect visible window titles per display for context.
            let windowsByDisplay: [CGDirectDisplayID: [String]] = {
                var map: [CGDirectDisplayID: [String]] = [:]
                var seen: [CGDirectDisplayID: Set<String>] = [:]
                for w in content.windows {
                    guard w.isOnScreen, w.windowLayer == 0,
                          w.owningApplication?.processID != ownPID,
                          w.frame.width >= 160, w.frame.height >= 120,
                          let owner = w.owningApplication?.applicationName, !owner.isEmpty else { continue }
                    let center = CGPoint(x: w.frame.midX, y: w.frame.midY)
                    guard let disp = orderedDisplays.first(where: { $0.frame.contains(center) }) else { continue }
                    let title = (w.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let clipped = title.count > 60 ? String(title.prefix(60)) + "…" : title
                    let label = clipped.isEmpty ? owner : "\(owner) “\(clipped)”"
                    if seen[disp.displayID, default: []].insert(label).inserted,
                       map[disp.displayID, default: []].count < 4 {
                        map[disp.displayID, default: []].append(label)
                    }
                }
                return map
            }()

            // Capture all displays concurrently.
            let results = await withTaskGroup(of: CapturedDisplay?.self, returning: [CapturedDisplay].self) { group in
                for (idx, scDisplay) in orderedDisplays.enumerated() {
                    let displayID = scDisplay.displayID
                    let width = scDisplay.width
                    let height = scDisplay.height
                    let scale = scaleMap[displayID] ?? fallbackScale
                    let isFront = displayID == frontDisplayID
                    let wins = windowsByDisplay[displayID] ?? []
                    let filter = SCContentFilter(
                        display: scDisplay,
                        excludingApplications: ownApps,
                        exceptingWindows: []
                    )
                    group.addTask {
                        let config = SCStreamConfiguration()
                        config.width = max(1, Int((CGFloat(width) * scale).rounded()))
                        config.height = max(1, Int((CGFloat(height) * scale).rounded()))
                        config.showsCursor = false
                        guard let cgImage = try? await SCScreenshotManager.captureImage(
                            contentFilter: filter,
                            configuration: config
                        ) else { return nil }
                        return CapturedDisplay(
                            index: idx,
                            displayID: displayID,
                            image: cgImage,
                            logicalSize: NSSize(width: width, height: height),
                            isFront: isFront,
                            windows: wins
                        )
                    }
                }
                var out: [CapturedDisplay] = []
                for await item in group {
                    if let item { out.append(item) }
                }
                return out.sorted { $0.index < $1.index }
            }

            guard !results.isEmpty else {
                ticket.finish(.failed, kind: "capture_empty")
                return []
            }
            let sizes = results.map { "\(Int($0.logicalSize.width))×\(Int($0.logicalSize.height))" }.joined(separator: ", ")
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                 "action": "capture_screen",
                 "displays": results.count,
                 "sizes": sizes,
                 "excludedOwnWindows": ownApps.count],
                callName: "target",
                call: "\(results.count) Display(s) (\(sizes))"
            )
            ticket.finish(.ok)
            return results
        } catch {
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                 "action": "capture_screen"],
                callName: "action",
                call: "capture_screen"
            )
            ticket.finish(.failed, error: error)
            return []
        }
    }

    // MARK: Optional window title (only when Accessibility is already granted)

    private static func windowTitle(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var winRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, attr as CFString, &winRef) == .success,
                  let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { continue }
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(winRef as! AXUIElement, kAXTitleAttribute as CFString, &titleRef) == .success,
               let text = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }
}

// MARK: - Screen-watch indicator

/// A white glass capsule under the menu bar, shown while `current_context`
/// captures the screen and for a few seconds after, so the user sees that
/// Notchi looked before an answer based on it arrives. Notchi's own windows are
/// excluded from the capture, so the capsule never shows up in it.
@MainActor
final class ScreenWatchIndicator {
    static let shared = ScreenWatchIndicator()

    /// How long the capsule stays after the capture ends.
    static let linger: TimeInterval = 4

    private var panels: [NSPanel] = []
    private var hide: DispatchWorkItem?
    private let state = ScreenWatchState()

    /// Widest the reason line may grow before it truncates.
    private static let maxTextWidth: CGFloat = 220

    private static func size(reason: String?, label title: String? = nil) -> NSSize {
        let label = ((title ?? L("screenWatch.label")) as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        let detail = reason.map {
            ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
        } ?? 0
        let text = min(maxTextWidth, ceil(max(label, detail)))
        return NSSize(width: text + 8 + NotchiFace.slotWidth + 8 + 14 + 6 + margin * 2,
                      height: (reason == nil ? 34 : 46) + margin * 2)
    }

    /// Room around the capsule so the glass's edge highlight is not cut by the window.
    static let margin: CGFloat = 12

    /// Shows the capsule on every screen, with the model's reason under the label.
    /// `label` replaces "Using screen" (mac_control shows the app it controls).
    /// `pointer` shows Notchi's pointer in place of the eyes (mac_control).
    func show(reason: String? = nil, label: String? = nil, pointer: Bool = false) {
        hide?.cancel()
        hide = nil
        let screens = NSScreen.screens
        while panels.count < screens.count { panels.append(makePanel()) }
        let size = Self.size(reason: reason, label: label)
        for (index, panel) in panels.enumerated() {
            guard index < screens.count else { panel.orderOut(nil); continue }
            let screen = screens[index]
            // Under the menu bar, toward the right, below the status items.
            let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
            let origin = NSPoint(x: screen.frame.maxX - size.width - 150 + Self.margin,
                                 y: screen.frame.maxY - max(menuBar, 24) - 8 - size.height + Self.margin)
            panel.setFrame(NSRect(origin: origin, size: size), display: false)
            panel.orderFrontRegardless()
        }
        // Change the content after the windows are placed, not in the same pass:
        // a state change while AppKit updates the resized windows' constraints
        // makes the hosting view ask for another update, which AppKit throws on.
        DispatchQueue.main.async { [state] in
            state.reason = reason
            state.label = label
            state.pointer = pointer
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { state.visible = true }
        }
    }

    /// Where the tip of the pointer in the capsule is, on the screen that
    /// holds `point` (window coordinates, bottom-left origin), or on the first
    /// screen with a capsule. Nil while no pointer capsule is up. Notchi's
    /// pointer leaves from here and lands back here, drawn over the same spot.
    func pointerHome(near point: NSPoint) -> NSPoint? {
        guard state.visible, state.pointer else { return nil }
        let shown = panels.filter(\.isVisible)
        guard let panel = shown.first(where: { $0.screen?.frame.contains(point) == true }) ?? shown.first else { return nil }
        let frame = panel.frame
        let center = NSPoint(x: frame.minX + Self.margin + 8 + NotchiFace.slotWidth / 2, y: frame.midY)
        let size = MacControlPointerArt.image.size
        let hot = MacControlPointerArt.hotSpot
        return NSPoint(x: center.x - size.width / 2 + hot.x, y: center.y + size.height / 2 - hot.y)
    }

    /// Hides the capsule's pointer while it is out on the screen. No
    /// animation: the flying pointer takes its place in the same frame.
    func setPointerAway(_ away: Bool) {
        state.pointerAway = away
    }

    func finish(after delay: TimeInterval = linger) {
        hide?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.state.visible = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.state.visible else { return }
                self.panels.forEach { $0.orderOut(nil) }
            }
        }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size(reason: nil)),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .aqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: ScreenWatchCapsule(state: state))
        // The panel's frame is set by `show`; the view must not resize it.
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }
}

@MainActor
final class ScreenWatchState: ObservableObject {
    @Published var visible = false
    @Published var reason: String?
    @Published var label: String?
    /// Notchi's pointer stands in for the eyes while it controls an app.
    @Published var pointer = false
    /// The pointer is out on the screen (`MacControlCursor`).
    @Published var pointerAway = false
}

struct ScreenWatchCapsule: View {
    @ObservedObject var state: ScreenWatchState

    var body: some View {
        let shape = Capsule()
        HStack(spacing: 8) {
            // The panel's working indicator, in its reading set.
            Group {
                if state.pointer {
                    // While the pointer is out on the screen, a dashed
                    // outline holds its place.
                    Image(nsImage: state.pointerAway ? MacControlPointerArt.dashedLocal
                                                     : MacControlPointerArt.image)
                } else {
                    NotchiMark(mood: .searching, eyeHeight: 9, shared: nil)
                }
            }
            .frame(width: NotchiFace.slotWidth, height: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.label ?? L("screenWatch.label"))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.black.opacity(0.6))
                if let reason = state.reason {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.black.opacity(0.42))
                        .truncationMode(.tail)
                }
            }
            .lineLimit(1)
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Clear Liquid Glass with a white tint in the material itself, plus a
        // light dark wash so the capsule reads as its own surface over a white
        // page.
        .background {
            shape.fill(.clear)
                .nativeGlass(in: shape, tintOpacity: 0.07, tint: .white)
                .overlay(shape.fill(Color.black.opacity(0.10)))
        }
        .environment(\.colorScheme, .light)
        .padding(ScreenWatchIndicator.margin)
        .scaleEffect(state.visible ? 1 : 0.86)
        .opacity(state.visible ? 1 : 0)
    }
}
