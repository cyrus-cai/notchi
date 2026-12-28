import AppKit
import Combine
import SwiftUI

// MARK: - The messages in an AppKit list
//
// Telegram keeps a chat's messages in an AppKit table: a row off screen has
// no view, and a row coming into view gets one without the rest of the list
// taking part. In a SwiftUI stack (`VirtualStack`) every change to the built
// rows ran the row closure for all of them and laid the stack out again,
// each frame a scroll built a row.
//
// `MessageTable` is the document of the list's scroll view
// (`AppKitScrollView.Scroller`), and places its rows itself. An
// `NSTableView` was tried first: for rows it had not asked about it used its
// own estimate of their height, revised the estimate as the scroll reached
// more rows, and so changed the document's height on every frame, which the
// end-keeping answered with a scroll and the chat with a render, each frame.
// Here every row's place comes from the coordinator's own heights, and the
// document is exactly their sum.
//
// A settled message of plain text is a `NativeMessageRow.RowView`; every
// other message is its SwiftUI row in an `NSHostingView` of its own. A row's
// height is its plan's (`NativeMessageRow`) or its hosting view's measured
// height; a row never built stands in at an estimate, and is built and
// measured before it comes into view (`prepare`). A row above the viewport
// that changes height moves the offset by as much, so what is on screen
// stays where it is.
//
// What scrolls the list and keeps its end (`NotchScrollController`,
// `MessagesScrollRef`) works on the scroll view and its document's frame, as
// it does with `AppKitScrollView`.

/// The time the panel's shell or page is moving: opening, closing, or a pull
/// into the thread. Work nobody sees yet waits for its end.
@MainActor
enum PanelMotion {
    private static var until: CFTimeInterval = 0
    static var remaining: Double { max(0, until - CACurrentMediaTime()) }
    static var active: Bool { remaining > 0 }
    static func begin(_ seconds: Double = 0.7) { until = max(until, CACurrentMediaTime() + seconds) }
}

struct MessageTable: NSViewRepresentable {
    var controller: NotchScrollController
    var ids: [UUID]
    var gap: CGFloat
    var topInset: CGFloat
    var bottomInset: CGFloat
    var sideInset: CGFloat
    /// More room kept free at the trailing side.
    var trailingInset: CGFloat = 0
    /// A thread shorter than this sits at the bottom (the window's chat).
    var minHeight: CGFloat?
    var scrollEnabled: Bool
    var trackpadGain: Double
    var search: ThreadSearchState
    var estimate: (UUID) -> CGFloat
    var native: (UUID) -> NativeMessageRow.Content?
    var row: (UUID) -> AnyView
    /// What message `id`'s row is drawn from. An update that finds it equal
    /// leaves the row alone. Nil: the row is brought up to date every time.
    var rowKey: ((UUID) -> RowKey?)? = nil
    /// Points of rows above the end built before the list first shows.
    var opensWith: CGFloat = 0
    /// Points each way rows are built to at rest, when more than `idleReach`.
    var restReach: CGFloat = 0
    /// The page is open. A closed or closing page's list keeps its rows as
    /// they are and takes the newest update once nothing moves
    /// (`Coordinator.updateLater`).
    var active = true
    /// The rows' height without the insets, as `VirtualStack` reported it.
    var rowsHeightChanged: (CGFloat) -> Void
    var scrollViewReady: (NSScrollView) -> Void
    /// The list goes away: undo what `scrollViewReady` set.
    var scrollViewClosed: (NSScrollView) -> Void = { _ in }

    struct RowKey: Equatable {
        var turn: NotchModel.Turn
        /// The thread is streaming or is an agent's record.
        var busy: Bool
        /// Its text is on the way to the row, or just landed.
        var arriving: Bool
        var followsUser: Bool
        var media: URL?
        /// The unanswered confirmations under it.
        var unanswered: [UUID] = []
    }

    /// The parts of the environment the rows draw from.
    fileprivate struct Setting: Equatable {
        var scale: CGFloat, scheme: ColorScheme, fraction: CGFloat, topInset: CGFloat
        var look: AppearanceStore.Look
        init(_ e: EnvironmentValues) {
            scale = e.textScale; scheme = e.colorScheme; fraction = e.cardWidthFraction
            topInset = e.stickyScrollTopInset; look = AppearanceStore.shared.look
        }
    }

    typealias Scroller = AppKitScrollView<EmptyView>.Scroller

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Scroller {
        context.coordinator.make()
    }

    func updateNSView(_ scroller: Scroller, context: Context) {
        context.coordinator.update(self, environment: context.environment, transaction: context.transaction)
    }

    /// The list takes the size it is offered. Without this SwiftUI asks the
    /// scroll view for its `fittingSize`, which puts the constraints of every
    /// built row into a new Auto Layout engine, on each layout of the window
    /// a scroll causes: over half of a scroll frame. Telegram's table takes no
    /// part in Auto Layout either (`TGFlipableTableView`).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Scroller, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_ scroller: Scroller, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: Views

    /// The list's document: one cell per built row, placed by the
    /// coordinator from its own heights.
    final class Document: NSView {
        weak var coordinator: Coordinator?
        #if DEBUG
        /// Lists in memory (`IslandMotionBench` prints it): it must not grow
        /// with each open and close.
        nonisolated(unsafe) static var alive = 0
        override init(frame: NSRect) { super.init(frame: frame); Self.alive += 1 }
        required init?(coder: NSCoder) { fatalError() }
        deinit { Self.alive -= 1 }
        #endif
        override var isFlipped: Bool { true }
        /// While a stroke moves the list, the rows take no pointer events
        /// (`PausesPointerWhileScrolling`).
        override func hitTest(_ point: NSPoint) -> NSView? {
            if coordinator?.controller?.isLiveScrolling == true { return nil }
            let local = convert(point, from: superview)
            for subview in subviews.reversed() {
                if let cell = subview as? Cell,
                   cell.overhangFrame.contains(local),
                   let hit = cell.hitTest(local) {
                    return hit
                }
            }
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }
    }

    /// The cell of one message: its content inset by the side gutter.
    final class Cell: NSView {
        /// Top overhang where a bubble's hover quick-react pill peeks above the row.
        static let topOverhang: CGFloat = 10

        let content: NSView
        var inset: CGFloat = 0
        var trailingInset: CGFloat = 0
        /// The content's height, without the gap under the row.
        var contentHeight: CGFloat = 0
        var generation = 0
        /// What the row was last drawn from (`MessageTable.rowKey`).
        var key: RowKey?
        /// The `prepare` call that built it (`mountsLater`).
        var builtIn = -1
        var isNative: Bool { content is NativeMessageRow.RowView }
        /// Its bubbles' glass is parked (`StaticGlassSnapshot.LayerView.park`).
        private(set) var glassParked = false

