import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI

/// Owns the notch panels for the lifetime of the app — one per screen the
/// `DisplayPlacement` setting covers, each pinned to its screen's top-center.
/// All panels share one `NotchModel` (one conversation, one Recent list); the
/// model's `activeDisplay` says which screen's island is unfurled, the rest
/// keep their resting notch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The live panels, keyed by `CGDirectDisplayID` so screen plug/unplug and
    /// layout changes diff cleanly against `NSScreen.screens`.
    private var panels: [CGDirectDisplayID: NotchPanel] = [:]
    private let model = NotchModel(ai: AppDelegate.makeService())
    private var inputFocusObserver: AnyCancellable?
    private var pageRepaintObserver: AnyCancellable?
    /// Watches the Force Touch pause so it can end itself when the window lapses.
    private var forceTouchPauseObserver: AnyCancellable?
    private var menuBarWorkObserver: AnyCancellable?
    private var menuBarBusyObserver: AnyCancellable?
    /// The wake-up that ends that pause. Re-armed on every change to the window.
    private var forceTouchPauseExpiry: DispatchWorkItem?
    /// Debounces the full-screen re-evaluation: Space/app-activation events can
    /// arrive in bursts, and the on-screen window list settles a beat after them,
    /// so coalesce into one deferred `updateFullScreenHiding()`.
    private var fullScreenUpdateWork: DispatchWorkItem?
    /// Bumped per scheduled check, so a newer one retires the older follow-ups.
    private var fullScreenUpdateGeneration = 0
    private var fullScreenPoll: Timer?
    private var screenPresenceObserver: AnyCancellable?
    /// Retains the explicit Dot Dock artwork. AppKit's default tile can re-read
    /// the bundle icon after an accessory app becomes regular, so Dot owns the
    /// tile content directly; Original removes the view and restores default
    /// Dock rendering.
    private var appIconDockView: NSView?
    /// Dot follows the system's effective light/dark appearance even though the
    /// notch windows themselves deliberately render with a dark appearance.
    private var appIconAppearanceObservation: NSKeyValueObservation?

    /// Pick the live backend for the selected provider when an API key is
    /// available (env var or the stored entry from Settings), otherwise fall
    /// back to the offline stub so the UI still works out of the box.
    private static func makeService() -> AIService {
        // Past the trial with no license, nothing answers (`NotchiLicense`).
        if LicenseLock.isLocked { return LockedAIService() }
        let provider = APIKeyStore.selectedProvider
        // Codex is keyless — it authenticates via the user's `codex login`, not an
        // API key — so it bypasses the key guard entirely. If the CLI isn't installed
        // / signed in, the service still builds and surfaces a helpful error on use
        // (and `isConfigured` reports false so the UI prompts setup first).
        if provider == .codex {
            return CodexCLIService(model: APIKeyStore.effectiveModel(for: .codex))
        }
        // Claude Code is the same keyless pattern: the user's own `claude` sign-in,
        // no API key. See `ClaudeCLIService` for the compliance posture.
        if provider == .claudeCode {
            return ClaudeCLIService(model: APIKeyStore.effectiveModel(for: .claudeCode))
        }
        // Grok CLI is the same keyless pattern — the user's own `grok login`
        // (browser OAuth) or `XAI_API_KEY`, no key of ours. See `GrokCLIService`.
        if provider == .grokCode {
            return GrokCLIService(model: APIKeyStore.effectiveModel(for: .grokCode))
        }
        // GitHub Copilot CLI is the same keyless pattern — the user's own
        // `copilot login` / `gh` sign-in, no key of ours. See `CopilotCLIService`.
        if provider == .copilotCode {
            return CopilotCLIService(model: APIKeyStore.effectiveModel(for: .copilotCode))
        }
        // Cursor CLI is the same keyless pattern — the user's own
        // `cursor-agent login` (browser OAuth) or `CURSOR_API_KEY`, no key of ours.
        // See `CursorCLIService`.
        if provider == .cursorCode {
            return CursorCLIService(model: APIKeyStore.effectiveModel(for: .cursorCode))
        }
        // Command Code is the same keyless pattern — the user's own `cmd login`
        // account, no key of ours. See `CommandCodeCLIService`.
        if provider == .commandCode {
            return CommandCodeCLIService(model: APIKeyStore.effectiveModel(for: .commandCode))
        }
        // pi is the same keyless pattern — whichever providers the user signed pi
        // into with its own `/login`, no key of ours. See `PiCLIService`.
        if provider == .piCode {
            return PiCLIService(model: APIKeyStore.effectiveModel(for: .piCode))
        }
        // dsh runs on the key saved in its own settings. See `DshCLIService`.
        if provider == .dshCode {
            return DshCLIService(model: APIKeyStore.effectiveModel(for: .dshCode))
        }
        // A custom endpoint is gated on being *configured* (URL + model), not on a
        // key: a local server authenticates nobody, so an empty key is a normal
        // setup there and the request simply goes out without an auth header.
        if provider == .custom {
            guard CustomProvider.isConfigured else { return StubAIService() }
            return makeService(provider: provider,
                               apiKey: APIKeyStore.keyOrEmpty(for: provider),
                               model: APIKeyStore.effectiveModel(for: provider))
        }
        guard let key = APIKeyStore.current(for: provider) else {
            return StubAIService()
        }
        let model = APIKeyStore.effectiveModel(for: provider)
        return makeService(provider: provider, apiKey: key, model: model)
    }

    /// Build the concrete client for `provider` at an explicit `model` (nil ⇒ the
    /// provider default). Factored out of `makeService()` so the light-task router
    /// (XII-132) can build a second service pinned to the provider's light model
    /// without duplicating the Anthropic-vs-OpenAI client selection. Same protocol
    /// split as the main path — nothing else about a request changes.
    static func makeService(provider: Provider, apiKey: String, model: String?) -> AIService {
        if LicenseLock.isLocked { return LockedAIService() }
        // Codex is a subprocess backend, not HTTP — route it before the client split
        // (the `apiKey` is ignored; it authenticates via `codex login`). Defensive:
        // the no-arg `makeService` already special-cases it, but any other caller
        // (regenerate-with-model) lands here too.
        if provider == .codex {
            return CodexCLIService(model: model)
        }
        if provider == .claudeCode {
            return ClaudeCLIService(model: model)
        }
        if provider == .grokCode {
            return GrokCLIService(model: model)
        }
        if provider == .copilotCode {
            return CopilotCLIService(model: model)
        }
        if provider == .cursorCode {
            return CursorCLIService(model: model)
        }
        if provider == .commandCode {
            return CommandCodeCLIService(model: model)
        }
        if provider == .piCode {
            return PiCLIService(model: model)
        }
        if provider == .dshCode {
            return DshCLIService(model: model)
        }
        if provider.isOpenAICompatible {
            return OpenAICompatAIService(provider: provider, apiKey: apiKey, model: model)
        } else {
            return AnthropicAIService(provider: provider, apiKey: apiKey, model: model)
        }
    }

    /// True when a real key is available for the selected provider — i.e. the
    /// backend `makeService` builds is live rather than the offline stub. Drives
    /// the result view's "set up your model" prompt when false.
    private static func isConfigured() -> Bool {
        let provider = APIKeyStore.selectedProvider
        // Codex / Claude Code are "configured" when the CLI is installed and signed
        // in, not when a key is stored (they have none).
        if provider == .codex { return CodexCLIService.isAvailable }
        if provider == .claudeCode { return ClaudeCLIService.isAvailable }
        if provider == .grokCode { return GrokCLIService.isAvailable }
        if provider == .copilotCode { return CopilotCLIService.isAvailable }
        if provider == .cursorCode { return CursorCLIService.isAvailable }
        if provider == .commandCode { return CommandCodeCLIService.isAvailable }
        if provider == .piCode { return PiCLIService.isAvailable }
        if provider == .dshCode { return DshCLIService.isAvailable }
        // The custom endpoint is "configured" when it has a URL and a model id —
        // its key is optional (see `CustomProvider`).
        if provider == .custom { return CustomProvider.isConfigured }
        return APIKeyStore.current(for: provider) != nil
    }

    /// Point the model at the right backend AND tell it whether that backend is
    /// live, so both move together. Called at launch and whenever Settings saves a
    /// key / switches providers.
    private func syncService() {
        model.setService(AppDelegate.makeService())
        model.isConfigured = AppDelegate.isConfigured()
    }
    /// The menu bar item and its menu — the app's one always-visible handle
    /// besides the notch. Held for the app's lifetime; `nil` is never the state
    /// (hiding the icon tears down the status item inside the controller, not
    /// the controller itself).
    private var menuBar: MenuBarController?
    /// Local key monitor backing ⌘, → Settings. App-scoped (not a global Carbon
    /// hot key), so ⌘, only opens Settings while Notch is frontmost and stays out
    /// of every other app's way. Held so it lives for the app's lifetime.
    private var settingsHotKeyMonitor: Any?
    /// The user-configurable global shortcut that toggles the panel open/closed.
    /// The default is a double-tap of ⌥ (held by `summonDoubleTap`); a recorded
    /// chord uses `summonHotKey` instead. Exactly one is live at a time. Both are
    /// held strongly so they stay registered and rebuilt whenever the Settings →
    /// General recorder changes the config; both `nil` while disabled.
    private var summonHotKey: HotKey?
    private var cardHotKey: HotKey?
    private var cardDoubleTap: DoubleTapModifierMonitor?
    /// The global "take a screenshot and ask Notchi" shortcut (`SummonHotKey.screenshot`).
    private var screenshotHotKey: HotKey?
    /// Scoped Carbon hot key for `.dictate` (⌘D) while a non-activating panel is
    /// open and key with `NSApp` inactive. When the user opens the menu bar card
    /// (or notch) without activating the app, macOS can route ⌘-chords to the
    /// frontmost app's menu bar instead of our local event monitor; claiming the
    /// chord only while our panel holds focus lets ⌘D work immediately without
    /// stealing focus or interfering with other apps once the panel closes.
    private var dictateHotKey: HotKey?
    /// The same for `.quote` (⌘⇧L).
    private var quoteHotKey: HotKey?
    private var screenshotDoubleTap: DoubleTapModifierMonitor?
    private var screenshotBothSides: BothSidesModifierMonitor?
    private var summonDoubleTap: DoubleTapModifierMonitor?
    /// Every complete user-authored `[shortcut, prompt]` binding. The closure for
    /// each registration captures only its stable id and reads the current prompt
    /// at fire time, so editing prompt text needs no hot-key churn.
    private var promptHotKeys: [UUID: HotKey] = [:]
    /// Modifier-only prompt bindings use the same clean double-tap recognizer as
    /// summon; Carbon hot keys cannot represent a bare modifier.
    private var promptDoubleTaps: [UUID: DoubleTapModifierMonitor] = [:]
    /// Experimental Force Touch entry into the same selected-text composer. It
    /// reads the user's pressure level live on every press.
    private var selectedTextForceClick: ForceClickMonitor?

    /// True while a prompt shortcut's selection capture is still in flight — the
    /// web-content path can wait a few hundred ms for a browser to build its
    /// accessibility tree, and a chord repeated inside that window must be ignored
    /// rather than start a second round.
    private var isCapturingSelection = false

    /// The app that was frontmost right before the panel opened. The open path
    /// activates Notch (see the `$open` observer) so accessibility-based input
    /// tools can reach the prompt field; this is who gets activation back when
    /// the panel closes, so the user lands exactly where they were.
    private var appToRestoreOnClose: NSRunningApplication?
    /// The screen whose panel last showed a page, for `recompositePanels`.
    private var lastPageDisplay: CGDirectDisplayID?

    /// The panel is wider/taller than the resting notch so the glass has room to
    /// unfurl downward. The SwiftUI view draws the notch at the top-center of
    /// this canvas; the empty area around it is fully transparent and
    /// click-through (see `ContentView`'s hit testing).
    private let canvasWidth: CGFloat = 760
    private let canvasHeight: CGFloat = NotchMetrics.canvasHeight

    /// How far the canvas extends ABOVE the screen's top edge — and it has to,
    /// or the island goes dead on the screen's very top row, which is exactly
    /// where a pointer thrown at the notch ends up.
    ///
    /// Shove the cursor up and macOS parks it at `y == screen.frame.maxY`: the
    /// boundary itself. Every rect test in the stack — the WindowServer's own
    /// routing included — is half-open (`[minY, maxY)`), so with the canvas top
    /// flush to that edge the topmost row belonged to NO window of ours. The
    /// press was delivered to whatever sat underneath instead: traced, it showed
    /// up on the global monitor with `window=none` and nothing after it, while
    /// the same click a few points lower opened in 15ms.
    ///
    /// Nothing exists above the screen edge to steal, so the strip costs
    /// nothing; `makePanel` insets the content by the same amount, which keeps
    /// every drawn pixel exactly where it was.
    static let canvasTopOverreach: CGFloat = 4

    /// Displays whose panel sits in the top-right corner instead of the top
    /// centre, because the system's Dynamic Island owns the centre (see
    /// `isIslandScreen`). These panels have no resting island: they stay ordered
    /// out until the menu bar item or the summon shortcut opens them.
    private var cornerDisplays: Set<CGDirectDisplayID> = []

    /// The floating card's distance from the menu bar's bottom and from the
    /// screen's right edge — one value for both. Same as the detached window's
    /// `screenMargin`, the other window that floats free of the notch.
    private static let cornerInset: CGFloat = NotchMetrics.floatingInset
    /// Each corner panel's frame at rest, from `position`.
    private var cornerFrames: [CGDirectDisplayID: NSRect] = [:]
    /// Corner panels placed under the menu bar icon (`statusItemAnchor`). They
    /// fade in and out where they are instead of flying from the screen's edge,
    /// and the drag offset does not apply to them.
    private var anchoredCorners: Set<CGDirectDisplayID> = []
    private let cornerFlight = WindowFlight()
    /// How far the user has dragged the card from the top-right corner. Kept
    /// across launches; the card's position menu puts it back to zero.
    private var cardOffset: CGSize = {
        let stored = UserDefaults.standard.array(forKey: AppDelegate.cardOffsetKey) as? [Double]
        guard let stored, stored.count == 2 else { return .zero }
        return CGSize(width: stored[0], height: stored[1])
    }()
    private static let cardOffsetKey = "cardOffset"
    /// The pointer and the offset when a card drag began.
    private var cardDrag: (mouse: NSPoint, offset: CGSize)?

    /// Resolve a duplicate-instance launch: the NEWEST instance survives (in the
    /// reinstall flow that's the freshly installed build; in the Xcode dev loop
    /// it's the copy you just ran) and every older duplicate is told to quit.
    /// Returns true when a newer instance exists — the caller (this launch)
    /// should bow out. The ordering is strict (launch date, pid as tiebreak) so
    /// two instances racing through this guard can never both conclude "I win"
    /// — or both quit.
    private func resignedToNewerInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else { return false }

        // Strict total order: older launch date loses; identical/unknown dates
        // fall back to pid (monotonic enough for two copies spawned seconds apart).
        func loses(_ a: NSRunningApplication, to b: NSRunningApplication) -> Bool {
            if let la = a.launchDate, let lb = b.launchDate, la != lb { return la < lb }
            return a.processIdentifier < b.processIdentifier
        }

        if others.allSatisfy({ loses($0, to: me) }) {
            // This launch is the newest claim — sweep the stale copies out.
            others.forEach { $0.terminate() }
            return false
        }
        return true   // an even newer instance exists; it runs the same sweep
    }

    private func hasOtherInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != me }
    }

    func applicationWillTerminate(_ notification: Notification) {
        TelegramBridge.shared.restoreLidSleep()
        SignalBridge.shared.stop()
        FeishuBridge.shared.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MessageDissolve.warm()
        LiquidGlassMetalContext.warm()
        // Before any window is built, so each one opens in the chosen theme.
        AppearanceStore.shared.applyTheme()
        DoubleClickPress.install()
        NotchPanel.islandScreenRect = { [weak self] display in
            self?.model.islandScreenRect(on: display)
        }
        // `current_context` reads the app before Notchi; start watching now.
        _ = FrontAppTracker.shared
        // Register the message tones before the first send needs them.
        DispatchQueue.main.async { MessageTone.prepare() }
        // Right-click → Quote on selected answer text in the notch and the
        // menu bar card replies into the thread on screen.
        SelectionQuote.fallback = { [weak model] in
            guard let model, !model.searchableTurns.isEmpty else { return nil }
            return { quote in
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    model.beginReply(quote: quote)
                }
            }
        }
        // Single-instance guard — must run before anything else builds state.
        // Duplicate instances are real here: the relaunch in
        // `scripts/reinstall.sh` races LaunchServices (an `open` that reported
        // -600 can still land its queued launch after the direct-spawn fallback
        // already fired), and overlapping reinstall passes interleave their
        // pkill→open sequences. LaunchServices only dedups launches that go
        // through it — a directly-spawned binary bypasses that — and nothing
        // in-app stopped a second copy, so once doubled the app stayed doubled.
        // A banner tap launches whichever Notchi.app LaunchServices picks for the
        // bundle id, which can be a different copy (the Xcode DerivedData build)
        // than the one running. Such a launch is not a default launch: forward
        // the tap to the running copy and quit, instead of replacing it.
        let isDefaultLaunch = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ?? true
        if !isDefaultLaunch, hasOtherInstance() {
            NotificationService.shared.configureAsTapForwarder()
            return
        }
        if resignedToNewerInstance() {
            NSApp.terminate(nil)
            return
        }

        // Measure the stock slider knob here, while nothing is rendering: doing
        // it lazily from a settings row's body re-enters SwiftUI's view graph
        // mid-update and aborts (see `NativeDetentSlider.knobWidth`).
        NativeDetentSlider.primeMetrics()

        // Agent app by default: no Dock icon, no app menu — it's a pure overlay.
        // The user can opt into a Dock icon (Settings → General), which flips this
        // to `.regular`; `applyDockIconVisibility` reads the persisted choice.
        applyDockIconVisibility()

        // Restore the chosen artwork only after the activation policy has created
        // the app's Dock identity. Applying it before `.regular` can be overwritten
        // when AppKit installs the bundle's primary icon into the new Dock tile.
        applyAppIconStyle()

        // Keep `.underIcon` for existing installs whose key was unset; new
        // installs default to `.right` (see `MenuBarCardPlacement.current`).
        MenuBarCardPlacement.seedDefaultForExistingInstalls()

        // …and the menu bar item, the counterpart handle: with no Dock icon the
        // status menu is the only way in that doesn't require remembering the
        // summon shortcut or reaching the notch (full-screen Spaces cover it).
        installMenuBar()

        // Before anything reads the Force Click rung: an unset key now means off
        // (see `ForceClickPressure.current`), so an existing install has its old
        // implicit `.medium` written down here, once, rather than being disarmed
        // by the changed default.
        ForceClickPressure.seedDefaultForExistingInstalls()

        // Trace the click level's press → unfurl path (see `ClickOpenProbe`) —
        // temporary instrumentation for the "sometimes takes two clicks" report.
        ClickOpenProbe.shared.start(model: model)
        #if DEBUG
        // Local-only diagnostics, present only when scripts/reinstall.sh built
        // the gitignored NotchGlass/LocalDiag into this bundle.
        if let dir = Bundle.main.privateFrameworksPath {
            dlopen(dir + "/libNotchLocalDiag.dylib", RTLD_NOW)
        }
        #endif

        // Local-only UI smoothness & responsiveness monitor (FPS, hitch rate,
        // open latency, main-thread stalls → Application Support/Notchi/perf-metrics.json).
        ClientPerfMonitor.shared.start(model: model)

        // Build the open panel once, unseen, after launch has settled, so the
        // first click doesn't stall on it (see `NotchModel.prewarmPanel`).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.model.prewarmPanel(on: self.model.activeDisplay ?? self.preferredScreen()?.displayID)
        }

        prewarmWorkspaceWindow(after: 4)

        // Seed the configured flag to match the service the model launched with.
        model.isConfigured = AppDelegate.isConfigured()

        // …and re-seed it once a CLI's binary resolution lands. For the CLI
        // providers "configured" IS "the binary resolved and you're signed in",
        // and that answer is resolved asynchronously (`warmUp()` below) — a read
        // taken here, on a cold cache, is always `false`, and without this
        // observer it would latch for the whole session. Registered *before* the
        // warm-ups so the probe can't finish into a window where nobody is
        // listening.
        NotificationCenter.default.addObserver(
            forName: .cliAvailabilityResolved, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = AppDelegate.isConfigured()
                guard now != self.model.isConfigured else { return }
                // Only the flag moves: a CLI provider's service is built keyless
                // (`makeService` never returns the stub for one), so the backend
                // was already the right object — it was the *claim* about it that
                // was stale.
                self.model.isConfigured = now
            }
        }

        // Start sampling mouse movement so a hover-open can read the cursor's
        // approach vector — the entry physics in `NotchIsland` feed on it.
        MouseVelocityTracker.shared.start()

        // Read the user's shell PATH first — every CLI lookup below needs it, and
        // it costs an interactive login shell, so it must not land on the main
        // thread mid-render.
        ShellEnvironment.warmUp()
        // Resolve the `codex` / `claude` / `grok` / `cursor-agent` / `cmd` / `pi`
        // binaries off-main now, so the first time Settings asks `isAvailable` (a
        // SwiftUI render) it reads a warm cache instead of paying the smoke-test
        // spawn on the main thread.
        CodexCLIService.warmUp()
        ClaudeCLIService.warmUp()
        GrokCLIService.warmUp()
        CopilotCLIService.warmUp()
        CursorCLIService.warmUp()
        CommandCodeCLIService.warmUp()
        APIKeyStore.warmDeepRelayCLIToken()
        PiCLIService.warmUp()
        DshCLIService.warmUp()
        // Connect the signed-in connectors now, so their tools are ready by
        // the first question. Servers from mcp.json and other apps stay off
        // (`MCPConfig.userServersEnabled`).
        MCPHub.shared.reload()
        MCPConnectorAuth.shared.onChatConnectorReady = { [weak self] connector in
            self?.model.continueAfterConnectorConnected(connector)
        }
        // Same reason: resolving the proxy may spawn a login shell, and the first
        // agent run must not wait on it.
        ProxyConfig.warmUp()

        // Quiet daily update check, deferred past launch so it never competes
        // with first paint. Result only ever surfaces as the gear dot.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let runningVersion = UpdaterService.currentVersion
            Task.detached(priority: .background) {
                NotchiSourceTool.pruneOldVersions(currentVersion: runningVersion)
                LinkCardStore.pruneDiskCache()
            }
            // Every launch checks, throttle or not: the running version may
            // have just changed, and an earlier "up to date" no longer holds.
            UpdaterService.shared.check()
            // Versions the update policy names get the card from the resting
            // notch (see `UpdatePrompt`).
            UpdatePrompt.shared.start(model: self.model) { [weak self] in
                self?.updatePromptDisplay()
            }
            // The license card uses the same screen rule (see `LicensePrompt`).
            _ = NotchiLicense.shared
            #if DEBUG
            // NOTCH_LICENSE_FORCE=<License JSON>: this license in place of the
            // gateway's for the whole run (`check-license.mjs`).
            if let text = ProcessInfo.processInfo.environment["NOTCH_LICENSE_FORCE"],
               let forced = try? JSONDecoder().decode(NoNoAccount.Snapshot.License.self, from: Data(text.utf8)) {
                NotchiLicense.shared._debugForce(forced)
            }
            #endif
            LicensePrompt.shared.start(model: self.model) { [weak self] in
                self?.updatePromptDisplay()
            }
            // Touch the What's New service so it resolves the "unseen version"
            // cue (and records the first-launch baseline) off the launch path.
            // Notes are bundled into the app — there's nothing to fetch.
            _ = WhatsNewService.shared
            // Refresh the curated model manifest (shortlists + default models,
            // hot-updated from the website) on the same quiet cadence.
            await RemoteModelManifest.refreshIfDue()
        }

        // Register with nono at launch rather than on first use, so every install
        // on this version has an account a grant can reach. Retried with backoff:
        // a login-item launch often comes before the network is up.
        Task { @MainActor in
            for delay: UInt64 in [0, 30, 120, 600] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                await NoNoAccount.shared.load()
                // The unified threads guide is decided before the notch first
                // opens, so the open never draws the plain prompt first.
                model.maybeStartUnifiedIntro()
                // Read the nudge policy now, so the first open can decide from it.
                await FeatureNudges.shared.refreshIfDue()
                model.maybeStartFeatureNudge()
                await Announcements.shared.refreshIfDue()
                model.maybeShowAnnouncement()
                if NoNoAccount.shared.hasToken {
                    async let catalog: Void = ModelCatalogStore.shared.loadNono()
                    async let pages: Void = PagesService.shared.refreshList()
                    _ = await (catalog, pages)
                    break
                }
            }
        }

        rebuildPanels()
        model.installThreadPullMonitor()
        // Services a previous instance left running when it died (Signal
        // daemon, MCP servers) end before this instance starts its own.
        ShellEnvironment.reapOrphanedServices()
        // The user's own Telegram bot, when one is set up (`TelegramBridge`).
        TelegramBridge.shared.model = model
        RenderCounter.watch(model)
        TelegramBridge.shared.start()
        // Signal channel via local `signal-cli`, when linked (`SignalBridge`).
        SignalBridge.shared.model = model
        SignalBridge.shared.start()
        // Feishu / Lark channel via WebSocket long connection (`FeishuBridge`).
        FeishuBridge.shared.model = model
        FeishuBridge.shared.start()
        // The account's own email address, for the `mailbox` tool.
        Task {
            await NotchiMailbox.shared.refresh()
            await NotchiMailbox.shared.refreshInbox()
            await NotchiPhone.shared.refresh()
        }

        // The one and only first run: the screen goes black, the mark becomes a
        // real 3D object, spins once and flies into the notch — and the panel
        // opens on the chat prompt where it lands (see `IntroAnimation`). Deferred
        // a beat so the panels have settled into place first; the intro then owns
        // the screen until it hands back.
        if OnboardingService.shared.showIntro, let screen = preferredScreen() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                IntroAnimation.shared.play(on: screen, veiled: { [weak self] in
                    // Once the veil is opaque the resting island is invisible
                    // anyway — take it off the screen for the rest of the intro.
                    // Left up, it is the only key-capable window we own while a
                    // full-screen `.screenSaver` overlay is in front, so AppKit
                    // records it as the app's key window on activation while the
                    // window server refuses to grant it. That wedged pair
                    // (`NSApp.keyWindow === panel` but `isKeyWindow == false`)
                    // makes every later `makeKey` a silent no-op, and the prompt
                    // opens unfocused. Ordered out, it can't be picked — so the
                    // `makeKeyAndOrderFront` that brings it back at the end of the
                    // intro is a first request, and it lands.
                    guard let self, let id = screen.displayID else { return }
                    self.panels[id]?.orderOut(nil)
                }) {
                    OnboardingService.shared.markIntroDone()
                    withAnimation(.spring(response: 0.46, dampingFraction: 0.78)) {
                        self.model.offerWelcomeGuide()
                        self.model.mode = .idle
                        self.model.openPanel(on: screen.displayID)
                    }
                }
            }
        }

        // When the panel opens (on hover), make the active screen's panel the
        // key window so keystrokes land in the prompt field immediately — no
        // extra click needed — and ALSO activate the app itself. Key status
        // alone routes physical keystrokes and Apple's own dictation (both ride
        // the in-process text-input context), but third-party voice/dictation
        // tools (Typeless & co.) locate the field to fill via the Accessibility
        // API's *focused application*, which follows app activation — while we
        // stay inactive they see no focused field, or type into the app behind
        // us. Activation is what makes the prompt reachable to them; the app
        // that was frontmost is recorded and re-activated on close so focus
        // returns where the user was. (With the default `.accessory` policy the
        // menu bar stays with the front app even while we're active.) Keyed on
        // (open, activeDisplay) together so a display *switch* while open hands
        // the keyboard over with the island.
        // An open that names no screen lands where the pointer is.
        model.summonDisplay = { [weak self] in self?.displayForSummon() }
        model.isCornerDisplay = { [weak self] in self?.cornerDisplays.contains($0) ?? false }
        // The Notchi window is an ordinary window: while it is up Notchi is in
        // the Dock and ⌘Tab, so it can be found behind other windows. After
        // it closes the Dock follows the user's setting again.
        WorkspaceWindowController.shared.onVisibilityChange = { [weak self] shown in
            guard let self else { return }
            if shown {
                if NSApp.activationPolicy() != .regular {
                    // Switching from `.accessory` to `.regular` does a synchronous
                    // Dock / WindowServer handshake; defer it past the window's
                    // reveal so it does not hold the animation back.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        guard WorkspaceWindowController.shared.isVisible else { return }
                        // The user may have gone to another app since: then
                        // the Dock tile appears without taking it back.
                        let wasActive = NSApp.isActive
                        if NSApp.activationPolicy() != .regular {
                            NSApp.setActivationPolicy(.regular)
                        }
                        if wasActive { NSApp.activate(ignoringOtherApps: true) }
                        DispatchQueue.main.async { self.applyAppIconStyle() }
                    }
                }
            } else {
                self.applyDockIconVisibility()
            }
        }
        WorkspaceWindowController.shared.handoffSource = { [weak self] in
            guard let self else { return .init(card: nil, body: nil, rest: { $0.frame }, leave: { _ in }) }
            let active = self.model.open ? self.model.activeDisplay : nil
            var body = active.flatMap { self.model.islandScreenRect(on: $0) }
            let panel = active.flatMap { self.cornerDisplays.contains($0) ? self.panels[$0] : nil }
            let card = body != nil && panel?.isVisible == true ? panel : nil
            // The chat's column is empty beside its bubbles.
            if card != nil, MenuBarChat.takesOver(self.model) { body?.size.width = MenuBarChat.cardComposerWidth }
            return .init(card: card, body: body,
                         rest: { [weak self] in self?.restingPlace(on: $0) ?? $0.frame },
                         leave: { [weak self] gone in
                guard let self, let active, let card,
                      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
                if gone {
                    card.orderOut(nil)
                    self.model.cardLeft.send()
                } else {
                    self.dissolveCorner(active)
                }
            })
        }
        model.onCardDrag = { [weak self] ended in self?.dragCard(ended: ended) }
        model.onCardPositionReset = { [weak self] in self?.resetCardPosition() }
        model.cardMoved = { [weak self] in self?.cardOffset != .zero }
        model.cardOrigin = { [weak self] window in
            guard let self, let screen = window.screen else { return nil }
            return self.menuBar?.cardOrigin(on: screen, barHeight: Self.menuBarHeight(of: screen))
        }
        model.onCardLaunch = { [weak self] in self?.menuBar?.cardLaunched() }
        model.onCardFolding = { [weak self] in self?.menuBar?.cardFolding() }
        model.onCardLanding = { [weak self] in self?.menuBar?.cardLanded() }
        model.cardAnchored = { [weak self] in
            guard let self, let id = self.model.activeDisplay else { return false }
            return self.anchoredCorners.contains(id)
        }
        model.onCardFlight = { [weak self] flying in
            guard let self else { return }
            if flying {
                if let active = self.model.activeDisplay { self.slideCorner(active, out: true) }
            } else {
                // A reopen turned the flight back; a finished one has closed.
                DispatchQueue.main.async {
                    guard self.model.open, let active = self.model.activeDisplay,
                          self.cornerDisplays.contains(active) else { return }
                    self.slideCorner(active, out: false)
                }
            }
        }
        // macOS 26 draws `glassEffect` in the window server. When a page with
        // glass leaves (Settings, History, What's New, a result, routines, an
        // agent's detail), the server sometimes does not clear the area it
        // covered, and its old pixels stay on the display until something else
        // redraws there. A screenshot re-composites every window, so the residue
        // never shows in one. Once the switch has settled, recomposite the
        // whole panel.
        // Any page swap can leave glass residue; trigger only when a surface
        // or page actually changes rather than on every unrelated model write
        // (typing, hover, or settings section switches).
        pageRepaintObserver = Publishers.MergeMany(
            model.$open.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$showSettings.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$showWhatsNew.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$showHistory.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$agentDetailTaskID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$mode.map { _ in () }.eraseToAnyPublisher()
        )
            .dropFirst(6)
            .debounce(for: .milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.recompositePanels() }
        inputFocusObserver = model.$inputFocusNonce
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    guard self.model.open else { return }
                    if self.model.activeDisplay == NotchModel.workspaceDisplay {
                        self.focusWorkspaceWindow()
                        return
                    }
                    let target = self.model.activeDisplay.flatMap { self.panels[$0] }
                        ?? self.preferredScreen()?.displayID.flatMap { self.panels[$0] }
                        ?? self.panels.values.first
                    for p in self.panels.values where p !== target && p.isKeyWindow {
                        p.resignKey()
                    }
                    NSApp.activate(for: target)
                    target?.makeKeyAndOrderFront(nil)
                    self.syncPanelHotKeys()
                }
            }
        model.onOpenStateDidChange = { [weak self] isOpen, active in
            self?.handleOpenStateChange(isOpen: isOpen, active: active)
        }
        handleOpenStateChange(isOpen: model.open, active: model.activeDisplay)

        // The Force Touch pause (the popup's power chip). Two jobs: keep the menu
        // bar's own handle installed while it runs, since that is the only place
        // the gesture can be brought back early, and arm the wake-up that ends the
        // window. `@Published` replays the current value on subscribe, so a pause
        // restored from a previous launch is armed here too.
        forceTouchPauseObserver = model.$forceTouchDisabledUntil
            .removeDuplicates()
            .sink { [weak self] until in
                guard let self else { return }
                self.forceTouchPauseExpiry?.cancel()
                self.forceTouchPauseExpiry = nil
                if let until, until > Date() {
                    let work = DispatchWorkItem { [weak self] in
                        self?.model.resumeForceTouch()
                    }
                    self.forceTouchPauseExpiry = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + until.timeIntervalSinceNow,
                                                  execute: work)
                }
                self.menuBar?.apply()
            }

        // Debug aid: NOTCH_DEMO_SCREEN_WATCH=1 shows the screen-watch capsule
        // for 20 seconds after launch.
        if ProcessInfo.processInfo.environment["NOTCH_DEMO_SCREEN_WATCH"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                ScreenWatchIndicator.shared.show(reason: "Reading the terminal error")
                ScreenWatchIndicator.shared.finish(after: 20)
            }
        }
        // Debug aid: NOTCH_OPEN=1 opens the panel at launch (and optionally seeds
        // a result via NOTCH_DEMO=1) so the expanded glass can be inspected
        // without a live hover. No effect in normal use.
        let env = ProcessInfo.processInfo.environment
        // NOTCH_OPEN_CARD=1 opens the menu bar icon's card a second after
        // launch, once the status item has a frame. Screenshot aid only.
        // NOTCH_DEMO_APPEARANCE=light|dark overrides the app's appearance.
        // Screenshot aid only.
        switch env["NOTCH_DEMO_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        // NOTCH_OPEN_WINDOW=1 opens the Notchi window a second after launch.
        // Screenshot aid only.
        if env["NOTCH_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.model.openWorkspace()
            }
        }
        #if DEBUG
        // NOTCH_WS_SCENARIO=/path/log walks the conversation between the
        // window, the island and the card (`debugRunScenario`).
        // NOTCH_SCROLLBENCH=<out> NOTCH_SCROLLBENCH_SURFACE=<name>: scroll
        // timing for one surface (`ScrollBench`, `scripts/scroll-bench.sh`).
        // `scripts/scroll-bench.sh`: scroll timing off screen, in this
        // running app (`OffscreenScrollBench`).
        OffscreenScrollBench.install(model: model)
        // `scripts/settings-shot.sh`: Settings pages drawn off screen.
        OffscreenSettingsShot.install(model: model)
        VisualSnapshot.install()
        TMPClickProbe.install()
        if let out = env["NOTCH_SCROLLBENCH"] {
            let surface = env["NOTCH_SCROLLBENCH_SURFACE"] ?? "window"
            let island = NSScreen.screens.first { CGDisplayIsBuiltin($0.displayID ?? 0) != 0 }?.displayID
            ScrollBench.run(path: out, surface: surface, delay: Double(env["NOTCH_SCROLLBENCH_DELAY"] ?? "") ?? 3) { [weak self] in
                guard let self else { return }
                switch surface {
                case "card": self.toggleMenuBarCard(tip: false)
                case "island": self.model.openPanel(on: island ?? self.preferredScreen()?.displayID)
                case "history":
                    self.model.openPanel(on: island ?? self.preferredScreen()?.displayID)
                    self.model.showHistory = true
                case "archive": self.model.presentPage(.history)
                case "settings": self.model.presentPage(.settings)
                default: self.model.openWorkspace()
                }
            }
        }
        if let log = env["NOTCH_WS_SCENARIO"] {
            WorkspaceWindowController.shared.debugRunScenario(model: model, log: log)
        }
        // NOTCH_SNAPSHOT_WINDOW=/path/prefix draws the Notchi window into
        // prefix-<n>.png at the seconds listed in NOTCH_SNAPSHOT_AT ("3,6").
        if let prefix = env["NOTCH_SNAPSHOT_WINDOW"] {
            let times = (env["NOTCH_SNAPSHOT_AT"] ?? "3").split(separator: ",").compactMap { Double($0) }
            for (i, t) in times.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    WorkspaceWindowController.shared.debugSnapshot(to: "\(prefix)-\(i).png")
                }
            }
        }
        #endif
        if env["NOTCH_OPEN_CARD"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.toggleMenuBarCard(tip: false)
            }
            // NOTCH_DEMO_CARD_MENU=1 opens the card's ⋯ menu after it lands;
            // =cycle also shuts it 1.5 s later, opens it again, and shuts it
            // half way open (the spring turning round). Screenshot aid only.
            if let demo = env["NOTCH_DEMO_CARD_MENU"], demo == "1" || demo == "cycle" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    self?.model.isCardMoreMenuOpen = true
                }
                if demo == "cycle" {
                    for (t, open) in [(4.0, false), (5.5, true), (5.62, false)] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                            self?.model.isCardMoreMenuOpen = open
                        }
                    }
                }
            }
        }
        if env["NOTCH_OPEN"] == "1" {
            model.openPanel(on: preferredScreen()?.displayID)
            if env["NOTCH_DEMO_WELCOME"] != nil { model.offerWelcomeGuide() }
            // NOTCH_DEMO_GIFT="Title|1" shows the grant chip; an empty title
            // draws the welcome gift's name.
            if let gift = env["NOTCH_DEMO_GIFT"] {
                let parts = gift.split(separator: "|", omittingEmptySubsequences: false)
                let title = parts.first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
                let amount = parts.count > 1 ? Double(parts[1]) ?? 1 : 1
                NoNoAccount.shared.seedDemoGrant(title: title, amountUSD: amount)
            }
            if env["NOTCH_DEMO"] == "1" {
                // NOTCH_DEMO_TEXT lets us seed arbitrary markdown for inspecting
                // the answer renderer; falls back to the original one-liner.
                // NOTCH_DEMO_SOURCES="host.com,other.com" decorates the answer
                // with citation chips; NOTCH_DEMO_USED_CLIP=1 marks the question
                // clipboard-enriched. Both for screenshotting those real states.
                let sources: [WebSource] = (env["NOTCH_DEMO_SOURCES"] ?? "")
                    .split(separator: ",")
                    .map { WebSource(title: String($0), url: "https://\(String($0))", date: nil) }
                model.seedDemo(
                    question: env["NOTCH_DEMO_Q"] ?? "Explain liquid glass in one line",
                    answer: env["NOTCH_DEMO_TEXT"]
                        ?? "A material language built on translucency, refraction and flow — light passes **through** it, not just over it.",
                    sources: sources,
                    usedClipboard: env["NOTCH_DEMO_USED_CLIP"] == "1"
                )
            }
            // NOTCH_DEMO_INPUT=<line> types into the idle input (inline routing
            // hint shows; NOTCH_DEMO_INPUT_ROUTE=ask|note|remind pins the verb
            // via the Tab override); NOTCH_DEMO_SAVED=notes|reminders holds the
            // "Added to …" capture cue on screen. Screenshot aids only.
            if let line = env["NOTCH_DEMO_INPUT"], !line.isEmpty {
                let route: NotchModel.Panel?
                switch env["NOTCH_DEMO_INPUT_ROUTE"] {
                case "note":   route = .note
                case "remind": route = .reminder
                case "ask":    route = .chat
                default:       route = nil
                }
                model.seedDemoInput(line, route: route)
            }
            switch env["NOTCH_DEMO_SAVED"] {
            case "notes":     model.seedDemoSaved(toReminders: false)
            case "reminders": model.seedDemoSaved(toReminders: true)
            default: break
            }
            // NOTCH_DEMO_THREAD=1 seeds a long multi-turn conversation so the
            // scrolling/edge-fade of the result view can be inspected at launch
            // without any clicking. Debug aid only.
            if env["NOTCH_DEMO_THREAD"] == "1" {
                model.seedDemoThread()
            }
            // NOTCH_DEMO_NO_PEEK=1 hides the main thread's last answer above
            // the idle prompt. Screenshot aid only.
            if env["NOTCH_DEMO_NO_PEEK"] == "1" {
                model.unifiedThreadsEnabled = false
            }
            if let raw = env["NOTCH_DEMO_TURNS"], !raw.isEmpty {
                model.seedDemoTurns(raw)
            }
            // NOTCH_DEMO_HISTORY=1 expands the recent list at launch so the idle
            // panel (RECENT header + Clear pill) can be inspected without a hover.
            if env["NOTCH_DEMO_HISTORY"] == "1" {
                model.showHistory = true
            }
            #if DEBUG
            // TEMP: NOTCH_DEMO_AGENT=N seeds N settled agent cards + opens history.
            if let n = env["NOTCH_DEMO_AGENT"].flatMap({ Int($0) }), n > 0 {
                AgentTaskManager.shared._debugSeedSettled(n)
                model.showHistory = true
            }
            // NOTCH_DEMO_AGENT_COMPOSE=1 arms the agent compose (folder + engine
            // chips unfurl; the input hint reads the engine) so the compose
            // surface can be screenshotted. NOTCH_DEMO_AGENT_FOLDER names the
            // project the folder chip shows. Combine with NOTCH_DEMO_INPUT for
            // a typed task line. Screenshot aid only.
            if env["NOTCH_DEMO_AGENT_COMPOSE"] == "1" {
                model.enterAgentCompose()
                // Set the demo folder directly on the transient compose state —
                // passing it through enterAgentCompose(folder:) would persist it
                // as the real "last project" memory.
                if let path = env["NOTCH_DEMO_AGENT_FOLDER"] {
                    model.agentComposeFolder = URL(fileURLWithPath: path)
                }
                // NOTCH_DEMO_AGENT_PICKER=1 additionally opens the model+effort
                // quick picker card off the compose chip (the ⌘⇧I card), so the
                // popover itself can be screenshotted. Screenshot aid only.
                if env["NOTCH_DEMO_AGENT_PICKER"] == "1" {
                    model.showAgentPicker = true
                }
            }
            // NOTCH_DEMO_MAIN_OPEN=1 opens the main thread the way ↓ on the
            // empty prompt does, so the whole conversation can be shot.
            // Screenshot aid only.
            // NOTCH_DEMO_HOLD=1 keeps the panel open when the pointer is away
            // from it (the same hold Telegram setup uses), so a pose can be shot
            // while someone else is using the Mac.
            if env["NOTCH_DEMO_HOLD"] == "1" {
                TelegramBridge.shared.holdsPanel = true
            }
            if env["NOTCH_DEMO_MAIN_OPEN"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                    _ = self?.model.openMainThreadFromKey()
                }

            }
            // NOTCH_ASK=<line> sends one real question from the idle prompt, as
            // if typed, so a script can start a round without taking the mouse.
            if let line = env["NOTCH_ASK"], !line.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self else { return }
                    self.model.text = line
                    self.model.submit()
                }
            }
            // NOTCH_DEMO_SHELL=<command> poses an answer running that command
            // (NOTCH_DEMO_SHELL_Q is the question; NOTCH_DEMO_SHELL_CONFIRM=1
            // also raises the confirmation card a risky command gets).
            if let command = env["NOTCH_DEMO_SHELL"], !command.isEmpty {
                model._debugSeedShell(question: env["NOTCH_DEMO_SHELL_Q"] ?? command,
                                      command: command,
                                      confirm: env["NOTCH_DEMO_SHELL_CONFIRM"] == "1")
            }
            // NOTCH_DEMO_NEXT_Q=<question> puts a suggested next question under
            // the last answer once the thread is open.
            if let q = env["NOTCH_DEMO_NEXT_Q"], !q.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
                    self?.model._debugSetNextQuestion(q)
                }
            }
            #endif
        }
        #if DEBUG
        // NOTCH_DEMO_UPDATE=<version> pins the updater to "a build is waiting", so
        // the "Update to X" chips (idle bucket row + recent manage bar) can be
        // posed without a real newer release. Screenshot aid only.
        if let v = env["NOTCH_DEMO_UPDATE"], !v.isEmpty {
            UpdaterService.shared._debugPinAvailable(v)
            // With NOTCH_DEMO_UPDATE_AUTO=1 it also presses Update itself after a
            // beat — the REAL download and swap, against the real latest release.
            // How the update path gets exercised end to end without a pointer.
            if env["NOTCH_DEMO_UPDATE_AUTO"] == "1" {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    UpdaterService.shared.update()
                }
            }
        }
        // NOTCH_DEMO_UPDATE_PROMPT=<version> pins that build as waiting and
        // unfolds the update card right away, skipping the policy and every
        // timing condition. With NOTCH_DEMO_UPDATE_FLOW set too, Restart plays
        // the simulated install instead of a real one.
        if let v = env["NOTCH_DEMO_UPDATE_PROMPT"], !v.isEmpty {
            if env["NOTCH_DEMO_UPDATE_FLOW"] == nil {
                UpdaterService.shared._debugPinAvailable(v)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self,
                      let id = self.updatePromptDisplay() ?? self.panels.keys.first else { return }
                UpdatePrompt.shared._debugShow(on: id, version: v)
            }
        }
        // NOTCH_DEMO_LICENSE=offer unfolds the license card once the notch is at
        // rest; =activated simulates a purchase (with NotchiLicensePreview on),
        // which plays the activation ear. NOTCH_DEMO_LICENSE_RENDER=<dir>
        // writes the license surfaces to PNGs.
        #if DEBUG
        if let dir = env["NOTCH_DEMO_LICENSE_RENDER"], !dir.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                NotchiLicense.shared._debugRender(to: dir, model: self.model)
            }
        }
        // NOTCH_WINDOW_SNAPSHOT=<path prefix>: after NOTCH_WINDOW_SNAPSHOT_DELAY
        // seconds (default 4), every visible window of the app drawn into
        // <prefix>-<n>.png, then quit. The app draws its own windows, so no
        // screen recording permission and no pointer.
        if let prefix = env["NOTCH_WINDOW_SNAPSHOT"], !prefix.isEmpty {
            let delay = Double(env["NOTCH_WINDOW_SNAPSHOT_DELAY"] ?? "") ?? 4
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                var n = 0
                for window in NSApp.windows where window.isVisible {
                    guard let view = window.contentView, view.bounds.width > 40, view.bounds.height > 40,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: "\(prefix)-\(n).png"))
                    n += 1
                }
                exit(0)
            }
        }
        if let dir = env["NOTCH_LICENSE_AUDIT"], !dir.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                NotchiLicense.shared._debugAudit(dir: dir, model: self.model)
                exit(0)
            }
        }
        // NOTCH_DEMO_LICENSE=passport opens Settings with the purchase popup.
        if env["NOTCH_DEMO_LICENSE"] == "passport" {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                NotchiLicense.shared.wantsOffer = true
                self.model.settingsSection = InlineSettingsView.Section.model.rawValue
                self.model.openSettings()
            }
        }
        if let kind = env["NOTCH_DEMO_LICENSE"], kind == "offer" || kind == "activated" {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                NotchiLicense.shared._debugPresent(offer: kind == "offer")
            }
        }
        #endif
        // NOTCH_DEMO_UPDATE_FLOW=<version> plays the whole update story on a timer
        // (waiting → downloading → installing → failed) against no real release,
        // so the chip's transitions can be watched without one. Debug aid only.
        if let v = env["NOTCH_DEMO_UPDATE_FLOW"], !v.isEmpty {
            UpdaterService.shared._debugRunFlow(
                v, failing: env["NOTCH_DEMO_UPDATE_FAIL"] == "1",
                auto: env["NOTCH_DEMO_UPDATE_AUTO"] == "1")
        }
        // NOTCH_DEMO_AGENT_RUN=<activity line> seeds one RUNNING agent card
        // (prompt via NOTCH_DEMO_AGENT_PROMPT, elapsed seconds via
        // NOTCH_DEMO_AGENT_ELAPSED, default 3m40s). With NOTCH_OPEN=1 the row
        // shows inside the expanded Recent list; without it, the resting notch
        // plays its busy ears (live verb + clock). Screenshot aid only.
        if let activity = env["NOTCH_DEMO_AGENT_RUN"], !activity.isEmpty {
            let elapsed = env["NOTCH_DEMO_AGENT_ELAPSED"].flatMap(Double.init) ?? 220
            AgentTaskManager.shared._debugSeedRunning(
                prompt: env["NOTCH_DEMO_AGENT_PROMPT"] ?? "Demo agent task",
                activity: activity,
                elapsed: elapsed,
                // NOTCH_DEMO_AGENT_LOG=<n> fills the run's work trail with n
                // seeded entries, so the live detail page can be exercised at
                // realistic (hundreds-of-rows) size.
                logLines: env["NOTCH_DEMO_AGENT_LOG"].flatMap(Int.init) ?? 0
            )
            if env["NOTCH_OPEN"] == "1" { model.showHistory = true }
        }
        // NOTCH_DEMO_RESULT=<title> shows a finished task on the resting notch
        // (NOTCH_DEMO_RESULT_FAILED=1 for a failure), after NOTCH_DEMO_RESULT_AT
        // seconds (default 1). Screenshot aid only.
        if let title = env["NOTCH_DEMO_RESULT"], !title.isEmpty {
            let delay = env["NOTCH_DEMO_RESULT_AT"].flatMap(Double.init) ?? 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                RestingResult.shared.show(title, failed: env["NOTCH_DEMO_RESULT_FAILED"] == "1")
            }
        }
        // NOTCH_DEMO_FORCE=menu|answer poses the force-click box beside a point
        // on screen, so the real surface can be shot without a trackpad press.
        // `menu` opens the composer over NOTCH_DEMO_FORCE_TEXT with the rows in
        // NOTCH_DEMO_FORCE_ROWS ("A|B|C"); `answer` opens the finished card for
        // NOTCH_DEMO_FORCE_Q / NOTCH_DEMO_FORCE_A. NOTCH_DEMO_FORCE_AT="x,y" is
        // in screenshot coordinates (top-left origin). Screenshot aid only.
        if let pose = env["NOTCH_DEMO_FORCE"], !pose.isEmpty {
            let screen = NSScreen.main?.frame ?? .zero
            let at = (env["NOTCH_DEMO_FORCE_AT"] ?? "")
                .split(separator: ",").compactMap { Double($0) }
            let point = at.count == 2
                ? NSPoint(x: screen.minX + at[0], y: screen.maxY - at[1])
                : NSPoint(x: screen.midX, y: screen.midY)
            let text = env["NOTCH_DEMO_FORCE_TEXT"]
                ?? "Der Termin wurde auf Donnerstag verschoben."
            if pose == "menu" {
                let rows = env["NOTCH_DEMO_FORCE_ROWS"]
                    ?? "Translate → En|Proofread|Summarize in three lines"
                // Demo rows are process-local: persisting them would overwrite
                // the user's actual Prompt shortcuts with `prompt: "Demo"`.
                PromptShortcutStore.debugOverride = rows.split(separator: "|").map {
                    PromptShortcut(prompt: "Demo", name: String($0),
                                   showsInForceTouch: true)
                }
            }
            // The answer half of the pose, on its own so `menu` can hand over to
            // it later through the very same controller — which is the real
            // "the box becomes the answer" morph, not a second window.
            let showAnswer = { [weak self] in
                guard let self else { return }
                let id = self.model.seedDemoDetachedThread(
                    question: env["NOTCH_DEMO_FORCE_Q"] ?? text,
                    answer: pose == "thinking" ? ""
                        : (env["NOTCH_DEMO_FORCE_A"]
                            ?? "The meeting was moved to Thursday."))
                DetachedSessionWindowController.presentCompactShortcut(
                    shortcutID: SelectedTextShortcutStore.actionID, threadID: id,
                    title: L("shortcuts.promptAction.window.context"),
                    model: self.model, near: point, sourceApplication: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if pose == "answer" || pose == "thinking" { return showAnswer() }
                DetachedSessionWindowController.presentCompactShortcutComposer(
                    shortcutID: SelectedTextShortcutStore.actionID,
                    selectedText: text, model: self.model, near: point,
                    sourceApplication: nil, forceTouch: true)
                // NOTCH_DEMO_FORCE_THEN=<seconds> runs the shortcut for us that
                // many seconds later, so a screen recording catches the whole
                // gesture — box, hand-off, answer — in one take.
                if let after = env["NOTCH_DEMO_FORCE_THEN"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + after,
                                                  execute: showAnswer)
                }
            }
        }
        #endif
        #if DEBUG
        // Debug aid: render Settings → Stats to a PNG and quit, so the pane can be
        // looked at without waking the machine or driving the pointer. No-op
        // unless NOTCH_STATS_SNAPSHOT names a file.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            StatsSnapshot.renderIfRequested(history: self.model.history)
        }
        #endif




        // Debug aid: NOTCH_SETTINGS=1 opens the panel straight into the inline
        // settings view at launch (via the same path as ⌘,) so it can be
        // inspected/screenshotted without a hover. Passing a category's raw name
        // instead (NOTCH_SETTINGS=Stats) opens that pane, so a screenshot doesn't
        // have to be clicked for. No effect in normal use.
        if let settings = env["NOTCH_SETTINGS"], !settings.isEmpty {
            let target = InlineSettingsView.Section(rawValue: settings)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                if let target { self.model.settingsSection = target.rawValue }
                // NOTCH_SETTINGS_WINDOW=1 opens Settings in the Notchi window
                // instead of the panel.
                if env["NOTCH_SETTINGS_WINDOW"] != nil {
                    self.model.presentPage(.settings)
                    return
                }
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            }
        }
        // Re-diff the panels when the screen layout changes (display added or
        // removed, resolution change, notebook lid open/close, etc.).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // The Settings → Display placement choice creates/destroys panels live.
        NotificationCenter.default.addObserver(
            forName: .displayPlacementChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildPanels()
            }
        }

        // The notch-less style changes the resting hover zone's height.
        NotificationCenter.default.addObserver(
            forName: .notchlessStyleChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildPanels()
            }
        }

        // The Settings → Appearance Notch mode toggle creates/destroys notch panels live.
        NotificationCenter.default.addObserver(
            forName: .notchModeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildPanels()
            }
        }

        // The Settings → General Dock-icon choice flips the activation policy live.
        NotificationCenter.default.addObserver(
            forName: .dockIconVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyDockIconVisibility()
            }
        }

        if AppIconStyleFeature.isEnabled {
            // The Settings → Appearance icon cards replace the live Dock / app-
            // switcher artwork. This is independent of whether the Dock icon is
            // currently visible; a later show still uses the stored choice.
            NotificationCenter.default.addObserver(
                forName: .appIconStyleChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.applyAppIconStyle()
                    self?.menuBar?.apply()
                }
            }
            // With a theme chosen in Settings the app's own appearance is fixed;
            // the Dock icon still follows macOS.
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard NSApp.appearance != nil, AppIconStyle.current.followsAppearance else { return }
                    self?.applyAppIconStyle()
                    NotificationCenter.default.post(name: .appIconAppearanceChanged, object: nil)
                }
            }
            appIconAppearanceObservation = NSApp.observe(
                \.effectiveAppearance,
                options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor in
                    guard AppIconStyle.current.followsAppearance else { return }
                    self?.applyAppIconStyle()
                    NotificationCenter.default.post(
                        name: .appIconAppearanceChanged,
                        object: nil)
                }
            }
        }

        // The Settings → General menu-bar-icon choice adds/removes the status
        // item live.
        NotificationCenter.default.addObserver(
            forName: .menuBarIconVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.menuBar?.apply()
            }
        }

        // Auto-hide the island while a full-screen app covers its (virtual-notch)
        // screen — see `HideNotchInFullscreen`. Entering/leaving native full screen
        // is a Space switch, and a borderless full-screen window shows up as an app
        // activation; watch both. The on-screen window list settles a beat after the
        // event fires, so the actual evaluation is deferred a moment (see
        // `scheduleFullScreenHidingUpdate`).
        // An app that goes full screen inside its own window (a browser's page
        // full screen) fires neither event, so the resting island also checks
        // every 1.5s — only when the toggle is on, a virtual-notch screen is
        // present, and the panel is closed (see `syncFullScreenPoll`).
        syncFullScreenPoll(isOpen: model.open)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(fullScreenStateMaybeChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil)
        workspaceCenter.addObserver(
            self,
            selector: #selector(fullScreenStateMaybeChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil)
        screenPresenceObserver = ScreenPresence.shared.changes
            .dropFirst()
            .sink { [weak self] away in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !away { self.updateFullScreenHiding() }
                    self.syncFullScreenPoll(isOpen: self.model.open)
                }
            }
        // The Settings → General "Hide in full screen" toggle re-evaluates now.
        NotificationCenter.default.addObserver(
            forName: .hideNotchInFullscreenChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateFullScreenHiding()
                self.syncFullScreenPoll(isOpen: self.model.open)
            }
        }

        // When the user saves an API key or switches providers in Settings,
        // rebuild the AI service so the next question goes live immediately — no
        // restart needed.
        NotificationCenter.default.addObserver(
            forName: .aiBackendChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncService()
            }
        }

        // The trial ending, or a license arriving, swaps the service: a locked
        // app answers nothing (`LockedAIService`).
        NotificationCenter.default.addObserver(
            forName: LicenseLock.changed_,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncService()
                if !LicenseLock.isLocked {
                    ChatLoopManager.shared.licenseUnlocked()
                    self?.model.resumeInterruptedAskRounds()
                }
            }
        }

        // Settings live *inside* the panel (see `InlineSettingsView`), so the
        // request just opens the panel straight into the settings view. Making the
        // panel open also makes it the key window (via the `$open` observer above),
        // so the API-key field can take keystrokes immediately.
        NotificationCenter.default.addObserver(
            forName: .openSettingsRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    // ⌘, can fire from anywhere — open on the screen the user is
                    // actually on (mouse position), not wherever the notch lives.
                    self.model.openSettings(on: self.displayForSummon())
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .openProviderSettingsRequested,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?["provider"] as? String
            let addCredit = note.userInfo?["addCredit"] as? Bool ?? false
            Task { @MainActor in
                guard let self else { return }
                let provider = raw.flatMap(Provider.init(rawValue:)) ?? .nono
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.model.openProviderSettings(provider, on: self.displayForSummon(),
                                                    addCredit: addCredit)
                }
            }
        }

        // A permission prompt was answered: a leave-fold it held resumes.
        NotificationCenter.default.addObserver(
            forName: .permissionPromptEnded,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.model.resumeLeaveAfterPrompt() }
        }
        // An ⓘ popover closed: if the pointer already left the island while it
        // was up, resume leave-folding.
        InfoPopoverGate.onAllClosed = { [weak self] in
            self?.model.resumeLeaveIfOutside()
        }

        // The installed update is about to quit and reopen the app. Close the
        // panel the way any other close closes it, so the last thing on screen is
        // the island folding — not the whole surface vanishing between frames.
        NotificationCenter.default.addObserver(
            forName: .updateWillRelaunch,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.model.beginClose()
            }
        }

        // The app menu's "Check for Updates…" command (see `NotchGlassApp`'s
        // `.commands`) routes here: open Settings → About and start a manual check.
        NotificationCenter.default.addObserver(
            forName: .checkForUpdatesRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkForUpdatesFromMenu()
            }
        }

        // The Recent list's "See all" action opens the complete, uncapped archive
        // (the notch keeps only the newest slice) in the Notchi window.
        NotificationCenter.default.addObserver(
            forName: .openHistoryArchiveRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.model.presentPage(.history) }
        }

        // Wire the answer-ready notification service: set its delegate so taps
        // route back here, and observe the tap so we can summon the panel and
        // reopen the conversation. (The banners themselves are posted from
        // `NotchModel.notifyAnswerReady` when a round finishes after the user
        // walked away.)
        NotificationService.shared.configure()
        NotificationCenter.default.addObserver(
            forName: NotificationService.answerTapped,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self,
                      let id = note.userInfo?[NotificationService.threadIDKey] as? UUID
                else { return }
                // Bring the conversation forward, then route straight to that
                // thread's detail view.
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    self.summonForNotification()
                    self.model.openThreadFromNotification(id: id)
                }
            }
        }

        // File every settled agent run into Recent, so the result outlives the in-panel card and the banner tap below has
        // a row to land on.
        AgentTaskManager.shared.onSettled = { [weak self] task in
            self?.model.recordAgentHistory(task)
        }

        // Runs that were still in flight when the app last went away (quit,
        // crash, kill): agent processes deliberately outlive the app (their
        // output goes to files, not pipes), so a run found still alive is
        // re-adopted in place — its card comes back, still running — and one
        // that finished while the app was gone comes back here as a normal
        // completion. Only a run that truly died files as interrupted. Every
        // settled shape lands in Recent via the same call.
        for recovered in AgentTaskManager.shared.recoverInterruptedRuns() {
            model.recordAgentHistory(recovered)
        }
        // Ask rounds the previous process was killed during run again.
        model.armAskResume()
        // Start the path monitor now, so its first reading is in before a loop
        // round asks whether the Mac is online.
        _ = NetworkReachability.shared
        AgentTaskManager.shared.restorePersistedLoops()

        // A tap on an agent "task finished" banner: summon the panel and
        // reopen the run's Recent record (filed above just before the banner
        // posted) — the same routing as an answer tap.
        NotificationCenter.default.addObserver(
            forName: NotificationService.agentTapped,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    self.summonForNotification()
                    if let id = note.userInfo?[NotificationService.threadIDKey] as? UUID {
                        self.model.openThreadFromNotification(id: id)
                    }
                }
            }
        }

        // ⌘, opens Settings — but ONLY when Notch is frontmost, so it never
        // steals the standard "Preferences" shortcut from whatever app the user
        // is actually in. A *local* NSEvent monitor sees only key events
        // delivered to our own windows (unlike Carbon's process-wide
        // RegisterEventHotKey, which fired ⌘, from anywhere and shadowed every
        // other app). It posts the same request the in-panel gear does, so both
        // share one open path.
        settingsHotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Installed at launch, so it runs ahead of the Shortcuts recorder's
            // monitor and would swallow ⌘, before it could ever be recorded.
            guard !ShortcutRecording.isActive else { return event }
            if event.keyCode == UInt16(kVK_ANSI_Comma),
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
                return nil // swallow it so it doesn't also beep / insert a comma
            }
            // ⌘+ / ⌘- step the text size and ⌘0 resets it, as in a browser.
            // ⌘= counts as ⌘+, so Shift is optional.
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == .command || modifiers == [.command, .shift] {
                let look = AppearanceStore.shared
                switch event.charactersIgnoringModifiers {
                case "+", "=": look.stepTextSize(1); return nil
                case "-":      look.stepTextSize(-1); return nil
                case "0":      look.stepTextSize(0); return nil
                default:       break
                }
            }
            return event
        }

        // The configurable global summon shortcut (default: double-tap ⌥). A
        // double-tap is detected by watching `flagsChanged`; a recorded chord uses
        // a Carbon hot key (fires from anywhere, no accessibility permission). User-editable in Settings → General, so it re-registers on
        // change.
        registerSummonHotKey()
        NotificationCenter.default.addObserver(
            forName: .summonHotKeyChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerSummonHotKey()
            }
        }
        registerPromptHotKeys()
        registerAskScreenHotKey()
        // A history read for Memory that failed last time is tried again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.model.scanHistoryForMemories()
        }
        NotificationCenter.default.addObserver(
            forName: .appShortcutsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerAskScreenHotKey()
                self?.syncPanelHotKeys()
            }
        }
        for name in [NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification,
                     NSApplication.didBecomeActiveNotification,
                     NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.syncPanelHotKeys()
                }
            }
        }
        if ForceClickFeature.isEnabled {
            // The press draws itself while it is still being decided, so the gesture
            // stops being a coin flip (`ForceClickHerald`). The cue grows into exactly
            // the capsule the composer opens with, at the same spot.
            selectedTextForceClick = ForceClickMonitor(
                progress: { [weak self] reached in
                    MainActor.assumeIsolated {
                        guard let reached, !LicenseLock.isLocked else { return ForceClickHerald.shared.cancel() }
                        // The press draws the composer window itself, so it needs
                        // the model the window will be built against.
                        guard let self else { return }
                        ForceClickHerald.shared.update(progress: reached, model: self.model)
                    }
                },
                action: { [weak self] in
                    // The cue stops being a cue here: it stretches out into the capsule
                    // itself, and the window is held back until that shape is standing
                    // still, so the two are never on screen disagreeing.
                    ForceClickHerald.shared.expand()
                    self?.runSelectedTextShortcut(grownFromPressure: true)
                })
        }
        NotificationCenter.default.addObserver(
            forName: .promptShortcutsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerPromptHotKeys()
            }
        }
        // Recording a chord takes every global registration offline for the
        // duration: a live Carbon hot key eats its own chord before any app sees
        // a key event, so the recorder could never observe the keys Notch already
        // owns. Both sets are rebuilt from the (possibly just-changed) stores when
        // recording ends.
        NotificationCenter.default.addObserver(
            forName: .shortcutRecordingChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerSummonHotKey()
                self?.registerPromptHotKeys()
                self?.registerAskScreenHotKey()
            }
        }
    }

    /// Resolves which display to capture and which surface (notch vs. top-right
    /// menu bar card) the screenshot should fly into and open.
    private func resolveFullScreenScreenshotTargets() -> (captureDisplay: CGDirectDisplayID?, targetDisplay: CGDirectDisplayID?) {
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? preferredScreen()
        let captureID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID

        if model.open, let active = model.activeDisplay {
            return (captureID, active)
        }

        if PrimaryMode.resolvesToMenuBar,
           let screen,
           let cardPanel = panels[NotchModel.menuBarCardDisplay] {
            position(cardPanel, on: screen, id: NotchModel.menuBarCardDisplay)
            return (captureID, NotchModel.menuBarCardDisplay)
        }
        return (captureID, captureID ?? displayForSummon())
    }

    /// (Re)register the global "capture full screen and ask Notchi" shortcut.
    private func registerAskScreenHotKey() {
        screenshotHotKey = nil
        screenshotDoubleTap = nil
        screenshotBothSides = nil
        let config = SummonHotKey.screenshot
        guard config.enabled, !ShortcutRecording.isActive else { return }
        let fire: () -> Void = { [weak self] in
            guard let self, !self.openLockedPromptIfLocked() else { return }
            let targets = self.resolveFullScreenScreenshotTargets()
            self.model.captureFullScreenForCurrentComposer(
                on: targets.captureDisplay,
                targetDisplay: targets.targetDisplay,
                openIfClosed: true
            )
        }
        if config.isBothSides {
            screenshotBothSides = BothSidesModifierMonitor(
                carbonModifier: config.doubleTapModifier,
                action: fire
            )
        } else if config.isDoubleTap {
            screenshotDoubleTap = DoubleTapModifierMonitor(
                carbonModifier: config.doubleTapModifier,
                side: config.doubleTapSide,
                action: fire
            )
        } else {
            screenshotHotKey = HotKey(keyCode: config.keyCode,
                                      modifiers: config.modifiers,
                                      action: fire)
        }
    }

    /// Trial ended (`LicenseLock`): a prompt shortcut, the selected-text
    /// action and the screen-area ask would each open a composer that takes
    /// no input. They open the notch's idle prompt instead, which says the
    /// trial has ended and carries Buy License. True when it did.
    private func openLockedPromptIfLocked() -> Bool {
        guard LicenseLock.isLocked else { return false }
        ForceClickHerald.shared.abort()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            if !model.open { model.toggleSummon(on: displayForSummon()) }
            else { model.mode = .idle }
        }
        return true
    }

    /// The top-right card's own global shortcut, on the same path as summon's.
    private func registerCardHotKey() {
        cardHotKey = nil
        cardDoubleTap = nil
        let config = SummonHotKey.card
        guard config.enabled, !ShortcutRecording.isActive else { return }
        let fire: () -> Void = { [weak self] in self?.toggleMenuBarCard(tip: false) }
        if config.isDoubleTap {
            cardDoubleTap = DoubleTapModifierMonitor(carbonModifier: config.doubleTapModifier,
                                                     side: config.doubleTapSide,
                                                     action: fire)
        } else {
            cardHotKey = HotKey(keyCode: config.keyCode, modifiers: config.modifiers, action: fire)
        }
    }

    /// Keep the scoped `.dictate` and `.quote` Carbon hot keys in sync with panel focus:
    /// active only while a non-activating panel is open and key with `NSApp`
    /// inactive (when `NSApp` is active, `KeyEventCatcher` owns it directly).
    private func syncPanelHotKeys() {
        dictateHotKey = nil
        quoteHotKey = nil
        guard model.open,
              !model.showSettings,
              !model.showWhatsNew,
              !ShortcutRecording.isActive,
              !NSApp.isActive,
              panels.values.contains(where: \.isKeyWindow)
        else { return }
        let quote = AppShortcutStore.chord(for: .quote)
        if !model.showHistory, !quote.isDoubleTap {
            quoteHotKey = HotKey(keyCode: quote.keyCode, modifiers: quote.modifiers) { [weak self] in
                guard let self, self.model.open,
                      !self.model.showSettings, !self.model.showWhatsNew, !self.model.showHistory,
                      !ShortcutRecording.isActive,
                      let window = self.panels.values.first(where: \.isKeyWindow)
                else { return }
                _ = SelectionQuote.quoteSelection(in: window)
            }
        }
        let chord = AppShortcutStore.chord(for: .dictate)
        guard !chord.isDoubleTap else { return }
        dictateHotKey = HotKey(keyCode: chord.keyCode, modifiers: chord.modifiers) { [weak self] in
            guard let self,
                  self.model.open,
                  !self.model.showSettings,
                  !self.model.showWhatsNew,
                  !ShortcutRecording.isActive
            else { return }
            VoiceInput.shared.toggle(into: self.model)
        }
    }

    /// (Re)register the global summon shortcut from the persisted config. Dropping
    /// the old `HotKey`/monitor unregisters it (deinit), so this is also how
    /// "disabled" takes effect: when the config is off we just clear both refs.
    private func registerSummonHotKey() {
        registerCardHotKey()
        registerAskScreenHotKey()
        summonHotKey = nil
        summonDoubleTap = nil
        let config = SummonHotKey.current
        guard config.enabled, !ShortcutRecording.isActive else { return }

        let fire: () -> Void = { [weak self] in
            guard let self else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                self.model.toggleSummon(on: self.displayForSummon())
            }
        }

        if config.isDoubleTap {
            summonDoubleTap = DoubleTapModifierMonitor(carbonModifier: config.doubleTapModifier,
                                                       side: config.doubleTapSide,
                                                       action: fire)
        } else {
            summonHotKey = HotKey(keyCode: config.keyCode, modifiers: config.modifiers, action: fire)
        }
    }

    /// Replace the complete dynamic registration set. Dropping the old dictionary
    /// unregisters every prior Carbon hot key through `HotKey.deinit`, then each
    /// ready row claims its new chord exactly once.
    private func registerPromptHotKeys() {
        promptHotKeys.removeAll()
        promptDoubleTaps.removeAll()
        guard !ShortcutRecording.isActive else { return }

        for binding in PromptShortcutStore.current where binding.canRunFromHotKey {
            guard let chord = binding.shortcut else { continue }
            let id = binding.id
            let fire: () -> Void = { [weak self] in
                self?.runPromptShortcut(id: id)
            }
            if let modifier = chord.doubleTapModifier {
                promptDoubleTaps[id] = DoubleTapModifierMonitor(
                    carbonModifier: modifier,
                    action: fire
                )
            } else {
                guard let hotKey = HotKey(keyCode: chord.keyCode,
                                          modifiers: chord.modifiers,
                                          action: fire) else { continue }
                promptHotKeys[id] = hotKey
            }
            // Backward compatibility: a ready shortcut created before names
            // existed has `name == nil`. Ask the AI for its name once — the
            // `/` menu then shows the named row instead of a raw prompt slice.
            // `ensurePromptShortcutName` is idempotent and re-registration only
            // runs on launch or a shortcuts change, so this never re-names.
            if binding.isReady { model.ensurePromptShortcutName(binding) }
        }
    }

    /// Capture the outside selection before opening Notch (activation changes the
    /// system focused element), then start a fresh Chat and submit immediately.
    /// When no text selection can be captured, automatically falls back to
    /// interactive area screenshot OCR (never falling back to clipboard).
    private func runPromptShortcut(id: UUID) {
        guard let binding = PromptShortcutStore.shortcut(id: id), binding.canRunFromHotKey else { return }
        if openLockedPromptIfLocked() { return }

        // While the `/` menu owns the active prompt, the chord printed beside a
        // visible shortcut row means "pick this row". Sending it through the
        // ordinary global path would instead try to capture selected text from
        // Notchi's own `/` field; there is no outside selection at that point, so
        // the chord appeared to do nothing. Keep the global selection behaviour
        // everywhere else, including when a stale open panel is not the key one.
        if panels.values.contains(where: \.isKeyWindow), model.slashMenuOpen,
           let match = model.slashMatches.first(where: {
               guard case .shortcut(let shortcut) = $0 else { return false }
               return shortcut.id == id
           }) {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                model.applySlashCommand(match)
            }
            return
        }

        let execute: (String, NSPoint, NSRunningApplication?) -> Void = {
            [weak self] text, triggerPoint, sourceApplication in
            guard let self else { return }
            if binding.opensInPointerWindow {
                self.model.runPromptShortcutInWindow(
                    shortcutID: id,
                    prompt: binding.prompt,
                    selectedText: text,
                    pin: binding.pin,
                    title: binding.displayName,
                    near: triggerPoint,
                    sourceApplication: sourceApplication)
            } else {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.model.runPromptShortcut(prompt: binding.prompt,
                                                 selectedText: text,
                                                 pin: binding.pin,
                                                 on: self.displayForSummon())
                }
            }
        }

        let fallbackToOCR: () -> Void = { [weak self] in
            self?.model.runPromptShortcutWithScreenOCR(
                shortcutID: id,
                prompt: binding.prompt,
                pin: binding.pin,
                title: binding.displayName
            )
        }

        if binding.alwaysUseOCR {
            fallbackToOCR()
            return
        }

        captureSelectedText(
            retryWebTree: false,
            noSelection: { _, _ in fallbackToOCR() },
            action: { selectedText, triggerPoint, sourceApplication in
                guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    fallbackToOCR()
                    return
                }
                execute(selectedText, triggerPoint, sourceApplication)
            }
        )
    }

    /// The fixed no-prompt action: capture first, then open its one-off composer
    /// in the configured destination. The destination is read at fire time, so a
    /// settings change never needs to rebuild the chord registration to take effect.
    ///
    /// `grownFromPressure` means a force click is already drawing the capsule at the
    /// pointer (`ForceClickHerald`). The window then waits for that stretch to
    /// settle before it appears — a selection that answers instantly would otherwise
    /// open the real composer over a cue still mid-flight.
    private func runSelectedTextShortcut(grownFromPressure: Bool = false) {
        // Paused — and this is the trigger the pause is mostly FOR: a force click
        // fires on a press the user was making anyway, so "not right now" has to
        // stop it before the cue is even drawn.
        guard !model.isForceTouchDisabled else {
            ForceClickHerald.shared.abort()
            return
        }
        // Locked: a force click rides a press the user was making anyway, so
        // it opens nothing; the chord opens the locked prompt.
        if LicenseLock.isLocked, grownFromPressure {
            ForceClickHerald.shared.abort()
            return
        }
        if openLockedPromptIfLocked() { return }
        let open: (String, NSPoint, NSRunningApplication?) -> Void = {
            [weak self] selectedText, triggerPoint, sourceApplication in
            guard let self else { return }
            DetachedSessionWindowController.presentCompactShortcutComposer(
                shortcutID: SelectedTextShortcutStore.actionID,
                selectedText: selectedText,
                model: self.model,
                near: triggerPoint,
                sourceApplication: sourceApplication,
                forceTouch: grownFromPressure)
        }
        // The cue is drawn before anyone knows whether there is a selection, so
        // the window waits for that stretch to settle and then takes its place.
        let deliver: (String, NSPoint, NSRunningApplication?) -> Void = { text, point, app in
            guard grownFromPressure else { return open(text, point, app) }
            ForceClickHerald.shared.whenExpanded { open(text, point, app) }
        }
        // Nothing to act on: take the cue off screen and let the press go. Left
        // standing the cue is a glass pill above every window that takes no click
        // and no key, with the herald latched mid-stretch so no later press can
        // even redraw it.
        let ignore: () -> Void = {
            guard grownFromPressure else { return }
            ForceClickHerald.shared.abort()
        }
        captureSelectedText(
            pointed: grownFromPressure,
            // No early open on an empty first read: empty may BE the answer, and an answer of "nothing selected" opens nothing. The box
            // waits for the capture to finish either way.
            //
            // Nothing selected is not a failure, but it is also not an ordinary
            // Ask: this trigger rides a press the user was making anyway, so an
            // empty read is far more often a press that was never aimed at Notchi
            // than a request for an empty composer. It is ignored.
            noSelection: { _, _ in ignore() },
            // Denied, or a capture already in flight: nothing is coming either.
            unavailable: ignore,
            action: { text, point, app in
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return ignore() }
                deliver(text, point, app)
            })
    }

    /// Shared selection edge for both kinds of global action. Nothing activates
    /// Notchi before capture completes, so the source app keeps its selection and
    /// accessibility focus throughout the browser wake-up retry.
    ///
    /// The two endings that aren't a captured selection are told apart, because
    /// they mean opposite things. **`noSelection`** is a normal outcome — the
    /// pointer simply wasn't on any text — and carries the same trigger context as
    /// a hit, so a caller can go on and open something anyway. **`unavailable`** is
    /// the capture not being possible at all (accessibility denied, or another
    /// capture still running); nothing follows it. Neither may be a bare
    /// `return`: that leaves whatever the caller already put on screen standing.
    private func captureSelectedText(
        pointed: Bool = false,
        retryWebTree: Bool = true,
        firstPassEmpty: ((NSPoint, NSRunningApplication?) -> Void)? = nil,
        noSelection: @escaping (NSPoint, NSRunningApplication?) -> Void = { _, _ in },
        unavailable: @escaping () -> Void = {},
        action: @escaping (String, NSPoint, NSRunningApplication?) -> Void
    ) {
        // Capture at the chord edge, not after selection lookup: waking a browser's
        // accessibility tree can take a beat and the pointer may have moved by then.
        let triggerPoint = NSEvent.mouseLocation
        let sourceApplication = NSWorkspace.shared.frontmostApplication
        // The capture can take a beat (waking a browser's accessibility tree),
        // so a second chord during that beat must not start a second round.
        guard !isCapturingSelection else { return unavailable() }
        isCapturingSelection = true
        // The capture answers immediately for a native app. If direct AX is empty,
        // it uses the still-focused source app for a short Command-C probe before
        // any early window can activate Notchi, then continues with app-scoped AX
        // retries if needed (see `SelectedTextCapture.current(completion:)`).
        // The early callback carries the SAME trigger context the late one does:
        // both were read at the chord edge, before anything moved.
        let early = firstPassEmpty.map { report in
            { report(triggerPoint, sourceApplication) }
        }
        SelectedTextCapture.current(
            // A press is aimed at a spot on screen; a chord is not. Only the
            // press lets the capture skip a Command-C that would land on nothing
            // (`SelectedTextCapture.nothingToCopy(under:)`).
            pointedAt: pointed ? triggerPoint : nil,
            retryWebTree: retryWebTree,
            firstPassEmpty: early,
            pasteboardDidChange: { [weak self] in
                // The compatibility probe restored the user's pasteboard, but
                // restoration itself advances `changeCount`. Account for that
                // internal write so Copy Sense and the next Ask do not treat the
                // restored, older clipboard as a fresh user copy.
                self?.model.rebaselineClipboardAfterInAppWrite()
            }
        ) { [weak self] result in
            guard let self else { return }
            self.isCapturingSelection = false
            switch result {
            case .text(let selectedText):
                action(selectedText, triggerPoint, sourceApplication)
            case .permissionRequired:
                unavailable()
                // A previous denial suppresses macOS's one-time alert. Always take the
                // user to the exact privacy pane as the deterministic recovery path.
                guard let url = URL(string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                else { return }
                NSWorkspace.shared.open(url)
            case .noSelection:
                noSelection(triggerPoint, sourceApplication)
            }
        }
    }

    @objc private func screensChanged() {
        rebuildPanels()
    }

    /// Build the Notchi window once, unseen, while nothing of Notchi's is open:
    /// the first build held the main thread for 0.3 to 0.6s after the click.
    private func prewarmWorkspaceWindow(after delay: TimeInterval) {
        guard NotchModel.workspaceEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, WorkspaceWindowController.shared.nsWindow == nil else { return }
            guard !self.model.open else { return self.prewarmWorkspaceWindow(after: 5) }
            WorkspaceWindowController.shared.prewarm(model: self.model)
        }
    }

    /// A tapped banner opens the conversation: in the Notchi window while that
    /// is up, otherwise in the panel on the screen under the mouse.
    private func summonForNotification() {
        if WorkspaceWindowController.shared.isVisible {
            model.openWorkspace()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let display = displayForSummon()
        if !model.open {
            model.mode = .idle
            model.openPanel(on: display)
        } else if let display {
            model.activeDisplay = display
        }
    }

    /// Give the keyboard to the Notchi window, which holds the conversation.
    private func focusWorkspaceWindow() {
        guard let window = WorkspaceWindowController.shared.nsWindow, window.isVisible else { return }
        for p in panels.values where p.isKeyWindow { p.resignKey() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Apply the persisted Dock-icon choice by setting the app's activation
    /// policy. Called at launch and whenever the Settings → General toggle flips.
    ///
    /// Switching to `.regular` mid-session doesn't reliably surface the Dock icon
    /// on its own — AppKit only commits the policy change once the app activates —
    /// so we follow a show with an explicit activation. The panels are
    /// non-activating overlays, so this never steals focus from them at rest; it
    /// just lets the Dock icon appear right after the user asks for it instead of
    /// on the next app switch. `.accessory` needs no such nudge.
    ///
    /// While the Notchi window is up the app stays `.regular` whatever the
    /// setting says: `.accessory` would send the window behind other apps. The
    /// setting applies when the window closes. A policy that does not change
    /// activates nothing.
    private func applyDockIconVisibility() {
        let visibility = DockIconVisibility.current
        let policy = model.workspaceShown ? .regular : visibility.activationPolicy
        let changed = NSApp.activationPolicy() != policy
        if changed { NSApp.setActivationPolicy(policy) }
        if policy == .regular {
            if changed { NSApp.activate(ignoringOtherApps: true) }
            // AppKit commits a mid-session activation-policy change on the next
            // main-loop turn. Reapply then so the newly-created tile cannot replace
            // the user's selected artwork with the bundle icon.
            DispatchQueue.main.async { [weak self] in
                self?.applyAppIconStyle()
            }
        }
    }

    /// Replace only the running app's icon artwork. The bundle's primary icon
    /// stays untouched, so a fresh install and every existing preference remain
    /// on the original design unless Dot is chosen in Appearance.
    private func applyAppIconStyle() {
        let dockTile = NSApp.dockTile
        let style = AppIconStyle.current
        if style.usesBundleDefault {
            // `nil` asks AppKit to restore the bundle's primary icon, including
            // the current system's own mask and material treatment.
            appIconDockView = nil
            dockTile.contentView = nil
            NSApp.applicationIconImage = nil
        } else {
            guard let image = style.image else { return }
            NSApp.applicationIconImage = image
            // Draw the selected artwork as the tile content as well. Merely
            // assigning `applicationIconImage` is not enough for this LSUIElement
            // app on macOS 26: the Dock keeps the bundle icon it installed when
            // the activation policy changed. A custom content view is AppKit's
            // explicit path for replacing that already-live tile.
            let bounds = NSRect(origin: .zero, size: dockTile.size)
            let container = NSView(frame: bounds)
            // Original's visible artwork occupies 80.47% of its source canvas;
            // Dot occupies 79.27%. The 1.5% optical correction is one visible
            // pixel at the current Dock size and keeps their heights aligned.
            let opticalScale: CGFloat = style == .dot ? 1.015 : 1
            let imageSize = NSSize(
                width: bounds.width * opticalScale,
                height: bounds.height * opticalScale)
            let imageFrame = NSRect(
                x: (bounds.width - imageSize.width) / 2,
                y: (bounds.height - imageSize.height) / 2,
                width: imageSize.width,
                height: imageSize.height)
            let imageView = NSImageView(frame: imageFrame)
            imageView.image = image
            imageView.imageAlignment = .alignCenter
            imageView.imageScaling = .scaleProportionallyUpOrDown
            container.addSubview(imageView)
            appIconDockView = container
            dockTile.contentView = container
        }
        // The Dock does not guarantee an automatic redraw when its source image
        // changes. Force the visible tile to consume `applicationIconImage` now.
        dockTile.display()
        applyBundleIcon(style)
    }

    /// Notification Center draws the bundle's icon from Launch Services, not
    /// `applicationIconImage`. Set the selected artwork as the bundle's custom
    /// icon (removed when using the light Original bundle default) and
    /// re-register so new notifications use it.
    private func applyBundleIcon(_ style: AppIconStyle) {
        let image: NSImage? = style.usesBundleDefault ? nil : style.image
        let url = Bundle.main.bundleURL
        DispatchQueue.global(qos: .utility).async {
            NSWorkspace.shared.setIcon(image, forFile: url.path, options: [])
            LSRegisterURL(url as CFURL, true)
        }
    }

    // MARK: - Menu bar

    /// Build the status-item controller and put it on screen if the setting says
    /// so. Every action routes into a path the panel already owns — the menu adds
    /// no behaviour of its own, it just makes those paths reachable from the bar.
    /// Opens land on the screen the mouse is on (`displayForSummon`), same as ⌘,.
    private func installMenuBar() {
        MenuBarIconVisibility.showOnceForMenuBarMode()
        menuBar = MenuBarController(actions: MenuBarController.Actions(
            toggleCard: { [weak self] in self?.toggleMenuBarCard(tip: true) },
            closeCard: { [weak self] in
                guard let self, self.model.open, !self.model.holdsWorkspace else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.model.fullClose()
                }
            },
            pinCard: { [weak self] in
                guard let self else { return }
                // The first click of the pair toggled the card; a double-click
                // always ends open and pinned.
                if !self.model.open { self.toggleMenuBarCard(tip: false) }
                if WorkspaceWindowController.shared.isVisible { return }
                guard self.model.canTogglePin, !self.model.isAnswerPinned else { return }
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    self.model.toggleAnswerPin()
                }
            },
            openWindow: { [weak self] in self?.model.openWorkspace() },
            openNotch: { [weak self] in
                guard let self else { return }
                // Open, never toggle: a menu item labelled "Open Notch" that
                // closes the panel would be a lie. Already-open just migrates it
                // to this screen.
                self.summonFromMenuBar { model, display in
                    model.mode = .idle
                    model.openPanel(on: display)
                }
            },
            openHistory: { [weak self] in
                // The recent list inside the panel; the archive in the Notchi
                // window while that is up.
                if WorkspaceWindowController.shared.isVisible {
                    self?.model.presentPage(.history)
                    return
                }
                self?.summonFromMenuBar { model, display in
                    model.mode = .idle
                    model.openPanel(on: display)
                    model.showHistory = true
                }
            },
            openSettings: {
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            },
            openModelSettings: { [weak self] in
                self?.model.settingsSection = "Model"
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            },
            openWhatsNew: { [weak self] in
                self?.summonFromMenuBar { model, display in
                    model.openWhatsNew(on: display)
                }
            },
            checkForUpdates: { [weak self] in
                self?.checkForUpdatesFromMenu()
            },
            isForceTouchDisabled: { [weak self] in self?.model.isForceTouchDisabled ?? false },
            forceTouchResumesAt: { [weak self] in self?.model.forceTouchDisabledUntil },
            resumeForceTouch: { [weak self] in self?.model.resumeForceTouch() },
            isRequired: { [weak self] in
                self?.cornerDisplays.contains { $0 != NotchModel.menuBarCardDisplay } ?? false
            },
            activity: { [weak self] in self?.model.menuBarActivity ?? .none },
            work: { [weak self] in self?.model.menuBarWork ?? .none },
            answerFinishedAt: { [weak self] in self?.model.answerFinishedAt }
        ))
        menuBar?.apply()
        menuBarBusyObserver = Publishers.CombineLatest3(
            model.$nonLoopRoundsInFlight, model.$pendingUserQuestions, AgentTaskManager.shared.$tasks)
            .map { rounds, questions, tasks in
                rounds > 0 || !questions.isEmpty
                    || tasks.contains { $0.isRunning && $0.liveLoopRound == nil }
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] busy in self?.menuBar?.setBusy(busy) }
        // The menu bar eyes play the same work the resting notch shows,
        // except scheduled loop rounds stay quiet in the menu bar.
        menuBarWorkObserver = Publishers.CombineLatest4(
            model.$roundsInFlight, model.$nonLoopRoundsInFlight,
            model.$backgroundOrb, AgentTaskManager.shared.$tasks)
            .receive(on: RunLoop.main)
            .sink { [weak self] rounds, nonLoopRounds, orb, tasks in
                let running = tasks.filter(\.isRunning)
                let mood: NotchiMark.Mood?
                if !running.isEmpty {
                    let activity = (running.last(where: { $0.activity != nil }) ?? running.first)?.activity
                    mood = NotchIsland.agentMood(for: activity)
                } else {
                    mood = rounds > 0 ? NotchiMark.Mood(orb) : nil
                }
                NotchiDirector.work.workMood = mood

                let nonLoopRunning = running.filter { $0.liveLoopRound == nil }
                let menuBarMood: NotchiMark.Mood?
                if !nonLoopRunning.isEmpty {
                    let activity = (nonLoopRunning.last(where: { $0.activity != nil }) ?? nonLoopRunning.first)?.activity
                    menuBarMood = NotchIsland.agentMood(for: activity)
                } else {
                    menuBarMood = nonLoopRounds > 0 ? NotchiMark.Mood(orb) : nil
                }
                self?.menuBar?.setWork(menuBarMood)
            }
    }

    /// One click on the menu bar icon: close the card if it is up, otherwise open
    /// the panel as the card on the screen the mouse is on. A panel already open
    /// at the notch moves into the card with its content. A Dynamic Island screen
    /// uses its own corner panel.
    private func toggleMenuBarCard(tip: Bool) {
        if model.open, let active = model.activeDisplay, cornerDisplays.contains(active) {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                model.fullClose()
            }
            return
        }
        // One place at a time: with the Notchi window up, the icon brings it
        // forward instead of putting the card over it.
        if WorkspaceWindowController.shared.isVisible {
            model.openWorkspace()
            return
        }
        openMenuBarCard { model in
            if tip { model.offerMenuBarCardTip() }
        }
    }

    /// Open the card on the screen the mouse is on, then run `body` on the model.
    private func openMenuBarCard(_ body: (NotchModel) -> Void) {
        var target = displayForSummon()
        if target == nil || !cornerDisplays.contains(target!) {
            let id = NotchModel.menuBarCardDisplay
            guard let panel = panels[id],
                  let screen = NSScreen.containing(NSEvent.mouseLocation) ?? preferredScreen()
            else { return }
            position(panel, on: screen, id: id)
            target = id
        } else if let id = target, !model.open, let panel = panels[id],
                  let screen = panel.screen ?? preferredScreen() {
            // The menu bar icon may have moved since the panel was placed.
            position(panel, on: screen, id: id)
        }
        // Settings left open in the island does not follow to the card: the
        // card opens on its chat.
        if model.showSettings { model.closeSettings() }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            if !model.open { model.mode = .idle }
            model.openPanel(on: target)
            body(model)
        }
    }

    /// Run a menu-driven open against the model, on the screen the mouse is on
    /// and inside the same spring every other summon uses. Activation is handled
    /// by the `$open` observer — a status-menu click leaves the previous app
    /// frontmost, so that path still records the right app to hand focus back to.
    private func summonFromMenuBar(_ body: @escaping (NotchModel, CGDirectDisplayID?) -> Void) {
        let display = displayForSummon()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            body(model, display)
        }
    }

    // MARK: - App menu

    /// The "Check for Updates…" menu command's action (posted as
    /// `.checkForUpdatesRequested` from `NotchGlassApp`'s `.commands`): open the
    /// in-panel settings straight to the About pane (where the update UI lives) and
    /// kick off a user-initiated check, so the result — a spinner, an "up to date"
    /// note, or the Update button — shows right there.
    private func checkForUpdatesFromMenu() {
        model.settingsSection = "About"
        UpdaterService.shared.checkManually()
        NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
    }

    // MARK: - Panel management

    /// The screens that should carry a notch island under the current setting.
    private func targetScreens() -> [NSScreen] {
        guard NotchMode.isEnabled else { return [] }
        switch DisplayPlacement.current {
        case .all:     return NSScreen.screens
        case .builtIn: return preferredScreen().map { [$0] } ?? []
        }
    }

    /// Create/destroy/re-pin panels so exactly the screens in `targetScreens()`
    /// have one. Called at launch, on screen layout changes, and when the
    /// Display setting flips. Surviving panels are only repositioned — never
    /// torn down — so flipping the setting from inside the open settings panel
    /// doesn't slam that panel shut.
    private func rebuildPanels() {
        var live: Set<CGDirectDisplayID> = []
        for screen in targetScreens() {
            guard let id = screen.displayID else { continue }
            live.insert(id)
            if let existing = panels[id] {
                position(existing, on: screen, id: id)
            } else {
                panels[id] = makePanel(on: screen, id: id)
            }
        }
        // The menu bar icon's card exists on every setup; `toggleMenuBarCard`
        // moves it to the screen the click came from.
        let cardID = NotchModel.menuBarCardDisplay
        live.insert(cardID)
        if panels[cardID] == nil, let screen = preferredScreen() {
            panels[cardID] = makePanel(on: screen, id: cardID)
        }
        for (id, panel) in panels where !live.contains(id) {
            panel.close()
            panels.removeValue(forKey: id)
        }
        // If the open island's screen just vanished (display unplugged, placement
        // narrowed mid-use, or notch mode turned off), migrate it to a surviving
        // surface instead of dropping the user's conversation / half-edited
        // settings on the floor.
        if let active = model.activeDisplay, active != NotchModel.workspaceDisplay,
           panels[active] == nil {
            if model.showSettings {
                model.presentPage(.settings)
            } else if let preferred = preferredScreen()?.displayID, panels[preferred] != nil {
                model.activeDisplay = preferred
            } else {
                let cardID = NotchModel.menuBarCardDisplay
                if let cardPanel = panels[cardID],
                   let screen = NSScreen.containing(NSEvent.mouseLocation) ?? preferredScreen() {
                    position(cardPanel, on: screen, id: cardID)
                    model.activeDisplay = cardID
                } else {
                    model.fullClose()
                }
            }
        }
        // A rebuild orders every (re)created panel to the front, so re-apply the
        // full-screen hiding on top of the fresh layout.
        updateFullScreenHiding()
        syncFullScreenPoll(isOpen: model.open)
        // A corner display needs the menu bar item to be reachable at all.
        menuBar?.apply()
    }

    // MARK: - Corner panels

    private func handleOpenStateChange(isOpen: Bool, active: CGDirectDisplayID?) {
        // Runs from `didSet` after `open` / `activeDisplay` are stored, still
        // before SwiftUI commits the open animation's first frame, so a corner
        // panel is on screen for it and any synchronous `NSHostingView.layout()`
        // inside `orderFrontRegardless()` sees the new open state.
        updateCornerVisibility(isOpen: isOpen, active: active)
        syncFullScreenPoll(isOpen: isOpen)
        if isOpen, let active { lastPageDisplay = active }
        // The app recorded for the island's close is out of date once the
        // conversation is in the Notchi window. Activated later, it would cover
        // the window or whatever app the user has gone to since.
        if isOpen, active == NotchModel.workspaceDisplay { appToRestoreOnClose = nil }
        #if DEBUG
        // The parked bench island takes no keyboard focus.
        if active == NotchModel.benchDisplay { return }
        #endif
        if isOpen {
            let takesKey = !(active == NotchModel.workspaceDisplay
                     && WorkspaceWindowController.shared.quietReclaim)
            // The key-window dance does window-server round trips, so running it
            // inline taxes the open frame. Defer one runloop turn: the spring's
            // first frame renders first, the keyboard handoff lands right after
            // (still well ahead of NotchBody raising focus at +0.08s).
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.open, takesKey else { return }
                // The Notchi window takes the keyboard itself: it is an
                // ordinary window of an app that is active while it is up.
                if active == NotchModel.workspaceDisplay {
                    if self.model.holdsWorkspace { self.focusWorkspaceWindow() }
                    return
                }
                // Debug paths set `open` without claiming a display; fall
                // back to the preferred screen's panel so they still key.
                let target = active.flatMap { self.panels[$0] }
                    ?? self.preferredScreen()?.displayID.flatMap { self.panels[$0] }
                    ?? self.panels.values.first
                for p in self.panels.values where p !== target && p.isKeyWindow {
                    p.resignKey()
                }
                target?.makeKeyAndOrderFront(nil)
                self.syncPanelHotKeys()
                // No app activation: the panel is a non-activating
                // panel, so key status alone takes the keyboard and the
                // front app keeps focus. Still record the front app so a
                // path that did activate us can hand focus back on close.
                self.recordAppToRestore()
                // Long-running agent: piggyback the daily update check on
                // panel opens so it still happens without relaunches, deferred
                // past the open spring so it doesn't tax the unfurl frames.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    UpdaterService.shared.checkIfDue()
                }
            }
        } else {
            syncPanelHotKeys()
            for p in panels.values {
                if p.isKeyWindow { p.resignKey() }
                // Closing mid-composition can skip the field's end-editing
                // notification, which would strand the panel at its lowered
                // (editing) level. Force every panel back to resting on close.
                p.restRestingLevel()
            }
            // Hand activation back to the app the user came from (recorded
            // at open). Skipped when we're no longer active — the user
            // already switched into another app themselves, and re-activating
            // the recorded one would fight that choice.
            if NSApp.isActive,
               let prev = appToRestoreOnClose, !prev.isTerminated {
                NSApp.yieldActivation(to: prev)
                prev.activate()
            }
            appToRestoreOnClose = nil
            // The island or the card closed while the Notchi window is
            // up: the conversation goes back to the window.
            DispatchQueue.main.async {
                WorkspaceWindowController.shared.reclaimAfterClose()
            }
        }
    }

    /// Where the Notchi window pours out of on `screen` when the card is not
    /// open: the notch, else the menu bar icon.
    private func restingPlace(on screen: NSScreen) -> NSRect {
        let bar = Self.menuBarHeight(of: screen)
        let icon = menuBar?.cardOrigin(on: screen, barHeight: bar).map {
            NSRect(x: $0.icon.minX - 4, y: screen.frame.maxY - bar, width: $0.icon.width + 8, height: bar)
        }
        let notch = screen.displayID.flatMap { id in
            cornerDisplays.contains(id) || panels[id]?.isVisible != true ? nil : model.restingNotchScreenRect(on: id)
        }
        let middle = NSRect(x: screen.frame.midX - 60, y: screen.frame.maxY - bar, width: 120, height: bar)
        return notch ?? icon ?? middle
    }

    /// The corner panels dissolving into the Notchi window. The token tells a
    /// finished dissolve from one a reopen has cancelled.
    private var dissolving: [CGDirectDisplayID: UUID] = [:]
    private static let dissolveKey = "workspaceHandoff"

    /// The card leaves for a Notchi window that is already up: it blurs and
    /// fades where it is. One that opens grows out of it (`WindowGenie`).
    /// Runs on the content's layer in the render server, and is committed at
    /// once, so it plays while the main thread builds the window.
    private func dissolveCorner(_ id: CGDirectDisplayID) {
        guard !WorkspaceWindowController.shared.carriesCard,
              dissolving[id] == nil, let panel = panels[id], panel.isVisible else { return }
        let token = UUID()
        dissolving[id] = token
        panel.contentView?.wantsLayer = true
        if let layer = panel.contentView?.layer {
            let bounds = layer.bounds
            // The layer transforms about its anchor point; scale about the centre.
            let dx = bounds.width * (0.5 - layer.anchorPoint.x)
            let dy = bounds.height * (0.5 - layer.anchorPoint.y)
            var end = CATransform3DMakeTranslation(dx, dy, 0)
            end = CATransform3DScale(end, 0.96, 0.96, 1)
            end = CATransform3DTranslate(end, -dx, -dy, 0)
            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            scale.toValue = NSValue(caTransform3D: end)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            var animations: [CAAnimation] = [scale, fade]
            if let blur = Self.gaussianBlur(named: "dissolve") {
                layer.filters = [blur]
                let radius = CABasicAnimation(keyPath: "filters.dissolve.inputRadius")
                radius.fromValue = 0
                radius.toValue = 18
                animations.append(radius)
            }
            let group = CAAnimationGroup()
            group.animations = animations
            group.duration = NotchModel.cardDissolveDuration
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
            layer.add(group, forKey: Self.dissolveKey)
            CATransaction.flush()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchModel.cardDissolveDuration + 0.05) { [weak self] in
            guard let self, self.dissolving[id] == token else { return }
            self.panels[id]?.orderOut(nil)
            self.cancelDissolve(id, animated: false)
            self.model.cardLeft.send()
        }
    }

    /// Puts the panel's layer back to rest, after a dissolve or for a reopen
    /// during one.
    private func cancelDissolve(_ id: CGDirectDisplayID, animated: Bool) {
        guard dissolving.removeValue(forKey: id) != nil,
              let layer = panels[id]?.contentView?.layer else { return }
        let shown = animated ? layer.presentation() : nil
        layer.removeAnimation(forKey: Self.dissolveKey)
        // Reopened part way: back from where it is, without a jump.
        guard let shown, shown.opacity < 1 else {
            layer.filters = nil
            return
        }
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: shown.transform)
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = shown.opacity
        fade.toValue = 1
        let radius = CABasicAnimation(keyPath: "filters.dissolve.inputRadius")
        radius.fromValue = shown.value(forKeyPath: "filters.dissolve.inputRadius") ?? 0
        radius.toValue = 0
        let group = CAAnimationGroup()
        group.animations = layer.filters == nil ? [scale, fade] : [scale, fade, radius]
        group.duration = 0.16
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: Self.dissolveKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak layer] in
            guard self?.dissolving[id] == nil else { return }
            layer?.filters = nil
        }
    }

    /// Core Animation's own blur, which the render server draws. A Core Image
    /// filter on a layer would move the whole window's drawing into this
    /// process. Nil if the class is missing: the card then only fades.
    static func gaussianBlur(named name: String) -> NSObject? {
        let make = NSSelectorFromString("filterWithType:")
        guard let type = NSClassFromString("CAFilter") as? NSObject.Type, type.responds(to: make),
              let filter = type.perform(make, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject
        else { return nil }
        filter.setValue(name, forKey: "name")
        filter.setValue(0, forKey: "inputRadius")
        return filter
    }

    /// Show a corner panel only while it is open; there is no resting island to
    /// keep on screen. Same per-display rule as `NotchModel.isOpen(on:)`, but
    /// fed the values being published, since `$open` fires before it changes.
    private func updateCornerVisibility(isOpen: Bool, active: CGDirectDisplayID?) {
        for id in cornerDisplays {
            guard let panel = panels[id] else { continue }
            // The card is not tied to a screen, so an open that claims none
            // does not show it.
            let shows = isOpen && (active == id
                || (active == nil && id != NotchModel.menuBarCardDisplay))
            if shows {
                WorkspaceWindowController.shared.returnCard()
                cancelDissolve(id, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                if !panel.isVisible {
                    cornerFlight.stop()
                    panel.alphaValue = 1
                    let flies = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    if let frame = cornerFrame(id, out: flies) {
                        panel.setFrame(frame, display: false)
                    }
                    // A moved or anchored card fades in (`slideCorner`).
                    if flies, fadesInPlace(id) { panel.alphaValue = 0 }
                    ChatMemory.shared.willShow(panel)
                    panel.orderFrontRegardless()
                    // After the open state's first commit, so a slow first build
                    // does not eat the flight.
                    if flies { DispatchQueue.main.async { self.slideCorner(id, out: false) } }
                } else if panel.alphaValue < 1 {
                    // A moved card caught while fading out comes back from there.
                    if fadesInPlace(id), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                        slideCorner(id, out: false)
                    } else {
                        panel.alphaValue = 1
                    }
                }
            } else if panel.isVisible {
                if active == NotchModel.workspaceDisplay,
                   !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    dissolveCorner(id)
                } else {
                    panel.orderOut(nil)
                }
            }
        }
    }

    /// A corner panel's frame at rest, or, with `out`, just past the screen's
    /// right edge. One distance, so every flight covers the same path at the same
    /// speed; only Settings, wider than it, travels further.
    private func cornerFrame(_ id: CGDirectDisplayID, out: Bool) -> NSRect? {
        guard var frame = cornerFrames[id] else { return nil }
        if anchoredCorners.contains(id) { return frame }
        if out, cardOffset == .zero {
            frame.origin.x += max(NotchMetrics.floatingTravel,
                                  (model.showSettings ? model.openWidth : 0) + NotchMetrics.floatingInset)
        }
        return frame
    }

    /// The one flight of the corner card, both ways: its window moves along
    /// `cornerFrame`. The window rather than a SwiftUI offset, which the system
    /// glass behind the card does not follow.
    private func slideCorner(_ id: CGDirectDisplayID, out: Bool) {
        guard let panel = panels[id], let frame = cornerFrame(id, out: out) else { return }
        // Under the menu bar icon the window stays put: the chat flies out of
        // the icon and back into it (`CardFold`).
        if anchoredCorners.contains(id) {
            cornerFlight.stop()
            if panel.frame.origin != frame.origin { panel.setFrame(frame, display: false) }
            panel.alphaValue = 1
            if model.cardRetracting != out { model.cardRetracting = out }
            return
        }
        // A card the user moved away from the corner fades where it is.
        if cardOffset != .zero {
            if !out, panel.frame.origin != frame.origin { panel.setFrame(frame, display: false) }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NotchModel.cardFlightDuration
                panel.animator().alphaValue = out ? 0 : 1
            }
            return
        }
        cornerFlight.fly(panel, to: frame.origin, on: panel.screen)
    }

    /// Whether a corner panel fades where it is rather than flying in from the
    /// screen's edge: one the user moved. One under the menu bar icon neither
    /// fades nor flies; its content unfolds (`slideCorner`).
    private func fadesInPlace(_ id: CGDirectDisplayID) -> Bool {
        cardOffset != .zero && !anchoredCorners.contains(id)
    }

    /// The x the menu bar chat's column centres on, when the menu bar icon is
    /// showing on `screen`.
    private func statusItemAnchor(on screen: NSScreen) -> CGFloat? {
        guard let item = menuBar?.statusItemFrame else { return nil }
        let full = screen.frame
        guard item.midX > full.minX, item.midX < full.maxX,
              item.maxY >= full.maxY - 1, item.minY >= full.maxY - 60 else { return nil }
        return item.midX
    }

    /// Whether this panel draws as the top-right card: the menu bar icon's card,
    /// or any panel on a Dynamic Island screen.
    private static func isCorner(_ id: CGDirectDisplayID, on screen: NSScreen) -> Bool {
        isIslandScreen(screen) || id == NotchModel.menuBarCardDisplay
    }

    /// Whether the system's Dynamic Island owns the top centre of `screen`: the
    /// built-in display of the 2026 PROLED MacBook Pro, whose camera sits in a
    /// hole-punch instead of a notch. Detected as a built-in screen that reports
    /// a top safe area but a cutout far narrower than any notch (185pt and up).
    /// Unverified on the hardware; `NOTCH_DEMO_ISLAND_SCREEN=1` forces it on the
    /// built-in display for testing.
    private static let demoIslandScreen =
        ProcessInfo.processInfo.environment["NOTCH_DEMO_ISLAND_SCREEN"] == "1"

    static func isIslandScreen(_ screen: NSScreen) -> Bool {
        guard let id = screen.displayID, CGDisplayIsBuiltin(id) != 0 else { return false }
        if demoIslandScreen {
            return true
        }
        guard screen.safeAreaInsets.top > 0,
              let cutout = hardwareNotchWidth(of: screen) else { return false }
        return cutout < 120
    }

    // MARK: - Full-screen hiding

    /// A Space switch or app activation may mean an app just entered or left full
    /// screen — re-evaluate, deferred a moment so the on-screen window list has
    /// settled into its new state before we read it.
    @objc private func fullScreenStateMaybeChanged(_ note: Notification) {
        // Opening the panel activates Notchi itself, which can't put another app
        // into full screen. Re-reading the window list then only blocked the main
        // thread on a WindowServer round trip 0.2s into the open animation.
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }
        scheduleFullScreenHidingUpdate()
    }

    /// Checked again after the first look: entering full screen animates for
    /// most of a second, and at 0.2s the window does not yet cover the screen,
    /// so a single check left the island showing over the full-screen app.
    private func scheduleFullScreenHidingUpdate(delay: TimeInterval = 0.2) {
        fullScreenUpdateWork?.cancel()
        fullScreenUpdateGeneration += 1
        let generation = fullScreenUpdateGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateFullScreenHiding()
            for later in [0.6, 1.4] {
                DispatchQueue.main.asyncAfter(deadline: .now() + later) { [weak self] in
                    guard let self, self.fullScreenUpdateGeneration == generation else { return }
                    self.updateFullScreenHiding()
                }
            }
        }
        fullScreenUpdateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Run the 1.5s page-fullscreen fallback poll only when there is actual
    /// demand: the setting is enabled, the panel is closed, someone can see the screen,
    /// and at least one virtual-notch display exists. Stops the timer completely
    /// otherwise so resting on a built-in notched MacBook or while asleep
    /// incurs zero WindowServer IPC.
    private func syncFullScreenPoll(isOpen: Bool) {
        let hasVirtualNotch = panels.keys.contains { id in
            guard !cornerDisplays.contains(id),
                  let screen = NSScreen.screens.first(where: { $0.displayID == id })
            else { return false }
            return screen.safeAreaInsets.top <= 0
        }
        let needed = HideNotchInFullscreen.isEnabled && !isOpen && !ScreenPresence.shared.away && hasVirtualNotch
        if needed {
            guard fullScreenPoll == nil else { return }
            let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.model.open else { return }
                    self.updateFullScreenHiding()
                }
            }
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
            fullScreenPoll = t
        } else if let t = fullScreenPoll {
            t.invalidate()
            fullScreenPoll = nil
        }
    }

    /// Hide (order out) the panels whose screen is currently covered by a
    /// full-screen app, and restore the rest — the behaviour behind the Settings →
    /// General "Hide in full screen" toggle. Scoped to *virtual-notch* screens
    /// (`safeAreaInsets.top <= 0`): the built-in display's hardware notch is
    /// physical and always present, so its island never hides here; only the drawn
    /// notch on external / non-notched screens, which would otherwise float over
    /// full-screen video like a smudge, steps aside. Idempotent — it only touches a
    /// panel whose visibility actually needs to change.
    private func updateFullScreenHiding() {
        let enabled = HideNotchInFullscreen.isEnabled
        for (id, panel) in panels where !cornerDisplays.contains(id) {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == id })
            else { continue }
            let isVirtualNotch = screen.safeAreaInsets.top <= 0
            let shouldHide = enabled && isVirtualNotch && Self.hasFullScreenWindow(on: screen)
            if shouldHide {
                if panel.isVisible { panel.orderOut(nil) }
            } else if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }
        updateCornerVisibility(isOpen: model.open, active: model.activeDisplay)
    }

    /// True when an ordinary window is covering `screen` edge-to-edge on the space
    /// that's visible right now — what we treat as "an app is full-screen here".
    ///
    /// Reads the public on-screen window list (no Screen Recording permission: we
    /// only look at window bounds/owner/layer, never titles or pixels).
    /// `.optionOnScreenOnly` lists only windows on currently-visible spaces, so a
    /// full-screen app parked on its own hidden Space doesn't count — the island
    /// only steps aside when the full-screen content is actually in front here.
    private static func hasFullScreenWindow(on screen: NSScreen) -> Bool {
        let target = screen.cgFrame
        // Desktop elements included: the Finder desktop window tells a normal
        // Space from a full-screen one (below).
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return false }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        var showsDesktop = false
        var coversBelowMenuBar = false
        for info in list {
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            let layer = info[kCGWindowLayer as String] as? Int
            let close = { (a: CGFloat, b: CGFloat) in abs(a - b) < 3 }
            let spansScreen = close(bounds.minX, target.minX) && close(bounds.width, target.width)
            // Finder's desktop window is on screen on an ordinary Space and
            // absent on a full-screen one.
            if layer == desktopLevel,
               (info[kCGWindowOwnerName as String] as? String) == "Finder",
               spansScreen, close(bounds.height, target.height) {
                showsDesktop = true
                continue
            }
            // Ordinary app windows sit at layer 0; the menu bar, Dock and other
            // chrome live above it. Skip our own overlay too.
            guard layer == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) != selfPID,
                  spansScreen, close(bounds.maxY, target.maxY)
            else { continue }
            // Fills the display edge-to-edge ⇒ full screen.
            if close(bounds.minY, target.minY) { return true }
            // Fills it below the menu bar: full screen with the menu bar kept
            // (System Settings → menu bar "Never" hide), where macOS paints the
            // menu bar strip black. A maximized window looks the same, so this
            // counts only on a Space without the desktop.
            if bounds.minY - target.minY <= 40 { coversBelowMenuBar = true }
        }
        return coversBelowMenuBar && !showsDesktop
    }

    /// The screen the update card unfolds on: the one under the pointer first,
    /// then any other. Only a screen whose island is on screen and that no app
    /// covers full-screen qualifies. Nil when none does.
    private func updatePromptDisplay() -> CGDirectDisplayID? {
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens.sorted {
            NSMouseInRect(mouse, $0.frame, false) && !NSMouseInRect(mouse, $1.frame, false)
        }
        for screen in screens {
            guard let id = screen.displayID, let panel = panels[id], panel.isVisible,
                  !Self.hasFullScreenWindow(on: screen) else { continue }
            return id
        }
        return nil
    }

    /// Make the window server redraw the panel that showed the page in full. A
    /// change of window alpha is applied to the whole window surface, so the
    /// server recomposites all of it, including areas its own damage tracking
    /// missed. The dip has to survive 8-bit quantization (0.99, not 0.999) and
    /// has to reach the server as its own frame: restored in the same run loop
    /// pass, the two changes merge into none.
    ///
    /// Only the screen the page was on (now, or before a close or a move) is
    /// dipped. The other screens' resting notches did not change, and on a
    /// screen without a hardware notch the dip showed as the notch vanishing
    /// for a moment.
    private func recompositePanels() {
        let ids = Set([model.activeDisplay, lastPageDisplay].compactMap { $0 })
        lastPageDisplay = model.activeDisplay
        for (id, panel) in panels where ids.contains(id) && panel.isVisible {
            let alpha = panel.alphaValue
            guard alpha > 0.5 else { continue }
            let dipped = alpha - 0.01
            panel.alphaValue = dipped
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak panel] in
                guard let panel, abs(panel.alphaValue - dipped) < 0.0001 else { return }
                panel.alphaValue = alpha
            }
        }
    }

    /// Build the transparent canvas panel for one screen, injecting per-screen
    /// metrics so the SwiftUI tree knows which display it's on, how tall its
    /// resting notch is, and whether to draw the camera dot.
    private func makePanel(on screen: NSScreen, id: CGDirectDisplayID) -> NotchPanel {
        let overreach = Self.canvasTopOverreach
        let rect = NSRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight + overreach)
        let panel = NotchPanel(contentRect: rect)

        // A corner panel draws like a notch-less screen's: no camera dot, menu
        // bar height, no cutout to fit.
        let floating = Self.isCorner(id, on: screen)
        let hasNotch = screen.safeAreaInsets.top > 0 && !floating
        let hardwareNotchWidth = hasNotch ? Self.hardwareNotchWidth(of: screen) : nil
        let root = ZStack(alignment: .top) {
            ContentView(model: model)
                .frame(width: canvasWidth, height: canvasHeight, alignment: .top)
                // Push the drawing back down by the overreach, so the strip above
                // the screen edge is empty canvas and the island still starts
                // exactly at the top of the visible screen.
                .padding(.top, overreach)
                .frame(width: canvasWidth, height: canvasHeight + overreach, alignment: .top)

            // A real in-bounds target for the physical top row. The first
            // `overreach` points sit above the screen; the extra two overlap the
            // visible notch, putting y == screen.maxY strictly INSIDE the target
            // instead of on another half-open max edge. It only exists while the
            // click level is armed, and its width is the measured hardware cutout
            // so live menu-bar pixels on either shoulder remain click-through.
            TopEdgeClickTarget(model: model, displayID: id)
                .frame(width: hardwareNotchWidth ?? Tokens.notchWidth,
                       height: overreach + 2)
        }
            .frame(width: canvasWidth, height: canvasHeight + overreach, alignment: .top)
            // The live string store — observed app-wide so an App Language switch
            // re-renders every panel's SwiftUI tree instantly, no relaunch.
            .environmentObject(Localization.shared)
            .environment(\.notchMetrics, NotchMetrics(
                canvasWidth: canvasWidth,
                displayID: id,
                restHeight: Self.restHeight(of: screen, hasNotch: hasNotch, floating: floating),
                hasHardwareNotch: hasNotch,
                hardwareNotchWidth: hardwareNotchWidth,
                floating: floating
            ))

        let hosting = FirstMouseHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.appearance = panel.appearance
        hosting.frame = rect
        // Let clicks pass through the transparent canvas to apps underneath;
        // only the glass form itself is interactive.
        panel.contentView = hosting

        // A click on the open island claims the keyboard (see
        // `NotchPanel.onClickInside`).
        panel.onClickInside = { [weak self] in
            guard let self else { return }
            self.panelOpenAtLastPress[id] = self.model.isOpen(on: id)
            self.focusPanelForClick(on: id)
        }
        panel.onDoubleClickInside = { [weak self] in self?.pinPanelOnDoubleClick(on: id) }
        panel.onResignKey = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.model.open, self.model.activeDisplay == id else { return }
                guard !self.panels.values.contains(where: \.isKeyWindow) else { return }
                self.model.collapseOnResignKey(from: id)
            }
        }

        position(panel, on: screen, id: id)
        panel.orderFrontRegardless()
        return panel
    }

    /// Hand the keyboard to the panel the user just clicked, if it isn't already
    /// holding it. Only while that panel is open: a press on the resting notch
    /// belongs to the open gesture, which brings the app forward itself once the
    /// island unfurls.
    ///
    /// This is the same handoff the open edge runs — resign any stale key panel,
    /// make this one key, record who was frontmost so closing hands focus back,
    /// then activate. Without it a panel left open (pinned) while the user works
    /// in another app can be clicked and read but answers no chord, because the
    /// keystrokes never reach this app at all.
    private func focusPanelForClick(on id: CGDirectDisplayID) {
        guard model.isOpen(on: id), let panel = panels[id] else { return }
        guard !panel.isKeyWindow || !NSApp.isActive else { return }
        for p in panels.values where p !== panel && p.isKeyWindow {
            p.resignKey()
        }
        panel.makeKeyAndOrderFront(nil)
        recordAppToRestore()
        NSApp.activate(for: panel)
    }

    /// Records the app the user is in, for the panel's close to hand back to.
    private func recordAppToRestore() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        appToRestoreOnClose = front
    }

    /// Whether each panel was open when its last press arrived. A double-click
    /// that opened the notch on its first click is not a pin.
    private var panelOpenAtLastPress: [CGDirectDisplayID: Bool] = [:]

    /// Double-click on the open panel pins or unpins it. Same exclusions as ⌘P
    /// (see `NotchModel.canTogglePin`).
    private func pinPanelOnDoubleClick(on id: CGDirectDisplayID) {
        guard panelOpenAtLastPress[id] == true, model.isOpen(on: id),
              model.canTogglePin else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            model.toggleAnswerPin()
        }
    }

    /// The canvas, with one AppKit behaviour SwiftUI can't reach: a click that
    /// arrives while the panel isn't key is DELIVERED, not spent making it key.
    ///
    /// The island is an overlay you poke at without leaving whatever you were in,
    /// so it is almost never the key window when you reach for it. AppKit's
    /// default swallows that first press — which is exactly the press the click
    /// level's open gesture rides on, and it read as the notch ignoring the click
    /// (or needing a second one). Everything reachable in this panel is the
    /// user's own overlay; there is no "click to focus first" step to protect.
    private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// The click level's last two visible top-edge points, hosted inside the
    /// overreaching canvas instead of outside the island's layout bounds. SwiftUI
    /// can route this target all the way to its gesture because no ancestor has
    /// to accept an out-of-bounds hit first.
    private struct TopEdgeClickTarget: View {
        @IslandObserved var model: NotchModel
        let displayID: CGDirectDisplayID

        private var armed: Bool {
            !model.isOpen(on: displayID) && model.hoverSensitivity.opensOnClickOnly
        }

        var body: some View {
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in model.notchClicked(on: displayID) },
                    including: armed ? .gesture : .none
                )
                .allowsHitTesting(armed)
        }
    }

    /// Center the canvas horizontally and flush its top edge to the very top of
    /// the screen, so the SwiftUI notch sits exactly where the hardware notch
    /// (or the menu bar, on external screens) is.
    ///
    /// On a Dynamic Island screen the floating card sits in the top-right
    /// corner instead: the canvas's right edge meets the screen's, the card sits
    /// `cornerInset` in from it, and the top is `cornerInset` below the menu bar.
    private func position(_ panel: NSPanel, on screen: NSScreen, id: CGDirectDisplayID) {
        let full = screen.frame
        let corner = Self.isCorner(id, on: screen)
        if corner { cornerDisplays.insert(id) } else { cornerDisplays.remove(id) }
        (panel as? NotchPanel)?.setRestLevel(corner ? NotchPanel.cardLevel : NotchPanel.restingLevel)
        var x = corner
            ? full.maxX - canvasWidth
            : full.midX - canvasWidth / 2
        // AppKit's origin is bottom-left; place the canvas so its top aligns
        // with the screen's top edge (the card's top, on a corner display).
        var top = corner
            ? full.maxY - Self.menuBarHeight(of: screen) - Self.cornerInset
            : full.maxY
        let anchor = corner && MenuBarCardPlacement.current == .underIcon
            ? statusItemAnchor(on: screen) : nil
        if let anchor {
            // Under the menu bar icon: the chat's column centred on it, kept
            // `cornerInset` inside the screen's sides. The card is pinned
            // `cornerInset` in from the canvas's trailing edge.
            let inset = Self.cornerInset
            let columnMid = canvasWidth - inset - NotchMetrics.chatWidth / 2
            let lowest = full.minX + inset - (canvasWidth - inset - NotchMetrics.chatWidth)
            x = min(max(anchor - columnMid, lowest), full.maxX - canvasWidth)
            top = full.maxY - Self.menuBarHeight(of: screen)
            anchoredCorners.insert(id)
        } else if corner, id == NotchModel.menuBarCardDisplay, cardOffset == .zero {
            // The icon is not on screen (hidden by the system, or behind the
            // notch with a full menu bar), or the user put the card on the
            // right (`MenuBarCardPlacement.right`). The card still hangs right under
            // the menu bar at the right and unfolds down, the same as under
            // the icon, instead of flying in from the screen's edge.
            top = full.maxY - Self.menuBarHeight(of: screen)
            anchoredCorners.insert(id)
        } else {
            anchoredCorners.remove(id)
        }
        var y = top - canvasHeight
        if corner, anchor == nil {
            let offset = clampedCardOffset(cardOffset, on: screen)
            x += offset.width
            y += offset.height
        }
        // Bottom stays put; the extra height goes on top, past the screen edge.
        let frame = NSRect(x: x, y: y,
                           width: canvasWidth,
                           height: canvasHeight + Self.canvasTopOverreach)
        if panel.frame != frame {
            panel.setFrame(frame, display: panel.isVisible)
        }
        cornerFrames[id] = corner ? frame : nil
        // Tell the model where this canvas sits on screen and how tall its
        // resting notch is — the ground-truth pointer test that filters
        // synthetic hover enter/exit events needs both (see
        // `NotchModel.pointerInsideIsland`). Same formula as the metrics
        // injection in `makePanel`.
        let hasNotch = screen.safeAreaInsets.top > 0 && !corner
        // The capsule's hover zone is the menu bar's height, wider than the
        // capsule itself.
        let capsule = !hasNotch && !corner && NotchlessStyle.current == .capsule
        let menuBarHidden = screen.visibleFrame.maxY >= screen.frame.maxY - 1
        if menuBarHidden != model.menuBarHiddenDisplays.contains(id) {
            if menuBarHidden { model.menuBarHiddenDisplays.insert(id) }
            else { model.menuBarHiddenDisplays.remove(id) }
        }
        model.registerPanelFrame(
            frame,
            restHeight: Self.restHeight(of: screen, hasNotch: hasNotch, floating: corner),
            hardwareNotchWidth: capsule ? NotchMetrics.capsuleHoverWidth
                : hasNotch ? Self.hardwareNotchWidth(of: screen) : nil,
            topOverreach: Self.canvasTopOverreach,
            for: id)
    }

    /// The card stays on `screen`: no further right or up than its corner, and
    /// no further left or down than leaves it on screen.
    private func clampedCardOffset(_ offset: CGSize, on screen: NSScreen) -> CGSize {
        let full = screen.frame
        let maxLeft = full.width - NotchMetrics.floatingWidth - Self.cornerInset * 2
        let maxDown = full.height - Self.menuBarHeight(of: screen) - Self.cornerInset * 2 - 80
        return CGSize(width: min(0, max(-maxLeft, offset.width)),
                      height: min(0, max(-maxDown, offset.height)))
    }

    /// One step of a card drag: the window follows the pointer, and the
    /// position is kept when the drag ends.
    private func dragCard(ended: Bool) {
        guard let id = model.activeDisplay, cornerDisplays.contains(id),
              !anchoredCorners.contains(id),
              let panel = panels[id], let screen = panel.screen ?? preferredScreen() else { return }
        let mouse = NSEvent.mouseLocation
        let start = cardDrag ?? (mouse, cardOffset)
        cardDrag = ended ? nil : start
        cornerFlight.stop()
        cardOffset = clampedCardOffset(CGSize(width: start.offset.width + mouse.x - start.mouse.x,
                                              height: start.offset.height + mouse.y - start.mouse.y),
                                       on: screen)
        position(panel, on: screen, id: id)
        if ended {
            UserDefaults.standard.set([Double(cardOffset.width), Double(cardOffset.height)],
                                      forKey: Self.cardOffsetKey)
        }
    }

    /// The card's position menu: back to the top-right corner, flying there.
    private func resetCardPosition() {
        cardOffset = .zero
        UserDefaults.standard.removeObject(forKey: Self.cardOffsetKey)
        for id in cornerDisplays {
            guard let panel = panels[id], let screen = panel.screen ?? preferredScreen() else { continue }
            let from = panel.frame
            position(panel, on: screen, id: id)
            guard panel.isVisible, let target = cornerFrames[id] else { continue }
            panel.setFrame(from, display: false)
            cornerFlight.fly(panel, to: target.origin, on: screen)
        }
    }

    /// The width of the screen's physical notch, measured from the gap between
    /// the two menu bar areas macOS lays items out in. Nil on screens with no
    /// cutout (external displays, non-notched Macs) — there the drawn island IS
    /// the notch, so the hover judgement falls back to the drawn width.
    ///
    /// Measured rather than assumed: `Tokens.notchWidth` is a drawing constant
    /// (192pt) chosen to overshoot the real cutout (~185pt on a 14"), and using
    /// it to decide hovers put a few points of the judgement zone on live menu
    /// bar to either side.
    private static func hardwareNotchWidth(of screen: NSScreen) -> CGFloat? {
        let id = screen.displayID
        if let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let width = right.minX - left.maxX
            if width > 0 {
                if let id { measuredNotchWidths[id] = width }
                return width
            }
        }
        // The measurement can vanish on a screen that definitely has a cutout:
        // `auxiliaryTopLeftArea` is nil whenever the menu bar is hidden (auto-hide
        // on, or a full-screen app frontmost at the moment we ask). Falling back
        // to the drawing constant there would put the island back to overhanging
        // the cutout onto live screen, so prefer the last real measurement.
        if let id, let remembered = measuredNotchWidths[id] { return remembered }
        // Never measured, but the screen reports a top safe area — it HAS a cutout
        // we simply can't size right now. Estimate it from the screen's own width
        // (the notch runs ~12% of it across every notched Mac and every scaling
        // mode) and deliberately lean NARROW: drawn short the island just hides
        // deeper inside the cutout, drawn wide it paints over live screen.
        guard screen.safeAreaInsets.top > 0 else { return nil }
        return min(Tokens.notchWidth, screen.frame.width * 0.115)
    }

    /// Last successfully measured cutout width per display — see the fallback
    /// chain in `hardwareNotchWidth(of:)`.
    private static var measuredNotchWidths: [CGDirectDisplayID: CGFloat] = [:]

    /// The black zone's height: the cutout's on a notched screen, the menu
    /// bar's on a notch-less one, none on the floating card (its content takes
    /// the same inset from the top as from the sides).
    private static func restHeight(of screen: NSScreen, hasNotch: Bool, floating: Bool) -> CGFloat {
        if floating { return 0 }
        return hasNotch ? screen.safeAreaInsets.top + 1 : menuBarHeight(of: screen)
    }

    /// The resting-zone height for a notch-less screen: match the menu bar so
    /// the virtual notch nests inside it. `visibleFrame` already subtracts the
    /// menu bar from the top (the Dock only ever affects the bottom/sides);
    /// clamped so an auto-hidden menu bar can't yield a zero-height notch.
    private static func menuBarHeight(of screen: NSScreen) -> CGFloat {
        let h = screen.frame.maxY - screen.visibleFrame.maxY
        return h > 4 ? min(h, 40) : 24
    }

    /// Prefer the screen that actually has a notch (its `safeAreaInsets.top`
    /// exceeds the menu-bar height). Fall back to the main screen.
    private func preferredScreen() -> NSScreen? {
        if let notched = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) {
            return notched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// Where a summoned-from-anywhere open (shortcut, notification tap, menu
    /// action, Dock click) should land: keeps an already-open surface, else
    /// routes to `PrimaryMode` on the screen under the mouse.
    private func displayForSummon() -> CGDirectDisplayID? {
        if model.open, let active = model.activeDisplay, panels[active] != nil {
            return active
        }
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? preferredScreen()
        let cardID = NotchModel.menuBarCardDisplay
        if PrimaryMode.resolvesToMenuBar,
           let panel = panels[cardID],
           let screen {
            position(panel, on: screen, id: cardID)
            return cardID
        }
        if let id = screen?.displayID, panels[id] != nil {
            return id
        }
        if let preferred = preferredScreen()?.displayID, panels[preferred] != nil {
            return preferred
        }
        if let panel = panels[cardID], let screen {
            position(panel, on: screen, id: cardID)
            return cardID
        }
        return preferredScreen()?.displayID
    }
}

