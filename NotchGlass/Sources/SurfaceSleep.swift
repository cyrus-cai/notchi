import Combine
import SwiftUI

/// A surface that stays built while it is off screen: the closed menu bar card
/// and the closed Notchi window. Each draws the whole conversation, and a
/// plain `@ObservedObject` model re-evaluated both on every change of any of
/// the model's published values, in the same run-loop turns the open island
/// animated in.
///
/// The views under `.environment(\.surfaceAsleep, true)` hold the model with
/// `@SurfaceObserved` instead. Asleep, they take no change as it happens.
/// They are brought up to date in one pass once nothing of Notchi's is open
/// and the model has been quiet for a second (`SurfaceCatchUp`), and in the
/// pass that wakes them, before the surface shows.
private struct SurfaceAsleepKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var surfaceAsleep: Bool {
        get { self[SurfaceAsleepKey.self] }
        set { self[SurfaceAsleepKey.self] = newValue }
    }
}

/// `@ObservedObject` for a view that may be part of a sleeping surface.
@propertyWrapper
struct SurfaceObserved<Object: ObservableObject>: DynamicProperty
where Object.ObjectWillChangePublisher == ObservableObjectPublisher {
    let wrappedValue: Object
    // Read here, so the end of the sleep re-evaluates the view.
    @Environment(\.surfaceAsleep) private var asleep
    @StateObject private var relay = SurfaceRelay()

    init(wrappedValue: Object) {
        self.wrappedValue = wrappedValue
    }

    var projectedValue: ObservedObject<Object>.Wrapper {
        ObservedObject(wrappedValue: wrappedValue).projectedValue
    }

    func update() {
        MainActor.assumeIsolated {
            relay.follow(wrappedValue, changes: wrappedValue.objectWillChange, asleep: asleep)
        }
    }
}

/// The model, for the views of one display's island. Open, every change of the
/// model redraws them. Folded, only the changes the folded island shows do
/// (`NotchModel.foldedIslandChanges`), in the transaction that makes them;
/// any other change reaches it through `SurfaceCatchUp`.
@propertyWrapper
struct IslandObserved: DynamicProperty {
    let wrappedValue: NotchModel
    @Environment(\.notchMetrics) private var metrics
    @StateObject private var relay = SurfaceRelay()

    init(wrappedValue: NotchModel) {
        self.wrappedValue = wrappedValue
    }

    func update() {
        MainActor.assumeIsolated {
            relay.follow(wrappedValue, changes: wrappedValue.objectWillChange,
                         always: wrappedValue.foldedIslandChanges,
                         asleep: !wrappedValue.isOpen(on: metrics.displayID))
        }
    }
}

extension NotchModel {
    /// Every published value the folded island draws or keys an animation to.
    /// An animation's key has to be current before the island opens, or the
    /// open would run on that animation's spring.
    var foldedIslandChanges: AnyPublisher<Void, Never> {
        func changes<T>(_ value: Published<T>.Publisher) -> AnyPublisher<Void, Never> {
            value.dropFirst().map { _ in }.eraseToAnyPublisher()
        }
        return Publishers.MergeMany([
            changes($open), changes($activeDisplay), changes($closing), changes($hoverPeek),
            changes($hoverSensitivity), changes($menuBarHiddenDisplays), changes($clipboardSense),
            changes($prewarmDisplay), changes($thinking), changes($mode), changes($agentDetailTaskID),
            changes($showSettings), changes($showWhatsNew), changes($showHistory), changes($showHistoryFilter),
            changes($confirmingClear), changes($forceClickLookupConflict),
            changes($detachDrag), changes($detachMergeHint), changes($threadPulling),
            changes($noteSaving), changes($lastSavedNote), changes($noteError),
        ]).eraseToAnyPublisher()
    }
}

/// What a `SurfaceObserved` view observes: the object's changes, passed on
/// while the surface is awake.
@MainActor
final class SurfaceRelay: ObservableObject {
    private weak var source: AnyObject?
    private var sinks: [AnyCancellable] = []
    private var asleep = false
    /// The view was last drawn before a change of the object.
    fileprivate var isBehind = false

    /// Called as the view is about to be evaluated, with current values.
    /// `always` passes changes on during the sleep too.
    func follow(_ object: AnyObject, changes: ObservableObjectPublisher,
                always: @autoclosure () -> AnyPublisher<Void, Never>? = nil, asleep: Bool) {
        self.asleep = asleep
        isBehind = false
        guard source !== object else { return }
        source = object
        sinks = [changes.sink { [weak self] in
            MainActor.assumeIsolated { self?.sourceWillChange() }
        }]
        if let always = always() {
            sinks.append(always.sink { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.asleep else { return }
                    self.objectWillChange.send()
                }
            })
        }
    }

    private func sourceWillChange() {
        if asleep {
            SurfaceCatchUp.shared.note(self)
        } else {
            objectWillChange.send()
        }
    }
}

