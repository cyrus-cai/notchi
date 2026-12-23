import AppKit
import QuartzCore
import SwiftUI

/// The menu bar item — the app's only always-visible affordance besides the
/// notch itself. Notch is an `.accessory` app with no Dock icon by default, so
/// without it the only way in is hovering the notch or the summon shortcut.
///
/// Layout follows the usual menu-bar utility convention: the two or three
/// things you actually come here to *do* on top, the one setting you flip most
/// often as a submenu, then the housekeeping block (version / what's new /
/// update) and Quit. Nothing here is a feature of its own — every item routes
/// into a path the panel already owns, so the menu can never drift from the app.
///
/// One click on the icon opens or closes the top-right card (`Actions.toggleCard`).
/// A right-click or control-click shows the menu; a double-click pins the card.
///
/// The menu is rebuilt on every open (`menuNeedsUpdate`) rather than held live:
/// the model list, the update phase and the interface language all change under
/// it, and a rebuild is microseconds against a user-initiated click.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    /// What the menu can ask the app to do. Injected by `AppDelegate` so the
    /// display-resolution logic (which screen a summoned panel lands on) stays
    /// in one place instead of being reimplemented here.
    struct Actions {
        var toggleCard: () -> Void
        var closeCard: () -> Void
        /// Open the card if it is closed and pin it.
        var pinCard: () -> Void
        /// Open the Notchi window with the conversation in it.
        var openWindow: () -> Void
        var openNotch: () -> Void
        var openHistory: () -> Void
        var openSettings: () -> Void
        var openModelSettings: () -> Void
        var openWhatsNew: () -> Void
        var checkForUpdates: () -> Void
        /// The Force Touch pause. While it runs the gesture's own popup — where it
        /// was turned off — can't be summoned, so this menu is the only place it can
        /// be brought back early, which is why it reports the window, offers the way
        /// out, and stays installed for the duration (see `apply`).
        var isForceTouchDisabled: () -> Bool
        var forceTouchResumesAt: () -> Date?
        var resumeForceTouch: () -> Void
        /// True while a screen's panel sits in the top-right corner (a Dynamic
        /// Island screen). That panel has no resting island to hover, so this
        /// item and the summon shortcut are the only ways to open it.
        var isRequired: () -> Bool
    }

    private enum ImageState: Equatable {
        case staticMark
        case staticFace
        case blankFace
    }

    private var statusItem: NSStatusItem?
    private let actions: Actions
    /// Cached static icons so `apply()` / `stopAnimation()` never re-renders or
    /// re-assigns `button.image` when the displayed style hasn't changed.
    private static let staticMarkIcon = statusIcon(.mark)
    private static let staticFaceIcon = statusIcon(.face)
    private var appliedImageState: ImageState?
    /// The mood of the work running now, nil when idle. With the face style
    /// the eyes play it, the same forms the resting notch's NotchiMark plays.
    private var workMood: NotchiMark.Mood?
    /// Ticks while the eyes move, at `eyeFrameRate`.
    private var displayLink: CADisplayLink?
    /// The eyes' frame rate.
    private static let eyeFrameRate: Float = 20
    /// The blobs last drawn, so an unchanged frame draws nothing.
    private var lastBlobs: [NotchiBlob]?
    /// While the eyes move they are a layer on the button, filled with the
    /// menu bar's label color through a mask of the current frame. Setting
    /// `button.image` every frame made AppKit redraw the status item for each
    /// screen's menu bar on the main thread; a new mask image only changes the
    /// layer's contents. The button holds a blank image of the same size so
    /// its width does not change.
    private var eyesLayer: CALayer?
    private var eyesMask: CALayer?
    private var eyesAppearance: NSAppearance.Name?
    /// Carries the eyes from their last frame back to rest when the work ends.
    private let outro = NotchiOutro()
    /// When the last left click landed, to tell a double-click from a single one.
    private var lastClickAt: TimeInterval?
    /// Watches presses on the screen's top pixel row (`topEdgePress`).
    private var topEdgeMonitor: Any?
    /// Pauses the 20 Hz eye animation while the menu bar icon is occluded/hidden.
    private var occlusionObserver: NSObjectProtocol?

    init(actions: Actions) {
        self.actions = actions
        super.init()
    }

    /// The status item's frame on screen, nil while it is not installed. The
    /// menu bar chat hangs under it.
    var statusItemFrame: NSRect? {
        guard let window = statusItem?.button?.window, window.isVisible else { return nil }
        return window.frame
    }

    // MARK: - Presence

    /// Create or tear down the status item to match the persisted setting — with
    /// two overrides: while Force Touch is paused the icon stays, because it is the
    /// only place the gesture can be brought back before the window is up; and
    /// while a corner panel exists (`Actions.isRequired`).
    func apply() {
        if MenuBarIconVisibility.current == .shown || actions.isForceTouchDisabled()
            || actions.isRequired() {
            install()
            if eyesLayer == nil {
                setButtonImage(MenuBarIconStyle.current == .face ? .staticFace : .staticMark)
            } else {
                setButtonImage(.blankFace)
            }
        } else {
            remove()
        }
        updateAnimation()
    }

    private func setButtonImage(_ state: ImageState) {
        guard appliedImageState != state, let button = statusItem?.button else { return }
        appliedImageState = state
        switch state {
        case .staticMark: button.image = Self.staticMarkIcon
        case .staticFace: button.image = Self.staticFaceIcon
        case .blankFace:  button.image = Self.blankFaceIcon
        }
    }

    /// Called whenever the notch's work changes: a round or an agent run
    /// starts, changes what it is doing, or ends.
    func setWork(_ mood: NotchiMark.Mood?) {
        guard mood != workMood else { return }
        workMood = mood
        updateAnimation()
    }

    private func updateAnimation() {
        let windowVisible = statusItem?.button?.window.map {
            $0.isVisible && $0.occlusionState.contains(.visible)
        } ?? false
        let canAnimate = statusItem != nil
            && MenuBarIconStyle.current == .face
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && windowVisible
        if canAnimate && workMood != nil {
            guard displayLink == nil, let button = statusItem?.button else { return }
            let link = button.displayLink(target: self, selector: #selector(tick))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: Self.eyeFrameRate, maximum: Self.eyeFrameRate,
                preferred: Self.eyeFrameRate)
            // .common keeps it running while the menu is open.
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !canAnimate {
            stopAnimation()
        }
        // Work ended with the eyes moving: the link keeps running until the
        // eyes have settled back to rest (`tick`).
    }

    private func stopAnimation() {
        guard let link = displayLink else { return }
        link.invalidate()
        displayLink = nil
        lastBlobs = nil
        removeEyesLayer()
        setButtonImage(MenuBarIconStyle.current == .face ? .staticFace : .staticMark)
    }

    @objc private func tick() {
        let t = Date.timeIntervalSinceReferenceDate
        let mood = workMood
        let blobs = outro.blobs(at: t, finale: mood == nil ? .rest : nil) {
            NotchiDirector.work.blobs(at: t, mood: mood ?? .composing)
        }
        if blobs != lastBlobs {
            lastBlobs = blobs
            showEyes(blobs)
        }
        if mood == nil && outro.isSettled { stopAnimation() }
    }

    private func showEyes(_ blobs: [NotchiBlob]) {
        guard let button = statusItem?.button else { return }
        if eyesLayer == nil {
            button.wantsLayer = true
            guard let host = button.layer else { return }
            setButtonImage(.blankFace)
            let tint = CALayer()
            let mask = CALayer()
            let size = Self.faceSize
            tint.frame = CGRect(x: ((button.bounds.width - size.width) / 2).rounded(),
                                y: ((button.bounds.height - size.height) / 2).rounded(),
                                width: size.width, height: size.height)
            tint.autoresizingMask = [.layerMinXMargin, .layerMaxXMargin,
                                     .layerMinYMargin, .layerMaxYMargin]
            mask.frame = tint.bounds
            tint.mask = mask
            host.addSublayer(tint)
            eyesLayer = tint
            eyesMask = mask
            eyesAppearance = nil
        }
        guard let tint = eyesLayer, let mask = eyesMask else { return }
        let scale = button.window?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let appearance = button.effectiveAppearance
        if appearance.name != eyesAppearance {
            eyesAppearance = appearance.name
            appearance.performAsCurrentDrawingAppearance {
                tint.backgroundColor = NSColor.labelColor.cgColor
            }
        }
        mask.contentsScale = scale
        mask.contents = Self.faceMask(blobs, scale: scale)
        CATransaction.commit()
    }

    private func removeEyesLayer() {
        eyesLayer?.removeFromSuperlayer()
        eyesLayer = nil
        eyesMask = nil
        eyesAppearance = nil
    }

    private func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.toolTip = "Notchi"
            button.setAccessibilityLabel("Notchi")
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        statusItem = item
        setButtonImage(MenuBarIconStyle.current == .face ? .staticFace : .staticMark)
        if let window = item.button?.window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateAnimation() }
            }
        }
        topEdgeMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.topEdgePress(event) }
        }
    }

    private func remove() {
        guard let item = statusItem else { return }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        if let topEdgeMonitor { NSEvent.removeMonitor(topEdgeMonitor) }
        topEdgeMonitor = nil
        removeEyesLayer()
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
        appliedImageState = nil
    }

    /// The app icon's mark, drawn at menu-bar size — the glyph alone, without the
    /// cream plate the Dock icon sits on. That's the menu bar's own convention
    /// (every system item and every well-behaved third-party one is a bare
    /// glyph), and it's the only version that survives both bars: a fixed cream
    /// plate all but disappears on a light menu bar, while a template glyph
    /// inverts with the appearance for free.
    ///
    /// Drawn rather than scaled from the PNG so it stays crisp at any scale. The
    /// geometry is lifted off the app icon, which is built on a 3×3 grid: an
    /// L covering the top-left 2×2 block plus the cell below its left half, and a
    /// dot inscribed in the bottom-right cell.
    ///
    /// Two departures from the Dock icon, both to stop it shouting: the corners
    /// are filleted, and the whole mark sits at 13pt rather than filling the
    /// bar's full content height. Hard 90° corners at 13pt, against a row of
    /// light SF Symbols, read as a black wedge louder than everything beside it.
    static func statusIcon(_ style: MenuBarIconStyle) -> NSImage {
        if style == .face { return faceIcon() }
        let side: CGFloat = 13
        let icon = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let u = rect.width / 3
            NSColor.black.setFill()
            // The L, counter-clockwise from the bottom-left. AppKit's y grows
            // upward, so the icon's top-left block is the high one. The vertex at
            // (u, u) is the inside corner, and gets an inward fillet from the same
            // tangent-arc call — no special case needed.
            let corners: [NSPoint] = [
                NSPoint(x: 0, y: 0), NSPoint(x: u, y: 0), NSPoint(x: u, y: u),
                NSPoint(x: 2 * u, y: u), NSPoint(x: 2 * u, y: 3 * u), NSPoint(x: 0, y: 3 * u),
            ]
            let radius = u * 0.24
            let path = NSBezierPath()
            // Start mid-edge so the first arc has a full straight run to sit on.
            let last = corners[corners.count - 1]
            path.move(to: NSPoint(x: (last.x + corners[0].x) / 2,
                                  y: (last.y + corners[0].y) / 2))
            for (i, corner) in corners.enumerated() {
                path.appendArc(from: corner, to: corners[(i + 1) % corners.count],
                               radius: radius)
            }
            path.close()
            path.fill()
            NSBezierPath(ovalIn: NSRect(x: 2 * u, y: 0, width: u, height: u)).fill()
            return true
        }
        // Template: macOS paints it in the menu bar's own label color, so it reads
        // on a light bar and a dark one without shipping two assets.
        icon.isTemplate = true
        return icon
    }

    /// The face's two eyes (`NotchiEyeShape`) at menu-bar size, as a template
    /// like the mark: 10pt tall, about 18pt wide. Drawn from `NotchiBlob`s so
    /// the same image can show any frame of a `NotchiDirector` run; the canvas
    /// is 26×22pt so side-looking forms (`glance`, `ponder`, `roll`, up to
    /// ±12.25pt) never clip horizontally and the item keeps a constant width.
    private static let faceSize = CGSize(width: 26, height: 22)

    private static func faceIcon(_ blobs: [NotchiBlob] = NotchiForm.restingEyes) -> NSImage {
        let icon = NSImage(size: faceSize, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawFace(blobs, in: ctx, rect: rect)
            return true
        }
        icon.isTemplate = true
        return icon
    }

    /// Holds the face's width in the button while the eyes layer draws them.
    private static let blankFaceIcon: NSImage = {
        let icon = NSImage(size: faceSize, flipped: false) { _ in true }
        icon.isTemplate = true
        return icon
    }()

    /// One frame of the face as an alpha mask for the eyes layer.
    private static func faceMask(_ blobs: [NotchiBlob], scale: CGFloat) -> CGImage? {
        let w = Int(faceSize.width * scale), h = Int(faceSize.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
        // A bitmap CGContext always has y growing upward, while CALayer always
        // displays a CGImage top-to-bottom (row 0 at top) regardless of
        // `contentsAreFlipped()`. Always flip the context into y-down space so
        // the menu-bar face matches `NotchiMark` instead of mirroring vertically.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: scale, y: scale)
        drawFace(blobs, in: ctx, rect: CGRect(origin: .zero, size: faceSize))
        return ctx.makeImage()
    }

    /// The shapes, y-down, in black at each shape's alpha.
    private static func drawFace(_ blobs: [NotchiBlob], in ctx: CGContext, rect: CGRect) {
        let unit: CGFloat = 10
        let c = CGPoint(x: rect.midX, y: rect.midY)
        for b in blobs.sorted(by: { $0.z < $1.z }) {
            let w = CGFloat(b.w) * unit, h = CGFloat(b.h) * unit
            guard w > 0.05, h * CGFloat(b.squash) > 0.05, b.alpha > 0.01 else { continue }
            let shape = b.path(unit: unit)
            let move = CGAffineTransform(translationX: c.x + CGFloat(b.x) * unit,
                                         y: c.y + CGFloat(b.y) * unit)
                .rotated(by: CGFloat(b.rot))
            ctx.addPath(shape.applying(move).cgPath)
            ctx.setFillColor(NSColor.black.withAlphaComponent(b.alpha).cgColor)
            ctx.fillPath()
        }
    }

    // MARK: - Clicks

    /// The first click acts at once, so a single click has no double-click delay.
    /// The second click of a double-click keeps the card open and pins it. The
    /// menu is on right-click and control-click only.
    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return handleClick(right: false) }
        handleClick(right: event.type == .rightMouseDown || event.type == .rightMouseUp
                    || event.modifierFlags.contains(.control))
    }

    /// The system menu bar (MenuBarAgent) owns the top pixel row of the whole
    /// bar, above every third-party item. A press with the pointer pushed
    /// against the screen's top edge lands there and never reaches the button,
    /// so it is taken as a press on the item when it falls inside the item's
    /// horizontal span. The item sits the same distance from the right edge
    /// on every screen's menu bar.
    private func topEdgePress(_ event: NSEvent) {
        guard let window = statusItem?.button?.window, window.isVisible,
              let itemScreen = window.screen else { return }
        let p = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: {
            $0.frame.minX <= p.x && p.x < $0.frame.maxX
                && $0.frame.minY <= p.y && p.y <= $0.frame.maxY
        }), p.y >= screen.frame.maxY - 1 else { return }
        let maxX = screen.frame.maxX - (itemScreen.frame.maxX - window.frame.maxX)
        guard p.x >= maxX - window.frame.width, p.x < maxX else { return }
        handleClick(right: event.type == .rightMouseDown || event.modifierFlags.contains(.control))
    }

    private func handleClick(right: Bool) {
        if right {
            showMenu()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastClickAt, now - last <= NSEvent.doubleClickInterval {
            lastClickAt = nil
            actions.pinCard()
        } else {
            lastClickAt = now
            actions.toggleCard()
        }
    }

    /// A status item with a `menu` opens it on every click, so the menu is
    /// attached only for this call. `performClick` returns when the menu closes.
    private func showMenu() {
        guard let item = statusItem, let button = item.button else { return }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // What you came here to do.
        menu.addItem(item(L("menuBar.open"), #selector(openNotch)))
        if NotchModel.workspaceEnabled {
            menu.addItem(item(MenuBarChat.bare(L("detached.open")), #selector(openWindow)))
        }
        menu.addItem(item(L("menuBar.history"), #selector(openHistory)))

        menu.addItem(.separator())

        // A running Force Touch pause. This is the only place it can be ended
        // early — the popup that owns the chip is exactly what is not opening —
        // so the row says when it comes back and offers to do it now.
        if actions.isForceTouchDisabled() {
            let status = NSMenuItem(
                title: L("disable.menuBar.status", Self.timeString(actions.forceTouchResumesAt())),
                action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(item(L("disable.menuBar.resume"), #selector(resumeForceTouch)))
        }

        let settings = item(L("menuBar.settings"), #selector(openSettings))
        settings.keyEquivalent = ","
        settings.keyEquivalentModifierMask = [.command]
        menu.addItem(settings)

        menu.addItem(.separator())

        // Housekeeping: which build this is, what changed, is there a newer one.
        let version = NSMenuItem(
            title: L("menuBar.version", UpdaterService.currentVersion),
            action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(item(L("menuBar.whatsNew"), #selector(openWhatsNew)))
        // A pending update takes over the check row — the menu is where a user
        // who never opens Settings would find out at all.
        if case .available(let latest) = UpdaterService.shared.phase {
            menu.addItem(item(L("menuBar.update", latest), #selector(checkForUpdates)))
        } else {
            menu.addItem(item(L("menuBar.checkUpdates"), #selector(checkForUpdates)))
        }

        menu.addItem(.separator())

        let quit = item(L("menuBar.quit"), #selector(quit))
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = [.command]
        menu.addItem(quit)
    }

    /// When the pause lapses, in the user's own short time format ("3:45 PM").
    private static func timeString(_ date: Date?) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date ?? Date())
    }

    /// Menu items are built with `target = self` explicitly: a status-item menu
    /// has no responder chain to walk, so an untargeted action would simply be
    /// disabled.
    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func openNotch() { actions.openNotch() }
    @objc private func openWindow() { actions.openWindow() }
    @objc private func openHistory() { actions.openHistory() }
    @objc private func openSettings() { actions.openSettings() }
    @objc private func openModelSettings() { actions.openModelSettings() }
    @objc private func openWhatsNew() { actions.openWhatsNew() }
    @objc private func checkForUpdates() { actions.checkForUpdates() }
    @objc private func resumeForceTouch() { actions.resumeForceTouch() }

    @objc private func quit() { NSApp.terminate(nil) }
}

/// Whether the app puts an icon in the menu bar — persisted in `UserDefaults`,
/// toggled in Settings → General, consumed by `AppDelegate` via
/// `MenuBarController`. Shown by default: with no Dock icon and no app menu, it
/// is the only handle on the app that doesn't depend on remembering a shortcut
/// or on the notch being reachable. Users who want the bar clean can hide it —
/// the notch and the summon shortcut still work.
enum MenuBarIconVisibility: String, CaseIterable, Identifiable {
    case shown
    case hidden

    var id: String { rawValue }

    /// Reuses the Dock row's Shown/Hidden strings — same two words, same meaning.
    var label: String {
        switch self {
        case .shown:  return L("dock.shown")
        case .hidden: return L("dock.hidden")
        }
    }

    private static let key = "menuBarIconVisibility"
    private static let menuBarModeKey = "menuBarIconVisibility.menuBarMode"

    /// 0.9.40 introduces menu bar mode: an icon that was hidden is shown once,
    /// so clicking it opens the card. Its style stays the user's, the eyes by
    /// default. Turning it off again afterwards sticks.
    static func showOnceForMenuBarMode() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: menuBarModeKey) else { return }
        defaults.set(true, forKey: menuBarModeKey)
        if current == .hidden { current = .shown }
    }
    static var current: MenuBarIconVisibility {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(MenuBarIconVisibility.init) ?? .shown
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// What the menu bar icon draws. It follows the app icon (`AppIconStyle`):
/// the face's two eyes for Eyes, the mark for the others.
enum MenuBarIconStyle {
    case mark
    case face

    static var current: MenuBarIconStyle {
        AppIconStyle.current == .eyes ? .face : .mark
    }
}

/// Where the menu bar card opens: centred under the menu bar icon, or against
/// the screen's right edge.
enum MenuBarCardPlacement: String, CaseIterable, Identifiable {
    case underIcon
    case right

    var id: String { rawValue }

    var label: String {
        switch self {
        case .underIcon: return L("menuBarCard.underIcon")
        case .right:     return L("menuBarCard.right")
        }
    }

    private static let key = "menuBarCardPlacement"
    static var current: MenuBarCardPlacement {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(MenuBarCardPlacement.init) ?? .right
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    /// Keep the old implicit `.underIcon` default for Macs that already had
    /// Notchi installed, while new installs persist `.right` on first launch
    /// so later launches (once onboarding flags are set) don't flip them back.
    static func seedDefaultForExistingInstalls() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) == nil else { return }
        let launchedBefore = defaults.bool(forKey: "onboarding_intro_done")
            || defaults.bool(forKey: "onboarding_opened_once")
            || defaults.bool(forKey: "onboarding_guide_done")
        let seeded: MenuBarCardPlacement = launchedBefore ? .underIcon : .right
        defaults.set(seeded.rawValue, forKey: key)
    }
}
