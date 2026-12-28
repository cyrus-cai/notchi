import AppKit
import ApplicationServices
import Carbon
import Darwin

/// A thin wrapper over Carbon's `RegisterEventHotKey` — a process-wide hot key
/// that fires even when the app isn't frontmost, with no Accessibility
/// permission required (unlike a CGEvent tap). Used for ⌘, → Settings, since
/// this accessory app has no menu bar to host the standard shortcut.
///
/// The handler is dispatched to the main actor. Hold a strong reference for as
/// long as the shortcut should stay live; deinit unregisters it.
final class HotKey {
    private var ref: EventHotKeyRef?

    // A unique id so the global Carbon dispatcher can route events to us.
    private static var nextID: UInt32 = 1
    private let id: UInt32
    /// id → what to run. Deliberately the *closure*, never the `HotKey` itself:
    /// a strong `[id: HotKey]` entry would keep every instance alive forever
    /// (nothing but `deinit` clears it, and `deinit` can't run while the table
    /// holds a reference), so `UnregisterEventHotKey` would never fire and a
    /// rebound chord would keep triggering its previous action for the whole
    /// session while the new one failed to register (`eventHotKeyExistsErr`).
    private static var actions: [UInt32: () -> Void] = [:]

    /// The process-wide Carbon dispatcher. Installed exactly once and never
    /// removed: Carbon refuses a duplicate (proc, target) install, so a
    /// per-instance handler would leave one arbitrary `HotKey` owning the only
    /// registration — and dropping *that* one would silently stop dispatching
    /// events for every other hot key still registered.
    private static var dispatcher: EventHandlerRef? = {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hkID = EventHotKeyID()
            GetEventParameter(event,
                              EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID),
                              nil,
                              MemoryLayout<EventHotKeyID>.size,
                              nil,
                              &hkID)
            if let action = HotKey.actions[hkID.id] {
                DispatchQueue.main.async { action() }
            }
            return noErr
        }, 1, &eventType, nil, &ref)
        return ref
    }()

    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.id = HotKey.nextID
        HotKey.nextID += 1
        _ = HotKey.dispatcher

        let signature: OSType = 0x4E4F5443 // 'NOTC'
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(keyCode,
                                         modifiers,
                                         hotKeyID,
                                         GetApplicationEventTarget(),
                                         0,
                                         &ref)
        guard status == noErr else { return nil }
        HotKey.actions[id] = action
    }

    /// Probe whether Carbon can claim a global chord (including conflicts with
    /// macOS and other apps). The temporary registration is released as soon as
    /// this function returns.
    static func isAvailable(keyCode: UInt32, modifiers: UInt32) -> Bool {
        let probe = HotKey(keyCode: keyCode, modifiers: modifiers, action: {})
        return probe != nil
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.actions[id] = nil
    }
}

/// Whether the Shortcuts pane is currently listening for a chord.
///
/// Recording reads keys through a *local* `NSEvent` monitor, which is the last
/// link in the chain: a Carbon hot key swallows its chord system-wide before any
/// app ever sees a key event, and an earlier-installed local monitor that
/// consumes an event hides it from every monitor behind it. Without this flag the
/// recorder simply never observes the chords Notch itself owns — pressing one
/// fires the old shortcut instead of being recorded, which reads as "this key
/// can't be set".
///
/// While recording: `AppDelegate` drops every global registration, and the
/// in-app key handlers stand down so the recorder sees the raw key event.
enum ShortcutRecording {
    private(set) static var isActive = false

    static func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        NotificationCenter.default.post(name: .shortcutRecordingChanged, object: nil)
    }
}

/// Which physical key of a modifier pair a modifier trigger listens to.
enum ModifierSide: Int {
    case either = 0
    case left = 1
    case right = 2
    /// Both left and right physical keys pressed together (e.g. Left ⌥ + Right ⌥).
    case both = 3

    /// (this side's bits, the other side's bits) in `NSEvent.modifierFlags`.
    /// For `.both`, returns `(leftBits, rightBits)`.
    func deviceMasks(forCarbon carbon: UInt32) -> (UInt, UInt) {
        let pair: (left: UInt, right: UInt)
        switch carbon {
        case UInt32(cmdKey):     pair = (0x08, 0x10)
        case UInt32(optionKey):  pair = (0x20, 0x40)
        case UInt32(controlKey): pair = (0x01, 0x2000)
        case UInt32(shiftKey):   pair = (0x02, 0x04)
        default:                 return (0, 0)
        }
        switch self {
        case .either: return (0, 0)
        case .left:   return (pair.left, pair.right)
        case .right:  return (pair.right, pair.left)
        case .both:   return (pair.left, pair.right)
        }
    }
}

/// Fires `action` when the user double-taps a *bare* modifier key (e.g. ⌥⌥),
/// the way Raycast/CleanShot summon on a double-tapped ⌘. Carbon's
/// `RegisterEventHotKey` can't represent a lone modifier, so this watches
/// `flagsChanged` through a global+local `NSEvent` monitor. It also observes
/// `keyDown` so a chord such as ⌘C invalidates the candidate tap instead of
/// masquerading as a bare ⌘ press.
///
/// A "tap" is the target modifier going down and back up with no *other*
/// modifier held at any point; two taps inside `window` seconds fire the action.
/// Hold a strong reference for as long as it should stay live; deinit removes
/// the monitors.
final class DoubleTapModifierMonitor {
    private let flag: NSEvent.ModifierFlags
    private let action: () -> Void
    private let window: TimeInterval
    private var globalMonitor: Any?
    private var localMonitor: Any?

    /// Timestamp of the last completed tap (a down→up of the lone modifier),
    /// taken from the event's own `timestamp` so it's immune to dispatch jitter.
    private var lastTapTime: TimeInterval?
    /// Whether the target modifier is currently the only one held — set on the
    /// down edge, so the matching up edge knows the tap was "clean".
    private var pendingTap = false

    /// - Parameters:
    ///   - carbonModifier: the modifier to watch, as a Carbon mask (`optionKey`…).
    ///   - window: max seconds between the two taps (default 0.30 — Raycast-ish).
    /// Device-dependent flag bits (IOKit `NX_DEVICE*KEYMASK`) for the side this
    /// monitor requires, and for the opposite side. Both zero ⇒ either key.
    private let sideMask: UInt
    private let otherSideMask: UInt

    init(carbonModifier: UInt32, side: ModifierSide = .either,
         window: TimeInterval = 0.30, action: @escaping () -> Void) {
        self.flag = DoubleTapModifierMonitor.cocoaFlag(forCarbon: carbonModifier)
        (self.sideMask, self.otherSideMask) = side.deviceMasks(forCarbon: carbonModifier)
        self.action = action
        self.window = window

        // Global monitor: catches taps while another app is frontmost. Local
        // monitor: catches them while our own (settings) window has focus —
        // global monitors don't see events delivered to our process.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.flagsChanged, .keyDown]
        ) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown]
        ) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    deinit {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
    }

    /// The four modifiers a double-tap cares about. Caps-lock and fn are
    /// deliberately excluded — otherwise an engaged Caps Lock would sit in every
    /// flag set and the "only the target is held" test could never be true.
    private static let watched: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    private func handle(_ event: NSEvent) {
        // A double-tap must consist of two *bare* modifier taps. Any ordinary key
        // between or during them dirties the whole sequence. In particular this
        // prevents habitual repeated ⌘C presses from firing the action.
        if event.type == .keyDown {
            pendingTap = false
            lastTapTime = nil
            return
        }

        // An unmappable modifier (empty `flag`) can never be the sole one held, so
        // bail — otherwise `active == flag` would match every plain key-up.
        guard !flag.isEmpty else { return }

        let active = event.modifierFlags.intersection(DoubleTapModifierMonitor.watched)
        let onlyTargetHeld = active == flag

        if onlyTargetHeld {
            // A side-specific trigger ignores the other key of the pair (and
            // both held together).
            if sideMask != 0 {
                let raw = UInt(event.modifierFlags.rawValue)
                guard raw & sideMask != 0, raw & otherSideMask == 0 else {
                    pendingTap = false
                    lastTapTime = nil
                    return
                }
            }
            // Down edge: the target modifier just became the sole one held.
            pendingTap = true
            return
        }

        // Any other held modifier dirties both the pending press and the previous
        // completed tap, even if it joined before the target did.
        guard active.isEmpty else {
            pendingTap = false
            lastTapTime = nil
            return
        }

        // Empty flags are the release edge that can complete a clean tap.
        guard pendingTap else { return }
        pendingTap = false

        let now = event.timestamp
        if let last = lastTapTime, now - last <= window {
            lastTapTime = nil
            action()
        } else {
            lastTapTime = now
        }
    }

    /// Map a Carbon modifier mask to the Cocoa flag `NSEvent` reports. Only the
    /// four real modifiers can be double-tapped; anything else yields an empty
    /// set (never matches), which is the safe no-op.
    private static func cocoaFlag(forCarbon carbon: UInt32) -> NSEvent.ModifierFlags {
        switch carbon {
        case UInt32(cmdKey):     return .command
        case UInt32(optionKey):  return .option
        case UInt32(controlKey): return .control
        case UInt32(shiftKey):   return .shift
        default:                 return []
        }
    }
}

/// Fires `action` once when BOTH physical keys of a modifier pair (e.g. Left ⌥
/// + Right ⌥) are pressed simultaneously with no other modifiers or keys held.
/// Re-arms as soon as either side is released (and all dirtied keys clear).
final class BothSidesModifierMonitor {
    private let flag: NSEvent.ModifierFlags
    private let leftMask: UInt
    private let rightMask: UInt
    private let action: () -> Void
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var firedOrDirty = false

    private static let watched: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(carbonModifier: UInt32, action: @escaping () -> Void) {
        switch carbonModifier {
        case UInt32(cmdKey):     self.flag = .command
        case UInt32(optionKey):  self.flag = .option
        case UInt32(controlKey): self.flag = .control
        case UInt32(shiftKey):   self.flag = .shift
        default:                 self.flag = []
        }
        (self.leftMask, self.rightMask) = ModifierSide.both.deviceMasks(forCarbon: carbonModifier)
        self.action = action

        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.flagsChanged, .keyDown]
        ) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.flagsChanged, .keyDown]
        ) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    deinit {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown {
            // A key typed with no modifier held is not part of a chord. Marking
            // it dirty would stick until the next modifier release, so the first
            // Left + Right press after typing was swallowed.
            if !event.modifierFlags.intersection(Self.watched).isEmpty {
                firedOrDirty = true
            }
            return
        }
        guard !flag.isEmpty, leftMask != 0, rightMask != 0 else { return }

        let active = event.modifierFlags.intersection(Self.watched)
        if active.isEmpty {
            firedOrDirty = false
            return
        }
        guard active == flag else {
            firedOrDirty = true
            return
        }

        let raw = UInt(event.modifierFlags.rawValue)
        let bothHeld = (raw & leftMask != 0) && (raw & rightMask != 0)
        if bothHeld {
            guard !firedOrDirty else { return }
            firedOrDirty = true
            action()
        } else if firedOrDirty {
            // Wait until both keys are released (`active.isEmpty`) before re-arming.
        }
    }
}

/// Gates the Force Touch path so it can be parked without discarding its
/// implementation or the user's saved pressure preference.
enum ForceClickFeature {
    static let isEnabled = true
}

