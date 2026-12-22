#if DEBUG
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
                let bench = OffscreenScrollBench(model: model, info: info, out: out)
                current = bench
                bench.start()
            }
        }
    }

    private let model: NotchModel
    private let info: [String: String]
    private let out: String
    private var window: NSWindow?
    private var scroll: NSScrollView?
    private var timer: Timer?
    private var steps: [Double] = []
    private var started: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private var velocity: CGFloat = 0
    private var restUntil: CFTimeInterval = 0
    private var flickDirection: CGFloat = -1
    private var lastTick: CFTimeInterval = 0
    private var savedTableOff = false
    private var savedNativeOff = false
    private var savedTuckOff = false
    /// Each run-loop turn's work on the main thread, wake to sleep: what a
    /// step does later (a deferred update, an idle build) counts too.
    private var observer: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval = 0
    private var spans: [Double] = []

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
        let conversation = WorkspaceWindowController.benchConversation(model: model, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: conversation.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.effectiveAppearance
        window.contentView = NSHostingView(rootView:
            conversation.view
                .environmentObject(Localization.shared)
                .notchTooltipClipBox())
        self.window = window
        settle(rounds: 30) { [weak self] in self?.begin() }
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
                .notchTooltipClipBox(), sizing: .minSize)
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        self.window = window
        settle(rounds: 30) { [weak self] in self?.begin() }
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
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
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
        let t0 = CACurrentMediaTime()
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
        steps.append((CACurrentMediaTime() - t0) * 1000)
    }

    private func finish(error: String?) {
        timer?.invalidate()
        timer = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let elapsed = (CACurrentMediaTime() - started) * 1000
        if let scroll { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
        var line = "mode=\(info["mode"] ?? "steady") table=\(MenuBarChat.tableOff ? 0 : 1) native=\(MenuBarChat.nativeRowsOff ? 0 : 1) tuck=\(ComposerTuck.off ? 0 : 1)"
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
        }
        if sidebar { UserDefaults.standard.removePersistentDomain(forName: Self.sidebarSuite) } // internal-state: bench suite
        window?.contentView = nil
        window?.close()
        window = nil
        MenuBarChat.tableOff = savedTableOff
        MenuBarChat.nativeRowsOff = savedNativeOff
        ComposerTuck.off = savedTuckOff
        try? (line + "\n").write(toFile: out, atomically: true, encoding: .utf8)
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

/// A small thread of made-up messages in the real list, composer and chips,
/// for looking at the motion frame by frame: a send, a reaction, a delete.
/// `settings-shot-post post open=Motion frames=<dir> out=<file>`. No thread of the user's
/// is read or written.
@MainActor
private final class MotionSheet: ObservableObject {
    struct Row: Identifiable { let id = UUID(); let text: String; var reactions: [String] = [] }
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

    init(table: Bool, glass: ChatGlassStatic) { self.table = table; self.glass = glass }

    func send(_ text: String) {
        let row = Row(text: text)
        draft = ""
        MessageArrivalPacer.shared.recordExchange(
            questionID: row.id, answerID: nil, staggerAnswer: false,
            flyingUser: .init(id: row.id, text: text, isAgent: false, savedOnly: false))
        scroll.armArrivalPush()
        rows.append(row)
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
                             estimate: { _ in 44 }, native: { _ in nil },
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
            UserQuestionBubble(text: row.text)
            if !row.reactions.isEmpty { ReactionChips(turnID: row.id, reactions: row.reactions) }
        }
        .modifier(MessageFlightRow(turnID: row.id))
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
final class OffscreenSettingsShot {
    static let request = Notification.Name("notchi.debug.settingsshot")
    private static var window: NSWindow?

    /// A titled window AppKit does not pull back onto a screen.
    fileprivate final class ParkedWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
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
    private static func handle(_ info: [String: String], model: NotchModel) {
        if info["close"] != nil {
            window?.orderOut(nil)
            window?.contentView = nil
            window = nil
            if let savedSection { model.settingsSection = savedSection }
            savedSection = nil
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
            case "Motion":
                let sheet = MotionSheet(table: info["list"] != "swiftui", glass: info["list"] == "card" ? .card : .window)
                parked.contentView = NSHostingView(rootView: MotionSheetView(sheet: sheet).environmentObject(Localization.shared))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if let dir = info["frames"] { sheet.play(in: parked, frames: dir) }
                }
            case "CommandMenu", "CommandMenuOnWhite":
                // With nothing typed, the menu lists every row.
                parked.contentView = NSHostingView(rootView: SlashCommandMenu(model: model)
                    .menuCardBackground()
                    .padding(40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(white: page == "CommandMenu" ? 0.12 : 1))
                    .environmentObject(Localization.shared))
            case "History":
                parked.contentView = WorkspacePageContent.history(model: model, search: HistoryArchiveSearch())
            case "Window":
                // The window with Settings over the conversation.
                model.settingsSection = "Model"
                let content = StandaloneWindowStyle.content(
                    WorkspaceRootView(model: model, sidePage: model.sidePage)
                        .environmentObject(Localization.shared), sizing: .minSize)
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
#endif
