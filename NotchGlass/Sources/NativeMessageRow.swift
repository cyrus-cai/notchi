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
            case question(text: String, tint: Color)
        }
        let id: UUID
        let kind: Kind
        /// The bubble's text size (`cardFont` / `bubbleFont`).
        let font: CGFloat
        let color: Color
        let sentAt: Date?
        /// Pulled up under the question before it: 2 pt (`ChatRow.tightTop`), 8
        /// in the notch.
        let tightTop: Bool
        let menu: () -> [LGDropdownEntry]
        /// Under a question: its reactions and channel mark, a SwiftUI view.
        var footer: Footer? = nil
    }

    struct Footer {
        /// What `view` draws and acts on; a new one draws it again.
        var key: [String]
        var gap: CGFloat
        var view: () -> AnyView
    }

    let content: Content
    var highlight: String = ""

    @Environment(\.textScale) private var scale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cardWidthFraction) private var fraction
    @Environment(\.ownMessagesTrailing) private var trailing
    @Environment(\.chatGlassStatic) private var backdrop
    @Environment(\.chatBubbleGlass) private var glass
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
        var look: AppearanceStore.Look = AppearanceStore.shared.look
        var footer: [String]?
    }

    /// The inputs of `content` in `environment`, for a row outside SwiftUI
    /// (`MessageTable`).
    static func inputs(_ content: Content, highlight: String, environment env: EnvironmentValues) -> Inputs {
        Inputs(kind: content.kind, font: content.font, color: content.color, sentAt: content.sentAt,
               tightTop: content.tightTop, highlight: highlight, scale: env.textScale, scheme: env.colorScheme,
               fraction: env.cardWidthFraction, trailing: env.ownMessagesTrailing,
               backdrop: env.chatBubbleGlass ? env.chatGlassStatic ?? .window : .panel, footer: content.footer?.key)
    }

    private var inputs: Inputs {
        Inputs(kind: content.kind, font: content.font, color: content.color, sentAt: content.sentAt,
               tightTop: content.tightTop, highlight: highlight, scale: scale, scheme: scheme,
               fraction: fraction, trailing: trailing, backdrop: glass ? backdrop ?? .window : .panel,
               footer: content.footer?.key)
    }

    func makeNSView(context: Context) -> RowView { RowView(frame: .zero) }

    func updateNSView(_ view: RowView, context: Context) {
        view.menuEntries = content.menu
        let open = context.environment.openURL
        view.openURL = { open($0) }
        view.show(inputs, footer: content.footer, environment: context.environment)
    }

    static func dismantleNSView(_ view: RowView, coordinator: ()) { view.release() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RowView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 400
        nsView.show(inputs, footer: content.footer, environment: context.environment)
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
        /// The marker's leading offset, for a nested list item.
        var indent: CGFloat = 0
        var quote = false
        var divider = false
    }

    static func plan(_ inputs: Inputs, width: CGFloat) -> Plan {
        switch inputs.kind {
        case .answer(let blocks, let source):
            return answerPlan(inputs, blocks: blocks, source: source, width: width)
        case .question(let text, let tint):
            return questionPlan(inputs, text: text, tint: tint, width: width)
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

    /// The bubble's padding and corner: a glass bubble's, or the panel's in
    /// the notch.
    private static func pads(_ inputs: Inputs) -> (h: CGFloat, v: CGFloat) {
        inputs.backdrop == .panel ? (ChatBubbleChrome.horizontalPad, ChatBubbleChrome.verticalPad)
            : (ChatBubbleChrome.glassHorizontalPad, ChatBubbleChrome.glassVerticalPad)
    }
    private static func radius(_ inputs: Inputs, height: CGFloat) -> CGFloat {
        inputs.backdrop == .panel ? ChatBubbleChrome.radius(forHeight: height) : ChatBubbleChrome.glassRadius(forHeight: height)
    }
    /// `MarkdownBlocks`' spacing between blocks.
    private static let blockGap: CGFloat = 8

    private static func answerPlan(_ inputs: Inputs, blocks: [MarkdownBlock], source: String,
                                   width: CGFloat) -> Plan {
        let f = inputs.font
        let cache = MessageTextCache.shared
        let (hPad, vPad) = pads(inputs)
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
                let minColumn: CGFloat
                if case .ordered(let number, _, _) = block {
                    mark = "\(number)."
                    minColumn = 16
                } else {
                    minColumn = 8
                    mark = indent == 0 ? "•" : indent == 1 ? "◦" : "▪"
                }
                let markerStyle = style(inputs, size: f, weight: .medium, tracking: 0, lineSpacing: 0,
                                        color: color.opacity(0.7), plain: true, monospacedDigits: true)
                let markerWidth = cache.size(mark, markerStyle, width: MessageTextCache.unconstrained).width
                let column = max(minColumn, markerWidth)
                let lead = CGFloat(indent) * 16
                specs.append(Spec(text: (text, style(inputs, size: f, tracking: -0.05, lineSpacing: f * 0.5,
                                                     color: color.opacity(1))),
                                  marker: (mark, markerStyle),
                                  inset: lead + column + 8, indent: lead))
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
                                   frame: CGRect(x: hPad + spec.indent, y: top,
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
                    radius: radius(inputs, height: height),
                    tint: nil, texts: texts, bars: bars,
                    barColor: NSColor(color.opacity(0.25)), dividers: dividers)
    }

    private static func questionPlan(_ inputs: Inputs, text: String, tint: Color,
                                     width: CGFloat) -> Plan {
        let f = inputs.font
        let cache = MessageTextCache.shared
        let (hPad, vPad) = pads(inputs)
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
        let top: CGFloat = inputs.tightTop ? (inputs.backdrop == .panel ? -8 : -2) : 0
        return Plan(rowHeight: height + top,
                    bubble: CGRect(x: x, y: top, width: bubbleWidth, height: height),
                    radius: radius(inputs, height: height), tint: tint,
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
        var openURL: ((URL) -> Void)?

        /// The footer's view and its size, measured when it is made or changes.
        private var footerHost: NSHostingView<AnyView>?
        private var footerSize: CGSize = .zero
        private var footerGap: CGFloat = 0

        func show(_ new: Inputs, footer: Footer?, environment: EnvironmentValues) {
            guard new != inputs else { return }
            if let footer {
                let root = AnyView(footer.view().fixedSize().environment(\.self, environment))
                let host: NSHostingView<AnyView>
                if let footerHost {
                    footerHost.rootView = root
                    host = footerHost
                } else {
                    host = NSHostingView(rootView: root)
                    host.safeAreaRegions = []
                    host.wantsLayer = true
                    host.layer?.masksToBounds = false
                    footerHost = host
                }
                host.sizingOptions = [.intrinsicContentSize]
                footerSize = host.fittingSize
                host.sizingOptions = []
                footerGap = footer.gap
                if host.superview == nil { addSubview(host) }
            } else {
                footerHost?.removeFromSuperview()
                footerHost = nil
                footerSize = .zero
            }
            inputs = new
        }

        private var plans: [CGFloat: Plan] = [:]
        private var shown: Plan?
        private let glass = StaticGlassSnapshot.LayerView(frame: .zero)
        private var textViews: [MessageLayoutTextView] = []
        private var lineLayers: [CALayer] = []
        private var flash: CALayer?
        private var hoverTrackingArea: NSTrackingArea?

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
            var made = NativeMessageRow.plan(inputs, width: key)
            if footerHost != nil { made.rowHeight += footerGap + footerSize.height }
            if plans.count > 4 { plans.removeAll() }
            plans[key] = made
            return made
        }

        override func layout() {
            super.layout()
            guard let inputs, bounds.width > 0, let plan = plan(for: bounds.width) else { return }
            glass.frame = plan.bubble
            glass.inputs = .init(radius: plan.radius, tint: plan.tint, backdrop: inputs.backdrop, scheme: inputs.scheme,
                                 look: inputs.look)
            if let footerHost {
                footerHost.frame = CGRect(x: inputs.trailing ? plan.bubble.maxX - footerSize.width : plan.bubble.minX,
                                          y: plan.bubble.maxY + footerGap,
                                          width: footerSize.width, height: footerSize.height)
            }
            guard plan != shown else { return }
            shown = plan
            // Text views, reused in order.
            while textViews.count < plan.texts.count {
                let view = MessageLayoutTextView()
                view.onLink = { [weak self] url in self?.openURL?(url) }
                addSubview(view)
                textViews.append(view)
            }
            while textViews.count > plan.texts.count {
                let view = textViews.removeLast()
                view.removeFromSuperview()
                view.release()
            }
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
        }

        /// The message a jump landed on: as `MessageFlashFill`.
        func light() {
            needsLayout = true
            layoutSubtreeIfNeeded()
            guard let bubble = shown?.bubble, let radius = shown?.radius, let layer, let under = glass.layer else { return }
            flash?.removeFromSuperlayer()
            let light = CALayer()
            light.frame = bubble
            light.cornerRadius = radius
            light.cornerCurve = .continuous
            light.backgroundColor = NSColor(NotchModel.Panel.chat.intentTint)
                .withAlphaComponent(MessageMotion.highlightOpacity).cgColor
            light.opacity = 0
            layer.insertSublayer(light, above: under)
            flash = light
            let rise = MessageMotion.highlightIn.duration, total = rise + MessageMotion.highlightOut.duration
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = [0, 1, 0]
            a.keyTimes = [0, NSNumber(value: rise / total), 1]
            a.duration = total
            CATransaction.begin()
            CATransaction.setCompletionBlock { light.removeFromSuperlayer() }
            light.add(a, forKey: "light")
            CATransaction.commit()
        }

        /// The row is going away: its text layouts go back to the cache.
        func release() {
            textViews.forEach { $0.release() }
            shown = nil
        }

        // MARK: Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = hoverTrackingArea {
                removeTrackingArea(existing)
                hoverTrackingArea = nil
            }
            guard let bubble = shown?.bubble else { return }
            let area = NSTrackingArea(
                rect: bubble,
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

        private func keepArrow(with event: NSEvent) {
            guard isTopmost(at: event.locationInWindow) else { return }
            if NSCursor.current == NSCursor.iBeam || NSCursor.current == NSCursor.iBeamCursorForVerticalLayout {
                NSCursor.arrow.set()
            }
        }

        override func resetCursorRects() {
            if let bubble = shown?.bubble {
                addCursorRect(bubble, cursor: .arrow)
            }
        }

        override func cursorUpdate(with event: NSEvent) {
            keepArrow(with: event)
        }

        override func mouseEntered(with event: NSEvent) {
            keepArrow(with: event)
        }

        override func mouseMoved(with event: NSEvent) {
            keepArrow(with: event)
        }

        // MARK: Hit testing and the menu

        /// Only the bubble is the row's: the gap beside it belongs to the
        /// list (its menu, its scroll).
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            if let footerHost, footerHost.frame.contains(local) { return footerHost.hitTest(local) }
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
            // Each paragraph is a text view of its own. Text selected in one
            // is what Quote takes, wherever in the bubble the click landed.
            SelectionQuote.noteSelection(in: textViews)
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
    private var held: MessageTextLayout?

    /// The view is going away: its layout goes back to the cache.
    func release() {
        guard let held else { return }
        self.held = nil
        shownKey = ""
        shownWidth = -1
        MessageTextCache.shared.giveBack(held)
    }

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
        release()
        let layout = MessageTextCache.shared.take(raw, style, width: width)
        held = layout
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
