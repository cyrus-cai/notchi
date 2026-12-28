import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Notchi window: the conversation in a window of its own, with room the
/// island and the card do not have, and the Threads page docked beside it.
///
/// It is not a second copy of the conversation. The window is one more place
/// the panel's single session can be (`NotchModel.workspaceDisplay`, the way
/// the menu bar card is `menuBarCardDisplay`), so every message, menu and
/// command goes through the same model paths as in the island and the card.
/// It draws the card's own chat (`MenuBarChat`, `surface: .window`): the same
/// rows, the same composer, the same keyboard (`PanelKeyHandler`).
///
/// The session moves to the window when it opens or takes key, and moves away
/// when the island or the card is opened. When those close while the window is
/// up, the session comes back to the window. Closing the window ends it like
/// closing the island (`fullClose`, which parks the page for a reopen).
@MainActor
final class WorkspaceWindowController: NSObject, NSWindowDelegate {
    static let shared = WorkspaceWindowController()

    private var window: WorkspaceNSWindow?
    private weak var model: NotchModel?

    /// The window is on screen (it may be behind other apps' windows).
    var isVisible: Bool { window?.isVisible == true && window?.isMiniaturized == false }
    /// The window holds the keyboard in the active app.
    var isKey: Bool { window?.isKeyWindow == true && NSApp.isActive }
    /// The window itself, for the AppDelegate's key handoff.
    var nsWindow: NSWindow? { window }

    /// Set by the AppDelegate: Notchi shows in the Dock and ⌘Tab while the
    /// window is up, and returns to the Dock setting the user chose after.
    var onVisibilityChange: ((Bool) -> Void)?

    /// Set by the AppDelegate: where the window comes from as it opens.
    var handoffSource: (() -> HandoffSource)?

    struct HandoffSource {
        /// The open card's window. The island folds into the notch by itself.
        let card: NSWindow?
        /// The open card or island on screen (AppKit coordinates).
        let body: NSRect?
        /// Notchi's place on a screen without the card: the notch or the icon.
        let rest: (NSScreen) -> NSRect
        /// Takes the card off the screen: at once when it has faded into the
        /// window, otherwise it fades out where it is.
        let leave: (_ gone: Bool) -> Void
    }

    /// The opening under way (`WindowGenie`), and the card until it is off the
    /// screen.
    private var genie: WindowGenie?
    private var leaving: HandoffSource?
    private var openingVeil: NSView?
    /// The card is turning into the window and stays drawn.
    var carriesCard: Bool { leaving?.card != nil }
    /// The window has been put on a screen by a first open.
    private var placed = false

    // The page over the conversation (`WorkspacePage.swift`).
    private(set) var pageLayer: WorkspacePageLayer?
    var settingsView: NSView?
    var historyView: NSView?
    /// When a page last closed (`releaseClosedPage`).
    var pageClosedAt: CFTimeInterval = 0
    let historySearch = HistoryArchiveSearch()
    /// The window's size before it grew for a page.
    var sizeBeforePage: NSSize?
    var pageModel: NotchModel? { model }

    private override init() {}

    #if DEBUG
    /// The window's conversation for a window of `size`, as the window builds
    /// it (`WorkspaceRootView.conversation`), for `OffscreenScrollBench`.
    static func benchConversation(model: NotchModel, size: NSSize) -> (view: AnyView, size: NSSize) {
        let column = max(280, min(WorkspaceMetrics.maxColumnWidth, size.width - WorkspaceMetrics.columnMargin * 2))
        let height = size.height - WorkspaceMetrics.titlebarHeight
        let view = MenuBarChat(model: model, isOpen: true, surface: .window(width: column, height: height))
            .frame(width: column, height: height, alignment: .bottom)
        return (AnyView(view), NSSize(width: column, height: height))
    }
    #endif

    // MARK: Opening