/// Whether the notch island is shown at the top of the screen — persisted in
/// `UserDefaults`, toggled in Settings → Appearance, consumed by
/// `AppDelegate.targetScreens()`. On by default.
enum NotchMode {
    private static let key = "notchModeEnabled"
    static var isEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: key) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}

/// Which screens carry a notch island — persisted in `UserDefaults`, edited in
/// Settings → Display, consumed by `AppDelegate.rebuildPanels()`.
enum DisplayPlacement: String, CaseIterable, Identifiable {
    /// Every connected screen gets an island: the real notch on the built-in
    /// display, a menu-bar-height virtual notch on externals. The default —
    /// the point of the app is being one hover away wherever you're working.
    case all
    /// The classic single-panel behavior: only the notched (or main) screen.
    case builtIn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all:     return L("placement.all")
        case .builtIn: return L("placement.builtIn")
        }
    }

    private static let key = "displayPlacement"
    static var current: DisplayPlacement {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(DisplayPlacement.init) ?? .all
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// How the island draws on a screen without a camera housing (an external
/// display or a Mac with no notch): the black notch flush with the top edge,
/// or a translucent glass capsule floating just below it. Persisted in
/// `UserDefaults`, chosen in Settings → Appearance. Built-in notched screens
/// always draw the notch.
enum NotchlessStyle: String, CaseIterable, Identifiable {
    case notch
    case capsule

    var id: String { rawValue }

    var label: String {
        switch self {
        case .notch:   return L("notchlessStyle.notch")
        case .capsule: return L("notchlessStyle.capsule")
        }
    }

    static let key = "notchlessStyle"
    static var current: NotchlessStyle {
        get {
            UserDefaults.standard.string(forKey: "notchlessStyle")
                .flatMap(NotchlessStyle.init) ?? .capsule
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "notchlessStyle")
        }
    }
}

