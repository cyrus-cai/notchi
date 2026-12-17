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
    private(set) var lastExternal: NSRunningApplication?
    private var observer: NSObjectProtocol?

    private init() {
        let own = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own {
            lastExternal = front
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != own else { return }
            MainActor.assumeIsolated { FrontAppTracker.shared.lastExternal = app }
        }
    }

    /// The app the user is working in: the frontmost one, or the one before
    /// Notchi when Notchi is in front.
    var current: NSRunningApplication? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own {
            return front
        }
        return lastExternal?.isTerminated == false ? lastExternal : nil
    }
}

/// Requests Screen Recording permission on demand (once per session), holding
/// Notchi's panel open via `PermissionPromptGate` while the user allows it.
@MainActor
private enum ScreenContextPermission {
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
    Captures what is currently on the user's screen (excluding Notchi's own \
    windows) together with the frontmost app name. Works for any browser, web \
    page, document, image, terminal, or app. Call whenever the user points at \
    something on screen they did not paste or attach — "this", "what is this", \
    "this page", "this error", "这个干嘛用的", "这篇", "这个页面" — and answer \
    directly from what you see.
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

        guard let captured = await Self.captureScreen(reason: Self.reason(from: input), frontPID: app?.processIdentifier) else {
            lines.append("Failed to capture the current screen.")
            return (lines.joined(separator: "\n"), [])
        }

        if supportsVision {
            let nsImage = NSImage(cgImage: captured.image, size: captured.logicalSize)
            if let jpegData = NotchModel.encodeJPEGForVision(nsImage) {
                let chatImage = ChatImage(
                    base64: jpegData.base64EncodedString(),
                    mediaType: "image/jpeg"
                )
                lines.append("Current screen attached as an image (Notchi's own windows excluded). Answer based on what is shown on screen.")
                return (lines.joined(separator: "\n"), [chatImage])
            }
        }

        // Fallback for text-only models (or if JPEG encoding failed): OCR.
        if let ocrText = await NotchModel.recognizedText(in: captured.image) {
            lines.append("Visible text on screen:\n" + Self.cut(ocrText))
        } else {
            lines.append("Captured the screen, but found no readable text.")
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

    private static func captureScreen(reason: String?, frontPID: pid_t?) async -> (image: CGImage, logicalSize: NSSize)? {
        let ticket = RequestAudit.shared.beginPermission(.screenRecording, action: "capture_screen")
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let ownPID = ProcessInfo.processInfo.processIdentifier

            // Pick the display showing the frontmost app's window, falling back
            // to the display under the mouse cursor, then the first display.
            let targetDisplay: SCDisplay? = {
                if let frontPID,
                   let win = content.windows.first(where: {
                       $0.owningApplication?.processID == frontPID
                           && $0.isOnScreen
                           && $0.windowLayer == 0
                           && $0.frame.width >= 100
                           && $0.frame.height >= 100
                   }) {
                    let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
                    if let hit = content.displays.first(where: { $0.frame.contains(center) }) {
                        return hit
                    }
                }
                return content.displays.first
            }()

            await MainActor.run { ScreenWatchIndicator.shared.show(reason: reason) }
            defer { Task { @MainActor in ScreenWatchIndicator.shared.finish() } }

            guard let scDisplay = targetDisplay else {
                ticket.permissionPayload(
                    ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                     "action": "capture_screen",
                     "reason": "no_display"],
                    callName: "action",
                    call: "capture_screen"
                )
                ticket.finish(.failed, kind: "unavailable")
                return nil
            }

            let ownApps = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: ownApps,
                exceptingWindows: []
            )
            let scale = await MainActor.run {
                NSScreen.screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == scDisplay.displayID
                })?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            }
            let config = SCStreamConfiguration()
            config.width = max(1, Int((CGFloat(scDisplay.width) * scale).rounded()))
            config.height = max(1, Int((CGFloat(scDisplay.height) * scale).rounded()))
            config.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            let sizeText = "\(scDisplay.width)×\(scDisplay.height)"
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                 "action": "capture_screen",
                 "displayID": scDisplay.displayID,
                 "size": sizeText,
                 "excludedOwnWindows": ownApps.count],
                callName: "target",
                call: "Display (\(sizeText))"
            )
            ticket.finish(.ok)
            return (cgImage, NSSize(width: scDisplay.width, height: scDisplay.height))
        } catch {
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.screenRecording.rawValue,
                 "action": "capture_screen"],
                callName: "action",
                call: "capture_screen"
            )
            ticket.finish(.failed, error: error)
            return nil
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
    func show(reason: String? = nil, label: String? = nil) {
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
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { state.visible = true }
        }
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
}

struct ScreenWatchCapsule: View {
    @ObservedObject var state: ScreenWatchState

    var body: some View {
        let shape = Capsule()
        HStack(spacing: 8) {
            // The panel's working indicator, in its reading set.
            NotchiMark(mood: .searching, eyeHeight: 9, shared: nil)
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
        // Clear Liquid Glass with a white tint in the material itself.
        .nativeGlass(in: shape, tintOpacity: 0.07, tint: .white)
        .environment(\.colorScheme, .light)
        .padding(ScreenWatchIndicator.margin)
        .scaleEffect(state.visible ? 1 : 0.86)
        .opacity(state.visible ? 1 : 0)
    }
}