    /// Opens the window (or brings it forward) with the conversation in it.
    /// `from` is the island's glass in screen points: a first open grows the
    /// window out of it. `page` opens over the conversation; a request without
    /// one leaves a page that is already up where it is.
    func present(model: NotchModel, from spawn: NSRect? = nil,
                 page: WorkspacePage? = nil, focusSearch: Bool = false) {
        #if DEBUG
        TMPClickProbe.log("present start")
        #endif
        self.model = model
        let source = handoffSource?()
        let resolvedSpawn = spawn ?? source?.body
            ?? NSApp.windows.first(where: { $0 is NotchPanel && $0.isVisible })?.frame
        #if DEBUG
        let isNew = window == nil
        #endif
        let window = self.window ?? makeWindow(model: model)
        let wasShown = window.isVisible && !window.isMiniaturized
        #if DEBUG
        TMPClickProbe.log("window ready new=\(isNew) shown=\(wasShown)")
        #endif
        // Out of the Dock, the system plays its own.
        let moves = !wasShown && !window.isMiniaturized
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasShown {
            endGenie()
            // Grown for the page first, so the window comes out at its final size.
            if page != nil, self.page == nil { growForPage(window) }
            if !placed { placeOnScreen(window, near: resolvedSpawn) }
            placed = true
        }
        if moves, let source, startGenie(window, from: source) {
            if source.card != nil { leaving = source }
        } else {
            source?.leave(false)
        }
        model.workspaceShown = true
        model.claimWorkspace()
        #if DEBUG
        TMPClickProbe.log("claimed")
        #endif
        if let page {
            showPage(page, in: window, model: model, focusSearch: focusSearch)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        ChatMemory.shared.willShow(window)
        bringToActiveSpace(window)
        NSApp.activate(ignoringOtherApps: true)
        if wasShown {
            window.makeKeyAndOrderFront(nil)
        } else {
            reveal(window, from: resolvedSpawn)
        }
        if !wasShown { onVisibilityChange?(true) }
        if self.page == nil { model.requestInputFocus() }
        #if DEBUG
        TMPClickProbe.log("present end")
        DispatchQueue.main.async { TMPClickProbe.log("next runloop") }
        #endif
    }

    /// Builds and lays out the window without showing it.
    func prewarm(model: NotchModel) {
        guard window == nil else { return }
        self.model = model
        #if DEBUG
        TMPClickProbe.log("prewarm start")
        #endif
        makeWindow(model: model).contentView?.layoutSubtreeIfNeeded()
        #if DEBUG
        TMPClickProbe.log("prewarm end")
        #endif
    }

    /// The summon hot key while the window holds the conversation: put away
    /// when it is in front, otherwise brought to the front.
    func toggleFromHotKey() {
        guard let window, let model else { return }
        if isKey {
            window.performClose(nil)
        } else {
            present(model: model)
        }
    }

    /// A window asked for comes to the Space the user is on. Activating it where
    /// it was would switch Spaces and take every other window off the screen.
    /// Only for this request: afterwards it stays on its Space.
    private func bringToActiveSpace(_ window: NSWindow) {
        guard window.isVisible, !window.isOnActiveSpace else { return }
        window.collectionBehavior.insert(.moveToActiveSpace)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak window] in
            window?.collectionBehavior.remove(.moveToActiveSpace)
        }
    }

    /// The island or the card has just closed while the window is up: the
    /// session comes back here, without taking the keyboard from the app the
    /// user is in. With Notchi itself in front, the keyboard comes back too.
    func reclaimAfterClose() {
        guard let model, model.workspaceShown, isVisible, !model.open else { return }
        quietReclaim = true
        defer { quietReclaim = false }
        model.claimWorkspace()
        if NSApp.isActive, NSApp.keyWindow == nil || NSApp.keyWindow is NotchPanel {
            window?.makeKey()
        }
    }

    /// True during `reclaimAfterClose`: the open that follows leaves the
    /// keyboard where it is. Read by the AppDelegate's open observer, which
    /// runs inside the open.
    private(set) var quietReclaim = false

    private func makeWindow(model: NotchModel) -> WorkspaceNSWindow {
        let window = WorkspaceNSWindow(
            contentRect: NSRect(origin: .zero, size: WorkspaceMetrics.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Notchi"
        StandaloneWindowStyle.apply(to: window, toolbar: "NotchiWindowToolbar")
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.minSize = WorkspaceMetrics.minSize
        // The green button fills the screen instead of opening a full-screen
        // Space: a Space of its own would take the window away from the
        // island and the app the user is working in.
        //
        // Stage Manager shows one app's windows at a time: an ordinary window
        // sends every other app's windows to the side when it comes forward,
        // and goes there itself when the user returns to another app.
        // `.canJoinAllApplications` puts it on the stage with whatever app is
        // there, as with Stage Manager off.
        window.collectionBehavior = [.fullScreenNone, .managed, .canJoinAllApplications]
        window.tabbingMode = .disallowed
        let content = StandaloneWindowStyle.content(
            WorkspaceSurface(presence: model.workspacePresence) {
                WorkspaceRootView(model: model, sidePage: model.sidePage)
            }
                .environmentObject(Localization.shared)
                // This window's edges are the wall its tooltips clamp to.
                .notchTooltipClipBox(),
            // The window keeps its own least size (`minSize`). Left to derive
            // one from the content, the hosting view measures the whole page on
            // each constraints pass; the measuring marks the same view as
            // changed inside that pass, and AppKit throws once it repeats.
            sizing: [])
        window.conversationView = content.subviews.first
        window.contentView = content
        let layer = WorkspacePageLayer(frame: content.bounds)
        layer.autoresizingMask = [.width, .height]
        layer.onDismiss = { [weak self] in self?.closePage() }
        content.addSubview(layer, positioned: .above, relativeTo: nil)
        pageLayer = layer
        window.delegate = self
        if !window.setFrameUsingName(WorkspaceMetrics.autosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(WorkspaceMetrics.autosaveName)
        self.window = window
        return window
    }

    /// A first open lands on the screen the island is on.
    private func placeOnScreen(_ window: NSWindow, near spawn: NSRect?) {
        guard let spawn,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(spawn) }),
              !screen.visibleFrame.intersects(window.frame) else { return }
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width - 40)
        frame.size.height = min(frame.height, visible.height - 40)
        frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
        window.setFrame(frame, display: false)
    }

    /// Grows the window from the card, or pours the window out of the notch
    /// (`WindowGenie`).
    private func startGenie(_ window: NSWindow, from source: HandoffSource) -> Bool {
        func shared(_ screen: NSScreen) -> CGFloat {
            let part = screen.frame.intersection(window.frame)
            return part.width * part.height
        }
        guard window.windowNumber > 0, let top = NSScreen.screens.first?.frame.maxY,
              let screen = NSScreen.screens.max(by: { shared($0) < shared($1) }) else { return false }
        func flipped(_ rect: NSRect) -> CGRect {
            CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        func bottle(_ window: NSWindow, _ body: NSRect) -> WindowGenie.Bottle {
            .init(number: CGWindowID(window.windowNumber), frame: flipped(window.frame),
                  body: flipped(body))
        }
        var card: WindowGenie.Bottle?
        var origin = flipped(source.rest(screen))
        if let panel = source.card, let body = source.body {
            card = bottle(panel, body)
            origin = flipped(body)
        }
        guard let genie = WindowGenie(card: card, window: bottle(window, Self.conversationFrame(in: window, page: page != nil)),
                                      origin: origin,
                                      onCardGone: { [weak self] in self?.cardIsGone() },
                                      onEnd: { [weak window] in window?.alphaValue = 1 })
        else { return false }
        window.alphaValue = 0
        if !genie.pours { openingVeil = Self.layVeil(in: window) }
        genie.begin(on: screen)
        self.genie = genie
        return true
    }

    /// Where the messages and the composer stand in `window`, on the screen.
    /// A page over them fills it.
    static func conversationFrame(in window: NSWindow, page: Bool) -> NSRect {
        guard !page else { return window.frame }
        let width = window.frame.width
        let sidebar = width >= WorkspaceMetrics.sidebarMinWindowWidth
            && UserDefaults.standard.object(forKey: "workspaceSidebarShown") as? Bool ?? true // internal-state: window layout, not a setting
        let chat = width - (sidebar ? WorkspaceMetrics.sidebarWidth : 0)
        let left = WorkspaceMetrics.conversationLeading(in: chat)
        return NSRect(x: window.frame.minX + left, y: window.frame.minY,
                      width: chat - 2 * left, height: window.frame.height)
    }

    /// The window's own colour from its first frame: its veil is part of the
    /// content, and the material alone is a mid grey in dark mode. Returns the
    /// view for `fadeInContent`.
    static func layVeil(in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        let veil = StandaloneWindowStyle.veil()
        veil.wantsLayer = true
        veil.frame = content.bounds
        veil.autoresizingMask = [.width, .height]
        content.addSubview(veil, positioned: .below, relativeTo: content.subviews.first)
        return veil
    }

    /// What is on the window comes in after the card's text has gone, over
    /// `veil`, which then leaves. Run in the render server.
    static func fadeInContent(_ window: NSWindow, veil: NSView?) {
        let buttons = window.standardWindowButton(.closeButton)?.superview
        for view in (window.contentView?.subviews ?? []) + [buttons].compactMap({ $0 }) where view !== veil {
            guard let layer = view.layer else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = WindowGenie.contentFade.duration
            fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + WindowGenie.contentFade.delay
            fade.fillMode = .backwards
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "notchiWindowContent")
        }
        if let veil {
            let leave = CABasicAnimation(keyPath: "opacity")
            leave.fromValue = 1
            leave.toValue = 0
            leave.duration = 0.2
            leave.beginTime = CACurrentMediaTime() + WindowGenie.contentFade.delay + WindowGenie.contentFade.duration
            leave.fillMode = .both
            leave.isRemovedOnCompletion = false
            veil.layer?.add(leave, forKey: "notchiWindowVeil")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { veil.removeFromSuperview() }
        }
        CATransaction.flush()
    }

    /// The card has faded into the window.
    private func cardIsGone() {
        guard let source = leaving else { return }
        leaving = nil
        source.leave(true)
        genie?.releaseCard()
    }

    /// The card is opened again before it was gone: it takes its own shape.
    func returnCard() {
        leaving = nil
        genie?.releaseCard()
    }

    /// Ends the opening at once, with the window where it belongs.
    private func endGenie() {
        genie?.finish()
        cardIsGone()
    }

    /// The window comes up out of the island: it fades in while its content
    /// settles from a little smaller, drawn toward the point it left the
    /// island from. Run on the content's layer in the render server, so the
    /// conversation is laid out once, at its real size. Reduce Motion fades.
    private func reveal(_ window: NSWindow, from spawn: NSRect?) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.contentView?.wantsLayer = true
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        let genie = self.genie.flatMap { $0.isRunning ? $0 : nil }
        // The window draws its first frame unseen, and the animation starts
        // after it. Started before, its time ran out while that frame held the
        // main thread, and the window appeared without it.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            window.displayIfNeeded()
            CATransaction.flush()
            if let genie {
                if !genie.pours {
                    Self.fadeInContent(window, veil: self.openingVeil)
                    self.openingVeil = nil
                }
                genie.windowReady()
                #if DEBUG
                TMPClickProbe.log("genie window ready")
                #endif
                return
            }
            self.animateReveal(window, from: spawn, reduceMotion: reduceMotion)
            #if DEBUG
            TMPClickProbe.log("reveal started")
            #endif
        }
    }

    private func animateReveal(_ window: NSWindow, from spawn: NSRect?, reduceMotion: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.12 : 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
        guard !reduceMotion, let layer = window.contentView?.layer else { return }
        let bounds = layer.bounds
        // Where the pull came from, in the layer's own coordinates: the
        // content grows from there toward its full size.
        var anchor = CGPoint(x: bounds.midX, y: bounds.maxY)
        var drift = CGPoint.zero
        if let spawn {
            let frame = window.frame
            anchor = CGPoint(x: min(max(spawn.midX - frame.minX, 0), bounds.width),
                             y: min(max(spawn.maxY - frame.minY, 0), bounds.height))
            let dx = spawn.midX - frame.midX
            let dy = spawn.midY - frame.midY
            let len = hypot(dx, dy)
            if len > 1 {
                let travel: CGFloat = min(28, len * 0.12)
                drift = CGPoint(x: dx / len * travel, y: dy / len * travel)
            }
        }
        let scale: CGFloat = 0.90
        // A layer transforms about its own anchor point, which for an AppKit
        // view's layer is its corner, not its centre. Scale about `anchor`:
        // move it to the layer's anchor, scale, move it back.
        let pivot = CGPoint(x: bounds.width * layer.anchorPoint.x,
                            y: bounds.height * layer.anchorPoint.y)
        var start = CATransform3DMakeTranslation(anchor.x - pivot.x + drift.x,
                                                 anchor.y - pivot.y + drift.y, 0)
        start = CATransform3DScale(start, scale, scale, 1)
        start = CATransform3DTranslate(start, pivot.x - anchor.x, pivot.y - anchor.y, 0)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.mass = 1
        spring.stiffness = 260
        spring.damping = 28
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "notchiWindowReveal")
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        guard let model else { return }
        // Clicking back into the window brings the conversation back from the
        // island or the card.
        if !model.holdsWorkspace {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                model.claimWorkspace()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        endGenie()
        dropPage(animated: false)
        guard let model else { return }
        model.workspaceShown = false
        if model.holdsWorkspace {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.fullClose()
            }
        }
        onVisibilityChange?(false)
    }

    /// Sized by hand while a page is up: that size stays.
    func windowDidEndLiveResize(_ notification: Notification) { sizeBeforePage = nil }

    func windowWillMiniaturize(_ notification: Notification) { endGenie() }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let model else { return }
        // Down in the Dock it holds nothing: the island opens as usual.
        if model.holdsWorkspace { model.fullClose() }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let model else { return }
        model.claimWorkspace()
    }
}

