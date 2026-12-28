#if DEBUG
import EventKit
import AppKit
import QuartzCore
import ImageIO
import SwiftUI

/// NOTCH_SCROLLBENCH=<out file> NOTCH_SCROLLBENCH_SURFACE=<name>: opens one
/// surface, scrolls its longest list up and down on the display link for
/// NOTCH_SCROLLBENCH_SECS (default 6) without the pointer, writes frame
/// timings to the file and quits. `scripts/scroll-bench.sh` runs every surface.
///
/// A frame is slow when the display link's interval is over 1.5 refreshes.
/// `busy` is the main thread's share of the run between run-loop waits.
/// Counts of events during a bench run, written with its result.
enum BenchCount {
    nonisolated(unsafe) static var counts: [String: Int] = [:]
    static func hit(_ key: String) { counts[key, default: 0] += 1 }

    /// Main-thread time spent in one kind of work (`benchTime`), in ms. Kinds
    /// nest: a glass picture drawn while a row is built counts in both.
    struct Span { var count = 0, total = 0.0, longest = 0.0 }
    nonisolated(unsafe) static var spans: [String: Span] = [:]
    /// The spans over 4 ms in order, while a bench asks for them.
    nonisolated(unsafe) static var log: [(at: CFTimeInterval, key: String, ms: Double)]?
    static func add(_ key: String, _ ms: Double) {
        var s = spans[key] ?? Span()
        s.count += 1; s.total += ms; s.longest = max(s.longest, ms)
        spans[key] = s
        if ms > 4, var log { log.append((CACurrentMediaTime() - ms / 1000, key, ms)); Self.log = log }
    }
}

final class ScrollBench: NSObject {
    private static var current: ScrollBench?

    private let path: String
    private let surface: String
    private weak var scroll: NSScrollView?
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var busySpans: [Double] = []
    private var wokeAt: CFTimeInterval = 0
    private var cpuStart: UInt64 = 0
    private var direction: CGFloat = 1
    private let duration: Double
    /// NOTCH_SCROLLBENCH_MODE=flick: fast trackpad swipes. Each starts at
    /// `flickSpeed` and decays like momentum, then the list rests briefly
    /// and the next swipe goes the other way. Every swipe is a live scroll.
    private let flick = ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_MODE"] == "flick"
    private static let flickSpeed: CGFloat = 6000
    private var velocity: CGFloat = 0
    private var restUntil: CFTimeInterval = 0
    private var flickDirection: CGFloat = -1
    private let step: CGFloat = ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_IDLE"] == "1" ? 0 : 14

    private init(path: String, surface: String, duration: Double) {
        self.path = path
        self.surface = surface
        self.duration = duration
    }