/// Observes a Force Touch trackpad globally and fires once when a click continues
/// into the second pressure rung. AppKit's `.pressure` stream is window-local —
/// its global event monitor silently receives nothing — so the raw pressure comes
/// from macOS's private MultitouchSupport framework. Ordinary mouse-down/up events
/// still delimit the gesture and remain owned by the app under the pointer.
final class ForceClickMonitor {
    private let action: () -> Void
    /// How far the press has come, 0…1, where 1 is the pressure that fires. Fed
    /// live so the UI can show the gesture building instead of only its result
    /// (`ForceClickHerald`); `nil` progress means the press is over.
    private let progress: (Double?) -> Void
    private var pressureSource: RawTrackpadPressureSource?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var mouseIsDown = false {
        didSet { updateForwarding() }
    }
    /// The newest contact-frame pressure, read from the source on demand. The
    /// source records every frame on its own thread and only hops to the main
    /// thread while a press is being tracked on pressure — see `forwarding`.
    private var latestPressure: Float { pressureSource?.snapshot.pressure ?? 0 }
    private var clickPressure: Float?
    private var peakPressure: Float = 0
    private var firedForCurrentPress = false
    /// Observer for the wake notification that re-arms the pressure client.
    private var wakeObserver: NSObjectProtocol?
    /// When the last raw contact frame arrived, and when the client was last
    /// rebuilt. The MultitouchSupport registration does not survive a sleep/wake
    /// cycle (or the trackpad re-enumerating): the callback simply stops being
    /// called, with no error and no way to notice from the inside. Both re-arm
    /// paths below key off these.
    private var lastFrameAt: Date? { pressureSource?.snapshot.lastFrameAt }
    private var lastRearmAt = Date.distantPast
    /// Where the current press went down, and whether it has since travelled far
    /// enough to be a drag rather than a click held in place.
    private var pressOrigin: NSPoint?
    private var pressMoved = false
    /// Where the pointer was at the last sample, how far it has travelled along
    /// its actual path since the press went down, and when it last moved by more
    /// than hand tremor. Straight-line distance from the origin alone misses a
    /// drag that curves back near where it started, and says nothing about
    /// whether the hand is moving *right now* — which is the question that
    /// separates a force click from someone leaning into a drag.
    private var lastPointerPoint: NSPoint?
    private var pressTravel: CGFloat = 0
    private var lastMovedAt = Date.distantPast
    /// The press has met the pressure bar and is serving out `fireHold`: where
    /// the pointer was when it qualified, and when. Any movement before the hold
    /// is up means this was the start of a drag, and the press is disarmed
    /// instead of fired.
    private var pendingFireAt: Date?
    private var pendingFirePoint: NSPoint?
    /// The press started on one of Notchi's own windows, so it is not a gesture
    /// on someone else's text — see `pressIsOnOwnWindow`.
    private var pressOnOwnWindow = false
    /// The hold clock: when the button went down, and the timer that watches
    /// it. Pressure says nothing during a hold, so the press needs a heartbeat
    /// of its own to notice the hold completing and to keep sampling the
    /// pointer.
    private var holdStartedAt: Date?
    private var holdTimer: Timer?

    /// How often the hold is sampled. The hold lasts at most about half a
    /// second (`holdDuration`) and the only thing being watched is whether the
    /// pointer moved, so this only has to be fine enough that a flick away is
    /// caught before the hold completes.
    private static let holdTick: TimeInterval = 1.0 / 30

    /// How long a click may find the pressure stream silent before the client is
    /// treated as dead. A click means fingers are on the pad, so frames should be
    /// arriving at ~125Hz; a second of silence at that moment is not a still hand.
    private static let staleFrameWindow: TimeInterval = 1
    /// Floor between rebuilds, so clicking with an external mouse (no contact
    /// frames, ever) doesn't rebuild the client on every click.
    private static let rearmCooldown: TimeInterval = 10
    /// How far the pointer may travel before the press stops being a candidate
    /// for the gesture. A drag keeps the finger down on the pad and the hand
    /// naturally leans into it, so without this every window drag crosses the
    /// firing pressure somewhere across the screen and gets the shortcut fired
    /// out from under it — the window is dropped and a composer opens instead.
    /// macOS's own force click draws the same line: once the press starts moving
    /// what is under it, it is a drag and nothing else.
    private static let dragSlop: CGFloat = 6
    /// How far the pointer may shift between two samples and still count as a
    /// hand held in place. Below this the step is tremor: it neither adds to the
    /// travelled path nor restarts the settle timer, so a long firm press can't
    /// disarm itself by accumulating noise.
    private static let stillSlop: CGFloat = 1.5
    /// How far the pointer may drift from where the press went down, in total,
    /// and still be a hold. `stillSlop` throws away tremor sample by sample, so
    /// a hand creeping below it forever would never be caught by the step test
    /// alone; this is the straight-line backstop. Deliberately tiny — a hold
    /// that has wandered even a couple of points was going somewhere.
    private static let holdDriftSlop: CGFloat = 2
    /// How long the pointer must be still before pressure counts again. Pressing
    /// harder while the pointer is on its way somewhere is how a drag feels — the
    /// hand leans in to keep hold — so pressure only builds toward the gesture
    /// once the pointer has actually settled.
    private static let settleWindow: TimeInterval = 0.12
    /// How long the pointer must stay put *after* the pressure threshold is met
    /// before the gesture actually fires. Reaching the threshold says the finger
    /// pressed hard; only the next instant says whether it pressed hard to look
    /// at something or to pick something up. A drag that starts with a firm press
    /// — grabbing a window, a file, a text selection — crosses the threshold
    /// before the pointer has moved at all, so a threshold test alone can never
    /// tell the two apart. This window is what tells them apart, and it is short
    /// enough to stay invisible in a press that really is a press.
    private static let fireHold: TimeInterval = 0.11

    init(progress: @escaping (Double?) -> Void = { _ in },
         action: @escaping () -> Void) {
        self.action = action
        self.progress = progress

        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp,
                                                  .leftMouseDragged]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) {
            [weak self] event in
            self?.handleMouse(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseEvents) {
            [weak self] event in
            self?.handleMouse(event)
            return event
        }
        openPressureSource()
#if DEBUG
        if pressureSource == nil {
            NSLog("[ForceClick] raw trackpad pressure source unavailable")
        }
#endif
        // Waking is where the registration dies. Rebuilding it here is what keeps
        // the gesture alive past the first sleep of a session — without it the
        // monitor is only ever as good as the app's uptime, and the failure is
        // invisible: pressing simply stops doing anything.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.rearmPressureSource()
        }
    }

    deinit {
        holdTimer?.invalidate()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// (Re)open the raw contact-frame client. The private framework hands out one
    /// registration per device and a dead one never revives, so recovery is always
    /// a fresh source — dropping the old one first, since it still owns the
    /// device's single callback slot until it deinits.
    private func openPressureSource() {
        pressureSource = nil
        pressureSource = RawTrackpadPressureSource { [weak self] pressure, hasTouches in
            self?.handlePressure(pressure, hasTouches: hasTouches)
        }
        lastRearmAt = Date()
        updateForwarding()
    }

    /// Frames reach `handlePressure` only while a button is down and the level
    /// reads pressure. The rest of the time the stream runs at ~125Hz whenever a
    /// finger is on the pad, in any app, and every frame would wake the main
    /// thread for nothing.
    private func updateForwarding() {
        pressureSource?.setForwarding(mouseIsDown && ForceClickPressure.current.usesPressure)
    }

    /// Rebuild the client unless one was just built — see `rearmCooldown`.
    private func rearmPressureSource() {
        guard Date().timeIntervalSince(lastRearmAt) > Self.rearmCooldown else { return }
        openPressureSource()
    }

    private func handleMouse(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            // The wake notification covers the common death, but not every one:
            // the client also goes quiet when the trackpad re-enumerates, and a
            // missed notification would park the gesture for the rest of the
            // session. A click with nothing on the pressure stream is that state,
            // observed from the one moment it matters.
            if let lastFrameAt,
               Date().timeIntervalSince(lastFrameAt) > Self.staleFrameWindow {
                rearmPressureSource()
            }
            mouseIsDown = true
            firedForCurrentPress = false
            // Screen coordinates on purpose: the global monitor reports another
            // app's window, and this only ever asks how far the pointer went.
            pressOrigin = NSEvent.mouseLocation
            pressMoved = false
            lastPointerPoint = pressOrigin
            pressTravel = 0
            lastMovedAt = .distantPast
            pendingFireAt = nil
            pendingFirePoint = nil
            // A local event already carries our own window — skip the synchronous
            // WindowServer hit-test IPC (`windowNumber(at:)`) on every click on
            // Notchi's status item or panel.
            pressOnOwnWindow = event.window != nil || Self.pressIsOnOwnWindow()
            peakPressure = latestPressure
            // The raw frame normally arrives just before mouse-down. If it races
            // behind, the first pressure frame below becomes the baseline instead.
            clickPressure = latestPressure > 1 ? latestPressure : nil
            if ForceClickPressure.current.isEnabled, !pressOnOwnWindow { beginHold() }
        case .leftMouseDragged:
            // The press is moving something. Disarm it for good — a hold is a
            // hand that stayed put, so any movement at all ends it, not only
            // travel far enough to call the press a drag.
            guard mouseIsDown, !pressMoved else { break }
            guard noteMotion() != .still || driftedFromOrigin() else { break }
            pressMoved = true
            endHold()
            progress(nil)
        case .leftMouseUp:
            // Letting go inside the hold window settles it the other way: the
            // press ended where it started, so it was a press. Fire now rather
            // than swallow it — the pressure stream stops being consulted the
            // moment the button is up.
            if pendingFireAt != nil, !pressMoved, noteMotion() != .drag {
                fire()
            }
#if DEBUG
            NSLog("[ForceClick] baseline=%.1f peak=%.1f travel=%.1f fired=%@%@",
                  clickPressure ?? 0, peakPressure, pressTravel,
                  firedForCurrentPress ? "yes" : "no",
                  pressMoved ? " (drag)" : "")
#endif
            resetPress()
        default:
            break
        }
    }

    private func handlePressure(_ pressure: Float, hasTouches: Bool) {
        // Liveness and the latest pressure are recorded by the source itself.
        guard ForceClickPressure.current.usesPressure else { return }
        peakPressure = max(peakPressure, pressure)
        guard hasTouches else {
            if !mouseIsDown { resetPress() }
            return
        }
        guard mouseIsDown, !firedForCurrentPress, !pressMoved, !pressOnOwnWindow
        else { return }
        // The dragged event above is the fast signal, but not a reliable one:
        // a window drag (`performDrag(with:)`, or AppKit's own
        // `isMovableByWindowBackground` tracking) pulls events straight off the
        // queue, so the local monitor is never called for the whole ride. The
        // pressure stream is not on that loop — it keeps arriving at ~125Hz —
        // so the same question is asked here against the live pointer, which is
        // what actually disarms a drag of one of our own windows.
        let motion = noteMotion()
        // A press already waiting out its hold answers only one question: did the
        // pointer move? Any movement at all — not just enough to clear the drag
        // slop — means the hand was on its way somewhere, so the press is a drag
        // and stays disarmed for the rest of it.
        if let pendingFireAt, let pendingFirePoint {
            let now = NSEvent.mouseLocation
            let drift = hypot(now.x - pendingFirePoint.x, now.y - pendingFirePoint.y)
            if motion == .drag || drift > Self.stillSlop {
                pressMoved = true
                self.pendingFireAt = nil
                self.pendingFirePoint = nil
                progress(nil)
                return
            }
            if Date().timeIntervalSince(pendingFireAt) >= Self.fireHold { fire() }
            return
        }
        switch motion {
        case .drag:
            pressMoved = true
            progress(nil)
            return
        case .moving:
            // Still going somewhere. Don't let this frame count, and drop the
            // baseline so the pressure being held to keep hold of whatever is
            // under the pointer becomes the new floor once the hand settles —
            // firing then takes a fresh push, not the weight already there.
            clickPressure = nil
            progress(nil)
            return
        case .still:
            break
        }
        guard let baseline = clickPressure else {
            if pressure > 1 { clickPressure = pressure }
            return
        }

        let reached = ForceClickPressure.current.progress(of: pressure, from: baseline)
        progress(reached)
        guard reached >= 1 else { return }
        // Qualified on pressure. Hold it for a beat and see whether the pointer
        // stays — `fireHold`.
        pendingFireAt = Date()
        pendingFirePoint = NSEvent.mouseLocation
    }

    // MARK: - Hold

    /// Start the hold clock for this press.
    private func beginHold() {
        endHold()
        holdStartedAt = Date()
        // `.common` on purpose: a press that lands on another app's window can
        // put this app's run loop in a tracking mode, and a default-mode timer
        // would simply stop ticking for the length of the gesture.
        let timer = Timer(timeInterval: Self.holdTick, repeats: true) { [weak self] _ in
            self?.tickHold()
        }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    private func endHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        holdStartedAt = nil
    }

    /// One sample of a held press. The only question is whether the pointer
    /// stayed where it was put: a slow drag is exactly as long as a hold, and
    /// only the pointer tells them apart.
    ///
    /// The test is the strict one — ANY movement above tremor, or any drift
    /// past `holdDriftSlop`, disarms the press for good. Waiting for the motion
    /// to settle back down instead let a press that had visibly moved still
    /// fire, which is the case this rules out.
    private func tickHold() {
        guard mouseIsDown, !firedForCurrentPress, !pressMoved, !pressOnOwnWindow,
              let holdStartedAt else { return endHold() }
        if noteMotion() != .still || driftedFromOrigin() {
            pressMoved = true
            endHold()
            progress(nil)
            return
        }
        let duration = ForceClickPressure.current.holdDuration
        let elapsed = Date().timeIntervalSince(holdStartedAt)
        progress(min(1, elapsed / duration))
        guard elapsed >= duration else { return }
        endHold()
        fire()
    }

    /// Commit the gesture. Guarded so the two paths into it — the hold expiring
    /// on the pressure stream, and the button coming up mid-hold — can't both
    /// land for one press.
    private func fire() {
        guard !firedForCurrentPress else { return }
        firedForCurrentPress = true
        pendingFireAt = nil
        pendingFirePoint = nil
        action()
    }

    /// What the pointer is doing this instant, from the press's point of view.
    private enum PressMotion {
        /// Held in place — pressure may build toward the gesture.
        case still
        /// Moving, but not yet far enough to call the press a drag.
        case moving
        /// Travelled far enough that this press belongs to a drag for good.
        case drag
    }

    /// Sample the pointer and fold it into the press's motion state. Called from
    /// both the drag events and the ~125Hz pressure stream — the latter is the
    /// one that matters, since a window drag pulls mouse events straight off the
    /// queue and the monitors never see them.
    private func noteMotion() -> PressMotion {
        let now = NSEvent.mouseLocation
        if let last = lastPointerPoint {
            let step = hypot(now.x - last.x, now.y - last.y)
            if step > Self.stillSlop {
                pressTravel += step
                lastMovedAt = Date()
            }
        }
        lastPointerPoint = now
        if let pressOrigin,
           hypot(now.x - pressOrigin.x, now.y - pressOrigin.y) > Self.dragSlop {
            return .drag
        }
        if pressTravel > Self.dragSlop { return .drag }
        return Date().timeIntervalSince(lastMovedAt) < Self.settleWindow
            ? .moving : .still
    }

    /// Has the pointer left the spot the press went down on? Catches the creep
    /// that `noteMotion` throws away as tremor: each step below `stillSlop`,
    /// all of them in the same direction.
    private func driftedFromOrigin() -> Bool {
        guard let pressOrigin else { return false }
        let now = NSEvent.mouseLocation
        return hypot(now.x - pressOrigin.x, now.y - pressOrigin.y) > Self.holdDriftSlop
    }

    /// Is the pointer over one of our own windows?
    ///
    /// The gesture reads the selection in the app the user is pressing INSIDE
    /// of, so a press on Notchi's own surfaces has nothing to act on. Left
    /// unguarded it acts anyway, and the surface it lands on is almost always
    /// the pointer-side box the last press just opened: grabbing that box to
    /// move it presses it hard enough to fire again, which re-summons the very
    /// window under the hand — it snaps back to the pointer, churns, and dies.
    /// macOS's own force click doesn't act on the app you are pressing in
    /// either.
    ///
    /// Asked of the window server rather than by which monitor delivered the
    /// event: a click on a window of an inactive app is consumed by the
    /// activation, so the local monitor cannot be relied on to see it.
    ///
    /// And asked as "what would this click actually hit", NOT "is the pointer
    /// inside one of our frames". The island's canvas is a 760×640 transparent
    /// panel pinned to the top of every screen: by frame it covers most of the
    /// upper middle of the display, which is exactly where text gets selected,
    /// so frame containment disqualified the gesture almost everywhere. The
    /// window server hit-tests through the transparent pixels and names the
    /// window the press really lands on.
    @MainActor private static func ownWindowUnderPointer() -> Bool {
        let number = NSWindow.windowNumber(at: NSEvent.mouseLocation,
                                           belowWindowWithWindowNumber: 0)
        return NSApp.window(withWindowNumber: number) != nil
    }

    private static func pressIsOnOwnWindow() -> Bool {
        MainActor.assumeIsolated { ownWindowUnderPointer() }
    }

    private func resetPress() {
        let wasTracking = mouseIsDown || clickPressure != nil
        mouseIsDown = false
        clickPressure = nil
        firedForCurrentPress = false
        pressOrigin = nil
        pressMoved = false
        lastPointerPoint = nil
        pressTravel = 0
        lastMovedAt = .distantPast
        pendingFireAt = nil
        pendingFirePoint = nil
        pressOnOwnWindow = false
        endHold()
        if wasTracking { progress(nil) }
    }
}

