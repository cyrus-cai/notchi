import AppKit
import SwiftUI

// MARK: - Scrolling moves a layer, not the view graph
//
// SwiftUI's own `ScrollView` keeps the scroll offset in its view graph. Every
// scroll frame dirties the transform of everything inside it: SwiftUI walks the
// whole list, moves every platform view in it (each message's glass), re-runs
// geometry readers and hit-tests every hover region. On a long thread that was
// 6–11 ms of main-thread work per frame, past a 120 Hz frame's 8.3 ms.
//
// `AppKitScrollView` hosts the content in its own `NSHostingView`, as the
// document of an `NSScrollView`. A scroll moves the clip view; the content's
// own coordinates never change, so a scroll frame costs SwiftUI nothing.
//
// The content gets the parent's whole environment, and each update's
// transaction, so `withAnimation` outside animates inside as before.
// Hover hint preferences bridge up to the enclosing window's
// `notchTooltipClipBox()`, so the scroll view does not install a second layer.

/// Drives a list hosted by `AppKitScrollView` (the counterpart of
/// `ScrollViewProxy`), and reports its scrolling.
@MainActor
final class NotchScrollController {
    /// Where the list is and how big it is, in points.
    struct Geometry: Equatable {
        var offset: CGFloat
        var viewport: CGFloat
        var content: CGFloat
        var atEnd: Bool { offset + viewport >= content - 24 }
    }

    fileprivate(set) weak var scrollView: NSScrollView?
    /// Frames of `notchScrollAnchor` views, in the document's coordinates.
    fileprivate var anchors: [AnyHashable: CGRect] = [:]
    /// A row's frame in the document when no `notchScrollAnchor` reports
    /// one (`MessageTable`).
    var frameProvider: ((AnyHashable) -> CGRect?)?

    /// Every offset or size change, in AppKit's scroll pass (no SwiftUI
    /// state may be written from it directly).
    var geometryChanged: ((Geometry) -> Void)?
    /// A trackpad stroke (with its momentum) began or ended.
    var liveScrollChanged: ((Bool) -> Void)?
    /// A scroll event reached the list (a mouse wheel's notch, or any event
    /// of a trackpad stroke), before it moves the list.
    var wheeled: (() -> Void)?
    /// The reader's own scroll input, in points, + toward the end: each
    /// scroll event's distance, momentum included. Unlike `geometryChanged`,
    /// nothing but the reader moves it (not rows taking their real heights,
    /// not content growing).
    var readerScrolled: ((CGFloat) -> Void)?

    /// While true, the list keeps its end in view when its content grows or
    /// shrinks, as long as the end was in view before the change
    /// (`defaultScrollAnchor(.bottom, for: .sizeChanges)`).
    var keepsEndOnResize = false
    /// True while an arrival glide owns the clip origin (`MessagesScrollRef`);
    /// size changes must not snap to the end and fight the glide.
    var suppressesEndSnap: (() -> Bool)?
    /// The first layout with content shows the end
    /// (`defaultScrollAnchor(.bottom, for: .initialOffset)`).
    var opensAtEnd = false
    var openedAtEnd = false
    /// Set by `holdBottomDistance`: the next change of the content's height
    /// happened above the viewport, so the offset moves by the same amount.
    var holdsAbove = false
    private var holdGeneration = 0
    private(set) var isLiveScrolling = false

    /// `VirtualStack`s inside the list: told of every geometry change and
    /// live-scroll change, and asked to build a row before a jump to it.
    fileprivate struct Observer {
        var geometry: (Geometry) -> Void
        var live: (Bool) -> Void
        var reveal: (AnyHashable) -> Void
    }
    fileprivate var observers: [ObjectIdentifier: Observer] = [:]

    /// The whole of row `id` is on screen, clear of the insets.
    func shows(_ id: AnyHashable, top: CGFloat, bottom: CGFloat) -> Bool {
        guard let shown = geometry, let frame = frameProvider?(id) else { return false }
        return frame.minY >= shown.offset + top - 1 && frame.maxY <= shown.offset + shown.viewport - bottom + 1
    }

    /// Builds the row `id` of the `VirtualStack` holding it, and the rows
    /// around it, so a `scrollTo` it can land on its laid-out frame.
    func reveal(_ id: AnyHashable) {
        for o in observers.values { o.reveal(id) }
    }

