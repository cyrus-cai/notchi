import AppKit
import ApplicationServices
import SwiftUI

/// Moves a window along a straight line, one step per display frame. Moving a
/// window without resizing it redraws nothing, so this keeps up with the screen's
/// refresh rate. The top-right card and its answer cards share it, so every card
/// flies the same way.
@MainActor
final class WindowFlight: NSObject {
    private weak var window: NSWindow?
    private var from: NSPoint = .zero
    private var to: NSPoint = .zero
    private var start: CFTimeInterval?
    private var link: CADisplayLink?
    /// The speed this flight began with, over its whole duration, and the speed
    /// it has now, in points a second. A flight turned back carries its speed over.
    private var push: CGVector = .zero
    private var velocity: CGVector = .zero

    func fly(_ window: NSWindow, to target: NSPoint, on screen: NSScreen?) {
        let carried = link != nil && self.window === window ? velocity : .zero
        stop()
        guard let screen = screen ?? window.screen ?? NSScreen.main else { return }
        push = CGVector(dx: carried.dx * NotchModel.cardFlightDuration,
                        dy: carried.dy * NotchModel.cardFlightDuration)
        self.window = window
        from = window.frame.origin
        to = target
        let link = screen.displayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = .motion
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Change where a flight in progress ends, or move there now if none is.
    func retarget(_ window: NSWindow, to target: NSPoint, on screen: NSScreen?) {
        if link != nil {
            to = target
        } else {
            fly(window, to: target, on: screen)
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        start = nil
        velocity = .zero
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window else { return stop() }
        let start = self.start ?? link.timestamp
        self.start = start
        let t = min(1, (link.targetTimestamp - start) / NotchModel.cardFlightDuration)
        let eased = t * t * (3 - 2 * t)
        // The Hermite curve that starts at `push` and ends at rest; from rest it is `eased`.
        let carry = t * (1 - t) * (1 - t)
        window.setFrameOrigin(NSPoint(x: from.x + (to.x - from.x) * eased + push.dx * carry,
                                      y: from.y + (to.y - from.y) * eased + push.dy * carry))
        let easedRate = 6 * t * (1 - t), carryRate = (1 - t) * (1 - 3 * t)
        velocity = CGVector(
            dx: ((to.x - from.x) * easedRate + push.dx * carryRate) / NotchModel.cardFlightDuration,
            dy: ((to.y - from.y) * easedRate + push.dy * carryRate) / NotchModel.cardFlightDuration)
        if t >= 1 { stop() }
    }
}

/// A click on a card lands while another app is active, so it must not be spent
/// on activating the window.
final class ToastHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Floating Drag-to-Authorize Permission Guide

/// A floating dark-glass helper panel that docks beside macOS System Settings
/// and lets the user drag `Notchi.app` straight into the Privacy & Security
/// permission list (e.g. Screen & System Audio Recording).
@MainActor
final class ScreenPermissionGuideController {
    static let shared = ScreenPermissionGuideController()

    /// The Privacy & Security list the guide is for.
    enum Kind {
        case accessibility, screenRecording, fullDiskAccess

        var settingsURL: URL? {
            switch self {
            case .accessibility:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            case .screenRecording:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            case .fullDiskAccess:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
            }
        }

        var granted: Bool {
            switch self {
            case .accessibility:   return AXIsProcessTrusted()
            case .screenRecording: return CGPreflightScreenCaptureAccess()
            case .fullDiskAccess:  return TextAgentStore.canRead()
            }
        }
    }

    private var kind: Kind = .screenRecording
    private var panel: NSPanel?
    private var trackTimer: Timer?
    private var sawSettingsWindow = false
    private let state = GuideState()

    @MainActor
    final class GuideState: ObservableObject {
        @Published var granted = false
    }

    private init() {}

    func showAccessibilityGuide() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        show(.accessibility)
    }

    func showScreenRecordingGuide() {
        _ = CGRequestScreenCaptureAccess()
        show(.screenRecording)
    }

    /// Full Disk Access has no system prompt: the only way in is the list.
    func showFullDiskAccessGuide() {
        show(.fullDiskAccess)
    }

    private func show(_ kind: Kind) {
        self.kind = kind
        state.granted = kind.granted
        sawSettingsWindow = false
        if let url = kind.settingsURL { NSWorkspace.shared.open(url) }

        if let existing = panel {
            positionBesideSettings(existing, animated: false)
            existing.orderFrontRegardless()
            startTracking()
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 204, height: 164),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NotchPanel.restingLevel
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = ScreenPermissionGuideView(
            state: state,
            onClose: { [weak self] in self?.dismiss() }
        )
        let host = ToastHostingView(rootView: rootView)
        host.wantsLayer = true
        host.layer?.cornerRadius = 14
        host.layer?.masksToBounds = true
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let size = NSSize(
            width: max(204, fit.width),
            height: max(156, fit.height)
        )
        panel.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        panel.invalidateShadow()

        self.panel = panel
        positionBesideSettings(panel, animated: false)
        panel.orderFrontRegardless()
        startTracking()
    }

    func dismiss() {
        trackTimer?.invalidate()
        trackTimer = nil
        sawSettingsWindow = false
        panel?.orderOut(nil)
        panel = nil
    }

    private func startTracking() {
        trackTimer?.invalidate()
        trackTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func tick() {
        guard let panel else {
            dismiss()
            return
        }

        if kind.granted {
            if !state.granted {
                state.granted = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                    self?.dismiss()
                }
            }
            return
        }

        if let settingsFrame = Self.systemSettingsWindowFrame() {
            sawSettingsWindow = true
            position(panel, beside: settingsFrame, animated: true)
        } else if sawSettingsWindow {
            // System Settings was closed by the user: dismiss the helper too.
            dismiss()
        }
    }

    private func positionBesideSettings(_ panel: NSPanel, animated: Bool) {
        if let settingsFrame = Self.systemSettingsWindowFrame() {
            sawSettingsWindow = true
            position(panel, beside: settingsFrame, animated: animated)
            return
        }
        // Fallback before System Settings finishes opening: center-right on main screen.
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.midX + 180,
            y: visible.midY - size.height / 2
        )
        panel.setFrameOrigin(clamped(origin, size: size, in: visible))
    }

