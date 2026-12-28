import AppKit
import SwiftUI

/// Where the card flies out of and back into: the bot's picture in the menu
/// bar, in screen points.
struct CardOrigin {
    /// The picture's circle.
    var icon: CGRect
    /// The picture itself; nil for the drawn eyes and mark.
    var picture: CGImage?
}

/// The card flying out of the picture in the menu bar and back into it, as the
/// Dynamic Island grows and shrinks: the picture itself stretches to the card,
/// melting into its own colors, overshoots and settles, and the card comes out
/// of its blur inside it. The way back is the same path. Reduce Motion fades instead.
///
/// One number drives all of it: 0 is the picture, 1 the card at rest. Every
/// size and opacity is a function of it, so a reopen part way through a close
/// turns back from where it is.
///
/// The motion runs on layers, in the render server. SwiftUI draws the card
/// once, at rest.
@MainActor
final class CardFold {
    /// A view with the card's frame (`CardFoldAnchor`).
    weak var anchor: NSView?
    /// Where the card comes from. Nil when the icon is not in the menu bar:
    /// the card then comes out of the bar's edge.
    var origin: (NSWindow) -> CardOrigin? = { _ in nil }
    /// The shape leaves the picture, sets off back to it, and reaches it.
    var launched: () -> Void = {}
    var folding: () -> Void = {}
    var landed: () -> Void = {}
    /// A fold back into the icon is running or held.
    private(set) var isFolding = false

    /// The time the model gives the way back before it closes the card.
    static let foldDuration: TimeInterval = 0.36

    private static let key = "menuBarChat.fold"
    private static let blurName = "fold"
    private static let frame: Double = 1.0 / 120
    /// How much the width leads the height.
    private static let lead: CGFloat = 0.25
    /// How long the top edge stays with the picture, so the shape stretches out
    /// of it before it lets go.
    private static let cling: CGFloat = 0.75
    private static let cardRadius: CGFloat = 24
    private static let blurRadius: CGFloat = 14

    /// Out: underdamped, so the card overshoots its rest size and settles back.
    private static let outResponse = 0.50, outDamping = 0.62
    /// Back: reaches the picture still moving, and the picture takes the hit.
    private static let backResponse = 0.40, backDamping = 0.86

    private let shape = CardShape()
    private var from: CardOrigin?
    private var landing: DispatchWorkItem?

