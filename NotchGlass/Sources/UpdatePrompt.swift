import AppKit
import Combine
import SwiftUI

// MARK: - Policy

/// Which installed versions get the update prompt, read from
/// `https://notch.website/update-policy.json` so it can change without a
/// release. A version no rule names keeps the quiet behaviour: the chip only.
///
///     { "prompt": [
///         { "versions": ["0.8.3", "0.8.4"], "message": "…",
///           "interval_hours": 24, "max_shows": 3 },
///         { "below": "0.8.0" } ] }
///
/// Every failure (offline, 404, malformed JSON) reads as "no rules".
struct UpdatePolicy: Decodable {
    struct Rule: Decodable {
        let versions: [String]?
        /// Every version older than this one.
        let below: String?
        /// Replaces the default body line.
        let message: String?
        let interval_hours: Double?
        let max_shows: Int?

        var interval: TimeInterval { (interval_hours ?? 24) * 3600 }
        var maxShows: Int { max_shows ?? 3 }

        func matches(_ version: String) -> Bool {
            if versions?.contains(version) == true { return true }
            if let below { return Self.isOlder(version, than: below) }
            return false
        }

        /// Dot-component comparison, the same as `UpdaterService.isNewer`.
        private static func isOlder(_ a: String, than b: String) -> Bool {
            let x = a.split(separator: ".").map { Int($0) ?? 0 }
            let y = b.split(separator: ".").map { Int($0) ?? 0 }
            for i in 0..<max(x.count, y.count) {
                let l = i < x.count ? x[i] : 0
                let r = i < y.count ? y[i] : 0
                if l != r { return l < r }
            }
            return false
        }
    }

    let prompt: [Rule]

    func rule(for version: String) -> Rule? {
        prompt.first { $0.matches(version) }
    }

    private static let url = URL(string: "https://notch.website/update-policy.json")!

    static func fetch() async -> UpdatePolicy? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let result = try? await RequestAudit.shared.data(for: req, as: .updateCheck, mergedOver: 86400),
              (result.1 as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return try? JSONDecoder().decode(UpdatePolicy.self, from: result.0)
    }
}

// MARK: - Scheduler

/// Shows the update card from the resting notch, unasked, for versions the
/// policy names. It waits until the build is downloaded, the user is at the
/// Mac, and nothing would be lost to a restart; then the notch unfolds into
/// the card on the screen under the pointer. The card never takes focus.
@MainActor
final class UpdatePrompt: ObservableObject {
    static let shared = UpdatePrompt()

    struct Showing: Equatable {
        let display: CGDirectDisplayID
        let version: String
        let message: String?
    }

    @Published private(set) var showing: Showing?

    private weak var model: NotchModel?
    /// The display to show on, or nil when none is fit to (see AppDelegate).
    private var pickDisplay: (() -> CGDirectDisplayID?)?
    private var timer: Timer?
    private var subscriptions: Set<AnyCancellable> = []

    private var policy: UpdatePolicy?
    private var policyFetchedAt: Date?
    private var fetchingPolicy = false
    private static let policyTTL: TimeInterval = 3600
    private static let tickInterval: TimeInterval = 60
    /// The user counts as present when the last keyboard or mouse event is
    /// newer than this.
    private static let presenceWindow: TimeInterval = 30

    private let updater = UpdaterService.shared

    func start(model: NotchModel, pickDisplay: @escaping () -> CGDirectDisplayID?) {
        self.model = model
        self.pickDisplay = pickDisplay
        // The panel opening takes the notch over; the chip inside it carries
        // the update from there.
        model.$open
            .filter { $0 }
            .sink { [weak self] _ in self?.hide() }
            .store(in: &subscriptions)
        // A failed install falls back to the chip, which shows the failure.
        updater.$phase
            .filter { $0 == .failed }
            .sink { [weak self] _ in self?.hide() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .updateWillRelaunch)
            .sink { [weak self] _ in self?.hide() }
            .store(in: &subscriptions)
        let t = Timer.scheduledTimer(withTimeInterval: Self.tickInterval, repeats: true) { _ in
            Task { @MainActor in UpdatePrompt.shared.tick() }
        }
        t.tolerance = 10
        timer = t
        tick()
    }

    func dismiss() { hide() }

    func restart() {
        guard showing != nil else { return }
        updater.update()
    }

    private func hide() {
        guard showing != nil else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { showing = nil }
    }