extension NSApplication {
    /// Activates Notchi for `target`, which is about to take the keyboard.
    ///
    /// Activation also raises the Notchi window, over the app the user is in.
    /// A non-activating panel (the island, the card, a pointer-side window)
    /// takes the keyboard by being key alone, so while the Notchi window is up
    /// behind another app, Notchi is not activated for one.
    @MainActor
    func activate(for target: NSWindow?) {
        if !isActive, WorkspaceWindowController.shared.isVisible,
           let target, target.styleMask.contains(.nonactivatingPanel) { return }
        activate(ignoringOtherApps: true)
    }
}

/// The Notchi window's sizes.
enum WorkspaceMetrics {
    static let defaultSize = NSSize(width: 1080, height: 760)
    static let minSize = NSSize(width: 520, height: 460)
    static let autosaveName = "NotchiWindow"
    /// The conversation column stops here and centres in the room left, so a
    /// line of text never runs the whole width of a large screen.
    static let maxColumnWidth: CGFloat = 720
    /// The least space beside the column.
    static let columnMargin: CGFloat = 28
    /// The Threads column.
    static let sidebarWidth: CGFloat = 320
    /// Below this window width the Threads column folds away on its own, so
    /// the conversation keeps a usable width.
    static let sidebarMinWindowWidth: CGFloat = 840
    /// The titlebar row: the traffic lights and the header chips, level.
    static let titlebarHeight: CGFloat = 52
    /// Room the traffic lights take at the row's leading end.
    static let trafficLightsWidth: CGFloat = 78