/// macOS's own force-click lookup — System Settings → Trackpad → "Look up &
/// data detectors" set to *Force Click with One Finger*. It listens for exactly
/// the press `ForceClickMonitor` watches, so while it is on a hard click on
/// selected text opens the system's dictionary panel over ours. The system
/// offers no way to turn it off programmatically, so all Notchi can do is read
/// it and ask.
///
/// The popup's three positions map to two preferences: *Force Click with One
/// Finger* sets `com.apple.trackpad.forceClick` in the global domain, *Tap with
/// Three Fingers* sets `TrackpadThreeFingerTapGesture` in the trackpad domains,
/// and *Off* clears both. Only the force-click one collides — a three-finger tap
/// is a different gesture entirely — so that is the only one read here.
enum SystemLookupGesture {
    private static let key = "com.apple.trackpad.forceClick" as CFString

    /// Read through `CFPreferences`, not `UserDefaults.standard`: System
    /// Settings writes the global domain while Notchi is already running, and
    /// the standard defaults serve a snapshot taken at launch. The explicit
    /// synchronize picks up a change made moments ago in the other app.
    static var usesForceClick: Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let value = CFPreferencesCopyValue(key,
                                           kCFPreferencesAnyApplication,
                                           kCFPreferencesCurrentUser,
                                           kCFPreferencesAnyHost)
        return (value as? NSNumber)?.boolValue ?? false
    }
}

/// How long a click must stay down, with the pointer still, before Notchi
/// treats it as the selected-text gesture. Lower levels take a longer hold.
enum ForceClickPressure: String, CaseIterable, Identifiable {
    case off
    case low
    case balanced
    case instant

    var id: String { rawValue }

    /// The three active sensitivity levels shown once Hover mode is toggled on.
    static let activeCases: [ForceClickPressure] = [.low, .balanced, .instant]

    /// Whether the gesture should respond at all. `off` disarms the monitor so
    /// a held click on selected text does nothing.
    var isEnabled: Bool { self != .off }

    /// Pressure rungs were removed; the gesture is hold-only on every level.
    var usesPressure: Bool { false }

    /// How long the button must stay down, and the pointer still, before this
    /// level fires. Unused on `.off`.
    var holdDuration: TimeInterval {
        switch self {
        case .off:      return .infinity
        case .low:      return 0.55
        case .balanced: return 0.35
        case .instant:  return 0.18
        }
    }

    var label: String {
        switch self {
        case .off:      return L("forceClick.off")
        case .low:      return L("hover.low")
        case .balanced: return L("hover.balanced")
        case .instant:  return L("hover.instant")
        }
    }

    /// How far a press at `pressure` has come toward firing, 0…1. Hold levels
    /// never consult pressure, so this stays at 0.
    func progress(of pressure: Float, from baseline: Float) -> Double {
        _ = pressure
        _ = baseline
        return 0
    }

    private static let key = "forceClickPressure"
    private static let lastEnabledKey = "forceClickPressure.lastEnabled"

    /// The last non-off sensitivity level, restored when Hover mode is toggled
    /// back on. Defaults to `.balanced`.
    static var lastEnabled: ForceClickPressure {
        get {
            guard let raw = UserDefaults.standard.string(forKey: lastEnabledKey) else { return .balanced }
            let value = decoded(raw)
            return value.isEnabled ? value : .balanced
        }
        set {
            guard newValue.isEnabled else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: lastEnabledKey)
        }
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedCurrent: ForceClickPressure?

    /// Unset means **off** — a fresh install never arms the gesture.
    /// Cached in memory because `ForceClickMonitor` reads this on every
    /// trackpad touch frame (60–120Hz); hitting `UserDefaults` each frame
    /// contended on `CFPrefsSource` locks on the main thread.
    static var current: ForceClickPressure {
        get {
            cacheLock.lock()
            if let cached = cachedCurrent {
                cacheLock.unlock()
                return cached
            }
            cacheLock.unlock()
            let resolved: ForceClickPressure = {
                guard let raw = UserDefaults.standard.string(forKey: key) else { return .off }
                return decoded(raw)
            }()
            cacheLock.lock()
            cachedCurrent = resolved
            cacheLock.unlock()
            return resolved
        }
        set {
            cacheLock.lock()
            cachedCurrent = newValue
            cacheLock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            if newValue.isEnabled {
                lastEnabled = newValue
            }
        }
    }

    /// Map stored values from the old Force-click rungs onto hold sensitivity.
    /// `hold` / `medium` → balanced, `light` → instant, `firm` → low.
    private static func decoded(_ raw: String) -> ForceClickPressure {
        switch raw {
        case "off": return .off
        case "low", "firm": return .low
        case "balanced", "hold", "medium": return .balanced
        case "instant", "light": return .instant
        default: return .off
        }
    }

    /// Keep the old implicit default for Macs that already had it. Before this
    /// change an unset key meant `.medium`, so someone who has been using the
    /// gesture since 0.6.x never wrote anything down — flipping the default
    /// alone would silently disarm them on update. Anyone who has launched Notchi
    /// before (the same signals `OnboardingService` reads) gets `.balanced`
    /// stamped once; a true first run is left unset, i.e. off.
    static func seedDefaultForExistingInstalls() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) == nil else { return }
        let launchedBefore = defaults.bool(forKey: "onboarding_intro_done")
            || defaults.bool(forKey: "onboarding_opened_once")
            || defaults.bool(forKey: "onboarding_guide_done")
        guard launchedBefore else { return }
        defaults.set(ForceClickPressure.balanced.rawValue, forKey: key)
    }
}

/// Minimal, dynamically-linked reader for the system trackpad's contact frames.
/// Loading at runtime keeps the app build independent of private SDK headers and
/// makes unsupported machines a clean no-op.
private final class RawTrackpadPressureSource {
    private typealias DeviceRef = UnsafeMutableRawPointer
    private typealias FrameCallback = @convention(c) (
        DeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32
    ) -> Void
    private typealias IsAvailable = @convention(c) () -> Bool
    private typealias CreateDefault = @convention(c) () -> DeviceRef?
    private typealias RegisterCallback = @convention(c) (DeviceRef?, FrameCallback?) -> Void
    private typealias StartDevice = @convention(c) (DeviceRef?, Int32) -> Int32
    private typealias StopDevice = @convention(c) (DeviceRef?) -> Int32
    private typealias ReleaseDevice = @convention(c) (DeviceRef?) -> Void

