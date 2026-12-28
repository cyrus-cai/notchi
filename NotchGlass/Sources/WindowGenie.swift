import AppKit
import QuartzCore

/// The Notchi window's opening, in the manner of the Dock's genie effect.
///
/// From the menu bar card, one frame grows from the card's place to the
/// window's. What is in it is only ever scaled evenly: the window shows as much
/// of itself as fits, its conversation at the card's width and then more and
/// more of the rest. The card's text is gone before the window's comes in
/// (`WorkspaceWindowController.fadeInContent`), so two texts never overlap.
/// Until the window has drawn, which takes about 0.3 s, the card moves off
/// towards it at its own size.
///
/// From the notch, the window pours out of it as Apple describes the effect
/// ("Method of transition between window states", US 6396520), in reverse: two
/// curves run from the window's far corners to the notch, every row is scaled
/// to the width between them, and the rows slide along them.
///
/// The window server bends the live windows, shadow and all, over a mesh:
/// nothing is laid out, drawn again or copied to a picture. A thread of its own
/// sets the steps, because opening the window holds the main thread for
/// 50–110 ms at a time.
final class WindowGenie: NSObject, @unchecked Sendable {
    /// A window to bend. `frame` is in global screen points with y down, as
    /// the window server counts. `body` is the part of it with something in it:
    /// the card without its empty room, the window's conversation.
    struct Bottle {
        let number: CGWindowID
        let frame: CGRect
        let body: CGRect
    }

    /// The card into the window, and the window out of the notch.
    static let growDuration: CFTimeInterval = 0.50
    static let pourDuration: CFTimeInterval = 0.56
    /// The empty window in under the card, once its first frame is drawn, the
    /// card out over it, and then the window's content (delay and duration).
    private static let fadeIn: CFTimeInterval = 0.08
    private static let fadeOut: CFTimeInterval = 0.11
    static let contentFade: (delay: CFTimeInterval, duration: CFTimeInterval) = (0.11, 0.18)
    /// The furthest the card moves before the window has drawn.
    private static let leadDistance = 40.0

    private let window: Bottle
    private let origin: CGRect
    /// The window pours out of `origin`: no card is open.
    let pours: Bool
    private let onEnd: @MainActor () -> Void
    private let onCardGone: @MainActor () -> Void

    // Shared with the stepping thread.
    private let lock = NSLock()
    private var card: Bottle?
    private var start: CFTimeInterval?
    private var ready: CFTimeInterval?
    private var cardGone = false
    private var over = false
    private var link: CADisplayLink?

    /// `origin` is the card, or without one the notch (or menu bar icon) the
    /// window pours out of once it is drawn.
    init?(card: Bottle?, window: Bottle, origin: CGRect,
          onCardGone: @escaping @MainActor () -> Void, onEnd: @escaping @MainActor () -> Void) {
        guard WindowServer.shared != nil, window.frame.height > 1, origin.width > 1, origin.height > 1 else { return nil }
        self.card = card
        self.window = window
        self.origin = origin
        pours = card == nil
        self.onCardGone = onCardGone
        self.onEnd = onEnd
    }

    // MARK: Main thread