    private func position(_ panel: NSPanel, beside settingsFrame: NSRect, animated: Bool) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(settingsFrame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let gap: CGFloat = 14

        // Dock cleanly outside System Settings (never overlapping its toggles):
        // prefer right, then left, then centered below.
        let rightX = settingsFrame.maxX + gap
        let leftX = settingsFrame.minX - size.width - gap
        let origin: NSPoint
        if rightX + size.width <= visible.maxX - 8 {
            origin = NSPoint(x: rightX, y: settingsFrame.midY - size.height / 2)
        } else if leftX >= visible.minX + 8 {
            origin = NSPoint(x: leftX, y: settingsFrame.midY - size.height / 2)
        } else {
            origin = NSPoint(
                x: settingsFrame.midX - size.width / 2,
                y: settingsFrame.minY - size.height - gap
            )
        }
        let target = clamped(origin, size: size, in: visible)

        let current = panel.frame.origin
        guard hypot(target.x - current.x, target.y - current.y) > 2 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrameOrigin(target)
            }
        } else {
            panel.setFrameOrigin(target)
        }
    }

    private func clamped(_ origin: NSPoint, size: NSSize, in visible: NSRect) -> NSPoint {
        let minX = visible.minX + 8
        let maxX = max(minX, visible.maxX - size.width - 8)
        let minY = visible.minY + 8
        let maxY = max(minY, visible.maxY - size.height - 8)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    /// Finds the frontmost on-screen System Settings window in AppKit screen coordinates.
    private static func systemSettingsWindowFrame() -> NSRect? {
        guard let settingsApp = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences"
        ).first else { return nil }
        let pid = settingsApp.processIdentifier

        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid else { continue }
            guard (info[kCGWindowLayer as String] as? Int ?? -1) == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 300, cgRect.height >= 240 else { continue }
            let appKitY = primaryHeight - cgRect.origin.y - cgRect.height
            return NSRect(x: cgRect.origin.x, y: appKitY,
                          width: cgRect.width, height: cgRect.height)
        }
        return nil
    }
}

