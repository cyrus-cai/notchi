import AppKit
import QuartzCore

/// What the menu bar item has to say about the work running now.
enum MenuBarActivity: Equatable {
    /// Nothing to show: no work, or the answer's text is arriving.
    case none
    /// A panel on screen already shows the work.
    case covered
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
    static let maxTextWidth: CGFloat = 76
    /// Below this a line is cut too short to read, and the item stays closed.
    static let minTextWidth: CGFloat = 48
    /// The item's window goes 5pt past the view on both sides. The capsule
    /// reaches 3pt into that, so 2pt are left to the items beside it.
    static let sideMargin: CGFloat = -3
    private static let height: CGFloat = 22
    private static let trailing: CGFloat = 9
    private static let gap: CGFloat = 5
    private static let fade: CGFloat = 10
    private static let pointsPerSecond: CGFloat = 22
    private static let font = NSFont.systemFont(ofSize: 12)
    static let motion: TimeInterval = 0.6
    /// The menu bar moves the items about this long after a length change.
    static let slideLag: TimeInterval = 0.21

    /// The view's width once the item has its new length.
    var targetLength: CGFloat = 0 { didSet { needsLayout = true } }
    /// The icon's center from the view's left edge.
    var iconInset: CGFloat = 13 { didSet { needsLayout = true } }
    /// From the icon's center to the capsule's left end.
    var iconHalf: CGFloat = 11 { didSet { needsLayout = true } }
    var icon: NSImage? { didSet { drawIcon() } }
    /// Off while the controller's moving eyes stand in for the icon.
    var showsIcon = true {
        didSet { Self.still { iconLayer.isHidden = !showsIcon } }
    }
    private(set) var text = ""