/// Whether the island auto-hides while a full-screen app covers the screen it
/// sits on — persisted in `UserDefaults`, toggled in Settings → General,
/// consumed by `AppDelegate`'s full-screen watcher. On by default: a virtual
/// notch floating over full-screen video on an external display reads as a
/// smudge, so it steps out of the way and returns when you leave full screen.
/// (The built-in display's hardware notch is physical and always there, so this
/// only governs the drawn island on external / non-notched screens.)
enum HideNotchInFullscreen {
    /// Always on: the island hides while a full-screen app covers an
    /// external display. Settings no longer offers the switch.
    static let isEnabled = true
}

/// How eagerly the resting notch unfurls under the pointer — persisted in
/// `UserDefaults`, edited in Settings → General, consumed by
/// `NotchModel.hoverEntered`.
///
/// It exists because the resting hover strip spans the menu bar's full height,
/// so travelling along the bar past the notch kept unfurling the panel over
/// whatever the user was reaching for. The three steps are three answers to
/// "does arriving sideways count as arriving?": never on its own, only if you
/// didn't blow straight through, or always.
///
/// Declared low→high; the picker renders `allCases` in this order.
enum HoverSensitivity: String, CaseIterable, Identifiable {
    /// Hover never opens the panel. The notch acknowledges the pointer with a
    /// haptic tap and a few points of outward flex (`NotchModel.hoverPeek`), and
    /// a click is what unfurls it — the level for anyone whose pointer lives on
    /// the menu bar and who wants the island to stay folded until asked.
    case click
    /// The default before `.click`. Hover opens, except on a fast crossing within 25° of
    /// horizontal, which is handed to the entry watch and opens only if the
    /// pointer settles.
    case balanced
    /// Hover opens on contact, whatever the approach looked like.
    case instant