private struct ScreenPermissionGuideView: View {
    @ObservedObject var state: ScreenPermissionGuideController.GuideState
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if state.granted {
                VStack(spacing: 8) {
                    Image(icon: "checkmark.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.green)
                    Text(L("permissions.status.granted"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                VStack(spacing: 8) {
                    DraggableAppBundleTile()
                        .frame(width: 64, height: 64)

                    Text(L("screenshot.permission.dragCaption"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)

                    Text(L("screenshot.permission.dragHint"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 18)
                .padding(.bottom, 16)
                .padding(.horizontal, 16)
            }

            Button(action: onClose) {
                Image(icon: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(6)
        }
        .frame(width: 204)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }
}

/// Native AppKit drag source exposing `Bundle.main.bundleURL` as a real Finder
/// file-URL pasteboard item so macOS System Settings accepts the drop reliably.
private struct DraggableAppBundleTile: NSViewRepresentable {
    func makeNSView(context: Context) -> DraggableBundleNSView {
        DraggableBundleNSView()
    }

    func updateNSView(_ nsView: DraggableBundleNSView, context: Context) {}
}

private final class DraggableBundleNSView: NSView, NSDraggingSource {
    private var dragOrigin: NSPoint?
    private var isDragging = false
    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let appURL = Bundle.main.bundleURL
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: 56, height: 56)
        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.openHand.push()
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.pop()
    }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin, !isDragging else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= 3 else { return }

        isDragging = true
        let url = Bundle.main.bundleURL as NSURL
        let item = NSDraggingItem(pasteboardWriter: url)
        let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        icon.size = NSSize(width: 56, height: 56)
        let frame = NSRect(x: current.x - 28, y: current.y - 28, width: 56, height: 56)
        item.setDraggingFrame(frame, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link]
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        isDragging = false
        dragOrigin = nil
    }
}

// MARK: - Screenshot Fly-In Animation

/// Animates a newly captured screenshot flying smoothly into the notch, the
/// top-right menu bar card, or a detached thread window, calling `onArrive`
/// right as the card enters the target so the panel opens and catches it in
/// one continuous motion.
@MainActor
enum ScreenshotFlyInAnimator {
    enum Style {
        /// Full-screen capture: starts at the full display frame with a brief
        /// shutter flash, then shrinks and arcs into the target.
        case fullScreen
        /// Interactive area capture: lifts from near the pointer / screen
        /// center as a rounded card and flies into the target.
        case area
    }

    private static var activeWindows: [NSWindow] = []

    /// Computes the screen-space landing point for the notch or menu bar card.
    static func targetPoint(
        for display: CGDirectDisplayID?,
        captureDisplay: CGDirectDisplayID? = nil,
        activeDisplay: CGDirectDisplayID?,
        panelOpen: Bool,
        detachedWindow: NSWindow? = nil
    ) -> (point: NSPoint, screen: NSScreen) {
        if let detachedWindow, detachedWindow.isVisible {
            let f = detachedWindow.frame
            let screen = detachedWindow.screen ?? NSScreen.main ?? NSScreen.screens[0]
            return (NSPoint(x: f.midX, y: f.minY + min(72, f.height * 0.25)), screen)
        }

        let effectiveDisplay = panelOpen ? (activeDisplay ?? display) : display
        let isMenuBarCard = effectiveDisplay == NotchModel.menuBarCardDisplay

        // If a NotchPanel is currently visible on screen, fly straight into its
        // composer region rather than the resting edge.
        if panelOpen,
           let panel = NSApp.windows.first(where: { $0 is NotchPanel && $0.isVisible && $0.frame.height > 80 }) {
            let f = panel.frame
            let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens[0]
            return (NSPoint(x: f.midX, y: f.maxY - min(110, f.height * 0.45)), screen)
        }

        let screen = screenForDisplay(isMenuBarCard ? captureDisplay : (effectiveDisplay ?? captureDisplay))
            ?? NSScreen.containing(NSEvent.mouseLocation)
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        if isMenuBarCard {
            return (NSPoint(x: screen.frame.maxX - 160, y: screen.frame.maxY - 28), screen)
        }
        return (NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 18), screen)
    }

    static func play(
        image: NSImage,
        style: Style,
        targetPoint: NSPoint,
        on screen: NSScreen,
        onArrive: @escaping @MainActor () -> Void
    ) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            onArrive()
            return
        }

        let screenFrame = screen.frame
        let overlay = NSWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        overlay.level = NSWindow.Level(rawValue: NotchPanel.restingLevel.rawValue + 2)
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.ignoresMouseEvents = true
        overlay.hasShadow = false
        overlay.isReleasedWhenClosed = false
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let root = NSView(frame: NSRect(origin: .zero, size: screenFrame.size))
        root.wantsLayer = true
        overlay.contentView = root
        guard let rootLayer = root.layer else {
            onArrive()
            return
        }

        // Convert screen-space target to overlay-local coordinates.
        let localTarget = CGPoint(
            x: targetPoint.x - screenFrame.origin.x,
            y: targetPoint.y - screenFrame.origin.y
        )

        // Starting rectangle in overlay-local coordinates.
        let startRect: CGRect
        switch style {
        case .fullScreen:
            startRect = CGRect(origin: .zero, size: screenFrame.size)
        case .area:
            let aspect = max(0.35, min(2.8, CGFloat(cgImage.width) / max(1, CGFloat(cgImage.height))))
            let maxW: CGFloat = 280
            let maxH: CGFloat = 200
            let w: CGFloat
            let h: CGFloat
            if maxW / aspect <= maxH {
                w = maxW
                h = maxW / aspect
            } else {
                h = maxH
                w = maxH * aspect
            }
            let mouse = NSEvent.mouseLocation
            let localMouse = CGPoint(
                x: mouse.x - screenFrame.origin.x,
                y: mouse.y - screenFrame.origin.y
            )
            let cx = min(max(localMouse.x, w / 2 + 24), screenFrame.width - w / 2 - 24)
            let cy = min(max(localMouse.y, h / 2 + 24), screenFrame.height - h / 2 - 60)
            startRect = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        }

        // Subtle shutter flash on full-screen capture so the instant capture
        // feels tactile and responsive.
        if style == .fullScreen {
            let flash = CALayer()
            flash.frame = CGRect(origin: .zero, size: screenFrame.size)
            flash.backgroundColor = NSColor.white.cgColor
            flash.opacity = 0
            rootLayer.addSublayer(flash)

            let flashAnim = CAKeyframeAnimation(keyPath: "opacity")
            flashAnim.values = [0.0, 0.22, 0.0]
            flashAnim.keyTimes = [0.0, 0.2, 1.0]
            flashAnim.duration = 0.16
            flashAnim.isRemovedOnCompletion = true
            flash.add(flashAnim, forKey: "flash")
        }

        // Flying screenshot card layer (shadow container + rounded image mask).
        let endSize = CGSize(width: 44, height: 30)
        let endRect = CGRect(
            x: localTarget.x - endSize.width / 2,
            y: localTarget.y - endSize.height / 2,
            width: endSize.width,
            height: endSize.height
        )

        let card = CALayer()
        card.frame = startRect
        card.contents = cgImage
        card.contentsGravity = .resizeAspectFill
        card.masksToBounds = true
        card.cornerRadius = style == .fullScreen ? 0 : 12
        card.borderWidth = style == .fullScreen ? 0 : 1
        card.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        rootLayer.addSublayer(card)

        activeWindows.append(overlay)
        overlay.orderFrontRegardless()

        let duration: CFTimeInterval = style == .fullScreen ? 0.36 : 0.30
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let posAnim = CABasicAnimation(keyPath: "position")
        posAnim.fromValue = CGPoint(x: startRect.midX, y: startRect.midY)
        posAnim.toValue = CGPoint(x: endRect.midX, y: endRect.midY)

        let boundsAnim = CABasicAnimation(keyPath: "bounds")
        boundsAnim.fromValue = CGRect(origin: .zero, size: startRect.size)
        boundsAnim.toValue = CGRect(origin: .zero, size: endRect.size)

        let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
        radiusAnim.fromValue = card.cornerRadius
        radiusAnim.toValue = CGFloat(10)

        let borderAnim = CABasicAnimation(keyPath: "borderWidth")
        borderAnim.fromValue = card.borderWidth
        borderAnim.toValue = CGFloat(1.2)

        let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
        opacityAnim.values = [1.0, 1.0, 0.0]
        opacityAnim.keyTimes = [0.0, 0.72, 1.0]

        let group = CAAnimationGroup()
        group.animations = [posAnim, boundsAnim, radiusAnim, borderAnim, opacityAnim]
        group.duration = duration
        group.timingFunction = timing
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        card.add(group, forKey: "flyIn")

        // Trigger panel open + attachment right as the card enters the notch/card
        // so the island catches the screenshot in one continuous motion.
        let arriveDelay = duration * 0.62
        DispatchQueue.main.asyncAfter(deadline: .now() + arriveDelay) {
            onArrive()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.04) {
            overlay.orderOut(nil)
            activeWindows.removeAll { $0 === overlay }
        }
    }

    private static func screenForDisplay(_ displayID: CGDirectDisplayID?) -> NSScreen? {
        guard let displayID else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }
    }
}