    private func tick() {
        guard showing == nil, let model else { return }
        updater.checkIfDue()
        if UpdaterService.autoUpdateEnabled && UpdaterService.autoUpdateChosen {
            autoUpdateTick(model)
            return
        }
        refreshPolicyIfDue()
        let current = UpdaterService.currentVersion
        guard let rule = policy?.rule(for: current) else { return }
        guard case .available(let version) = updater.phase else { return }
        guard updater.hasPrefetched(version) else {
            updater.prefetch()
            return
        }

        let defaults = UserDefaults.standard
        let countKey = "updatePrompt.shown.\(version)"
        let lastKey = "updatePrompt.lastShown.\(version)"
        guard defaults.integer(forKey: countKey) < rule.maxShows else { return }
        if let last = defaults.object(forKey: lastKey) as? Date,
           Date().timeIntervalSince(last) < rule.interval { return }

        guard Self.userIsPresent,
              !model.open,
              model.roundsInFlight == 0,
              !AgentTaskManager.shared.isRunning,
              !OnboardingService.shared.showIntro,
              let display = pickDisplay?()
        else { return }

        defaults.set(defaults.integer(forKey: countKey) + 1, forKey: countKey)
        defaults.set(Date(), forKey: lastKey)
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
            showing = Showing(display: display, version: version, message: rule.message)
        }
    }

    /// Auto update: download a new release in the background as soon as it is
    /// found, then install it only after the Mac has had no input and Notchi
    /// has had nothing open or running (panel, answer, agent run, first-run
    /// guide) for `autoInstallIdle`. Replaces the card.
    private func autoUpdateTick(_ model: NotchModel) {
        updater.check(ifOlderThan: 6 * 3600)
        if model.open || model.roundsInFlight > 0
            || AgentTaskManager.shared.isRunning
            || OnboardingService.shared.showIntro
            || ScheduledActions.shared.isDue(within: 10 * 60) {
            lastBusyAt = Date()
            return
        }
        guard case .available(let version) = updater.phase else { return }
        guard updater.hasPrefetched(version) else {
            updater.prefetch()
            return
        }
        guard Self.idleSeconds >= Self.autoInstallIdle,
              Date().timeIntervalSince(lastBusyAt) >= Self.autoInstallIdle
        else { return }
        updater.installAutomatically()
    }

    /// The last tick that saw Notchi in use. Starts at launch.
    private var lastBusyAt = Date()

    private static let autoInstallIdle: TimeInterval = 10 * 60

    private static var idleSeconds: TimeInterval {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    private func refreshPolicyIfDue() {
        if let at = policyFetchedAt, Date().timeIntervalSince(at) < Self.policyTTL { return }
        guard !fetchingPolicy else { return }
        fetchingPolicy = true
        Task {
            let fetched = await UpdatePolicy.fetch()
            fetchingPolicy = false
            policyFetchedAt = Date()
            // Offline keeps the last good copy.
            if let fetched { policy = fetched }
        }
    }

    private static var userIsPresent: Bool {
        guard let any = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
            < presenceWindow
    }

    #if DEBUG
    /// Screenshot aid (`NOTCH_DEMO_UPDATE_PROMPT=<version>`): show the card on
    /// `display` now, skipping every condition.
    func _debugShow(on display: CGDirectDisplayID, version: String) {
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
            showing = Showing(display: display, version: version, message: nil)
        }
    }
    #endif
}

// MARK: - Card

/// The update card the resting notch unfolds into. Drawn inside `NotchIsland`,
/// below the notch zone, on the island's own glass.
struct UpdatePromptCard: View {
    let showing: UpdatePrompt.Showing
    @ObservedObject private var updater = UpdaterService.shared
    @ObservedObject private var prompt = UpdatePrompt.shared
    @State private var restartHovered = false

    static let width: CGFloat = 400

    private var restarting: Bool { updater.phase == .updating }

