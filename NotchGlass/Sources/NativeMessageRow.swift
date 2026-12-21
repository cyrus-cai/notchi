import AppKit
import SwiftUI

// MARK: - A message drawn by AppKit
//
// Telegram's chat rows are AppKit views: building one gives a view its
// laid-out text and draws it. A SwiftUI row (`ChatRow`) builds a view graph
// for the answer, its card, layouts, glass, rim, hover and menu modifiers,
// then lays them out and draws them, all on the main thread: 30–40 ms a row
// in a Debug build, the frames a scroll into older messages dropped.
//
// `NativeMessageRow` draws the two most common messages as one AppKit view:
// a settled answer that is one bubble of text (paragraphs, headings, lists,
// quotes, dividers), and a plain question. SwiftUI holds one view for it.
// Every other message stays a `ChatRow` (`ChatRow.nativeRow`).
//
// It draws what the SwiftUI row draws, from the same parts: the bubble's
// width is `FractionWidthLayout`'s (hugging the text up to the column's
// fraction), its padding and corner radius are `ChatBubbleChrome`'s, the
// glass is `SmokedGlassDrawing` as a picture (`StaticGlassSnapshot`), the
// text is `MessageText`'s layout with `MarkdownBlockRow`'s styles, and the
// context menu is the card's own entries.

struct NativeMessageRow: NSViewRepresentable {
    struct Content {
        enum Kind: Equatable {
            case answer(blocks: [MarkdownBlock], source: String)
            case question(text: String, radius: CGFloat, tint: Color)
        }
        let id: UUID
        let kind: Kind
        /// The bubble's text size (`cardFont` / `bubbleFont`).
        let font: CGFloat
        let color: Color
        let sentAt: Date?
        /// Pulled 2 pt up under the question before it (`ChatRow.tightTop`).
        let tightTop: Bool
        let menu: () -> [LGDropdownEntry]
        var reactions: [String] = []
        var onQuickReact: ((String) -> Void)? = nil
    }

    let content: Content
    var highlight: String = ""