// MARK: - Glass toast (glass-toast.tsx)

/// One toast: glass-toast.tsx's `toast.success(title, { description, action })`.
struct GlassToastItem {
    enum Kind { case success, error }
    var kind: Kind = .success
    var title: String
    var description: String? = nil
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil
}

/// glass-toast.tsx in a panel of its own: the toast stands at the top end of
/// the Notchi window that filed it, 16 pt in from its edges, 360 pt wide. The
/// page (that window) leans in towards where it will stand and ripples as it
/// lets go (`LiquidGlassGatherView`, ARRIVE.haze); the toast comes up once the
/// lean is half done, from 80% on Dialog's spring (stiffness 256, damping
/// 19.2), and goes where it stands (LEAVE: 0.15 s, blurred to 10 pt, to 103%).
@MainActor
final class GlassToastCenter {
    static let shared = GlassToastCenter()

    /// glass-toast.tsx's constants.
    enum Spec {
        static let offset: CGFloat = 16
        /// min(22.5rem, the room there is).
        static let width: CGFloat = 360
        /// LEAD: how long after the toast is shown the page begins to lean (ms).
        static let leadMs: Double = 48
        /// ARRIVE.wait × GATHER.in.
        static var waitMs: Double { leadMs + LGGather.inMs * 0.5 }
        static let hazeArrive: Double = 40
        static let leave: Double = 0.15
        static let hold: TimeInterval = 4
    }