    var geometry: Geometry? {
        guard let sv = scrollView, let doc = sv.documentView else { return nil }
        return Geometry(offset: sv.contentView.bounds.minY,
                        viewport: sv.contentView.bounds.height,
                        content: doc.frame.height)
    }

    private var maxOffset: CGFloat {
        guard let sv = scrollView, let doc = sv.documentView else { return 0 }
        return max(0, doc.frame.height - sv.contentView.bounds.height)
    }

    func scrollToEnd(animated: Bool = false) {
        setOffset(maxOffset, animated: animated)
    }

    func scrollToTop(animated: Bool = false) {
        setOffset(0, animated: animated)
    }

    /// Brings the view marked `notchScrollAnchor(id)` into view, placing the
    /// `anchor` point of it at the same point of the viewport. False when no
    /// such view is laid out.
    @discardableResult
    func scrollTo(_ id: AnyHashable, anchor: UnitPoint = .top, animated: Bool = false) -> Bool {
        guard let sv = scrollView, let frame = anchors[id] ?? frameProvider?(id) else { return false }
        let viewport = sv.contentView.bounds.height
        let y = frame.minY + frame.height * anchor.y - viewport * anchor.y
        setOffset(min(max(0, y), maxOffset), animated: animated)
        return true
    }

    /// Content is about to be added above what is shown: keep what is on
    /// screen in place through the growth.
    ///
    /// The offset moves by the change itself, not to a distance taken now: a
    /// stroke still moving the list until the change lands keeps its own
    /// movement.
    func holdBottomDistance() {
        holdsAbove = true
        holdGeneration += 1
        let generation = holdGeneration
        // Only for the growth it was asked for: one that never comes must
        // not move the list at a later, unrelated resize.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.holdGeneration == generation { self?.holdsAbove = false }
        }
    }

    func setOffset(_ y: CGFloat, animated: Bool) {
        guard let sv = scrollView else { return }
        let clip = sv.contentView
        let target = NSPoint(x: clip.bounds.minX, y: y.rounded(.toNearestOrEven))
        guard abs(clip.bounds.minY - target.y) > 0.25 else { return }
        (sv as? AppKitScrollView<EmptyView>.Scroller)?.endCoast()
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(target)
            }
        } else {
            clip.setBoundsOrigin(target)
        }
        sv.reflectScrolledClipView(clip)
    }

    func attach(_ sv: NSScrollView) {
        guard scrollView !== sv else { return }
        scrollView = sv
        anchors = [:]
        openedAtEnd = false
        holdsAbove = false
        isLiveScrolling = false
    }

    /// The list is gone. Its callbacks hold the page that holds this
    /// controller: kept, they would keep every closed page alive.
    func detach(_ sv: NSScrollView) {
        guard scrollView === sv else { return }
        scrollView = nil
        anchors = [:]
        frameProvider = nil
        suppressesEndSnap = nil
    }

    func liveScroll(_ live: Bool) {
        guard live != isLiveScrolling else { return }
        isLiveScrolling = live
        liveScrollChanged?(live)
        for o in observers.values { o.live(live) }
    }

    func reportGeometry() {
        guard let g = geometry else { return }
        geometryChanged?(g)
        for o in observers.values { o.geometry(g) }
    }
}

private struct NotchScrollControllerKey: EnvironmentKey {
    static let defaultValue: NotchScrollController? = nil
}

extension EnvironmentValues {
    /// The `AppKitScrollView` this view is inside, if any.
    var notchScrollController: NotchScrollController? {
        get { self[NotchScrollControllerKey.self] }
        set { self[NotchScrollControllerKey.self] = newValue }
    }
}

private struct NotchScrollAnchor: ViewModifier {
    let id: AnyHashable
    @Environment(\.notchScrollController) private var controller

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(AppKitScrollSpace.name)) } action: { frame in
            controller?.anchors[id] = frame
        }
        .onDisappear { controller?.anchors[id] = nil }
    }
}

extension View {
    /// Marks this view as a target of `NotchScrollController.scrollTo`. Its
    /// frame is read in the list's document, which scrolling does not change.
    func notchScrollAnchor<ID: Hashable>(_ id: ID) -> some View {
        modifier(NotchScrollAnchor(id: AnyHashable(id)))
    }
}

