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
// a settled answer in one or more bubbles of text (paragraphs, headings,
// lists, quotes, dividers), and a plain question. SwiftUI holds one view for it.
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
            case answer([AnswerPart])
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
        /// The menu of the row's bubble at an index.
        let menu: (Int) -> [LGDropdownEntry]
        /// Under a question: its reactions and channel mark, a SwiftUI view.
        var footer: Footer? = nil
        /// An answer's SwiftUI parts: a link's card, and the chips under a bubble.
        var card: ((AnswerPart) -> AnyView)? = nil
        var chips: ((AnswerPart) -> AnyView)? = nil

        /// The row holds SwiftUI views, which take a frame of their own to build.
        var isHeavy: Bool {
            guard case .answer(let parts) = kind else { return footer != nil }
            return parts.contains { $0.link != nil || $0.footer != nil }
        }
    }

    /// One bubble of an answer (`AssistantTurnView.nativeParts`).
    struct AnswerPart: Equatable {
        /// What its reactions are kept under.
        var segment: String
        var blocks: [MarkdownBlock]
        var source: String
        /// A link's card instead of text, a SwiftUI view in the row.
        var link: Link? = nil
        /// What the chips under it draw; nil without chips.
        var footer: [String]? = nil

        struct Link: Equatable {
            var url: URL
            var title: String?
        }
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
        view.show(inputs, content: content, environment: context.environment)
    }

    static func dismantleNSView(_ view: RowView, coordinator: ()) { view.release() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RowView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 400
        nsView.show(inputs, content: content, environment: context.environment)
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

    struct Bubble: Equatable {
        var frame: CGRect
        var radius: CGFloat
        var tint: Color?
        /// False for a link's card, which draws its own.
        var glass = true
    }

    struct Plan: Equatable {
        var rowHeight: CGFloat
        var bubbles: [Bubble]
        var texts: [Piece]
        var bars: [CGRect]
        var barColor: NSColor
        var dividers: [CGRect]
        /// The SwiftUI parts' frames.
        var hosted: [Hosted: CGRect] = [:]
    }

    /// A SwiftUI part of the row: the card or the chips of the answer's bubble
    /// at an index.
    enum Hosted: Hashable { case card(Int), chips(Int) }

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

    /// `size` measures a SwiftUI part at the row's width.
    static func plan(_ inputs: Inputs, width: CGFloat, size: (Hosted) -> CGSize) -> Plan {
        switch inputs.kind {
        case .answer(let parts):
            return answerPlan(inputs, parts: parts, width: width, size: size)
        case .question(let text, let tint):
            return questionPlan(inputs, text: text, tint: tint, width: width)
        }
    }

    private static let textQueue = DispatchQueue(label: "notch.row-text", qos: .userInitiated)

    /// Lays out the row's texts off the main thread, into `MessageTextCache`:
    /// the plan made after `done` finds every size there.
    static func layOutTexts(_ inputs: Inputs, width: CGFloat, done: @escaping () -> Void) {
        let key = (width * 2).rounded() / 2
        textQueue.async {
            _ = plan(inputs, width: key) { _ in .zero }
            DispatchQueue.main.async(execute: done)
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
    /// The gap between two bubbles of an answer (`AssistantTurnView.body`).
    private static let bubbleGap: CGFloat = 6

    private static func answerPlan(_ inputs: Inputs, parts: [AnswerPart], width: CGFloat,
                                   size: (Hosted) -> CGSize) -> Plan {
        var plan = Plan(rowHeight: 0, bubbles: [], texts: [], bars: [],
                        barColor: NSColor(inputs.color.opacity(0.25)), dividers: [])
        for (i, part) in parts.enumerated() {
            let top = plan.bubbles.isEmpty ? 0 : plan.rowHeight + bubbleGap
            if part.link != nil {
                let frame = CGRect(x: 0, y: top, width: width, height: size(.card(i)).height)
                plan.hosted[.card(i)] = frame
                plan.bubbles.append(Bubble(frame: frame, radius: 0, tint: nil, glass: false))
                plan.rowHeight = frame.maxY
            } else {
                add(part, at: top, to: &plan, inputs, width: width)
            }
            if part.footer != nil {
                let chips = size(.chips(i))
                plan.hosted[.chips(i)] = CGRect(x: 0, y: plan.rowHeight + bubbleGap, width: chips.width, height: chips.height)
                plan.rowHeight += bubbleGap + chips.height
            }
        }
        return plan
    }

    private static func add(_ part: AnswerPart, at top: CGFloat, to plan: inout Plan, _ inputs: Inputs,
                            width: CGFloat) {
        let blocks = part.blocks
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
        let atLeast = FractionWidthLayout.minimumLineWidth(part.source, fontSize: f)
        let bubbleWidth = atLeast < limit ? min(ideal + hPad * 2, limit) : limit
        let inner = bubbleWidth - hPad * 2
        var y = top + vPad
        for (i, spec) in specs.enumerated() {
            if i > 0 { y += blockGap }
            if spec.divider {
                plan.dividers.append(CGRect(x: hPad, y: y + 4, width: inner, height: 0.5))
                y += 8.5
                continue
            }
            guard let text = spec.text else { continue }
            let textWidth = max(1, inner - spec.inset)
            cache.noteWidth(inner, size: text.style.size)
            let size = cache.size(text.raw, text.style, width: textWidth)
            let textTop = spec.quote ? y + 2 : y
            plan.texts.append(Piece(raw: text.raw, style: text.style,
                               frame: CGRect(x: hPad + spec.inset, y: textTop, width: textWidth, height: size.height),
                               width: textWidth, selectable: true))
            if let marker = spec.marker {
                let markerSize = cache.size(marker.raw, marker.style, width: MessageTextCache.unconstrained)
                plan.texts.append(Piece(raw: marker.raw, style: marker.style,
                                   frame: CGRect(x: hPad + spec.indent, y: textTop,
                                                 width: markerSize.width, height: markerSize.height),
                                   width: MessageTextCache.unconstrained, selectable: false))
            }
            if spec.quote {
                plan.bars.append(CGRect(x: hPad, y: textTop, width: 3, height: size.height))
                y += size.height + 4
            } else {
                y += size.height
            }
        }
        let height = y + vPad - top
        plan.bubbles.append(Bubble(frame: CGRect(x: 0, y: top, width: bubbleWidth, height: height),
                                   radius: radius(inputs, height: height), tint: nil))
        plan.rowHeight = top + height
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
                    bubbles: [Bubble(frame: CGRect(x: x, y: top, width: bubbleWidth, height: height),
                                     radius: radius(inputs, height: height), tint: tint)],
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
        var menuEntries: ((Int) -> [LGDropdownEntry])?
        var openURL: ((URL) -> Void)?

        /// The footer's view and its size, measured when it is made or changes.
        private var footerHost: NSHostingView<AnyView>?
        private var footerSize: CGSize = .zero
        private var footerGap: CGFloat = 0

        /// The answer's SwiftUI parts, and what each is made of.
        private var hosts: [Hosted: Host] = [:]
        private var content: Content?
        private var environment = EnvironmentValues()
        /// A SwiftUI part took another height by itself (a card's page came in).
        var heightChanged: (() -> Void)?

        private final class Host {
            let view: NSHostingView<AnyView>
            var part: AnswerPart
            var width: CGFloat
            var size: CGSize = .zero
            init(_ view: NSHostingView<AnyView>, _ part: AnswerPart, _ width: CGFloat) {
                self.view = view; self.part = part; self.width = width
            }
        }

        /// The size of a SwiftUI part in a row `width` wide, made on first use.
        private func size(of id: Hosted, width: CGFloat) -> CGSize {
            guard let content, case .answer(let parts) = content.kind else { return .zero }
            let part: AnswerPart, made: AnyView?
            switch id {
            case .card(let i): part = parts[i]; made = content.card?(part)
            case .chips(let i): part = parts[i]; made = content.chips?(part)
            }
            if let host = hosts[id], host.part == part, host.width == width { return host.size }
            let view = made ?? AnyView(EmptyView())
            let root: AnyView
            if case .card = id {
                root = AnyView(view.frame(width: width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] in self?.hosted(id, tookHeight: $0) }
                    .environment(\.self, environment))
            } else {
                root = AnyView(view.fixedSize().environment(\.self, environment))
            }
            let host: Host
            if let old = hosts[id] {
                host = old
                host.part = part
                host.width = width
                host.view.rootView = root
            } else {
                let view = NSHostingView(rootView: root)
                view.safeAreaRegions = []
                view.wantsLayer = true
                view.layer?.masksToBounds = false
                host = Host(view, part, width)
                hosts[id] = host
            }
            host.view.sizingOptions = [.intrinsicContentSize]
            host.size = benchTime("partMeasure") { host.view.fittingSize }
            host.size.height = ceil(host.size.height)
            host.view.sizingOptions = []
            return host.size
        }

        private func hosted(_ id: Hosted, tookHeight height: CGFloat) {
            guard let host = hosts[id], abs(ceil(height) - host.size.height) > 0.5 else { return }
            host.size.height = ceil(height)
            plans.removeAll()
            needsLayout = true
            heightChanged?()
        }

        func show(_ new: Inputs, content: Content, environment: EnvironmentValues) {
            self.content = content
            self.environment = environment
            guard new != inputs else { return }
            // Drawn for another look, scale or scheme: made again.
            if let inputs {
                var old = inputs
                old.kind = new.kind
                if old != new { for host in hosts.values { host.width = -1 } }
            }
            let footer = content.footer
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
                footerSize = benchTime("partMeasure") { host.fittingSize }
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
        /// One a bubble, under the texts.
        private var glasses: [StaticGlassSnapshot.LayerView] = []
        /// One a text of `shown`, made when it is first placed: an answer of
        /// twenty paragraphs made and drew them all in the frame it joined
        /// the list in.
        private var textViews: [MessageLayoutTextView?] = []

        /// The list places this row's texts as they come near the viewport
        /// (`placeTexts`). Otherwise each is in the row from its first layout.
        /// A text in the row but outside the viewport is asked to draw on
        /// every commit of a scroll.
        var textsFollow = false {
            didSet {
                guard !textsFollow, oldValue else { return }
                for i in textViews.indices { placeText(i, whole: false) }
                for id in shown?.hosted.keys ?? [:].keys {
                    if let view = hosts[id]?.view, view.superview == nil { addSubview(view) }
                }
            }
        }

        /// Every text of the row has its view.
        var hasAllTexts: Bool { shown != nil && !textViews.contains { $0 == nil } }

        private func placeText(_ i: Int, whole: Bool) {
            guard let shown, shown.texts.indices.contains(i) else { return }
            let view = textViews[i] ?? {
                let view = MessageLayoutTextView()
                view.onLink = { [weak self] url in self?.openURL?(url) }
                textViews[i] = view
                fill(view, with: shown.texts[i])
                return view
            }()
            view.drawsWhole = whole
            if view.superview == nil { addSubview(view) }
        }

        private func fill(_ view: MessageLayoutTextView, with piece: Piece) {
            view.frame = piece.frame
            view.isSelectable = piece.selectable
            view.show(piece.raw, piece.style, width: piece.width)
        }

        /// The text is in the row and drawn whole (`MessageLayoutTextView.drawsWhole`).
        private func isReady(_ i: Int) -> Bool {
            guard let view = textViews[i] else { return false }
            return view.superview != nil && view.drawsWhole
        }

        /// A text of the row, or one of its SwiftUI parts.
        enum Item { case text(Int), part(Hosted) }

        /// Places the texts inside `clip` (the viewport, in the row's own
        /// coordinates), takes out those farther than `keep` from it, and
        /// calls `waiting` with those nearer than `reach` not drawn yet: how
        /// far away and how tall. The same for SwiftUI parts, which stay once
        /// they are in.
        func placeTexts(in clip: CGRect, reach: CGFloat, keep: CGFloat, waiting: (Item, CGFloat, CGFloat) -> Void) {
            guard textsFollow, let shown, textViews.count == shown.texts.count else { return }
            for (id, frame) in shown.hosted where hosts[id]?.view.superview == nil {
                let away = max(clip.minY - frame.maxY, frame.minY - clip.maxY)
                if away < 0 { placeAhead(.part(id)) } else if away < reach { waiting(.part(id), away, .infinity) }
            }
            for (i, piece) in shown.texts.enumerated() {
                let away = max(clip.minY - piece.frame.maxY, piece.frame.minY - clip.maxY)
                if away < 0 {
                    if !isReady(i) { placeText(i, whole: true) }
                } else if away > keep {
                    takeOutText(i)
                } else if away < reach, !isReady(i) {
                    waiting(.text(i), away, piece.frame.height)
                }
            }
        }

        #if DEBUG
        /// Texts and SwiftUI parts inside `clip` that are not in the row
        /// (`scripts/scroll-bench.sh`: always 0).
        func missing(in clip: CGRect) -> Int {
            guard let shown else { return 1 }
            return shown.texts.indices.filter { shown.texts[$0].frame.intersects(clip) && textViews[$0]?.superview == nil }.count
                + shown.hosted.filter { $0.value.intersects(clip) && hosts[$0.key]?.view.superview == nil }.count
        }
        #endif

        /// One of those `placeTexts` found waiting.
        func placeAhead(_ item: Item) {
            switch item {
            case .text(let i): placeText(i, whole: true)
            case .part(let id): if let view = hosts[id]?.view { addSubview(view) }
            }
        }

        /// Makes and measures one SwiftUI part the row `width` wide needs and
        /// does not have yet. False when there was none.
        func makePart(width: CGFloat) -> Bool {
            guard case .answer(let parts)? = inputs?.kind else { return false }
            let key = (width * 2).rounded() / 2
            for (i, part) in parts.enumerated() {
                for id in [part.link != nil ? Hosted.card(i) : nil, part.footer != nil ? .chips(i) : nil].compactMap({ $0 })
                where hosts[id]?.width != key {
                    _ = size(of: id, width: key)
                    return true
                }
            }
            return false
        }

        /// The row is far off screen.
        func takeOutTexts() { textViews.indices.forEach(takeOutText) }

        /// A text the reader has selected something in stays.
        private func takeOutText(_ i: Int) {
            guard let view = textViews[i], view.superview != nil, window?.firstResponder !== view else { return }
            view.removeFromSuperview()
        }

        /// The texts in the row are drawn as the viewport uncovers them, not
        /// again whole for a new size.
        func drawTextsInParts() { textViews.forEach { $0?.drawsWhole = false } }

        /// Where the first text not drawn yet begins, in reading direction
        /// (`towardEnd`) or against it, past `edge`. Nil: all are drawn.
        func firstUndrawn(towardEnd: Bool, past edge: CGFloat) -> CGFloat? {
            guard let shown, textViews.count == shown.texts.count else { return edge }
            let left = shown.texts.indices.filter { !isReady($0) }.map { shown.texts[$0].frame }
                + shown.hosted.filter { hosts[$0.key]?.view.superview == nil }.map(\.value)
            return towardEnd ? left.filter { $0.maxY > edge }.map(\.minY).min()
                             : left.filter { $0.minY < edge }.map(\.maxY).max()
        }

        private var lineLayers: [CALayer] = []
        private var flashes: [CALayer] = []
        private var hoverTrackingAreas: [NSTrackingArea] = []

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        func plan(for width: CGFloat) -> Plan? {
            guard let inputs else { return nil }
            let key = (width * 2).rounded() / 2
            if let hit = plans[key] { return hit }
            var made = benchTime("rowPlan") { NativeMessageRow.plan(inputs, width: key) { size(of: $0, width: key) } }
            if footerHost != nil { made.rowHeight += footerGap + footerSize.height }
            if plans.count > 4 { plans.removeAll() }
            plans[key] = made
            return made
        }

        override func layout() {
            super.layout()
            guard let inputs, bounds.width > 0, let plan = plan(for: bounds.width) else { return }
            let glassed = plan.bubbles.filter(\.glass)
            while glasses.count < glassed.count {
                let view = StaticGlassSnapshot.LayerView(frame: .zero)
                addSubview(view, positioned: .below, relativeTo: glasses.last ?? subviews.first)
                glasses.append(view)
            }
            while glasses.count > glassed.count { glasses.removeLast().removeFromSuperview() }
            for (glass, bubble) in zip(glasses, glassed) {
                glass.frame = bubble.frame
                glass.inputs = .init(radius: bubble.radius, tint: bubble.tint, backdrop: inputs.backdrop, scheme: inputs.scheme,
                                     look: inputs.look)
            }
            for (id, host) in hosts where plan.hosted[id] == nil {
                host.view.removeFromSuperview()
                hosts[id] = nil
            }
            for (id, frame) in plan.hosted {
                guard let view = hosts[id]?.view else { continue }
                if view.frame != frame { view.frame = frame }
                if view.superview == nil, !textsFollow { addSubview(view) }
            }
            if let footerHost, let last = plan.bubbles.last?.frame {
                footerHost.frame = CGRect(x: inputs.trailing ? last.maxX - footerSize.width : last.minX,
                                          y: last.maxY + footerGap,
                                          width: footerSize.width, height: footerSize.height)
            }
            guard plan != shown else { return }
            shown = plan
            // Text views, reused in order.
            while textViews.count < plan.texts.count { textViews.append(nil) }
            while textViews.count > plan.texts.count {
                guard let view = textViews.removeLast() else { continue }
                view.removeFromSuperview()
                view.release()
            }
            for (view, piece) in zip(textViews, plan.texts) {
                if let view { fill(view, with: piece) }
            }
            if textsFollow, let clip = enclosingScrollView?.contentView {
                placeTexts(in: convert(clip.bounds, from: clip), reach: 0, keep: .infinity) { _, _, _ in }
            } else {
                for i in textViews.indices { placeText(i, whole: false) }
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
            guard let bubbles = shown?.bubbles else { return }
            flashes.forEach { $0.removeFromSuperlayer() }
            flashes = []
            var glasses = glasses[...]
            // A link's card lights itself (`MessageLight`).
            for (i, bubble) in bubbles.enumerated() where bubble.glass {
                guard let glass = glasses.popFirst() else { break }
                if bubbles.count == 1 || isQuoted(i) { light(bubble, above: glass) }
            }
        }

        /// A jump to a quote lights only the bubble it is from (`BubblePart`).
        private func isQuoted(_ i: Int) -> Bool {
            guard case .answer(let parts)? = inputs?.kind, parts.indices.contains(i) else { return true }
            return BubblePart.isLit(MarkdownParser.plainText(parts[i].source))
        }

        private func light(_ bubble: Bubble, above glass: NSView) {
            guard let layer, let under = glass.layer else { return }
            let light = CALayer()
            light.frame = bubble.frame
            light.cornerRadius = bubble.radius
            light.cornerCurve = .continuous
            light.backgroundColor = NSColor(NotchModel.Panel.chat.intentTint)
                .withAlphaComponent(MessageMotion.highlightOpacity).cgColor
            light.opacity = 0
            layer.insertSublayer(light, above: under)
            flashes.append(light)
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
            textViews.forEach { $0?.release() }
            shown = nil
            hosts.values.forEach { $0.view.removeFromSuperview() }
            hosts = [:]
            content = nil
        }

        // MARK: Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            hoverTrackingAreas.forEach(removeTrackingArea)
            hoverTrackingAreas = (shown?.bubbles ?? []).filter(\.glass).map { bubble in
                NSTrackingArea(
                    rect: bubble.frame,
                    options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways],
                    owner: self,
                    userInfo: nil
                )
            }
            hoverTrackingAreas.forEach(addTrackingArea)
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
            for bubble in shown?.bubbles ?? [] where bubble.glass {
                addCursorRect(bubble.frame, cursor: .arrow)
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

        /// Only the bubbles are the row's: the gap beside them belongs to the
        /// list (its menu, its scroll).
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            if let footerHost, footerHost.frame.contains(local) { return footerHost.hitTest(local) }
            for (id, frame) in shown?.hosted ?? [:] where frame.contains(local) {
                guard let host = hosts[id]?.view, let hit = host.hitTest(local) else { return nil }
                // The card's menu is the row's.
                if case .card = id, let event = NSApp.currentEvent,
                   event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                    return self
                }
                return hit
            }
            guard shown?.bubbles.contains(where: { $0.frame.contains(local) }) == true else { return nil }
            return super.hitTest(point) ?? self
        }

        override func rightMouseDown(with event: NSEvent) {
            showMenu(event)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { showMenu(event) } else { super.mouseDown(with: event) }
        }

        private func showMenu(_ event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let bubble = shown?.bubbles.firstIndex { $0.frame.contains(point) } ?? 0
            // Each paragraph is a text view of its own. Text selected in one
            // is what Quote takes, wherever in the bubble the click landed.
            SelectionQuote.noteSelection(in: textViews.compactMap { $0 })
            guard let entries = menuEntries?(bubble) else { return }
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
        // Not clipped, a view counts as visible past its own edges, and every
        // step of a scroll drew every paragraph of every built row again.
        clipsToBounds = true
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
        selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    #if DEBUG
    override func draw(_ dirtyRect: NSRect) {
        benchTime("textDraw") { super.draw(dirtyRect) }
    }
    #endif

    /// Drawn whole, also outside the viewport: by the part inside it, a
    /// paragraph that scrolls in is drawn again on every frame until all of
    /// it is in. Only in a list that scrolls (`MessageTable.placeTexts`).
    var drawsWhole = false
    override var visibleRect: NSRect { drawsWhole && superview != nil ? bounds : super.visibleRect }

    /// Shows `raw` in `style` laid out at `width`, unless it shows it already.
    func show(_ raw: String, _ style: MessageTextStyle, width: CGFloat) {
        let key = style.key(raw)
        guard key != shownKey || abs(width - shownWidth) > 0.25 else { return }
        if let held, key == shownKey, MessageTextCache.shared.serves(held, key, width: width) {
            shownWidth = width
            return
        }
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