    final class State: ObservableObject {
        @Published var item: GlassToastItem?
        @Published var shown = false
        @Published var leaving = false
        @Published var hovering = false
    }

    private var panel: NSPanel?
    private let state = State()
    /// Where the toast stands, while a drag has it away from there.
    private var home: NSPoint?
    /// Where a window's toasts stand: the header row of the top-right card
    /// (`GlassToastAnchor`), in screen coordinates. A window without one
    /// (the notch) uses the screen's top end.
    private var pageAnchor: (window: () -> NSWindow?, rect: NSRect)?
    private var anchors: [ObjectIdentifier: (window: () -> NSWindow?, rect: NSRect)] = [:]

    /// `onPage`: the header of the page over the Notchi window, which stands
    /// in for the window's own while it is up.
    func setAnchor(_ rect: NSRect, in window: NSWindow, onPage: Bool = false) {
        if onPage {
            pageAnchor = ({ [weak window] in window }, rect)
            return
        }
        anchors[ObjectIdentifier(window)] = ({ [weak window] in window }, rect)
    }

    func clearAnchor(in window: NSWindow) {
        anchors.removeValue(forKey: ObjectIdentifier(window))
    }

    /// The toast's frame for this page: under the card's header row, its
    /// right edge on the row's and as wide as the row at most; or 16 pt in
    /// from the top end of the screen.
    private func toastFrame(height: CGFloat, page: NSWindow?) -> NSRect {
        if let page,
           let anchor = [WorkspacePages.shared.page == nil ? nil : pageAnchor, anchors[ObjectIdentifier(page)]]
            .compactMap({ $0 }).first(where: { $0.window() === page }) {
            let row = anchor.rect
            let width = min(Spec.width, row.width)
            return NSRect(x: row.maxX - width, y: row.minY - 8 - height, width: width, height: height)
        }
        let screen = page?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        return NSRect(x: visible.maxX - Spec.offset - Spec.width, y: visible.maxY - Spec.offset - height,
                      width: Spec.width, height: height)
    }
    private var hideTask: Task<Void, Never>?
    private var generation = 0

