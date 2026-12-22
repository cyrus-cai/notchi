import AppKit
import SwiftUI
import QuartzCore

// MARK: - A reaction's motion
//
// The picked emoji flies from the picker to its chip, then seven small copies
// rise from the chip and fall. Both are drawn over the windows, in a panel that
// takes no clicks. Timings and distances are Telegram Desktop's.

@MainActor
final class ReactionMotion: ObservableObject {
    static let shared = ReactionMotion()

    struct Key: Hashable {
        var turn: UUID
        var segment: String
        var emoji: String
    }

    enum Phase { case waiting, flying }

    /// Emoji on their way to a chip.
    @Published private(set) var flights: [Key: Phase] = [:]

    private struct Pick { let emoji: String; let frame: CGRect; let at: Date }
    private var pick: Pick?
    private var stages: [ReactionStage] = []

    /// An emoji was clicked in a picker; `frame` is its box on the screen.
    func picked(_ emoji: String, from frame: CGRect?) {
        pick = frame.map { Pick(emoji: emoji, frame: $0, at: Date()) }
    }

    /// The user's reaction is in the model. From a picker it flies to its chip.
    /// Clicked on a chip, it plays there at once.
    func added(_ key: Key) {
        let from = pick.flatMap { $0.emoji == key.emoji && Date().timeIntervalSince($0.at) < 1 ? $0.frame : nil }
        pick = nil
        play(key, from: from)
    }

    /// Notchi's reaction: no flight.
    func received(_ key: Key) { play(key, from: nil) }

    private func play(_ key: Key, from: CGRect?) {
        guard !MessageMotion.reduced else { return }
        stages.first { $0.key == key }?.stop()
        if from != nil { flights[key] = .waiting }
        let stage = ReactionStage(key: key, from: from)
        stages.append(stage)
        stage.run(started: { [weak self] in self?.flights[key] = .flying },
                  landed: { [weak self] in self?.flights[key] = nil },
                  ended: { [weak self, weak stage] in
                      self?.flights[key] = nil
                      self?.stages.removeAll { $0 === stage }
                  })
    }
}

/// y over a throw: from 0 to `drop`, rising `up` above the higher of the two ends.
struct ThrowArc {
    private let a: Double
    private let b: Double

    init(drop: Double, up: Double) {
        let y0 = min(0, drop) - up
        guard drop != 0 else {
            a = -4 * y0
            b = 4 * y0
            return
        }
        let ratio = y0 / drop
        let root = max(0, ratio * (ratio - 1)).squareRoot()
        let top = drop > 0 ? ratio + root : ratio - root
        a = drop / (1 - 2 * top)
        b = drop - a
    }

    func y(_ t: Double) -> Double { a * t * t + b * t }
}

@MainActor
private final class ReactionStage {
    let key: ReactionMotion.Key
    private let from: CGRect?
    private var panel: NSPanel?
    private var link: ThreadPullDisplayLink?
    private var flyer: CALayer?
    private var minis: [Mini] = []
    private let asked = CACurrentMediaTime()
    private var start: CFTimeInterval?
    private var burst: CFTimeInterval?
    private var landed: (() -> Void)?
    private var ended: (() -> Void)?

    private static let burstDuration: TimeInterval = 1.4
    private static let miniCount = 7
    /// The effect's box around the chip's emoji, and a mini's full size.
    private static let reach: Double = 48
    private static let miniSize: Double = 18

    private struct Mini {
        let layer: CALayer
        let scale: Double
        let x: Double
        let arc: ThrowArc
        let duration: TimeInterval
    }

    init(key: ReactionMotion.Key, from: CGRect?) {
        self.key = key
        self.from = from
    }