        /// `again`: a parked row may have drawn new glass since.
        func parkGlass(_ park: Bool, again: Bool = false) {
            guard park != glassParked || again else { return }
            glassParked = park
            func walk(_ view: NSView) {
                if let glass = view as? StaticGlassSnapshot.LayerView {
                    if park { glass.park() } else { glass.unpark() }
                } else {
                    view.subviews.forEach(walk)
                }
            }
            walk(content)
        }

        var overhangFrame: CGRect {
            CGRect(x: frame.minX, y: frame.minY - Self.topOverhang,
                   width: frame.width, height: frame.height + Self.topOverhang)
        }

        init(content: NSView) {
            self.content = content
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            layer?.masksToBounds = false
            addSubview(content)
        }

        required init?(coder: NSCoder) { fatalError() }

        /// Takes the row off the list for good.
        func discard() {
            removeFromSuperview()
            (content as? NativeMessageRow.RowView)?.release()
        }

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            let hitBounds = CGRect(x: bounds.minX, y: bounds.minY - Self.topOverhang,
                                   width: bounds.width, height: bounds.height + Self.topOverhang)
            guard hitBounds.contains(local) else { return nil }
            if let hit = content.hitTest(local) {
                return hit
            }
            let hit = super.hitTest(point)
            return hit === self ? nil : hit
        }

        override func layout() {
            super.layout()
            content.frame = CGRect(x: inset, y: 0, width: max(0, bounds.width - inset * 2 - trailingInset), height: contentHeight)
        }
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject {
        private(set) weak var controller: NotchScrollController?
        private var config: MessageTable?
        private var environment = EnvironmentValues()
        private var setting: Setting?
        /// The reader has moved the list since it was made.
        private var scrolled = false
        private var transaction = Transaction()
        private var scroller: Scroller?
        private var doc: Document?
        private var ids: [UUID] = []
        private var index: [UUID: Int] = [:]
        /// Measured content heights; a row not here stands in at its estimate.
        private var heights: [UUID: CGFloat] = [:]
        private var estimates: [UUID: CGFloat] = [:]
        private var cells: [UUID: Cell] = [:]
        private var generation = 0
        /// Each row's top in the document, and the rows' end last.
        private var offsets: [CGFloat] = []
        private var offsetsValid = false
        private var rowsTotal: CGFloat = 0
        private var reportedTotal: CGFloat = -1
        private var contentWidth: CGFloat = 0
        private var docHeight: CGFloat = 0
        private var viewportHeight: CGFloat = 0
        private var adjusting = false
        private var searchSink: AnyCancellable?
        private var idleWork: DispatchWorkItem?
        /// The `prepare` call or idle step under way that may leave a row out
        /// until the next (`mountsLater`).
        private var pass: Int?
        private var passes = 0

        /// The least a screen counts for below: the card and the notch are half
        /// the window's height, and a stroke covers as many points in them.
        private static let leastScreen: CGFloat = 700
        /// Screens ahead of the viewport a row is built while scrolling, at
        /// most one SwiftUI row a frame.
        private static let liveReach: CGFloat = 1.25
        /// Screens each way rows are built to at rest.
        private static let idleReach: CGFloat = 5
        /// Screens each way past which a built row lets its view go.
        private static let keepReach: CGFloat = 8
        /// Screens each way past which a row's glass is parked, and those
        /// within which it is back.
        private static let parkReach: CGFloat = 2.5
        private static let unparkReach: CGFloat = 1.5
        /// Screens each way rows have their text in place, drawn before it is seen.
        private static let textReach: CGFloat = 1

        #if DEBUG
        /// NOTCH_SCROLLBENCH runs: a line per update and document change, to
        /// ~/Library/Caches/notch-scrollbench/table.log.
        private static let logHandle: FileHandle? = {
            guard ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH"] != nil else { return nil }
            let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("notch-scrollbench/table.log")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try? FileHandle(forWritingTo: url)
        }()
        static func log(_ line: String) {
            guard let logHandle else { return }
            logHandle.write(Data((String(format: "%.3f ", CACurrentMediaTime()) + line + "\n").utf8))
        }
        #endif

        func make() -> Scroller {
            let scroller = Scroller()
            scroller.drawsBackground = false
            scroller.borderType = .noBorder
            scroller.hasHorizontalScroller = false
            scroller.hasVerticalScroller = false
            scroller.autohidesScrollers = true
            scroller.scrollerStyle = .overlay
            scroller.horizontalScrollElasticity = .none
            scroller.verticalScrollElasticity = .allowed
            let clip = AppKitScrollView<EmptyView>.FlippedClip()
            clip.drawsBackground = false
            scroller.contentView = clip
            scroller.drawnAhead = { [weak self] in self?.drawnAhead(towardEnd: $0) ?? 0 }

            let doc = Document(frame: .zero)
            doc.coordinator = self
            doc.wantsLayer = true
            // They draw nothing of their own, whatever their size becomes.
            doc.layerContentsRedrawPolicy = .never
            clip.layerContentsRedrawPolicy = .never
            doc.autoresizesSubviews = false
            doc.layer?.masksToBounds = false
            scroller.documentView = doc
            doc.postsFrameChangedNotifications = true
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(clipBoundsChanged),
                               name: NSView.boundsDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(clipFrameChanged),
                               name: NSView.frameDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(liveBegan),
                               name: NSScrollView.willStartLiveScrollNotification, object: scroller)
            center.addObserver(self, selector: #selector(liveEnded),
                               name: NSScrollView.didEndLiveScrollNotification, object: scroller)
            self.scroller = scroller
            self.doc = doc
            viewportHeight = clip.bounds.height
            return scroller
        }

        func teardown() {
            NotificationCenter.default.removeObserver(self)
            idleWork?.cancel()
            laterWork?.cancel()
            later = nil
            searchSink = nil
            if let scroller {
                config?.scrollViewClosed(scroller)
                controller?.detach(scroller)
            }
            config = nil
            for cell in cells.values { (cell.content as? NativeMessageRow.RowView)?.release() }
            ChatMemory.shared.listChanged(self)
        }

        // MARK: Updates

        /// The newest update of a page that is not open, not applied yet.
        private var later: (config: MessageTable, environment: EnvironmentValues)?
        private var laterWork: DispatchWorkItem?

        #if DEBUG
        /// `OffscreenScrollBench` scrolls the notch's thread while its panel is
        /// closed: its list counts as open.
        static var benchOpens = false
        private var isBenched: Bool { Self.benchOpens && scroller?.window is OffscreenSettingsShot.ParkedWindow }
        #else
        private var isBenched: Bool { false }
        #endif

        /// Its page is open in a window on screen.
        var isOnScreen: Bool { config != nil && active && scroller?.window?.isVisible == true }
        private var active = false
        /// A list that opens builds no rows off screen while its window or
        /// card still comes up.
        private var idleFrom: CFTimeInterval = 0
        private static let openingTime: CFTimeInterval = 0.6