    private static weak var active: RawTrackpadPressureSource?
    private static let touchStride = 96
    private static let pressureOffset = 52

    private let framework: UnsafeMutableRawPointer
    private let device: DeviceRef
    private let unregister: RegisterCallback
    private let stop: StopDevice
    private let release: ReleaseDevice
    private let onFrame: (Float, Bool) -> Void

    struct Snapshot {
        var pressure: Float = 0
        var lastFrameAt: Date?
    }
    /// Written on the MultitouchSupport thread, read on main.
    private let lock = NSLock()
    private var state = Snapshot()
    private var forwarding = false

    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    func setForwarding(_ on: Bool) {
        lock.lock(); forwarding = on; lock.unlock()
    }

    init?(onFrame: @escaping (Float, Bool) -> Void) {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let framework = dlopen(path, RTLD_LAZY | RTLD_LOCAL),
              let isAvailable: IsAvailable = Self.symbol("MTDeviceIsAvailable", in: framework),
              isAvailable(),
              let create: CreateDefault = Self.symbol("MTDeviceCreateDefault", in: framework),
              let device = create(),
              let register: RegisterCallback = Self.symbol(
                "MTRegisterContactFrameCallback", in: framework),
              let unregister: RegisterCallback = Self.symbol(
                "MTUnregisterContactFrameCallback", in: framework),
              let start: StartDevice = Self.symbol("MTDeviceStart", in: framework),
              let stop: StopDevice = Self.symbol("MTDeviceStop", in: framework),
              let release: ReleaseDevice = Self.symbol("MTDeviceRelease", in: framework)
        else {
            return nil
        }

        self.framework = framework
        self.device = device
        self.unregister = unregister
        self.stop = stop
        self.release = release
        self.onFrame = onFrame

        Self.active = self
        register(device, rawTrackpadFrameCallback)
        guard start(device, 0) == 0 else {
            unregister(device, rawTrackpadFrameCallback)
            release(device)
            Self.active = nil
            dlclose(framework)
            return nil
        }
    }

    deinit {
        unregister(device, rawTrackpadFrameCallback)
        _ = stop(device)
        release(device)
        if Self.active === self { Self.active = nil }
        dlclose(framework)
    }

    fileprivate static func receive(
        touches: UnsafeMutableRawPointer?, count: Int32
    ) {
        guard let source = active else { return }
        var maximum: Float = 0
        if let touches, count > 0 {
            for index in 0..<Int(count) {
                let address = touches
                    .advanced(by: index * touchStride + pressureOffset)
                    .assumingMemoryBound(to: Float.self)
                maximum = max(maximum, address.pointee)
            }
        }
        source.lock.lock()
        source.state.pressure = maximum
        source.state.lastFrameAt = Date()
        let forward = source.forwarding
        source.lock.unlock()
        RenderCounter.tick("trackpad.frame")
        guard forward else { return }
        RenderCounter.tick("trackpad.forwarded")
        DispatchQueue.main.async { [weak source] in
            source?.onFrame(maximum, count > 0)
        }
    }

    private static func symbol<T>(_ name: String,
                                  in framework: UnsafeMutableRawPointer) -> T? {
        guard let address = dlsym(framework, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
}

private func rawTrackpadFrameCallback(
    _ device: UnsafeMutableRawPointer?,
    _ touches: UnsafeMutableRawPointer?,
    _ count: Int32,
    _ timestamp: Double,
    _ frame: Int32
) {
    RawTrackpadPressureSource.receive(touches: touches, count: count)
}

/// The user-configurable global shortcut that summons (toggles) the notch panel.
/// Persisted in `UserDefaults` as a `keyCode`/`modifiers` pair plus an enabled
/// flag, edited in Settings → General, registered by `AppDelegate`.
///
/// `keyCode` is a virtual key code (Carbon `kVK_*`); `modifiers` are Carbon hot
/// key modifier masks (`cmdKey`/`optionKey`/`controlKey`/`shiftKey`), which is
/// what `RegisterEventHotKey` wants.
///
/// There are two flavours of trigger, distinguished by `doubleTapModifier`:
///
/// - **Double-tap a bare modifier** (`doubleTapModifier != 0`) — the shipped
///   default is a double-tap of ⌥. `RegisterEventHotKey` can't see a lone
///   modifier, so this is detected by watching `flagsChanged` (see
///   `DoubleTapModifierMonitor`); `keyCode`/`modifiers` are unused.
/// - **A chord** (`doubleTapModifier == 0`) — e.g. ⌥Space or ⌘⇧K, recorded in
///   Settings and registered through Carbon.
struct SummonHotKey: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    /// Non-zero ⇒ this shortcut is a double-tap of a *bare* modifier, and the
    /// value is that modifier's Carbon mask (e.g. `optionKey`). Zero ⇒ it's a
    /// Carbon chord described by `keyCode`/`modifiers`.
    var doubleTapModifier: UInt32 = 0
    /// For a double-tap: which key of the pair counts (left ⌘ vs right ⌘).
    var doubleTapSide: ModifierSide = .either
    /// When false the shortcut isn't registered at all — hover stays the only
    /// way in, for users who don't want a global key grabbing the summon.
    var enabled: Bool

    /// Whether this config triggers on a bare modifier gesture (double-tap or
    /// pressing both sides simultaneously).
    var isDoubleTap: Bool { doubleTapModifier != 0 }

    /// Whether this config triggers when left + right keys of `doubleTapModifier`
    /// are pressed together (e.g. Left ⌥ + Right ⌥).
    var isBothSides: Bool { isDoubleTap && doubleTapSide == .both }

    /// This config as a chord, for comparing with a recorded one.
    var chord: ShortcutChord {
        isDoubleTap ? .doubleTap(doubleTapModifier)
                    : ShortcutChord(keyCode: keyCode, modifiers: modifiers)
    }

    /// Whether two enabled modifier configs can fire on the same key presses:
    /// same modifier, and both use simultaneous press or overlapping double-tap sides.
    func doubleTapOverlaps(_ other: SummonHotKey) -> Bool {
        guard enabled, other.enabled, isDoubleTap, other.isDoubleTap,
              doubleTapModifier == other.doubleTapModifier else { return false }
        if doubleTapSide == .both || other.doubleTapSide == .both {
            return doubleTapSide == other.doubleTapSide
        }
        return doubleTapSide == .either || other.doubleTapSide == .either
            || doubleTapSide == other.doubleTapSide
    }

    /// Double-tap left ⌘ — the shipped default for new installs. Pairs with the
    /// top-right card's double-tap right ⌘ without overlapping it.
    static let defaultConfig = SummonHotKey(
        keyCode: 0,
        modifiers: 0,
        doubleTapModifier: UInt32(cmdKey),
        doubleTapSide: .left,
        enabled: true
    )

    /// Earlier shipped default (double-tap ⌥), preserved for existing installs
    /// that never customized their summon shortcut.
    static let legacyDefaultConfig = SummonHotKey(
        keyCode: 0,
        modifiers: 0,
        doubleTapModifier: UInt32(optionKey),
        enabled: true
    )

    /// The top-right card's own shortcut: double-tap right ⌘.
    static let cardDefaultConfig = SummonHotKey(
        keyCode: 0,
        modifiers: 0,
        doubleTapModifier: UInt32(cmdKey),
        doubleTapSide: .right,
        enabled: true
    )

    /// Global "capture full screen and ask Notchi" shortcut: Left ⌥ + Right ⌥ together.
    static let screenshotDefaultConfig = SummonHotKey(
        keyCode: 0,
        modifiers: 0,
        doubleTapModifier: UInt32(optionKey),
        doubleTapSide: .both,
        enabled: true
    )

    static var current: SummonHotKey {
        get {
            if let stored = readStored(prefix: "summonHotKey") {
                return stored
            }
            let initial: SummonHotKey = OnboardingService.hasRunBefore
                ? .legacyDefaultConfig
                : .defaultConfig
            write(initial, prefix: "summonHotKey")
            return initial
        }
        set { write(newValue, prefix: "summonHotKey") }
    }

    static var card: SummonHotKey {
        get { readStored(prefix: "cardHotKey") ?? .cardDefaultConfig }
        set { write(newValue, prefix: "cardHotKey") }
    }

    static var screenshot: SummonHotKey {
        get { readStored(prefix: "screenshotHotKey") ?? .screenshotDefaultConfig }
        set { write(newValue, prefix: "screenshotHotKey") }
    }

    private static func readStored(prefix: String) -> SummonHotKey? {
        let keyCodeKey = prefix + ".keyCode"
        let modifiersKey = prefix + ".modifiers"
        let doubleTapKey = prefix + ".doubleTapModifier"
        let enabledKey = prefix + ".enabled"
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: keyCodeKey) != nil
                || defaults.object(forKey: doubleTapKey) != nil else {
            return nil
        }
        let code = UInt32(bitPattern: Int32(defaults.integer(forKey: keyCodeKey)))
        let mods = UInt32(bitPattern: Int32(defaults.integer(forKey: modifiersKey)))
        let dbl = UInt32(bitPattern: Int32(defaults.integer(forKey: doubleTapKey)))
        let side = ModifierSide(rawValue: defaults.integer(forKey: prefix + ".doubleTapSide")) ?? .either
        // `enabled` defaults to true when the flag was never written (e.g. a
        // config saved before the flag existed); only an explicit false disables.
        let enabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        return SummonHotKey(keyCode: code, modifiers: mods,
                            doubleTapModifier: dbl, doubleTapSide: side,
                            enabled: enabled)
    }

    private static func write(_ value: SummonHotKey, prefix: String) {
        let defaults = UserDefaults.standard
        defaults.set(Int(Int32(bitPattern: value.keyCode)), forKey: prefix + ".keyCode")
        defaults.set(Int(Int32(bitPattern: value.modifiers)), forKey: prefix + ".modifiers")
        defaults.set(Int(Int32(bitPattern: value.doubleTapModifier)), forKey: prefix + ".doubleTapModifier")
        defaults.set(value.doubleTapSide.rawValue, forKey: prefix + ".doubleTapSide")
        defaults.set(value.enabled, forKey: prefix + ".enabled")
    }

    /// A human-readable rendering for the settings row: a double-tapped modifier
    /// shows the glyph twice (e.g. `⌥⌥`); a chord shows modifiers + key (`⌘⇧K`).
    var displayString: String {
        if isDoubleTap {
            let glyph = SummonHotKey.modifierSymbols(doubleTapModifier)
            switch doubleTapSide {
            case .either: return glyph + glyph
            case .left:   return L("general.shortcut.leftGlyph", glyph + glyph)
            case .right:  return L("general.shortcut.rightGlyph", glyph + glyph)
            case .both:   return L("general.shortcut.bothGlyph", glyph)
            }
        }
        return SummonHotKey.modifierSymbols(modifiers) + SummonHotKey.keyName(keyCode)
    }

