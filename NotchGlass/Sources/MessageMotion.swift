import AppKit
import SwiftUI
import QuartzCore

// MARK: - The message list's motion
//
// Every duration and curve a message moves on, in one place. The values are
// Telegram Desktop's (checked against tdesktop 84e9aba, 2026-12-21); the code
// is our own. The card, the notch and the detached window all read them here.

enum MessageMotion {
    enum Curve: Hashable {
        case linear, sineInOut, halfSine, easeOutCirc, easeOutCubic, easeOutQuint
        /// cubic-bezier(.25, .1, .25, 1): a sent message going up.
        case rise

        private static let riseBezier = UnitBezier(0.25, 0.1, 0.25, 1)

        func value(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            switch self {
            case .linear: return t
            case .sineInOut: return (1 - cos(.pi * t)) / 2
            case .halfSine: return sin(.pi * t / 2)
            case .easeOutCirc: return (1 - (t - 1) * (t - 1)).squareRoot()
            case .easeOutCubic: return 1 - pow(1 - t, 3)
            case .easeOutQuint: return 1 - pow(1 - t, 5)
            case .rise: return Self.riseBezier.value(at: t)
            }
        }
    }

    struct Timing: Hashable {
        var curve: Curve
        var duration: TimeInterval

        func value(at t: TimeInterval) -> Double { curve.value(t / duration) }
        var animation: Animation { Animation(TimingAnimation(timing: self)) }
    }

    /// A sent message going up, and the list making room for it.
    static let send = Timing(curve: .rise, duration: 0.28)
    /// The sent text's sideways move.
    static let sendSlide = Timing(curve: .easeOutQuint, duration: 0.16)
    /// The bubble showing around the sent text.
    static let sendFade = Timing(curve: .linear, duration: 0.11)
    /// The list making room for a message coming in. The bubble has no motion
    /// of its own.
    static let receive = Timing(curve: .easeOutCirc, duration: 0.15)
    /// A scroll to a message or to the end: within a screen, and from farther
    /// away, where it starts one screen short.
    static let scrollNear = Timing(curve: .sineInOut, duration: 0.24)
    static let scrollFar = Timing(curve: .easeOutCubic, duration: 0.24)
    static let jumpButton = Timing(curve: .linear, duration: 0.15)
    static let reactionFly = Timing(curve: .linear, duration: 0.3)
    static let emojiHover = Timing(curve: .sineInOut, duration: 0.2)
    static let emojiHoverScale: CGFloat = 1.24

    /// The gap a deleted message leaves, closing.
    static func collapse(height: CGFloat) -> Timing {
        Timing(curve: .halfSine, duration: min(max(0.4 + Double(height) * 0.00015, 0.4), 0.6))
    }

    @MainActor static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Moves `view`, already at its new place, from `dy` points below it (down
    /// the screen; negative is above). Core Animation runs it.
    @MainActor static func glide(_ view: NSView, from dy: CGFloat, timing: Timing, key: String) {
        guard abs(dy) > 0.5, let layer = view.layer, let host = view.superview else { return }
        // A subview's layer sits in its host view's own coordinates.
        let sign: Double = host.isFlipped ? 1 : -1
        let steps = max(2, Int((timing.duration * 120).rounded()))
        let a = CAKeyframeAnimation(keyPath: "position.y")
        a.values = (0...steps).map { sign * Double(dy) * (1 - timing.curve.value(Double($0) / Double(steps))) }
        a.duration = timing.duration
        a.calculationMode = .linear
        a.isAdditive = true
        layer.add(a, forKey: key)
    }
}

struct TimingAnimation: CustomAnimation {
    var timing: MessageMotion.Timing

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        time >= timing.duration ? nil : value.scaled(by: timing.value(at: time))
    }
}

// MARK: - Where things are on screen

/// The views that stand for a message, its bubble or a reaction's emoji, so a
/// motion can ask where they are on each of its frames. A thread can be drawn
/// in two windows at once; the one on screen answers.
@MainActor
final class MotionAnchors {
    static let shared = MotionAnchors()

