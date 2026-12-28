import AppKit
import QuartzCore

/// What the menu bar item has to say about the work running now.
enum MenuBarActivity: Equatable {
    /// No work is running.
    case none
    /// A panel on screen already shows the work.
    case covered
    /// Empty while there is nothing to name: the capsule shows three dots.
    case step(String)
    /// The work waits for the user's answer.
    case question(String)
}

/// The menu bar item's capsule while work runs: the bot's icon on the left,
/// the activity on the right. A longer item first grows to the right, then the
/// menu bar slides it and everything left of it to the left. An icon at the
/// left end only slides along; at the right end it would jump out and back.
///
/// The item's length changes in small steps while the capsule opens, widens or
/// closes (`MenuBarController.setLength`): set at once, the menu bar moves the
/// items at full speed from the first frame. Everything else that moves is a
/// Core Animation layer, so nothing is redrawn while the text runs.
final class MenuBarCapsuleView: NSView {
    static let maxTextWidth: CGFloat = 124
    /// Below this a line is cut too short to read, and the item stays closed.
    static let minTextWidth: CGFloat = 48
    /// The item's window goes 5pt past the view on both sides. The capsule
    /// reaches 3pt into that, so 2pt are left to the items beside it.
    static let sideMargin: CGFloat = -3
    private static let height: CGFloat = 22
    private static let trailing: CGFloat = 8
    private static let gap: CGFloat = 5
    private static let fade: CGFloat = 10
    private static let marqueeGap: CGFloat = 18
    private static let pointsPerSecond: CGFloat = 22
    private static let font = NSFont.systemFont(ofSize: 12)
    static let motion: TimeInterval = 0.5
    /// The menu bar moves the items about this long after a length change.
    static let slideLag: TimeInterval = 0.21

    /// The view's width once the item has its new length.
    var targetLength: CGFloat = 0 { didSet { needsLayout = true } }
    /// The icon's center from the view's left edge.
    var iconInset: CGFloat = 13 { didSet { needsLayout = true } }
    /// From the icon's center to the capsule's left end.
    var iconHalf: CGFloat = 11 { didSet { needsLayout = true } }
    var icon: NSImage? {
        didSet {
            drawings = [:]
            drawIcon()
        }
    }
    /// The icon as drawn for each menu bar appearance. For every step of the
    /// item's length the system copies the item to the other displays' menu
    /// bars, and changes this view's appearance back and forth to do it.
    private var drawings: [NSAppearance.Name: CGImage] = [:]
    /// Off while the controller's moving eyes stand in for the icon.
    var showsIcon = true {
        didSet { Self.still { iconLayer.isHidden = !showsIcon } }
    }
    private(set) var text = ""

    private let capsuleLayer = CALayer()
    private let backdrop = CALayer()
    private let plate = CALayer()
    private let viewport = CALayer()
    private let edges = CAGradientLayer()
    private let iconLayer = CALayer()
    private var line: CALayer?
    private var marqueeCopy: CALayer?
    private var lineWidth: CGFloat = 0
    private var laidOut: CGSize = .zero
    private var laidOutMidY: CGFloat = 0

    override var allowsVibrancy: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        layer = root
        wantsLayer = true
        for layer in [capsuleLayer, backdrop, plate, viewport, edges] {
            layer.anchorPoint = CGPoint(x: 0, y: 0.5)
        }
        backdrop.cornerRadius = Self.height / 2
        backdrop.cornerCurve = .continuous
        plate.cornerRadius = Self.height / 2
        plate.cornerCurve = .continuous
        plate.masksToBounds = true
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        edges.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        viewport.mask = edges
        plate.addSublayer(viewport)
        capsuleLayer.addSublayer(backdrop)
        capsuleLayer.addSublayer(plate)
        root.addSublayer(capsuleLayer)
        root.addSublayer(iconLayer)
        recolor()
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// The displays' scale is part of the drawing.
    @objc private func displaysChanged() {
        drawings = [:]
        drawIcon()
    }

    required init?(coder: NSCoder) { nil }