    /// `open` shows the surface; the bench starts `delay` seconds later.
    static func run(path: String, surface: String, delay: Double, open: @escaping () -> Void) {
        let secs = Double(ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_SECS"] ?? "") ?? 6
        let bench = ScrollBench(path: path, surface: surface, duration: secs)
        current = bench
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: open)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1 + delay) { bench.start() }
    }

    /// The visible scroll view with the most content past its viewport.
    private static func longestScroll() -> NSScrollView? {
        var best: (NSScrollView, CGFloat)?
        func walk(_ view: NSView) {
            if let s = view as? NSScrollView, !s.isHiddenOrHasHiddenAncestor,
               let doc = s.documentView {
                let overflow = doc.frame.height - s.contentView.bounds.height
                if overflow > (best?.1 ?? 40) { best = (s, overflow) }
            }
            view.subviews.forEach(walk)
        }
        for window in NSApp.windows where window.isVisible {
            if let content = window.contentView { walk(content) }
        }
        return best?.0
    }

    private func start() {
        guard let s = Self.longestScroll(), let host = s.window?.contentView else {
            write("surface=\(surface) error=no-scrollable-list")
            exit(0)
        }
        scroll = s
        snapshot(host)
        if let doc = s.documentView {
            let gap = doc.frame.height - s.contentView.bounds.maxY
            BenchCount.counts["endGapAtStart"] = Int(gap.rounded())
        }
        if ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_WHEEL"] == "1" {
            wheelProbe(s)
            return
        }
        // As a trackpad stroke does (`PausesPointerWhileScrolling`).
        if !flick, ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_NOLIVE"] != "1" {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        }
        let l = host.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { [weak self] _, activity in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if activity == .afterWaiting {
                self.wokeAt = now
            } else if self.wokeAt > 0 {
                self.busySpans.append((now - self.wokeAt) * 1000)
                self.wokeAt = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        BenchCount.counts = BenchCount.counts.filter { $0.key == "endGapAtStart" }
    }

    @objc private func tick(_ l: CADisplayLink) {
        if last > 0 { intervals.append((l.timestamp - last) * 1000) } else { started = l.timestamp }
        last = l.timestamp
        if l.timestamp - started > duration { finish(); return }
        guard let s = scroll, let doc = s.documentView else { return }
        if flick { flickTick(s, doc: doc, now: l.timestamp, dt: min(0.05, intervals.last.map { $0 / 1000 } ?? 0.0167)); return }
        let clip = s.contentView
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        var origin = clip.bounds.origin
        origin.y += direction * step
        // Short of the top: reaching it mounts older messages, a different
        // cost from scrolling. NOTCH_SCROLLBENCH_SPAN=<pt>: only the last
        // that many points, the stretch the reader has already seen.
        var minY = min(300, maxY)
        if let span = Double(ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_SPAN"] ?? "") {
            minY = max(minY, maxY - CGFloat(span))
        }
        if origin.y <= minY { origin.y = minY; direction = 1 }
        if origin.y >= maxY { origin.y = maxY; direction = -1 }
        clip.scroll(to: origin)
        s.reflectScrolledClipView(clip)
    }

    private func flickTick(_ s: NSScrollView, doc: NSView, now: CFTimeInterval, dt: CFTimeInterval) {
        if velocity == 0 {
            guard now >= restUntil else { return }
            velocity = flickDirection * Self.flickSpeed
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        }
        let clip = s.contentView
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        var origin = clip.bounds.origin
        origin.y += velocity * CGFloat(dt)
        velocity *= CGFloat(exp(-dt / 0.45))
        var stop = abs(velocity) < 60
        if origin.y <= 0 { origin.y = 0; stop = true }
        if origin.y >= maxY { origin.y = maxY; stop = true }
        clip.scroll(to: origin)
        s.reflectScrolledClipView(clip)
        if stop {
            velocity = 0
            restUntil = now + 0.25
            // Up the thread swipe after swipe, as reading back does; at the
            // top, back down the same way.
            if origin.y <= 1 { flickDirection = 1 } else if origin.y >= maxY - 1 { flickDirection = -1 }
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: s)
        }
    }

    private func finish() {
        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
        let counted = BenchCount.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        link?.invalidate()
        if let scroll { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let sorted = intervals.sorted()
        guard !sorted.isEmpty else { write("surface=\(surface) error=no-frames"); exit(0) }
        let refresh = sorted[sorted.count / 2]
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let slow = sorted.filter { $0 > refresh * 1.5 }
        let elapsed = sorted.reduce(0, +)
        let busy = busySpans.reduce(0, +)
        let doc = scroll?.documentView?.frame.height ?? 0
        write(String(format: "surface=%@ frames=%d refresh=%.1f p95=%.1f p99=%.1f max=%.1f slow=%d slowPct=%.1f busyPct=%.0f cpuPerFrame=%.2fms doc=%.0f",
                     surface, sorted.count, refresh, pct(0.95), pct(0.99), sorted.last ?? 0,
                     slow.count, Double(slow.count) * 100 / Double(sorted.count),
                     elapsed > 0 ? busy * 100 / elapsed : 0, cpuMs / Double(sorted.count), doc) + " " + counted)
        exit(0)
    }

    /// How far one mouse-wheel notch and one trackpad stroke move `s`, next
    /// to a plain AppKit scroll view given the same events.
    private func wheelProbe(_ s: NSScrollView) {
        let plainWindow = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 600, height: 600),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        let plain = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        plain.hasVerticalScroller = true
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        plain.documentView = Flipped(frame: NSRect(x: 0, y: 0, width: 600, height: 20000))
        plainWindow.contentView = plain
        plainWindow.orderBack(nil)
        func mid(_ v: NSScrollView) {
            guard let doc = v.documentView else { return }
            let y = max(0, (doc.frame.height - v.contentView.bounds.height) / 2)
            v.contentView.scroll(to: NSPoint(x: 0, y: y)); v.reflectScrolledClipView(v.contentView)
        }
        func line(_ v: NSScrollView) {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0)!
            if let e = NSEvent(cgEvent: cg) { v.scrollWheel(with: e) }
        }
        func pixels(_ v: NSScrollView) {
            // 100 px of continuous scrolling with no gesture phase (a
            // synthetic trackpad stroke trips AppKit's gesture scroller).
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -100, wheel2: 0, wheel3: 0)!
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            if let e = NSEvent(cgEvent: cg) { v.scrollWheel(with: e) }
        }
        var results: [String] = []
        let cases: [(String, NSScrollView, (NSScrollView) -> Void)] = [
            ("list.line", s, line), ("plain.line", plain, line),
            ("list.px", s, pixels), ("plain.px", plain, pixels),
        ]
        func run(_ i: Int) {
            guard i < cases.count else {
                write("surface=\(surface) " + results.joined(separator: " "))
                exit(0)
            }
            let (name, v, act) = cases[i]
            mid(v)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let y0 = v.contentView.bounds.minY
                act(v)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    results.append(String(format: "%@=%.0f", name, v.contentView.bounds.minY - y0))
                    run(i + 1)
                }
            }
        }
        run(0)
    }

    /// The window as its layers draw it, before the scroll, to
    /// ~/Library/Caches/notch-scrollbench/<surface>-<native|swiftui>.png:
    /// the same thread drawn with and without `NativeMessageRow`
    /// (NOTCH_NO_NATIVE_ROWS=1), to compare.
    private func snapshot(_ view: NSView) {
        guard let layer = view.layer else { return }
        let scale = view.window?.backingScaleFactor ?? 2
        let size = view.bounds.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        guard let image = ctx.makeImage() else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("notch-scrollbench")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let kind = ProcessInfo.processInfo.environment["NOTCH_NO_NATIVE_ROWS"] == "1" ? "swiftui" : "native"
        let mode = ProcessInfo.processInfo.environment["NOTCH_SCROLLBENCH_MODE"] ?? "steady"
        let url = dir.appendingPathComponent("\(surface)-\(mode)-\(kind).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    private func write(_ line: String) {
        try? (line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Off screen, in the running app

/// Scroll timing without a window on screen: the running Notchi (Debug)
/// builds the Notchi window's conversation (`MenuBarChat`, window surface)
/// in a borderless window it never orders in, scrolls its list a step at a
/// time on a 120 Hz timer, and after each step lays out, draws and commits
/// the window, timing that step on the main thread. Nothing is restarted,
/// shown or brought forward. It measures the main thread's work a step, not
/// frame pacing or the window server.
///
/// `scripts/scroll-bench.sh` posts the request (a distributed notification
/// with string keys: out, mode steady|flick|sidebar, span, width, secs, table, native).
@MainActor
final class OffscreenScrollBench {
    static let request = Notification.Name("notchi.debug.scrollbench")
    private static var current: OffscreenScrollBench?

    static func install(model: NotchModel) {
        DistributedNotificationCenter.default().addObserver(forName: request, object: nil, queue: .main) { note in
            let info = (note.userInfo as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            MainActor.assumeIsolated {
                guard current == nil, let out = info["out"] else { return }
                if info["mode"] == "changes" { ModelChangesBench.run(model: model, info: info, out: out); return }
                if info["mode"] == "save" {
                    try? ("mode=save " + model.benchSave() + "\n").write(toFile: out, atomically: true, encoding: .utf8)
                    return
                }
                if info["mode"] == "stream" {
                    model.benchStream(rate: Double(info["churn"] ?? "") ?? 4, secs: Double(info["secs"] ?? "") ?? 8) {
                        try? "mode=stream \($0)\n".write(toFile: out, atomically: true, encoding: .utf8)
                    }
                    return
                }
                if info["mode"] == "firstshow" { FirstShowBench.run(model: model, out: out); return }
                if info["mode"] == "grow" { WindowGrowBench.run(model: model, info: info, out: out); return }
                if info["mode"] == "island" { IslandMotionBench.run(model: model, info: info, out: out); return }
                let bench = OffscreenScrollBench(model: model, info: info, out: out)
                current = bench
                bench.start()
            }
        }
    }

    private let model: NotchModel
    private let info: [String: String]
    private var out: String
    private var window: NSWindow?
    private var scroll: NSScrollView?
    private var timer: Timer?
    private var steps: [Double] = []
    /// What each step over 12 ms was spent on.
    private var slow: [String] = []
    private var started: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private var velocity: CGFloat = 0
    private var restUntil: CFTimeInterval = 0
    private var flickDirection: CGFloat = -1
    private var lastTick: CFTimeInterval = 0
    private var savedThreadScroll: NSScrollView?
    private var savedTableOff = false
    private var savedNativeOff = false
    private var savedTuckOff = false
    /// Each run-loop turn's work on the main thread, wake to sleep: what a
    /// step does later (a deferred update, an idle build) counts too.
    private var observer: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval = 0
    private var spans: [Double] = []
    private var lastChurn: CFTimeInterval = 0

    private init(model: NotchModel, info: [String: String], out: String) {
        self.model = model
        self.info = info
        self.out = out
    }

    private var flick: Bool { info["mode"] == "flick" }
    private var duration: Double { Double(info["secs"] ?? "") ?? 8 }

    private func start() {
        savedTableOff = MenuBarChat.tableOff
        savedNativeOff = MenuBarChat.nativeRowsOff
        MenuBarChat.tableOff = info["table"] == "0"
        MenuBarChat.nativeRowsOff = info["native"] == "0"
        savedTuckOff = ComposerTuck.off
        ComposerTuck.off = info["tuck"] == "0"
        // The Notchi window's size, or its default.
        var size = WorkspaceWindowController.shared.nsWindow?.frame.size ?? WorkspaceMetrics.defaultSize
        if sidebar {
            if let width = Double(info["width"] ?? "") { size.width = width }
            startSidebar(size: size)
            return
        }
        // `surface`: the notch's thread, the list at the card's size, or the
        // Notchi window's (default).
        let conversation: (view: AnyView, size: NSSize)
        switch info["surface"] {
        case "notch":
            MessageTable.Coordinator.benchOpens = true
            savedThreadScroll = model.threadScrollView
            conversation = NotchBody.benchThread(model: model)
        case "card":
            conversation = WorkspaceWindowController.benchConversation(model: model, size: NSSize(
                width: NotchMetrics.chatWidth + WorkspaceMetrics.columnMargin * 2, height: WorkspaceMetrics.titlebarHeight + 360))
        default:
            conversation = WorkspaceWindowController.benchConversation(model: model, size: size)
        }
        let window = OffscreenSettingsShot.ParkedWindow(
            contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: conversation.size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.effectiveAppearance
        window.contentView = NSHostingView(rootView:
            conversation.view
                .environmentObject(Localization.shared)
                .notchTooltipClipBox())
        self.window = window
        if info["mode"] == "glide" {
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            // AppKit moves a list by its screen's refresh, so this window is on
            // the screen: fully transparent, under every other, and it takes
            // no clicks.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            window.setFrameOrigin(NSScreen.main?.frame.origin ?? .zero)
            window.orderBack(nil)
            settle(rounds: 60) { [weak self] in self?.glide() }
            return
        }
        if info["mode"] == "shots", let dir = info["frames"] {
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            if info["surface"] == "notch" { window.backgroundColor = .black }
            window.orderFrontRegardless()
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            settle(rounds: 30) { [weak self] in self?.shoot(dir, back: [0, 900, 2500, 6000, 12000]) }
            return
        }
        // `rest`: seconds the list stands still before the scroll.
        DispatchQueue.main.asyncAfter(deadline: .now() + (Double(info["rest"] ?? "") ?? 0)) { [weak self] in
            self?.settle(rounds: 30) { [weak self] in self?.begin() }
        }
    }

    // MARK: Pictures of the list

    /// The list at each distance from its end, one picture each in `dir`.
    private func shoot(_ dir: String, back: [CGFloat]) {
        guard let s = longestScroll(), let doc = s.documentView else { finish(error: "no-scrollable-list"); return }
        guard let distance = back.first else { finish(error: nil); return }
        let clip = s.contentView
        // As a reader's scroll: any other move goes back to the end.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        clip.scroll(to: NSPoint(x: 0, y: max(0, doc.frame.height - clip.bounds.height - distance)))
        s.reflectScrolledClipView(clip)
        settle(rounds: 12) { [weak self] in
            guard let self, let window = self.window else { return }
            self.recorder = MotionRecorder(window: window, name: dir + "/\(self.info["surface"] ?? "window")-\(Int(distance))", seconds: 0.03)
            self.settle(rounds: 4) { self.shoot(dir, back: Array(back.dropFirst())) }
        }
    }

    // MARK: A gesture's momentum with the main thread blocked

    /// Hands the list a trackpad stroke, logs where its momentum takes it, and
    /// blocks the main thread twice for 80 ms: what the render server shows
    /// at the end of each block, against where the momentum is after it.
    private func glide() {
        guard let s = longestScroll(), let layer = s.contentView.layer else { finish(error: "no-scrollable-list"); return }
        var lines: [String] = []
        func send(_ dy: Int32, phase: Int64) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard let event = NSEvent(cgEvent: cg) else { return }
            if phase == 1 { lines.append("  \(event) screen=\(window?.screen != nil) origin=\(window?.frame.origin ?? .zero)") }
            s.scrollWheel(with: event)
        }
        var tick = 0
        var blockedFrom: CFTimeInterval = 0
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                tick += 1
                let y = s.contentView.bounds.minY
                let shown = layer.presentation()?.bounds.minY ?? -1
                if blockedFrom > 0 {
                    lines.append(String(format: "  after y=%.0f", y))
                    blockedFrom = 0
                }
                lines.append(String(format: "  t=%.3f y=%.0f shown=%+.0f keys=%d", CACurrentMediaTime() - start, y, shown - y, layer.animationKeys()?.count ?? 0))
                switch tick {
                case 1: send(0, phase: 128); send(20, phase: 1)
                case 2...8: send(Int32(self.info["push"] ?? "") ?? 40, phase: 2)
                case 9: send(0, phase: 4)
                case 20, 34:
                    blockedFrom = CACurrentMediaTime()
                    CATransaction.flush()
                    for _ in 0..<4 {
                        usleep(20000)
                        CATransaction.flush() // the time `presentation` reads
                        lines.append(String(format: "  blocked %.0f ms: shown=%+.0f", (CACurrentMediaTime() - blockedFrom) * 1000,
                                            (layer.presentation()?.bounds.minY ?? 0) - y))
                    }
                case 130:
                    timer.invalidate()
                    try? ("mode=glide\n" + lines.joined(separator: "\n") + "\n").write(toFile: self.out, atomically: true, encoding: .utf8)
                    self.out = ""
                    self.finish(error: nil)
                default: break
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: The Threads column opening and closing

    private var sidebar: Bool { info["mode"] == "sidebar" }
    private static let sidebarSuite = "notchi.debug.sidebarbench"
    private var toggles = 0
    private var recorder: MotionRecorder?

    /// The whole window (`WorkspaceRootView`) parked off every screen, with a
    /// sidebar setting of its own, so the user's window does not follow.
    private func startSidebar(size: NSSize) {
        let store = UserDefaults(suiteName: Self.sidebarSuite) ?? .standard
        store.set(false, forKey: "workspaceSidebarShown")
        let window = OffscreenSettingsShot.ParkedWindow(
            contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        window.appearance = NSApp.effectiveAppearance
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage, store: store)
                .environmentObject(Localization.shared)
                .notchTooltipClipBox(), sizing: [])
        // AppKit moves a list by a screen's refresh: a stroke needs one.
        let beside = info["push"] == "beside"
        if beside {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        }
        window.orderFrontRegardless()
        window.setFrameOrigin(beside ? (NSScreen.main?.frame.origin ?? .zero) : NSPoint(x: -20000, y: -20000))
        self.window = window
        settle(rounds: 30) { [weak self] in
            guard let self else { return }
            if self.info["push"] == "beside" { self.scrollBeside() } else { self.begin() }
        }
    }

    /// `push=beside`: a stroke on the blank window beside the message list,
    /// given to whatever view is there.
    private func scrollBeside() {
        guard let content = window?.contentView, let list = longestScroll() else { finish(error: "no-scrollable-list"); return }
        var lines: [String] = []
        for (place, x) in [("middle", content.bounds.midX), ("left", 20), ("right", content.bounds.width - 20)] as [(String, CGFloat)] {
            let point = NSPoint(x: x, y: content.bounds.midY)
            let hit = content.hitTest(content.superview?.convert(point, from: content) ?? point)
            let before = list.contentView.bounds.minY
            for (dy, phase) in [(0, 1), (40, 2), (40, 2), (40, 2), (0, 4)] as [(Int32, Int64)] {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { continue }
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if let event = NSEvent(cgEvent: cg) { hit?.scrollWheel(with: event) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            render()
            lines.append(String(format: "  %@ hit=%@ moved=%.0f", place, hit.map { String(describing: type(of: $0)) } ?? "nil",
                                list.contentView.bounds.minY - before))
        }
        try? ("mode=beside\n" + lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
        out = ""
        finish(error: nil)
    }

    /// Once a second the column opens or closes; the frames of the 0.6 s
    /// after are timed.
    private func sidebarTick(now: CFTimeInterval) {
        if now - started >= Double(toggles) {
            toggles += 1
            let store = UserDefaults(suiteName: Self.sidebarSuite)
            store?.set(toggles % 2 == 1, forKey: "workspaceSidebarShown")
        }
        guard now - started - Double(toggles - 1) < 0.6 else { return }
        let t0 = CACurrentMediaTime()
        render()
        steps.append((CACurrentMediaTime() - t0) * 1000)
    }

    /// Lets the list open, lay out and build its rows near the end, as a
    /// window that has just come up does.
    private func settle(rounds: Int, then: @escaping () -> Void) {
        guard rounds > 0 else { then(); return }
        render()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.settle(rounds: rounds - 1, then: then)
        }
    }

    private func render() {
        guard let window else { return }
        benchTime("layout") { window.layoutIfNeeded() }
        benchTime("display") { window.displayIfNeeded() }
        benchTime("commit") { CATransaction.flush() }
    }

    private func longestScroll() -> NSScrollView? {
        var best: (NSScrollView, CGFloat)?
        func walk(_ view: NSView) {
            if let s = view as? NSScrollView, let doc = s.documentView {
                let overflow = doc.frame.height - s.contentView.bounds.height
                if overflow > (best?.1 ?? 40) { best = (s, overflow) }
            }
            view.subviews.forEach(walk)
        }
        if let content = window?.contentView { walk(content) }
        return best?.0
    }

    private func begin() {
        guard let s = longestScroll() else { finish(error: "no-scrollable-list"); return }
        scroll = s
        try? BenchCount.counts.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
            .write(toFile: "/tmp/notchi-build-counts.txt", atomically: true, encoding: .utf8) // TMP
        BenchCount.counts = [:]
        BenchCount.spans = [:]
        if !flick, !sidebar {
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        }
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { [weak self] _, activity in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if activity == .afterWaiting {
                self.wokeAt = now
            } else if self.wokeAt > 0 {
                self.spans.append((now - self.wokeAt) * 1000)
                self.wokeAt = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        // `frames`: a folder for pictures of the first opening and closing.
        if sidebar, let dir = info["frames"], let window {
            recorder = MotionRecorder(window: window, name: dir + "/sidebar", seconds: 2)
        }
        started = CACurrentMediaTime()
        lastTick = started
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, now - lastTick)
        lastTick = now
        guard now - started < duration, let s = scroll, let doc = s.documentView else { finish(error: nil); return }
        if sidebar { sidebarTick(now: now); return }
        // The page redrawn while it scrolls, as any change of the model does.
        if let churn = Double(info["churn"] ?? ""), churn > 0, now - lastChurn > 1 / churn {
            lastChurn = now
            NotchBody.benchStore?.objectWillChange.send()
        }
        let t0 = CACurrentMediaTime()
        let before = BenchCount.spans
        let clip = s.contentView
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        var origin = clip.bounds.origin
        if flick {
            if velocity == 0 {
                guard now >= restUntil else { return }
                velocity = flickDirection * 6000
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
            }
            origin.y += velocity * CGFloat(dt)
            velocity *= CGFloat(exp(-dt / 0.45))
            var stop = abs(velocity) < 60
            if origin.y <= 0 { origin.y = 0; stop = true }
            if origin.y >= maxY { origin.y = maxY; stop = true }
            clip.scroll(to: origin)
            s.reflectScrolledClipView(clip)
            if stop {
                velocity = 0
                restUntil = now + 0.25
                if origin.y <= 1 { flickDirection = 1 } else if origin.y >= maxY - 1 { flickDirection = -1 }
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: s)
            }
        } else {
            origin.y += direction * 14
            var minY = min(300, maxY)
            if let span = Double(info["span"] ?? "") { minY = max(minY, maxY - CGFloat(span)) }
            if origin.y <= minY { origin.y = minY; direction = 1 }
            if origin.y >= maxY { origin.y = maxY; direction = -1 }
            clip.scroll(to: origin)
            s.reflectScrolledClipView(clip)
        }
        render()
        let step = (CACurrentMediaTime() - t0) * 1000
        steps.append(step)
        if let missing = (s.documentView as? MessageTable.Document)?.coordinator?.missingInView() {
            BenchCount.hit("viewsChecked")
            BenchCount.counts["missingInView", default: 0] += missing
        }
        // `push=resize`: the window grows and shrinks while its list moves.
        if info["push"] == "resize", steps.count % 40 == 0, let window {
            var frame = window.frame
            frame.size.height += steps.count % 80 == 0 ? 160 : -160
            window.setFrame(frame, display: false)
        }
        if step > 12 {
            let parts = BenchCount.spans.compactMap { key, span -> (String, Double)? in
                let ms = span.total - (before[key]?.total ?? 0)
                return ms > 0.5 ? (key, ms) : nil
            }.sorted { $0.1 > $1.1 }
            slow.append(String(format: "%.0f:", step) + parts.map { String(format: "%@=%.1f", $0.0, $0.1) }.joined(separator: ","))
        }
    }

    private func finish(error: String?) {
        timer?.invalidate()
        timer = nil
        MessageTable.Coordinator.benchOpens = false
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let elapsed = (CACurrentMediaTime() - started) * 1000
        if let scroll { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        var line = "surface=\(info["surface"] ?? "window") mode=\(info["mode"] ?? "steady") table=\(MenuBarChat.tableOff ? 0 : 1) native=\(MenuBarChat.nativeRowsOff ? 0 : 1) tuck=\(ComposerTuck.off ? 0 : 1)"
        if let error {
            line += " error=\(error)"
        } else if !steps.isEmpty {
            let sorted = steps.sorted()
            func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            let over8 = sorted.filter { $0 > 8.3 }.count
            let over16 = sorted.filter { $0 > 16.7 }.count
            let mean = sorted.reduce(0, +) / Double(sorted.count)
            let doc = scroll?.documentView?.frame.height ?? 0
            line += String(format: " steps=%d mean=%.2f p50=%.2f p95=%.2f p99=%.2f max=%.1f over8ms=%.1f%% over16ms=%.1f%% doc=%.0f",
                           sorted.count, mean, pct(0.5), pct(0.95), pct(0.99), sorted.last ?? 0,
                           Double(over8) * 100 / Double(sorted.count), Double(over16) * 100 / Double(sorted.count), doc)
            // The main thread's turns: the share of the run it was busy, and
            // the long turns (a turn over a frame is a frame the list could
            // not draw on time).
            let turns = spans.sorted()
            if !turns.isEmpty, elapsed > 0 {
                func tp(_ p: Double) -> Double { turns[min(turns.count - 1, Int(Double(turns.count) * p))] }
                let busy = turns.reduce(0, +)
                line += String(format: " busy=%.0f%% turnP99=%.1f turnMax=%.1f turns>8ms=%d turns>16ms=%d turns>33ms=%d",
                               busy * 100 / elapsed, tp(0.99), turns.last ?? 0,
                               turns.filter { $0 > 8.3 }.count, turns.filter { $0 > 16.7 }.count,
                               turns.filter { $0 > 33.3 }.count)
            }
            if sidebar, let content = window?.contentView {
                // What takes a click in the row, on a chip, in the list and
                // in the column (`toggles` even: closed).
                let size = content.bounds.size
                for (name, x, y) in [("row", 300.0, 26.0), ("list", size.width * 0.3, size.height * 0.5),
                                     ("right", size.width - 60, size.height * 0.5), ("chip", size.width - 34, 26)] {
                    let p = NSPoint(x: x, y: content.isFlipped ? y : size.height - y)
                    let hit = content.hitTest(content.convert(p, to: content.superview))
                    // Down to the window's part it belongs to.
                    var part = hit
                    while let view = part, !String(describing: type(of: view)).hasPrefix("Slider") { part = view.superview }
                    let index = part.flatMap { p in p.superview?.superview?.subviews.firstIndex { p.isDescendant(of: $0) } }
                    line += " hit.\(name)=\(hit.map { String(describing: type(of: $0)).prefix(24) } ?? "nil")@\(index ?? -1)"
                }
            }
            line += " " + BenchCount.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            line += "\n" + BenchCount.spans.sorted { $0.value.total > $1.value.total }.map {
                String(format: "  %@ n=%d total=%.0f mean=%.2f max=%.1f", $0.key, $0.value.count, $0.value.total,
                       $0.value.total / Double($0.value.count), $0.value.longest)
            }.joined(separator: "\n")
            if !slow.isEmpty { line += "\n  slow " + slow.prefix(60).joined(separator: " | ") }
        }
        if sidebar { UserDefaults.standard.removePersistentDomain(forName: Self.sidebarSuite) } // internal-state: bench suite
        window?.contentView = nil
        window?.close()
        window = nil
        if info["surface"] == "notch" { model.threadScrollView = savedThreadScroll }
        MenuBarChat.tableOff = savedTableOff
        MenuBarChat.nativeRowsOff = savedNativeOff
        ComposerTuck.off = savedTuckOff
        if !out.isEmpty { try? (line + "\n").write(toFile: out, atomically: true, encoding: .utf8) }
        Self.current = nil
    }
}

/// A sent message with a quote as its row draws it, over the last frame of its
/// flight out of the composer, then the notch's own bubble: the first two must
/// have the same corners. `scripts/settings-shot.sh <dir> Bubble`.
private struct SentBubbleSheet: View {
    private let texts = [
        "地铁呢",
        NotchModel.replyEnvelope(line: "地铁呢", quote: "约 4 公里。打车 10–15 分钟，约 7,000–9,000 韩元，看路况。"),
        NotchModel.replyEnvelope(line: "How long does the subway take, and which line should I get on from here to reach it before noon?",
                                 quote: "About 4 km."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(texts, id: \.self) { text in
                HStack(alignment: .top, spacing: 16) {
                    UserQuestionBubble(text: text)
                        .environment(\.chatGlassStatic, .window)
                        .environment(\.chatBubbleGlass, true)
                    UserQuestionBubble(text: text, glassOpacity: 0)
                        .environment(\.chatBubbleGlass, true)
                        .background {
                            GeometryReader { g in
                                let end = LGGrowShape.shape(p: 1, start: nil, in: CGRect(origin: .zero, size: g.size))
                                SmokedGlassDrawing(radius: end.radius, tint: NotchModel.Panel.chat.intentTint)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    UserQuestionBubble(text: text)
                }
                .frame(width: 800, alignment: .leading)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// A code block and a table as they sit in an answer, on glass and on the panel.
/// `scripts/settings-shot.sh <dir> Wells`.
private struct WellSheet: View {
    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            column.environment(\.chatGlassStatic, .window).environment(\.chatBubbleGlass, true)
            column
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 20) {
            AnswerCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("优化后的句子：").sfFont(Tokens.TypeSize.form)
                    MarkdownBlockRow(block: .code(language: nil, text: "Thanks for reaching out. I've downloaded RecQ and been trying it out, and yes, I'd love a license."),
                                     baseFont: Tokens.TypeSize.form)
                }
            }
            MarkdownBlockRow(block: .table(header: ["Plan", "Price"], rows: [["Monthly", "$5"], ["Yearly", "$48"]]),
                             baseFont: Tokens.TypeSize.form)
        }
        .frame(width: 380, alignment: .leading)
    }
}

/// A small thread of made-up messages in the real list, composer and chips,
/// for looking at the motion frame by frame: a send, a reaction, a delete.
/// `settings-shot-post post open=Motion frames=<dir> out=<file>`. No thread of the user's
/// is read or written.
@MainActor
private final class MotionSheet: ObservableObject {
    struct Row: Identifiable { let id = UUID(); let text: String; var reactions: [String] = []; var answer = false }
    @Published var rows: [Row] = [
        "早上好", "今天下午三点开会，记得带上上周的数据。", "How long does the subway take to the airport?",
        "约 40 分钟。", "那我两点出发。", "好的，路上小心。", "帮我把会议纪要发给大家", "已经发了。",
    ].map { Row(text: $0) }
    @Published var draft = ""
    let scroll = MessagesScrollRef()
    let controller = NotchScrollController()
    let search = ThreadSearchState(turns: { [] })
    private var recorder: MotionRecorder?
    /// The card's list; otherwise a scroll view as in the notch.
    let table: Bool
    let glide = SentListGlide()

    let glass: ChatGlassStatic

    /// For `playMoves`: some rows are AppKit's.
    let moves: Bool

    init(moves: Bool, table: Bool, glass: ChatGlassStatic) {
        self.moves = moves
        self.table = table
        self.glass = glass
        if moves { rows[4] = Row(text: "第一条气泡。\n\n第二条气泡，**只拉这条**。\n\n第三条气泡。", answer: true) }
    }

    func send(_ text: String) {
        let row = Row(text: text)
        draft = ""
        MessageArrivalPacer.shared.recordExchange(
            questionID: row.id, answerID: nil, staggerAnswer: false,
            flyingUser: .init(id: row.id, text: text, isAgent: false, savedOnly: false))
        scroll.armArrivalPush()
        rows.append(row)
    }

    /// The rows AppKit draws: the first three.
    func native(_ id: UUID) -> NativeMessageRow.Content? {
        guard let i = rows.firstIndex(where: { $0.id == id }), i < 3 else { return nil }
        return .init(id: id, kind: .question(text: rows[i].text, tint: .clear), font: Tokens.TypeSize.reading,
                     color: Tokens.text2, sentAt: nil, tightTop: false, menu: { _ in [] })
    }

    /// The light a jump leaves, on an AppKit row, a SwiftUI one and one bubble
    /// of an answer; and the lookups.
    func playMoves(in window: NSWindow, frames dir: String) {
        func at(_ t: Double, _ run: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: run) }
        var log: [String] = []
        func check(_ name: String, _ ok: Bool) { log.append((ok ? "ok   " : "FAIL ") + name) }
        at(0.5) {
            self.recorder = MotionRecorder(window: window, name: dir + "/light", seconds: 3.7)
            MessageJumps.shared.light(self.rows[1].id)
        }
        at(4.8) {
            self.recorder = MotionRecorder(window: window, name: dir + "/light2", seconds: 0.8)
            MessageJumps.shared.light(self.rows[6].id)
        }
        at(6) {
            self.recorder = MotionRecorder(window: window, name: dir + "/partlight", seconds: 0.8)
            MessageJumps.shared.light(self.rows[4].id, quote: "第二条气泡，只拉这条。")
        }
        at(7.5) {
            typealias T = NotchModel.Turn
            let long = String(repeating: "长消息 with words ", count: 60)
            let t = [T(role: "user", text: "hello"), T(role: "assistant", text: "**Hello** there"), T(role: "user", text: "hello"),
                     T(role: "assistant", text: long), T(role: "user", text: "last")]
            let end = t[4].id
            check("the nearest same message", NotchModel.quoted("hello", before: end, in: t) == t[2].id)
            check("one before the reply only", NotchModel.quoted("hello", before: t[2].id, in: t) == t[0].id)
            check("an answer's plain text", NotchModel.quoted(NotchModel.replyQuote(for: t[1]), before: end, in: t) == t[1].id)
            check("a cut quote", NotchModel.quoted(NotchModel.replyQuote(for: t[3]), before: end, in: t) == t[3].id)
            let card = [T(role: "assistant", text: "看这页\n\n[标题](https://example.com/a)"), T(role: "user", text: "x")]
            check("a link card", NotchModel.quoted("另一个标题\nhttps://example.com/a", before: card[1].id, in: card) == card[0].id)
            check("nothing to find", NotchModel.quoted("absent", before: end, in: t) == nil)
            var remote = T(role: "user", text: "from the phone"); remote.fromTelegram = true
            check("an answer came in", NotchModel.cameIn(after: end, in: t + [T(role: "assistant", text: "a")]) == 1)
            check("a phone exchange came in", NotchModel.cameIn(after: end, in: t + [remote, T(role: "assistant", text: "a")]) == 2)
            check("sent here", NotchModel.cameIn(after: end, in: t + [T(role: "user", text: "b")]) == nil)
            check("another thread", NotchModel.cameIn(after: UUID(), in: t) == nil)
            try? log.joined(separator: "\n").write(toFile: dir + "/done", atomically: true, encoding: .utf8)
        }
    }

    func play(in window: NSWindow, frames dir: String) {
        draft = "地铁大概要多久？我想三点前到。"
        func at(_ t: Double, _ run: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: run) }
        func record(_ name: String, _ seconds: Double) {
            recorder = MotionRecorder(window: window, name: dir + "/" + name, seconds: seconds)
        }
        at(0.5) {
            func find(_ v: NSView) -> PromptTextView? { v as? PromptTextView ?? v.subviews.lazy.compactMap(find).first }
            PromptTextView.lastEdited = window.contentView.flatMap(find)
            record("send", 0.45)
            self.send(self.draft)
        }
        at(2.5) {
            record("react", 1.8)
            let i = self.rows.count - 1
            ReactionMotion.shared.picked("👍", from: CGRect(x: window.frame.minX + 330, y: window.frame.minY + 250, width: 24, height: 24))
            self.rows[i].reactions = ["👍"]
            ReactionMotion.shared.added(.init(turn: self.rows[i].id, segment: "message", emoji: "👍"))
        }
        at(6) {
            record("delete", 2.2)
            let id = self.rows[self.rows.count - 3].id
            MessageDissolve.remove(id) { self.rows.removeAll { $0.id == id } }
        }
        at(10) { try? "done".write(toFile: dir + "/done", atomically: true, encoding: .utf8) }
    }
}

private struct MotionSheetView: View {
    @ObservedObject var sheet: MotionSheet

    var body: some View {
        let byID = Dictionary(uniqueKeysWithValues: sheet.rows.map { ($0.id, $0) })
        VStack(spacing: 8) {
            if sheet.table {
                MessageTable(controller: sheet.controller, ids: sheet.rows.map(\.id), gap: 8, topInset: 8, bottomInset: 8,
                             sideInset: 8, minHeight: nil, scrollEnabled: true, trackpadGain: 1, search: sheet.search,
                             estimate: { _ in 44 }, native: { sheet.moves ? sheet.native($0) : nil },
                             row: { id in AnyView(byID[id].map(row)) },
                             rowsHeightChanged: { _ in },
                             scrollViewReady: { [sheet] view in sheet.scroll.view = view; sheet.scroll.scrollToEnd() })
                    .environment(\.chatGlassStatic, sheet.glass)
            } else {
                ScrollViewReader { proxy in
                    NotchScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(sheet.rows) { row($0).transition(.identity) }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(EnclosingScrollViewReporter { [sheet] in sheet.glide.watch($0) })
                    }
                    .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                    .onChange(of: sheet.rows.count) { _, _ in
                        proxy.scrollTo("end", anchor: .bottom)
                        DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
            }
            PromptField(text: $sheet.draft, placeholder: "", fontSize: Tokens.TypeSize.reading, onSubmit: {})
                .frame(height: 40)
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 18).fill(Color.gray.opacity(0.2)))
                .padding(8)
        }
        .modifier(MessageFlightStage(still: sheet.glass))
        .environment(\.chatBubbleGlass, sheet.table)
        .environment(\.cardWidthFraction, 0.8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func row(_ row: MotionSheet.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if row.answer { AssistantTurnView(text: row.text, turnID: row.id) } else { UserQuestionBubble(text: row.text) }
            if !row.reactions.isEmpty { ReactionChips(turnID: row.id, reactions: row.reactions) }
        }
        .modifier(MessageFlightRow(turnID: row.id))
    }
}

/// `CardFold` on a stand-in card, off every screen.
@MainActor
private final class CardFoldSheet {
    private let fold = CardFold()
    private var card: NSWindow?
    private var recorder: MotionRecorder?
    private let eyes: Bool
    private weak var capsule: MenuBarCapsuleView?

    init(eyes: Bool) { self.eyes = eyes }

    func stand(over back: NSWindow) {
        let card = OffscreenSettingsShot.ParkedWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        card.isReleasedWhenClosed = false
        card.isOpaque = false
        card.backgroundColor = .clear
        card.level = NotchPanel.cardLevel
        let bubbles = VStack(alignment: .leading, spacing: 6) {
            UserQuestionBubble(text: "eazo 那个语音电话是怎么回事")
            AssistantTurnView(text: "我只看到微信聊天列表里 eazo-hr-simon 那一行在 21:03 有一条「Voice Call」标记，看不出是对方打的还是你打的，也看不出接没接、谈了多久。")
            UserQuestionBubble(text: "对比下 eazo 和我们的 app")
            RoundedRectangle(cornerRadius: 24).fill(.white.opacity(0.8)).frame(width: 327, height: 84)
        }
        .environment(\.chatBubbleGlass, true)
        .environment(\.cardWidthFraction, 0.86)
        .frame(width: NotchMetrics.chatWidth, alignment: .leading)
        .background(CardFoldAnchor(fold: fold))
        .padding(.top, NotchMetrics.chatTopGap + 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environmentObject(Localization.shared)
        card.contentView = NSHostingView(rootView: bubbles)
        self.card = card
        if !eyes { fold.warm(BotAvatar.shared.image) }
        fold.origin = { [weak back, eyes] _ in
            guard let back else { return nil }
            return CardOrigin(icon: CGRect(x: back.frame.midX + 20, y: back.frame.maxY - 26, width: 18, height: 18),
                              picture: eyes ? nil : BotAvatar.shared.image)
        }
        // The icon in the menu bar, which stays there under the shape.
        let image = (eyes ? nil : BotAvatar.shared.image).map(MenuBarController.pictureIcon) ?? MenuBarController.statusIcon(.face)
        let view = MenuBarCapsuleView(frame: NSRect(x: back.frame.width / 2 + 16, y: back.frame.height - 30, width: 160, height: 26))
        view.targetLength = MenuBarCapsuleView.length(textWidth: 110, iconInset: 13, iconHalf: 11)
        view.icon = image
        view.show(L("agent.activity.search"))
        view.hold()
        back.contentView?.addSubview(view)
        capsule = view
        fold.launched = { view.hold() }
        fold.landed = { view.pop() }
        DispatchQueue.main.async {
            card.orderFrontRegardless()
            card.setFrame(NSRect(x: back.frame.minX, y: back.frame.minY, width: back.frame.width,
                                 height: back.frame.height - 33 + 4), display: true)
        }
    }

    func close() {
        card?.orderOut(nil)
        card?.contentView = nil
        card = nil
    }

    /// Every step of the path close to the icon, where a frame is easy to
    /// miss, then the first moments of several flights.
    func playLaunch(in back: NSWindow, frames dir: String) {
        func at(_ t: Double, _ run: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: run) }
        let steps: [CGFloat] = [0.005, 0.015, 0.03, 0.045, 0.06, 0.08, 0.12, 0.16, 0.2, 0.25, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9]
        for (i, p) in steps.enumerated() {
            at(Double(i) * 0.25) { self.fold.pose(p) }
            at(Double(i) * 0.25 + 0.15) { self.recorder = MotionRecorder(window: back, name: dir + String(format: "/step%02d", i), seconds: 0.025) }
        }
        for i in 0..<6 {
            at(5 + Double(i) * 1.2) {
                self.fold.holdFolded()
                self.recorder = MotionRecorder(window: back, name: dir + "/fly\(i)", seconds: 0.14)
                self.fold.unfold(fromCurrent: false, reduceMotion: false)
            }
        }
        at(13) { try? "done".write(toFile: dir + "/done", atomically: true, encoding: .utf8) }
    }

    /// The capsule from one line to the next: dots to words, longer, shorter,
    /// and the finished line.
    func playCapsule(in back: NSWindow, frames dir: String) {
        func at(_ t: Double, _ run: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: run) }
        fold.holdFolded()
        capsule?.pop()
        let lines = ["", "看注册说明", "对比三家的短信价格", "查余额", L("busy.finished", BotName.current)]
        for (i, line) in lines.enumerated() {
            at(0.5 + Double(i) * 1.6) {
                guard let capsule = self.capsule else { return }
                self.recorder = MotionRecorder(window: back, name: dir + "/line\(i)", seconds: 0.8)
                capsule.targetLength = MenuBarCapsuleView.length(textWidth: MenuBarCapsuleView.width(of: line), iconInset: 13, iconHalf: 11)
                capsule.show(line, calls: i == lines.count - 1)
            }
        }
        at(9) { try? "done".write(toFile: dir + "/done", atomically: true, encoding: .utf8) }
    }

    func play(in back: NSWindow, frames dir: String) {
        func at(_ t: Double, _ run: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: run) }
        func record(_ name: String, _ seconds: Double) {
            recorder = MotionRecorder(window: back, name: dir + "/" + name, seconds: seconds)
        }
        for (i, p) in [0, 0.1, 0.2, 0.35, 0.5, 0.65, 0.8, 1.04].enumerated() {
            at(Double(i) * 0.3) { self.fold.pose(p) }
            at(Double(i) * 0.3 + 0.2) { record("pose\(i)", 0.025) }
        }
        // The wordless wait.
        at(2.5) { self.capsule?.pop(); self.capsule?.show(""); }
        at(2.55) { record("dots", 0.4) }
        at(3) { self.capsule?.show(L("agent.activity.search")); self.fold.holdFolded() }
        at(3.2) { record("out", 0.75); self.fold.unfold(fromCurrent: false, reduceMotion: false) }
        at(5) { record("back", 0.8); self.fold.fold(reduceMotion: false) }
        at(6.5) { self.fold.holdFolded(); self.fold.unfold(fromCurrent: false, reduceMotion: false) }
        at(6) { self.capsule?.show(L("busy.finished", BotName.current)) }
        at(6.02) { record("swap", 0.3) }
        // Turned back part way.
        at(8) {
            record("turn", 0.8)
            self.fold.fold(reduceMotion: false)
            at(0.13) { self.fold.unfold(fromCurrent: true, reduceMotion: false) }
        }
        // Where the real card flies out of, per screen.
        let origins = NSScreen.screens.map { screen in
            "\(screen.frame) \(MenuBarController.sampled?.cardOrigin(on: screen, barHeight: 33).map { "\($0.icon) picture=\($0.picture != nil)" } ?? "nil")"
        }
        try? (origins + ["item \(MenuBarController.sampled?.statusItemFrame ?? .zero)"]).joined(separator: "\n")
            .write(toFile: dir + "/origin", atomically: true, encoding: .utf8)
        at(10) { try? "done".write(toFile: dir + "/done", atomically: true, encoding: .utf8) }
    }
}

/// Saves the window and the motion panels over it, one picture a frame.
@MainActor
private final class MotionRecorder {
    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private var timer: Timer?

    init(window: NSWindow, name: String, seconds: Double) {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let create = unsafeBitCast(symbol, to: Create.self)
        let start = CACurrentMediaTime()
        var shots: [(Int, [(CGImage, CGRect)])] = []
        timer = Timer(timeInterval: 1.0 / 60, repeats: true) { timer in
            MainActor.assumeIsolated {
                let t = CACurrentMediaTime() - start
                if t < seconds {
                    let panels = NSApp.windows.filter { $0 !== window && $0.isVisible && $0.frame.intersects(window.frame) }
                    shots.append((Int(t * 1000), ([window] + panels).compactMap { w in
                        create(.null, 1 << 3, UInt32(w.windowNumber), 1 | 1 << 4)?.takeRetainedValue().cropping(to: .infinite).map {
                            ($0, w.frame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY))
                        }
                    }))
                    return
                }
                timer.invalidate()
                let size = window.frame.size
                for (ms, layers) in shots {
                    guard let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                    for (image, rect) in layers { c.draw(image, in: rect) }
                    guard let out = c.makeImage(), let png = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) else { continue }
                    try? png.write(to: URL(fileURLWithPath: name + String(format: "-%04d.png", ms)))
                }
            }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }
}

/// Draws pages of the Notchi window into a window far off every screen, in
/// the running app, for `scripts/settings-shot.sh`. Nothing on the user's
/// screens changes and no focus moves.
@MainActor
private struct GrowLiveProbe: View {
    let entries: [LGDropdownEntry]
    static let at = [0.03, 0.07, 0.12, 0.18, 0.30]
    @State private var open = false
    var body: some View {
        VStack(spacing: 330) {
            ForEach([false, true], id: \.self) { up in
                HStack(spacing: 230) {
                    ForEach(Self.at, id: \.self) { _ in
                        Circle().fill(.gray).frame(width: 32, height: 32)
                            .modifier(MenuCardWindow(open: open, upperLeading: up, lowerTrailing: !up, onDismiss: { _ in }, card: {
                                AnyView(LiquidGlassPopupChrome { LGMenuList(entries: entries) }.environment(\.colorScheme, .dark))
                            }))
                    }
                }
            }
        }
        .onAppear {
            MenuCardWindow.holds = Self.at + Self.at
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { open = true }
        }
    }
}

private struct ControlsProbe: View {
    @State private var amount = 20.0
    @State private var level = 0.4
    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    LiquidGlassSwitch(isOn: .constant(true), size: .md)
                    LiquidGlassSwitch(isOn: .constant(false), size: .md)
                    LiquidGlassSwitch(isOn: .constant(true), size: .md).disabled(true)
                }
                HStack(spacing: 12) {
                    LiquidGlassCheckbox(isOn: .constant(true), boxSize: 28)
                    LiquidGlassCheckbox(isOn: .constant(false), boxSize: 28)
                    LiquidGlassCheckbox(isOn: .constant(true), boxSize: 28).disabled(true)
                }
                LiquidGlassRangeSlider(value: $level, range: 0...1, step: 0, size: .md).frame(width: 200)
                AmountStepper(value: $amount, range: 5...500)
                LiquidGlassSlideToConfirm(title: "Slide to delete", onConfirm: {}).frame(width: 240)
                HStack(spacing: 10) {
                    SettingsButton(title: amount == 20 ? "Copy prompt" : "Copied", variant: .outline,
                                   systemImage: amount == 20 ? "doc.on.doc" : "checkmark") {}
                    SettingInfoPopover { Text(verbatim: "Tokens by source").foregroundStyle(Tokens.text1) }
                }
                SettingsTabs(items: ["Day", "Week", "Month"], selection: amount == 20 ? "Day" : "Week", title: { $0 },
                             onSelect: { _ in }, scrolls: false, weight: .regular)
            }
            VStack(spacing: 10) {
                GlassToastStill(item: .init(title: "Reminder added", description: "Dentist, Dec 28", actionLabel: "View", action: {}))
                GlassToastStill(item: .init(kind: .error, title: "Could not save"), hovering: true)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                amount = amount == 20 ? 137 : 20
            }
        }
    }
}

/// The calendar event `scripts/settings-shot-post.swift` asks for.
@MainActor
private enum MeetingProbe {
    static let title = "Notchi Join button test"

    static func run(minutes: Double?, link: String, model: NotchModel) -> String {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return "no calendar access" }
        let store = EKEventStore()
        let now = Date()
        let near = store.events(matching: store.predicateForEvents(
            withStart: now.addingTimeInterval(-86400), end: now.addingTimeInterval(86400), calendars: nil))
            .filter { $0.title == title }
        for event in near { try? store.remove(event, span: .thisEvent, commit: true) }
        let last = model.history.first { $0.mainThread }?.conversation.last { $0.text.contains(title) }
        let said = last.map { "message: \($0.text)\njoin: \($0.join?.url.absoluteString ?? "none") until \($0.join.map { "\($0.until)" } ?? "-")" } ?? "no message"
        guard let minutes else { return "removed \(near.count)\n" + said }
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = now.addingTimeInterval(minutes * 60)
        event.endDate = event.startDate.addingTimeInterval(900)
        event.notes = "Join: " + link
        event.calendar = store.calendars(for: .event).first { $0.type == .local && $0.allowsContentModifications }
            ?? store.defaultCalendarForNewEvents
        do { try store.save(event, span: .thisEvent, commit: true) } catch { return "not saved: \(error.localizedDescription)" }
        return "saved in \(event.calendar.type.rawValue) \(event.calendar.title)"
    }
}