    /// The column's width in an area `width` wide.
    static func columnWidth(in width: CGFloat) -> CGFloat {
        max(280, min(maxColumnWidth, width - columnMargin * 2))
    }

    /// The column's leading edge in an area `width` wide. The bubbles and the
    /// composer are centred, not the column: they leave its trailing part empty.
    @MainActor static func conversationLeading(in width: CGFloat) -> CGFloat {
        max(0, (width - MenuBarChat.windowContentWidth(column: columnWidth(in: width))) / 2)
    }
}

/// The window. It answers ⌘C on selected answer text and the answer's own
/// right-click menu over selected text, as the panel does.
final class WorkspaceNSWindow: NSWindow {
    /// The conversation's view. It takes no keyboard focus while a page is
    /// over it, whichever part of the app asks for the composer.
    weak var conversationView: NSView?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if WorkspacePages.shared.page != nil, let view = responder as? NSView,
           let conversationView, view.isDescendant(of: conversationView) { return false }
        return super.makeFirstResponder(responder)
    }

    /// Notchi's menu bar has no Window menu to carry ⌘W and ⌘M, so the window
    /// answers them itself.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if SelectableTextCopy.copyIfNeeded(event, in: self) { return true }
        let controller = WorkspaceWindowController.shared
        if controller.handlePageKey(event, in: self) { return true }
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "w":
                if controller.page != nil { controller.closePage() } else { performClose(nil) }
                return true
            case "m": performMiniaturize(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        SelectableTextCopy.note(event, in: self)
        if event.type == .rightMouseDown, WorkspacePages.shared.page == nil, showAnswerMenuOverSelectableText(event) { return }
        super.sendEvent(event)
    }
}

// MARK: - Content

/// Whether the window's sidebar lies over the conversation, and whether the
/// window is wide enough to dock it instead.
@MainActor
final class WorkspaceSidebar: ObservableObject {
    @Published var over = false
    @Published var fits = true
}

/// The window's layout: the conversation, centred in its area, and the
/// Threads column docked on the right. The titlebar row carries the traffic
/// lights and the header chips.
struct WorkspaceRootView: View {
    @SurfaceObserved var model: NotchModel
    @ObservedObject var sidePage: NotchModel.SidePageStore
    @ObservedObject private var systemAppearance = SystemAppearance.shared
    @ObservedObject private var look = AppearanceStore.shared
    @ObservedObject private var pages = WorkspacePages.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The Threads column is shown. Kept across launches; the window's own,
    /// so the card's side page is not opened by it.
    @AppStorage private var sidebarShown: Bool // internal-state: window layout, not a setting
    /// The ⋯ menu is down. This window's own: the card's flag on the model
    /// would open the card's menu too.
    @State private var moreOpen = false
    @State private var moreCursor = LGMenuCursor()
    /// Too narrow to dock the Threads column, the toggle slides it in over
    /// the conversation instead, as the card's side page does.
    @StateObject private var side: WorkspaceSidebar

    init(model: NotchModel, sidePage: NotchModel.SidePageStore, store: UserDefaults = .standard,
         side: WorkspaceSidebar? = nil) {
        _side = StateObject(wrappedValue: side ?? WorkspaceSidebar())
        _model = SurfaceObserved(wrappedValue: model)
        self.sidePage = sidePage
        _sidebarShown = AppStorage(wrappedValue: true, "workspaceSidebarShown", store: store) // internal-state: window layout, not a setting
    }