    var id: String { rawValue }

    var label: String {
        switch self {
        case .click:    return L("hover.click")
        case .balanced: return L("hover.balanced")
        case .instant:  return L("hover.instant")
        }
    }

    /// Degrees off horizontal, each side, within which an approach is deferred to
    /// the entry watch instead of opening on contact. Zero defers nothing.
    ///
    /// Lives with the sensitivity cases so the gate that reads the entry vector
    /// (`NotchModel.isMenuBarSweep`) gets its threshold from the selected policy.
    var blockedAngle: Double {
        switch self {
        // Never read: `opensOnClickOnly` answers first and this level never
        // opens on contact at all, so there is no approach left to judge.
        case .click:    return 0
        case .balanced: return 25
        case .instant:  return 0
        }
    }

    /// True on the level where hover alone never unfurls the panel — the one
    /// gate that has to run BEFORE the vector tests, since on this level there
    /// is no approach good enough to open on.
    var opensOnClickOnly: Bool { self == .click }

    private static let key = "hoverSensitivity"

    /// A new install starts on `.click`; a Mac that ran Notch before keeps
    /// `.balanced`, the earlier default. The first read writes the choice
    /// down, so finishing the intro later cannot flip it.
    static var current: HoverSensitivity {
        get {
            let raw = UserDefaults.standard.string(forKey: key)
            // `low` was merged into `balanced`; a Mac that stored it moves there.
            if raw == "low" {
                UserDefaults.standard.set(HoverSensitivity.balanced.rawValue, forKey: key)
                return .balanced
            }
            if let stored = raw.flatMap(HoverSensitivity.init(rawValue:)) {
                return stored
            }
            let initial: HoverSensitivity = OnboardingService.hasRunBefore ? .balanced : .click
            UserDefaults.standard.set(initial.rawValue, forKey: key)
            return initial
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// The artwork used by the running app in the Dock and app switcher. The bundle
/// keeps `AppIcon` as its primary icon; this small preference only overrides the
/// live `NSApplication` image when the user picks another style.
enum AppIconStyle: String, CaseIterable, Identifiable {
    case original
    case eyes
    case dot

    var id: String { rawValue }

    /// The styles Settings offers. Dot stays out until it ships.
    static var selectable: [AppIconStyle] {
        AppIconStyleFeature.dotEnabled ? allCases : [.original, .eyes]
    }

    var label: String {
        switch self {
        case .original: return L("appIcon.original")
        case .eyes: return L("appIcon.eyes")
        case .dot: return L("appIcon.dot")
        }
    }

    var image: NSImage? {
        switch self {
        case .original:
            return Self.systemUsesDarkAppearance ? Self.originalDark : NSImage(named: "OriginalAppIcon")
        case .eyes:
            return Self.systemUsesDarkAppearance ? Self.eyesDark : NSImage(named: "AppIcon")
        case .dot:
            return NSImage(named: Self.systemUsesDarkAppearance
                           ? "DarkModeAppIcon"
                           : "LightModeAppIcon")
        }
    }

    /// Whether the current appearance matches the light Eyes `AppIcon` shipped in
    /// the bundle, so AppKit can draw the native bundle icon without an override.
    var usesBundleDefault: Bool {
        self == .eyes && !Self.systemUsesDarkAppearance
    }

    private static var systemUsesDarkAppearance: Bool { AppearanceStore.macOSIsDark }

    /// The original tile inverted for dark mode: the off-white paper tile
    /// becomes `ink` (`#26262A`) and the dark mark becomes `eyeInk` (`#ECEBE6`),
    /// matching `eyesDark`'s palette while keeping `OriginalAppIcon`'s exact mark
    /// geometry and edge anti-aliasing. Rendered at 256×256 px (max Dock @2x
    /// resolution = 256 KB) instead of 1024×1024 px.
    private static func originalDarkImage() -> NSImage? {
        guard let base = NSImage(named: "OriginalAppIcon") else { return nil }
        let side = 256
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = ctx.data
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        base.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        let paperLum = 245.0
        let inkLum = 39.0
        let invSpan = 1.0 / (paperLum - inkLum)
        let tileR = 38.0, tileG = 38.0, tileB = 42.0
        let markR = 236.0, markG = 235.0, markB = 230.0

        for i in stride(from: 0, to: side * side * 4, by: 4) {
            let a = pixels[i + 3]
            guard a > 0 else { continue }
            let af = Double(a) / 255.0
            let r = min(Double(pixels[i]) / af, 255.0)
            let g = min(Double(pixels[i + 1]) / af, 255.0)
            let b = min(Double(pixels[i + 2]) / af, 255.0)
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            let t = min(max((paperLum - lum) * invSpan, 0.0), 1.0)
            pixels[i]     = UInt8(((tileR + (markR - tileR) * t) * af).rounded())
            pixels[i + 1] = UInt8(((tileG + (markG - tileG) * t) * af).rounded())
            pixels[i + 2] = UInt8(((tileB + (markB - tileB) * t) * af).rounded())
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 128, height: 128))
    }

    private static let originalDark = originalDarkImage()

    /// The original tile with Notchi's two resting eyes (`NotchiForm.restingEyes`)
    /// in place of the mark, as wide as the mark was. Light: the original's
    /// colours, dark eyes on the off-white tile. Dark: the same two colours
    /// swapped, with the eyes in the resting notch's ink (`NotchiMarkPose.ink`).
    /// Rendered into an explicit 256×256 px CGContext (256 KB) rather than a
    /// 1024pt block-backed NSImage (which allocated 2048×2048 px = 16 MB @2x).
    private static func eyesImage(dark: Bool) -> NSImage? {
        guard let base = NSImage(named: "AppIcon") else { return nil }
        let px = 256
        let side = CGFloat(px)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: px,
                  height: px,
                  bitsPerComponent: 8,
                  bytesPerRow: px * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        let paper = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 241 / 255, alpha: 1)
        let ink = NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 42 / 255, alpha: 1)
        let eyeInk = NSColor(srgbRed: 0xEC / 255, green: 0xEB / 255, blue: 0xE6 / 255, alpha: 1)
        let tile = dark ? ink : paper
        let eyes = dark ? eyeInk : ink
        let unit: CGFloat = (442 * (side / 1024)) / NotchiBlob.markWidth

        // Flip vertically to match the original flipped NSImage drawing coordinates.
        ctx.translateBy(x: 0, y: side)
        ctx.scaleBy(x: 1, y: -1)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        base.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()

        ctx.setBlendMode(.sourceAtop)
        ctx.setFillColor(tile.cgColor)
        ctx.fill(rect)
        ctx.setBlendMode(.normal)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        for b in NotchiForm.restingEyes where b.alpha > 0.01 {
            let w = CGFloat(b.w) * unit, h = CGFloat(b.h) * unit
            let cap = min(w, h) / 2
            func r(_ v: Double) -> CGFloat { min(CGFloat(v) * unit, cap) }
            let shape = UnevenRoundedRectangle(
                cornerRadii: .init(topLeading: r(b.tl), bottomLeading: r(b.bl),
                                   bottomTrailing: r(b.br), topTrailing: r(b.tr)),
                style: .continuous
            ).path(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
            let move = CGAffineTransform(translationX: c.x + CGFloat(b.x) * unit,
                                         y: c.y + CGFloat(b.y) * unit)
            ctx.addPath(shape.applying(move).cgPath)
            ctx.setFillColor(eyes.cgColor)
            ctx.fillPath()
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 128, height: 128))
    }