/// Behind a view in a list AppKit scrolls: where the viewport's top is in the
/// view's own coordinates, and the view's height, on every scroll
/// (`GeometryProxy.bounds(of: .scrollView)` is nil in such a list).
struct ListTopReader: NSViewRepresentable {
    var changed: (_ top: CGFloat, _ height: CGFloat) -> Void

    final class Reader: NSView {
        var changed: ((CGFloat, CGFloat) -> Void)?
        private weak var clip: NSClipView?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            clip = window == nil ? nil : enclosingScrollView?.contentView
            guard let clip else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(moved),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
            DispatchQueue.main.async { [weak self] in self?.moved() }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            DispatchQueue.main.async { [weak self] in self?.moved() }
        }

        @objc private func moved() {
            guard let clip else { return }
            changed?(convert(clip.bounds, from: clip).minY, bounds.height)
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader(frame: .zero)
        view.changed = changed
        return view
    }

    func updateNSView(_ view: Reader, context: Context) { view.changed = changed }
}

enum AppKitScrollSpace {
    static let name = "notchAppKitScrollDocument"
}

/// A vertical list scrolled by AppKit (see the note at the top of the file).
struct AppKitScrollView<Content: View>: NSViewRepresentable {
    var controller: NotchScrollController? = nil
    var showsIndicators = false
    /// False: the list does not scroll, and rests at its top.
    var scrollEnabled = true
    /// Trackpad distance against the system's (`Scroller.trackpadGain`).
    var trackpadGain: Double = 1
    @ViewBuilder var content: () -> Content

    final class ContentBox: ObservableObject {
        @Published var view = AnyView(EmptyView())
    }

    struct Root: View {
        @ObservedObject var box: ContentBox
        var body: some View { box.view }
    }

    final class FlippedClip: NSClipView {
        override var isFlipped: Bool { true }
    }

    /// Scroll events only while scrolling is on; otherwise they go to the
    /// next responder (a list that fits, inside one that scrolls).
    final class Scroller: NSScrollView {
        var enabled = true
        /// How much farther a trackpad stroke and its momentum move the
        /// list than the system's own distance.
        var trackpadGain: Double = 1
        weak var controller: NotchScrollController?
        override func scrollWheel(with event: NSEvent) {
            guard enabled else { nextResponder?.scrollWheel(with: event); return }
            if event.phase == .ended || event.momentumPhase == .began || event.momentumPhase == .changed {
                if !coasting { samples = [] }
                coasting = true
            } else {
                endCoast()
            }
            controller?.wheeled?()
            if let readerScrolled = controller?.readerScrolled {
                // A wheel's line deltas are a few units; about 10pt a line.
                let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
                if dy != 0 { readerScrolled(-dy) }
            }
            super.scrollWheel(with: trackpadGain == 1 ? event : Self.amplified(event, by: trackpadGain))
        }

        // MARK: Momentum while the main thread is busy
        //
        // As Loom's scroll glide (github.com/TelegramMessenger/loom): the
        // render server holds the momentum's next moments, so a frame the main
        // thread misses still moves the list. AppKit's momentum stays in charge:
        // each of its steps replaces what the step before foretold, and the
        // foretold part begins only when the next step is late.

        /// How far past the viewport's edge the content is drawn, toward the
        /// end or the start. Nil: the list has no glide of its own.
        var drawnAhead: ((_ towardEnd: Bool) -> CGFloat)?
        private(set) var coasting = false
        private var samples: [(time: CFTimeInterval, y: CGFloat)] = []
        private static var glideKey: String { "notchCoast" }
        private static var foretold: CFTimeInterval { 0.25 }
        /// AppKit's momentum travels `1000 · (r⁴ − (r − t)⁴)` points in `t`
        /// seconds, `r` being the seconds it has left.
        private static var momentum: CGFloat { 1000 }

        /// The momentum moved the list to where it is now.
        func noteCoast() {
            guard coasting else { return }
            samples.append((CACurrentMediaTime(), contentView.bounds.minY))
            if samples.count > 4 { samples.removeFirst() }
        }

        /// Rows above took their real heights: the list's offset changed and
        /// nothing moved on screen.
        func shiftCoast(_ delta: CGFloat) {
            for i in samples.indices { samples[i].y += delta }
        }