    private var metrics: NotchMetrics {
        NotchMetrics(canvasWidth: WorkspaceMetrics.maxColumnWidth,
                     displayID: NotchModel.workspaceDisplay,
                     restHeight: 0,
                     hasHardwareNotch: false,
                     floating: true)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let fits = size.width >= WorkspaceMetrics.sidebarMinWindowWidth
            let sidebar = sidebarShown && fits
            let floating = side.over && !fits
            let chatWidth = size.width - (sidebar ? WorkspaceMetrics.sidebarWidth : 0)
            // The conversation takes its new width at once and slides to its
            // place: at a width of its own on every frame, each message on
            // screen was laid out again on every frame.
            SlidingHost(edge: conversationLeading(in: chatWidth), sidebar: sidebar, animated: !reduceMotion,
                        slidesFirst: true) {
                conversation(width: chatWidth, height: size.height)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(ScrollsMessages())
            }
            .frame(width: size.width, height: size.height)
            // Beside the column that lies over the conversation: a click only
            // closes it.
            .overlay { if floating { ClickAway { _ = closeOverSidebar() } } }
            .overlay(alignment: .trailing) {
                ThreadsColumnHost(open: sidebar || floating, animated: !reduceMotion) {
                    threadsColumn(docked: fits)
                }
                .frame(width: fits ? WorkspaceMetrics.sidebarWidth
                                   : min(WorkspaceMetrics.sidebarWidth, size.width * 0.8),
                       height: size.height)
                .allowsHitTesting(sidebar || floating)
            }
            .overlay {
                SlidingHost(edge: chatWidth, sidebar: sidebar, animated: !reduceMotion,
                            hitArea: moreOpen ? nil : CGSize(width: chatWidth, height: WorkspaceMetrics.titlebarHeight)) {
                    titlebar(chatWidth: chatWidth, sidebar: sidebar || floating, fits: fits)
                        .frame(width: size.width, height: size.height, alignment: .top)
                }
            }
            // Wide enough again: the docked column takes over from the overlay.
            .onChange(of: fits, initial: true) { _, fits in
                side.fits = fits
                if fits { side.over = false }
            }
        }
        .environment(\.notchMetrics, metrics)
        .environment(\.inNotchiWindow, true)
        .environment(\.colorScheme, systemAppearance.colorScheme)
        .environment(\.menuCardLight, !systemAppearance.isDark)
        .environment(\.textScale, look.textScale)
        .linkGateHost(active: true, covered: pages.page != nil)
        .thirdPartyConsentHost(active: pages.page == nil, trailingInset: 0)
        .imageLightboxHost(topInset: WorkspaceMetrics.titlebarHeight)
        .ignoresSafeArea()
        .background(KeyEventCatcher { event in
            // The page over the conversation has the keyboard
            // (`WorkspaceWindowController.handlePageKey`).
            guard WorkspacePages.shared.page == nil else { return false }
            if AppShortcutStore.matchesSidebar(event), !ShortcutRecording.isActive {
                toggleSidebar()
                return true
            }
            return PanelKeyHandler(model: model, metrics: metrics, reduceMotion: reduceMotion,
                                   closeSidebar: closeOverSidebar).handle(event)
        })
        // Files dropped on the window join the message being written
        // (`handleWindowFileDrop`).
        .onDrop(of: [.fileURL], delegate: WindowFileDropDelegate(deliver: takeDroppedFiles))
        .onAppear { WindowFileDrop.shared.deliver = takeDroppedFiles }
        // Under a page the conversation takes no clicks, hovers or drops.
        .allowsHitTesting(pages.page == nil)
        .onReceive(NotificationCenter.default.publisher(for: .sidebarToggleRequested)) { _ in
            if pages.page == nil { toggleSidebar() }
        }
        // A task's row goes to its line in the conversation, which the
        // Threads column covers when it has no room of its own.
        .onReceive(model.jumpToTurn) { _ in side.over = false }
        // A sub-thread opened from a message shows in the Threads column.
        .onChange(of: sidePage.activeSubThreadID) { _, id in
            guard id != nil else { return }
            if side.fits { sidebarShown = true } else { side.over = true }
        }
    }

    private static let sidebarSpring = Animation.spring(response: 0.36, dampingFraction: 0.88)

    private func toggleSidebar() {
        withAnimation(Self.sidebarSpring) {
            if side.fits { sidebarShown.toggle() } else { side.over.toggle() }
        }
    }

    /// Closes the sidebar while it lies over the conversation; false when it
    /// does not.
    private func closeOverSidebar() -> Bool {
        guard side.over, !side.fits else { return false }
        withAnimation(Self.sidebarSpring) { side.over = false }
        return true
    }

    private func takeDroppedFiles(_ urls: [URL]) {
        if !model.holdsWorkspace { model.claimWorkspace() }
        model.handleWindowFileDrop(urls)
    }

    // MARK: Conversation

    /// The column's width in an area `width` wide.
    private func columnWidth(in width: CGFloat) -> CGFloat { WorkspaceMetrics.columnWidth(in: width) }

    private func conversationLeading(in width: CGFloat) -> CGFloat {
        WorkspaceMetrics.conversationLeading(in: width)
    }

    @ViewBuilder
    private func conversation(width: CGFloat, height: CGFloat) -> some View {
        let column = columnWidth(in: width)
        if model.agentDetailTaskID != nil {
            // An agent run's page is the panel's own, as on the card.
            agentDetail(width: column, height: height)
                .frame(width: width)
        } else {
            MenuBarChat(model: model, isOpen: true, surface: .window(width: column, height: height),
                        windowShown: model.workspaceShown)
                .frame(width: column, height: height, alignment: .bottom)
                .padding(.leading, conversationLeading(in: width))
        }
    }

    /// The agent run's detail page: the panel's body in the composer's glass,
    /// under the titlebar.
    private func agentDetail(width: CGFloat, height: CGFloat) -> some View {
        let shape = NotchShape(bottomRadius: Tokens.Radius.shell, topCornerRadius: Tokens.Radius.shell)
        return NotchBody(model: model)
            .frame(width: width)
            .background(GlassMaterial(bottomRadius: Tokens.Radius.shell,
                                      topCornerRadius: Tokens.Radius.shell,
                                      expanded: true,
                                      cameraZone: 0,
                                      sweepsOnOpen: false,
                                      floating: true))
            .clipShape(shape)
            .overlay(IslandRim(shape: shape))
            .background(LightGlassShadow(shape: shape))
            .frame(maxHeight: height - WorkspaceMetrics.titlebarHeight - 16, alignment: .top)
            .padding(.top, WorkspaceMetrics.titlebarHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Threads

    /// `docked`: a column of its own beside the conversation. Otherwise the
    /// card's side page, over it.
    private func threadsColumn(docked: Bool) -> some View {
        HStack(spacing: 0) {
            if docked {
                Rectangle()
                    .fill(Tokens.hairline)
                    .frame(width: 1)
            }
            RoutinesPanel(
                model: model,
                sidePage: sidePage,
                onClose: {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                        sidePage.activeSubThreadID = nil
                    }
                },
                copies: { AnyView(EmptyView()) },
                subThread: { id in AnyView(SubThreadMessages(model: model, id: id)) },
                onCard: !docked,
                docked: docked
            )
            // Docked, its title row stands level with the traffic lights; over
            // the conversation it starts under the titlebar's chips.
            .padding(.top, docked ? (WorkspaceMetrics.titlebarHeight - 32) / 2 - 8
                                  : WorkspaceMetrics.titlebarHeight)
        }
    }

    // MARK: Titlebar

    /// The row beside the traffic lights: the ⋯ menu and the Threads toggle at
    /// the conversation's trailing end. The rest of the row moves the window.
    private func titlebar(chatWidth: CGFloat, sidebar: Bool, fits: Bool) -> some View {
        CenteredHeaderRow(spacing: 8) {
            Color.clear.frame(width: WorkspaceMetrics.trafficLightsWidth, height: 1)
            BotIdentityChip(status: model.headerStatus(in: model.headerThread))
            headerChips(sidebar: sidebar, fits: fits)
                .background(GlassToastAnchor())
                .padding(.trailing, 14)
        }
        .frame(width: chatWidth, height: WorkspaceMetrics.titlebarHeight)
        .background(WindowDragArea())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The card's header chips (`MenuBarChat.headerChips`) without the pin:
    /// the window stays open whatever the pointer does.
    private func headerChips(sidebar: Bool, fits: Bool) -> some View {
        HStack(spacing: 6) {
            LiquidGlassGrowMenu(isOpen: $moreOpen, triggerSize: 32) {
                Image(icon: "ellipsis")
                    .foregroundStyle(Tokens.ink)
                    .accessibilityLabel(L("window.more"))
            } content: {
                LGMenuList(entries: MenuBarChat.moreMenuEntries(model: model, opensWindow: false),
                           cursor: moreCursor,
                           onClose: { moreOpen = false })
            }
            .modifier(LGMenuKeys(isOpen: moreOpen, cursor: moreCursor,
                                 entries: { MenuBarChat.moreMenuEntries(model: model, opensWindow: false) },
                                 close: { moreOpen = false }, escapes: false))
            .onHover { if $0 { UpdaterService.shared.check(ifOlderThan: 60) } }
            .notchTooltip(L("window.more"), edge: .bottom, shows: !moreOpen)
            .zIndex(1)
            GlassSegmentCluster(segments: [
                .init(id: "sidebar",
                      engaged: sidebar,
                      tooltip: shortcutHelp("window.sidebar", action: .sidebar),
                      action: {
                          toggleSidebar()
                      }) {
                    SidebarGlyph(open: sidebar, size: 12.5)
                },
            ], showsTooltips: true, glass: true)
            // The glyph animates by itself; its place is the row's.
            .geometryGroup()
        }
        .padding(.horizontal, 4)
    }
}

/// Takes the clicks beside the sidebar while it lies over the conversation. It
/// takes no keyboard focus, so the caret stays in the message being written.
private struct ClickAway: NSViewRepresentable {
    let close: () -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.close = close }

    final class Catcher: NSView {
        var close: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
        override func mouseDown(with event: NSEvent) { close?() }
        override func rightMouseDown(with event: NSEvent) { close?() }
        override func scrollWheel(with event: NSEvent) {}
        override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    }
}

