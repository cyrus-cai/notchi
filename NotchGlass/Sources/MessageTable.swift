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
        }

        // MARK: Updates

        /// The newest update of a page that is not open, not applied yet.
        private var later: (config: MessageTable, environment: EnvironmentValues)?
        private var laterWork: DispatchWorkItem?

        func update(_ config: MessageTable, environment: EnvironmentValues, transaction: Transaction) {
            if !config.active, self.config != nil {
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
            let native = config.native(id)
            if let cell = cells[id], cell.isNative == (native != nil) {
                if cell.generation != generation || heights[id] == nil { refresh(cell, id: id, native: native) }
                return cell
            }
            cells[id]?.discard()
            let cell: Cell
            if let native {
                cell = Cell(content: NativeMessageRow.RowView(frame: .zero))
                cell.inset = config.sideInset
                cell.trailingInset = config.trailingInset
                cells[id] = cell
                refresh(cell, id: id, native: native)
                if MessageJumps.shared.flash?.turn == id { (cell.content as? NativeMessageRow.RowView)?.light() }
            } else {
                let host = NSHostingView(rootView: root(id))
                host.safeAreaRegions = []
                cell = Cell(content: host)
                cell.inset = config.sideInset
                cell.trailingInset = config.trailingInset
                cells[id] = cell
                cell.generation = generation
                cell.key = config.rowKey?(id)
                cell.builtIn = pass ?? -1
                let h = measure(host)
                setHeight(id, h)
                cell.contentHeight = h
            }
            MotionAnchors.shared.add(cell, for: .cell(id))
            #if DEBUG
            BenchCount.hit(native != nil ? "tableNativeBuilt" : "tableHostBuilt")
            #endif
            return cell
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
                          footer: native.footer, environment: environment)
                let h = view.plan(for: contentWidth)?.rowHeight ?? 0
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
            var hostedBuilt = live && cells.contains(where: { $0.value.superview == nil && !$0.value.isNative }) ? 1 : 0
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
                    if config?.native(id) == nil, cells[id] == nil {
                        if hostedBuilt >= 1 && !onScreen { continue }
                        hostedBuilt += 1
                    }
                    let before = contentHeight(id)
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
            guard let scroller, controller?.isLiveScrolling != true, contentWidth > 0, !ids.isEmpty else { return }
            // Rows off screen wait for the panel's motion to end.
            if PanelMotion.active { idleAgain(after: PanelMotion.remaining + 0.05); return }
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
            // A SwiftUI row built in one step joins the list in the next, as
            // while scrolling: the next stroke can begin between two steps.
            if cells.contains(where: { $0.value.superview == nil }) {
                applyLayout()
                idleAgain()
                return
            }
            let center = clip.midY
            let pending = rows(from: clip.minY - rest, to: clip.maxY + rest)
                .filter { cells[ids[$0]] == nil || heights[ids[$0]] == nil }
                .sorted { abs(rowRect($0).midY - center) < abs(rowRect($1).midY - center) }
            guard !pending.isEmpty else { reportTotal(); return }
            var shift: CGFloat = 0
            var progressed = false
            passes += 1
            // Before the first stroke nothing moves: a row is built and joins
            // the list in one step, to be ready sooner.
            pass = scrolled ? passes : nil
            defer { pass = nil }
            for (n, i) in pending.prefix(2).enumerated() {
                let id = ids[i]
                let hosted = config?.native(id) == nil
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
            if !adjusting {
                prepare(live: true)
                scheduleIdle()
            }
            controller?.reportGeometry()
        }

        @objc private func clipFrameChanged() {
            guard let scroller, let config else { return }
            let width = max(0, scroller.contentView.bounds.width - config.sideInset * 2 - config.trailingInset)
            if abs(width - contentWidth) > 0.25 {
                widthChanged(width)
                refreshVisible(nativeOnly: false)
            }
            invalidate()
            applyLayout()
            prepare(live: false)
            scheduleIdle()
        }

        @objc private func liveBegan() {
            scrolled = true
            controller?.liveScroll(true)
            idleWork?.cancel()
            idlePending = false
        }
        @objc private func liveEnded() { controller?.liveScroll(false); scheduleIdle() }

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
