import AppKit
import SwiftUI

/// A page the Notchi window shows over its conversation. Settings, release
/// notes (a page of Settings) and the conversation history have no windows of
/// their own: every request for one goes to
/// `WorkspaceWindowController.present(model:page:)`.
enum WorkspacePage: Equatable {
    case settings
    case history
}

/// Which page is up. Only the Notchi window reads it, so it is not a flag on
/// `NotchModel`, which every surface would see.
@MainActor
final class WorkspacePages: ObservableObject {
    static let shared = WorkspacePages()
    @Published fileprivate(set) var page: WorkspacePage?
    private init() {}
}

enum WorkspacePageMetrics {
    static let maxHeight: CGFloat = 780
    static let radius: CGFloat = 16
    /// Least space beside the card, and above and below it.
    static let sideMargin: CGFloat = 24
    static let verticalMargin: CGFloat = 32
    /// The window grows to this while a page is up; Settings needs the room.
    static let minWindowSize = NSSize(width: 760, height: 640)
    /// The card's title row.
    static let headerHeight: CGFloat = 52
}

// MARK: - The layer over the conversation

/// The dimmed conversation and the card on it. The page is hosted apart from
/// the conversation, so a reply streaming under it does not lay it out again.
@MainActor
final class WorkspacePageLayer: NSView {
    private let scrim = Scrim()
    private let card = Card()
    private let clip = NSView()
    private var content: NSView?
    private var generation = 0

    var onDismiss: (() -> Void)? {
        get { scrim.onClick }
        set { scrim.onClick = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        scrim.wantsLayer = true
        scrim.isInsideCard = { [weak self] point in
            self?.card.frame.contains(point) == true
        }
        card.wantsLayer = true
        card.shadow = NSShadow()
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.28
        card.layer?.shadowRadius = 28
        card.layer?.shadowOffset = CGSize(width: 0, height: -10)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = WorkspacePageMetrics.radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        card.addSubview(clip)
        addSubview(scrim)
        addSubview(card)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tintScrim()
    }

    private func tintScrim() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        card.layer?.shadowOpacity = dark ? 0.28 : 0.14
        // In dark mode the card and the dimmed window are close in tone.
        clip.layer?.borderWidth = dark ? 1 : 0
        clip.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.5 : 0.16).cgColor
    }

    override func layout() {
        super.layout()
        scrim.frame = bounds
        let m = WorkspacePageMetrics.self
        let width = min(SettingsMetrics.windowWidth, bounds.width - m.sideMargin * 2)
        let x = ((bounds.width - width) / 2).rounded()
        // A card that reaches the traffic lights' corner starts under them.
        let underLights = x < WorkspaceMetrics.trafficLightsWidth + 8
        let top = underLights ? WorkspaceMetrics.titlebarHeight : m.verticalMargin
        let bottom = underLights ? m.sideMargin : m.verticalMargin
        let room = bounds.height - top - bottom
        let height = min(m.maxHeight, room)
        card.frame = NSRect(x: x, y: (top + (room - height) / 2).rounded(), width: width, height: height)
        clip.frame = card.bounds
        content?.frame = clip.bounds
        card.layer?.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: m.radius,
                                        cornerHeight: m.radius, transform: nil)
    }

    /// Puts `view` on the card. A page already up is replaced in place.
    func show(_ view: NSView, animated: Bool) {
        generation += 1
        let fresh = isHidden || content == nil
        if content !== view {
            content?.removeFromSuperview()
            content = view
            view.autoresizingMask = [.width, .height]
            clip.addSubview(view)
        }
        isHidden = false
        tintScrim()
        needsLayout = true
        layoutSubtreeIfNeeded()
        // Asked for while the last one is still fading out: up again from there.
        let shown = fresh ? 0 : layer?.presentation()?.opacity ?? 1
        layer?.removeAllAnimations()
        card.layer?.removeAllAnimations()
        layer?.opacity = 1
        guard animated, shown < 1 else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = shown
        fade.toValue = 1
        fade.duration = reduceMotion ? 0.12 : 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(fade, forKey: "pageFade")
        guard fresh, !reduceMotion, let cardLayer = card.layer else { return }
        let size = cardLayer.bounds.size
        // Scaled about the card's middle, wherever AppKit put the anchor.
        let dx = size.width * (0.5 - cardLayer.anchorPoint.x)
        let dy = size.height * (0.5 - cardLayer.anchorPoint.y)
        var start = CATransform3DMakeTranslation(dx, dy, 0)
        start = CATransform3DScale(start, 0.97, 0.97, 1)
        start = CATransform3DTranslate(start, -dx, -dy, 0)
        let settle = CABasicAnimation(keyPath: "transform")
        settle.fromValue = NSValue(caTransform3D: start)
        settle.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        settle.duration = 0.22
        settle.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
        cardLayer.add(settle, forKey: "pageSettle")
    }

    func hide(animated: Bool) {
        generation += 1
        let gen = generation
        let finish = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.content?.removeFromSuperview()
            self.content = nil
            self.isHidden = true
            self.layer?.opacity = 1
        }
        guard animated, let layer else { return finish() }
        let fade = CABasicAnimation(keyPath: "opacity")
        // Closed while still coming in: out from there.
        fade.fromValue = layer.presentation()?.opacity ?? 1
        fade.toValue = 0
        fade.duration = 0.14
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.opacity = 0
        layer.add(fade, forKey: "pageFade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: finish)
    }

    /// Clicks go to the conversation again as soon as the page starts leaving.
    override func hitTest(_ point: NSPoint) -> NSView? {
        layer?.opacity == 0 ? nil : super.hitTest(point)
    }

    /// Card container: absorbs unhandled clicks inside the card so blank areas
    /// in SwiftUI content never fall through to the scrim behind it.
    private final class Card: NSView {
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, frame.contains(point) else { return nil }
            return super.hitTest(point) ?? self
        }

        override func mouseDown(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func scrollWheel(with event: NSEvent) {}
    }

    /// The dim. A click closes the page; over the titlebar row it moves the
    /// window, as the row under it does.
    private final class Scrim: NSView {
        var onClick: (() -> Void)?
        var isInsideCard: ((NSPoint) -> Bool)?

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
        override func scrollWheel(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if isInsideCard?(point) == true { return }
            guard point.y < WorkspaceMetrics.titlebarHeight else {
                onClick?()
                return
            }
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero,
                                           options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                           owner: self))
        }
        override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    }
}

