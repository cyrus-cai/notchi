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

/// What a `SurfaceObserved` view observes: the object's changes, passed on
/// while the surface is awake.
@MainActor
final class SurfaceRelay: ObservableObject {
    private weak var source: AnyObject?
    private var sink: AnyCancellable?
    private var asleep = false
    /// The view was last drawn before a change of the object.
    fileprivate var isBehind = false

    /// Called as the view is about to be evaluated, with current values.
    func follow(_ object: AnyObject, changes: ObservableObjectPublisher, asleep: Bool) {
        self.asleep = asleep
        isBehind = false
        guard source !== object else { return }
        source = object
        sink = changes.sink { [weak self] in
            MainActor.assumeIsolated { self?.sourceWillChange() }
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