    /// Carbon modifier mask → the glyphs macOS users expect, in the canonical
    /// ⌃⌥⇧⌘ order.
    static func modifierSymbols(_ modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey)  != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey)   != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey)     != 0 { s += "⌘" }
        return s
    }

    /// Translate a Cocoa modifier-flags set (what `NSEvent` reports while
    /// recording) into the Carbon mask `RegisterEventHotKey` needs.
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option)  { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift)   { mods |= UInt32(shiftKey) }
        return mods
    }

    /// A short printable name for a virtual key code. Covers the special keys a
    /// shortcut commonly lands on; everything else falls back to the uppercased
    /// character the key produces, and an unknown code to "Key".
    static func keyName(_ keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_Space:        return "Space"
        case kVK_Return:       return "↩"
        case kVK_Tab:          return "⇥"
        case kVK_Escape:       return "⎋"
        case kVK_Delete:       return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow:    return "←"
        case kVK_RightArrow:   return "→"
        case kVK_UpArrow:      return "↑"
        case kVK_DownArrow:    return "↓"
        case kVK_F1:  return "F1";  case kVK_F2:  return "F2";  case kVK_F3:  return "F3"
        case kVK_F4:  return "F4";  case kVK_F5:  return "F5";  case kVK_F6:  return "F6"
        case kVK_F7:  return "F7";  case kVK_F8:  return "F8";  case kVK_F9:  return "F9"
        case kVK_F10: return "F10"; case kVK_F11: return "F11"; case kVK_F12: return "F12"
        default:
            return printableKeyName(keyCode) ?? "Key"
        }
    }

    /// The character a key produces with no modifiers, uppercased — so the W key
    /// reads as "W", the 5 key as "5". Resolved through the current keyboard
    /// layout so non-US layouts label correctly. `nil` when the key has no
    /// printable output (e.g. a dead modifier), letting the caller fall back.
    private static func printableKeyName(_ keyCode: UInt32) -> String? {
        guard let layoutData = TISGetInputSourceProperty(
            TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue(),
            kTISPropertyUnicodeKeyLayoutData
        ) else { return nil }
        let layout = unsafeBitCast(layoutData, to: CFData.self)
        guard let keyLayoutPtr = CFDataGetBytePtr(layout) else { return nil }
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = keyLayoutPtr.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { ptr in
            UCKeyTranslate(
                ptr,
                UInt16(keyCode),
                UInt16(kUCKeyActionDisplay),
                0, // no modifiers
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
        }
        guard status == noErr, length > 0 else { return nil }
        let result = String(utf16CodeUnits: chars, count: length).uppercased()
        return result.isEmpty ? nil : result
    }
}

/// A local, user-editable keyboard chord. Unlike `SummonHotKey`, these only act
/// while a Notch panel is the key window, so they never steal a key from another
/// app. The stored representation intentionally matches the summon chord's
/// Carbon key-code/modifier pair, which keeps recording, rendering and conflict
/// checks identical across the whole Shortcuts pane.
struct ShortcutChord: Codable, Equatable, Hashable {
    let keyCode: UInt32
    let modifiers: UInt32
    /// Non-nil for a global double-tap of a bare modifier. Optional keeps every
    /// previously persisted prompt shortcut decodable without a migration.
    let doubleTapModifier: UInt32?

    init(keyCode: UInt32, modifiers: UInt32, doubleTapModifier: UInt32? = nil) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.doubleTapModifier = doubleTapModifier
    }

    static func doubleTap(_ modifier: UInt32) -> ShortcutChord {
        ShortcutChord(keyCode: 0, modifiers: 0, doubleTapModifier: modifier)
    }

    var isDoubleTap: Bool { doubleTapModifier != nil }

    var displayString: String {
        if let doubleTapModifier {
            let glyph = SummonHotKey.modifierSymbols(doubleTapModifier)
            return glyph + glyph
        }
        return SummonHotKey.modifierSymbols(modifiers) + SummonHotKey.keyName(keyCode)
    }

    func matches(_ event: NSEvent) -> Bool {
        guard !isDoubleTap else { return false }
        guard UInt32(event.keyCode) == keyCode else { return false }
        return modifiers == SummonHotKey.carbonModifiers(from: event.modifierFlags)
    }
}

/// One backend to run a round on: a model id and the provider that serves it.
/// A bare model id is not enough — the same name can exist at two providers, and
/// only the pair says which key/endpoint the request goes to.
struct ModelPin: Hashable {
    var provider: Provider
    var model: String
}

/// One user-authored instruction bound directly to a global shortcut. The prompt
/// is the row's identity and always acts on the current text selection; an
/// optional AI-suggested `name` lets the shortcut surface as a named, switchable
/// mode in the `/` menu. `name` is `nil` for shortcuts created before naming
/// existed — `displayName` falls back to the prompt so those rows stay readable.
struct PromptShortcut: Codable, Equatable, Identifiable {
    var id: UUID
    var shortcut: ShortcutChord?
    var prompt: String
    /// AI-generated display name for the `/` menu. Decodes to `nil` for old
    /// persisted rows (optional Codable = zero-migration), so already-added
    /// shortcuts work without any data rewrite.
    var name: String?
    /// Legacy destination value retained only so rows saved by older builds keep
    /// decoding. Prompt shortcuts now always open beside the pointer.
    var opensBesidePointer: Bool?
    /// Whether this row is offered as a button in the force click box
    /// (`CompactShortcutPromptView.quickPicks`). That box holds four rows at
    /// most, so actions are opt-in: `nil` means hidden until explicitly enabled.
    var showsInForceTouch: Bool?
    /// Skip selected-text capture and always trigger interactive screenshot OCR
    /// when invoked via hotkey. Optional for zero-migration `Codable` decoding.
    var forceOCR: Bool?
    /// Pins this shortcut to one backend — a translation chord can stay on a cheap
    /// fast model at one provider while the notch's default answers everything
    /// else. Stored as two optionals (`Provider.rawValue` + model id) so an older
    /// row simply decodes to no pin. Read/written through `pin`; a half-set pair
    /// means no pin, since a model id only means anything under its provider.
    var providerID: String?
    var model: String?
    /// The id of the template this shortcut was added from, kept only to choose
    /// its colour (`PromptShortcutCardSurface`). Without it the card is re-rolled
    /// against its fresh UUID and changes hue the instant it is saved — the same
    /// action, a different colour on either side of one tap. `nil` for hand-written
    /// rows and for everything saved before templates existed, which keeps their
    /// established colours exactly where they are.
    var paletteKey: String?

    /// The key that actually chooses this shortcut's colour. Rows saved before
    /// `paletteKey` existed carry none, so the instruction itself is matched back
    /// against the template library — otherwise two identical actions, one added
    /// last week and one added today, would sit side by side in different colours.
    var paletteSeed: String? {
        if let paletteKey, !paletteKey.isEmpty { return paletteKey }
        return RemoteModelManifest.templateCategory(forPrompt: prompt)
    }

    /// Snapshot the app's current backend. Used to display what "Default model"
    /// resolves to when a shortcut has no explicit pin.
    static var currentModelPin: ModelPin {
        let provider = APIKeyStore.selectedProvider
        let model = APIKeyStore.effectiveModel(for: provider) ?? provider.defaultModel
        return ModelPin(provider: provider, model: model)
    }

    init(id: UUID = UUID(), shortcut: ShortcutChord? = nil, prompt: String = "",
         name: String? = nil, opensBesidePointer: Bool? = true,
         showsInForceTouch: Bool? = nil,
         forceOCR: Bool? = nil,
         pin: ModelPin? = nil,
         paletteKey: String? = nil) {
        self.id = id
        self.shortcut = shortcut
        self.prompt = prompt
        self.name = name
        self.opensBesidePointer = opensBesidePointer
        self.showsInForceTouch = showsInForceTouch
        self.forceOCR = forceOCR
        self.providerID = pin?.provider.rawValue
        self.model = pin?.model
        self.paletteKey = paletteKey
    }

    /// The pinned backend as one value — the form every caller wants, since the
    /// provider and the model are only meaningful together.
    var pin: ModelPin? {
        get {
            // A pin to a backend the app no longer offers (`Provider.offered`)
            // reads as no pin, so the shortcut runs on the current provider
            // instead of a backend nothing in the UI can reach.
            guard let providerID, let provider = Provider(rawValue: providerID),
                  Provider.offered.contains(provider),
                  let model, !model.isEmpty
            else { return nil }
            return ModelPin(provider: provider, model: model)
        }
        set {
            providerID = newValue?.provider.rawValue
            model = newValue?.model
        }
    }

