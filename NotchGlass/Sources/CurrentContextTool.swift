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
    let schema: [String: Any] = ["type": "object", "properties": [String: Any]()]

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
            if AXIsProcessTrusted(), let title = Self.windowTitle(pid: app.processIdentifier) {
                lines.append("Window: \(title)")
            }
        }

        guard CGPreflightScreenCaptureAccess() else {
            let promptedNow = await MainActor.run { ScreenContextPermission.requestIfNeeded() }
            if promptedNow {
                lines.append("Screen Recording permission is not granted yet. Notchi just opened the Screen Recording permission settings so the user can allow it — tell them to enable Screen Recording for Notchi and ask again.")
            } else {
                lines.append("Screen Recording permission is not granted, so Notchi cannot see the screen. Ask the user to enable Notchi in System Settings → Privacy & Security → Screen & System Audio Recording.")
            }
            return (lines.joined(separator: "\n"), [])
        }

        guard let captured = await Self.captureScreen(frontPID: app?.processIdentifier) else {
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

    private static func cut(_ text: String) -> String {
        text.count > textLimit ? String(text.prefix(textLimit)) + "…" : text
    }

    // MARK: ScreenCaptureKit direct screen capture

    private static func captureScreen(frontPID: pid_t?) async -> (image: CGImage, logicalSize: NSSize)? {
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

            guard let scDisplay = targetDisplay else { return nil }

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
            return (cgImage, NSSize(width: scDisplay.width, height: scDisplay.height))
        } catch {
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