/// Brings the sleeping surfaces up to date together, once.
@MainActor
final class SurfaceCatchUp {
    static let shared = SurfaceCatchUp()

    /// Something of Notchi's is open: the pass waits for it to close. Set by
    /// the model, whose closing is itself a change that reaches `note`.
    var isBusy: () -> Bool = { false }

    private static let quiet: CFTimeInterval = 1
    private struct Weak { weak var relay: SurfaceRelay? }
    private var behind: [Weak] = []
    private var lastChange: CFTimeInterval = 0
    private var scheduled = false

    fileprivate func note(_ relay: SurfaceRelay) {
        lastChange = CACurrentMediaTime()
        if !relay.isBehind {
            relay.isBehind = true
            behind.append(Weak(relay: relay))
        }
        schedule(after: Self.quiet)
    }

    private func schedule(after delay: CFTimeInterval) {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.run() }
    }

    private func run() {
        scheduled = false
        let rest = Self.quiet - (CACurrentMediaTime() - lastChange)
        guard rest <= 0.01 else { return schedule(after: rest) }
        // A second pass is asked for by the next change, the closing included.
        guard !isBusy() else { return }
        let relays = behind.compactMap(\.relay)
        behind = []
        for relay in relays where relay.isBehind {
            relay.objectWillChange.send()
        }
    }
}

/// Whether the Notchi window is on screen, for `WorkspaceSurface` alone: the
/// model's other changes do not reach it.
@MainActor
final class WorkspacePresence: ObservableObject {
    @Published var shown = false
}

/// The Notchi window's content, asleep while the window is closed.
struct WorkspaceSurface<Content: View>: View {
    @ObservedObject var presence: WorkspacePresence
    @ViewBuilder let content: Content

    var body: some View {
        content.environment(\.surfaceAsleep, !presence.shown)
    }
}

/// Whether anyone can be looking at this Mac's screen: not while the Mac or
/// its displays sleep, the screen is locked, or another user's session is in
/// front. Polls that only serve what is on screen, or what the user does at
/// the keyboard, stop while `away` is true.
@MainActor
final class ScreenPresence {
    static let shared = ScreenPresence()

    /// Sent on the main run loop when it changes.
    let changes = CurrentValueSubject<Bool, Never>(false)
    var away: Bool { changes.value }

    private var systemAsleep = false
    private var displaysAsleep = false
    private var locked = false
    private var sessionInactive = false
    private var watches: [AnyCancellable] = []
    #if DEBUG
    /// Stands in for the real state in an off-screen check (`presence=`).
    var sample: Bool? { didSet { publish() } }
    #endif

    private init() {
        reread()
        let workspace = NSWorkspace.shared.notificationCenter
        let lock = DistributedNotificationCenter.default()
        watch(workspace, NSWorkspace.willSleepNotification) { $0.systemAsleep = true }
        watch(workspace, NSWorkspace.didWakeNotification) { $0.systemAsleep = false }
        watch(workspace, NSWorkspace.screensDidSleepNotification) { $0.displaysAsleep = true }
        watch(workspace, NSWorkspace.screensDidWakeNotification) { $0.displaysAsleep = false }
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        watch(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        watch(lock, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        watch(lock, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
        // An app comes to the front as the user returns. The state is read
        // again here, so a missed notification cannot leave a poll stopped.
        watch(workspace, NSWorkspace.didActivateApplicationNotification) {
            guard $0.away else { return }
            $0.systemAsleep = false
            $0.reread()
        }
    }

    private func watch(_ center: NotificationCenter, _ name: Notification.Name,
                       _ apply: @escaping @MainActor (ScreenPresence) -> Void) {
        center.publisher(for: name)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self)
                    self.publish()
                }
            }
            .store(in: &watches)
    }

    private func reread() {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        sessionInactive = !(session?[kCGSessionOnConsoleKey as String] as? Bool ?? true)
        displaysAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        publish()
    }

    private func publish() {
        var now = systemAsleep || displaysAsleep || locked || sessionInactive
        #if DEBUG
        if let sample { now = sample }
        #endif
        if now != changes.value { changes.send(now) }
    }
}