    private static let eyesDark = eyesImage(dark: true)

    /// Styles that follow the system's light / dark appearance.
    var followsAppearance: Bool { true }

    /// Both catalog images already resolve to their visible app-icon bounds.
    /// Keeping one shared scale makes the Appearance previews line up.
    var previewScale: CGFloat {
        1
    }

    private static let key = "appIconStyle"

    /// Eyes is the fallback for installs that never picked a style, including
    /// an unknown value left by a future build.
    static var current: AppIconStyle {
        get {
            guard AppIconStyleFeature.isEnabled else { return .original }
            let stored = UserDefaults.standard.string(forKey: key)
            // Migrate the short-lived three-card build: either LED choice now
            // means the single adaptive Dot style.
            let style: AppIconStyle = (stored == "lightMode" || stored == "darkMode")
                ? .dot
                : stored.flatMap(AppIconStyle.init(rawValue:)) ?? .eyes
            return selectable.contains(style) ? style : .eyes
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Gates the icon picker in Settings → Appearance, and the Dot style inside it.
enum AppIconStyleFeature {
    static let isEnabled = true
    static let dotEnabled = false
}

/// Whether the app shows an icon in the Dock — persisted in `UserDefaults`,
/// edited in Settings → General, consumed by `AppDelegate` to pick the
/// activation policy. Hidden by default: this is a notch overlay, so it ships
/// as a pure menu-bar-less accessory (`.accessory`); flipping it to shown makes
/// it a `.regular` app with a Dock icon for users who want one place to relaunch
/// or quit it from.
enum DockIconVisibility: String, CaseIterable, Identifiable {
    case hidden
    case shown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hidden: return L("dock.hidden")
        case .shown:  return L("dock.shown")
        }
    }

    /// The `NSApplication.ActivationPolicy` this choice maps to. `.accessory`
    /// keeps the app off the Dock and out of the ⌘-Tab switcher (the overlay's
    /// natural home); `.regular` gives it a Dock icon and app menu.
    var activationPolicy: NSApplication.ActivationPolicy {
        switch self {
        case .hidden: return .accessory
        case .shown:  return .regular
        }
    }

    private static let key = "dockIconVisibility"
    static var current: DockIconVisibility {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(DockIconVisibility.init) ?? .hidden
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Whether the app launches itself when the user logs in — backed by the system
/// login-item registry via `SMAppService.mainApp`, not `UserDefaults`. The OS is
/// the source of truth (the user can also remove the item in System Settings →
/// General → Login Items), so `isEnabled` reads the live status rather than a
/// cached flag. Off by default: nothing registers until the user asks for it in
/// Settings → General.
enum LaunchAtLogin {
    private static let cacheKey = "launchAtLogin.cached"

    /// Fast cached value for synchronous SwiftUI `@State` init so opening
    /// Settings never blocks the main thread on an `SMAppService` XPC call.
    static var cachedEnabled: Bool {
        UserDefaults.standard.bool(forKey: cacheKey)
    }

    /// The live registration status of the main app as a login item.
    static var isEnabled: Bool {
        let enabled = SMAppService.mainApp.status == .enabled
        UserDefaults.standard.set(enabled, forKey: cacheKey)
        return enabled
    }

    /// Reads `SMAppService.mainApp.status` off the main thread and updates the cache.
    static func refreshEnabled() async -> Bool {
        await Task.detached(priority: .utility) {
            let enabled = SMAppService.mainApp.status == .enabled
            UserDefaults.standard.set(enabled, forKey: cacheKey)
            return enabled
        }.value
    }

    /// Register or unregister the app as a login item. Throwing surfaces to the
    /// caller so the toggle can revert its optimistic state if the OS refuses
    /// (e.g. the item is disabled at the system level and needs the user to
    /// re-enable it in System Settings).
    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            // `register` throws if already registered as *disabled*; a plain
            // `.enabled` re-register is a no-op, so only act when the state differs.
            if service.status != .enabled { try service.register() }
        } else {
            if service.status == .enabled { try service.unregister() }
        }
        UserDefaults.standard.set(enabled, forKey: cacheKey)
    }
}

extension NSScreen {
    /// The CoreGraphics display ID — the stable key panels are tracked by
    /// across layout changes.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value
    }