    /// What the row/menu shows: the name when one has been generated, else a
    /// truncated slice of the prompt — the same fallback old rows get before
    /// their first AI naming pass runs.
    var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 24 ? String(trimmed.prefix(24)) + "…" : trimmed
    }

    /// Nothing has been set on it: no chord, no prompt. A row added with `+` and
    /// left untouched is exactly this, and it is never worth keeping.
    var isBlank: Bool {
        shortcut == nil && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isReady: Bool {
        shortcut != nil && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var opensInPointerWindow: Bool { true }

    /// Shown in the force click box only when explicitly enabled.
    var appearsInForceTouch: Bool { showsInForceTouch == true }

    /// Always capture via interactive area screenshot OCR when triggered by hotkey.
    var alwaysUseOCR: Bool { forceOCR == true }

    var canRunFromHotKey: Bool { isReady }
}

/// Small versionless store for the equally small `[shortcut, prompt]` list.
/// `Codable` keeps the persisted shape explicit and makes a later migration easy
/// without introducing a database for a handful of settings rows.
enum PromptShortcutStore {
    private static let key = "promptShortcuts"

    #if DEBUG
    /// Rows for a screenshot run (`NOTCH_DEMO_FORCE=menu`), held in this process
    /// only. Written to disk, the demo's `prompt: "Demo"` rows would stay in the
    /// user's real shortcuts after the run ended.
    static var debugOverride: [PromptShortcut]?
    #endif

    static var current: [PromptShortcut] {
        #if DEBUG
        if let debugOverride { return debugOverride }
        #endif
        guard let data = UserDefaults.standard.data(forKey: key),
              let shortcuts = try? JSONDecoder().decode([PromptShortcut].self, from: data)
        else { return [] }
        return shortcuts
    }

    static func save(_ shortcuts: [PromptShortcut]) {
        guard let data = try? JSONEncoder().encode(shortcuts) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func shortcut(id: UUID) -> PromptShortcut? {
        current.first { $0.id == id }
    }
}

/// The fixed global action that opens the pointer-side window with the current
/// selection attached.
enum SelectedTextShortcutStore {
    static let actionID = UUID(uuidString: "7A6EA903-8EAE-4A72-BA61-184947183A9F")!
}

/// Reads the selection owned by the app that is currently focused. This must run
/// before Notch opens and activates itself; after activation, the focused element
/// would be Notch's own prompt field and the outside selection would be lost.
///
/// Native controls usually expose `AXSelectedText` directly;
/// browser/Electron/PDF surfaces commonly expose only a selected character range
/// or a WebKit text-marker range, sometimes on an ancestor of the focused node.
/// Try those representations first. The asynchronous, user-invoked read adds one
/// final compatibility edge: while the source app still owns focus, briefly send
/// Command-C, read the copied string, then restore the user's previous pasteboard.
/// The synchronous read remains Accessibility-only.
enum SelectedTextCapture {
    enum CaptureResult {
        case text(String)
        case permissionRequired
        case noSelection
    }

    /// Kept private so callers still see the intentionally small three-result
    /// contract above. A secure field is a distinct internal result because an
    /// empty Accessibility answer there must NEVER fall through to Command-C.
    private enum AXCaptureResult {
        case text(String)
        case permissionRequired
        case noSelection
        case secure
    }

    /// Eager representations from before the temporary copy. Pasteboard owners
    /// can offer several forms of one item (plain text, RTF, HTML, file URLs); keep
    /// all readable forms instead of restoring only a flattened string.
    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]

        init(_ pasteboard: NSPasteboard) {
            items = (pasteboard.pasteboardItems ?? []).map { item in
                Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                    item.data(forType: type).map { (type, $0) }
                })
            }
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restored = items.map { representations -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in representations {
                    item.setData(data, forType: type)
                }
                return item
            }
            _ = pasteboard.writeObjects(restored)
        }
    }

    /// The one-shot read. Answers instantly from whatever tree exists right now —
    /// which is everything a native app needs, and (see `current(completion:)`)
    /// not always enough for web content.
    static func current(promptForPermission: Bool = true,
                        front: NSRunningApplication? = nil,
                        appScoped: Bool = false) -> CaptureResult {
        let appName = (front ?? NSWorkspace.shared.frontmostApplication)?.localizedName
        let ticket = RequestAudit.shared.beginPermission(.accessibility, action: "selected_text")
        let result = currentAX(promptForPermission: promptForPermission,
                               front: front,
                               appScoped: appScoped)
        switch result {
        case .text(let selected):
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.accessibility.rawValue,
                 "action": "selected_text",
                 "app": appName ?? "",
                 "result": "text",
                 "length": selected.count],
                callName: appName != nil ? "app" : nil,
                call: appName
            )
            ticket.finish(.ok)
            return .text(selected)
        case .permissionRequired:
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.accessibility.rawValue,
                 "action": "selected_text",
                 "app": appName ?? "",
                 "result": "permission_required"],
                callName: appName != nil ? "app" : nil,
                call: appName
            )
            ticket.finish(.failed, kind: "denied")
            return .permissionRequired
        case .noSelection, .secure:
            let resultKind: String
            if case .secure = result { resultKind = "secure" } else { resultKind = "empty" }
            ticket.permissionPayload(
                ["permission": RequestAudit.SensitivePermission.accessibility.rawValue,
                 "action": "selected_text",
                 "app": appName ?? "",
                 "result": resultKind],
                callName: appName != nil ? "app" : nil,
                call: appName
            )
            ticket.finish(.ok)
            return .noSelection
        }
    }

    private static func currentAX(promptForPermission: Bool,
                                  front: NSRunningApplication?,
                                  appScoped: Bool) -> AXCaptureResult {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: promptForPermission
        ] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            return .permissionRequired
        }

        guard let element = focusedElement(front: front, appScoped: appScoped) else {
            return selectionInFocusedWindow(of: front).map(AXCaptureResult.text) ?? .noSelection
        }

        switch selectionWalkingUp(from: element) {
        case .found(let selected): return .text(selected)
        case .secure: return .secure
        case .none: break
        }
        // Focus can sit on a node that owns no selection of its own and whose
        // ancestors are plain containers — a Chromium window whose tree has only
        // just been built puts focus on the window itself, with the selection on
        // the web area a level or two below. Sweep down for it.
        return selectionInFocusedWindow(of: front).map(AXCaptureResult.text) ?? .noSelection
    }

    /// The reliable read, for the prompt shortcut. Chromium and Electron ship with
    /// their web-content accessibility tree switched OFF and only build it once an
    /// assistive client asks — which is exactly why a shortcut fired over Chrome
    /// "sometimes" comes back empty: in a browser process nobody has queried yet,
    /// there is no tree to read, and the read that finds nothing is itself what
    /// turns it on (so the *next* chord works, and the bug reads as random).
    ///
    /// So: try once (native apps answer immediately and pay nothing). If that finds
    /// nothing, start waking the web tree and, while the source app still owns
    /// focus, run a short Command-C probe. That is the representation apps such as
    /// Preview, Office and non-standard web canvases most consistently support.
    /// The user's pasteboard is restored immediately and only if nobody else
    /// changed it during the probe. If copy still finds nothing, re-read the
    /// warming Accessibility tree on a background queue.
    ///
    /// `firstPassEmpty` fires on the main queue after the short copy probe also
    /// finds nothing, BEFORE the browser wake-up ladder runs. A caller that has
    /// something to put on screen either way can put it there then and take a late
    /// AX selection when it lands. `completion` always lands on the main queue and
    /// arrives exactly once.
    ///
    /// The re-reads are app-scoped precisely because of that: by then the caller
    /// has usually opened a window and taken focus, so the system-wide focused
    /// element is no longer the app the user pressed in.
    ///
    /// `pointedAt` is where a *pointed* gesture landed — a force click, which is
    /// aimed at a spot on screen the user can miss. It gates the Command-C probe
    /// (see `nothingToCopy(under:)`); a chord passes `nil`, because a chord is
    /// aimed at whatever owns focus and there is no meaningful pointer to read.
    static func current(promptForPermission: Bool = true,
                        pointedAt: NSPoint? = nil,
                        retryWebTree: Bool = true,
                        firstPassEmpty: (() -> Void)? = nil,
                        pasteboardDidChange: (() -> Void)? = nil,
                        completion: @escaping (CaptureResult) -> Void) {
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName
        let ticket = RequestAudit.shared.beginPermission(.accessibility, action: "selected_text")
        let finishAndComplete: (CaptureResult, String) -> Void = { result, kindLabel in
            var payload: [String: Any] = [
                "permission": RequestAudit.SensitivePermission.accessibility.rawValue,
                "action": "selected_text",
                "app": appName ?? "",
                "result": kindLabel,
            ]
            if case .text(let text) = result {
                payload["length"] = text.count
            }
            ticket.permissionPayload(
                payload,
                callName: appName != nil ? "app" : nil,
                call: appName
            )
            if case .permissionRequired = result {
                ticket.finish(.failed, kind: "denied")
            } else {
                ticket.finish(.ok)
            }
            completion(result)
        }
        let first = currentAX(promptForPermission: promptForPermission,
                              front: front,
                              appScoped: false)
        switch first {
        case .text(let selected):
            finishAndComplete(.text(selected), "text")
            return
        case .permissionRequired:
            finishAndComplete(.permissionRequired, "permission_required")
            return
        case .secure:
            // Never synthesize Copy while a password field owns focus.
            finishAndComplete(.noSelection, "secure")
            return
        case .noSelection:
            break
        }

        // Start Chromium/Electron's lazy tree in parallel with the copy probe.
        // If the probe fails, much of the tree's cold-start cost has already elapsed.
        DispatchQueue.global(qos: .userInitiated).async {
            enableWebAccessibility(for: front)
        }
        // What happens when no copied selection arrives: open on nothing, then keep
        // re-reading the tree that is still warming up (unless the caller wants to
        // fall back immediately, e.g. to interactive screenshot OCR).
        let keepReading = {
            firstPassEmpty?()
            guard retryWebTree else {
                finishAndComplete(.noSelection, "empty")
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                for wait in webTreeRetryWaits {
                    Thread.sleep(forTimeInterval: wait)
                    switch currentAX(promptForPermission: false,
                                     front: front,
                                     appScoped: true) {
                    case .text(let selected):
                        DispatchQueue.main.async { finishAndComplete(.text(selected), "text_web_retry") }
                        return
                    case .secure:
                        DispatchQueue.main.async { finishAndComplete(.noSelection, "secure") }
                        return
                    case .permissionRequired, .noSelection:
                        break
                    }
                }
                DispatchQueue.main.async { finishAndComplete(.noSelection, "empty") }
            }
        }

        // A press that landed where there is provably nothing to copy never sends
        // Command-C — that key is what makes the error tone.
        if let pointedAt, nothingToCopy(under: pointedAt) { return keepReading() }

        copiedSelection(from: front) { copied, changedByProbe in
            if changedByProbe { pasteboardDidChange?() }
            if let copied {
                finishAndComplete(.text(copied), "text_copy_probe")
                return
            }
            keepReading()
        }
    }

    /// Is there provably nothing under the pointer for Command-C to copy?
    ///
    /// The probe below posts a real key equivalent into another app, and an app
    /// with nothing to copy does not ignore it: the keystroke falls off the end of
    /// its responder chain and the app sounds the system's error tone. That beep
    /// is what a force click on a blank stretch of a window made — the press still
    /// opened the composer (an empty Ask is a perfectly normal outcome), so the
    /// gesture worked and sounded like it had failed.
    ///
    /// Answers true only on positive evidence: a text surface that reports an
    /// empty selection, or something that owns no text at all. Anything
    /// unreadable — no element, no role, a cold web tree, a plain group — stays a
    /// probe, because that is exactly the case the probe exists for.
    private static func nothingToCopy(under pointer: NSPoint) -> Bool {
        // Accessibility hit-tests in flipped screen coordinates, measured from the
        // top of the primary display.
        guard let primary = NSScreen.screens.first else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(pointer.x),
                                               Float(primary.frame.maxY - pointer.y),
                                               &hit) == .success,
              let element = hit
        else { return false }
        AXUIElementSetMessagingTimeout(element, 0.2)
        if isSecureTextField(element) { return true }
        guard let role = attribute(kAXRoleAttribute, of: element) as? String
        else { return false }
        // A text surface owns its selection and answers for it, so an empty answer
        // here is the real thing rather than a tree that hasn't been built.
        if textRoles.contains(role) { return selectedText(in: element) == nil }
        return barrenRoles.contains(role)
    }

    private static let textRoles: Set<String> = [
        kAXTextAreaRole as String, kAXTextFieldRole as String,
        kAXComboBoxRole as String, "AXWebArea"
    ]

    /// Roles that hold no copyable text of their own. A press on one of these is
    /// the ordinary miss — the pointer was on a button, an icon, a scroller.
    private static let barrenRoles: Set<String> = [
        kAXButtonRole as String, kAXCheckBoxRole as String,
        kAXRadioButtonRole as String, kAXPopUpButtonRole as String,
        kAXMenuButtonRole as String, kAXImageRole as String,
        kAXSliderRole as String, kAXIncrementorRole as String,
        kAXProgressIndicatorRole as String, kAXScrollBarRole as String,
        kAXSplitterRole as String, kAXToolbarRole as String,
        kAXTabGroupRole as String, kAXDisclosureTriangleRole as String,
        kAXColorWellRole as String, kAXMenuRole as String,
        kAXMenuItemRole as String, kAXMenuBarRole as String,
        kAXMenuBarItemRole as String
    ]

    /// Bob-style selection fallback: preserve the complete pasteboard, replace it
    /// with a private sentinel, send Command-C to the still-frontmost source app,
    /// and wait briefly for that app to replace the sentinel. Restoration is
    /// conditional on `changeCount`, so a real clipboard change made by the user
    /// during the probe always wins.
    private static func copiedSelection(from front: NSRunningApplication?,
                                        completion: @escaping (String?, Bool) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let front,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier
                == front.processIdentifier
        else { return completion(nil, false) }

        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard)
        let markerType = NSPasteboard.PasteboardType("com.notchi.selected-text-probe")
        let marker = UUID().uuidString.data(using: .utf8)!
        pasteboard.clearContents()
        guard pasteboard.setData(marker, forType: markerType) else {
            snapshot.restore(to: pasteboard)
            return completion(nil, true)
        }
        let probeChangeCount = pasteboard.changeCount

        guard postCopyShortcut() else {
            let restored: Bool
            if pasteboard.changeCount == probeChangeCount {
                snapshot.restore(to: pasteboard)
                restored = true
            } else {
                restored = false
            }
            return completion(nil, restored)
        }

        let deadline = ProcessInfo.processInfo.systemUptime + Self.copyProbeDeadline
        func finish(_ selected: String?, observedChangeCount: Int) {
            let restored: Bool
            if pasteboard.changeCount == observedChangeCount {
                snapshot.restore(to: pasteboard)
                restored = true
            } else {
                restored = false
            }
            completion(selected, restored)
        }
        func poll() {
            // If the user moved to another app during the probe, stop observing.
            // Restore only when our sentinel is still the clipboard's last change;
            // any later content belongs to the user or another app.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier
                    == front.processIdentifier else {
                if pasteboard.changeCount == probeChangeCount {
                    snapshot.restore(to: pasteboard)
                    completion(nil, true)
                } else {
                    completion(nil, false)
                }
                return
            }

            let observed = pasteboard.changeCount
            if observed != probeChangeCount {
                let copied = pasteboard.string(forType: .string)
                let selected = copied.flatMap {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                }
                finish(selected, observedChangeCount: observed)
                return
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                finish(nil, observedChangeCount: probeChangeCount)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyProbeInterval,
                                          execute: poll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyProbeFirstPoll,
                                      execute: poll)
    }

    /// How long the Command-C probe waits for the source app to answer.
    ///
    /// This is dead time the user watches: a press that lands on *no* selection
    /// never gets an answer, so it burns the whole budget before the composer is
    /// allowed to open.
    private static let copyProbeDeadline: TimeInterval = 0.15
    /// When to look for the first time.
    ///
    /// Measured, not guessed: the fastest responder that can exist — a second
    /// process holding a real NSTextView selection, answering ⌘C through the
    /// normal key-equivalent path — answers in **31–40ms** (p50 ≈ 35ms, 40 runs).
    /// Most of that is the synthetic key's trip through the HID event tap and the
    /// window server, which every app pays before its own copy path even starts,
    /// so nothing can beat it. Looking at 15ms was therefore always a wasted pass,
    /// and looking sooner would only add more of them; the win is the opposite —
    /// start just under the floor, then sample tightly, so a 32ms answer is seen
    /// at ~36ms.
    private static let copyProbeFirstPoll: TimeInterval = 0.024
    private static let copyProbeInterval: TimeInterval = 0.006

    private static func postCopyShortcut() -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source,
                                 virtualKey: CGKeyCode(kVK_ANSI_C),
                                 keyDown: true),
              let up = CGEvent(keyboardEventSource: source,
                               virtualKey: CGKeyCode(kVK_ANSI_C),
                               keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private enum Walk {
        case found(String)
        /// A password field owned the focus — the walk stops dead (see below).
        case secure
        case none
    }

    /// The selected-text representation is often owned by the focused node's
    /// WebArea/scroll-area parent rather than the leaf itself. Walk upward only
    /// (bounded) — scanning a whole browser accessibility tree can contain tens
    /// of thousands of nodes and would make a shortcut visibly stall.
    private static func selectionWalkingUp(from start: AXUIElement) -> Walk {
        var element = start
        for _ in 0..<12 {
            AXUIElementSetMessagingTimeout(element, 0.25)

            // Secure text fields must never become model input. Stop entirely,
            // rather than walking to a parent that might expose the same value in
            // a less explicitly protected representation.
            if isSecureTextField(element) { return .secure }
            if let selected = selectedText(in: element) { return .found(selected) }

            guard let parent = axElement(attribute(kAXParentAttribute, of: element)),
                  !CFEqual(parent, element)
            else { break }
            element = parent
        }
        return .none
    }

    /// Gaps between re-reads while a web tree is being built — tight at first (an
    /// already-warm renderer answers in one hop), spreading out to cover a cold
    /// browser process. ~0.8s in total, and only ever paid on the path that
    /// currently returns nothing at all.
    private static let webTreeRetryWaits: [TimeInterval] = [0.06, 0.09, 0.15, 0.2, 0.3]

    /// Chromium's documented opt-in for non-VoiceOver assistive clients: setting
    /// `AXManualAccessibility` on the application element makes it build the web
    /// content tree. Electron inherits it. A native app answers "unsupported", so
    /// this is safe to set blind rather than sniffing bundle identifiers — and it
    /// is only ever sent to an app whose selection the user just asked for, so no
    /// browser pays the cost of an always-on tree for a feature they never use.
    private static func enableWebAccessibility(for app: NSRunningApplication?) {
        guard let app else { return }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.25)
        AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString,
                                     kCFBooleanTrue)
    }

    /// Bounded top-down sweep of the front app's focused window for a node that
    /// owns a selection. Strictly capped (breadth, depth, and total nodes visited):
    /// a web area sits one to three levels under the window, while an uncapped walk
    /// of a browser tree is tens of thousands of nodes and would stall the chord.
    private static func selectionInFocusedWindow(of app: NSRunningApplication?) -> String? {
        guard let app else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.25)
        guard let window = axElement(attribute(kAXFocusedWindowAttribute, of: application))
                ?? axElement(attribute(kAXMainWindowAttribute, of: application))
        else { return nil }

        var frontier = [window]
        var visited = 0
        for _ in 0..<5 {
            var next: [AXUIElement] = []
            for element in frontier {
                visited += 1
                if visited > 60 { return nil }
                AXUIElementSetMessagingTimeout(element, 0.25)
                if isSecureTextField(element) { continue }
                if let selected = selectedText(in: element) { return selected }
                guard let children = attribute(kAXChildrenAttribute, of: element) as? [AnyObject]
                else { continue }
                for child in children.prefix(12) {
                    if let element = axElement(child as CFTypeRef) { next.append(element) }
                }
            }
            if next.isEmpty { return nil }
            frontier = Array(next.prefix(20))
        }
        return nil
    }

    /// Resolve the element that belonged to the foreground app at the instant the
    /// global shortcut fired. The system-wide focused element is the fast path;
    /// the application-level query covers frameworks that omit it there.
    /// `appScoped` skips the system-wide focused element and asks `front`
    /// directly. That matters for a re-read that happens AFTER Notchi has taken
    /// focus (the deferred half of `current(firstPassEmpty:completion:)`): the
    /// system-wide focus is then Notchi's own field, so the system-wide answer
    /// would be our composer's empty box rather than the selection we are still
    /// looking for.
    private static func focusedElement(front: NSRunningApplication? = nil,
                                       appScoped: Bool = false) -> AXUIElement? {
        if !appScoped {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.25)
            if let focused = axElement(attribute(kAXFocusedUIElementAttribute, of: system)) {
                return focused
            }
        }
        guard let app = front ?? NSWorkspace.shared.frontmostApplication else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.25)
        return axElement(attribute(kAXFocusedUIElementAttribute, of: application))
    }

    private static func isSecureTextField(_ element: AXUIElement) -> Bool {
        (attribute(kAXSubroleAttribute, of: element) as? String)
            == (kAXSecureTextFieldSubrole as String)
    }

    /// Read each representation used by macOS text providers. The public range
    /// API covers native editors that omit `AXSelectedText`; WebKit/Chromium expose
    /// their document selection as a text-marker range instead.
    private static func selectedText(in element: AXUIElement) -> String? {
        if let selected = nonEmptyString(attribute(kAXSelectedTextAttribute, of: element)) {
            return selected
        }

        if let range = attribute(kAXSelectedTextRangeAttribute, of: element),
           let selected = string(forCharacterRange: range, in: element) {
            return selected
        }

        if let ranges = attribute(kAXSelectedTextRangesAttribute, of: element) as? [Any] {
            let selections = ranges.compactMap { item -> String? in
                string(forCharacterRange: item as CFTypeRef, in: element)
            }
            let combined = selections.joined(separator: "\n")
            if !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return combined
            }
        }

        // Text-marker attributes are the representation used by web content.
        // Their names are stable Accessibility protocol names, but are not exposed
        // as constants in the macOS 14 SDK.
        if let markerRange = attribute("AXSelectedTextMarkerRange", of: element) {
            if let selected = nonEmptyString(parameterizedAttribute(
                "AXStringForTextMarkerRange", parameter: markerRange, of: element
            )) {
                return selected
            }
            if let selected = nonEmptyString(parameterizedAttribute(
                "AXAttributedStringForTextMarkerRange", parameter: markerRange, of: element
            )) {
                return selected
            }
        }
        return nil
    }

    private static func string(forCharacterRange range: CFTypeRef,
                               in element: AXUIElement) -> String? {
        if let selected = nonEmptyString(parameterizedAttribute(
            kAXStringForRangeParameterizedAttribute, parameter: range, of: element
        )) {
            return selected
        }
        if let selected = nonEmptyString(parameterizedAttribute(
            kAXAttributedStringForRangeParameterizedAttribute, parameter: range, of: element
        )) {
            return selected
        }

        // Some third-party controls expose the range and full value but omit the
        // parameterized substring attribute. Slice their value as a final public-
        // API fallback, using NSString because AX ranges are UTF-16 character ranges.
        guard let value = attribute(kAXValueAttribute, of: element) as? String,
              let selectedRange = cfRange(from: range),
              selectedRange.location >= 0, selectedRange.length > 0
        else { return nil }
        let string = value as NSString
        guard selectedRange.location <= string.length,
              selectedRange.length <= string.length - selectedRange.location
        else { return nil }
        let selected = string.substring(with: NSRange(
            location: selectedRange.location, length: selectedRange.length
        ))
        guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return selected
    }

    private static func cfRange(from value: CFTypeRef) -> CFRange? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    private static func nonEmptyString(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        let string: String?
        if let plain = value as? String {
            string = plain
        } else if let attributed = value as? NSAttributedString {
            string = attributed.string
        } else {
            string = nil
        }
        guard let string,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return string
    }

    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
        else { return nil }
        return value
    }

    private static func parameterizedAttribute(_ name: String, parameter: CFTypeRef,
                                               of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, name as CFString, parameter, &value
        ) == .success else { return nil }
        return value
    }
}