// MARK: - The pages

/// The card's title row: the page's name, whatever the page adds, and ×.
struct WorkspacePageHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            StandaloneWindowTitle(text: title)
            Spacer(minLength: 0)
            accessory
            GlassSegmentCluster(segments: [
                .init(tooltip: L("page.close"),
                      action: { WorkspaceWindowController.shared.closePage() }) {
                    Image(icon: "xmark")
                        .sfFont(Tokens.TypeSize.meta, weight: .semibold)
                },
            ])
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .frame(height: WorkspacePageMetrics.headerHeight)
        .background(GlassToastAnchor(onPage: true))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Tokens.hairline).frame(height: 1)
        }
    }
}

/// The card's own surface: opaque, in the accent's glass colours.
private struct WorkspacePageSurface: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var look = AppearanceStore.shared

    var body: some View {
        Color(nsColor: colorScheme == .light ? look.palette.pageLight : look.palette.smoke)
            .overlay(AccentGlow())
    }
}

@MainActor
enum WorkspacePageContent {
    /// `root` hosted for the card. The card overlaps the titlebar's rows, whose
    /// safe area would push the content down.
    static func host<V: View>(_ root: V) -> NSView {
        let view = NSHostingView(rootView: root
            .background(WorkspacePageSurface())
            .contentShape(Rectangle())
            .environment(\.inNotchiWindow, true)
            .environmentObject(Localization.shared)
            .notchTooltipClipBox())
        view.sizingOptions = []
        view.safeAreaRegions = []
        return view
    }

    static func settings(model: NotchModel) -> NSView { host(SettingsPageRoot(model: model)) }

    static func history(model: NotchModel, search: HistoryArchiveSearch) -> NSView {
        host(HistoryArchiveView(model: model, search: search)
            .background(WorkspacePageSurface())
            .followsAppLook())
    }
}

/// Settings sized to the card: the pane takes the height left under the header.
private struct SettingsPageRoot: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        GeometryReader { proxy in
            let pad = NotchBody.panelPadding
            let pane = max(200, proxy.size.height - InlineSettingsView.windowChrome)
            InlineSettingsView(model: model)
                .environment(\.settingsWindowPaneHeight, pane)
                .padding(.horizontal, pad)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

// MARK: - Opening and closing

extension WorkspaceWindowController {
    var page: WorkspacePage? { WorkspacePages.shared.page }