    enum Key: Hashable {
        case row(UUID)
        /// A message's cell in `MessageTable`.
        case cell(UUID)
        case bubble(UUID)
        case reaction(ReactionMotion.Key)
        case picker(UUID, String)
    }

    private struct Entry { weak var view: NSView? }
    private var entries: [Key: [Entry]] = [:]

    func add(_ view: NSView, for key: Key) {
        var list = (entries[key] ?? []).filter { $0.view != nil && $0.view !== view }
        list.append(Entry(view: view))
        entries[key] = list
    }

    func remove(_ view: NSView, for key: Key) {
        guard var list = entries[key] else { return }
        list.removeAll { $0.view == nil || $0.view === view }
        entries[key] = list.isEmpty ? nil : list
    }

    /// Every view for `key`.
    func views(_ key: Key) -> [NSView] { (entries[key] ?? []).compactMap(\.view) }

    /// The view for `key` in `window`, or in any window on screen.
    func view(_ key: Key, in window: NSWindow? = nil) -> NSView? {
        (entries[key] ?? []).reversed().lazy.compactMap(\.view).first { view in
            guard let host = view.window, view.bounds.width > 0, view.bounds.height > 0 else { return false }
            if let window { return host === window }
            return host.isVisible && host.alphaValue > 0.01 && !view.visibleRect.isEmpty
        }
    }
}

extension NSView {
    /// `rect` (this view's coordinates) on the screen.
    func onScreen(_ rect: CGRect) -> CGRect? {
        window.map { $0.convertToScreen(convert(rect, to: nil)) }
    }
}

/// An empty view that registers its place under `key`.
struct MotionAnchor: NSViewRepresentable {
    let key: MotionAnchors.Key

    final class Anchor: NSView {
        var key: MotionAnchors.Key? {
            didSet {
                guard key != oldValue else { return }
                if let oldValue { MotionAnchors.shared.remove(self, for: oldValue) }
                if let key, window != nil { MotionAnchors.shared.add(self, for: key) }
            }
        }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let key else { return }
            if window != nil { MotionAnchors.shared.add(self, for: key) }
            else { MotionAnchors.shared.remove(self, for: key) }
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor(frame: .zero)
        view.key = key
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) { view.key = key }
}

// MARK: - A sent message's flight

/// The text of a sent message as it stood in the composer: its picture and
/// its place on the screen.
@MainActor
final class SentText {
    let image: CGImage
    /// The text's box on the screen.
    let frame: CGRect
    let windowID: ObjectIdentifier
    private let text: String
    private let takenAt = Date()

    private static var armed: SentText?

    private init(image: CGImage, frame: CGRect, window: NSWindow, text: String) {
        self.image = image
        self.frame = frame
        self.windowID = ObjectIdentifier(window)
        self.text = text
    }

    /// Return was pressed in `view`: keep its text before the send clears it.
    static func arm(_ view: PromptTextView) { armed = capture(view) }

    /// The picture for a message reading `message`; nil when the composer does
    /// not hold it (a suggestion sent with a click), which gets no flight.
    static func take(for message: String) -> SentText? {
        let kept = armed.flatMap { Date().timeIntervalSince($0.takenAt) < 1 ? $0 : nil }
        armed = nil
        guard let source = kept ?? PromptTextView.lastEdited.flatMap(capture),
              !source.text.isEmpty, message.contains(source.text) else { return nil }
        return source
    }