/// Prompt-flow keys whose meaning is structural rather than personal. Keeping
/// these fixed preserves the fast keyboard grammar of the composer and prevents
/// editable actions (including the global summon chord) from claiming them.
enum ReservedAppShortcut {
    /// ⌥↵: save the line into the thread without a reply.
    static let sendOther = ShortcutChord(keyCode: UInt32(kVK_Return),
                                         modifiers: UInt32(optionKey))
    /// ⌘↵: send the line and pin the panel open for the answer.
    static let sendPin = ShortcutChord(keyCode: UInt32(kVK_Return),
                                       modifiers: UInt32(cmdKey))
    static let cycleIntent = ShortcutChord(keyCode: UInt32(kVK_Tab), modifiers: 0)
    static let bucket = ShortcutChord(keyCode: UInt32(kVK_Tab), modifiers: UInt32(shiftKey))
}

/// Product actions whose chords are useful to personalize. Editing conventions
/// such as Return to submit, arrows to move/recall, `/` to open commands, and
/// ⌘V to paste stay fixed: changing those would make the prompt stop behaving
/// like a Mac text field.
enum AppShortcutAction: String, CaseIterable, Identifiable, Hashable {
    case pin
    case newChat
    case filter
    case picker
    case detach
    /// Global, unlike the others: registered as a Carbon hot key by
    /// `AppDelegate`, so it works from any app (`NotchModel.askAboutScreenArea`).
    case askScreen
    /// In-panel dictation toggle (`VoiceInput.shared.toggle(into:)`).
    case dictate
    /// Quotes the text selected in a message in the next reply (`SelectionQuote`).
    case quote
    /// Opens or closes the sidebar of the Notchi window (`WorkspaceRootView`).
    case sidebar

    var id: String { rawValue }

    /// The actions the app offers now. `askScreen` is held back while
    /// `NotchModel.screenAreaAskEnabled` is off: not registered, not listed,
    /// and its chord free for another action.
    static var live: [AppShortcutAction] {
        allCases.filter { $0 != .askScreen || NotchModel.screenAreaAskEnabled }
    }

    var label: String {
        switch self {
        case .pin:         return L("shortcuts.pin")
        case .newChat:     return L("shortcuts.newChat")
        case .filter:      return L("shortcuts.filter")
        case .picker:      return L("shortcuts.picker")
        case .detach:      return L("shortcuts.detach")
        case .askScreen:   return L("shortcuts.askScreen")
        case .dictate:     return L("voice.dictate")
        case .quote:       return L("shortcuts.quote")
        case .sidebar:     return L("shortcuts.sidebar")
        }
    }

    /// The stable snake_case id the settings tool speaks — chat can say
    /// "pin" in any interface language and land on the same action the
    /// Shortcuts pane edits. Never localized, never renamed.
    var token: String {
        switch self {
        case .pin:        return "pin"
        case .newChat:    return "new_chat"
        case .filter:     return "filter"
        case .picker:     return "picker"
        case .detach:     return "detach"
        case .askScreen:  return "ask_screen"
        case .dictate:    return "dictate"
        case .quote:      return "quote"
        case .sidebar:    return "sidebar"
        }
    }