    /// This screen's frame in CoreGraphics global coordinates — top-left origin,
    /// y growing *down* — the space `CGWindowListCopyWindowInfo` reports window
    /// bounds in. `NSScreen.frame` is bottom-left with the primary display at the
    /// origin, so flip about the primary display's top edge to compare a screen
    /// against a full-screen window's bounds.
    var cgFrame: CGRect {
        let primaryHeight = NSScreen.screens
            .first(where: { $0.frame.origin == .zero })?.frame.height ?? frame.height
        return CGRect(x: frame.minX,
                      y: primaryHeight - frame.maxY,
                      width: frame.width,
                      height: frame.height)
    }

    /// The screen a global pointer location sits on — the one answer every
    /// "which display is the user on right now?" question in the app goes
    /// through (panel summons, the pointer-side shortcut window).
    ///
    /// Not `NSMouseInRect(_:_:false)`: it deliberately owns only three of a
    /// rect's four edges (x ∈ [minX, maxX), y ∈ (minY, maxY]) so neighbouring
    /// *views* never both claim a point — and on stacked displays that hands a
    /// pointer resting exactly on the seam to the screen *below*. `CGRect.contains`
    /// has the same flaw mirrored (it drops the top edge, i.e. the menu-bar row).
    /// Nor `NSScreen.main` as a fallback — the screen with the key window, which
    /// has nothing to do with where the mouse is.
    ///
    /// So: nearest screen by distance-to-frame. A point inside (or on any edge
    /// of) exactly one screen scores zero there and nowhere else; a genuine seam
    /// point is ambiguous by definition and resolves deterministically to the
    /// first of the two. The answer is never "whatever app is frontmost".
    static func containing(_ point: NSPoint) -> NSScreen? {
        screens.min {
            $0.frame.squaredDistance(to: point) < $1.frame.squaredDistance(to: point)
        }
    }
}

