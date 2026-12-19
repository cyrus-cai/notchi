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
    /// window out of it.
    func present(model: NotchModel, from spawn: NSRect? = nil) {
        #if DEBUG
        TMPClickProbe.log("present start")
        #endif
        self.model = model
        let resolvedSpawn = spawn
            ?? NSApp.windows.first(where: { $0 is NotchPanel && $0.isVisible })?.frame
        let isNew = window == nil
        let window = self.window ?? makeWindow(model: model)
        let wasShown = window.isVisible && !window.isMiniaturized
        #if DEBUG
        TMPClickProbe.log("window ready new=\(isNew) shown=\(wasShown)")
        #endif
        model.workspaceShown = true
        model.claimWorkspace()
        #if DEBUG
        TMPClickProbe.log("claimed")
        #endif
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        if wasShown {
            window.makeKeyAndOrderFront(nil)
        } else {
            if isNew { placeOnScreen(window, near: resolvedSpawn) }
            reveal(window, from: resolvedSpawn)
        }
        if !wasShown { onVisibilityChange?(true) }
        model.requestInputFocus()
        #if DEBUG
        TMPClickProbe.log("present end")
        DispatchQueue.main.async { TMPClickProbe.log("next runloop") }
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

    /// The island or the card has just closed while the window is up: the
    /// session comes back here, without taking the keyboard from the app the
    /// user is in.
    func reclaimAfterClose() {
        guard let model, model.workspaceShown, isVisible, !model.open else { return }
        quietReclaim = true
        defer { quietReclaim = false }
        model.claimWorkspace()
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
        window.collectionBehavior = [.fullScreenNone, .managed]
        window.tabbingMode = .disallowed
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage)
                .frame(minWidth: WorkspaceMetrics.minSize.width,
                       minHeight: WorkspaceMetrics.minSize.height)
                .environmentObject(Localization.shared)
                // This window's edges are the wall its tooltips clamp to.
                .notchTooltipClipBox(),
            sizing: .minSize)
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

    /// The window comes up out of the island: it fades in while its content
    /// settles from a little smaller, drawn toward the point it left the
    /// island from. Run on the content's layer in the render server, so the
    /// conversation is laid out once, at its real size. Reduce Motion fades.
    private func reveal(_ window: NSWindow, from spawn: NSRect?) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.contentView?.wantsLayer = true
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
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
        guard let model else { return }
        model.workspaceShown = false
        if model.holdsWorkspace {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.fullClose()
            }
        }
        onVisibilityChange?(false)
    }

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
    static let sidebarWidth: CGFloat = 300
    /// Below this window width the Threads column folds away on its own, so
    /// the conversation keeps a usable width.
    static let sidebarMinWindowWidth: CGFloat = 820
    /// The titlebar row: the traffic lights and the header chips, level.
    static let titlebarHeight: CGFloat = 52
    /// Room the traffic lights take at the row's leading end.
    static let trafficLightsWidth: CGFloat = 78
}

/// The window. It answers ⌘C on selected answer text and the answer's own
/// right-click menu over selected text, as the panel does.
final class WorkspaceNSWindow: NSWindow {
    /// Notchi's menu bar has no Window menu to carry ⌘W and ⌘M, so the window
    /// answers them itself.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if SelectableTextCopy.copyIfNeeded(event, in: self) { return true }
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "w": performClose(nil); return true
            case "m": performMiniaturize(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        SelectableTextCopy.note(event, in: self)
        if event.type == .rightMouseDown, showAnswerMenuOverSelectableText(event) { return }
        super.sendEvent(event)
    }
}

// MARK: - Content