    private static func capture(_ view: PromptTextView) -> SentText? {
        guard let window = view.window, window.isVisible,
              let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let glyphs = layout.glyphRange(for: container)
        let text = view.expandedText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard glyphs.length > 0, !text.isEmpty else { return nil }
        let origin = view.textContainerOrigin
        let used = layout.usedRect(for: container).offsetBy(dx: origin.x, dy: origin.y)
        let shown = used.intersection(view.visibleRect).integral
        // A text far taller than its field is not flown.
        guard shown.width >= 1, shown.height >= 1, used.height <= view.visibleRect.height * 1.5 else { return nil }

        let scale = window.backingScaleFactor
        guard let context = CGContext(data: nil, width: Int(ceil(shown.width * scale)), height: Int(ceil(shown.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: window.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -shown.minX, y: -shown.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage(), let frame = view.onScreen(shown) else { return nil }
        return SentText(image: image, frame: frame, window: window, text: text)
    }
}

private struct FlightWindowKey: EnvironmentKey { static let defaultValue: ObjectIdentifier? = nil }
private struct FlightTargetKey: EnvironmentKey { static let defaultValue: UUID? = nil }
extension EnvironmentValues {
    /// The window whose surface can show a flight (`MessageFlightStage`).
    var flightWindow: ObjectIdentifier? {
        get { self[FlightWindowKey.self] }
        set { self[FlightWindowKey.self] = newValue }
    }
    /// The message in flight, inside its own hidden row.
    var flightTarget: UUID? {
        get { self[FlightTargetKey.self] }
        set { self[FlightTargetKey.self] = newValue }
    }
}

/// On a message's row: the row stays hidden while its text is on the way to it.
struct MessageFlightRow: ViewModifier {
    let turnID: UUID
    @ObservedObject private var pacer = MessageArrivalPacer.shared
    @ObservedObject private var jumps = MessageJumps.shared
    @Environment(\.flightWindow) private var window

    init(turnID: UUID) { self.turnID = turnID }

    func body(content: Content) -> some View {
        let flying = pacer.isFlying(turnID, in: window)
        content
            .environment(\.flightTarget, flying ? turnID : nil)
            .environment(\.messageID, turnID)
            .environment(\.messageFlash, jumps.flash.flatMap { $0.turn == turnID ? $0.token : nil })
            .background(MotionAnchor(key: .row(turnID)))
            .opacity(flying ? 0 : 1)
    }
}

/// On a whole surface (the card, the notch, a detached window): draws the sent
/// text over it on its way from the composer to its row.
struct MessageFlightStage: ViewModifier {
    var baseFont: CGFloat = Tokens.TypeSize.reading
    var flat = false
    /// How the list's bubbles draw their glass.
    var still: ChatGlassStatic? = nil
    @ObservedObject private var pacer = MessageArrivalPacer.shared
    @State private var window: ObjectIdentifier?
    @State private var stage = SentFlightView.Stage()

    init(baseFont: CGFloat = Tokens.TypeSize.reading, flat: Bool = false, still: ChatGlassStatic? = nil) {
        self.baseFont = baseFont
        self.flat = flat
        self.still = still
    }

    func body(content: Content) -> some View {
        content
            .environment(\.flightWindow, window)
            .background(WindowReader(window: $window, stage: stage))
            .overlay(alignment: .topLeading) {
                if let flying = pacer.flyingUserMessage, pacer.isFlying(flying.id, in: window) {
                    SentFlightView(message: flying, baseFont: baseFont, flat: flat, stage: stage)
                        .id(flying.id)
                        .environment(\.chatGlassStatic, still)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
    }

    private struct WindowReader: NSViewRepresentable {
        @Binding var window: ObjectIdentifier?
        let stage: SentFlightView.Stage

        final class Reader: NSView {
            var changed: ((NSWindow?) -> Void)?
            override var isFlipped: Bool { true }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                changed?(window)
            }
        }
        func makeNSView(context: Context) -> Reader {
            let view = Reader(frame: .zero)
            stage.view = view
            view.changed = { host in
                let id = host.map(ObjectIdentifier.init)
                DispatchQueue.main.async { if window != id { window = id } }
            }
            return view
        }
        func updateNSView(_ view: Reader, context: Context) { stage.view = view }
    }
}

private struct SentFlightView: View {
    let message: MessageArrivalPacer.FlyingUserMessage
    let baseFont: CGFloat
    let flat: Bool
    let stage: Stage
    @Environment(\.chatBubbleGlass) private var glass
    @Environment(\.ownMessagesTrailing) private var trailing

    /// One frame of the flight, in the stage's coordinates (y down).
    struct Frame {
        /// The bubble's box and where it will rest; nil until its row is laid out.
        var box: CGRect = .zero
        var bubble: CGRect = .zero
        var rowWidth: CGFloat = 0
        /// The bubble's distance from its row's leading edge.
        var inset: CGFloat = 0
        /// The picture of the typed text.
        var text: CGRect
        /// 0 the typed text, 1 the bubble.
        var mix: Double
        /// The box changes shape on the way.
        var morphs = false
    }

    /// The surface's own view, mounted before any flight, so the first frame
    /// already knows where the text goes.
    final class Stage {
        weak var view: NSView?
    }

    private var pad: CGSize {
        flat ? .zero : glass
            ? CGSize(width: ChatBubbleChrome.glassHorizontalPad, height: ChatBubbleChrome.glassVerticalPad)
            : CGSize(width: ChatBubbleChrome.horizontalPad, height: ChatBubbleChrome.verticalPad)
    }

    private func frame(at now: CFTimeInterval) -> Frame? {
        guard let view = stage.view, let window = view.window, let source = message.source else { return nil }
        let from = view.convert(window.convertFromScreen(source.frame), from: nil)
        guard let anchor = MotionAnchors.shared.view(.bubble(message.id), in: window),
              let row = MotionAnchors.shared.view(.row(message.id), in: window) else {
            return Frame(text: from, mix: 0)
        }
        let start = MessageArrivalPacer.shared.flightStarted(message.id, at: now)
        let t = max(0, now - start)

        // Where the row rests once the list has made room: what is left of the
        // list's scroll is taken off, so the target does not move.
        var rest = view.convert(anchor.convert(anchor.bounds, to: nil), from: nil)
        if Date() > MessageArrivalPacer.shared.listGrowsUntil,
           let scroll = anchor.enclosingScrollView, let doc = scroll.documentView, doc.isFlipped {
            let clip = scroll.contentView.bounds
            rest.origin.y -= max(0, doc.frame.height - clip.height - clip.minY)
        }
        let rowRect = view.convert(row.convert(row.bounds, to: nil), from: nil)

        let textRest = rest.insetBy(dx: pad.width, dy: pad.height)
        // Wrapped differently here than in the composer: the box changes shape
        // on the way, and the two texts line up at their last line.
        let morphs = abs(from.height - textRest.height) > baseFont * 0.8
        let dx = from.minX - textRest.minX
        let dy = morphs ? from.maxY - textRest.maxY : from.midY - textRest.midY
        let x = dx * (1 - MessageMotion.sendSlide.value(at: t))
        let y = dy * (1 - MessageMotion.send.value(at: t))
        let mix = MessageMotion.sendFade.value(at: t)

        let bubble = rest.offsetBy(dx: x, dy: y)
        var box = bubble
        if morphs {
            let k = 1 - mix
            let grown = CGSize(width: (from.width - textRest.width) * k, height: (from.height - textRest.height) * k)
            box = CGRect(x: trailing ? bubble.minX - grown.width : bubble.minX, y: bubble.minY - grown.height,
                         width: bubble.width + grown.width, height: bubble.height + grown.height)
        }
        let textY = morphs ? textRest.maxY + y - from.height : textRest.midY + y - from.height / 2
        return Frame(box: box, bubble: bubble, rowWidth: rowRect.width, inset: rest.minX - rowRect.minX,
                     text: CGRect(x: textRest.minX + x, y: textY, width: from.width, height: from.height), mix: mix, morphs: morphs)
    }

    var body: some View {
        TimelineView(.animation) { _ in
            let f = frame(at: CACurrentMediaTime())
            ZStack(alignment: .topLeading) {
                if let f, f.bubble.width > 0 {
                    surface(f)
                    UserQuestionBubble(text: message.text, baseFont: baseFont, isAgent: message.isAgent,
                                       savedOnly: message.savedOnly, flat: flat, glassOpacity: 0,
                                       showsChannelChip: false)
                        .frame(width: f.rowWidth, alignment: trailing ? .trailing : .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(x: f.bubble.minX - f.inset, y: f.bubble.minY)
                        .mask(alignment: .topLeading) {
                            Rectangle()
                                .frame(width: f.box.width, height: f.box.height)
                                .offset(x: f.box.minX, y: f.box.minY)
                        }
                        .opacity(f.mix)
                }
                if let f, f.mix < 1, let source = message.source {
                    Image(decorative: source.image, scale: CGFloat(source.image.width) / max(source.frame.width, 1))
                        .offset(x: f.text.minX, y: f.text.minY)
                        .opacity(1 - f.mix)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .environment(\.flightTarget, nil)
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func surface(_ f: Frame) -> some View {
        if !flat {
            let tint = message.isAgent ? Tokens.agentTint : NotchModel.Panel.chat.intentTint
            Group {
                if glass, !f.morphs {
                    // The row's own glass, so nothing changes as it lands.
                    Color.clear.smokedGlass(radius: ChatBubbleChrome.glassRadius(forHeight: f.box.height), tint: tint)
                } else if glass {
                    SmokedGlassDrawing(radius: ChatBubbleChrome.glassRadius(forHeight: f.box.height), tint: tint)
                } else {
                    QuestionBubbleBackground(
                        shape: RoundedRectangle(cornerRadius: ChatBubbleChrome.radius(forHeight: f.box.height),
                                                style: .continuous),
                        tint: tint)
                }
            }
            .frame(width: f.box.width, height: f.box.height)
            .offset(x: f.box.minX, y: f.box.minY)
            .opacity(f.mix)
        }
    }
}

/// In a thread SwiftUI scrolls (the notch, a detached window): the list goes
/// up for a sent message on the flight's curve. SwiftUI puts the list at its
/// new end in one step; the document starts where it was and glides there.
@MainActor
final class SentListGlide {
    private weak var document: NSView?
    private var observer: NSObjectProtocol?
    private var height: CGFloat = 0
    private var token = 0

    func watch(_ scroll: NSScrollView) {
        guard let doc = scroll.documentView, doc !== document else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        document = doc
        height = doc.frame.height
        token = MessageArrivalPacer.shared.lastArrivalToken
        doc.postsFrameChangedNotifications = true
        observer = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: doc, queue: nil
        ) { [weak self, weak scroll] _ in
            MainActor.assumeIsolated { self?.changed(scroll) }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func changed(_ scroll: NSScrollView?) {
        guard let scroll, let doc = document else { return }
        let old = height
        height = doc.frame.height
        let pacer = MessageArrivalPacer.shared
        guard pacer.lastArrivalToken != token, pacer.lastArrivalRole == .user,
              Date().timeIntervalSince(pacer.lastArrivalTime) < 0.6, height - old > 4 else { return }
        token = pacer.lastArrivalToken
        // Only what no longer fits is scrolled.
        let moved = min(height - old, max(0, height - scroll.contentView.bounds.height))
        guard !MessageMotion.reduced else { return }
        doc.wantsLayer = true
        MessageMotion.glide(doc, from: moved, timing: MessageMotion.send, key: "sentListGlide")
    }
}

/// A scroll in a thread SwiftUI scrolls, on the list's scroll curves.
@MainActor
enum ThreadGlide {
    /// `land` puts the list at its end; the document glides there from where
    /// it was, or from one screen short when that is farther.
    static func toEnd(of scroll: NSScrollView?, land: () -> Void) {
        let from = scroll?.contentView.bounds.minY
        land()
        guard let scroll, let from, !MessageMotion.reduced else { return }
        // SwiftUI moves the clip in the next layout.
        DispatchQueue.main.async {
            guard let doc = scroll.documentView else { return }
            let clip = scroll.contentView.bounds
            let distance = clip.minY - from
            let far = abs(distance) > clip.height
            doc.wantsLayer = true
            MessageMotion.glide(doc, from: far ? (distance > 0 ? clip.height : -clip.height) : distance,
                                timing: far ? MessageMotion.scrollFar : MessageMotion.scrollNear, key: "threadGlide")
        }
    }
}