    /// Puts `page` over the conversation in `window`.
    func showPage(_ page: WorkspacePage, in window: NSWindow, model: NotchModel, focusSearch: Bool) {
        guard let layer = pageLayer else { return }
        let view: NSView
        switch page {
        case .settings:
            // Kept for a while after it closes (`releaseClosedPage`): building
            // Settings the first time takes a second or two.
            let kept = settingsView ?? WorkspacePageContent.settings(model: model)
            settingsView = kept
            view = kept
        case .history:
            if self.page == .history, let current = historyView {
                view = current
            } else {
                historySearch.query = ""
                view = WorkspacePageContent.history(model: model, search: historySearch)
                historyView = view
            }
            if focusSearch { historySearch.focusRequest += 1 }
        }
        let wasUp = self.page != nil
        WorkspacePages.shared.page = page
        if page != .history { historyView = nil }
        if !wasUp { growForPage(window) }
        window.makeFirstResponder(nil)
        layer.show(view, animated: true)
    }

    /// × , Esc, ⌘W and a click beside the card. Only the page goes: the window
    /// stays, whatever it was opened for.
    func closePage() {
        guard page != nil else { return }
        dropPage(animated: true)
        pageModel?.requestInputFocus()
    }

    /// Takes the page down without a word to the conversation.
    func dropPage(animated: Bool) {
        guard page != nil else { return }
        nsWindow?.makeFirstResponder(nil)
        WorkspacePages.shared.page = nil
        historyView = nil
        pageClosedAt = CACurrentMediaTime()
        releaseClosedPage()
        pageLayer?.hide(animated: animated)
        restoreAfterPage()
    }

    /// Settings, closed for `pageKeep`, goes: its views and pictures are some
    /// 25 MB. `now`: at once, when the system is short of memory.
    func releaseClosedPage(now: Bool = false) {
        guard page != .settings, settingsView != nil else { return }
        let left = now ? 0 : Self.pageKeep - (CACurrentMediaTime() - pageClosedAt)
        guard left > 0 else {
            settingsView = nil
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + left + 1) { [weak self] in self?.releaseClosedPage() }
    }

    private static let pageKeep: CFTimeInterval = 300

    /// The window's Esc, arrows and ⌘F while a page is up. They come through
    /// `performKeyEquivalent`, after an open menu's own monitor had them.
    func handlePageKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let page, event.type == .keyDown, !ShortcutRecording.isActive else { return false }
        if AppShortcutStore.matches(.filter, event: event) {
            switch page {
            case .history: historySearch.focusRequest += 1
            case .settings: NotificationCenter.default.post(name: .settingsSearchRequested, object: nil)
            }
            return true
        }
        // A key pressed while an input method is composing belongs to the input
        // method.
        guard event.isPlainKey, !window.isComposingText else { return false }
        switch event.keyCode {
        case 123: return ImageLightboxCenter.shared.step(-1, in: window)
        case 124: return ImageLightboxCenter.shared.step(1, in: window)
        case 53:
            escapePage(page, in: window)
            return true
        default: return false
        }
    }

    /// One step out: an image or a confirmation, the search, a sub-page, then
    /// the page itself.
    private func escapePage(_ page: WorkspacePage, in window: NSWindow) {
        if ImageLightboxCenter.shared.dismiss(in: window) { return }
        if LinkGate.shared.cancel(in: window) { return }
        if let model = pageModel, model.confirmingDisconnect {
            model.confirmingDisconnect = false
            return
        }
        if MCPConnectorAuth.shared.pendingThirdPartyConsent != nil {
            MCPConnectorAuth.shared.pendingThirdPartyConsent = nil
            return
        }
        if page == .history, !historySearch.query.isEmpty {
            historySearch.query = ""
            return
        }
        if window.firstResponder is NSText {
            window.makeFirstResponder(nil)
            return
        }
        if page == .settings, let model = pageModel,
           let parent = InlineSettingsView.Section(rawValue: model.settingsSection)?.parent {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.settingsSection = parent.rawValue
            }
            return
        }
        closePage()
    }

    // MARK: Room for the card

    func growForPage(_ window: NSWindow) {
        let least = WorkspacePageMetrics.minWindowSize
        window.minSize = least
        let old = window.frame
        guard old.width < least.width || old.height < least.height else { return }
        sizeBeforePage = old.size
        resize(window, to: NSSize(width: max(old.width, least.width), height: max(old.height, least.height)))
    }

    private func restoreAfterPage() {
        guard let window = nsWindow else { return }
        window.minSize = WorkspaceMetrics.minSize
        guard let size = sizeBeforePage else { return }
        sizeBeforePage = nil
        resize(window, to: size)
    }

    /// Keeps the top-left corner, and the window on its screen.
    private func resize(_ window: NSWindow, to size: NSSize) {
        var frame = window.frame
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        if let visible = window.screen?.visibleFrame {
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - size.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - size.height))
        }
        window.setFrame(frame, display: true)
    }
}