/// The window's layout: the conversation, centred in its area, and the
/// Threads column docked on the right. The titlebar row carries the traffic
/// lights and the header chips.
struct WorkspaceRootView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var sidePage: NotchModel.SidePageStore
    @ObservedObject private var systemAppearance = SystemAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The Threads column is shown. Kept across launches; the window's own,
    /// so the card's side page is not opened by it.
    @AppStorage("workspaceSidebarShown") private var sidebarShown = true // internal-state: window layout, not a setting
    /// The ⋯ menu is down. This window's own: the card's flag on the model
    /// would open the card's menu too.
    @State private var moreOpen = false
    /// Too narrow to dock the Threads column, the toggle slides it in over
    /// the conversation instead, as the card's side page does.
    @State private var overlaySidebar = false
    /// The window is wide enough to dock the Threads column.
    @State private var fitsSidebar = true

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
            let floating = overlaySidebar && !fits
            let chatWidth = size.width - (sidebar ? WorkspaceMetrics.sidebarWidth : 0)
            HStack(spacing: 0) {
                conversation(width: chatWidth, height: size.height)
                    .frame(width: chatWidth, height: size.height)
                if sidebar {
                    threadsColumn(docked: true)
                        .frame(width: WorkspaceMetrics.sidebarWidth, height: size.height)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .trailing) {
                if floating {
                    threadsColumn(docked: false)
                        .frame(width: min(WorkspaceMetrics.sidebarWidth, size.width * 0.8), height: size.height)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .overlay(alignment: .top) {
                titlebar(chatWidth: chatWidth, sidebar: sidebar || floating, fits: fits)
            }
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.88), value: sidebar)
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.88), value: floating)
            // Wide enough again: the docked column takes over from the overlay.
            .onChange(of: fits, initial: true) { _, fits in
                fitsSidebar = fits
                if fits { overlaySidebar = false }
            }
        }
        .environment(\.notchMetrics, metrics)
        .environment(\.colorScheme, systemAppearance.colorScheme)
        .environment(\.menuCardLight, !systemAppearance.isDark)
        .linkGateHost(active: true)
        .thirdPartyConsentHost(active: true, trailingInset: 0)
        .imageLightboxHost(topInset: WorkspaceMetrics.titlebarHeight)
        .ignoresSafeArea()
        .background(KeyEventCatcher { event in
            PanelKeyHandler(model: model, metrics: metrics, reduceMotion: reduceMotion).handle(event)
        })
        // Files dropped on the window go with the next message, as on the
        // island (`handleFileDrop`).
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            WorkspaceFileDrop.load(providers) { urls in
                if !model.holdsWorkspace { model.claimWorkspace() }
                model.handleFileDrop(urls)
            }
        }
        // A sub-thread opened from a message shows in the Threads column.
        .onChange(of: sidePage.activeSubThreadID) { _, id in
            guard id != nil else { return }
            if fitsSidebar { sidebarShown = true } else { overlaySidebar = true }
        }
    }

    // MARK: Conversation

    /// The column's width in an area `width` wide.
    private func columnWidth(in width: CGFloat) -> CGFloat {
        max(280, min(WorkspaceMetrics.maxColumnWidth, width - WorkspaceMetrics.columnMargin * 2))
    }

    @ViewBuilder
    private func conversation(width: CGFloat, height: CGFloat) -> some View {
        let column = columnWidth(in: width)
        if model.agentDetailTaskID != nil {
            // An agent run's page is the panel's own, as on the card.
            agentDetail(width: column, height: height)
        } else {
            MenuBarChat(model: model, isOpen: true, surface: .window(width: column, height: height))
                .frame(width: column, height: height, alignment: .bottom)
                .frame(maxWidth: .infinity)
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
                tab: .copies,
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
            .padding(.top, docked ? (WorkspaceMetrics.titlebarHeight - 30) / 2 - 8
                                  : WorkspaceMetrics.titlebarHeight)
        }
    }

    // MARK: Titlebar

    /// The row beside the traffic lights: the ⋯ menu and the Threads toggle at
    /// the conversation's trailing end. The rest of the row moves the window.
    private func titlebar(chatWidth: CGFloat, sidebar: Bool, fits: Bool) -> some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: WorkspaceMetrics.trafficLightsWidth)
            Spacer(minLength: 0)
            headerChips(sidebar: sidebar, fits: fits)
                .background(GlassToastAnchor())
        }
        .padding(.trailing, 14)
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
            } content: {
                LGMenuList(entries: MenuBarChat.moreMenuEntries(model: model, opensWindow: false),
                           onClose: { moreOpen = false })
            }
            .onHover { if $0 { UpdaterService.shared.check(ifOlderThan: 60) } }
            .zIndex(1)
            GlassSegmentCluster(segments: [
                .init(id: "sidebar",
                      engaged: sidebar,
                      tooltip: L("copyThread.tab"),
                      action: {
                          withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                              if fits { sidebarShown.toggle() } else { overlaySidebar.toggle() }
                          }
                      }) {
                    SidebarGlyph(open: sidebar, size: 12.5)
                },
            ], glass: true)
        }
        .padding(.horizontal, 4)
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
                + "policy=\(NSApp.activationPolicy().rawValue) settings=\(SettingsWindowController.shared.isVisible)"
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
            (11.0, "hotkey (window not key)", { model.toggleSummon(on: island) }),
            (12.5, "newChat", { model.newChat() }),
            (13.5, "miniaturize", { self.window?.miniaturize(nil) }),
            (15.0, "deminiaturize", { self.window?.deminiaturize(nil) }),
            (16.5, "close window", { self.window?.performClose(nil) }),
            (18.0, "after close", {}),
            (18.5, "island open after close", { model.openPanel(on: island) }),
            (19.5, "island close", { model.fullClose() }),
            (20.5, "end", {}),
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