    var body: some View {
        VStack(spacing: 0) {
            Text(L("updatePrompt.title"))
                .font(.sf(15))
                .foregroundStyle(Tokens.text1)
            Text(showing.message ?? L("updatePrompt.body"))
                .font(.sf(Tokens.TypeSize.form))
                .foregroundStyle(Tokens.text2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            restartButton
                .padding(.top, 16)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(width: Self.width)
        .overlay(alignment: .topTrailing) { closeButton }
    }

    private var restartButton: some View {
        Button { prompt.restart() } label: {
            HStack(spacing: 6) {
                if restarting {
                    ProgressView()
                        .controlSize(.small)
                        .environment(\.colorScheme, .light)
                }
                Text(L(restarting ? "updatePrompt.restarting" : "updatePrompt.restart"))
                    .font(.sf(Tokens.TypeSize.form, weight: .semibold))
            }
            .foregroundStyle(Color.black)
            .padding(.horizontal, 20)
            .frame(minWidth: 112)
            .frame(height: 32)
            .background(Capsule(style: .continuous).fill(Color.white.opacity(restartHovered && !restarting ? 0.9 : 1)))
            .shadow(color: .white.opacity(0.14), radius: 5, y: 1)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(GlassPressStyle())
        .allowsHitTesting(!restarting)
        .onHover { restartHovered = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: restartHovered)
        .animation(.easeOut(duration: Tokens.hoverFade), value: restarting)
    }

    private var closeButton: some View {
        // The same glass circle every other close control is, at the in-row size.
        GlassIconButton(systemName: "xmark",
                        help: L("updatePrompt.dismiss"),
                        tipEdge: .bottom,
                        size: Tokens.Control.inline,
                        glyphSize: Tokens.TypeSize.caption) {
            prompt.dismiss()
        }
        .opacity(restarting ? 0 : 1)
        .allowsHitTesting(!restarting)
        .padding(.top, 2)
        .padding(.trailing, 12)
    }
}

// MARK: - Pill

/// The "Update Available" chip on the prompt's bottom row, with the auto
/// update checkbox beside it, in the model chip's type. The smoked chip fill
/// shows only on hover. Shown once the build is
/// downloaded; a tap installs and relaunches. Faces: waiting, installing,
/// failed.
struct UpdatePill: View {
    /// The unified-threads row: drawn like the ⋯ chip beside it, an 8pt
    /// rounded rect at the inline height. Otherwise a capsule at the chip height.
    var flat: Bool = false
    /// The narrow top-right card: the checkbox reads "Auto".
    var compact: Bool = false
    @ObservedObject private var updater = UpdaterService.shared
    @State private var hovered = false
    /// The stored auto update choice; nil until the user makes one.
    @AppStorage("updater.autoUpdate") private var autoUpdateChoice: Bool?
    /// The pill's checkbox. Saved only when the update is taken.
    @State private var autoUpdate = true
    /// The checkbox shows only while no choice is stored: a user who turned
    /// auto update off is not asked again.
    private var asksAutoUpdate: Bool { autoUpdateChoice == nil }

    private var height: CGFloat { flat ? Tokens.Control.inline : Tokens.Control.chip }
    // The model chip's type and color on the same row (`AgentChipFace`);
    // only the update button brightens on hover.
    private var fontSize: CGFloat { flat ? Tokens.TypeSize.meta : Tokens.TypeSize.label }
    private var fontWeight: Font.Weight { flat ? .regular : .light }
    private var textColor: Color { hovered ? Tokens.text2 : Tokens.text4 }

    enum Face: Equatable {
        case ready(String)
        case installing
        case failed
    }

    /// Nil when there is nothing to show. A waiting build shows only once its
    /// zip is downloaded, so the tap goes straight to the swap and relaunch.
    static func face(_ updater: UpdaterService) -> Face? {
        switch updater.phase {
        // Auto update turned on by the user: the build installs in the
        // background (`autoUpdateTick`), so nothing asks for a tap.
        case .available(let v):
            if UpdaterService.autoUpdateEnabled && UpdaterService.autoUpdateChosen { return nil }
            return updater.prefetchedVersion == v ? .ready(v) : nil
        // The build is downloaded before the pill shows, so a tap goes straight
        // to the install. A fallback download (the cached zip gone) shows as
        // installing too: the pill never shows a download.
        case .updating: return .installing
        case .failed: return .failed
        case .unknown, .upToDate: return nil
        }
    }

    var body: some View {
        let face = Self.face(updater)
        ZStack {
            if let face {
                pill(face)
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: face)
    }

    private func pill(_ face: Face) -> some View {
        let working: Bool = {
            switch face {
            case .installing: return true
            case .ready, .failed: return false
            }
        }()
        let fill: Double = {
            switch face {
            case .ready, .failed: return 0
            case .installing: return 1
            }
        }()
        let isReady: Bool = { if case .ready = face { return true }; return false }()
        let shape = RoundedRectangle(cornerRadius: flat ? 8 : height / 2, style: .continuous)
        return HStack(spacing: 0) {
            Button {
                switch face {
                case .ready:
                    // Taking the update records the auto update box as the
                    // user's choice, ticked or not.
                    if asksAutoUpdate { autoUpdateChoice = autoUpdate }
                    updater.update()
                case .failed: updater.retry()
                case .installing: break
                }
            } label: {
                Text(label(face))
                    .sfFont(fontSize, weight: fontWeight)
                    .lineLimit(1)
                    .foregroundStyle(face == .failed ? Tokens.danger.opacity(0.92) : textColor)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, flat ? 7 : 10)
                    .frame(height: height)
                    // No fill at rest; the chips' smoked fill under the
                    // pointer, on this button only.
                    .background(SmokedChipFill(shape: shape, hovering: true)
                        .opacity(hovered && !working ? 1 : 0))
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .allowsHitTesting(!working)

            // Auto update, ticked by default, beside the update itself.
            if isReady && asksAutoUpdate {
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 1, height: 14)
                Button {
                    autoUpdate.toggle()
                } label: {
                    HStack(spacing: 6) {
                        LiquidGlassCheckbox(isOn: $autoUpdate, boxSize: 13, shape: .rounded)
                            .allowsHitTesting(false)
                        Text(compact ? L("updatePill.auto") : L("general.autoUpdate"))
                            .sfFont(fontSize, weight: fontWeight)
                            .lineLimit(1)
                            .foregroundStyle(Tokens.text4)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, flat ? 7 : 10)
                    .frame(height: height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .leading) {
            GeometryReader { geo in
                Rectangle()
                    .fill(.white.opacity(0.13))
                    .frame(width: max(0, geo.size.width * fill))
            }
            .clipShape(shape)
            .opacity(working ? 1 : 0)
            .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovered)
        .animation(.spring(response: 0.34, dampingFraction: 0.9), value: face)
    }

    private func label(_ face: Face) -> String {
        switch face {
        case .ready:          return L("updatePill.available")
        case .installing:     return L("about.installing")
        case .failed:         return L("about.updateFailed.short")
        }
    }
}