        func endCoast() {
            guard coasting else { return }
            coasting = false
            samples = []
            contentView.layer?.removeAnimation(forKey: Self.glideKey)
        }

        /// Hands the momentum's next moments to the render server, with the
        /// commit that shows the offset they start from.
        func issueCoast() {
            guard coasting, let layer = contentView.layer else { return }
            guard let keys = coastKeys() else { layer.removeAnimation(forKey: Self.glideKey); return }
            let glide = CAKeyframeAnimation(keyPath: "bounds.origin.y")
            glide.isAdditive = true
            glide.calculationMode = .discrete
            glide.values = keys.values
            // The last step holds while the main thread stays busy, and goes by
            // itself if no other step comes to replace it.
            let held = keys.duration + 1
            glide.keyTimes = keys.times.map { NSNumber(value: $0 / held) } + [1]
            glide.beginTime = layer.convertTime(keys.start, from: nil)
            glide.duration = held
            layer.add(glide, forKey: Self.glideKey)
        }

        private func coastKeys() -> (start: CFTimeInterval, duration: CFTimeInterval, times: [CFTimeInterval], values: [CGFloat])? {
            guard let first = samples.first, let last = samples.last, last.time - first.time > 0.006,
                  let doc = documentView, let drawnAhead else { return nil }
            let speed = (last.y - first.y) / (last.time - first.time)
            let room = speed > 0 ? doc.frame.height - contentView.bounds.maxY : contentView.bounds.minY
            guard abs(speed) > 120, room > 0 else { return nil }
            // The speed is that of the middle of the samples.
            let left = cbrt(abs(speed) / (4 * Self.momentum)) - (last.time - first.time) / 2
            guard left > 0.02 else { return nil }
            let reach = min(room, drawnAhead(speed > 0))
            guard reach > 0 else { return nil }
            let frame = 1 / Double(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
            // The next step is on screen within two frames when it is on time.
            var times: [CFTimeInterval] = [0], values: [CGFloat] = [0]
            var t = frame
            while t < Self.foretold {
                let travel = Self.momentum * (pow(left, 4) - pow(max(0, left - t), 4))
                times.append(t + frame)
                values.append((speed > 0 ? 1 : -1) * min(travel, reach).rounded())
                t += frame
            }
            return (last.time, Self.foretold + frame * 2, times, values)
        }

        /// The event with its vertical trackpad distance scaled by `gain`. A
        /// mouse wheel's notches are left as they are.
        static func amplified(_ event: NSEvent, by trackpadGain: Double) -> NSEvent {
            guard event.hasPreciseScrollingDeltas, let cg = event.cgEvent?.copy() else { return event }
            let point = cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1,
                                    value: Int64((Double(point) * trackpadGain).rounded()))
            let fixed = cg.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixed * trackpadGain)
            return NSEvent(cgEvent: cg) ?? event
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let box = ContentBox()
        var controller = NotchScrollController()
        var host: NSHostingView<Root>?
        weak var scroll: Scroller?
        var contentHeight: CGFloat = 0
        private var viewportHeight: CGFloat = 0
        private var reportQueued = false

        func attach(_ sv: Scroller) {
            scroll = sv
            sv.controller = controller
            controller.attach(sv)
            let center = NotificationCenter.default
            let clip = sv.contentView
            viewportHeight = clip.bounds.height
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(clipBoundsChanged),
                               name: NSView.boundsDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(clipFrameChanged),
                               name: NSView.frameDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(liveBegan),
                               name: NSScrollView.willStartLiveScrollNotification, object: sv)
            center.addObserver(self, selector: #selector(liveEnded),
                               name: NSScrollView.didEndLiveScrollNotification, object: sv)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func clipBoundsChanged() { controller.reportGeometry() }
        @objc private func clipFrameChanged() { layout() }
        @objc private func liveBegan() { controller.liveScroll(true) }
        @objc private func liveEnded() { controller.liveScroll(false) }