        func update(_ config: MessageTable, environment: EnvironmentValues, transaction: Transaction) {
            let first = self.config == nil
            if first || active != config.active {
                active = config.active
                if !active { textsFollow = false }
                if active { wake() }
                if active, !first { idleFrom = CACurrentMediaTime() + Self.openingTime }
                // Once this update is in and the window is up.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    ChatMemory.shared.listChanged(self)
                }
            }
            if !config.active, !first {
                later = (config, environment)
                updateLater()
                return
            }
            later = nil
            laterWork?.cancel()
            laterWork = nil
            apply(config, environment: environment, transaction: transaction)
        }

        /// One update for all that arrived meanwhile, outside any motion of
        /// the panel, so the list is ready when its page opens.
        private func updateLater() {
            guard laterWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.laterWork = nil
                guard let later = self.later else { return }
                if PanelMotion.active { self.updateLater(); return }
                self.later = nil
                self.apply(later.config, environment: later.environment, transaction: Transaction())
            }
            laterWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }

        private func apply(_ config: MessageTable, environment: EnvironmentValues, transaction: Transaction) {
            guard let scroller else { return }
            #if DEBUG
            BenchCount.hit("tableUpdate")
            BenchCount.counts["tableCells"] = cells.count
            #endif
            let first = self.config == nil
            self.config = config
            self.environment = environment
            self.transaction = transaction
            let setting = Setting(environment)
            let sameSetting = setting == self.setting
            self.setting = setting
            generation += 1
            // The notch's page redraws on any change of its model, also in the
            // middle of a scroll: rows drawn from the same message stay as
            // they are.
            if sameSetting, let rowKey = config.rowKey {
                for (id, cell) in cells where cell.generation == generation - 1 && cell.key != nil {
                    if cell.key == rowKey(id) { cell.generation = generation }
                }
            }

            if controller !== config.controller || first {
                controller = config.controller
                scroller.controller = config.controller
                config.controller.attach(scroller)
                config.controller.frameProvider = { [weak self] id in
                    guard let self, let id = id.base as? UUID, let i = self.index[id] else { return nil }
                    return self.rowRect(i)
                }
                config.scrollViewReady(scroller)
            }
            if first {
                searchSink = config.search.objectWillChange.sink { [weak self] _ in
                    DispatchQueue.main.async { self?.refreshVisible(nativeOnly: true) }
                }
            }
            scroller.enabled = config.scrollEnabled
            scroller.trackpadGain = config.trackpadGain
            scroller.verticalScrollElasticity = config.scrollEnabled ? .allowed : .none

            let width = max(0, scroller.contentView.bounds.width - config.sideInset * 2 - config.trailingInset)
            if abs(width - contentWidth) > 0.25 { widthChanged(width) }

            let old = ids
            let new = config.ids
            if new != old {
                // What is on screen stays where it is, unless the rows are new
                // only at the end (the end-keeping takes care of those).
                let appended = !old.isEmpty && new.count > old.count && Array(new.prefix(old.count)) == old
                let anchor = appended ? nil : firstVisible()
                let gap = removedGap(old: old, new: new)
                ids = new
                index = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                for id in Set(old).subtracting(new) {
                    heights[id] = nil
                    estimates[id] = nil
                    cells[id]?.discard()
                    cells[id] = nil
                }
                // Measure newly appended rows before sizing the document so the
                // arrival glide targets their real height instead of the rough
                // estimate (which otherwise shrinks or grows mid-flight).
                if appended, contentWidth > 0, new.count - old.count <= 4 {
                    for id in new[old.count...] {
                        _ = cell(for: id)
                    }
                }
                invalidate()
                applyLayout()
                if let (id, offset) = anchor, let i = index[id], controller?.holdsAbove != true {
                    setClipY(rowRect(i).minY - offset)
                }
                if let gap { prepare(live: false); close(gap) }
            } else {
                invalidate()
                applyLayout()
            }
            refreshVisible(nativeOnly: false)
            prepare(live: false)
            reportTotal()
            scheduleIdle()
            // Rows brought up to date behind a closed page.
            if !active, !first { ChatMemory.shared.cached() }
        }

        /// A deleted message's place on screen, before its row goes.
        private struct Gap { let index: Int; let top: CGFloat; let bottom: CGFloat; let timing: MessageMotion.Timing }

        private func removedGap(old: [UUID], new: [UUID]) -> Gap? {
            guard let timing = MessageDissolve.collapse, let scroller, new.count == old.count - 1,
                  let at = old.indices.first(where: { $0 >= new.count || new[$0] != old[$0] }) else { return nil }
            let r = rowRect(at), y = scroller.contentView.bounds.minY
            return Gap(index: at, top: r.minY - y, bottom: r.maxY - y, timing: timing)
        }

        /// The rows on both sides of a deleted message, already at their new
        /// places, come from their old ones.
        private func close(_ gap: Gap) {
            guard let scroller else { return }
            layoutOffsets()
            guard gap.index < offsets.count else { return }
            let seam = offsets[gap.index] - scroller.contentView.bounds.minY
            for (id, cell) in cells {
                guard let i = index[id] else { continue }
                MessageMotion.glide(cell, from: (i < gap.index ? gap.top : gap.bottom) - seam,
                                    timing: gap.timing, key: "deletedGap")
            }
        }

        private func widthChanged(_ width: CGFloat) {
            #if DEBUG
            BenchCount.hit("tableWidthChange")
            #endif
            contentWidth = width
            heights.removeAll()
            for cell in cells.values { cell.generation = -1 }
            invalidate()
        }

        /// The first message on screen and its distance from the viewport's top.
        private func firstVisible() -> (UUID, CGFloat)? {
            guard let scroller, !ids.isEmpty else { return nil }
            let clip = scroller.contentView.bounds
            let r = rows(from: clip.minY, to: clip.maxY)
            guard let i = r.first else { return nil }
            return (ids[i], rowRect(i).minY - clip.minY)
        }

        // MARK: Heights and positions

        private func contentHeight(_ id: UUID) -> CGFloat {
            if let h = heights[id] { return h }
            if let e = estimates[id] { return e }
            let e = ceil(config?.estimate(id) ?? 80)
            estimates[id] = e
            return e
        }

        private func rowHeight(_ i: Int) -> CGFloat {
            contentHeight(ids[i]) + (i < ids.count - 1 ? (config?.gap ?? 0) : 0)
        }

        private func invalidate() { offsetsValid = false }

        private var topSpacer: CGFloat {
            guard let config else { return 0 }
            let extra = config.minHeight.map { max(0, $0 - (config.topInset + rowsTotal + config.bottomInset)) } ?? 0
            return config.topInset + extra
        }

        private func layoutOffsets() {
            guard !offsetsValid else { return }
            var total: CGFloat = 0
            for i in ids.indices { total += rowHeight(i) }
            rowsTotal = total
            var y = topSpacer
            offsets.removeAll(keepingCapacity: true)
            offsets.reserveCapacity(ids.count + 1)
            for i in ids.indices {
                offsets.append(y)
                y += rowHeight(i)
            }
            offsets.append(y)
            offsetsValid = true
        }

        private func rowRect(_ i: Int) -> CGRect {
            layoutOffsets()
            return CGRect(x: 0, y: offsets[i], width: doc?.bounds.width ?? 0, height: offsets[i + 1] - offsets[i])
        }

        /// The rows overlapping `lo..<hi` in the document.
        private func rows(from lo: CGFloat, to hi: CGFloat) -> Range<Int> {
            layoutOffsets()
            let count = ids.count
            guard count > 0 else { return 0..<0 }
            var a = 0, b = count
            while a < b { let m = (a + b) / 2; if offsets[m + 1] <= lo { a = m + 1 } else { b = m } }
            let lower = a
            b = count
            while a < b { let m = (a + b) / 2; if offsets[m] < hi { a = m + 1 } else { b = m } }
            return lower..<max(lower, a)
        }

        /// Records a row's measured height. Returns the change.
        @discardableResult
        private func setHeight(_ id: UUID, _ h: CGFloat) -> CGFloat {
            let rounded = ceil(h)
            let old = contentHeight(id)
            heights[id] = rounded
            guard abs(rounded - old) > 0.25 else { return 0 }
            invalidate()
            return rounded - old
        }

        /// Sizes the document and places the built rows' cells. When `shift` is
        /// non-zero (rows above the viewport changed height), moves the clip in
        /// lockstep so on-screen rows stay pinned without fighting `documentChanged`.
        private func applyLayout(shift: CGFloat = 0) {
            guard let doc, let scroller, let config else { return }
            layoutOffsets()
            let width = scroller.contentView.bounds.width
            let height = offsets.last.map { $0 + config.bottomInset } ?? 0
            let oldDoc = docHeight
            let oldClipY = scroller.contentView.bounds.minY
            // Suppress re-entrant `clipBoundsChanged` while resizing the
            // document: shrinking `doc` at the bottom makes AppKit clamp
            // `clip.bounds.minY` synchronously inside `setFrameSize`.
            adjusting = true
            if abs(doc.frame.width - width) > 0.25 || abs(doc.frame.height - height) > 0.25 {
                doc.setFrameSize(NSSize(width: width, height: max(height, 1)))
            }
            // A bubble growing the select menu's way (`LGGrow.layoutUntil`): the
            // rows it pushes glide down with its edge.
            let glides = shift == 0 && LGGrow.laysOut && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            for (id, cell) in cells {
                guard let i = index[id] else { continue }
                let frame = CGRect(x: 0, y: offsets[i], width: width, height: offsets[i + 1] - offsets[i])
                let dy = frame.minY - cell.frame.minY
                let placed = cell.superview === doc
                if !placed, mountsLater(cell, frame) { continue }
                if cell.frame != frame { cell.frame = frame }
                if !placed { doc.addSubview(cell) }
                if glides, placed, abs(dy) > 0.5 { LGGrow.glide(cell, from: dy) }
            }
            adjusting = false
            let pureAboveShift = shift != 0 && abs((doc.frame.height - oldDoc) - shift) <= 1
            if pureAboveShift {
                setClipY(oldClipY + shift)
                documentChanged(oldClipY: oldClipY, shifted: true)
            } else {
                let moved = documentChanged(oldClipY: oldClipY, shifted: false)
                if shift != 0 && !moved { setClipY(oldClipY + shift) }
            }
            // Rows above or below may have shrunk, with no scroll to say that
            // others came near.
            drawAhead(budget: 0)
            parkGlass()
            placeTexts(ahead: 0)
        }

        /// A SwiftUI row built in this scroll frame, still off screen, joins the
        /// list in the next one: building and measuring it, and its first
        /// layout and drawing, are two costs of about the same size, and in one
        /// frame they made it a late one.
        private func mountsLater(_ cell: Cell, _ frame: CGRect) -> Bool {
            guard let pass, cell.builtIn == pass, let scroller else { return false }
            return !frame.intersects(scroller.contentView.bounds)
        }

        /// A hosted row's own report of its height (it laid out again).
        fileprivate func measured(_ id: UUID, _ h: CGFloat) {
            guard let i = index[id], let cell = cells[id], let scroller else { return }
            let above = rowRect(i).maxY <= scroller.contentView.bounds.minY
            let delta = setHeight(id, h)
            cell.contentHeight = h
            cell.needsLayout = true
            guard delta != 0 else { return }
            applyLayout(shift: above ? delta : 0)
            reportTotal()
        }

        private var reportedAt: CFTimeInterval = 0

        private func reportTotal() {
            layoutOffsets()
            guard abs(rowsTotal - reportedTotal) > 0.25, let config else { return }
            reportedTotal = rowsTotal
            reportedAt = CACurrentMediaTime()
            let total = rowsTotal
            #if DEBUG
            BenchCount.hit("tableHeightReport")
            #endif
            // Out of the layout pass, as a state write.
            DispatchQueue.main.async { config.rowsHeightChanged(total) }
        }

        // MARK: Building rows

        /// The cell for message `id`, built (or brought up to date) and
        /// measured.
        @discardableResult
        private func cell(for id: UUID) -> Cell? {
            guard let config, contentWidth > 0 else { return nil }
            let native = benchTime("nativeAsk") { config.native(id) }
            if let cell = cells[id], cell.isNative == (native != nil) {
                if cell.generation != generation || heights[id] == nil { refresh(cell, id: id, native: native) }
                return cell
            }
            cells[id]?.discard()
            let cell: Cell
            if let native {
                cell = Cell(content: begun.removeValue(forKey: id) ?? NativeMessageRow.RowView(frame: .zero))
                cell.inset = config.sideInset
                cell.trailingInset = config.trailingInset
                cells[id] = cell
                (cell.content as? NativeMessageRow.RowView)?.textsFollow = textsFollow
                if native.isHeavy { cell.builtIn = pass ?? -1 }
                benchTime("nativeBuild") { refresh(cell, id: id, native: native) }
                if MessageJumps.shared.flash?.turn == id { (cell.content as? NativeMessageRow.RowView)?.light() }
            } else {
                let host = benchTime("hostMake") { NSHostingView(rootView: root(id)) }
                host.safeAreaRegions = []
                cell = Cell(content: host)
                cell.inset = config.sideInset
                cell.trailingInset = config.trailingInset
                cells[id] = cell
                cell.generation = generation
                cell.key = config.rowKey?(id)
                cell.builtIn = pass ?? -1
                let h = benchTime("hostMeasure") { measure(host) }
                setHeight(id, h)
                cell.contentHeight = h
            }
            MotionAnchors.shared.add(cell, for: .cell(id))
            #if DEBUG
            BenchCount.hit(native != nil ? "tableNativeBuilt" : "tableHostBuilt")
            #endif
            return cell
        }

        /// Rows off screen whose texts are laid out on another thread before
        /// they are built, for the width kept here (`done`: they are).
        private var laidOut: [UUID: (width: CGFloat, done: Bool)] = [:]

        /// Whether the row's texts are laid out; asks for it the first time.
        private func textsReady(_ id: UUID, _ native: NativeMessageRow.Content) -> Bool {
            if let state = laidOut[id], state.width == contentWidth { return state.done }
            guard let config else { return true }
            let width = contentWidth
            laidOut[id] = (width, false)
            let search = config.search
            let inputs = NativeMessageRow.inputs(native, highlight: search.matchSet.contains(id) ? search.query : "",
                                                 environment: environment)
            NativeMessageRow.layOutTexts(inputs, width: width) { [weak self] in
                guard self?.laidOut[id]?.width == width else { return }
                self?.laidOut[id]?.done = true
            }
            return false
        }

        /// Rows whose SwiftUI parts are being made ahead, one a frame: a row with
        /// a card and chips made them all in the frame it was built in.
        private var begun: [UUID: NativeMessageRow.RowView] = [:]

        /// Does one frame's part of building the row off screen. True when all
        /// of them are done and the row can be built.
        private func beginRow(_ id: UUID, _ native: NativeMessageRow.Content) -> Bool {
            guard let config else { return true }
            if let row = begun[id] { return !row.makePart(width: contentWidth) }
            let row = NativeMessageRow.RowView(frame: .zero)
            begun[id] = row
            let search = config.search
            row.show(NativeMessageRow.inputs(native, highlight: search.matchSet.contains(id) ? search.query : "",
                                             environment: environment),
                     content: native, environment: environment)
            _ = row.makePart(width: contentWidth)
            return false
        }

        /// The row's height at the width its root is given. Only here does the
        /// host keep constraints for its size: later changes come from the
        /// root's geometry report, and constraints would bring the whole list
        /// into Auto Layout.
        private func measure(_ host: NSHostingView<AnyView>) -> CGFloat {
            host.sizingOptions = [.intrinsicContentSize]
            defer { host.sizingOptions = [] }
            return host.fittingSize.height
        }

        private func root(_ id: UUID) -> AnyView {
            guard let config else { return AnyView(EmptyView()) }
            let width = contentWidth
            return AnyView(
                config.row(id)
                    .frame(width: width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .coordinateSpace(.named(MessageTable.rowSpace))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] h in
                        self?.measured(id, h)
                    }
                    .environment(\.notchScrollController, config.controller)
                    .environment(\.self, environment)
            )
        }

        private func refresh(_ cell: Cell, id: UUID, native: NativeMessageRow.Content?) {
            cell.generation = generation
            cell.key = config?.rowKey?(id)
            if let native, let view = cell.content as? NativeMessageRow.RowView, let config {
                let search = config.search
                let highlight = search.matchSet.contains(id) ? search.query : ""
                view.menuEntries = native.menu
                let open = environment.openURL
                view.openURL = { open($0) }
                view.show(NativeMessageRow.inputs(native, highlight: highlight, environment: environment),
                          content: native, environment: environment)
                view.heightChanged = { [weak self, weak view] in
                    guard let self, let h = view?.plan(for: self.contentWidth)?.rowHeight else { return }
                    self.measured(id, h)
                }
                let plan = view.plan(for: contentWidth)
                let h = plan?.rowHeight ?? 0
                if let plan {
                    MessageGlyphs.warm(plan.texts.map { ($0.raw, $0.style) }, dark: environment.colorScheme == .dark,
                                       scale: scroller?.window?.backingScaleFactor ?? 2)
                }
                setHeight(id, h)
                cell.contentHeight = h
                cell.needsLayout = true
            } else if let host = cell.content as? NSHostingView<AnyView> {
                let root = root(id)
                withTransaction(transaction) { host.rootView = root }
                if heights[id] == nil {
                    let h = measure(host)
                    setHeight(id, h)
                    cell.contentHeight = h
                    cell.needsLayout = true
                }
            }
        }

        /// Brings the rows on screen up to date with the last update.
        private func refreshVisible(nativeOnly: Bool) {
            guard let scroller, let config, !ids.isEmpty else { return }
            if nativeOnly { generation += 1 }
            let clip = scroller.contentView.bounds
            var shift: CGFloat = 0
            var changed = false
            for i in rows(from: clip.minY, to: clip.maxY) {
                let id = ids[i]
                guard let cell = cells[id] else { continue }
                if nativeOnly && !cell.isNative { continue }
                if !nativeOnly, cell.generation == generation, heights[id] != nil { continue }
                let native = config.native(id)
                let above = rowRect(i).maxY <= clip.minY + shift
                let before = contentHeight(id)
                if cell.isNative != (native != nil) {
                    // The message changed kind (the newest is now an older
                    // one): a new view for its row.
                    cell.discard()
                    cells[id] = nil
                    _ = self.cell(for: id)
                    changed = true
                } else {
                    refresh(cell, id: id, native: native)
                }
                let delta = contentHeight(id) - before
                if abs(delta) > 0.25 { changed = true; if above { shift += delta } }
            }
            if changed || nativeOnly {
                applyLayout(shift: shift)
                reportTotal()
            }
        }

        /// Builds and measures the rows coming into view before they do, at
        /// most one SwiftUI row a call (a frame) unless a row is already on
        /// screen; rows above the viewport that change height move the offset.
        private func prepare(live: Bool) {
            guard let scroller, !ids.isEmpty, contentWidth > 0 else { return }
            let unit = max(scroller.contentView.bounds.height, Self.leastScreen)
            let reach = live ? Self.liveReach : max(0.5, scrolled ? 0 : (config?.opensWith ?? 0) / unit)
            passes += 1
            pass = live ? passes : nil
            defer { pass = nil }
            // A row waiting to join the list takes this frame's turn.
            // Rows off screen are built until this moment; the next frame goes
            // on from there.
            let until = live ? CACurrentMediaTime() + 0.003 : .infinity
            var hostedBuilt = live && cells.contains(where: { $0.value.superview == nil }) ? 1 : 0
            // Second pass covers only the viewport: if height deltas shifted
            // unbuilt rows into view, none are left blank on screen.
            for pass in 0..<2 {
                let clip = scroller.contentView.bounds
                let lo = pass == 0 ? clip.minY - unit * reach : clip.minY
                let hi = pass == 0 ? clip.maxY + unit * reach : clip.maxY
                var shift: CGFloat = 0
                var changed = false
                for i in rows(from: lo, to: hi) {
                    let id = ids[i]
                    if let cell = cells[id], cell.generation == generation, heights[id] != nil {
                        if cell.superview == nil { changed = true }
                        continue
                    }
                    let rect = rowRect(i)
                    let visible = clip.offsetBy(dx: 0, dy: shift)
                    let onScreen = rect.intersects(visible)
                    if live, !onScreen, cells[id] == nil, let native = config?.native(id), !textsReady(id, native) { continue }
                    if cells[id] == nil, config?.native(id)?.isHeavy ?? true {
                        // While the panel opens, one off screen waits for the
                        // motion to end (`idleStep`): building it held the first frame.
                        if hostedBuilt >= 1 || PanelMotion.active, !onScreen { continue }
                        hostedBuilt += 1
                        if live, !onScreen, let native = config?.native(id), !benchTime("nativeBegin", { beginRow(id, native) }) { continue }
                    }
                    let before = contentHeight(id)
                    if !onScreen, CACurrentMediaTime() > until { continue }
                    guard cell(for: id) != nil else { continue }
                    changed = true
                    let delta = contentHeight(id) - before
                    if abs(delta) > 0.25, rect.maxY <= visible.minY { shift += delta }
                }
                guard changed else { break }
                applyLayout(shift: shift)
                reportTotal()
            }
        }

        /// At rest: build the rows within `idleReach` screens, two native ones or
        /// one SwiftUI one a step, and let the views of rows past `keepReach` go.
        private func scheduleIdle() {
            // Redraws must not keep putting the first steps off. They start
            // once the panel's opening is over.
            if !scrolled, config?.opensWith ?? 0 > 0, let idleWork, !idleWork.isCancelled, idlePending { return }
            idleWork?.cancel()
            idlePending = true
            let work = DispatchWorkItem { [weak self] in self?.idleStep() }
            idleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (scrolled || config?.opensWith ?? 0 == 0 ? 0.2 : 0.45), execute: work)
        }

        private var idlePending = false

        private func idleStep() {
            idlePending = false
            // A closed list has the rows it opens with. The rest are built
            // once it is open: each costs a picture of its bubble's glass and a
            // view graph, for a page that may not open for hours.
            guard active || isBenched else {
                // Only the glass of those rows, one step at a time.
                if undrawn.isEmpty { return }
                if PanelMotion.active { idleAgain(after: PanelMotion.remaining + 0.05); return }
                drawAhead(budget: 0.001)
                idleAgain()
                return
            }
            guard let scroller, controller?.isLiveScrolling != true, contentWidth > 0, !ids.isEmpty else { return }
            // Rows off screen wait for the panel's motion to end.
            if PanelMotion.active { idleAgain(after: PanelMotion.remaining + 0.05); return }
            let opening = idleFrom - CACurrentMediaTime()
            if opening > 0 { idleAgain(after: opening); return }
            if !undrawn.isEmpty {
                drawAhead(budget: 0.004)
                idleAgain()
                return
            }
            if placeTexts(ahead: Self.textAhead * 2) { idleAgain(); return }
            let clip = scroller.contentView.bounds
            let unit = max(clip.height, Self.leastScreen)
            let rest = max(unit * Self.idleReach, config?.restReach ?? 0)
            let kept = max(unit * Self.keepReach, rest * 1.3)
            let keep = rows(from: clip.minY - kept, to: clip.maxY + kept)
            for (id, cell) in cells {
                if let i = index[id], !keep.contains(i) {
                    cell.discard()
                    cells[id] = nil
                }
            }
            begun = begun.filter { id, _ in index[id].map(keep.contains) ?? false }
            laidOut = laidOut.filter { id, _ in cells[id] == nil && index[id].map(keep.contains) ?? false }
            // A SwiftUI row built in one step joins the list in the next, as
            // while scrolling: a stroke, or a page's motion, can begin between
            // the two, and together they held the main thread for 0.13 s.
            if cells.contains(where: { $0.value.superview == nil }) {
                applyLayout()
                idleAgain()
                return
            }
            let center = clip.midY
            let pending = rows(from: clip.minY - rest, to: clip.maxY + rest)
                .filter { cells[ids[$0]] == nil || heights[ids[$0]] == nil }
                .sorted { abs(rowRect($0).midY - center) < abs(rowRect($1).midY - center) }
            guard !pending.isEmpty else { reportTotal(); parkGlass(); return }
            var shift: CGFloat = 0
            var progressed = false
            passes += 1
            pass = passes
            defer { pass = nil }
            // After a scroll the next one may begin between two steps, so a
            // row is made ready off the main thread and a part at a time.
            var ready: [Int] = []
            for i in pending.prefix(scrolled ? 6 : 2) where ready.count < 2 {
                let id = ids[i]
                if scrolled, cells[id] == nil, let native = config?.native(id) {
                    guard textsReady(id, native) else { continue }
                    if native.isHeavy, !beginRow(id, native) { break }
                }
                ready.append(i)
            }
            guard !ready.isEmpty else { idleAgain(); return }
            for (n, i) in ready.enumerated() {
                let id = ids[i]
                let hosted = config?.native(id)?.isHeavy ?? true
                if n > 0, hosted { break }
                let rect = rowRect(i)
                let visibleTop = clip.minY + shift
                let before = contentHeight(id)
                guard cell(for: id) != nil else { continue }
                if cells[id] != nil && heights[id] != nil { progressed = true }
                let delta = contentHeight(id) - before
                if abs(delta) > 0.25, rect.maxY <= visibleTop { shift += delta }
                if hosted { break }
            }
            guard progressed else { reportTotal(); return }
            applyLayout(shift: shift)
            // Each report redraws the page. These rows are off screen, so
            // their heights go out together.
            if CACurrentMediaTime() - reportedAt > 0.5 { reportTotal() }
            idleAgain()
        }

        /// The list has been closed for a while (`ChatMemory`): the rows past
        /// those its next opening shows let their views go. Their heights stay,
        /// so nothing moves when they are built again.
        func rest() {
            // Still in sight: a page on its way out.
            guard !active, let scroller, scroller.window?.isVisible != true, let config, !ids.isEmpty else { return }
            let clip = scroller.contentView.bounds
            let reach = max(clip.height, Self.leastScreen, config.opensWith)
            let keep = rows(from: clip.minY - reach, to: clip.maxY + reach)
            for (id, cell) in cells {
                if let i = index[id], !keep.contains(i) {
                    cell.discard()
                    cells[id] = nil
                }
            }
            resting = true
            for cell in cells.values { cell.parkGlass(true, again: true) }
        }

        /// Every row's glass is parked (`rest`).
        private var resting = false

        var window: NSWindow? { scroller?.window }

        /// The list is about to be seen.
        func wake() {
            wokenAt = CACurrentMediaTime()
            drawAhead(budget: 0)
            guard resting else { return }
            resting = false
            parkGlass()
        }

        /// Parks the glass of rows far off screen and brings back that of rows
        /// coming near.
        private func parkGlass() {
            guard !resting, let scroller else { return }
            let clip = scroller.contentView.bounds
            let unit = max(clip.height, Self.leastScreen)
            for cell in cells.values where cell.superview != nil {
                let away = max(clip.minY - cell.frame.maxY, cell.frame.minY - clip.maxY)
                if cell.glassParked {
                    if away < unit * Self.unparkReach { cell.parkGlass(false) }
                } else if away > unit * Self.parkReach {
                    cell.parkGlass(true)
                }
            }
        }

        /// The reader has scrolled since the list was opened: text follows the
        /// viewport (`placeTexts`). Until then every row keeps its own, drawn as
        /// the opening uncovers it.
        private var textsFollow = false {
            didSet {
                guard textsFollow != oldValue else { return }
                let clip = scroller?.contentView.bounds ?? .zero
                let near = clip.insetBy(dx: 0, dy: -max(clip.height, Self.leastScreen, config?.opensWith ?? 0))
                for (id, cell) in cells {
                    guard let row = cell.content as? NativeMessageRow.RowView else { continue }
                    if !textsFollow, !row.hasAllTexts, !cell.frame.intersects(near) {
                        // Built again at rest once the list is open.
                        cell.discard()
                        cells[id] = nil
                    } else {
                        row.textsFollow = textsFollow
                    }
                }
            }
        }

        /// Height of the text placed ahead of the viewport in one frame of a
        /// scroll: about 1.5 ms to make, lay out and draw.
        private static let textAhead: CGFloat = 90

        #if DEBUG
        /// What a frame of the bench would show empty: rows in view with no
        /// cell, and texts and parts missing from those there are.
        func missingInView() -> Int {
            guard let scroller, let doc else { return 0 }
            let clip = scroller.contentView.bounds
            return rows(from: clip.minY, to: clip.maxY).reduce(0) { sum, i in
                guard rowRect(i).intersects(clip) else { return sum }
                guard let cell = cells[ids[i]], cell.superview != nil else { return sum + 1 }
                guard let row = cell.content as? NativeMessageRow.RowView else { return sum }
                return sum + row.missing(in: row.convert(clip, from: doc))
            }
        }
        #endif

        /// Puts texts in view in place, and `ahead` points' height of those
        /// within `textReach`, nearest first; takes out texts far away. True
        /// when it put any in ahead.
        @discardableResult
        private func placeTexts(ahead: CGFloat) -> Bool {
            guard textsFollow, let scroller, let doc else { return false }
            let clip = scroller.contentView.bounds
            let unit = max(clip.height, Self.leastScreen)
            let reach = unit * Self.textReach
            var waiting: [(row: NativeMessageRow.RowView, item: NativeMessageRow.RowView.Item, away: CGFloat, height: CGFloat)] = []
            for cell in cells.values where cell.superview != nil {
                guard let row = cell.content as? NativeMessageRow.RowView else { continue }
                if max(clip.minY - cell.frame.maxY, cell.frame.minY - clip.maxY) > reach * 2 {
                    row.takeOutTexts()
                } else {
                    row.placeTexts(in: row.convert(clip, from: doc), reach: ahead > 0 ? reach : 0, keep: reach * 2) {
                        waiting.append((row, $0, $1, $2))
                    }
                }
            }
            guard ahead > 0, !waiting.isEmpty else { return false }
            waiting.sort { $0.away < $1.away }
            var left = ahead
            for next in waiting {
                next.row.placeAhead(next.item)
                left -= next.height
                if left <= 0 { break }
            }
            return true
        }

        // MARK: Glass drawn ahead

        /// Bubbles built off screen whose glass is not drawn yet. One picture
        /// takes about 2.5 ms, and an answer of several bubbles drew them all
        /// in the frame it was built in.
        private var undrawn: [Undrawn] = []
        private struct Undrawn { weak var glass: StaticGlassSnapshot.LayerView? }

        /// Whether `glass` can wait for `drawAhead`: off screen in an open list,
        /// drawn at the latest when it comes into view, or in a window that is
        /// not up, drawn at the latest when the window is about to be (`wake`).
        func drawsLater(_ glass: StaticGlassSnapshot.LayerView) -> Bool {
            guard let doc, let clip = scroller?.contentView.bounds else { return false }
            if isUnseen {
                ChatMemory.shared.holds(self)
            } else {
                guard active || isBenched || controller?.isLiveScrolling == true,
                      !glass.convert(glass.bounds, to: doc).intersects(clip) else { return false }
            }
            if !undrawn.contains(where: { $0.glass === glass }) { undrawn.append(Undrawn(glass: glass)) }
            if !idlePending { idleAgain() }
            return true
        }

        /// In a window that is not on screen and not about to be. The Notchi
        /// window is built 4 s after launch: its bubbles' glass, drawn in that
        /// one layout, was a quarter of the time it held the main thread.
        private var isUnseen: Bool {
            !active && !isBenched && scroller?.window?.isVisible != true && CACurrentMediaTime() - wokenAt > 1
        }
        private var wokenAt: CFTimeInterval = 0

        /// Draws the glass that has come into view, then the nearest off screen
        /// until `budget` seconds are gone.
        private func drawAhead(budget: CFTimeInterval) {
            guard !undrawn.isEmpty, let doc, let clip = scroller?.contentView.bounds else { return }
            let start = CACurrentMediaTime()
            let unseen = isUnseen
            var waiting: [(glass: StaticGlassSnapshot.LayerView, away: CGFloat)] = []
            for glass in undrawn.compactMap(\.glass) where glass.isDescendant(of: doc) {
                let frame = glass.convert(glass.bounds, to: doc)
                let away = max(clip.minY - frame.maxY, frame.minY - clip.maxY)
                if away < 0, !unseen { glass.drawNow() } else { waiting.append((glass, away)) }
            }
            waiting.sort { $0.away < $1.away }
            var undrawable: Set<ObjectIdentifier> = []
            for next in waiting where !next.glass.isFilling {
                guard CACurrentMediaTime() - start < budget else { break }
                next.glass.drawAhead()
                // Nothing to draw it at (no size any more): its next layout
                // asks again. Waiting for it would keep a closed list awake.
                if !next.glass.isDrawn, !next.glass.isFilling { undrawable.insert(ObjectIdentifier(next.glass)) }
            }
            // One being filled stays until its picture is in.
            undrawn = waiting.filter { !$0.glass.isDrawn && !undrawable.contains(ObjectIdentifier($0.glass)) }.map { Undrawn(glass: $0.glass) }
        }

        private func idleAgain(after delay: Double = 0.03) {
            idlePending = true
            let work = DispatchWorkItem { [weak self] in self?.idleStep() }
            idleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        // MARK: Scrolling

        private func setClipY(_ y: CGFloat) {
            guard let scroller, let doc else { return }
            let clip = scroller.contentView
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            let target = min(max(0, y), maxY).rounded(.toNearestOrEven)
            guard abs(clip.bounds.minY - target) > 0.25 else { return }
            adjusting = true
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: target))
            scroller.reflectScrolledClipView(clip)
            adjusting = false
        }

        private func shiftClip(_ delta: CGFloat) {
            guard let scroller else { return }
            setClipY(scroller.contentView.bounds.minY + delta)
        }

        @objc private func clipBoundsChanged() {
            let y = scroller?.contentView.bounds.minY ?? 0
            defer { shownY = y }
            if adjusting {
                scroller?.shiftCoast(y - shownY)
                placeTexts(ahead: 0)
            } else {
                scroller?.noteCoast()
                let start = CACurrentMediaTime()
                prepare(live: true)
                // A frame that built a row draws only what is in view.
                let light = CACurrentMediaTime() - start < 0.001
                drawAhead(budget: light ? 0.001 : 0)
                placeTexts(ahead: light ? Self.textAhead : 0)
                scheduleIdle()
            }
            parkGlass()
            if !adjusting { scroller?.issueCoast() }
            controller?.reportGeometry()
        }

        /// The offset at the last scroll or shift.
        private var shownY: CGFloat = 0

        /// Points of the list past the viewport's edge whose rows are built and
        /// drawn (`Scroller.issueCoast`).
        private func drawnAhead(towardEnd: Bool) -> CGFloat {
            guard let clip = scroller?.contentView.bounds else { return 0 }
            let waiting = undrawn.compactMap(\.glass)
            var edge = towardEnd ? clip.maxY : clip.minY
            let near = rows(from: clip.minY - clip.height * 2, to: clip.maxY + clip.height * 2)
            for i in towardEnd ? Array(near) : near.reversed() {
                let rect = rowRect(i)
                guard towardEnd ? rect.maxY > edge : rect.minY < edge else {
                    if i == (towardEnd ? ids.count - 1 : 0) { return .greatestFiniteMagnitude }
                    continue
                }
                guard let cell = cells[ids[i]], cell.superview != nil,
                      !waiting.contains(where: { $0.isDescendant(of: cell) }) else { break }
                if textsFollow, let row = cell.content as? NativeMessageRow.RowView, let doc,
                   let text = row.firstUndrawn(towardEnd: towardEnd, past: row.convert(CGPoint(x: 0, y: edge), from: doc).y) {
                    let y = row.convert(CGPoint(x: 0, y: text), to: doc).y
                    edge = towardEnd ? max(edge, y) : min(edge, y)
                    break
                }
                edge = towardEnd ? rect.maxY : rect.minY
                // Past the last row there is nothing to draw.
                if i == (towardEnd ? ids.count - 1 : 0) { return .greatestFiniteMagnitude }
            }
            return towardEnd ? edge - clip.maxY : clip.minY - edge
        }


        @objc private func clipFrameChanged() {
            guard let scroller, let config else { return }
            let width = max(0, scroller.contentView.bounds.width - config.sideInset * 2 - config.trailingInset)
            if abs(width - contentWidth) > 0.25 {
                widthChanged(width)
                refreshVisible(nativeOnly: false)
            }
            // Rows drawn ahead of a scroll are not drawn again for a new size.
            for cell in cells.values where !cell.frame.intersects(scroller.contentView.bounds) {
                (cell.content as? NativeMessageRow.RowView)?.drawTextsInParts()
            }
            invalidate()
            applyLayout()
            prepare(live: false)
            // The panel opening uncovers rows without a scroll.
            drawAhead(budget: 0)
            parkGlass()
            scheduleIdle()
        }

        @objc private func liveBegan() {
            scrolled = true
            textsFollow = true
            controller?.liveScroll(true)
            idleWork?.cancel()
            idlePending = false
        }
        @objc private func liveEnded() { scroller?.endCoast(); controller?.liveScroll(false); scheduleIdle() }

        /// The document's or the viewport's height changed: keep the end or
        /// the place, as `AppKitScrollView` does. Returns true when it moved
        /// the clip itself.
        @discardableResult
        private func documentChanged(oldClipY: CGFloat, shifted: Bool = false) -> Bool {
            guard let scroller, let doc, let controller else { return false }
            let clip = scroller.contentView
            let newDoc = doc.frame.height
            let newViewport = clip.bounds.height
            let docChanged = abs(newDoc - docHeight) > 0.25
            let viewportChanged = abs(newViewport - viewportHeight) > 0.25
            guard docChanged || viewportChanged else { return false }
            #if DEBUG
            BenchCount.hit(docChanged ? "tableDocChange" : "tableViewportChange")
            Self.log("doc \(docHeight)→\(newDoc) viewport \(viewportHeight)→\(newViewport) clipY=\(clip.bounds.minY) rows=\(rowsTotal)")
            #endif
            let priorViewport = viewportHeight > 0 ? viewportHeight : newViewport
            let wasAtEnd = docHeight <= 1 || oldClipY + priorViewport >= docHeight - 24
            let oldDoc = docHeight
            docHeight = newDoc
            viewportHeight = newViewport
            guard rowsTotal > 1 else { return false }
            var moved = false
            if !shifted {
                if controller.holdsAbove, docChanged {
                    controller.holdsAbove = false
                    setClipY(oldClipY + newDoc - oldDoc)
                    moved = true
                } else if controller.opensAtEnd, !controller.openedAtEnd {
                    controller.openedAtEnd = true
                    controller.scrollToEnd()
                    moved = true
                } else if controller.keepsEndOnResize, wasAtEnd, controller.suppressesEndSnap?() != true {
                    controller.scrollToEnd()
                    moved = true
                }
            }
            if !scroller.enabled, clip.bounds.minY != 0 { controller.setOffset(0, animated: false); moved = true }
            controller.reportGeometry()
            return moved
        }
    }
}