    @Environment(\.textScale) private var scale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cardWidthFraction) private var fraction
    @Environment(\.ownMessagesTrailing) private var trailing
    @Environment(\.chatGlassStatic) private var backdrop
    @Environment(\.openURL) private var openURL

    /// Everything the drawing depends on.
    struct Inputs: Equatable {
        var kind: Content.Kind
        var font: CGFloat
        var color: Color
        var sentAt: Date?
        var tightTop: Bool
        var highlight: String
        var scale: CGFloat
        var scheme: ColorScheme
        var fraction: CGFloat
        var trailing: Bool
        var backdrop: ChatGlassStatic
    }

    /// The inputs of `content` in `environment`, for a row outside SwiftUI
    /// (`MessageTable`).
    static func inputs(_ content: Content, highlight: String, environment env: EnvironmentValues) -> Inputs {
        Inputs(kind: content.kind, font: content.font, color: content.color, sentAt: content.sentAt,
               tightTop: content.tightTop, highlight: highlight, scale: env.textScale, scheme: env.colorScheme,
               fraction: env.cardWidthFraction, trailing: env.ownMessagesTrailing,
               backdrop: env.chatGlassStatic ?? .window)
    }

    private var inputs: Inputs {
        Inputs(kind: content.kind, font: content.font, color: content.color, sentAt: content.sentAt,
               tightTop: content.tightTop, highlight: highlight, scale: scale, scheme: scheme,
               fraction: fraction, trailing: trailing, backdrop: backdrop ?? .window)
    }

    func makeNSView(context: Context) -> RowView { RowView(frame: .zero) }

    func updateNSView(_ view: RowView, context: Context) {
        view.menuEntries = content.menu
        view.reactions = content.reactions
        view.onQuickReact = content.onQuickReact
        let open = context.environment.openURL
        view.openURL = { open($0) }
        view.inputs = inputs
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RowView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 400
        nsView.inputs = inputs
        guard let plan = nsView.plan(for: width) else { return nil }
        return CGSize(width: width, height: plan.rowHeight)
    }

    // MARK: Layout

    /// A paragraph of the bubble: its text, style and frame in the row.
    struct Piece: Equatable {
        var raw: String
        var style: MessageTextStyle
        var frame: CGRect
        /// The width its text is laid out at.
        var width: CGFloat
        var selectable: Bool
    }

    struct Plan: Equatable {
        var rowHeight: CGFloat
        var bubble: CGRect
        var radius: CGFloat
        var tint: Color?
        var texts: [Piece]
        var bars: [CGRect]
        var barColor: NSColor
        var dividers: [CGRect]
    }

    /// One block of an answer, before it is placed.
    private struct Spec {
        var text: (raw: String, style: MessageTextStyle)?
        var marker: (raw: String, style: MessageTextStyle)?
        /// The text's leading offset in the content column.
        var inset: CGFloat = 0
        /// The marker's column, for a list item.
        var markerColumn: CGFloat = 0
        var indent: CGFloat = 0
        var quote = false
        var divider = false
    }

    static func plan(_ inputs: Inputs, width: CGFloat) -> Plan {
        switch inputs.kind {
        case .answer(let blocks, let source):
            return answerPlan(inputs, blocks: blocks, source: source, width: width)
        case .question(let text, let radius, let tint):
            return questionPlan(inputs, text: text, radius: radius, tint: tint, width: width)
        }
    }

    private static func style(_ inputs: Inputs, size: CGFloat, weight: NSFont.Weight = .regular,
                              tracking: CGFloat, lineSpacing: CGFloat, color: Color,
                              plain: Bool = false, maxLines: Int = 0,
                              monospacedDigits: Bool = false) -> MessageTextStyle {
        MessageTextStyle(size: size * inputs.scale, weight: weight, tracking: tracking,
                         lineSpacing: lineSpacing,
                         color: NSColor(color), linkColor: NSColor(color),
                         highlight: inputs.highlight, plain: plain, maxLines: maxLines,
                         monospacedDigits: monospacedDigits)
    }

    private static let hPad = ChatBubbleChrome.glassHorizontalPad
    private static let vPad = ChatBubbleChrome.glassVerticalPad
    /// `MarkdownBlocks`' spacing between blocks.
    private static let blockGap: CGFloat = 8

    private static func answerPlan(_ inputs: Inputs, blocks: [MarkdownBlock], source: String,
                                   width: CGFloat) -> Plan {
        let f = inputs.font
        let cache = MessageTextCache.shared
        let color = inputs.color
        // `MarkdownBlockRow`'s styles, block by block.
        var specs: [Spec] = []
        for block in blocks {
            switch block {
            case .paragraph(let text):
                specs.append(Spec(text: (text, style(inputs, size: f, tracking: -0.05, lineSpacing: f * 0.6,
                                                     color: color))))
            case .heading(let level, let text):
                let size = max(f, f + CGFloat(7 - min(level, 5)) * 1.5)
                specs.append(Spec(text: (text, style(inputs, size: size, weight: .semibold, tracking: -0.1,
                                                     lineSpacing: 0, color: color))))
            case .bullet(let text, let indent), .ordered(_, let text, let indent):
                let mark: String
                if case .ordered(let number, _, _) = block {
                    mark = "\(number)."
                } else {
                    mark = indent == 0 ? "•" : indent == 1 ? "◦" : "▪"
                }
                let markerStyle = style(inputs, size: f, weight: .medium, tracking: 0, lineSpacing: 0,
                                        color: color.opacity(0.7), plain: true, monospacedDigits: true)
                let markerWidth = cache.size(mark, markerStyle, width: MessageTextCache.unconstrained).width
                let column = max(16, markerWidth)
                let lead = CGFloat(indent) * 16
                specs.append(Spec(text: (text, style(inputs, size: f, tracking: -0.05, lineSpacing: f * 0.5,
                                                     color: color.opacity(1))),
                                  marker: (mark, markerStyle),
                                  inset: lead + column + 8, markerColumn: column, indent: lead))
            case .quote(let text):
                specs.append(Spec(text: (text, style(inputs, size: f, tracking: -0.05, lineSpacing: f * 0.45,
                                                     color: color.opacity(0.8))),
                                  inset: 13, quote: true))
            case .divider:
                specs.append(Spec(divider: true))
            default:
                break
            }
        }
        // `FractionWidthLayout(hugs:)`: the bubble takes its content's ideal
        // width, up to the column's fraction.
        let limit = width * inputs.fraction
        var ideal: CGFloat = 0
        for spec in specs {
            guard let text = spec.text else { continue }
            ideal = max(ideal, spec.inset + cache.size(text.raw, text.style, width: MessageTextCache.unconstrained).width)
        }
        let atLeast = FractionWidthLayout.minimumLineWidth(source, fontSize: f)
        let bubbleWidth = atLeast < limit ? min(ideal + hPad * 2, limit) : limit
        let inner = bubbleWidth - hPad * 2
        var texts: [Piece] = []
        var bars: [CGRect] = []
        var dividers: [CGRect] = []
        var y = vPad
        for (i, spec) in specs.enumerated() {
            if i > 0 { y += blockGap }
            if spec.divider {
                dividers.append(CGRect(x: hPad, y: y + 4, width: inner, height: 0.5))
                y += 8.5
                continue
            }
            guard let text = spec.text else { continue }
            let textWidth = max(1, inner - spec.inset)
            cache.noteWidth(inner, size: text.style.size)
            let size = cache.size(text.raw, text.style, width: textWidth)
            let top = spec.quote ? y + 2 : y
            texts.append(Piece(raw: text.raw, style: text.style,
                               frame: CGRect(x: hPad + spec.inset, y: top, width: textWidth, height: size.height),
                               width: textWidth, selectable: true))
            if let marker = spec.marker {
                let markerSize = cache.size(marker.raw, marker.style, width: MessageTextCache.unconstrained)
                texts.append(Piece(raw: marker.raw, style: marker.style,
                                   frame: CGRect(x: hPad + spec.indent + spec.markerColumn - markerSize.width, y: top,
                                                 width: markerSize.width, height: markerSize.height),
                                   width: MessageTextCache.unconstrained, selectable: false))
            }
            if spec.quote {
                bars.append(CGRect(x: hPad, y: top, width: 3, height: size.height))
                y += size.height + 4
            } else {
                y += size.height
            }
        }
        let height = y + vPad
        return Plan(rowHeight: height,
                    bubble: CGRect(x: 0, y: 0, width: bubbleWidth, height: height),
                    radius: ChatBubbleChrome.glassRadius(forHeight: height),
                    tint: nil, texts: texts, bars: bars,
                    barColor: NSColor(color.opacity(0.25)), dividers: dividers)
    }

    private static func questionPlan(_ inputs: Inputs, text: String, radius: CGFloat, tint: Color,
                                     width: CGFloat) -> Plan {
        let f = inputs.font
        let cache = MessageTextCache.shared
        // `UserQuestionBubble.questionText`, folded at six lines.
        let st = style(inputs, size: f, weight: .medium, tracking: -0.05, lineSpacing: f * 0.6,
                       color: inputs.color, plain: true, maxLines: 6)
        let limit = width * inputs.fraction
        let ideal = cache.size(text, st, width: MessageTextCache.unconstrained).width
        let bubbleWidth = min(ideal + hPad * 2, limit)
        let textWidth = max(1, bubbleWidth - hPad * 2)
        let size = cache.size(text, st, width: textWidth)
        let height = size.height + vPad * 2
        let x = inputs.trailing ? width - bubbleWidth : 0
        let top: CGFloat = inputs.tightTop ? -2 : 0
        return Plan(rowHeight: height + top,
                    bubble: CGRect(x: x, y: top, width: bubbleWidth, height: height),
                    radius: radius, tint: tint,
                    texts: [Piece(raw: text, style: st,
                                  frame: CGRect(x: x + hPad, y: top + vPad, width: textWidth, height: size.height),
                                  width: textWidth, selectable: true)],
                    bars: [], barColor: .clear, dividers: [])
    }

    // MARK: The view

    final class RowView: NSView {
        var inputs: Inputs? {
            didSet {
                guard inputs != oldValue else { return }
                plans.removeAll()
                needsLayout = true
            }
        }
        var menuEntries: (() -> [LGDropdownEntry])?
        var reactions: [String] = []
        var onQuickReact: ((String) -> Void)? {
            didSet {
                if onQuickReact == nil { hideQuickPill(immediate: true) }
                updateTrackingAreas()
            }
        }
        var openURL: ((URL) -> Void)?

        private var plans: [CGFloat: Plan] = [:]
        private var shown: Plan?
        private let glass = StaticGlassSnapshot.LayerView(frame: .zero)
        private var textViews: [MessageLayoutTextView] = []
        private var lineLayers: [CALayer] = []
        private var hoverTrackingArea: NSTrackingArea?
        private var quickPillHost: NSHostingView<AnyView>?
        private var isHovered = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
            addSubview(glass)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        func plan(for width: CGFloat) -> Plan? {
            guard let inputs else { return nil }
            let key = (width * 2).rounded() / 2
            if let hit = plans[key] { return hit }
            let made = NativeMessageRow.plan(inputs, width: key)
            if plans.count > 4 { plans.removeAll() }
            plans[key] = made
            return made
        }

        override func layout() {
            super.layout()
            guard let inputs, bounds.width > 0, let plan = plan(for: bounds.width) else { return }
            glass.frame = plan.bubble
            glass.inputs = .init(radius: plan.radius, tint: plan.tint, backdrop: inputs.backdrop, scheme: inputs.scheme)
            guard plan != shown else { return }
            shown = plan
            // Text views, reused in order.
            while textViews.count < plan.texts.count {
                let view = MessageLayoutTextView()
                view.onLink = { [weak self] url in self?.openURL?(url) }
                addSubview(view)
                textViews.append(view)
            }
            while textViews.count > plan.texts.count { textViews.removeLast().removeFromSuperview() }
            for (view, piece) in zip(textViews, plan.texts) {
                view.frame = piece.frame
                view.isSelectable = piece.selectable
                view.show(piece.raw, piece.style, width: piece.width)
            }
            // Quote bars and dividers.
            lineLayers.forEach { $0.removeFromSuperlayer() }
            lineLayers = []
            for bar in plan.bars {
                let line = CALayer()
                line.frame = bar
                line.cornerRadius = 1.5
                line.backgroundColor = plan.barColor.cgColor
                layer?.addSublayer(line)
                lineLayers.append(line)
            }
            for divider in plan.dividers {
                let line = CALayer()
                line.frame = divider
                line.backgroundColor = NSColor(Tokens.hairline).cgColor
                layer?.addSublayer(line)
                lineLayers.append(line)
            }
            updateTrackingAreas()
            if isHovered, let host = quickPillHost, !host.isHidden {
                host.frame = pillFrame(for: plan.bubble, size: host.fittingSize)
            }
        }

        // MARK: Hover quick-react pill

        private func pillFrame(for bubble: CGRect, size: CGSize) -> CGRect {
            let trailing = inputs?.trailing ?? false
            let rawX = trailing
                ? bubble.maxX - size.width - 6
                : max(bubble.minX, bubble.maxX - size.width - 6)
            let x = max(0, min(rawX, max(0, bounds.width - size.width)))
            return CGRect(x: x, y: bubble.minY - 6, width: size.width, height: size.height)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = hoverTrackingArea {
                removeTrackingArea(existing)
                hoverTrackingArea = nil
            }
            guard let bubble = shown?.bubble, onQuickReact != nil else { return }
            let pillSize = quickPillHost?.fittingSize ?? CGSize(width: 78, height: 28)
            let trackRect = bubble.union(pillFrame(for: bubble, size: pillSize))
            let area = NSTrackingArea(
                rect: trackRect,
                options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        private func isTopmost(at locationInWindow: NSPoint) -> Bool {
            guard let content = window?.contentView else { return false }
            let point = content.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
            guard let hit = content.hitTest(point) else { return false }
            return hit === self || hit.isDescendant(of: self)
        }

        private func updateHover(with event: NSEvent) {
            if isTopmost(at: event.locationInWindow) {
                if !isHovered {
                    isHovered = true
                    showQuickPill()
                }
                if NSCursor.current == NSCursor.iBeam || NSCursor.current == NSCursor.iBeamCursorForVerticalLayout {
                    NSCursor.arrow.set()
                }
            } else if isHovered {
                isHovered = false
                hideQuickPill()
            }
        }

        override func resetCursorRects() {
            if let bubble = shown?.bubble {
                addCursorRect(bubble, cursor: .arrow)
            }
        }

        override func cursorUpdate(with event: NSEvent) {
            guard isTopmost(at: event.locationInWindow) else { return }
            if NSCursor.current == NSCursor.iBeam || NSCursor.current == NSCursor.iBeamCursorForVerticalLayout {
                NSCursor.arrow.set()
            }
        }

        override func mouseEntered(with event: NSEvent) {
            updateHover(with: event)
        }

        override func mouseMoved(with event: NSEvent) {
            updateHover(with: event)
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
            hideQuickPill()
        }

        private func showQuickPill() {
            guard let onQuickReact, let bubble = shown?.bubble else { return }
            let scheme = inputs?.scheme ?? .light
            let root = AnyView(
                QuickReactionPill(selected: reactions, pick: onQuickReact)
                    .environment(\.colorScheme, scheme)
            )
            let host: NSHostingView<AnyView>
            if let existing = quickPillHost {
                existing.rootView = root
                host = existing
            } else {
                let made = NSHostingView(rootView: root)
                made.wantsLayer = true
                made.layer?.masksToBounds = false
                made.alphaValue = 0
                addSubview(made)
                quickPillHost = made
                host = made
            }
            let size = host.fittingSize
            host.frame = pillFrame(for: bubble, size: size)
            host.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                host.animator().alphaValue = 1
            }
        }

        private func hideQuickPill(immediate: Bool = false) {
            guard let host = quickPillHost else { return }
            if immediate {
                host.alphaValue = 0
                host.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = Tokens.hoverFade
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                host.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak host] in
                Task { @MainActor in
                    guard let self, let host, !self.isHovered else { return }
                    host.isHidden = true
                }
            })
        }

        // MARK: Growing out of the wait bubble

        /// Grows the bubble out of `start` (the wait bubble, in this view) the
        /// way a select's menu grows out of its chip (`LGGrow`, `MenuCardWindow`):
        /// a mask in the growing shape with an edge along it, the text coming
        /// in from 40% to 90% of the way. Run by Core Animation.
        func playGrow(from start: CGRect, pace: Double? = nil) {
            guard let layer, let plan = shown else { return }
            let frames = LGGrow.openFrames
            let card = plan.bubble
            let growPace = pace ?? LGGrow.pace(forHeight: card.height)
            let flip = isFlipped != layer.isGeometryFlipped
            let h = layer.bounds.height
            let paths: [CGPath] = frames.map { f in
                var (rect, r) = LGGrow.shape(p: f.x, body: start, card: card, cardRadius: plan.radius)
                if flip { rect.origin.y = h - rect.maxY }
                r = min(r, rect.width / 2, rect.height / 2)
                return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            }
            let content = frames.map { NSNumber(value: LGGrow.content($0.x)) }

            let mask = CAShapeLayer()
            mask.frame = layer.bounds
            mask.fillColor = NSColor.black.cgColor
            mask.path = paths.last
            let edge = CAShapeLayer()
            edge.frame = layer.bounds
            edge.fillColor = nil
            edge.lineWidth = 1
            edge.zPosition = 1000
            edge.strokeColor = NSColor.white.withAlphaComponent(inputs?.scheme == .light ? 0.9 : 0.22).cgColor
            edge.path = paths.last

            // Held at the wait bubble until the row has been drawn, then run: started
            // at once, its first frames went to drawing the text and the grow stuck.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mask.path = paths.first
            edge.path = paths.first
            layer.mask = mask
            layer.addSublayer(edge)
            for view in textViews { view.layer?.opacity = 0 }
            for line in lineLayers { line.opacity = 0 }
            CATransaction.commit()
            LGFrameWait.after(frames: 2, on: self) { [weak self] in
                self?.runGrow(mask: mask, edge: edge, paths: paths, content: content, pace: growPace)
            }
        }

        private func runGrow(mask: CAShapeLayer, edge: CAShapeLayer, paths: [CGPath], content: [NSNumber], pace: Double) {
            guard let layer, layer.mask === mask else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mask.path = paths.last
            edge.path = paths.last
            for view in textViews { view.layer?.opacity = 1 }
            for line in lineLayers { line.opacity = 1 }
            CATransaction.setCompletionBlock { [weak layer, weak mask, weak edge] in
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                edge?.removeFromSuperlayer()
                if let layer, layer.mask === mask { layer.mask = nil }
                CATransaction.commit()
            }
            mask.add(LGGrow.keys("path", paths, pace: pace), forKey: "lgGrow")
            edge.add(LGGrow.keys("path", paths, pace: pace), forKey: "lgGrow")
            for view in textViews { view.layer?.add(LGGrow.keys("opacity", content, pace: pace), forKey: "lgGrowContent") }
            for line in lineLayers { line.add(LGGrow.keys("opacity", content, pace: pace), forKey: "lgGrowContent") }
            CATransaction.commit()
        }

        // MARK: Hit testing and the menu

        /// Only the bubble (and its hover quick-react pill) is the row's: the
        /// gap beside it belongs to the list (its menu, its scroll).
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            if let host = quickPillHost, !host.isHidden, host.alphaValue > 0.01,
               host.frame.contains(local) {
                return host.hitTest(local) ?? host
            }
            guard let bubble = shown?.bubble else { return nil }
            guard bubble.contains(local) else { return nil }
            return super.hitTest(point) ?? self
        }

        override func rightMouseDown(with event: NSEvent) {
            showMenu()
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { showMenu() } else { super.mouseDown(with: event) }
        }

        func showMenu() {
            guard let entries = menuEntries?() else { return }
            LiquidGlassContextMenuPanel.show(entries: entries, isDark: inputs?.scheme != .light)
        }
    }
}