    func run(started: @escaping () -> Void, landed: @escaping () -> Void, ended: @escaping () -> Void) {
        self.landed = landed
        self.ended = ended
        link = ThreadPullDisplayLink(screen: NSScreen.main) { [weak self] _ in
            guard let self else { return false }
            return self.frame(CACurrentMediaTime(), started: started)
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        panel?.orderOut(nil)
        panel = nil
        let done = ended
        ended = nil
        done?()
    }

    private func frame(_ now: CFTimeInterval, started: () -> Void) -> Bool {
        guard let anchor = MotionAnchors.shared.view(.reaction(key)), let host = anchor.window,
              let target = anchor.onScreen(anchor.bounds) else {
            // The chip is laid out a frame or two after the model changes. One
            // that is not on screen has no effect to show.
            if start != nil || now - asked > 1 { stop(); return false }
            return true
        }
        if start == nil {
            guard open(over: host) else { stop(); return false }
            start = now
            started()
        }
        guard let start, let panel else { return false }
        let origin = panel.frame.origin
        let to = target.offsetBy(dx: -origin.x, dy: -origin.y)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let from, burst == nil {
            let p = min(1, (now - start) / MessageMotion.reactionFly.duration)
            let source = from.offsetBy(dx: -origin.x, dy: -origin.y)
            let w = source.width + (to.width - source.width) * p
            let h = source.height + (to.height - source.height) * p
            // The arc is worked out with y down; the panel's y is up.
            let fall = Double(source.maxY - to.maxY)
            let top = Double(source.maxY) - ThrowArc(drop: fall, up: 50).y(p)
            flyer?.frame = CGRect(x: source.minX + (to.minX - source.minX) * p, y: top - h, width: w, height: h)
            // The flying picture fades out while the chip's fades in over it.
            flyer?.opacity = Float(1 - p * (1 - p))
            if p < 1 { return true }
            flyer?.removeFromSuperlayer()
            flyer = nil
            landed?()
        }
        if burst == nil { burst = now }
        let t = now - (burst ?? now)
        guard t < Self.burstDuration else {
            // Not in the display link's own call to `defer`: the panel goes last.
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return false
        }
        for mini in minis {
            guard t < mini.duration else { mini.layer.isHidden = true; continue }
            let p = t / mini.duration
            let grown = min(1, t / 0.2, (mini.duration - t) / 0.2) * mini.scale
            let ratio = mini.layer.contentsGravityRatio
            mini.layer.isHidden = false
            mini.layer.bounds = CGRect(x: 0, y: 0, width: Self.miniSize * grown, height: Self.miniSize * grown * ratio)
            mini.layer.position = CGPoint(x: Double(to.midX) + mini.x * p, y: Double(to.midY) - mini.arc.y(p))
        }
        return true
    }

    private func open(over host: NSWindow) -> Bool {
        guard let picture = Self.picture(key.emoji, scale: host.backingScaleFactor) else { return false }
        let p = MotionPanel.make(over: host)
        guard let root = p.contentView?.layer else { return false }
        let ratio = CGFloat(picture.height) / CGFloat(picture.width)
        func layer() -> CALayer {
            let l = CALayer()
            l.contents = picture
            l.contentsGravity = .resize
            l.minificationFilter = .trilinear
            l.setValue(ratio, forKey: CALayer.ratioKey)
            l.isHidden = true
            root.addSublayer(l)
            return l
        }
        for _ in 0..<Self.miniCount {
            let scale = Double.random(in: 0.6...0.9)
            let half = (ceil(scale * Self.miniSize) + 1) / 2
            minis.append(Mini(layer: layer(), scale: scale,
                              x: .random(in: -Self.reach...Self.reach),
                              arc: ThrowArc(drop: .random(in: Self.reach * 0.75...Self.reach),
                                            up: .random(in: 12...max(Self.reach - half, 13))),
                              duration: .random(in: 0.7...1.4)))
        }
        if from != nil {
            let l = layer()
            l.isHidden = false
            flyer = l
        }
        p.orderFrontRegardless()
        panel = p
        return true
    }

    private static func picture(_ emoji: String, scale: CGFloat) -> CGImage? {
        let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 24)])
        let size = text.size()
        guard size.width > 1, size.height > 1,
              let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