    private init() {}

    /// The Notchi window a toast stands in: the key one if it is ours,
    /// otherwise the frontmost visible one.
    private func page() -> NSWindow? {
        if let key = NSApp.keyWindow, key !== panel, key.isVisible { return key }
        return NSApp.orderedWindows.first { $0 !== panel && $0.isVisible && $0.frame.width > 200 && $0.alphaValue > 0 }
    }

    func show(_ item: GlassToastItem) {
        generation += 1
        let gen = generation
        hideTask?.cancel()
        let page = page()
        let panel = self.panel ?? makePanel()
        self.panel = panel

        state.leaving = false
        state.shown = false
        state.item = item
        home = nil

        let host = panel.contentView!
        host.layoutSubtreeIfNeeded()
        // The view pads the toast 8 pt on every side for its shadow and the
        // corner button; the frame below is the toast's own.
        let toast = toastFrame(height: max(52, host.fittingSize.height - 16), page: page)
        panel.setFrame(toast.insetBy(dx: -8, dy: -8), display: false)
        panel.level = max(page?.level ?? .floating, .floating) + 1
        panel.orderFrontRegardless()

        // The page leans in towards the middle of where the toast will stand.
        if let page, let content = page.contentView {
            DispatchQueue.main.asyncAfter(deadline: .now() + Spec.leadMs / 1000) { [weak self] in
                guard let self, self.generation == gen else { return }
                let mid = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
                let inWindow = page.convertPoint(fromScreen: mid)
                let local = content.convert(inWindow, from: nil)
                let origin = CGPoint(x: local.x,
                                     y: content.isFlipped ? local.y : content.bounds.height - local.y)
                let ripple = LiquidGlassGatherView(frame: content.bounds)
                ripple.autoresizingMask = [.width, .height]
                content.addSubview(ripple, positioned: .above, relativeTo: nil)
                ripple.trigger(at: origin, sourceView: content, haze: Spec.hazeArrive)
            }
        }
        // The toast comes up once the lean is half done.
        DispatchQueue.main.asyncAfter(deadline: .now() + (page == nil ? 0 : Spec.waitMs / 1000)) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.state.shown = true
            self.scheduleHide(gen)
        }
    }

    private func scheduleHide(_ gen: Int) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Spec.hold * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            if self.state.hovering { return self.scheduleHide(gen) }
            self.dismiss()
        }
    }

    func dismiss() {
        let gen = generation
        hideTask?.cancel()
        state.leaving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Spec.leave + 0.05) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.panel?.orderOut(nil)
            self.state.item = nil
            self.state.shown = false
            self.state.leaving = false
        }
    }

    /// The panel under a drag, `by` from where the toast stands. Let go far enough, it goes on
    /// that way and closes (0.3 s, cubic-bezier(.32,.72,0,1)); else it is back in 0.45 s
    /// (cubic-bezier(.22,1,.36,1)), as MOTION has them.
    private func swipe(_ by: CGSize, ended: Bool) {
        guard let panel else { return }
        let home = home ?? panel.frame.origin
        self.home = home
        guard ended else {
            panel.setFrameOrigin(NSPoint(x: home.x + by.width, y: home.y + by.height))
            return
        }
        let away = abs(by.width) > 60 || by.height > 30
        let to = !away ? home
            : by.width != 0 ? NSPoint(x: home.x + (by.width > 0 ? 1.1 : -1.1) * panel.frame.width, y: home.y)
            : NSPoint(x: home.x, y: home.y + panel.frame.height)
        self.home = nil
        if away { dismiss() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = away ? 0.3 : 0.45
            ctx.timingFunction = away ? CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
                : CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            // (The animator moves a window by `setFrame` alone; `setFrameOrigin` does nothing.)
            panel.animator().setFrame(NSRect(origin: to, size: panel.frame.size), display: true)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Spec.width, height: 64),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = ToastHostingView(rootView: GlassToastView(
            state: state, close: { [weak self] in self?.dismiss() },
            swipe: { [weak self] by, ended in self?.swipe(by, ended: ended) }))
        host.wantsLayer = true
        panel.contentView = host
        return panel
    }
}