        /// Sizes the document to the clip's width and the content's height,
        /// keeping the end or the bottom distance in view as asked.
        func layout() {
            guard let sv = scroll, let host else { return }
            let clip = sv.contentView
            let newViewport = clip.bounds.height
            let viewportChanged = abs(newViewport - viewportHeight) > 0.25
            let size = NSSize(width: clip.bounds.width, height: max(contentHeight, 1))
            let sizeChanged = host.frame.size != size
            guard sizeChanged || viewportChanged else { return }
            // Judge whether the reader was at the end BEFORE this resize —
            // `clipFrameChanged` runs after `clip.bounds.height` has already
            // shrunk (e.g. the composer grew or the window got shorter), so
            // reading `clip.bounds.height` now would miss the end.
            let priorViewport = viewportHeight > 0 ? viewportHeight : newViewport
            let wasAtEnd = host.frame.height <= 1
                || clip.bounds.minY + priorViewport >= host.frame.height - 24
            viewportHeight = newViewport
            let oldHeight = host.frame.height
            if sizeChanged { host.setFrameSize(size) }
            guard contentHeight > 1 else { return }
            if controller.holdsAbove, sizeChanged {
                controller.holdsAbove = false
                controller.setOffset(max(0, clip.bounds.minY + size.height - oldHeight), animated: false)
            } else if controller.opensAtEnd, !controller.openedAtEnd {
                controller.openedAtEnd = true
                controller.scrollToEnd()
            } else if controller.keepsEndOnResize, wasAtEnd, controller.suppressesEndSnap?() != true {
                controller.scrollToEnd()
            }
            if !sv.enabled, clip.bounds.minY != 0 { controller.setOffset(0, animated: false) }
            controller.reportGeometry()
        }

        func contentHeightChanged(_ h: CGFloat) {
            guard abs(h - contentHeight) > 0.25 else { return }
            contentHeight = h
            layout()
        }
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        if let controller { c.controller = controller }
        return c
    }

    func makeNSView(context: Context) -> Scroller {
        let scroll = Scroller()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = showsIndicators
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .allowed
        let clip = FlippedClip()
        clip.drawsBackground = false
        scroll.contentView = clip
        let host = NSHostingView(rootView: Root(box: context.coordinator.box))
        host.sizingOptions = []
        // The list lays out from its own top. Under a window's titlebar the
        // host otherwise takes the titlebar's height as a top safe area, which
        // moved the content down by that much and put its last row under the
        // composer.
        host.safeAreaRegions = []
        scroll.documentView = host
        context.coordinator.host = host
        context.coordinator.attach(scroll)
        return scroll
    }

    func updateNSView(_ scroll: Scroller, context: Context) {
        let coordinator = context.coordinator
        if let controller, controller !== coordinator.controller {
            coordinator.controller = controller
            scroll.controller = controller
            controller.attach(scroll)
        }
        scroll.enabled = scrollEnabled
        scroll.trackpadGain = trackpadGain
        scroll.verticalScrollElasticity = scrollEnabled ? .allowed : .none
        scroll.hasVerticalScroller = showsIndicators && scrollEnabled
        let env = context.environment
        let ctrl = coordinator.controller
        let view = AnyView(
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak coordinator] h in
                    coordinator?.contentHeightChanged(h)
                }
                .coordinateSpace(name: AppKitScrollSpace.name)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .environment(\.notchScrollController, ctrl)
                .environment(\.self, env)
        )
        // The caller's transaction: a change made in `withAnimation` animates
        // inside the list too.
        withTransaction(context.transaction) { coordinator.box.view = view }
        coordinator.layout()
    }

    /// As `MessageTable.sizeThatFits`: no Auto Layout pass over the content.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Scroller, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_ scroll: Scroller, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }
}

// MARK: - Only the rows near the viewport are built
//
// A table view's arrangement (Telegram's `TableView` on macOS): a row off
// screen is data, not views. `VirtualStack` builds the rows near the
// viewport; every other row is a clear block of its last measured height, or
// of an estimate before it was ever built, so the content's height and the
// scroll position are what they would be with every row built. Without it a
// list built every row it had mounted: each scroll frame cost more the longer
// the thread, and mounting older rows laid the whole list out again.
//
// Scrolling only checks, per frame, whether the built range still covers the
// viewport (two comparisons). While the reader scrolls, rows are built only as
// the viewport is about to reach a stand-in. Once the list rests, the built
// range grows to `idleReach` screens each way, part of a screen at a time, and
// rows past `keepReach` screens go back to stand-ins.