/// The lines the app writes into the thread by itself, as the panel draws
/// them, dark and light. Made up: nothing here is saved or acted on.
private struct MessageLinesSheet: View {
    var body: some View {
        HStack(spacing: 0) {
            column.environment(\.colorScheme, .dark).background(Color(white: 0.1))
            column.environment(\.colorScheme, .light).background(Color(white: 0.96))
        }
    }

    private var column: some View {
        let meeting = URL(string: "https://zoom.us/j/1112223334")!
        return VStack(alignment: .leading, spacing: 16) {
            AssistantTurnView(text: L("loop.resumed.one"), turnID: UUID())
            AssistantTurnView(text: L("loop.resumed.many", 3), turnID: UUID())
            AssistantTurnView(text: L("proactive.event", "Weekly sync", "15:00"),
                              join: MeetingJoin(url: meeting, until: Date().addingTimeInterval(60)), turnID: UUID())
            AssistantTurnView(text: L("proactive.event", "Already begun", "14:00"),
                              join: MeetingJoin(url: meeting, until: Date().addingTimeInterval(-60)), turnID: UUID())
            AssistantTurnView(text: L("proactive.event.at", "No link", "15:00", "Room 3"), turnID: UUID())
            AssistantTurnView(text: L("proactive.event.at", "Design review", "15:00", "Room 3"),
                              join: MeetingJoin(url: meeting, until: Date().addingTimeInterval(60)), turnID: UUID())
            UnansweredLine(title: "rm -rf ~/Downloads/old-builds", font: Tokens.TypeSize.label,
                           onContinue: {}, onDismiss: {})
            UnansweredLine(title: L("macControl.ask.grant", "Safari"), font: Tokens.TypeSize.label, bare: true,
                           busy: true, onContinue: {}, onDismiss: {})
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}


@MainActor
final class OffscreenSettingsShot {
    static let request = Notification.Name("notchi.debug.settingsshot")
    private static var window: NSWindow?
    private static var foldSheet: CardFoldSheet?

    /// A titled window AppKit does not pull back onto a screen.
    final class ParkedWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    /// Works the drawn page without the user's pointer or keyboard:
    /// `do=click x= y=` (points from the top left), `do=type text=`,
    /// `do=return`, `do=escape`, `do=key code=`. Presses go through `NSApp.sendEvent`, so the
    /// app's event monitors see them.
    static func perform(_ act: String, _ info: [String: String], in window: NSWindow) {
        let point = NSPoint(x: Double(info["x"] ?? "") ?? 0,
                            y: window.frame.height - (Double(info["y"] ?? "") ?? 0))
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1)
        }
        let editor = window.firstResponder as? NSTextView
        switch act {
        case "click":
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
            // A text field tracks the press until the release, so that is queued first.
            NSApp.postEvent(up, atStart: false)
            NSApp.sendEvent(down)
        case "hover":
            // The pointer at x, y, for the pictures: the tracking areas there
            // are told, as AppKit tells them.
            guard let move = event(.mouseMoved) else { return }
            func tell(_ v: NSView) {
                for area in v.trackingAreas {
                    guard let owner = area.owner as? NSResponder,
                          area.options.contains(.inVisibleRect) || area.rect.contains(v.convert(point, from: nil)) else { continue }
                    if area.options.contains(.mouseEnteredAndExited) { owner.mouseEntered(with: move) }
                    if area.options.contains(.mouseMoved) { owner.mouseMoved(with: move) }
                }
                v.subviews.forEach(tell)
            }
            window.contentView.map(tell)
        case "type": editor?.insertText(info["text"] ?? "", replacementRange: editor?.selectedRange() ?? NSRange())
        case "state":
            var lines = ["first \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")"]
            func walk(_ v: NSView) {
                if let t = v as? NSTextView {
                    lines.append("text \(t.string.prefix(60)) frame=\(t.frame) container=\(t.textContainer?.size ?? .zero)")
                }
                if let f = v as? NSTextField {
                    lines.append("field \(f.stringValue) editor=\(f.currentEditor() != nil)")
                }
                for area in v.trackingAreas {
                    lines.append("area \(type(of: v)) owner=\(area.owner.map { String(describing: type(of: $0)) } ?? "nil") \(area.rect) \(area.options.rawValue)")
                }
                v.subviews.forEach(walk)
            }
            window.contentView.map(walk)
            try? lines.joined(separator: "\n").write(toFile: info["out"] ?? "/dev/null", atomically: true, encoding: .utf8)
        case "avatar":
            // For the page only: the Signal chat keeps its picture.
            if let path = info["path"] { BotAvatar.shared.set(from: URL(fileURLWithPath: path), tellsSignal: false) }
            else { BotAvatar.shared.restoreStandard(tellsSignal: false) }
        case "key":
            // `code=`: a key the app's event monitors see (an open menu's arrows).
            guard let code = UInt16(info["code"] ?? ""),
                  let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: "", charactersIgnoringModifiers: "",
                                              isARepeat: false, keyCode: code) else { return }
            NSApp.sendEvent(down)
        case "return": editor?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        case "escape": editor?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        default: break
        }
    }

    static func install(model: NotchModel) {
        DistributedNotificationCenter.default().addObserver(forName: request, object: nil, queue: .main) { note in
            let info = (note.userInfo as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            MainActor.assumeIsolated { handle(info, model: model) }
        }
    }

    /// `open` with a page's raw name draws it and writes the window's number to
    /// `out`; `close` puts the page the user was on back.
    private static var savedSection: String?
    private static var identityRecorder: MotionRecorder?

    /// The header's name through a round: thinking, two tools with a gap
    /// between them, a tool too short to show, then the answer.
    private struct IdentityScript: View {
        let plays: Bool
        var hovers = false
        @State private var hovering = false
        @State private var status: HeaderStatus?
        private let answerID = UUID()

        var body: some View {
            BotIdentityChip(status: status, hovering: hovering)
                .task {
                    if hovers {
                        try? await Task.sleep(for: .seconds(1.5))
                        hovering = true
                        try? await Task.sleep(for: .seconds(2))
                        hovering = false
                        return
                    }
                    guard plays else { return }
                    let steps: [(Double, String?)] = [
                        (1.3, ""), (1.1, L("agent.activity.search")), (0.9, ""), (0.2, L("agent.activity.composing")),
                        (0.1, "x"), (0.1, L("agent.activity.composing")), (1.0, nil),
                    ]
                    for (wait, next) in steps {
                        try? await Task.sleep(for: .seconds(wait))
                        status = next.map { HeaderStatus(answerID: answerID, question: "看看今天有什么安排，再查一下去机场怎么走", step: $0) }
                    }
                }
        }
    }
    private static func handle(_ info: [String: String], model: NotchModel) {
        if info["close"] != nil {
            window?.orderOut(nil)
            window?.contentView = nil
            window = nil
            foldSheet?.close()
            foldSheet = nil
            if let savedSection { model.settingsSection = savedSection }
            savedSection = nil
            return
        }
        if info["unanswered"] != nil {
            Task {
                let reply = await model.probeUnanswered()
                try? reply.write(toFile: info["out"] ?? "/dev/null", atomically: true, encoding: .utf8)
            }
            return
        }
        // A real reminder end to end: a calendar event of its own that starts
        // in `meeting` minutes with `link` in its notes. `meeting=clean`
        // takes it out again, and nothing else.
        if let minutes = info["meeting"] {
            let reply = MeetingProbe.run(minutes: Double(minutes), link: info["link"] ?? "", model: model)
            try? reply.write(toFile: info["out"] ?? "/dev/null", atomically: true, encoding: .utf8)
            return
        }
        // The real menu bar item: `capsule=<text>`, or `capsule=off`.
        if let line = info["capsule"] {
            MenuBarController.sampled?.sampleActivity = line == "off" ? nil : .step(line)
            return
        }
        // Someone at the screen or not: `presence=here`, `away`, or `real`.
        if let presence = info["presence"] {
            ScreenPresence.shared.sample = presence == "real" ? nil : presence == "away"
            return
        }
        if let act = info["do"] {
            if let window { perform(act, info, in: window) }
            return
        }
        guard let page = info["open"], let out = info["out"] else { return }
        if savedSection == nil { savedSection = model.settingsSection }
        model.settingsSection = page
        if window == nil {
            let size = NSSize(width: Double(info["width"] ?? "") ?? SettingsMetrics.windowWidth,
                              height: Double(info["height"] ?? "") ?? 700)
            let parked = ParkedWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                                      styleMask: page == "Window"
                                          ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                                          : [.borderless],
                                      backing: .buffered, defer: false)
            parked.isReleasedWhenClosed = false
            parked.isExcludedFromWindowsMenu = true
            parked.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            if page == "Window" { StandaloneWindowStyle.apply(to: parked, toolbar: "NotchiSettingsShotToolbar") }
            if let look = info["look"] { parked.appearance = NSAppearance(named: look == "light" ? .aqua : .darkAqua) }
            switch page {
            case "Bubble":
                parked.contentView = NSHostingView(rootView: SentBubbleSheet().environmentObject(Localization.shared))
            case "UnansweredMove":
                // `part=before` is the list as first drawn; else the line moves
                // in after the rows stand.
                parked.contentView = NSHostingView(rootView: UnansweredMoveSheet(model: model).environmentObject(Localization.shared))
                if info["part"] != "before" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { UnansweredMoveSheet.move() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 14) { UnansweredMoveSheet.clear() }
                }
            case "Messages":
                parked.contentView = NSHostingView(rootView: MessageLinesSheet().environmentObject(Localization.shared))
            case "Wells":
                parked.contentView = NSHostingView(rootView: WellSheet().environmentObject(Localization.shared))
            case "Motion":
                let sheet = MotionSheet(moves: info["part"] == "moves", table: info["list"] != "swiftui", glass: info["list"] == "card" ? .card : .window)
                parked.contentView = NSHostingView(rootView: MotionSheetView(sheet: sheet).environmentObject(Localization.shared))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let dir = info["frames"] else { return }
                    if info["part"] == "moves" { sheet.playMoves(in: parked, frames: dir) } else { sheet.play(in: parked, frames: dir) }
                }
            case "CommandMenu", "CommandMenuOnWhite":
                // With nothing typed, the menu lists every row.
                parked.contentView = NSHostingView(rootView: SlashCommandMenu(model: model)
                    .menuCardBackground()
                    .padding(40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(white: page == "CommandMenu" ? 0.12 : 1))
                    .environmentObject(Localization.shared))
            case "ComposerMore":
                parked.contentView = NSHostingView(rootView: HStack(spacing: 60) {
                    ComposerMoreStill(model: model).environment(\.colorScheme, .dark)
                    ComposerMoreStill(model: model, light: true).environment(\.colorScheme, .light)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: 0.5))
                .environmentObject(Localization.shared))
            case "InfoMenu":
                // The rows of a run's info menu and the token breakdown, dark and light.
                let card = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: ManageMenuMetrics.rowSpacing) {
                            ResultMetadataRow(icon: PhosphorIcons.command, title: "Claude Sonnet 5.6")
                            ResultMetadataRow(icon: PhosphorIcons.play, title: L("loop.continue"), action: {})
                            ResultMetadataRow(icon: PhosphorIcons.settings, title: "~/Coding/每天早上",
                                              hoverSymbol: "arrow.up.right", action: {})
                        }
                        .padding(ManageMenuMetrics.cardPadding)
                        .frame(width: MenuCard.pickerCardWidth)
                        .manageMenuCardBackground()
                        TokenBreakdown(usage: RequestAudit.shared.proactiveUsageSummary())
                    }
                    .environment(\.menuCardLight, light)
                    .environment(\.colorScheme, light ? .light : .dark)
                    .padding(20)
                    .background(Color(white: light ? 0.95 : 0.12))
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environmentObject(Localization.shared))
            case "ManageMenu":
                // The rows of the Recent list's menu and the word buttons, dark and light.
                let card = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: ManageMenuMetrics.rowSpacing) {
                            ManageMenuRow(icon: PhosphorIcons.command, title: L("recent.menu.shortcuts")) {}
                            ManageMenuRow(icon: PhosphorIcons.shieldCheck, title: L("nono.privacy.title")) {}
                            ManageMenuRow(icon: PhosphorIcons.settings, title: L("recent.menu.settings"), shortcut: "⌘,") {}
                        }
                        .padding(ManageMenuMetrics.cardPadding)
                        .frame(width: 200)
                        .manageMenuCardBackground()
                        HStack(spacing: 8) {
                            GlassTextButton(title: "Clear") {}
                            GlassTextButton(title: "全部清除", tint: Tokens.askTint) {}
                        }
                    }
                    .environment(\.menuCardLight, light)
                    .environment(\.colorScheme, light ? .light : .dark)
                    .padding(20)
                    .background(Color(white: light ? 0.95 : 0.12))
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environmentObject(Localization.shared))
            case "Tags":
                // The conversation's and the Recent list's small tags and word buttons, dark and light.
                let card = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 8) {
                            HistoryFooterButton(icon: "clock.arrow.circlepath", title: L("recent.menu.settings")) {}
                            CaptureJumpButton(title: L("agent.openFolder"), tint: Tokens.agentTint) {}
                        }
                        SelectionContextChip(source: "Safari", selection: "some selected text") {}
                        SelectionContextChip(selection: "a", icon: "doc.text", label: "每天早上.md") {}
                        HStack(spacing: 8) {
                            ProcessChip(emoji: "", tip: "", label: L("mailIntro.action")) {}
                            AgentFollowUpKeyHints(showsInterrupt: true)
                        }
                        HStack(spacing: 8) {
                            ConfirmDialogButton(title: L("message.editing"), kind: .neutral) {}
                            ConfirmDialogButton(title: "Clear", kind: .destructive) {}
                        }
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                    .frame(width: 260, alignment: .leading)
                    .padding(20)
                    .background(Color(white: light ? 0.95 : 0.12))
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environmentObject(Localization.shared))
            case "PinChip":
                // The card header's automatic pin beside its buttons, dark and light.
                let card = { (light: Bool) in
                    HStack(spacing: 8) {
                        JevPinnedChip {}
                        GlassSegmentCluster(segments: [
                            .init(id: "maximize", engaged: false, tooltip: "", action: {}) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .medium))
                            },
                            .init(id: "pin", engaged: false, tooltip: "", action: {}) {
                                PinStateGlyph(pinned: false, size: 12, weight: .light)
                            },
                        ])
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                    .frame(width: 260, height: 100)
                    .background(Color(white: light ? 0.95 : 0.12))
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environmentObject(Localization.shared))
            case "ThreadSearch":
                // The ⌘F bar, dark and light: with matches, with none, and empty.
                let bar = { (query: String) in
                    let search = ThreadSearchState { (0..<12).map { _ in NotchModel.Turn(role: "user", text: "flight") } }
                    if !query.isEmpty { search.type(query) }
                    return ThreadSearchBar(search: search, position: search.position) {}
                }
                let bars = [bar("flight"), bar("zzz"), bar("")]
                let card = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 24) { ForEach(0..<3, id: \.self) { bars[$0] } }
                        .environment(\.colorScheme, light ? .light : .dark)
                        .frame(width: 300, alignment: .leading)
                        .padding(20)
                        .background(Color(white: light ? 0.95 : 0.12))
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environmentObject(Localization.shared))
            case "MenuChoice":
                // A menu with the choice in effect, dark and light.
                let card = { (light: Bool) in
                    VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
                        ForEach(["Claude Opus 5.6", "Claude Sonnet 5.6", "每天早上"], id: \.self) { title in
                            MenuCardRow(title: title, fontSize: MenuCard.pickerFontSize,
                                        height: MenuCard.pickerRowHeight,
                                        horizontalPadding: MenuCard.pickerRowPad,
                                        selected: title.hasSuffix("Sonnet 5.6") || title.hasPrefix("每"), haptic: false) {}
                        }
                    }
                    .padding(MenuCard.cardPad)
                    .frame(width: MenuCard.pickerCardWidth)
                    .manageMenuCardBackground()
                    .environment(\.menuCardLight, light)
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 40) { card(false); card(true) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(white: 0.5))
                    .environmentObject(Localization.shared))
            case "Cards":
                // Frosted cards over text and colour as the panel draws them, and
                // a message's right-click menu.
                let cards = { (light: Bool) in
                    HStack(alignment: .top, spacing: 16) {
                        VStack(spacing: 16) {
                            HStack(spacing: 8) {
                                ForEach(0..<3, id: \.self) { i in
                                    Text(verbatim: "Improve writing").sfFont(Tokens.TypeSize.label)
                                        .foregroundStyle(Tokens.text1)
                                        .frame(width: 118, height: 68)
                                        .background { LGFrostedCardSurface(cornerRadius: Tokens.Radius.menu, tint: PromptShortcutCardPalette.hues[i]) }
                                }
                            }
                            Text(verbatim: "Open Notchi").foregroundStyle(Tokens.text1)
                                .frame(width: 370, height: 180)
                                .background { LGFrostedCardSurface(cornerRadius: 32) }
                        }
                        LiquidGlassPopupChrome {
                            LGMenuList(entries: [
                                .item(title: "Copy", systemImage: "doc.on.doc", action: {}),
                                .item(title: "Reply", systemImage: "arrowshape.turn.up.left", action: {}),
                                .item(title: "Edit", systemImage: "pencil", disabled: true, action: {}),
                                .separator(),
                                .item(title: "Delete", systemImage: "trash", destructive: true, action: {}),
                            ])
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .background {
                        ZStack {
                            Color(white: light ? 0.95 : 0.06)
                            VStack(spacing: 18) {
                                Text(String(repeating: "说明有人在拿你的邮箱试，别点邮件里的链接。", count: 12)).foregroundStyle(Tokens.ink)
                                HStack { ForEach(PromptShortcutCardPalette.hues.indices, id: \.self) { Capsule().fill(PromptShortcutCardPalette.hues[$0]).frame(height: 40) } }
                            }
                        }
                        .clipped()
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: VStack(spacing: 0) { cards(false); cards(true) }
                    .environmentObject(Localization.shared))
            case "Grow", "GrowLive", "Controls":
                // The grow menu held at frames of its way; the same from a real
                // `MenuCardWindow`, whose window stays beside this one; the controls.
                let entries: [LGDropdownEntry] = [
                    .item(id: "a", title: "Change picture", systemImage: "photo", action: {}),
                    .item(id: "b", title: "Copy link", systemImage: "link", action: {}),
                    .item(id: "c", title: "Rename", systemImage: "pencil", action: {}),
                    .separator(id: "d"),
                    .item(id: "e", title: "Delete", systemImage: "trash", destructive: true, action: {}),
                ]
                let sheet = { (light: Bool) in
                    Group {
                        switch page {
                        case "Grow":
                            LGGrowStills(list: CGSize(width: 190, height: 170)) { LGMenuList(entries: entries) }
                        case "GrowLive":
                            GrowLiveProbe(entries: entries)
                        default:
                            ControlsProbe()
                        }
                    }
                    .padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background {
                        ZStack {
                            Color(white: light ? 0.95 : 0.09)
                            Text(String(repeating: "说明有人在拿你的邮箱试，别点邮件里的链接。", count: 90)).foregroundStyle(Tokens.ink)
                        }
                        .clipped()
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: Group {
                    if page == "GrowLive" { sheet(info["look"] == "light") } else { VStack(spacing: 0) { sheet(false); sheet(true) } }
                }.environmentObject(Localization.shared))
            case "TabBar":
                // The tab bar at rest, and held between two tabs, over text.
                let bars = { (light: Bool) in
                    VStack(spacing: 50) {
                        ForEach([nil, 0.18, 0.42, 1.2] as [Double?], id: \.self) { held in
                            LiquidGlassTabBar(items: SidebarHome.Tab.allCases, selection: .activity, title: \.title,
                                              badge: { $0 == .approvals ? "2" : nil }, onSelect: { _ in }, heldAt: held)
                        }
                    }
                    .padding(40)
                    .frame(maxWidth: .infinity)
                    .background {
                        ZStack {
                            Color(white: light ? 0.95 : 0.09)
                            Text(String(repeating: "说明有人在拿你的邮箱试，别点邮件里的链接。", count: 60)).foregroundStyle(Tokens.ink)
                        }
                        .clipped()
                    }
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: HStack(spacing: 0) { bars(false); bars(true) }
                    .environmentObject(Localization.shared))
            case "Activity", "Approvals", "Identity", "Drawer", "DrawerThread", "ApprovalsSheet":
                // The sidebar on the window's background: a tab of the docked
                // column, the drawer, or sample approvals.
                // The drawers have the header's chips over their corner.
                let drawer = page.hasPrefix("Drawer")
                let store = NotchModel.SidePageStore()
                if page == "DrawerThread" { store.activeSubThreadID = ScheduledRoutine.all().first?.threadID }
                let sidebar: AnyView = page == "ApprovalsSheet" ? AnyView(SidebarApprovalsSheet()) : AnyView(RoutinesPanel(
                    homeTab: page == "Approvals" ? .approvals : page == "Identity" ? .identity : .activity,
                    model: model, sidePage: store, onClose: {},
                    copies: { AnyView(EmptyView()) }, subThread: { _ in AnyView(EmptyView()) },
                    docked: !drawer))
                let light = info["look"] == "light"
                let chip = { (icon: String) in
                    GlassSegmentCluster.Segment(id: icon, tooltip: "", action: {}) { Image(icon: icon) }
                }
                parked.contentView = NSHostingView(rootView: sidebar
                    .overlay(alignment: .topTrailing) {
                        if drawer {
                            GlassSegmentCluster(segments: ["plus", "pin", "xmark"].map(chip))
                                .padding(.top, NotchBody.panelPadding)
                                .padding(.trailing, NotchBody.panelPadding + NotchBody.resultSideInset)
                        }
                    }
                    .background(Color(white: light ? 0.97 : 0.12))
                    .environment(\.colorScheme, light ? .light : .dark)
                    .environmentObject(Localization.shared))
            case "SideHeads":
                // The side page's heads over message text: a long title, and a
                // mail with its stepper.
                let heads = { (light: Bool) in
                    Text(String(repeating: "说明有人在拿你的邮箱试，别点邮件里的链接。", count: 8))
                        .font(.sf(Tokens.TypeSize.form))
                        .frame(width: 400, height: 110, alignment: .top)
                        .overlay(alignment: .top) {
                            VStack(spacing: 12) {
                                HStack {
                                    SidePageBackPill(action: {}) {
                                        Text(verbatim: "同程租车首页加短租入口的改版方案和排期")
                                            .sfFont(Tokens.TypeSize.label)
                                            .foregroundStyle(Tokens.text1)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.trailing, RoutinesPanel.chipsRoom)
                                HStack {
                                    SidePageBackPill(action: {}) {
                                        Text(verbatim: "Sample").sfFont(Tokens.TypeSize.label)
                                            .foregroundStyle(Tokens.text1)
                                    }
                                    Spacer(minLength: 4)
                                    MailStepCluster(canPrev: false, canNext: true) { _ in }
                                }
                            }
                        }
                        .padding(14)
                        .background(Color(white: light ? 0.95 : 0.08))
                        .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: VStack(spacing: 0) { heads(true); heads(false) }
                    .environmentObject(Localization.shared))
            case "IdentityRow":
                // The conversation's header row over message text: the card's
                // on white and on dark, then the island's.
                let chip = { (icon: String) in
                    GlassSegmentCluster.Segment(id: icon, tooltip: "", action: {}) { Image(icon: icon) }
                }
                let row = { (back: Bool, light: Bool) in
                    Text(String(repeating: "说明有人在拿你的邮箱试，别点邮件里的链接。", count: 6))
                        .font(.sf(Tokens.TypeSize.form))
                        .padding(10)
                        .overlay(alignment: .top) {
                            CenteredHeaderRow(spacing: back ? 10 : 6) {
                                ZStack { if back { GlassBackButton(size: 32) {} } }
                                IdentityScript(plays: info["frames"] != nil && (info["all"] != nil || (light && !back)), hovers: info["hover"] != nil)
                                GlassSegmentCluster(segments: ["plus", "pin", "xmark"].map(chip))
                            }
                            .padding(.top, 10)
                        }
                        .padding(14)
                        .background(Color(white: light ? 0.95 : 0.08))
                        .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: VStack(spacing: 0) {
                    row(false, true); row(false, false); row(true, false)
                }
                .environmentObject(Localization.shared))
                if let dir = info["frames"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        identityRecorder = MotionRecorder(window: parked, name: dir + "/identity", seconds: 6)
                    }
                }
            case "TaskLine":
                // A background task's line in each state, then the newest
                // saved plans as the conversation draws them (they unfold).
                let marks: [TaskProposal.State] = [.met, .met, .active, .pending, .diverged]
                let plan = marks.enumerated().map {
                    TaskProposal.Line(id: $0.offset + 1, text: "核实公司主体、注册信息与官网，查创始团队履历和招聘口碑", state: $0.element)
                }
                let saved = TaskProposals.shared.byThread.filter { !$0.value.lines.isEmpty }
                    .sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(2).map(\.key)
                let sheet = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 12) {
                        TaskLineHead(title: "Eazo 公司背景调查", plan: plan, running: true, ink: Tokens.ink)
                        TaskLineHead(title: "Eazo 公司背景调查，标题很长的时候要在这里截断而不是挤掉进度", plan: plan, running: true, ink: Tokens.ink)
                        TaskLineHead(title: "Eazo 公司背景调查", plan: plan, incomplete: true, ink: Tokens.ink)
                        TaskLineHead(title: "Eazo 公司背景调查", plan: plan, unfolded: true, ink: Tokens.ink)
                        TaskPlanList(lines: plan, ink: Tokens.ink).padding(.leading, 19)
                        ForEach(saved, id: \.self) { id in
                            TaskLinkLine(model: model, target: id, title: model.taskTitle(id), inBubble: true)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: light ? 0.95 : 0.12))
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: VStack(spacing: 0) { sheet(true); sheet(false) }
                    .environmentObject(Localization.shared))
            case "Capsule":
                // The menu bar capsule on a light and a dark bar: a short line
                // and one that runs, with the picture and with the eyes.
                let sheet = NSView(frame: NSRect(origin: .zero, size: size))
                let picture = BotAvatar.shared.image.map(MenuBarController.pictureIcon)
                for (row, light) in [true, false].enumerated() {
                    let bar = NSView(frame: NSRect(x: 0, y: CGFloat(row) * 80, width: size.width, height: 80))
                    bar.wantsLayer = true
                    bar.layer?.backgroundColor = NSColor(white: light ? 0.92 : 0.1, alpha: 1).cgColor
                    bar.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                    sheet.addSubview(bar)
                    var x: CGFloat = 20
                    for (line, icon) in [("正在搜索网页", picture), ("正在查找从上海到东京的航班和酒店价格", picture),
                                         ("Searching the web", MenuBarController.statusIcon(.face))] {
                        let half: CGFloat = icon?.isTemplate == true ? 13 : 11
                        let text = min(MenuBarCapsuleView.width(of: line), MenuBarCapsuleView.maxTextWidth)
                        let view = MenuBarCapsuleView(frame: NSRect(
                            x: x, y: 27, width: MenuBarCapsuleView.length(textWidth: text, iconInset: 13, iconHalf: half), height: 26))
                        view.iconHalf = half
                        view.targetLength = view.frame.width
                        view.icon = icon ?? MenuBarController.statusIcon(.mark)
                        view.show(line)
                        bar.addSubview(view)
                        x += view.frame.width + 16
                    }
                }
                parked.contentView = sheet
            case "CardFold":
                // The card's flight out of the menu bar and back, over a
                // stand-in menu bar. `frames=<dir>` saves held poses and the
                // motion itself; `icon=eyes` flies out of the drawn eyes.
                let sheet = CardFoldSheet(eyes: info["icon"] == "eyes")
                parked.contentView = NSView()
                parked.backgroundColor = NSColor(white: info["look"] == "light" ? 0.85 : 0.25, alpha: 1)
                sheet.stand(over: parked)
                foldSheet = sheet
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let dir = info["frames"] else { return }
                    if info["part"] == "capsule" { sheet.playCapsule(in: parked, frames: dir) } else if info["part"] == "launch" { sheet.playLaunch(in: parked, frames: dir) } else { sheet.play(in: parked, frames: dir) }
                }
            case "WaitDots":
                // An answer on its way: with a tool's line, and before any word.
                let sheet = { (light: Bool) in
                    VStack(alignment: .leading, spacing: 14) {
                        AssistantTurnView(text: "", streaming: true, activity: L("agent.activity.search"), orbState: .searching)
                        ThinkingDots()
                    }
                    .environment(\.chatBubbleGlass, true)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: light ? 0.95 : 0.12))
                    .environment(\.colorScheme, light ? .light : .dark)
                }
                parked.contentView = NSHostingView(rootView: VStack(spacing: 0) { sheet(true); sheet(false) }
                    .environmentObject(Localization.shared))
            case "Conversation":
                // The Notchi window's conversation.
                parked.contentView = StandaloneWindowStyle.content(
                    WorkspaceRootView(model: model, sidePage: model.sidePage)
                        .environmentObject(Localization.shared)
                        .notchTooltipClipBox(), sizing: [])
            case "BotName":
                // The name at rest, under the pointer and as a field: same place, same width.
                parked.contentView = NSHostingView(rootView: VStack(spacing: 30) {
                    HStack(spacing: 20) {
                        BotFace(side: 76, choose: {})
                        BotFace(side: 76, choose: {}, hovering: true)
                    }
                    BotNameEditor(size: Tokens.TypeSize.reading)
                    BotNameEditor(size: Tokens.TypeSize.reading, hovering: true)
                    BotNameEditor(size: Tokens.TypeSize.reading, editing: true, draft: BotName.current)
                    BotNameEditor(size: Tokens.TypeSize.reading, editing: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: info["look"] == "light" ? 0.97 : 0.12))
                .environmentObject(Localization.shared))
            case "TokenBreakdown":
                parked.contentView = NSHostingView(rootView: LiquidGlassPopupChrome(cornerRadius: 22) {
                    TokenBreakdown(usage: RequestAudit.shared.proactiveUsageSummary())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                }
                .padding(30)
                .background(Color(white: info["look"] == "light" ? 0.95 : 0.12))
                .environmentObject(Localization.shared))
            case "History":
                // `look=` draws it in that look, not the app's; `text=` is typed in the search field.
                let search = HistoryArchiveSearch()
                search.query = info["text"] ?? ""
                parked.contentView = info["look"] == nil
                    ? WorkspacePageContent.history(model: model, search: search)
                    : WorkspacePageContent.host(HistoryArchiveView(model: model, search: search))
            case "Window":
                // The window with Settings over the conversation.
                model.settingsSection = "Model"
                let content = StandaloneWindowStyle.content(
                    WorkspaceRootView(model: model, sidePage: model.sidePage)
                        .environmentObject(Localization.shared), sizing: [])
                let layer = WorkspacePageLayer(frame: content.bounds)
                layer.autoresizingMask = [.width, .height]
                content.addSubview(layer)
                parked.contentView = content
                layer.show(WorkspacePageContent.settings(model: model), animated: false)
            default:
                parked.contentView = WorkspacePageContent.settings(model: model)
            }
            parked.orderFrontRegardless()
            parked.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window = parked
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard let window else { return }
            // Whether a click on the title row's left end reaches the page.
            let hit = window.contentView?.superview?.hitTest(NSPoint(x: 235, y: window.frame.height - 48))
            try? "\(window.windowNumber) \(window.frame) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil")\n"
                .write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