    /// Unfold to rest: from folded, or with `fromCurrent` from wherever a fold
    /// under way has got to.
    func unfold(fromCurrent: Bool, reduceMotion: Bool) {
        guard let layer else { return }
        landing?.cancel()
        isFolding = false
        let (start, speed) = fromCurrent ? current(on: layer) : (0, 0)
        guard start != 1 || speed != 0 else {
            // Turned back before the fold had moved.
            layer.removeAnimation(forKey: Self.key)
            dropBlur()
            shape.hide()
            return
        }
        if !fromCurrent || from == nil { from = foundOrigin() }
        // Until the spring is within a thousandth of rest.
        let duration = log(1000) / (Self.outDamping * 2 * Double.pi / Self.outResponse)
        var samples = Self.spring(from: start, to: 1, speed: speed, response: Self.outResponse,
                                  damping: Self.outDamping, duration: duration)
        samples[samples.count - 1] = 1
        run(samples, duration: duration, on: layer, holds: false, reduceMotion: reduceMotion)
        guard !reduceMotion else { return }
        launched()
        let done = DispatchWorkItem { [weak self] in
            self?.shape.hide()
            self?.dropBlur()
        }
        landing = done
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: done)
    }

    /// Back into the picture, and stay there until `reset`.
    func fold(reduceMotion: Bool) {
        guard let layer else { return }
        landing?.cancel()
        isFolding = true
        let (start, speed) = current(on: layer)
        // The menu bar makes room for the status first: `from` is where the
        // picture will stand when the shape gets there.
        if !reduceMotion { folding() }
        from = foundOrigin()
        var samples = Self.spring(from: start, to: 0, speed: speed, response: Self.backResponse,
                                  damping: Self.backDamping, duration: Self.foldDuration)
        let hit = samples.firstIndex { $0 <= 0 } ?? samples.count - 1
        for i in hit..<samples.count { samples[i] = 0 }
        run(samples, duration: Self.foldDuration, on: layer, holds: true, reduceMotion: reduceMotion)
        guard !reduceMotion else { return }
        let land = DispatchWorkItem { [weak self] in
            self?.shape.fadeOut()
            self?.landed()
        }
        landing = land
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(hit) * Self.frame, execute: land)
    }

    /// Drop a held fold: the card is closed and SwiftUI no longer draws it.
    func reset() {
        isFolding = false
        layer?.removeAnimation(forKey: Self.key)
        dropBlur()
    }

    /// Keep the card folded and clear until `unfold` replaces this.
    func holdFolded() {
        guard let layer else { return }
        run([0, 0], duration: 1, on: layer, holds: true, reduceMotion: true)
    }

    /// Gets the picture ready before the first flight needs it.
    func warm(_ picture: CGImage?) { shape.warm(picture) }

    private var layer: CALayer? { anchor?.window?.contentView?.layer }

    private func dropBlur() {
        guard let layer, (layer.filters?.first as? NSObject)?.value(forKey: "name") as? String == Self.blurName
        else { return }
        layer.filters = nil
    }

    // MARK: - The path

    /// The card's bubbles and composer at rest, on screen.
    private var restRect: CGRect? {
        guard let anchor, let window = anchor.window else { return nil }
        var rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        rect.size.width -= MenuBarChat.trailingSlack
        return rect
    }

    private func foundOrigin() -> CardOrigin? {
        guard let window = anchor?.window, let rest = restRect else { return nil }
        if let found = origin(window) { return found }
        let edge = CGRect(x: rest.midX - 20, y: rest.maxY + 6, width: 40, height: 8)
        return CardOrigin(icon: edge)
    }

    /// The shape at `p`. Its width leads its height on the way out, and its
    /// height bounces more; both run on smoothly past 1.
    private static func rect(_ p: CGFloat, from: CGRect, to rest: CGRect) -> CGRect {
        let wide = p - lead * p * (p - 1), tall = p + lead * p * (p - 1)
        func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
        let width = max(4, mix(from.width, rest.width, wide)), height = max(4, mix(from.height, rest.height, tall))
        let top = mix(from.maxY, rest.maxY, p + cling * p * (p - 1))
        return CGRect(x: mix(from.midX, rest.midX, wide) - width / 2, y: top - height, width: width, height: height)
    }

    /// 0 at `a`, 1 at `b`, smooth in between.
    private static func ramp(_ p: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let t = min(1, max(0, (p - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    private static func spring(from start: CGFloat, to end: CGFloat, speed: CGFloat, response: Double,
                               damping zeta: Double, duration: Double) -> [CGFloat] {
        let omega = 2 * Double.pi / response, damped = omega * (1 - zeta * zeta).squareRoot()
        let left = Double(end - start)
        return (0...Int((duration / frame).rounded())).map { i in
            let t = Double(i) * frame
            // Starts at the speed the motion had, so turning it back has no kink.
            let gap = exp(-zeta * omega * t)
                * (left * cos(damped * t) + (zeta * omega * left - Double(speed)) / damped * sin(damped * t))
            return end - CGFloat(gap)
        }
    }

    // MARK: - Running

    /// The samples of the motion running or held, spread evenly over `duration`.
    private var running: (samples: [CGFloat], duration: Double)?

    /// How far out the card is on screen, and how fast that changes a second.
    private func current(on layer: CALayer) -> (progress: CGFloat, speed: CGFloat) {
        guard let running, running.samples.count > 1,
              let group = layer.animation(forKey: Self.key) else { return (1, 0) }
        // Core Animation fills in the start once the motion is on screen.
        let elapsed = group.beginTime > 0
            ? layer.convertTime(CACurrentMediaTime(), from: nil) - group.beginTime : 0
        let last = running.samples.count - 1
        let at = min(max(elapsed / running.duration, 0), 1) * Double(last)
        let i = min(Int(at), last - 1)
        let step = running.samples[i + 1] - running.samples[i]
        let progress = running.samples[i] + step * CGFloat(at - Double(i))
        let moving = at > 0 && at < Double(last)
        return (progress, moving ? step * CGFloat(Double(last) / running.duration) : 0)
    }

    private func run(_ samples: [CGFloat], duration: Double, on layer: CALayer,
                     holds: Bool, reduceMotion: Bool) {
        let group = CAAnimationGroup()
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        group.animations = [fade]
        group.duration = duration
        // The frame before it starts must not show the end.
        group.fillMode = .backwards
        if holds {
            group.fillMode = .both
            group.isRemovedOnCompletion = false
        }
        running = (samples, duration)
        guard !reduceMotion, let window = anchor?.window, let rest = restRect, let from else {
            fade.values = samples.map { Float(min(1, max(0, $0))) }
            layer.add(group, forKey: Self.key)
            return
        }
        // The card shows once the shape is large enough to read it in.
        fade.values = samples.map { Float(Self.ramp($0, 0.26, 0.7)) }
        let rects = samples.map { Self.rect($0, from: from.icon, to: rest) }

        // The layer's transform is taken about its anchor point, with y up
        // from the bottom edge whichever way the view's own coordinates run.
        let pivot = CGPoint(x: window.frame.minX + layer.bounds.width * layer.anchorPoint.x,
                            y: window.frame.minY + layer.bounds.height * layer.anchorPoint.y)
        let move = CAKeyframeAnimation(keyPath: "transform")
        let edge = window.frame.maxY
        move.values = zip(samples, rects).map { p, shape -> NSValue in
            // The card's window ends at the menu bar, so the card keeps to the
            // part of the shape below it.
            var rect = shape
            if rest.maxY <= edge, rect.maxY > edge { rect.size.height = max(4, edge - rect.minY) }
            // Inside the shape's rounder corners until it opens up.
            let inset = 0.07 * (1 - Self.ramp(p, 0.4, 0.95))
            rect = rect.insetBy(dx: rect.width * inset, dy: rect.height * inset)
            let affine = CGAffineTransform(translationX: pivot.x - rest.midX, y: pivot.y - rest.midY)
                .concatenating(CGAffineTransform(scaleX: rect.width / rest.width, y: rect.height / rest.height))
                .concatenating(CGAffineTransform(translationX: rect.midX - pivot.x, y: rect.midY - pivot.y))
            return NSValue(caTransform3D: CATransform3DMakeAffineTransform(affine))
        }
        group.animations?.append(move)
        if let blur = AppDelegate.gaussianBlur(named: Self.blurName) {
            layer.filters = [blur]
            let radius = CAKeyframeAnimation(keyPath: "filters.\(Self.blurName).inputRadius")
            radius.values = samples.map { Self.blurRadius * (1 - Self.ramp($0, 0.3, 0.92)) }
            group.animations?.append(radius)
        }
        layer.add(group, forKey: Self.key)

        shape.play(rects: rects,
                   radii: zip(samples, rects).map { p, rect in
                       // As round as the picture at first, then the card's corners.
                       let round = min(rect.width, rect.height) / 2
                       return min(round, round + (Self.cardRadius - round) * Self.ramp(p, 0.2, 1))
                   },
                   // The drawn icon has no fill of its own: the shape comes in
                   // over it instead of starting as a disc.
                   shown: samples.map { p in
                       Float((1 - Self.ramp(p, 0.3, 0.86)) * (from.picture == nil ? Self.ramp(p, 0, 0.15) : 1))
                   },
                   sharp: samples.map { Float(1 - Self.ramp($0, 0.02, 0.26)) },
                   origin: from, rest: rest, duration: duration, over: window)
    }

    #if DEBUG
    /// Holds the motion at `p`, for the off-screen pictures.
    func pose(_ p: CGFloat) {
        guard let layer else { return }
        from = foundOrigin()
        run([p, p], duration: 60, on: layer, holds: true, reduceMotion: false)
    }
    #endif
}

/// The shape between the menu bar and the card: the picture, and under it the
/// picture's own colors run together. The card's window ends
/// at the menu bar and stands below it, so the shape has a window of its own.
@MainActor
private final class CardShape {
    private var panel: NSPanel?
    /// The last picture's colors, kept for the next flight.
    private var melted: (of: CGImage, colors: CGImage)?
    /// The colors, and the sharp picture on top. Each rounds its own corners
    /// and has no sublayers: clipping one layer inside another takes an extra
    /// pass, and a frame drawn without that pass shows a bare square.
    private let body = CALayer()
    private let picture = CALayer()

    private func make() -> NSPanel {
        let panel = FreePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        // Over the menu bar.
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view
        for layer in [body, picture] {
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
            view.layer?.addSublayer(layer)
        }
        self.panel = panel
        return panel
    }

    func play(rects: [CGRect], radii: [CGFloat], shown: [Float], sharp: [Float],
              origin: CardOrigin, rest: CGRect, duration: Double, over window: NSWindow) {
        let panel = panel ?? make()
        // The overshoot goes past the card's rest size.
        let frame = rest.union(origin.icon).insetBy(dx: -40, dy: -50).integral
        panel.setFrame(frame, display: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.contentView?.layer?.removeAllAnimations()
        for layer in [body, picture] {
            layer.opacity = 0
            layer.bounds = CGRect(origin: .zero, size: origin.icon.size)
            layer.cornerRadius = min(origin.icon.width, origin.icon.height) / 2
        }
        picture.contents = origin.picture
        if melted?.of !== origin.picture {
            melted = nil
            warm(origin.picture)
        }
        body.contents = melted?.colors
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        body.backgroundColor = origin.picture == nil ? CGColor(gray: dark ? 0.4 : 0.92, alpha: 1) : nil
        CATransaction.commit()
        func animate(_ layer: CALayer, _ values: [(String, [Any])]) {
            let group = CAAnimationGroup()
            group.animations = values.map { path, list in
                let one = CAKeyframeAnimation(keyPath: path)
                one.values = list
                return one
            }
            group.duration = duration
            group.fillMode = .both
            group.isRemovedOnCompletion = false
            layer.add(group, forKey: "fly")
        }
        let outline: [(String, [Any])] = [
            ("position", rects.map { NSValue(point: CGPoint(x: $0.midX - frame.minX, y: $0.midY - frame.minY)) }),
            ("bounds.size", rects.map { NSValue(size: $0.size) }),
            ("cornerRadius", radii),
        ]
        animate(body, outline + [("opacity", shown)])
        // The middle of the picture that fills the shape without stretching.
        let aspect = origin.picture.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? 1
        let crops = rects.map { rect -> NSValue in
            let part = rect.width / rect.height / aspect
            let width = min(1, part), height = min(1, 1 / part)
            return NSValue(rect: CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height))
        }
        animate(picture, outline + [
            ("contentsRect", crops),
            ("opacity", zip(shown, sharp).map { $0 * $1 }),
        ])
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// Works the picture's colors out ahead of the flight, off the main thread.
    /// They come in as soon as they are there.
    func warm(_ picture: CGImage?) {
        guard let picture, melted?.of !== picture else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let colors = Self.melted(picture) else { return }
            await self?.take(colors, of: picture)
        }
    }

    private func take(_ colors: CGImage, of picture: CGImage) {
        melted = (picture, colors)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if self.picture.contents != nil { body.contents = colors }
        CATransaction.commit()
    }

    /// The picture's colors where they are in it, without its detail.
    private nonisolated static func melted(_ picture: CGImage) -> CGImage? {
        let side = 96
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        ctx.interpolationQuality = .high
        ctx.draw(picture, in: square)
        guard let small = ctx.makeImage() else { return nil }
        let soft = CIImage(cgImage: small).clampedToExtent().applyingGaussianBlur(sigma: 13).cropped(to: square)
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(soft, from: square)
    }

    /// The shape has reached the picture and leaves it standing there.
    func fadeOut() {
        guard let layer = panel?.contentView?.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.12
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "leave")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self, weak layer] in
            // A card opened meanwhile has taken the shape again.
            guard layer?.animation(forKey: "leave") != nil else { return }
            self?.hide()
        }
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentView?.layer?.removeAllAnimations()
        body.removeAllAnimations()
        picture.removeAllAnimations()
    }

    /// AppKit would move a window over the menu bar down.
    private final class FreePanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }
}

/// Gives `CardFold` a view with the card's frame, to find the card's window
/// and its place by.
struct CardFoldAnchor: NSViewRepresentable {
    let fold: CardFold

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        fold.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        fold.anchor = view
    }
}