/// The built range and the row heights of one `VirtualStack`.
@MainActor
final class VirtualStackState: ObservableObject {
    /// Bumped when the built range changes.
    @Published private(set) var revision = 0

    private(set) var ids: [AnyHashable] = []
    private(set) var index: [AnyHashable: Int] = [:]
    private var heights: [AnyHashable: CGFloat] = [:]
    /// Each unmeasured row's estimate, worked out once: the positions are
    /// laid out again whenever a built row's height changes, and an estimate
    /// read from the text each time made that cost the whole thread's text.
    private var estimates: [AnyHashable: CGFloat] = [:]
    private var measuredSum: CGFloat = 0
    private var spacing: CGFloat = 0
    private var startsAtEnd = false
    private var estimate: ((AnyHashable) -> CGFloat?)?
    /// The stack's top in the list's document.
    var top: CGFloat = 0
    /// The built range, held by the ids of its ends so it keeps its rows when
    /// rows are added or removed. `lastID` nil: through the last row.
    private var firstID: AnyHashable?
    private var lastID: AnyHashable?
    private var opened = false
    /// The height rows `range` take in the stack, each with the gap after it.
    func span(_ range: Range<Int>) -> CGFloat {
        guard !range.isEmpty else { return 0 }
        layoutOffsets()
        return offsets[range.upperBound] - offsets[range.lowerBound]
    }

    /// Each row's top from the stack's top, and the stack's end last.
    private var offsets: [CGFloat] = []
    private var offsetsValid = false
    private weak var controller: NotchScrollController?
    private var idleWork: DispatchWorkItem?
    private var publishQueued = false

    /// Screens each way the rows are built to once the list rests.
    private static let idleReach: CGFloat = 5
    /// Screens each way kept built while the reader scrolls.
    private static let liveReach: CGFloat = 1.25
    /// Screens each way past which a built row goes back to its stand-in.
    private static let keepReach: CGFloat = 8
    /// How much of the stack is built before the list has a viewport.
    private static let openingReach: CGFloat = 2400

    func sync(ids new: [AnyHashable], spacing: CGFloat, startsAtEnd: Bool,
              estimate: ((AnyHashable) -> CGFloat?)?) {
        self.spacing = spacing
        self.startsAtEnd = startsAtEnd
        self.estimate = estimate
        guard new != ids else { return }
        ids = new
        index = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        offsetsValid = false
    }

    /// The rows to build this render.
    func builtRange() -> Range<Int> {
        let count = ids.count
        guard count > 0 else { return 0..<0 }
        if !opened {
            opened = true
            var reach: CGFloat = 0
            if startsAtEnd {
                var i = count
                while i > 0, reach < Self.openingReach { i -= 1; reach += height(of: ids[i]) + spacing }
                firstID = ids[i]
                lastID = nil
            } else {
                var i = 0
                while i < count, reach < Self.openingReach { reach += height(of: ids[i]) + spacing; i += 1 }
                firstID = ids[0]
                lastID = i >= count ? nil : ids[i - 1]
            }
        }
        return current()
    }

    private func current() -> Range<Int> {
        let count = ids.count
        let lower = firstID.flatMap { index[$0] } ?? (startsAtEnd ? max(0, count - 8) : 0)
        let upper = lastID.flatMap { index[$0] }.map { $0 + 1 } ?? count
        return lower..<max(lower, min(upper, count))
    }

    func height(of id: AnyHashable) -> CGFloat {
        if let h = heights[id] { return h }
        if let e = estimates[id] { return e }
        if let e = estimate?(id) { estimates[id] = e; return e }
        return heights.isEmpty ? 80 : measuredSum / CGFloat(heights.count)
    }

    func measured(_ id: AnyHashable, _ h: CGFloat) {
        let old = heights[id]
        guard old != h else { return }
        measuredSum += h - (old ?? 0)
        heights[id] = h
        offsetsValid = false
    }

    // MARK: Following the list

    func attach(_ controller: NotchScrollController?) {
        guard let controller, self.controller !== controller else { return }
        detach()
        self.controller = controller
        controller.observers[ObjectIdentifier(self)] = .init(
            geometry: { [weak self] g in self?.check(g) },
            live: { [weak self] live in
                if live { self?.idleWork?.cancel() } else { self?.scheduleIdle() }
            },
            reveal: { [weak self] id in self?.reveal(id) })
        if let g = controller.geometry { check(g) }
    }