/// The toast itself (GlassToast + ToastContent): the type's icon, the title
/// over its description, the action as a soft pill in the toast's own tone,
/// the close button in its corner on hover. 22 pt corners; 12 pt over and
/// under, 16 pt before, 12 pt after.
private struct GlassToastView: View {
    @ObservedObject var state: GlassToastCenter.State
    let close: () -> Void
    let swipe: (_ by: CGSize, _ ended: Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var overCorner = false
    /// Where on the screen a drag took hold.
    @State private var grabbed: NSPoint?

    /// A swipe goes one way: to a side, or up.
    private func way(_ d: CGSize) -> CGSize {
        abs(d.width) >= abs(d.height) ? CGSize(width: d.width, height: 0) : CGSize(width: 0, height: max(d.height, 0))
    }

    /// neutral-600, 300 on dark glass; under the pointer the strongest ink.
    private func cornerInk(_ dark: Bool) -> Color {
        dark ? Color(white: overCorner ? 1 : 0.83) : Color(white: overCorner ? 0.09 : 0.32)
    }

    /// Dialog's spring: mass 1, stiffness 256, damping 19.2.
    private static let arrive = Animation.interpolatingSpring(mass: 1, stiffness: 256, damping: 19.2)

    var body: some View {
        if let item = state.item {
            let dark = colorScheme == .dark
            // OPTICS `frame`: a frosted Card's corners and rim.
            let shape = LGSquircle(cornerRadius: 22)
            let ink: Color = dark ? .white : Color(white: 0.09)
            HStack(spacing: 12) {
                icon(item.kind)
                    .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)
                    if let description = item.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 14))
                            .opacity(0.7)
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let label = item.actionLabel, let action = item.action {
                    // BUTTON's `shrink-0`: the text column gives way, never the action.
                    ToastActionPill(label: label, ink: ink) {
                        action()
                        close()
                    }
                    .fixedSize()
                }
            }
            .foregroundStyle(ink)
            .padding(.vertical, 12)
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .blur(radius: state.leaving && !reduceMotion ? 10 : 0)
            .clipShape(shape)
            .background {
                shape.fill(.clear)
                    .nativeGlass(in: shape, tintOpacity: 0.6,
                                 tint: colorScheme == .dark ? .black : .white,
                                 frosted: colorScheme != .dark)
                    .overlay(shape.fill(colorScheme == .dark ? GlassMaterial.smoke(0.6) : GlassMaterial.mist(0.6)))
                    .shadow(color: .black.opacity(0.1), radius: 15, y: 10)
            }
            .overlay { LGCardFrame(cornerRadius: 22) }
            .overlay(alignment: .topLeading) {
                if state.hovering && !state.leaving {
                    Button(action: close) {
                        ToastCross()
                            .stroke(style: StrokeStyle(lineWidth: 2.75 * 10 / 24, lineCap: .round))
                            .frame(width: 10, height: 10)
                            .foregroundStyle(cornerInk(dark))
                            .frame(width: 22, height: 22)
                            .background {
                                Circle().fill(dark ? Color(white: 0.149) : .white)
                                    .shadow(color: .black.opacity(dark ? 0.3 : 0.12), radius: 3, y: 2)
                            }
                            .overlay(Circle().inset(by: -0.5)
                                .strokeBorder((dark ? Color.white.opacity(0.2) : .black.opacity(0.12)), lineWidth: 0.5))
                            .contentShape(Circle())
                    }
                    .buttonStyle(ToastPressStyle(scale: 0.92))
                    .onHover { overCorner = $0 }
                    .offset(x: -6, y: -6)
                    .transition(.opacity)
                }
            }
            .padding(8)
            .scaleEffect(reduceMotion ? 1 : state.leaving ? 1.03 : (state.shown ? 1 : 0.8))
            .animation(state.leaving ? .easeOut(duration: GlassToastCenter.Spec.leave) : Self.arrive,
                       value: state.shown)
            // The fade has a time of its own: 0.2 s in, LEAVE's out.
            .opacity(state.leaving ? 0 : (state.shown ? 1 : 0))
            .animation(.easeOut(duration: state.leaving ? GlassToastCenter.Spec.leave : 0.2), value: state.shown)
            .animation(.easeOut(duration: GlassToastCenter.Spec.leave), value: state.leaving)
            .animation(.easeOut(duration: 0.15), value: state.hovering)
            .onHover { state.hovering = $0 }
            // The toast goes along with the drag, and on the way it was thrown: its window
            // moves, so the pointer is read from the screen.
            .gesture(DragGesture(minimumDistance: 8)
                .onChanged { _ in
                    let now = NSEvent.mouseLocation
                    let from = grabbed ?? now
                    grabbed = from
                    swipe(way(CGSize(width: now.x - from.x, height: now.y - from.y)), false)
                }
                .onEnded { _ in
                    let now = NSEvent.mouseLocation
                    let from = grabbed ?? now
                    grabbed = nil
                    swipe(way(CGSize(width: now.x - from.x, height: now.y - from.y)), true)
                })
        }
    }

    @ViewBuilder
    private func icon(_ kind: GlassToastItem.Kind) -> some View {
        ZStack {
            // r 9 and a stroke of 2 in a 24 box, drawn 20 pt across.
            Circle().stroke(lineWidth: 1.67).opacity(0.35).padding(2.5)
            Path { p in
                if kind == .success {
                    p.move(to: CGPoint(x: 6.67, y: 10.42))
                    p.addLine(to: CGPoint(x: 8.96, y: 12.71))
                    p.addLine(to: CGPoint(x: 13.33, y: 7.92))
                } else {
                    p.move(to: CGPoint(x: 7.5, y: 7.5)); p.addLine(to: CGPoint(x: 12.5, y: 12.5))
                    p.move(to: CGPoint(x: 12.5, y: 7.5)); p.addLine(to: CGPoint(x: 7.5, y: 12.5))
                }
            }
            // `glass-draw`: the check draws itself, 0.42 s after 0.12.
            .trim(from: 0, to: kind == .success && !reduceMotion && !state.shown ? 0 : 1)
            .stroke(style: StrokeStyle(lineWidth: 1.67, lineCap: .round, lineJoin: .round))
            .animation(state.shown ? .timingCurve(0.65, 0, 0.35, 1, duration: 0.42).delay(0.12) : nil, value: state.shown)
        }
    }
}