private extension CGRect {
    /// Zero when the point lies inside the rect or on any of its edges;
    /// otherwise the squared distance to the nearest edge.
    func squaredDistance(to p: CGPoint) -> CGFloat {
        let dx = max(minX - p.x, 0, p.x - maxX)
        let dy = max(minY - p.y, 0, p.y - maxY)
        return dx * dx + dy * dy
    }
}


#if DEBUG
/// TEMP: click-latency probe (remove after). Logs mouse-downs, the pin
/// action and main-thread stalls over 50 ms to /tmp/notchi-click-probe.log.
enum TMPClickProbe {
    nonisolated(unsafe) static var t0 = CACurrentMediaTime()
    static func log(_ s: String) {
        let line = String(format: "%.3f %@\n", CACurrentMediaTime() - t0, s)
        writes.async { append(line) }
    }
    private static let writes = DispatchQueue(label: "com.notchglass.click-probe", qos: .utility)
    private static func append(_ line: String) {
        if let h = FileHandle(forWritingAtPath: "/tmp/notchi-click-probe.log") {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(toFile: "/tmp/notchi-click-probe.log", atomically: true, encoding: .utf8)
        }
    }
    static func install() {
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { e in
            log(e.type == .leftMouseDown ? "mouseDown" : "mouseUp")
            return e
        }
        var woke: CFTimeInterval = 0
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, 0) { _, a in
            let now = CACurrentMediaTime()
            if a == .afterWaiting { woke = now }
            else if woke > 0 {
                let ms = (now - woke) * 1000
                if ms > 50 { log(String(format: "stall %.0fms", ms)) }
                woke = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
    }
}
#endif