/// A part of the window that moves when the Threads column opens or closes
/// (the conversation, the titlebar row), in a hosting view of its own over
/// the whole window. It is laid out once at its new place, and its layer
/// slides there from the old one in the render server. Moved by SwiftUI, it
/// was updated on every frame of the slide, and each moved control had AppKit
/// walk every view in the window again for the Tab key's order.
private struct SlidingHost<Content: View>: NSViewRepresentable {
    /// The edge in the window that the content follows.
    var edge: CGFloat
    var sidebar: Bool
    var animated: Bool
    /// From the top-left corner, where the content takes the pointer; past it
    /// the pointer is for what is under. Nil: everywhere.
    var hitArea: CGSize? = nil
    /// Slides as it is laid out now, and is laid out at its new width once
    /// the slide is on screen. For content whose layout takes several frames:
    /// done first, it held the slide back by that long.
    var slidesFirst = false
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> Slider { Slider() }

    func updateNSView(_ slider: Slider, context: Context) {
        let root = AnyView(content()
            .notchTooltipClipBox()
            .environment(\.self, context.environment))
        slider.hitArea = hitArea
        slider.update(root, edge: edge, sidebar: sidebar, animated: animated, slidesFirst: slidesFirst, transaction: context.transaction)
    }

    final class Slider: NSView {
        private var host: NSHostingView<AnyView>?
        private var edge: CGFloat = 0
        private var sidebar = false
        var hitArea: CGSize?
        /// The new layout, while the slide starts on the old one.
        private var pending: AnyView?
        private var layOut: DispatchWorkItem?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            if let hitArea, !CGRect(origin: .zero, size: hitArea).contains(convert(point, from: superview)) { return nil }
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }

        func update(_ root: AnyView, edge: CGFloat, sidebar: Bool, animated: Bool, slidesFirst: Bool, transaction: Transaction) {
            guard let host else {
                let host = NSHostingView(rootView: root)
                host.sizingOptions = []
                host.safeAreaRegions = []
                host.wantsLayer = true
                host.frame = bounds
                host.autoresizingMask = [.width, .height]
                addSubview(host)
                self.host = host
                self.edge = edge
                self.sidebar = sidebar
                return
            }
            let moved = sidebar != self.sidebar
            let dx = self.edge - edge
            self.edge = edge
            self.sidebar = sidebar
            guard moved else {
                if pending != nil {
                    pending = root
                } else {
                    withTransaction(transaction) { host.rootView = root }
                }
                return
            }
            // Turned back before the new layout was in: what is on screen is
            // laid out for where it now goes back to.
            let turnedBack = pending != nil
            layOut?.cancel()
            pending = nil
            guard animated, window != nil, let layer = host.layer else {
                host.rootView = root
                host.layer?.removeAnimation(forKey: "slide")
                host.layer?.transform = CATransform3DIdentity
                return
            }
            let shown = layer.presentation()?.transform.m41 ?? 0
            let velocity = WorkspaceSlide.velocity(on: layer)
            guard slidesFirst, !turnedBack else {
                host.rootView = root
                slide(layer, from: turnedBack ? shown : shown + dx, to: 0, velocity: velocity)
                return
            }
            slide(layer, from: shown, to: -dx, velocity: velocity)
            pending = root
            let work = DispatchWorkItem { [weak self] in
                guard let self, let root = self.pending, let host = self.host, let layer = host.layer else { return }
                self.pending = nil
                // Core Animation fills in when the slide started.
                let start = layer.animation(forKey: "slide")?.beginTime
                CATransaction.begin()
                host.rootView = root
                host.layoutSubtreeIfNeeded()
                // The same slide, measured from the new layout's place.
                self.slide(layer, from: shown + dx, to: 0, velocity: velocity, start: start)
                CATransaction.commit()
            }
            layOut = work
            DispatchQueue.main.asyncAfter(deadline: .now() + WorkspaceSlide.layoutDelay, execute: work)
        }

        private func slide(_ layer: CALayer, from: CGFloat, to: CGFloat, velocity: CGFloat,
                           start: CFTimeInterval? = nil) {
            let spring = WorkspaceSlide.spring(from: from, to: to, velocity: velocity)
            if let start { spring.beginTime = start }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeTranslation(to, 0, 0)
            layer.add(spring, forKey: "slide")
            CATransaction.commit()
        }
    }
}