    func detach() {
        idleWork?.cancel()
        controller?.observers[ObjectIdentifier(self)] = nil
        controller = nil
    }

    fileprivate func layoutOffsets() {
        guard !offsetsValid else { return }
        offsets.removeAll(keepingCapacity: true)
        offsets.reserveCapacity(ids.count + 1)
        var y: CGFloat = 0
        for id in ids {
            offsets.append(y)
            y += height(of: id) + spacing
        }
        offsets.append(y)
        offsetsValid = true
    }

    /// The rows overlapping `lo...hi`, in the stack's coordinates.
    private func rows(from lo: CGFloat, to hi: CGFloat) -> Range<Int> {
        layoutOffsets()
        let count = ids.count
        guard count > 0 else { return 0..<0 }
        // First row whose bottom is past `lo`.
        var a = 0, b = count
        while a < b { let m = (a + b) / 2; if offsets[m + 1] <= lo { a = m + 1 } else { b = m } }
        let lower = min(a, count - 1)
        // First row whose top is at or past `hi`.
        a = lower; b = count
        while a < b { let m = (a + b) / 2; if offsets[m] < hi { a = m + 1 } else { b = m } }
        return lower..<max(lower + 1, a)
    }

    private func viewport(_ g: NotchScrollController.Geometry) -> (top: CGFloat, bottom: CGFloat, unit: CGFloat) {
        let top = g.offset - self.top
        return (top, top + g.viewport, max(g.viewport, 300))
    }

    /// Per scroll frame: build rows only when the viewport nears a stand-in.
    private func check(_ g: NotchScrollController.Geometry) {
        guard opened, !ids.isEmpty else { return }
        let v = viewport(g)
        let built = current()
        let lead = rows(from: v.top - v.unit * Self.liveReach, to: v.bottom + v.unit * Self.liveReach)
        if lead.lowerBound < built.lowerBound || lead.upperBound > built.upperBound {
            let shown = rows(from: v.top, to: v.bottom)
            if shown.lowerBound < built.lowerBound || shown.upperBound > built.upperBound {
                // A jump past the built rows: what is on screen, now.
                let joined = built.upperBound < shown.lowerBound || built.lowerBound > shown.upperBound
                set(joined ? shown : min(built.lowerBound, shown.lowerBound)..<max(built.upperBound, shown.upperBound))
            } else {
                // Ahead of the viewport: one row a frame each way, so the
                // cost of building is spread over the stroke instead of
                // landing on one frame.
                let keep = rows(from: v.top - v.unit * Self.keepReach, to: v.bottom + v.unit * Self.keepReach)
                let lower = lead.lowerBound < built.lowerBound ? built.lowerBound - 1 : built.lowerBound
                let upper = lead.upperBound > built.upperBound ? built.upperBound + 1 : built.upperBound
                let l = max(lower, keep.lowerBound), u = min(upper, keep.upperBound)
                if l < u { set(l..<u) }
            }
        }
        scheduleIdle()
    }

    /// When the list counts as at rest: 0.2 s after its last move. One timer
    /// for a run of moves, not one per frame.
    private var idleDue: CFTimeInterval = 0
    private var idleTimerPending = false

    private func scheduleIdle() {
        idleDue = CACurrentMediaTime() + 0.2
        guard !idleTimerPending else { return }
        idleTimerPending = true
        idleWork?.cancel()
        waitForIdle()
    }