private extension CALayer {
    static let ratioKey = "notchiPictureRatio"
    var contentsGravityRatio: Double { (value(forKey: Self.ratioKey) as? CGFloat).map(Double.init) ?? 1 }
}

/// A clear panel over a window for a motion that leaves the window's own
/// views. It takes no clicks and no focus.
@MainActor
enum MotionPanel {
    /// As large as the window's display. A window outside every display (an
    /// off-screen check) gets one around itself.
    static func make(over host: NSWindow) -> NSPanel {
        let frame = host.screen?.frame ?? host.frame.insetBy(dx: -100, dy: -100)
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: host.level.rawValue + 1)
        p.collectionBehavior = host.collectionBehavior
            .subtracting([.fullScreenPrimary, .managed, .participatesInCycle])
            .union([.ignoresCycle, .fullScreenAuxiliary])
        p.sharingType = host.sharingType
        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        p.contentView = view
        p.setFrame(frame, display: false)
        return p
    }
}

/// Where a picker's emoji are, for the flight to start from.
struct ReactionPickSource: ViewModifier {
    let picker: UUID
    let emoji: String

    func body(content: Content) -> some View {
        content.background(MotionAnchor(key: .picker(picker, emoji)))
    }

    @MainActor static func picked(_ emoji: String, in picker: UUID) {
        let frame = MotionAnchors.shared.view(.picker(picker, emoji)).flatMap { $0.onScreen($0.bounds) }
        let grow = (MessageMotion.emojiHoverScale - 1) / 2
        ReactionMotion.shared.picked(emoji, from: frame.map {
            $0.insetBy(dx: -$0.width * grow, dy: -$0.height * grow)
        })
    }
}

// MARK: - A press on a chip

/// A circle growing from the point pressed, inside `shape`.
struct PressRipple<S: Shape>: ViewModifier {
    let shape: S
    var enabled = true
    @State private var point: CGPoint?
    @State private var grown = false
    @State private var fading = false

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { g in
                    if let point {
                        let reach = hypot(max(point.x, g.size.width - point.x), max(point.y, g.size.height - point.y))
                        Circle()
                            .fill(Color.primary.opacity(25.0 / 255))
                            .frame(width: reach * 2, height: reach * 2)
                            .scaleEffect(grown ? 1 : 0.001)
                            .position(point)
                            .opacity(fading ? 0 : 1)
                    }
                }
                .clipShape(shape)
                .allowsHitTesting(false)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in if enabled, point == nil || fading { press(drag.startLocation) } }
                .onEnded { _ in release() }, including: enabled ? .all : .subviews)
    }

    private func press(_ at: CGPoint) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { point = at; grown = false; fading = false }
        DispatchQueue.main.async {
            withAnimation(MessageMotion.Timing(curve: .easeOutQuint, duration: 0.65).animation) { grown = true }
        }
    }

    private func release() {
        withAnimation(MessageMotion.Timing(curve: .linear, duration: 0.2).animation) { fading = true }
    }
}

// MARK: - The pill over a hovered bubble

/// When the hover pill comes and goes: 0.18s after the pointer rests, and 0.3s
/// after it leaves.
@MainActor
final class QuickPillHover {
    private var timer: Timer?
    private(set) var shown = false
    var changed: ((Bool) -> Void)?

    func moved() {
        guard !shown else { timer?.invalidate(); timer = nil; return }
        schedule(true)
    }

    func left() {
        timer?.invalidate()
        timer = nil
        if shown { schedule(false) }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        shown = false
    }

    private func schedule(_ value: Bool) {
        timer?.invalidate()
        let t = Timer(timeInterval: value ? MessageMotion.pillShowDelay : MessageMotion.pillHideDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.shown = value
                self.changed?(value)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}