/// The spring the window's parts slide on.
private enum WorkspaceSlide {
    /// From the start of a slide to a layout it was not to wait for: two
    /// frames, so its first is on screen.
    static let layoutDelay = 0.034

    /// `velocity`: the speed the part already has, in points a second.
    static func spring(from: CGFloat, to: CGFloat, velocity: CGFloat = 0) -> CASpringAnimation {
        let slide = CASpringAnimation(perceptualDuration: 0.36, bounce: 0.12)
        slide.keyPath = "transform.translation.x"
        slide.fromValue = from
        slide.toValue = to
        if abs(to - from) > 1 { slide.initialVelocity = velocity / (to - from) }
        slide.duration = slide.settlingDuration
        // A frame drawn before it starts shows the old place, not the new.
        slide.fillMode = .backwards
        return slide
    }

    /// How fast the slide running on `layer` moves now, in points a second, so
    /// that one turned back half way does not stop dead first. The render
    /// server shows only the position; this is the spring's own equation.
    static func velocity(on layer: CALayer?) -> CGFloat {
        guard let layer, let slide = layer.animation(forKey: "slide") as? CASpringAnimation,
              let from = slide.fromValue as? CGFloat, let to = slide.toValue as? CGFloat else { return 0 }
        let t = layer.convertTime(CACurrentMediaTime(), from: nil) - slide.beginTime
        guard slide.beginTime > 0, t > 0, t < slide.duration else { return 0 }
        let omega = (slide.stiffness / slide.mass).squareRoot()
        let zeta = slide.damping / (2 * (slide.stiffness * slide.mass).squareRoot())
        guard zeta < 1 else { return 0 }
        let damped = omega * (1 - zeta * zeta).squareRoot()
        let b = (zeta * omega - slide.initialVelocity) / damped
        let c = cos(damped * t), s = sin(damped * t), decay = exp(-zeta * omega * t)
        let rate = decay * (zeta * omega * (c + b * s) - damped * (b * c - s))
        // No faster than lets it turn before the place it was headed for: past
        // that, the column would leave a gap at the window's edge.
        let room = abs(to - from) * abs(decay * (c + b * s)) * omega * M_E
        return min(max((to - from) * rate, -room), room)
    }
}

/// The Threads column in a hosting view of its own. It is built a moment
/// after the window opens, so its first opening does not wait for it, and
/// kept: closed, it is out of the window, so its tasks stop and nothing in it
/// is drawn or updated. It slides on its layer, in the render server, so the
/// slide costs the main thread nothing.
private struct ThreadsColumnHost<Column: View>: NSViewRepresentable {
    var open: Bool
    var animated: Bool
    @ViewBuilder var column: () -> Column

    func makeNSView(context: Context) -> Slider { Slider() }

    func updateNSView(_ slider: Slider, context: Context) {
        let environment = context.environment
        slider.update(open: open, animated: animated) {
            AnyView(column()
                .notchTooltipClipBox()
                .environment(\.self, environment))
        }
    }

    final class Slider: NSView {
        private var host: NSHostingView<AnyView>?
        private var isOpen = false
        private var generation = 0
        private var ahead: DispatchWorkItem?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isOpen, let hit = super.hitTest(point), hit !== self else { return nil }
            return hit
        }

        override func layout() {
            super.layout()
            if let host, host.superview === self, host.frame != bounds { host.frame = bounds }
        }

        private func makeHost(_ root: AnyView) -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.wantsLayer = true
            return host
        }

        /// Takes the closed column out of the window, unless it opens first.
        private func takeOut(after delay: Double) {
            let gen = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.generation == gen, !self.isOpen else { return }
                self.host?.removeFromSuperview()
            }
        }

        /// Builds the closed column once the window has been up and unchanged
        /// for a second.
        private func buildAhead(_ root: AnyView) {
            ahead?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.host == nil, !self.isOpen else { return }
                let host = self.makeHost(root)
                host.frame = self.bounds
                self.host = host
                // In the window for a moment, past its edge: most of the
                // first layout and drawing only happens there.
                host.layer?.transform = CATransform3DMakeTranslation(self.bounds.width, 0, 0)
                host.layer?.opacity = 0
                self.addSubview(host)
                self.takeOut(after: 0.3)
            }
            ahead = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }

        func update(open: Bool, animated: Bool, root: () -> AnyView) {
            let changed = open != isOpen
            isOpen = open
            // Going or gone, it keeps what it showed.
            guard open || changed else {
                if host == nil { buildAhead(root()) }
                return
            }
            if open {
                ahead?.cancel()
                let root = root()
                if let host { host.rootView = root } else { host = makeHost(root) }
            }
            guard changed, let host else { return }
            generation += 1
            let slides = animated && window != nil
            // From where it is on screen, when turned back half way.
            let shown = host.superview === self
            let layer = host.layer
            let from = shown ? (layer?.presentation() ?? layer) : nil
            let fromX = from?.transform.m41 ?? bounds.width
            let fromOpacity = from?.opacity ?? 0
            let velocity = shown ? WorkspaceSlide.velocity(on: layer) : 0
            if open, !shown {
                host.frame = bounds
                addSubview(host)
            }
            guard slides, let layer = host.layer else {
                host.layer?.removeAllAnimations()
                host.layer?.transform = CATransform3DIdentity
                host.layer?.opacity = 1
                if !open { host.removeFromSuperview() }
                return
            }
            let toX = open ? 0 : bounds.width
            // Closing, it is gone before the conversation's wider lines
            // reach under it.
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fromOpacity
            fade.toValue = open ? 1 : 0
            fade.duration = open ? 0.2 : 0.12
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .backwards
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeTranslation(toX, 0, 0)
            layer.opacity = open ? 1 : 0
            layer.add(WorkspaceSlide.spring(from: fromX, to: toX, velocity: velocity), forKey: "slide")
            layer.add(fade, forKey: "fade")
            CATransaction.commit()
            if !open { takeOut(after: 0.4) }
        }
    }
}

/// Reads the file URLs out of a drop, in the order they were dropped.
enum WorkspaceFileDrop {
    static func load(_ providers: [NSItemProvider], then deliver: @escaping ([URL]) -> Void) -> Bool {
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [(Int, URL)] = []
        for (index, provider) in providers.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = switch item {
                case let data as Data: URL(dataRepresentation: data, relativeTo: nil)
                case let u as URL:     u
                default:               nil
                }
                if let url {
                    lock.lock(); urls.append((index, url)); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let dropped = urls.sorted { $0.0 < $1.0 }.map(\.1)
            if !dropped.isEmpty { deliver(dropped) }
        }
        return true
    }
}