    @MainActor func begin(on screen: NSScreen) {
        if card != nil { start = CACurrentMediaTime() }
        let link = screen.displayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        self.link = link
        let thread = Thread {
            link.add(to: .current, forMode: .default)
            while self.isRunning { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25)) }
        }
        thread.qualityOfService = .userInteractive
        thread.name = "com.notchglass.window-genie"
        thread.start()
    }

    /// The window, still invisible, has drawn its first frame.
    @MainActor func windowReady() {
        lock.withLock {
            let now = CACurrentMediaTime()
            ready = ready ?? now
            start = start ?? now
        }
    }

    /// The card is off the screen, or needed again: its own place, whole.
    @MainActor func releaseCard() {
        lock.withLock {
            guard let card else { return }
            WindowServer.shared?.move(card.number, to: card.frame.origin)
            WindowServer.shared?.setAlpha(card.number, 1)
            self.card = nil
        }
    }

    /// Ends here, with the window in its own shape and place.
    @MainActor func finish() {
        let ended: Bool = lock.withLock {
            defer { over = true }
            guard !over else { return false }
            WindowServer.shared?.straighten(window.number)
            return true
        }
        guard ended else { return }
        link?.invalidate()
        onEnd()
    }

    var isRunning: Bool { lock.withLock { !over } }

    // MARK: Stepping thread

    @objc private func step(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        var gone = false, done = false
        lock.withLock {
            guard !over, let start else { return }
            if pours {
                let t = Self.unit((now - start) / Self.pourDuration)
                // Out quickly, and slowly to rest.
                bend(window, Self.pour(window, mouth: origin, amount: pow(1 - t, 1.5)))
                WindowServer.shared?.setAlpha(window.number, 1)
                done = t >= 1
                return
            }
            let shown = ready.map { max(0, now - $0) } ?? 0
            let from = Self.lead(origin, towards: window.frame, after: now - start)
            let grown = Self.settle(shown / Self.growDuration)
            // Both take each step's place before either's opacity changes.
            // The card is moved without a warp mesh: `CGSSetWindowWarp` breaks
            // `NSGlassEffectView`'s behind-window sampling and turns light glass dark.
            bend(window, Self.grow(window, from: from, at: grown))
            if let card {
                WindowServer.shared?.move(card.number, to: Self.carryOrigin(card, from: origin, to: Self.mix(from, window.frame, grown)))
            }
            WindowServer.shared?.setAlpha(window.number, Float(Self.smooth(shown / Self.fadeIn)))
            if let card, !cardGone {
                WindowServer.shared?.setAlpha(card.number, Float(1 - Self.smooth(shown / Self.fadeOut)))
                if shown >= Self.fadeOut {
                    cardGone = true
                    gone = true
                }
            }
            done = shown >= Self.growDuration
        }
        if gone { DispatchQueue.main.async { self.onCardGone() } }
        if done {
            link.isPaused = true
            DispatchQueue.main.async { self.finish() }
        }
    }

    // MARK: Shape

    struct Mesh {
        let columns, rows: Int
        let points: [WindowServer.Point]

        init(columns: Int, rows: Int, points: [WindowServer.Point]) {
            (self.columns, self.rows, self.points) = (columns, rows, points)
        }

        /// Where each of the window's `x` and `y` goes.
        init(x: [(Double, Double)], y: [(Double, Double)]) {
            self.init(columns: x.count, rows: y.count, points: y.flatMap { y in
                x.map { .init(x: Float($0.0), y: Float(y.0), toX: Float($0.1), toY: Float(y.1)) }
            })
        }
    }

    private func bend(_ bottle: Bottle, _ mesh: Mesh) {
        WindowServer.shared?.bend(bottle.number, columns: mesh.columns, rows: mesh.rows, mesh.points)
    }

    /// The window at `amount` of its way into `mouth`: 0 at rest, 1 gone. The
    /// curves form over the first part, and the rows slide along them over the
    /// rest; the two overlap.
    static func pour(_ bottle: Bottle, mouth: CGRect, amount: Double) -> Mesh {
        let columns = 9, rows = 64
        let frame = bottle.frame
        // From the mouth's lower edge: any higher and the window's top, on its
        // way out, showed beside the notch through the menu bar for 3 frames.
        let length = frame.maxY - min(mouth.maxY, frame.minY)
        let curve = smooth(amount / 0.45)
        let slide = smooth((amount - 0.28) / 0.72)
        var points: [WindowServer.Point] = []
        points.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y = frame.height * Double(row) / Double(rows - 1)
            // How far this row has come from the far edge towards the mouth.
            let along = min(length, frame.height - y + slide * length)
            let pull = curve * smooth(along / length)
            for column in 0..<columns {
                let u = Double(column) / Double(columns - 1)
                points.append(.init(x: Float(frame.width * u), y: Float(y),
                                    toX: Float(mix(frame.minX + frame.width * u, mouth.minX + mouth.width * u, pull)),
                                    toY: Float(frame.maxY - along)))
            }
        }
        return Mesh(columns: columns, rows: rows, points: points)
    }

    /// The window in a frame `progress` of the way from `from` to its own.
    /// Evenly scaled, it is larger than the frame until the end: its edges stay
    /// on the frame's, and what does not fit is folded away, beside the
    /// conversation and under the titlebar.
    static func grow(_ bottle: Bottle, from: CGRect, at progress: Double) -> Mesh {
        let size = bottle.frame.size
        let frame = mix(from, bottle.frame, progress)
        let around = 14.0
        let wanted = mix(min(size.width, bottle.body.width + 2 * around), size.width, progress)
        let scale = max(frame.width / wanted, frame.height / size.height)
        let width = frame.width / scale, height = frame.height / scale
        let side = min(24, width / 4), top = min(WorkspaceMetrics.titlebarHeight, height / 4)
        let inner = width - 2 * side
        let middle = mix(bottle.body.midX - bottle.frame.minX, size.width / 2, progress)
        let left = max(side, min(size.width - side - inner, middle - inner / 2))
        func place(_ points: [(Double, Double)], _ start: Double) -> [(Double, Double)] {
            points.map { ($0.0, start + $0.1 * scale) }
        }
        return Mesh(x: place([(0, 0), (side, side), (left, side), (left + inner, side + inner),
                              (size.width - side, side + inner), (size.width, width)], frame.minX),
                    y: place([(0, 0), (top, top), (size.height - (height - top), top),
                              (size.height, height)], frame.minY))
    }

    /// Where the card's top-left stands as it moves at its own size with the
    /// lower edge of the frame it leaves.
    static func carryOrigin(_ card: Bottle, from: CGRect, to: CGRect) -> CGPoint {
        CGPoint(x: card.frame.minX + to.midX - from.midX,
                y: card.frame.minY + to.maxY - from.maxY)
    }

    /// `card` moved off towards `window`, `time` after the click.
    static func lead(_ card: CGRect, towards window: CGRect, after time: Double) -> CGRect {
        let dx = window.midX - card.midX, dy = window.maxY - card.maxY
        let far = hypot(dx, dy)
        guard far > 1 else { return card }
        let step = min(leadDistance, far * 0.12) * settle(time / 0.6) / far
        return card.offsetBy(dx: dx * step, dy: dy * step)
    }

    /// Off at once and a long way to rest: a spring that does not swing.
    static func settle(_ time: Double) -> Double {
        let k = 6.5, t = unit(time)
        func spring(_ t: Double) -> Double { 1 - (1 + k * t) * exp(-k * t) }
        return spring(t) / spring(1)
    }

    private static func mix(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        CGRect(x: mix(a.minX, b.minX, t), y: mix(a.minY, b.minY, t),
               width: mix(a.width, b.width, t), height: mix(a.height, b.height, t))
    }
    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    private static func unit(_ t: Double) -> Double { min(1, max(0, t)) }
    private static func smooth(_ t: Double) -> Double {
        let x = unit(t)
        return x * x * (3 - 2 * x)
    }

    /// The window server's own mesh and opacity for a window. Looked up at run
    /// time; without them the window opens with the plain reveal.
    struct WindowServer: @unchecked Sendable {
        /// A point of the window (`x`, `y`, from its top left) and where it goes
        /// on the screen.
        struct Point {
            var x, y, toX, toY: Float
        }

        static let shared = WindowServer()

        private typealias Connection = @convention(c) () -> Int32
        private typealias SetWarp = @convention(c) (Int32, UInt32, Int32, Int32, UnsafeRawPointer?) -> Int32
        private typealias MoveWindow = @convention(c) (Int32, UInt32, UnsafePointer<CGPoint>) -> Int32
        private typealias SetAlpha = @convention(c) (Int32, UInt32, Float) -> Int32

        private let connection: Int32
        private let setWarp: SetWarp
        private let moveWindow: MoveWindow
        private let setWindowAlpha: SetAlpha

        private init?() {
            func symbol<T>(_ name: String, _: T.Type) -> T? {
                dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
            }
            guard let connect = symbol("CGSMainConnectionID", Connection.self),
                  let warp = symbol("CGSSetWindowWarp", SetWarp.self),
                  let move = symbol("CGSMoveWindow", MoveWindow.self),
                  let alpha = symbol("CGSSetWindowAlpha", SetAlpha.self) else { return nil }
            connection = connect()
            setWarp = warp
            moveWindow = move
            setWindowAlpha = alpha
        }

        func bend(_ window: CGWindowID, columns: Int, rows: Int, _ points: [Point]) {
            points.withUnsafeBytes {
                _ = setWarp(connection, window, Int32(columns), Int32(rows), $0.baseAddress)
            }
        }

        func straighten(_ window: CGWindowID) {
            _ = setWarp(connection, window, 0, 0, nil)
        }

        func move(_ window: CGWindowID, to origin: CGPoint) {
            var point = origin
            _ = moveWindow(connection, window, &point)
        }

        func setAlpha(_ window: CGWindowID, _ alpha: Float) {
            _ = setWindowAlpha(connection, window, alpha)
        }
    }
}