#if DEBUG
/// Off-screen pictures: a toast where it stands.
struct GlassToastStill: View {
    let item: GlassToastItem
    var hovering = false
    var body: some View {
        let state = GlassToastCenter.State()
        state.item = item
        state.shown = true
        state.hovering = hovering
        return GlassToastView(state: state, close: {}, swipe: { _, _ in }).frame(width: 376)
    }
}
#endif

/// glass-toast.tsx BUTTON + GlassToastAction: 32 pt tall, 14 pt in, 13 pt
/// semibold, the toast's own colour at 10% (15% on hover), 97% when pressed.
private struct ToastActionPill: View {
    let label: String
    let ink: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(Capsule().fill(ink.opacity(hovering ? 0.15 : 0.10)))
                .contentShape(Capsule())
        }
        .buttonStyle(ToastPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// The corner button's cross: `M6 6l12 12M18 6L6 18` in a 24 box.
private struct ToastCross: Shape {
    func path(in rect: CGRect) -> Path {
        let k = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: 6 * k, y: 6 * k)); p.addLine(to: CGPoint(x: 18 * k, y: 18 * k))
        p.move(to: CGPoint(x: 18 * k, y: 6 * k)); p.addLine(to: CGPoint(x: 6 * k, y: 18 * k))
        return p
    }
}

private struct ToastPressStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// Marks where the top-right card's toasts stand (`GlassToastCenter`): put
/// on the card's header row.
struct GlassToastAnchor: NSViewRepresentable {
    var onPage = false

    final class Probe: NSView {
        var onPage = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); report() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); report() }
        override func setFrameOrigin(_ newOrigin: NSPoint) { super.setFrameOrigin(newOrigin); report() }
        func report() {
            guard let window else { return }
            let rect = window.convertToScreen(convert(bounds, to: nil))
            MainActor.assumeIsolated { GlassToastCenter.shared.setAnchor(rect, in: window, onPage: onPage) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onPage = onPage
        return probe
    }
    func updateNSView(_ probe: Probe, context: Context) { probe.report() }
}