    /// Clicks belong to the status item's button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func width(of text: String) -> CGFloat {
        text.isEmpty ? dotStep * 2 + dotSize : ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width) + 1
    }

    /// The view's width around a text area of `textWidth`.
    static func length(textWidth: CGFloat, iconInset: CGFloat, iconHalf: CGFloat) -> CGFloat {
        iconInset + iconHalf + gap + textWidth + trailing + sideMargin
    }

    /// The capsule in the view's coordinates.
    var plateFrame: CGRect {
        CGRect(x: iconInset - iconHalf, y: bounds.midY.rounded() - plateSize.height / 2,
               width: plateSize.width, height: plateSize.height)
    }

    private var plateSize: CGSize {
        CGSize(width: max(iconHalf * 2, targetLength - Self.sideMargin - iconInset + iconHalf),
               height: min(Self.height, bounds.height))
    }

    private var textWidth: CGFloat {
        max(0, plateSize.width - Self.trailing - Self.gap - iconHalf * 2)
    }

    override func layout() {
        super.layout()
        let size = plateSize
        let grew = laidOut.width > 0 && size.width > laidOut.width + 0.5
        let shrank = size.width < laidOut.width - 0.5
        let shown = plate.presentation()?.bounds.width ?? laidOut.width
        let previous = laidOut
        laidOut = size
        let textArea = textWidth
        let midY = bounds.midY.rounded()
        Self.still {
            capsuleLayer.bounds = CGRect(origin: .zero, size: size)
            capsuleLayer.position = CGPoint(x: iconInset - iconHalf, y: midY)
            for layer in [backdrop, plate] {
                layer.cornerRadius = size.height / 2
                layer.bounds = CGRect(origin: .zero, size: size)
                layer.position = CGPoint(x: 0, y: size.height / 2)
            }
            viewport.frame = CGRect(x: iconHalf * 2 + Self.gap, y: 0, width: textArea, height: size.height)
            edges.frame = viewport.bounds
            iconLayer.position = CGPoint(x: iconInset, y: midY)
        }
        // The item's steps change only the view's bounds.
        guard size != previous || midY != laidOutMidY else { return }
        laidOutMidY = midY
        if grew { resize(from: max(shown, iconHalf * 2), to: size.width, after: Self.slideLag) }
        if shrank { shrink(from: shown, to: size.width) }
        run()
    }

    // MARK: - Opening and closing

    /// The capsule waits behind the icon while the menu bar makes room for it
    /// and the card is on its way back. `pop` brings it out.
    func hold() {
        layoutSubtreeIfNeeded()
        Self.still { capsuleLayer.isHidden = true }
    }

    /// The card has hit the icon: the capsule springs out of it at once, into
    /// room that is already there.
    func pop() {
        Self.still { capsuleLayer.isHidden = false }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // The item's window ends 2pt past the capsule, so the swing past the
        // full width is pressed flat there and shows as height; the swing back
        // shows in full.
        let from = iconHalf * 2, full = plateSize.width
        spread { t in
            let width = from + (full - from) * CGFloat(1 - Self.swing(t, cosine: 1, sine: 0.1))
            let over = width - full
            return over > 0 ? full + 2 * tanh(over / 2) : width
        }
        kick(after: 0)
        Self.play(viewport, "position.x", key: "arrive", additive: true) { t in
            -18 * CGFloat(Self.swing(t, cosine: 1, sine: 0))
        }
        Self.appear(viewport, duration: 0.2, after: 0.05)
    }

    /// The icon swells and the capsule gets taller, and both spring back.
    private func kick(after delay: TimeInterval, strength: CGFloat = 1) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        Self.play(iconLayer, "transform.scale", key: "hit", after: delay) { 1 + 0.42 * strength * CGFloat(Self.swing($0, cosine: 0, sine: 1)) }
        Self.play(capsuleLayer, "transform.scale.y", key: "tall", after: delay) { 1 + 0.24 * strength * CGFloat(Self.swing($0, cosine: 0, sine: 1)) }
    }

    /// A swing that dies out: 2.6 a second, half of it left at each turn or so.
    private static func swing(_ t: Double, cosine: Double, sine: Double) -> Double {
        let omega = 2 * Double.pi / 0.38, zeta = 0.42
        let damped = omega * (1 - zeta * zeta).squareRoot()
        return exp(-zeta * omega * t) * (cosine * (cos(damped * t) + zeta * omega / damped * sin(damped * t)) + sine * sin(damped * t))
    }

    private static func play(_ layer: CALayer, _ path: String, key: String, after delay: TimeInterval = 0,
                             additive: Bool = false, _ value: (Double) -> CGFloat) {
        let length = 0.9, steps = 108
        let motion = CAKeyframeAnimation(keyPath: path)
        motion.values = (0...steps).map { value(length * Double($0) / Double(steps)) }
        motion.duration = length
        motion.isAdditive = additive
        // The frame before it starts must not show the end.
        motion.fillMode = .backwards
        if delay > 0 { motion.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay }
        layer.add(motion, forKey: key)
    }

    /// Comes in out of a blur, as the island's own text does. The wait is part
    /// of the motion: with a start time of its own, the text showed sharp for a
    /// frame or two first.
    private static func appear(_ layer: CALayer, duration: TimeInterval, after delay: TimeInterval) {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 0, 1]
        fade.keyTimes = [0, NSNumber(value: delay / (delay + duration)), 1]
        fade.duration = delay + duration
        layer.add(fade, forKey: "appear")
        blur(layer, from: 5, to: 0, duration: duration, after: delay)
    }

    private static func blur(_ layer: CALayer, from: CGFloat, to: CGFloat, duration: TimeInterval, after delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let filter = AppDelegate.gaussianBlur(named: "swap") else { return }
        filter.setValue(to, forKey: "inputRadius")
        still { layer.filters = [filter] }
        let radius = CAKeyframeAnimation(keyPath: "filters.swap.inputRadius")
        radius.values = [from, from, to]
        radius.keyTimes = [0, NSNumber(value: delay / (delay + duration)), 1]
        radius.duration = delay + duration
        radius.fillMode = .forwards
        radius.isRemovedOnCompletion = false
        layer.add(radius, forKey: "blur")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + duration + 0.05) { [weak layer] in
            guard let layer, layer.animation(forKey: "blur") != nil else { return }
            still {
                layer.filters = nil
                layer.removeAnimation(forKey: "blur")
            }
        }
    }

    /// `shift` is how far right of its place in the capsule the icon rests.
    func open(shift: CGFloat) {
        layoutSubtreeIfNeeded()
        for layer in [capsuleLayer, iconLayer] { Self.slide(layer, from: shift, to: 0, after: Self.slideLag) }
        resize(from: iconHalf * 2, to: plateSize.width, after: Self.slideLag)
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0
        appear.toValue = 1
        appear.duration = 0.35
        appear.beginTime = viewport.convertTime(CACurrentMediaTime(), from: nil) + 0.36
        appear.fillMode = .backwards
        viewport.add(appear, forKey: "appear")
        // The capsule is moving at its fastest here.
        kick(after: Self.slideLag + Self.motion * 0.4)
    }

    func close(shift: CGFloat) {
        for layer in [capsuleLayer, iconLayer] { Self.slide(layer, from: 0, to: shift, after: 0) }
        resize(from: plate.presentation()?.bounds.width ?? plate.bounds.width, to: iconHalf * 2, after: 0)
        let vanish = CAKeyframeAnimation(keyPath: "opacity")
        vanish.values = [1, 1, 0]
        vanish.keyTimes = [0, 0.7, 1]
        vanish.duration = Self.motion
        vanish.fillMode = .forwards
        vanish.isRemovedOnCompletion = false
        capsuleLayer.add(vanish, forKey: "vanish")
        let textOut = CABasicAnimation(keyPath: "opacity")
        textOut.fromValue = 1
        textOut.toValue = 0
        textOut.duration = 0.3
        textOut.fillMode = .forwards
        textOut.isRemovedOnCompletion = false
        viewport.add(textOut, forKey: "appear")
    }

    /// The width of everything but the text.
    private var chrome: CGFloat { iconHalf * 2 + Self.gap + Self.trailing }

    /// Runs the capsule's width, and the text's room in it along with it.
    private func spread(_ width: (Double) -> CGFloat) {
        for layer in [backdrop, plate] {
            Self.play(layer, "bounds.size.width", key: "width", width)
        }
        for layer in [viewport, edges] {
            Self.play(layer, "bounds.size.width", key: "width") { max(0, width($0) - self.chrome) }
        }
        soften(for: 0.45, after: 0)
    }

    /// While the width changes, text fades into the capsule's end instead of
    /// being cut there.
    private func soften(for duration: TimeInterval, after delay: TimeInterval) {
        let shown = max(textWidth, Self.fade * 2)
        let soft = [0, 0, 1 - Double(Self.fade * 1.4 / shown), 1], plain: [Double] = [0, 0, 1, 1]
        let shade = CAKeyframeAnimation(keyPath: "locations")
        shade.values = [soft, soft, plain]
        shade.keyTimes = [0, 0.75, 1]
        shade.duration = delay + duration
        edges.add(shade, forKey: "soft")
    }

    /// Down to a shorter line: it goes a little too far and comes back. The
    /// item's window follows more slowly, so there is room for both.
    private func shrink(from: CGFloat, to: CGFloat) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        spread { t in
            max(self.iconHalf * 2, to + (from - to) * CGFloat(Self.swing(t, cosine: 1, sine: 0)))
        }
    }

    private func resize(from: CGFloat, to: CGFloat, after delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let change = CABasicAnimation(keyPath: "bounds.size.width")
        change.fromValue = from
        change.toValue = to
        change.duration = Self.motion
        change.beginTime = plate.convertTime(CACurrentMediaTime(), from: nil) + delay
        change.fillMode = .both
        change.isRemovedOnCompletion = false
        // The same curve as `eased`.
        change.timingFunction = CAMediaTimingFunction(controlPoints: 0.455, 0.03, 0.515, 0.955)
        for layer in [backdrop, plate] {
            layer.add(change.copy() as! CABasicAnimation, forKey: "width")
        }
        for layer in [viewport, edges] {
            let room = change.copy() as! CABasicAnimation
            room.fromValue = max(0, from - chrome)
            room.toValue = max(0, to - chrome)
            layer.add(room, forKey: "width")
        }
        soften(for: Self.motion, after: delay)
    }

    /// Moves a layer sideways between the resting icon's place and the capsule's.
    static func slide(_ layer: CALayer, from: CGFloat, to: CGFloat, after delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let move = CABasicAnimation(keyPath: "position.x")
        move.isAdditive = true
        move.fromValue = from
        move.toValue = to
        move.duration = motion
        move.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        move.fillMode = .both
        move.isRemovedOnCompletion = false
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.455, 0.03, 0.515, 0.955)
        layer.add(move, forKey: "slide")
    }

    /// Slow at both ends: the item's length over `motion`.
    static func eased(_ t: Double) -> Double {
        t < 0.5 ? 2 * t * t : 1 - 2 * (1 - t) * (1 - t)
    }

    // MARK: - Text

    /// The old line leaves through the top and the new one springs up from
    /// below, both through a blur. `calls`: the line wants to be noticed.
    func show(_ next: String, calls: Bool = false) {
        guard next != text || line == nil else { return }
        text = next
        lineWidth = Self.width(of: next)
        let height = ceil(NSAttributedString(string: next, attributes: [.font: Self.font]).size().height)
        let fresh = next.isEmpty ? Self.dots(height: height) : Self.words(next)
        fresh.anchorPoint = CGPoint(x: 0, y: 0.5)
        let old = line
        line = fresh
        marqueeCopy = nil
        Self.still {
            fresh.bounds = CGRect(x: 0, y: 0, width: lineWidth, height: height)
            fresh.position = CGPoint(x: 0, y: min(Self.height, bounds.height) / 2)
            viewport.addSublayer(fresh)
        }
        if let old {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                old.removeFromSuperlayer()
            } else {
                Self.leave(old)
                Self.appear(fresh, duration: 0.2, after: Self.handover)
                Self.play(fresh, "position.y", key: "arrive", additive: true) { t in
                    -14 * CGFloat(t < Self.handover ? 1 : Self.swing(t - Self.handover, cosine: 1, sine: 0))
                }
                kick(after: 0.03, strength: calls ? 0.9 : 0.4)
            }
        }
        run()
    }

    /// The new line sets off this long after the old one.
    private static let handover: TimeInterval = 0.04

    private static func leave(_ layer: CALayer) {
        let up = CABasicAnimation(keyPath: "position.y")
        up.isAdditive = true
        up.fromValue = 0
        up.toValue = 12
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [up, fade]
        group.duration = 0.18
        group.timingFunction = CAMediaTimingFunction(name: .easeIn)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        layer.add(group, forKey: "leave")
        blur(layer, from: 0, to: 5, duration: 0.18, after: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { layer.removeFromSuperlayer() }
    }

    private static let dotSize: CGFloat = 4, dotStep: CGFloat = 8

    private static func words(_ text: String) -> CALayer {
        let layer = CATextLayer()
        layer.string = text
        layer.font = font
        layer.fontSize = font.pointSize
        layer.contentsScale = drawingScale
        layer.foregroundColor = ink
        return layer
    }

    /// Three dots that brighten in turn.
    private static func dots(height: CGFloat) -> CALayer {
        let row = CAReplicatorLayer()
        let dot = CALayer()
        dot.frame = CGRect(x: 0, y: (height - dotSize) / 2, width: dotSize, height: dotSize)
        dot.cornerRadius = dotSize / 2
        dot.backgroundColor = ink
        row.instanceCount = 3
        row.instanceTransform = CATransform3DMakeTranslation(dotStep, 0, 0)
        row.instanceDelay = 0.18
        row.addSublayer(dot)
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [0.35, 1, 0.35, 0.35]
        pulse.keyTimes = [0, 0.25, 0.5, 1]
        pulse.duration = 1.2
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        dot.add(pulse, forKey: "pulse")
        return row
    }

    /// Rests a second at the start, then scrolls continuously forward in a
    /// seamless marquee loop without rewinding back.
    private func run() {
        guard let line else { return }
        line.removeAnimation(forKey: "run")
        edges.removeAnimation(forKey: "run")
        let shown = textWidth
        let overflow = lineWidth - shown
        let cut = overflow > 1 && shown > Self.fade * 2 && !text.isEmpty
        let f = Double(Self.fade / max(shown, 1))
        let atStart: [Double] = [0, 0, 1 - f, 1], between = [0, f, 1 - f, 1]
        let animated = cut && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        Self.still {
            line.position = CGPoint(x: 0, y: min(Self.height, bounds.height) / 2)
            edges.locations = (cut ? atStart : [0, 0, 1, 1]) as [NSNumber]
            if animated {
                let copy = marqueeCopy ?? Self.words(text)
                copy.anchorPoint = CGPoint(x: 0, y: 0.5)
                copy.bounds = line.bounds
                copy.position = CGPoint(x: lineWidth + Self.marqueeGap, y: line.bounds.midY)
                if copy.superlayer !== line {
                    line.addSublayer(copy)
                    marqueeCopy = copy
                }
            } else {
                marqueeCopy?.removeFromSuperlayer()
                marqueeCopy = nil
            }
        }
        guard animated else { return }
        let cycle = lineWidth + Self.marqueeGap
        let travel = max(0.7, Double(cycle / Self.pointsPerSecond))
        let start = 1.0, total = start + travel
        let soft = min(0.3, travel / 3)
        let move = CAKeyframeAnimation(keyPath: "position.x")
        move.values = [0, 0, -cycle]
        move.keyTimes = [0, start, total].map { NSNumber(value: $0 / total) }
        move.timingFunctions = [.linear, .linear].map { CAMediaTimingFunction(name: $0) }
        let shade = CAKeyframeAnimation(keyPath: "locations")
        shade.values = [atStart, atStart, between, between, atStart]
        shade.keyTimes = [0, start, start + soft, total - soft, total]
            .map { NSNumber(value: $0 / total) }
        for animation in [move, shade] {
            animation.duration = total
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
        }
        line.add(move, forKey: "run")
        edges.add(shade, forKey: "run")
    }

    // MARK: - Drawing

    /// The capsule is black on a light and a dark menu bar, like the notch.
    static let ink = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
    private static let plateColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

    private func recolor() {
        Self.still {
            backdrop.backgroundColor = Self.plateColor
        }
        drawIcon()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }

    private func drawIcon() {
        guard let icon else { return }
        let appearance = effectiveAppearance
        let image = drawings[appearance.name] ?? Self.drawing(of: icon, for: appearance)
        drawings[appearance.name] = image
        Self.still {
            iconLayer.contentsScale = image.map { CGFloat($0.width) / icon.size.width } ?? Self.drawingScale
            iconLayer.bounds = CGRect(origin: .zero, size: icon.size)
            iconLayer.contents = image
        }
    }

    private static var drawingScale: CGFloat { NSScreen.screens.map(\.backingScaleFactor).max() ?? 2 }

    /// The icon as it looks on the capsule's black.
    static func drawing(of icon: NSImage, for appearance: NSAppearance) -> CGImage? {
        let scale = drawingScale
        let size = icon.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        let rect = CGRect(origin: .zero, size: size)
        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            icon.draw(in: rect)
            if icon.isTemplate {
                ctx.setBlendMode(.sourceIn)
                ctx.setFillColor(ink)
                ctx.fill(rect)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        return ctx.makeImage()
    }

    private static func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// How much wider the item can get on a screen with a notch. Items that do not
/// fit beside the notch are hidden by the system, without a word to the app
/// when its own window is on another display.
enum MenuBarRoom {
    /// Calls back on the main thread with the free points left of the leftmost
    /// status item, nil when no screen has a notch. The other apps' items are
    /// read through Accessibility; without that permission only `own` counts.
    @MainActor
    static func measure(own: CGRect, then: @escaping @MainActor (CGFloat?) -> Void) {
        let screens = NSScreen.screens
        guard let narrowest = screens.compactMap({ $0.auxiliaryTopRightArea?.width }).filter({ $0 > 0 }).min() else {
            return then(nil)
        }
        let frames = screens.map(\.frame)
        let used = frames.first { $0.minX <= own.midX && own.midX < $0.maxX }.map { $0.maxX - own.minX } ?? 0
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
        let trusted = AXIsProcessTrusted()
        DispatchQueue.global(qos: .utility).async {
            var widest = used
            if trusted {
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: apps.count) { i in
                    // Reading the policy asks another process, once per app.
                    guard apps[i].activationPolicy != .prohibited, apps[i].processIdentifier != me else { return }
                    for item in items(of: apps[i].processIdentifier) {
                        guard let screen = frames.first(where: { $0.minX <= item.midX && item.midX < $0.maxX })
                        else { continue }
                        let reach = screen.maxX - item.minX
                        // An item the system has already hidden sits elsewhere.
                        guard reach < narrowest else { continue }
                        lock.withLock { widest = max(widest, reach) }
                    }
                }
            }
            // macOS 27 folds items away when less than about 20pt is left beside
            // the notch.
            let room = narrowest - widest - 24
            DispatchQueue.main.async { MainActor.assumeIsolated { then(room) } }
        }
    }

    private static func items(of pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let bar = value(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let children = value(bar as! AXUIElement, "AXChildren") as? [AXUIElement] else { return [] }
        return children.compactMap { child in
            guard let raw = value(child, "AXFrame"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var frame = CGRect.zero
            guard AXValueGetValue(raw as! AXValue, .cgRect, &frame), frame.width > 0 else { return nil }
            return frame
        }
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success ? out : nil
    }
}