    private func waitForIdle() {
        let wait = idleDue - CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(wait, 0.01)) { [weak self] in
            guard let self else { return }
            if CACurrentMediaTime() < self.idleDue { self.waitForIdle(); return }
            self.idleTimerPending = false
            self.idleStep()
        }
    }

    /// At rest: grow the built range toward `idleReach` screens, part of a
    /// screen per step so a stroke that starts meanwhile meets little work,
    /// and let rows past `keepReach` go.
    private func idleStep() {
        guard let controller, !controller.isLiveScrolling, let g = controller.geometry, !ids.isEmpty else { return }
        let v = viewport(g)
        let target = rows(from: v.top - v.unit * Self.idleReach, to: v.bottom + v.unit * Self.idleReach)
        let keep = rows(from: v.top - v.unit * Self.keepReach, to: v.bottom + v.unit * Self.keepReach)
        let built = current()
        var lower = max(built.lowerBound, keep.lowerBound)
        var upper = min(built.upperBound, keep.upperBound)
        guard lower < upper else { set(target); return }
        // Two rows each way a step: a stroke that starts meanwhile meets at
        // most that much work.
        if lower > target.lowerBound { lower = max(target.lowerBound, lower - 2) }
        if upper < target.upperBound { upper = min(target.upperBound, upper + 2) }
        let next = lower..<upper
        guard next != built else { return }
        set(next)
        let work = DispatchWorkItem { [weak self] in self?.idleStep() }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    /// Builds the rows around `id` (`NotchScrollController.reveal`).
    private func reveal(_ id: AnyHashable) {
        guard let i = index[id] else { return }
        layoutOffsets()
        let unit = max(controller?.geometry?.viewport ?? 600, 300)
        let around = rows(from: offsets[i] - unit * 1.5, to: offsets[i + 1] + unit * 1.5)
        idleWork?.cancel()
        set(around, holding: false)
    }

    private func set(_ range: Range<Int>, holding: Bool = true) {
        let old = current()
        guard range != old, !range.isEmpty, range.upperBound <= ids.count else { return }
        // Rows built above what is shown that were never measured come in at
        // their own height instead of the estimate: keep what is on screen in
        // place, unless never-measured rows come in below as well.
        if holding, range.lowerBound < old.lowerBound,
           ids[range.lowerBound..<old.lowerBound].contains(where: { heights[$0] == nil }),
           !(range.upperBound > old.upperBound
             && ids[old.upperBound..<range.upperBound].contains(where: { heights[$0] == nil })) {
            controller?.holdBottomDistance()
        }
        firstID = ids[range.lowerBound]
        lastID = range.upperBound >= ids.count ? nil : ids[range.upperBound - 1]
        #if DEBUG
        BenchCount.hit("rangeChanges")
        #endif
        guard !publishQueued else { return }
        publishQueued = true
        // Out of AppKit's scroll pass, as a state write.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishQueued = false
            self.revision += 1
        }
    }
}

/// A vertical stack in an `AppKitScrollView` that builds only the rows near
/// the viewport (see the note above `VirtualStackState`). Outside one, every
/// row is built. Each built row is a `notchScrollAnchor`; to scroll to one
/// that is not, `NotchScrollController.reveal` it first.
struct VirtualStack<ID: Hashable, Row: View>: View {
    let ids: [ID]
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 0
    /// The rows built first are the last ones (a chat opens at its end).
    var startsAtEnd = false
    /// A row's height before it was ever built. Without one, the mean of the
    /// rows measured so far.
    var estimate: ((ID) -> CGFloat?)? = nil
    @ViewBuilder let row: (ID) -> Row

    @Environment(\.notchScrollController) private var controller
    @StateObject private var state = VirtualStackState()

    var body: some View {
        let state = state
        let estimate = estimate
        let _ = state.sync(ids: ids.map(AnyHashable.init), spacing: spacing, startsAtEnd: startsAtEnd,
                           estimate: estimate.map { e in { ($0.base as? ID).flatMap(e) } })
        let built = controller == nil ? 0..<ids.count : state.builtRange()
        // The rows before and after the built ones are one clear block each,
        // so the view tree holds only the built rows: a change to the built
        // range costs SwiftUI those rows, not the whole thread.
        let before = state.span(0..<built.lowerBound)
        let after = state.span(built.upperBound..<ids.count)
        VStack(alignment: alignment, spacing: 0) {
            if before > 0 { Color.clear.frame(height: before) }
            VStack(alignment: alignment, spacing: spacing) {
                ForEach(Array(ids[built]), id: \.self) { id in
                    let key = AnyHashable(id)
                    row(id)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                            state.measured(key, h)
                        }
                        .notchScrollAnchor(id)
                }
            }
            if after > 0 { Color.clear.frame(height: after) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(AppKitScrollSpace.name)).minY } action: { y in
            state.top = y
        }
        .onAppear { state.attach(controller) }
        .onChange(of: controller.map(ObjectIdentifier.init)) { _, _ in state.attach(controller) }
        .onDisappear { state.detach() }
    }
}