@MainActor
enum FirstShowBench {
    /// The Notchi window built unseen, as at launch, then put up far off
    /// screen: how many bubbles in view have no glass at each point. `at once`
    /// goes up in the turn it is built in, `later` after its idle steps.
    static func run(model: NotchModel, out: String) {
        guard let screen = NSScreen.screens.first else { return }
        func make() -> NSWindow {
            let window = OffscreenSettingsShot.ParkedWindow(
                contentRect: NSRect(x: -20000, y: screen.frame.maxY + 20000, width: 1080, height: 760),
                styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            window.contentView = StandaloneWindowStyle.content(
                WorkspaceRootView(model: model, sidePage: model.sidePage).environmentObject(Localization.shared), sizing: [])
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        func glass(_ window: NSWindow) -> String {
            var all = 0, bare = 0
            func walk(_ view: NSView) {
                // `visibleRect` is not cut to the scroll view here: it counted
                // rows several screens away.
                if let view = view as? StaticGlassSnapshot.LayerView, let clip = view.enclosingScrollView?.contentView,
                   view.convert(view.bounds, to: clip).intersects(clip.bounds) {
                    all += 1
                    if !view.showsPicture { bare += 1 }
                }
                view.subviews.forEach(walk)
            }
            window.contentView.map(walk)
            return "\(bare)/\(all)"
        }
        func show(_ window: NSWindow) -> String {
            let start = CACurrentMediaTime()
            ChatMemory.shared.willShow(window)
            window.orderFrontRegardless()
            window.displayIfNeeded()
            return String(format: "%@ in %.0f ms", glass(window), (CACurrentMediaTime() - start) * 1000)
        }
        let first = make()
        var line = "mode=firstshow bare/all built=\(glass(first))"
        line += " at-once=\(show(first))"
        first.orderOut(nil)
        first.contentView = nil
        let second = make()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            line += " idle=\(glass(second)) later=\(show(second))\n"
            second.orderOut(nil)
            second.contentView = nil
            try? line.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

/// The Notchi window growing out of the menu bar card (`WindowGenie`), far off
/// every screen: the window's and the card's own views, bent by the window
/// server at full speed, with the main thread held for `rest` seconds (default
/// 0.3) as a real open holds it. Pictures of both together go to `frames`.
/// `FRAMES=<dir> SPAN=<card height> WIDTH=<window width> scripts/scroll-bench.sh grow`.
@MainActor
enum WindowGrowBench {
    private typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static var held: WindowGenie?

    private final class Shots: @unchecked Sendable {
        let lock = NSLock()
        /// Each picture's windows, back to front, with their places in the room.
        var images: [(Int, [(CGImage, CGRect)])] = []
        var over = false
    }

    static func run(model: NotchModel, info: [String: String], out: String) {
        func report(_ line: String) { try? "mode=grow \(line)\n".write(toFile: out, atomically: true, encoding: .utf8) }
        guard held == nil, let dir = info["frames"], let screen = NSScreen.screens.first,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            report("error=no-frames-dir"); return
        }
        let create = unsafeBitCast(symbol, to: Create.self)
        let top = screen.frame.maxY
        // A 1512 x 982 screen of its own, far away. Rects in it are y down.
        let room = CGRect(x: -20000, y: -20000, width: 1512, height: 982)
        func appKit(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height) }
        let width = Double(info["width"] ?? "") ?? 1080, tall = Double(info["span"] ?? "") ?? 420
        let frame = CGRect(x: room.midX - width / 2, y: room.minY + 90, width: width, height: 760)
        let look = info["set"].map { NSAppearance(named: $0 == "light" ? .aqua : .darkAqua) } ?? NSApp.effectiveAppearance

        func park(_ rect: CGRect, _ style: NSWindow.StyleMask) -> NSWindow {
            let window = OffscreenSettingsShot.ParkedWindow(contentRect: appKit(rect), styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            window.appearance = look
            return window
        }
        let window = park(frame, [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        StandaloneWindowStyle.apply(to: window, toolbar: "NotchiGrowBenchToolbar")
        window.appearance = look
        window.contentView = StandaloneWindowStyle.content(
            WorkspaceRootView(model: model, sidePage: model.sidePage).environmentObject(Localization.shared), sizing: [])
        let body = CGRect(x: room.maxX - 340, y: room.minY + 36, width: MenuBarChat.cardComposerWidth, height: tall)
        let content = WorkspaceWindowController.benchConversation(model: model, size: NSSize(
            width: NotchMetrics.chatWidth + WorkspaceMetrics.columnMargin * 2, height: WorkspaceMetrics.titlebarHeight + tall))
        let card = park(CGRect(origin: body.origin, size: content.size), [.borderless])
        card.isOpaque = false
        card.backgroundColor = .clear
        card.level = .statusBar
        card.contentView = NSHostingView(rootView: content.view.environmentObject(Localization.shared).notchTooltipClipBox())
        for (w, r) in [(window, frame), (card, CGRect(origin: body.origin, size: content.size))] {
            w.orderFrontRegardless()
            w.setFrame(appKit(r), display: true)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            func bottle(_ w: NSWindow, _ body: CGRect) -> WindowGenie.Bottle {
                .init(number: CGWindowID(w.windowNumber),
                      frame: CGRect(x: w.frame.minX, y: top - w.frame.maxY, width: w.frame.width, height: w.frame.height), body: body)
            }
            let part = WorkspaceWindowController.conversationFrame(in: window, page: false)
            let shots = Shots()
            window.alphaValue = 0
            guard let genie = WindowGenie(card: bottle(card, body),
                                          window: bottle(window, CGRect(x: part.minX, y: frame.minY, width: part.width, height: frame.height)),
                                          origin: body, onCardGone: { card.orderOut(nil) },
                                          onEnd: {
                                              window.alphaValue = 1
                                              DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                                  shots.lock.withLock { shots.over = true }
                                                  held = nil
                                                  save(shots, room.size, to: dir)
                                                  report("frames=\(shots.images.count) window=\(window.frame == appKit(frame)) alpha=\(window.alphaValue)")
                                                  window.orderOut(nil)
                                                  card.orderOut(nil)
                                                  window.contentView = nil
                                                  card.contentView = nil
                                              }
                                          }) else { report("error=no-window-server"); return }
            held = genie
            let veil = WorkspaceWindowController.layVeil(in: window)
            window.displayIfNeeded()
            let ids = [window, card].map { CGWindowID($0.windowNumber) }
            let start = CACurrentMediaTime()
            let thread = Thread {
                while !shots.lock.withLock({ shots.over }) {
                    let at = Int((CACurrentMediaTime() - start) * 1000)
                    // The window server's own drawing of each, opacity included.
                    // A capture of the area itself is empty off the screens.
                    let layers: [(CGImage, CGRect)] = ids.compactMap { id in
                        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
                              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                              let rect = CGRect(dictionaryRepresentation: bounds),
                              let image = create(.null, 1 << 3, id, 1 | 1 << 4)?.takeRetainedValue(), image.width > 1 else { return nil }
                        return (image, rect.offsetBy(dx: -room.minX, dy: -room.minY))
                    }
                    shots.lock.withLock { shots.images.append((at, layers)) }
                    usleep(4000)
                }
            }
            thread.start()
            genie.begin(on: screen)
            Thread.sleep(forTimeInterval: Double(info["rest"] ?? "") ?? 0.3)
            WorkspaceWindowController.fadeInContent(window, veil: veil)
            genie.windowReady()
        }
    }

    private static func save(_ shots: Shots, _ size: CGSize, to dir: String) {
        for (ms, layers) in shots.images {
            guard let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            c.setFillColor(CGColor(srgbRed: 0.47, green: 0.59, blue: 0.69, alpha: 1))
            c.fill(CGRect(origin: .zero, size: size))
            for (image, rect) in layers {
                c.draw(image, in: CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height))
            }
            guard let out = c.makeImage(), let png = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: URL(fileURLWithPath: dir + String(format: "/grow-%04d.png", ms)))
        }
    }
}

/// The main thread's CPU time while the model changes `rate` times a second
/// (default 20) and nothing of Notchi's is open: a round answered in the
/// background, a task's progress. `scripts/scroll-bench.sh changes`.
@MainActor
enum ModelChangesBench {
    static func run(model: NotchModel, info: [String: String], out: String) {
        let secs = Double(info["secs"] ?? "") ?? 8, rate = Double(info["churn"] ?? "") ?? 20
        guard !model.open, !model.workspaceShown else {
            try? "mode=changes error=panel-open\n".write(toFile: out, atomically: true, encoding: .utf8)
            return
        }
        BenchCount.counts = [:]
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), start = CACurrentMediaTime()
        var sent = 0
        let timer = Timer(timeInterval: 1 / rate, repeats: true) { timer in
            MainActor.assumeIsolated {
                if CACurrentMediaTime() - start < secs { sent += 1; model.objectWillChange.send(); return }
                timer.invalidate()
                let ms = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e6
                let counts = BenchCount.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                try? String(format: "mode=changes sent=%d cpu=%.0fms perChange=%.2fms share=%.1f%% ", sent, ms, ms / Double(max(sent, 1)), ms / secs / 10)
                    .appending(counts + "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// The island's own motion, timed off screen: a real `ContentView` in a parked
/// window opens, pulls into the main thread, folds back and closes through the
/// model's own calls, on a display key no screen has. Each phase reports the
/// main thread's turns: a turn longer than a frame is a frame that came late.
/// `scripts/scroll-bench.sh island`. Refuses to run while a panel is open, and
/// stops when the user opens one.
@MainActor
final class IslandMotionBench {
    private static var current: IslandMotionBench?

    static func run(model: NotchModel, info: [String: String], out: String) {
        guard current == nil else { return }
        guard !model.open else {
            try? "mode=island error=panel-open\n".write(toFile: out, atomically: true, encoding: .utf8)
            return
        }
        let bench = IslandMotionBench(model: model, info: info, out: out)
        current = bench
        bench.start()
    }

    private let model: NotchModel
    private let info: [String: String]
    private let out: String
    private var window: NSWindow?
    private var timer: Timer?
    private var observer: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval = 0
    private var phase = "rest"
    private var phaseStart: CFTimeInterval = 0
    private var turns: [String: [(at: Double, ms: Double)]] = [:]
    /// The time between two frames, and the main thread's CPU time a phase.
    /// A turn holds several frames while the thread never sleeps, so its
    /// length alone does not say how many came late.
    private var gaps: [String: [Double]] = [:]
    private var lastFrame: CFTimeInterval = 0
    private var cpu: [String: Double] = [:]
    private var cpuStart: UInt64?
    private var counts: [String: Int] = [:]
    private var spans: [String: [String: Double]] = [:]
    private var sampledCycle = -1
    private var timeline: [String] = []
    private var cycle = 0
    private var recorder: MotionRecorder?
    private var cycles: Int { Int(info["cycles"] ?? "") ?? 3 }
    /// The seconds after each step that count as its motion.
    private static let motion = 0.8

    private init(model: NotchModel, info: [String: String], out: String) {
        self.model = model
        self.info = info
        self.out = out
    }

    private var listsAtStart = 0
    /// The user is not in the app during a run, and the system then fires its
    /// timers some 60 ms late: the frames would be the system's, not ours.
    private var activity: NSObjectProtocol?
    /// The motions of one cycle, in order. `pages`: the menus and pages opened
    /// from the panel instead of the panel's own motions.
    private var phases: [String] {
        info["set"] == "thread" ? ["openThread", "closeThread"] : info["set"] == "pages"
            ? ["open", "menuOpen", "menuClose", "settings", "settingsBack", "pull", "sideOpen", "sideClose", "closeThread"]
            : ["open", "pull", "closeThread", "openThread", "fold", "close"]
    }

    /// Times every window's layout pass under the window's class and size, so a
    /// surface that is laid out along with the moving one shows.
    private static let timesWindows: Void = {
        let selector = #selector(NSWindow.layoutIfNeeded)
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias Layout = @convention(c) (NSWindow, Selector) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Layout.self)
        let timed: @convention(block) (NSWindow) -> Void = { window in
            guard current != nil else { return original(window, selector) }
            let t0 = CACurrentMediaTime()
            original(window, selector)
            let ms = (CACurrentMediaTime() - t0) * 1000
            if window === current?.window { current?.laidOut(at: t0) }
            BenchCount.add("window[\(type(of: window)) \(Int(window.frame.width))x\(Int(window.frame.height))]", ms)
        }
        method_setImplementation(method, imp_implementationWithBlock(timed))
    }()

    /// Passes over the moving window itself, the bench's and SwiftUI's own. While
    /// the thread never sleeps the bench's timer waits, and SwiftUI still draws.
    private var passes: [String: [Double]] = [:]
    private var lastPass: CFTimeInterval = 0
    fileprivate func laidOut(at t: CFTimeInterval) {
        guard phase != "rest", t - phaseStart < Self.motion, t - lastPass > 0.002 else { return }
        passes[phase, default: []].append((t - max(lastPass, phaseStart)) * 1000)
        lastPass = t
    }

    private func start() {
        _ = Self.timesWindows
        listsAtStart = MessageTable.Document.alive
        IslandMotionTrial.speed = Double(info["speed"] ?? "") ?? 1
        if info["nap"] != "1" {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "bench")
        }
        model.benchBegin()
        let width: CGFloat = 760, height = NotchMetrics.canvasHeight
        let window = OffscreenSettingsShot.ParkedWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        window.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: ContentView(model: model)
            .frame(width: width, height: height, alignment: .top)
            .environmentObject(Localization.shared)
            .environment(\.notchMetrics, NotchMetrics(canvasWidth: width, displayID: NotchModel.benchDisplay,
                                                      restHeight: 33, hasHardwareNotch: true,
                                                      hardwareNotchWidth: 185)))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        self.window = window
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting {
                    self.wokeAt = now
                } else if self.wokeAt > 0 {
                    // From the step itself when the turn began before it.
                    if self.phase != "rest", now - self.phaseStart < Self.motion {
                        self.turns[self.phase, default: []].append((self.wokeAt - self.phaseStart, (now - self.wokeAt) * 1000))
                        BenchCount.add("turn", (now - self.wokeAt) * 1000)
                    }
                    self.wokeAt = 0
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.step(0) }
    }

    private func render() {
        guard phase != "rest" else { return }
        let now = CACurrentMediaTime()
        guard now - phaseStart < Self.motion else {
            if let start = cpuStart {
                cpu[phase, default: 0] += Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
                cpuStart = nil
            }
            return
        }
        gaps[phase, default: []].append((now - max(lastFrame, phaseStart)) * 1000)
        lastFrame = now
        benchTime("layout") { window?.layoutIfNeeded() }
        benchTime("display") { window?.displayIfNeeded() }
        benchTime("commit") { CATransaction.flush() }
        // What the frames of the motion spent, by part.
        for (key, span) in BenchCount.spans {
            spans[phase, default: [:]][key, default: 0] += span.total
        }
        BenchCount.spans = [:]
    }

    private func enter(_ name: String) {
        phase = name
        BenchCount.spans = [:]
        phaseStart = CACurrentMediaTime()
        cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        BenchCount.counts = [:]
        if cycle == 1, let dir = info["frames"], let window {
            recorder = MotionRecorder(window: window, name: dir + "/island-\(name)", seconds: Self.motion)
        }
    }

    /// One cycle: open, pull into the thread, close from it, reopen on it,
    /// fold it back, close from the prompt.
    private func step(_ index: Int) {
        for (key, n) in BenchCount.counts { counts[phase + "." + key, default: 0] += n }
        // `log=<phase>`: what its last run did, in order.
        if info["log"] == phase, let log = BenchCount.log {
            timeline = log.map { String(format: "    %4.0f %5.0f ms %@", ($0.at - phaseStart) * 1000, $0.ms, $0.key) }
        }
        BenchCount.log = nil
        guard Self.current === self else { return }
        guard cycle < cycles else { finish(error: nil); return }
        // The user opened a panel of their own.
        if model.open, model.activeDisplay != NotchModel.benchDisplay { finish(error: "interrupted"); return }
        let name = phases[index]
        // `sample=<phase>`: a call graph of that phase alone, at `<out>.<n>.sample`.
        if info["sample"] == name, sampledCycle != cycle {
            sampledCycle = cycle
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            task.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "1", "1", "-mayDie", "-file", out + ".\(cycle).sample"]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.step(index) }
            return
        }
        enter(name)
        if info["log"] == name { BenchCount.log = [] }
        benchTime("step") { perform(name) }
        let next = (index + 1) % phases.count
        if next == 0 { cycle += 1 }
        // `set=thread`: each open finds the thread the last one left.
        let forgets = info["set"] != "thread"
        // Its first open is on the idle page, which pulls into the thread.
        let pulls = !forgets && cycle == 0 && name == "openThread"
        if pulls {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.model.animateThreadPullOpen() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (pulls ? 2.8 : 1.3)) { [weak self] in
            guard let self else { return }
            if next == 0, forgets { self.model.benchForgetPage() }
            self.step(next)
        }
    }

    private func perform(_ name: String) {
        switch name {
        case "open", "openThread": model.openPanel(on: NotchModel.benchDisplay)
        case "pull":
            // Without the thread the later phases time the idle page.
            if let block = model.benchPullBlock { finish(error: "no-pull(\(block))"); return }
            model.animateThreadPullOpen()
        case "fold": _ = model.benchCollapse()
        case "menuOpen": model.showAskModelPicker = true
        case "menuClose": model.showAskModelPicker = false
        case "settings": model.showSettings = true
        case "settingsBack": model.showSettings = false
        case "sideOpen": model.showRoutines = true
        case "sideClose": model.showRoutines = false
        default: model.beginClose()
        }
    }

    private func finish(error: String?) {
        phase = "rest"
        IslandMotionTrial.speed = 1
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        timer?.invalidate()
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        if model.open, model.activeDisplay == NotchModel.benchDisplay { model.fullClose() }
        model.benchEnd()
        var text = "mode=island cycles=\(cycle) lists=\(listsAtStart)->\(MessageTable.Document.alive)" + (error.map { " error=\($0)" } ?? "") + "\n"
        for name in phases {
            guard let all = turns[name], !all.isEmpty else { continue }
            let sorted = all.map(\.ms).sorted()
            func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            let per = Double(max(cycle, 1))
            text += name.padding(toLength: 12, withPad: " ", startingAt: 0) + String(
                format: " p50=%.1f p95=%.1f max=%.0f late>8ms=%.1f late>16ms=%.1f late>33ms=%.1f lost=%.0fms/run",
                pct(0.5), pct(0.95), sorted.last ?? 0,
                Double(sorted.filter { $0 > 8.3 }.count) / per, Double(sorted.filter { $0 > 16.7 }.count) / per,
                Double(sorted.filter { $0 > 33.3 }.count) / per,
                sorted.reduce(0) { $0 + max(0, $1 - 8.3) } / per)
            let frames = (gaps[name] ?? []).sorted()
            if !frames.isEmpty {
                text += String(format: " cpu=%.0fms frames=%.0f gapP95=%.0f gapMax=%.0f gaps>33ms=%.1f",
                               (cpu[name] ?? 0) / per, Double(frames.count) / per,
                               frames[min(frames.count - 1, Int(Double(frames.count) * 0.95))], frames.last ?? 0,
                               Double(frames.filter { $0 > 33.3 }.count) / per)
            }
            let drawn = (passes[name] ?? []).sorted()
            if !drawn.isEmpty {
                text += String(format: " passes=%.0f passP95=%.0f passMax=%.0f passes>20ms=%.1f", Double(drawn.count) / per,
                               drawn[min(drawn.count - 1, Int(Double(drawn.count) * 0.95))], drawn.last ?? 0,
                               Double(drawn.filter { $0 > 20 }.count) / per)
            }
            let slow = all.sorted { $0.ms > $1.ms }.prefix(6).map { String(format: "%.0f@%.0f", $0.ms, $0.at * 1000) }
            text += " slowest(ms@t)=" + slow.joined(separator: ",") + "\n"
            let parts = (spans[name] ?? [:]).sorted { $0.value > $1.value }.filter { $0.value / per > 1 }
            text += "    parts(ms/run) " + parts.map { String(format: "%@=%.0f", $0.key, $0.value / per) }.joined(separator: " ") + "\n"
        }
        text += counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + "\n"
        if !timeline.isEmpty { text += timeline.joined(separator: "\n") + "\n" }
        window?.contentView = nil
        window?.close()
        window = nil
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        Self.current = nil
    }
}
#endif

/// Times `body` for `scripts/scroll-bench.sh`; in a release build, just `body`.
@inline(__always)
func benchTime<T>(_ key: String, _ body: () -> T) -> T {
    #if DEBUG
    let t0 = CACurrentMediaTime()
    defer { BenchCount.add(key, (CACurrentMediaTime() - t0) * 1000) }
    #endif
    return body()
}