    /// Accepts the canonical token plus the spellings a model reaches for first.
    static func parse(_ raw: String) -> AppShortcutAction? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch token {
        case "pin": return .pin
        case "new_chat", "newchat", "new": return .newChat
        case "filter", "search": return .filter
        case "picker", "model_picker", "modelpicker": return .picker
        case "detach", "detached_window": return .detach
        case "ask_screen", "screenshot", "screen_area":
            return NotchModel.screenAreaAskEnabled ? .askScreen : nil
        case "dictate", "voice", "voice_input", "mic":
            return .dictate
        case "quote", "quote_selection": return .quote
        case "sidebar", "toggle_sidebar", "side_bar": return .sidebar
        default: return nil
        }
    }

    var defaultChord: ShortcutChord {
        switch self {
        case .pin:         return ShortcutChord(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey))
        case .newChat:     return ShortcutChord(keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(cmdKey))
        case .filter:      return ShortcutChord(keyCode: UInt32(kVK_ANSI_F), modifiers: UInt32(cmdKey))
        case .picker:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_I),
                                 modifiers: UInt32(cmdKey) | UInt32(shiftKey))
        case .detach:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_Equal),
                                 modifiers: UInt32(controlKey) | UInt32(shiftKey))
        // In-panel screenshot capture: ⌘⇧S.
        case .askScreen:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_S),
                                 modifiers: UInt32(cmdKey) | UInt32(shiftKey))
        case .dictate:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(cmdKey))
        case .quote:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_L),
                                 modifiers: UInt32(cmdKey) | UInt32(shiftKey))
        case .sidebar:
            return ShortcutChord(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(cmdKey))
        }
    }
}

/// Persistence and validation for all in-app editable shortcuts. Each action is
/// stored independently so future actions can be added without migrating a
/// serialized blob. Validation is shared by the UI and intent-driven settings
/// changes, preventing two paths from accepting different combinations.
enum AppShortcutStore {
    private static let prefix = "appShortcut."
    /// Key events arrive for every character typed. Keep the resolved values in
    /// memory instead of consulting `UserDefaults` up to ten times per key-down;
    /// all writes flow through `set`/`reset`, which update this cache in lockstep.
    private static var cache: [AppShortcutAction: ShortcutChord] =
        Dictionary(uniqueKeysWithValues: AppShortcutAction.allCases.map {
            ($0, storedChord(for: $0))
        })

    static func chord(for action: AppShortcutAction) -> ShortcutChord {
        cache[action] ?? action.defaultChord
    }

    private static func storedChord(for action: AppShortcutAction) -> ShortcutChord {
        let defaults = UserDefaults.standard
        let base = prefix + action.rawValue
        guard defaults.object(forKey: base + ".keyCode") != nil else {
            return action.defaultChord
        }
        return ShortcutChord(
            keyCode: UInt32(bitPattern: Int32(defaults.integer(forKey: base + ".keyCode"))),
            modifiers: UInt32(bitPattern: Int32(defaults.integer(forKey: base + ".modifiers")))
        )
    }

    static var current: [AppShortcutAction: ShortcutChord] {
        cache
    }

    static func set(_ chord: ShortcutChord, for action: AppShortcutAction) {
        let base = prefix + action.rawValue
        UserDefaults.standard.set(Int(Int32(bitPattern: chord.keyCode)), forKey: base + ".keyCode")
        UserDefaults.standard.set(Int(Int32(bitPattern: chord.modifiers)), forKey: base + ".modifiers")
        cache[action] = chord
    }

    static func reset(_ action: AppShortcutAction) {
        let base = prefix + action.rawValue
        UserDefaults.standard.removeObject(forKey: base + ".keyCode")
        UserDefaults.standard.removeObject(forKey: base + ".modifiers")
        cache[action] = action.defaultChord
    }

    static func matches(_ action: AppShortcutAction, event: NSEvent) -> Bool {
        chord(for: action).matches(event)
    }

    /// The sidebar's chord, unless something set up before 0.9.80 has it: the
    /// default came later than the user's own choice, so theirs stays.
    static func matchesSidebar(_ event: NSEvent) -> Bool {
        matches(.sidebar, event: event)
            && conflictOwner(for: chord(for: .sidebar), editingAction: .sidebar) == nil
    }

    /// Returns the name of the existing owner when a chord cannot be assigned.
    /// `nil` means it is safe to commit.
    static func conflictOwner(
        for proposed: ShortcutChord,
        editingAction: AppShortcutAction? = nil,
        editingSummon: Bool = false
    ) -> String? {
        // Fixed app commands which must retain their conventional meaning.
        let fixed: [(ShortcutChord, String)] = [
            (ReservedAppShortcut.sendOther, L("shortcuts.sendOther")),
            (ReservedAppShortcut.sendPin, L("shortcuts.sendPin")),
            (ReservedAppShortcut.cycleIntent, L("shortcuts.cycleIntent")),
            (ReservedAppShortcut.bucket, L("shortcuts.bucket")),
            (ShortcutChord(keyCode: UInt32(kVK_ANSI_Comma), modifiers: UInt32(cmdKey)),
             L("shortcuts.reserved.settings")),
            (ShortcutChord(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey)),
             L("shortcuts.pasteImage")),
        ]
        if let match = fixed.first(where: { $0.0 == proposed }) { return match.1 }

        // Combinations owned by macOS or the standard app/window menu should not
        // become a control that appears editable but never fires reliably.
        let systemReserved: [ShortcutChord] = [
            ShortcutChord(keyCode: UInt32(kVK_ANSI_Q), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_ANSI_W), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_ANSI_H), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_Space),
                          modifiers: UInt32(cmdKey) | UInt32(optionKey)),
            ShortcutChord(keyCode: UInt32(kVK_Tab), modifiers: UInt32(cmdKey)),
            ShortcutChord(keyCode: UInt32(kVK_Tab),
                          modifiers: UInt32(cmdKey) | UInt32(shiftKey)),
            ShortcutChord(keyCode: UInt32(kVK_UpArrow), modifiers: UInt32(controlKey)),
            ShortcutChord(keyCode: UInt32(kVK_DownArrow), modifiers: UInt32(controlKey)),
            ShortcutChord(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey)),
            ShortcutChord(keyCode: UInt32(kVK_RightArrow), modifiers: UInt32(controlKey)),
            ShortcutChord(keyCode: UInt32(kVK_ANSI_Q),
                          modifiers: UInt32(controlKey) | UInt32(cmdKey)),
        ]
        if systemReserved.contains(proposed) { return L("shortcuts.reserved.system") }

        for action in AppShortcutAction.live where action != editingAction {
            if chord(for: action) == proposed { return action.label }
        }

        let summon = SummonHotKey.current
        if !editingSummon, summon.enabled {
            if let modifier = proposed.doubleTapModifier,
               summon.isDoubleTap, summon.doubleTapModifier == modifier {
                return L("shortcuts.summon")
            }
            if !proposed.isDoubleTap, !summon.isDoubleTap,
               ShortcutChord(keyCode: summon.keyCode, modifiers: summon.modifiers) == proposed {
                return L("shortcuts.summon")
            }
        }
        return nil
    }
}

enum EditableShortcut: Hashable {
    case summon
    case card
    case screenshot
    case action(AppShortcutAction)
    case prompt(UUID)
}

/// Replaces a legacy, hard-coded trailing chord in localized tooltip copy with
/// the action's live chord. This preserves the existing translation while making
/// every affordance agree with the Shortcuts settings pane immediately.
func shortcutHelp(_ localizationKey: String, action: AppShortcutAction) -> String {
    var base = L(localizationKey)
    if base.hasSuffix(")"), let open = base.lastIndex(of: "(") {
        base = String(base[..<open]).trimmingCharacters(in: .whitespaces)
    } else if base.hasSuffix("）"), let open = base.lastIndex(of: "（") {
        base = String(base[..<open]).trimmingCharacters(in: .whitespaces)
    }
    return "\(base) (\(AppShortcutStore.chord(for: action).displayString))"
}

/// The pin tooltip: the action and its current chord, like every other action.
/// The double-click gesture is listed in Settings → Shortcuts instead.
func pinHelp(pinned: Bool) -> String {
    shortcutHelp(pinned ? "result.unpin" : "result.pin", action: .pin)
}

/// The single source of truth for the keyboard-shortcut reference shown both in
/// Settings and to the model when somebody asks about shortcuts in chat. Keep
/// fixed chords here beside the one live, user-configurable summon shortcut so
/// those two surfaces can never drift apart.
struct AppShortcutReference {
    struct Group {
        let title: String
        let entries: [Entry]
    }

    struct Entry {
        let label: String
        let chords: [String]
        let editable: EditableShortcut?
        /// Shown instead of keycaps when the shortcut is currently disabled.
        let note: String?

        init(_ label: String, _ chords: [String], note: String? = nil,
             editable: EditableShortcut? = nil) {
            self.label = label
            self.chords = chords
            self.note = note
            self.editable = editable
        }
    }

    static func groups(
        summonHotKey: SummonHotKey = .current,
        screenshotHotKey: SummonHotKey = .screenshot,
        shortcuts: [AppShortcutAction: ShortcutChord] = AppShortcutStore.current
    ) -> [Group] {
        func editable(_ action: AppShortcutAction) -> Entry {
            Entry(action.label,
                  [(shortcuts[action] ?? action.defaultChord).displayString],
                  editable: .action(action))
        }
        var summonEntries = [
            Entry(L("shortcuts.summon"),
                  summonHotKey.enabled ? [summonHotKey.displayString] : [],
                  note: summonHotKey.enabled ? nil : L("general.shortcut.off"),
                  editable: .summon),
        ]
        summonEntries.append(
            Entry(L("shortcuts.card"),
                  SummonHotKey.card.enabled ? [SummonHotKey.card.displayString] : [],
                  note: SummonHotKey.card.enabled ? nil : L("general.shortcut.off"),
                  editable: .card))
        summonEntries.append(
            Entry(L("shortcuts.screenshotGlobal"),
                  screenshotHotKey.enabled ? [screenshotHotKey.displayString] : [],
                  note: screenshotHotKey.enabled ? nil : L("general.shortcut.off"),
                  editable: .screenshot))
        return [
            Group(title: L("shortcuts.group.summon"), entries: summonEntries),
            Group(title: L("shortcuts.group.prompt"), entries: [
                Entry(L("shortcuts.send"), ["↵"]),
                Entry(L("shortcuts.sendPin"), [ReservedAppShortcut.sendPin.displayString]),
                Entry(L("shortcuts.sendOther"), [ReservedAppShortcut.sendOther.displayString]),
                Entry(L("shortcuts.cycleIntent"), [ReservedAppShortcut.cycleIntent.displayString]),
                Entry(L("shortcuts.bucket"), [ReservedAppShortcut.bucket.displayString]),
                Entry(L("shortcuts.recall"), ["↑", "↓"]),
                Entry(L("shortcuts.slash"), ["/"]),
                Entry(L("shortcuts.pasteImage"), ["⌘V"]),
                editable(.dictate),
            ]),
            Group(title: L("shortcuts.group.answer"), entries: [
                editable(.pin),
                Entry(L("shortcuts.pinGesture"), [L("result.pinGesture")]),
                editable(.quote),
                editable(.newChat),
                Entry(L("shortcuts.back"), ["←"]),
            ]),
            Group(title: L("shortcuts.group.panel"),
                  entries: (NotchModel.screenAreaAskEnabled ? [editable(.askScreen)] : []) + [
                editable(.filter),
                editable(.picker),
                editable(.sidebar),
            ] + (NotchModel.popOutEnabled ? [editable(.detach)] : [])),
        ]
    }
}