    private let plate = CALayer()
    private let viewport = CALayer()
    private let edges = CAGradientLayer()
    private let iconLayer = CALayer()
    private var line: CATextLayer?
    private var lineWidth: CGFloat = 0
    private var laidOut: CGSize = .zero
    private var laidOutMidY: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        plate.cornerRadius = Self.height / 2
        plate.cornerCurve = .continuous
        plate.masksToBounds = true
        plate.anchorPoint = CGPoint(x: 0, y: 0.5)
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        edges.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        viewport.mask = edges
        plate.addSublayer(viewport)
        layer?.addSublayer(plate)
        layer?.addSublayer(iconLayer)
        recolor()
    }

    required init?(coder: NSCoder) { nil }

    /// Clicks belong to the status item's button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func width(of text: String) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width) + 1
    }

    /// The view's width around a text area of `textWidth`.
    static func length(textWidth: CGFloat, iconInset: CGFloat, iconHalf: CGFloat) -> CGFloat {
        iconInset + iconHalf + gap + textWidth + trailing + sideMargin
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
        let previous = laidOut
        laidOut = size
        let textArea = textWidth
        let midY = bounds.midY.rounded()
        Self.still {
            plate.cornerRadius = size.height / 2
            plate.bounds = CGRect(origin: .zero, size: size)
            plate.position = CGPoint(x: iconInset - iconHalf, y: midY)
            viewport.frame = CGRect(x: iconHalf * 2 + Self.gap, y: 0, width: textArea, height: size.height)
            edges.frame = viewport.bounds
            iconLayer.position = CGPoint(x: iconInset, y: midY)
        }
        // The item's steps change only the view's bounds.
        guard size != previous || midY != laidOutMidY else { return }
        laidOutMidY = midY
        if grew { resize(from: previous.width, to: size.width, after: Self.slideLag) }
        run()
    }

    // MARK: - Opening and closing

    /// `shift` is how far right of its place in the capsule the icon rests.
    func open(shift: CGFloat) {
        layoutSubtreeIfNeeded()
        for layer in [plate, iconLayer] { Self.slide(layer, from: shift, to: 0, after: Self.slideLag) }
        resize(from: iconHalf * 2, to: plateSize.width, after: Self.slideLag)
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0
        appear.toValue = 1
        appear.duration = 0.35
        appear.beginTime = viewport.convertTime(CACurrentMediaTime(), from: nil) + 0.36
        appear.fillMode = .backwards
        viewport.add(appear, forKey: "appear")
    }

    func close(shift: CGFloat) {
        for layer in [plate, iconLayer] { Self.slide(layer, from: 0, to: shift, after: 0) }
        resize(from: plate.presentation()?.bounds.width ?? plate.bounds.width, to: iconHalf * 2, after: 0)
        let vanish = CAKeyframeAnimation(keyPath: "opacity")
        vanish.values = [1, 1, 0]
        vanish.keyTimes = [0, 0.7, 1]
        vanish.duration = Self.motion
        vanish.fillMode = .forwards
        vanish.isRemovedOnCompletion = false
        plate.add(vanish, forKey: "vanish")
        let textOut = CABasicAnimation(keyPath: "opacity")
        textOut.fromValue = 1
        textOut.toValue = 0
        textOut.duration = 0.3
        textOut.fillMode = .forwards
        textOut.isRemovedOnCompletion = false
        viewport.add(textOut, forKey: "appear")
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
        plate.add(change, forKey: "width")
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

    func show(_ next: String) {
        guard next != text || line == nil else { return }
        text = next
        lineWidth = Self.width(of: next)
        let height = ceil(NSAttributedString(string: next, attributes: [.font: Self.font]).size().height)
        let fresh = CATextLayer()
        fresh.string = next
        fresh.font = Self.font
        fresh.fontSize = Self.font.pointSize
        fresh.contentsScale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        fresh.foregroundColor = Self.ink
        fresh.anchorPoint = CGPoint(x: 0, y: 0.5)
        let old = line
        line = fresh
        Self.still {
            fresh.bounds = CGRect(x: 0, y: 0, width: lineWidth, height: height)
            fresh.position = CGPoint(x: 0, y: min(Self.height, bounds.height) / 2)
            viewport.addSublayer(fresh)
        }
        if let old {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0
            fadeIn.toValue = 1
            fadeIn.duration = 0.2
            fresh.add(fadeIn, forKey: "fade")
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
            old.opacity = 0
            CATransaction.commit()
        }
        run()
    }

    /// Rests a second at the start, moves to the end, rests, and comes back,
    /// for as long as the line is up. An edge fades while text goes past it.
    private func run() {
        guard let line else { return }
        line.removeAnimation(forKey: "run")
        edges.removeAnimation(forKey: "run")
        let shown = textWidth
        let overflow = lineWidth - shown
        let cut = overflow > 1 && shown > Self.fade * 2
        let f = Double(Self.fade / max(shown, 1))
        let atStart: [Double] = [0, 0, 1 - f, 1], between = [0, f, 1 - f, 1], atEnd: [Double] = [0, f, 1, 1]
        Self.still {
            line.position = CGPoint(x: 0, y: min(Self.height, bounds.height) / 2)
            edges.locations = (cut ? atStart : [0, 0, 1, 1]) as [NSNumber]
        }
        guard cut, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let travel = max(0.7, Double(overflow / Self.pointsPerSecond))
        let start = 1.0, end = start + travel, leave = end + 0.9, total = leave + 0.45
        let soft = min(0.3, travel / 3)
        let move = CAKeyframeAnimation(keyPath: "position.x")
        move.values = [0, 0, -overflow, -overflow, 0]
        move.keyTimes = [0, start, end, leave, total].map { NSNumber(value: $0 / total) }
        move.timingFunctions = [.linear, .linear, .linear, .easeInEaseOut].map { CAMediaTimingFunction(name: $0) }
        let shade = CAKeyframeAnimation(keyPath: "locations")
        shade.values = [atStart, atStart, between, between, atEnd, atEnd, between, atStart]
        shade.keyTimes = [0, start, start + soft, end - soft, end, leave, leave + 0.15, total]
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
    static let ink = CGColor(gray: 1, alpha: 0.95)

    private func recolor() {
        Self.still {
            plate.backgroundColor = CGColor(gray: 0, alpha: 1)
        }
        drawIcon()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }

    private func drawIcon() {
        guard let icon else { return }
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let size = icon.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        let rect = CGRect(origin: .zero, size: size)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            icon.draw(in: rect)
            if icon.isTemplate {
                ctx.setBlendMode(.sourceIn)
                ctx.setFillColor(Self.ink)
                ctx.fill(rect)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        Self.still {
            iconLayer.contentsScale = scale
            iconLayer.bounds = rect
            iconLayer.contents = ctx.makeImage()
        }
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
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy != .prohibited && $0.processIdentifier != me }
            .map(\.processIdentifier)
        let trusted = AXIsProcessTrusted()
        DispatchQueue.global(qos: .utility).async {
            var widest = used
            if trusted {
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: pids.count) { i in
                    for item in items(of: pids[i]) {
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
