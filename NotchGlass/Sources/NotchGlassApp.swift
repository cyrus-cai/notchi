import SwiftUI

/// True entry point. Before SwiftUI/AppKit spins up, the headless service mode
/// is peeled off: launched with `GrokSearchMCPServer.launchFlag`, this binary is
/// a tiny MCP stdio server (grok spawns it to reach Notch's unified web-search
/// backend — see `GrokCLIService`) and must never touch the UI stack. Everything
/// else falls through to the normal SwiftUI app.
@main
enum NotchGlassMain {
    static func main() {
        if CommandLine.arguments.contains(GrokSearchMCPServer.launchFlag) {
            GrokSearchMCPServer.runAndExit()
        }
        #if DEBUG
        // `Notchi --proactive-probe <context characters> <stand-in connector tools>`
        if let i = CommandLine.arguments.firstIndex(of: "--proactive-probe") {
            let numbers = CommandLine.arguments.dropFirst(i + 1).compactMap { Int($0) }
            Task { @MainActor in
                print(await ProactiveEngine.shared.probe(contextChars: numbers.first ?? 14_000,
                                                         connectors: numbers.dropFirst().first ?? 28))
                Foundation.exit(0)
            }
            RunLoop.main.run()
        }
        // `Notchi --check-window-drop <folder>` (`WindowFileDropCheck`)
        if let i = CommandLine.arguments.firstIndex(of: "--check-window-drop"), i + 1 < CommandLine.arguments.count {
            MainActor.assumeIsolated { WindowFileDropCheck.run(CommandLine.arguments[i + 1]) }
        }
        // `Notchi --check-features <folder> <port>` (`FeatureSelfCheck`)
        if let i = CommandLine.arguments.firstIndex(of: "--check-features"), i + 2 < CommandLine.arguments.count {
            MainActor.assumeIsolated { FeatureSelfCheck.run(CommandLine.arguments[i + 1], port: CommandLine.arguments[i + 2]) }
        }
        if CommandLine.arguments.contains("--verify-settings-registry") {
            let failures = MainActor.assumeIsolated {
                SettingsRegistry.verifyRoundTrip(in: NotchModel())
            }
            if failures.isEmpty {
                print("✓ SettingsRegistry round-trip verified (\(SettingsRegistry.all.count) settings).")
                Foundation.exit(0)
            } else {
                for failure in failures {
                    fputs("✗ \(failure)\n", stderr)
                }
                Foundation.exit(1)
            }
        }
        #endif
        NotchGlassApp.main()
    }
}

/// The app. Runs as a UI-element (no Dock icon, no menu bar app
/// window) — it's a single floating panel that grows out of the Mac's notch.
/// The real work happens in `AppDelegate`, which owns the borderless panel.
struct NotchGlassApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // No standard windows — everything, Settings included (see
        // `InlineSettingsView`), lives in the notch panel created by the
        // AppDelegate. SwiftUI's `App` still requires at least one scene, so we keep a
        // `Settings` scene — but macOS wires the app menu's "Settings…" item
        // straight to it, so a menu click WILL open this window (⌘, never gets
        // here; the AppDelegate's key monitor swallows it first). Instead of a
        // blank window, the scene redirects: it closes its own window on sight
        // and routes to the in-panel settings via the same notification ⌘, uses.
        Settings { SettingsRedirectView() }
            // Slot a "Check for Updates…" item into the standard app menu, right
            // under "About Notch". Done through SwiftUI's command system (not a
            // hand-inserted `NSMenuItem`) so it survives SwiftUI rebuilding the
            // menu after launch. The app menu only exists in `.regular` mode (Dock
            // icon shown); in the default `.accessory` overlay there's no menu bar
            // at all, so the item simply isn't visible then. The action routes
            // through `AppDelegate` via a notification.
            .commands {
                CommandGroup(after: .appInfo) {
                    Button(L("about.checkForUpdates") + "…") {
                        NotificationCenter.default.post(
                            name: .checkForUpdatesRequested, object: nil)
                    }
                }
                // View menu. Without its keys: they can be changed in Settings,
                // and the window reads them itself.
                CommandGroup(before: .toolbar) {
                    Button(L("shortcuts.sidebar")) {
                        NotificationCenter.default.post(name: .sidebarToggleRequested, object: nil)
                    }
                }
            }
    }
}

/// Rendered inside the native Settings window when something opens it (in
/// practice: the app menu's "Settings…" item). Immediately hides + closes that
/// window and posts `.openSettingsRequested`, so every entry point lands in the
/// in-panel settings (`InlineSettingsView`) through one path.
private struct SettingsRedirectView: View {
    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .background(SettingsWindowInterceptor())
    }
}

private struct SettingsWindowInterceptor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { InterceptorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class InterceptorView: NSView {
        private var keyObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
            guard let window else { return }
            redirect(window)
            // SwiftUI may keep the closed window around and re-show the same
            // instance on the next menu click (no new viewDidMoveToWindow), so
            // also redirect every time this window becomes key.
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                guard let self, let window = self.window else { return }
                self.redirect(window)
            }
        }

        private func redirect(_ window: NSWindow) {
            // Hide synchronously so the blank window never gets a visible
            // frame; defer the close so we're not tearing the window down
            // while AppKit is still mid-way through presenting it.
            window.alphaValue = 0
            NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            DispatchQueue.main.async { [weak window] in
                window?.close()
            }
        }

        deinit {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
            }
        }
    }
}