// MARK: - Rows moving

extension MessageTable {
    /// The coordinate space of one hosted row: its top-leading corner is the
    /// cell's content origin, as it is for a native row.
    static let rowSpace = "notchMessageTableRow"
}

extension LGGrow {
    /// Until then, rows a layout moves glide to their place on the grow's
    /// leading curve, and the list's height follows it (`MenuBarChat`).
    @MainActor static var layoutUntil = Date.distantPast
    @MainActor static var activePace: Double = 1
    @MainActor static var laysOut: Bool { Date() < layoutUntil }
    /// The rows a resize moves now glide on the grow (a bubble growing).
    @MainActor static func layoutNext(pace: Double = 1) {
        activePace = pace
        layoutUntil = Date().addingTimeInterval(0.15)
    }

    /// Keyframes of `values` over the opening, one per 120 Hz step.
    static func keys(_ keyPath: String, _ values: [Any], additive: Bool = false,
                     holds: Bool = false, pace: Double = 1) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: keyPath)
        a.values = values
        a.duration = openDuration * pace
        a.calculationMode = .linear
        a.isAdditive = additive
        if holds {
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
        }
        return a
    }

    /// Moves `view` (already at its new place) from `dy` points above it,
    /// down the screen, on the leading curve.
    @MainActor static func glide(_ view: NSView, from dy: CGFloat, pace: Double? = nil) {
        guard let layer = view.layer, let host = view.superview else { return }
        // A subview's layer sits in its host view's own coordinates.
        let sign: CGFloat = host.isFlipped ? -1 : 1
        let values = openFrames.map { NSNumber(value: Double(sign * dy) * (1 - ease($0.x, leads: true))) }
        layer.add(keys("position.y", values, additive: true, pace: pace ?? activePace), forKey: "lgGrowGlide")
    }
}
