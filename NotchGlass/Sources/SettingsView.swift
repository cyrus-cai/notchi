import SwiftUI

/// Notification names shared between the settings UI (`InlineSettingsView`,
/// rendered inside the notch panel) and `AppDelegate`.
extension Notification.Name {
    /// ⌘F while Settings is open in the Notchi window.
    static let settingsSearchRequested = Notification.Name("settingsSearchRequested")
    /// The View menu's item for the Notchi window's sidebar.
    static let sidebarToggleRequested = Notification.Name("sidebarToggleRequested")
    /// Posted after the user saves an API key or switches providers, so
    /// `AppDelegate` can rebuild the AI service and the next question goes live
    /// without a restart.
    static let aiBackendChanged = Notification.Name("aiBackendChanged")
    /// Posted by ⌘, (and the `NOTCH_SETTINGS` debug flag) so `AppDelegate` can
    /// open the panel straight into the inline settings view.
    static let openSettingsRequested = Notification.Name("openSettingsRequested")
    /// Posted by the model-detail card's first-party pill so Settings opens on
    /// that provider's pane (Notchi → Model, with the balance in view).
    static let openProviderSettingsRequested = Notification.Name("openProviderSettingsRequested")
    /// Posted by the app menu's "Check for Updates…" command so `AppDelegate`
    /// can open Settings → About and kick off a user-initiated update check.
    static let checkForUpdatesRequested = Notification.Name("checkForUpdatesRequested")
    /// Posted the instant before an installed update quits and reopens the app,
    /// so `AppDelegate` can fold the panel on purpose first. Without it the whole
    /// island blinks out mid-"Installing…" and comes back a second later with no
    /// motion in between.
    static let updateWillRelaunch = Notification.Name("updateWillRelaunch")
    /// Posted after the user changes the Display placement (Settings → Display),
    /// so `AppDelegate` can create/destroy per-screen panels immediately.
    static let displayPlacementChanged = Notification.Name("displayPlacementChanged")
    static let notchlessStyleChanged = Notification.Name("notchlessStyleChanged")
    /// Posted after the user toggles Notch mode (Settings → Appearance),
    /// so `AppDelegate` can create or destroy the notch panels immediately.
    static let notchModeChanged = Notification.Name("notchModeChanged")
    /// Posted after the user toggles the Dock icon (Settings → General), so
    /// `AppDelegate` can switch the app's activation policy live.
    static let dockIconVisibilityChanged = Notification.Name("dockIconVisibilityChanged")
    /// Posted after the user chooses an app icon (Settings → Appearance), so
    /// the Dock and app switcher update without a relaunch.
    static let appIconStyleChanged = Notification.Name("appIconStyleChanged")
    static let appIconAppearanceChanged = Notification.Name("appIconAppearanceChanged")
    /// Posted after the user toggles the menu bar icon (Settings → General),
    /// so `AppDelegate` can add or remove the status item right away.
    static let menuBarIconVisibilityChanged = Notification.Name("menuBarIconVisibilityChanged")
    /// Posted after the user toggles "Hide in full screen" (Settings → General),
    /// so `AppDelegate` re-evaluates which panels to hide right away.
    static let hideNotchInFullscreenChanged = Notification.Name("hideNotchInFullscreenChanged")
    /// Posted after the user changes the global summon shortcut (Settings →
    /// General), so `AppDelegate` re-registers the Carbon hot key immediately.
    static let summonHotKeyChanged = Notification.Name("summonHotKeyChanged")
    /// Posted after a prompt shortcut is added, removed, or re-recorded, so the
    /// live set of global Carbon hot keys follows the Shortcuts pane immediately.
    static let promptShortcutsChanged = Notification.Name("promptShortcutsChanged")
    /// Posted after an in-app action chord is rebound or reset from chat, so an
    /// open Shortcuts pane redraws instead of showing the pre-change binding.
    static let appShortcutsChanged = Notification.Name("appShortcutsChanged")
    /// Posted when the Shortcuts pane starts or stops listening for a chord, so
    /// every global hot key stands down and the recorder can actually observe the
    /// keys Notch itself owns (see `ShortcutRecording`).
    static let shortcutRecordingChanged = Notification.Name("shortcutRecordingChanged")
    /// Posted by the Recent list's "See all" action, so `AppDelegate` can open the
    /// standalone History window showing the complete, uncapped archive.
    static let openHistoryArchiveRequested = Notification.Name("openHistoryArchiveRequested")
    /// Posted when a CLI service's launch resolution lands (the `claude` / `codex` /
    /// `grok` / `cmd` binary probe finished), so the views that asked `isAvailable`
    /// while the answer was still unknown redraw with the real one. See
    /// `resolvedBinaryIfReady()` — availability reads never block a render, so this
    /// is what closes the loop.
    static let cliAvailabilityResolved = Notification.Name("cliAvailabilityResolved")
}