/// Under the conversation, as wide as the window: a scroll beside the message
/// list moves the list.
private struct ScrollsMessages: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { CatcherView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class CatcherView: NSView {
        /// The list the gesture under way moves, its momentum included.
        private weak var list: NSScrollView?

        override func scrollWheel(with event: NSEvent) {
            let continues = event.momentumPhase != [] || !event.phase.isDisjoint(with: [.changed, .stationary, .ended, .cancelled])
            if !continues || list?.window == nil { list = messageList() }
            guard let list else { super.scrollWheel(with: event); return }
            list.scrollWheel(with: event)
        }

        /// The tallest list in the conversation's hosting view; the
        /// composer's text field is not one.
        private func messageList() -> NSScrollView? {
            var host = superview
            while let view = host, !(view is NSHostingView<AnyView>) { host = view.superview }
            var found: NSScrollView?
            func look(in view: NSView) {
                for child in view.subviews where !child.isHidden {
                    if let scroll = child as? NSScrollView {
                        if !(scroll.documentView is NSTextView), scroll.frame.height > found?.frame.height ?? 0 { found = scroll }
                    } else {
                        look(in: child)
                    }
                }
            }
            if let host { look(in: host) }
            return found
        }
    }
}

/// Empty titlebar space that moves the window when dragged, and zooms it on
/// a double-click as a titlebar does. The SwiftUI content under the
/// transparent titlebar would otherwise take the press.
private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
                return
            }
            window?.performDrag(with: event)
        }
    }
}

#if DEBUG
extension WorkspaceWindowController {
    /// Screenshot aid while the screen is locked (the window server then
    /// composites nothing): draws the window's content into `path` as a PNG,
    /// and writes its frame and key state beside it. Glass and blur do not
    /// draw this way; layout and text do.
    func debugSnapshot(to path: String) {
        guard let window, let view = window.contentView else {
            try? "no window".write(toFile: path + ".txt", atomically: true, encoding: .utf8)
            return
        }
        if let size = ProcessInfo.processInfo.environment["NOTCH_SNAPSHOT_SIZE"]?
            .split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            var frame = window.frame
            frame.size = NSSize(width: size[0], height: size[1])
            window.setFrame(frame, display: true)
        }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
            view.cacheDisplay(in: bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        let info = "frame=\(window.frame) key=\(window.isKeyWindow) visible=\(window.isVisible) "
            + "policy=\(NSApp.activationPolicy().rawValue) holds=\(model?.holdsWorkspace ?? false) "
            + "active=\(String(describing: model?.activeDisplay)) open=\(model?.open ?? false) "
            + "mode=\(String(describing: model?.mode)) turns=\(model?.turns.count ?? -1)"
        try? info.write(toFile: path + ".txt", atomically: true, encoding: .utf8)
    }
}

extension WorkspaceWindowController {
    /// NOTCH_WS_SCENARIO=<log path>: walks the conversation between the window,
    /// the island and the card on a timer and writes what holds it after each
    /// step. No pointer or keyboard is used.
    func debugRunScenario(model: NotchModel, log path: String) {
        var lines: [String] = []
        func note(_ step: String) {
            let line = "\(step): shown=\(model.workspaceShown) holds=\(model.holdsWorkspace) "
                + "open=\(model.open) active=\(model.activeDisplay.map(String.init) ?? "nil") "
                + "mode=\(model.mode) turns=\(model.turns.count) visible=\(isVisible) "
                + "policy=\(NSApp.activationPolicy().rawValue) page=\(page.map { "\($0)" } ?? "nil") "
                + "size=\(Int(self.window?.frame.width ?? 0))x\(Int(self.window?.frame.height ?? 0))"
            lines.append(line)
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        let island = NSScreen.screens.first { CGDisplayIsBuiltin($0.displayID ?? 0) != 0 }?.displayID
        let steps: [(Double, String, () -> Void)] = [
            (1.0, "open window", { model.openWorkspace() }),
            (2.0, "island hover-open", { model.openPanel(on: island) }),
            (3.0, "island leave", { model.collapseOnLeave(from: island, sequenced: false) }),
            (4.5, "after reclaim", {}),
            (5.0, "card open", { model.openPanel(on: NotchModel.menuBarCardDisplay) }),
            (6.0, "card close", { model.fullClose() }),
            (7.5, "after reclaim 2", {}),
            (8.0, "esc-like beginClose", { model.beginClose() }),
            (9.0, "collapseOnLeave from window", { model.collapseOnLeave(from: nil, sequenced: false) }),
            (10.0, "openSettings", { model.openSettings() }),
            // The first build of Settings holds the main thread for a while.
            (13.5, "history over settings", { model.presentPage(.history) }),
            (14.0, "hotkey (window not key)", { model.toggleSummon(on: island) }),
            (15.0, "close page", { self.closePage() }),
            (15.5, "newChat", { model.newChat() }),
            (16.5, "miniaturize", { self.window?.miniaturize(nil) }),
            (18.0, "deminiaturize", { self.window?.deminiaturize(nil) }),
            (19.5, "close window", { self.window?.performClose(nil) }),
            (21.0, "after close", {}),
            (21.5, "island open after close", { model.openPanel(on: island) }),
            (22.5, "island close", { model.fullClose() }),
            (23.5, "card open 2", { model.openPanel(on: NotchModel.menuBarCardDisplay) }),
            (24.5, "settings from card", { model.openSettings() }),
            (25.5, "small window", { self.closePage() }),
            (26.5, "window, then settings", {
                model.openWorkspace()
                self.window?.setContentSize(WorkspaceMetrics.minSize)
                model.openSettings()
            }),
            (27.5, "close page, window stays", { self.closePage() }),
            (28.5, "history from closed", {
                self.window?.performClose(nil)
                model.presentPage(.history)
            }),
            (29.5, "close page, window stays 2", { self.closePage() }),
            (30.5, "end", {}),
        ]
        for (t, name, run) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                run()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { note(name) }
            }
        }
    }
}
#endif