/// One paragraph of a native row: a selectable text view showing a
/// `MessageTextLayout` from `MessageTextCache`.
final class MessageLayoutTextView: NSTextView, NSTextViewDelegate, MessageSelectableText {
    var onLink: ((URL) -> Void)?
    private var shownKey = ""
    private var shownWidth: CGFloat = -1

    init() {
        let container = NSTextContainer(size: .zero)
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        NSTextStorage().addLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        delegate = self
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        backgroundColor = .clear
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        isAutomaticLinkDetectionEnabled = false
        usesFindBar = false
        allowsUndo = false
        focusRingType = .none
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
        selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Shows `raw` in `style` laid out at `width`, unless it shows it already.
    func show(_ raw: String, _ style: MessageTextStyle, width: CGFloat) {
        let key = style.key(raw)
        guard key != shownKey || abs(width - shownWidth) > 0.25 else { return }
        let layout = MessageTextCache.shared.take(raw, style, width: width)
        shownKey = key
        shownWidth = width
        textContainer?.textView = nil
        layout.container.textView = self
        needsDisplay = true
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url else { return false }
        if let onLink { onLink(url) } else { LinkGate.shared.open(url) }
        return true
    }

    /// The row shows the message's menu, not the text view's.
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        updateArrowOrLinkCursor(for: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        updateArrowOrLinkCursor(for: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        updateArrowOrLinkCursor(for: event.locationInWindow)
    }

    private func updateArrowOrLinkCursor(for windowPoint: NSPoint) {
        if isOverLink(at: windowPoint) {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func isOverLink(at windowPoint: NSPoint) -> Bool {
        guard let layout = layoutManager, let container = textContainer,
              let storage = textStorage, storage.length > 0 else { return false }
        let local = convert(windowPoint, from: nil)
        let origin = textContainerOrigin
        let p = NSPoint(x: local.x - origin.x, y: local.y - origin.y)
        let glyph = layout.glyphIndex(for: p, in: container)
        guard glyph < layout.numberOfGlyphs else { return false }
        let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard rect.contains(p) else { return false }
        let char = layout.characterIndexForGlyph(at: glyph)
        guard char < storage.length else { return false }
        return storage.attribute(.link, at: char, effectiveRange: nil) != nil
    }

    override func rightMouseDown(with event: NSEvent) {
        nextResponder?.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            nextResponder?.rightMouseDown(with: event)
        } else {
            super.mouseDown(with: event)
        }
    }
}
