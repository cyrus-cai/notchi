import AppKit
import SwiftUI

/// Which history surface opened the archive. The menu-bar History command and
/// the unified split browser use `.all`; the legacy bucketed list keeps Chat and
/// Agent separated.
enum HistoryArchiveScope: String {
    case all, chat, agent
}

/// The standalone **History** window: a genuinely self-contained top-level window
/// showing the COMPLETE conversation/capture archive — not the newest-slice the
/// notch list keeps (see `NotchModel.notchRecentCap`).
///
/// It is deliberately DECOUPLED from the notch panel. Clicking a conversation here
/// expands its full transcript *inside this window* (a list ↔ detail split); it
/// never summons the notch, never mutates the notch's on-screen state, and never
/// closes itself. The only thing it shares with the rest of the app is the
/// persisted history data itself (read-only browsing + delete) and the
/// Notes/Reminders jump, which is an explicit "leave the app" action by nature.
///
/// It wears `StandaloneWindowStyle`, like Settings.
@MainActor
final class HistoryArchiveWindowController: NSObject, NSWindowDelegate {
    static let shared = HistoryArchiveWindowController()

    private var window: NSWindow?
    private let search = HistoryArchiveSearch()

    /// True while the History window is on screen. The notch-close path checks this
    /// before yielding activation back to the app the user came from: with the
    /// History window up, pushing Notch to the background would drag this window
    /// down with the whole `.accessory` app, reading as "the window closed itself".
    var isVisible: Bool { window?.isVisible ?? false }

    private override init() {}

    /// Open (or bring to front) the History window. Reuses the single instance so
    /// repeated invocations don't stack duplicates.
    func present(model: NotchModel, scope: HistoryArchiveScope = .all,
                 focusSearch: Bool = false) {
        search.wantsFocus = focusSearch
        if let window {
            // Re-scope even when the window is already open: moving from Agent to
            // Chat (or back) must not retain the previous bucket's rows.
            search.query = ""
            window.contentView = StandaloneWindowStyle.content(
                HistoryArchiveView(model: model, search: search, scope: scope)
                    .notchTooltipClipBox())
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = HistoryArchiveNSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("history.window.title")
        StandaloneWindowStyle.apply(to: window, toolbar: "NotchHistoryToolbar")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 680, height: 400)

        search.query = ""
        window.onEscape = { [weak self, weak window] in
            guard let self, let window else { return }
            // Three steps out: clear the search text, leave the search field,
            // then close the window.
            if !self.search.query.isEmpty {
                self.search.query = ""
            } else if window.firstResponder is NSText {
                window.makeFirstResponder(nil)
            } else {
                window.performClose(nil)
            }
        }
        window.contentView = StandaloneWindowStyle.content(
            HistoryArchiveView(model: model, search: search, scope: scope)
                // Same as the detached window: this window's edges are the wall
                // its hover tooltips clamp to.
                .notchTooltipClipBox())
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("NotchHistoryArchive")

        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Drop the instance so the next open builds a fresh window bound to the
        // current model, rather than reviving a torn-down one.
        window = nil
    }
}

/// The archive's search text, held outside the view so the window's Esc can
/// read and clear it.
@MainActor
private final class HistoryArchiveSearch: ObservableObject {
    @Published var query = ""
    /// Set by `present(focusSearch:)`: the view puts the caret in the search
    /// field when it appears, then clears it.
    var wantsFocus = false
}

/// The archive window. It answers Esc and the image arrows itself: the panel's
/// key catcher only acts while the panel is key.
private final class HistoryArchiveNSWindow: NSWindow {
    /// Runs when Esc is pressed with no image or link confirmation open.
    var onEscape: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        SelectableTextCopy.note(event, in: self)
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if SelectableTextCopy.copyIfNeeded(event, in: self) { return true }
        // Arrow keys carry `.numericPad` and `.function`; a key pressed while an
        // input method is composing belongs to the input method.
        let bare = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function]).isEmpty
        let composing = (firstResponder as? NSTextView)?.hasMarkedText() ?? false
        if event.type == .keyDown, bare, !composing {
            if event.keyCode == 123, ImageLightboxCenter.shared.step(-1, in: self) { return true }
            if event.keyCode == 124, ImageLightboxCenter.shared.step(1, in: self) { return true }
            if event.keyCode == 53 {
                if ImageLightboxCenter.shared.dismiss(in: self) { return true }
                if LinkGate.shared.cancel(in: self) { return true }
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A soft glass hairline used in place of AppKit's `Divider()` — the same
/// whisper-white rule the notch panel uses to separate sections, so seams read as
/// light caught on the glass rather than a stock grey line.
private struct GlassHairline: View {
    var horizontal: Bool = true
    var body: some View {
        Rectangle()
            .fill(Tokens.hairline)
            .frame(width: horizontal ? nil : 1, height: horizontal ? 1 : nil)
    }
}

// MARK: - Content

/// The archive's content: a master list on the left (search + source filter + every
/// retained item) and a detail pane on the right that renders the selected
/// conversation's full transcript. Entirely self-hosted — selecting a row only
/// changes this window's own `selection`, nothing outside it. The panes are
/// transparent over the window's material (`StandaloneWindowStyle`).
private struct HistoryArchiveView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var search: HistoryArchiveSearch
    let scope: HistoryArchiveScope

    private var query: String { search.query }
    @FocusState private var searchFocused: Bool
    @State private var sourceFilter: NotchModel.HistoryItem.Source?
    /// Whether the Ask bucket's children (Notes / Reminders) are unfurled. Ask is
    /// the parent; its two sub-filters only appear once Ask is tapped.
    @State private var askExpanded = false
    @State private var selection: UUID? = nil

    init(model: NotchModel, search: HistoryArchiveSearch, scope: HistoryArchiveScope = .all) {
        self.model = model
        self.search = search
        self.scope = scope
        _sourceFilter = State(initialValue: scope == .agent ? .agent : nil)
        _askExpanded = State(initialValue: scope == .chat)
    }

    private var filteredItems: [NotchModel.HistoryItem] {
        var items = model.history.filter { item in
            switch scope {
            case .all:   true
            case .chat:  item.source != .agent
            case .agent: item.source == .agent
            }
        }
        if let sourceFilter {
            items = items.filter { $0.source == sourceFilter }
        }
        guard !query.isEmpty else { return items }
        return items.filter { $0.displayTitle.localizedCaseInsensitiveContains(query) }
    }

    private var selected: NotchModel.HistoryItem? {
        guard let selection else { return nil }
        return model.history.first { $0.id == selection }
    }

    var body: some View {
        // ONE filter pass per render: the filter walks the whole (unbounded)
        // archive, and reading the computed property at each use (the empty check,
        // the rows, the header's count) would triple the per-keystroke cost.
        let items = filteredItems
        return HSplitView {
            master(items: items)
                .frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
            detail
                .frame(minWidth: 300, maxWidth: .infinity)
        }
        .frame(minWidth: 560, minHeight: 380)
        .imageLightboxHost()
        // Link clicks on this surface go through the pre-check, and its
        // confirmation card is drawn here, inside the clip (see `LinkGate`).
        .linkGateHost()
        .thirdPartyConsentHost()
    }

    // MARK: - Master (list)

    private func master(items: [NotchModel.HistoryItem]) -> some View {
        VStack(spacing: 0) {
            header(count: items.count)
            GlassHairline()
            if items.isEmpty {
                emptyList
            } else {
                list(items: items)
            }
        }
        // Transparent: the window glass shows through. A whisper-faint left-column
        // wash sets the master apart from the detail without a solid fill.
        .background(Tokens.ink.opacity(0.02))
    }

    private func header(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // The window names itself here, where Settings does, lifted into the
            // empty strip under the traffic lights (see
            // `StandaloneWindowStyle.titleLift`) so the search field keeps the
            // place it had before the name existed.
            StandaloneWindowTitle(text: L("history.window.title"))
                .padding(.horizontal, 12)
                .padding(.top, -StandaloneWindowStyle.titleLift)
                .padding(.bottom, 4)

            HStack(spacing: 8) {
                Image(icon: "magnifyingglass")
                    .font(.sf(Tokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(Tokens.text3)
                TextField(L("history.window.search"), text: $search.query)
                    .focused($searchFocused)
                    .onAppear {
                        guard search.wantsFocus else { return }
                        search.wantsFocus = false
                        DispatchQueue.main.async { searchFocused = true }
                    }
                    .textFieldStyle(.plain)
                    .font(.sf(Tokens.TypeSize.form))
                    .foregroundStyle(Tokens.text1)
                if !query.isEmpty {
                    Button { search.query = "" } label: {
                        Image(icon: "xmark")
                            .font(.sf(Tokens.TypeSize.caption, weight: .semibold))
                            .foregroundStyle(Tokens.text4)
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            // The search field wears the panel's glass-capsule chrome — a real
            // translucent glass pill with the specular rim, matching the notch's
            // own input affordances.
            .glassCapsule(in: Capsule(style: .continuous), brighter: false)
            .contentShape(Capsule(style: .continuous))

            filterRow(count: count)
        }
        .padding(12)
    }

    /// The global archive can switch buckets. A See All launched from the notch is
    /// locked to its originating bucket, with Chat still able to narrow to Ask,
    /// Notes, or Reminders inside that boundary.
    private func filterRow(count: Int) -> some View {
        let chatScoped = scope == .chat
        let askGroupActive = chatScoped
            ? sourceFilter == nil || sourceFilter == .ask
                || sourceFilter == .note || sourceFilter == .reminder
            : sourceFilter == .ask || sourceFilter == .note || sourceFilter == .reminder
        let subsShown = chatScoped || askExpanded || askGroupActive
        let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
        return HStack(spacing: 6) {
            if scope != .agent {
                // In Chat scope this parent means the complete Chat bucket. In the
                // global archive it retains the existing Ask-only filter behavior.
                filterPill(.ask, L("history.window.filter.ask"), active: askGroupActive) {
                    withAnimation(spring) {
                        if chatScoped {
                            sourceFilter = nil
                            askExpanded = true
                        } else if sourceFilter == .ask {
                            sourceFilter = nil
                            askExpanded = false
                        } else {
                            sourceFilter = .ask
                            askExpanded = true
                        }
                    }
                }
                if subsShown {
                    filterPill(.note, L("history.window.filter.notes"))
                    filterPill(.reminder, L("history.window.filter.reminders"))
                }
            }

            if scope == .all {
                // Agent — the other bucket. Folds the Ask children when picked.
                filterPill(.agent, L("history.window.filter.agent")) {
                    withAnimation(spring) {
                        sourceFilter = sourceFilter == .agent ? nil : .agent
                        askExpanded = false
                    }
                }
            } else if scope == .agent {
                // Fixed scope marker: its action is deliberately inert because
                // this window was opened from Agent's own See All.
                filterPill(.agent, L("history.window.filter.agent"), active: true) {}
            }
            Spacer()
            Text(L("history.window.count", count))
                .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                .foregroundStyle(Tokens.text4)
                .monospacedDigit()
        }
        .animation(spring, value: subsShown)
    }

    private func filterPill(_ source: NotchModel.HistoryItem.Source?, _ title: String,
                            active: Bool? = nil, action: (() -> Void)? = nil) -> some View {
        HistoryFilterPill(
            title: title,
            active: active ?? (sourceFilter == source),
            action: action ?? { sourceFilter = source }
        )
    }

    private func list(items: [NotchModel.HistoryItem]) -> some View {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Scrolled by AppKit, and only the rows near the viewport built
        // (`VirtualStack`); the same list as the chat's messages.
        return AppKitScrollView {
            VirtualStack(ids: items.map(\.id), alignment: .center, spacing: 4) { id in
                if let item = byID[id] {
                    HistoryArchiveRow(
                        item: item,
                        selected: selection == item.id,
                        select: { selection = item.id },
                        delete: model.isProtectedMainThread(item) ? nil : {
                            if selection == item.id { selection = nil }
                            model.deleteHistory(id: item.id)
                        },
                        jump: { model.openCaptureInApp(item) }
                    )
                }
            }
            .padding(.horizontal, 8)
            // The edge-fade reserve, both ends: rest rests the first / last row
            // outside its taper at full strength, per the shared fade discipline.
            .padding(.top, 32)
            .padding(.bottom, 64)
        }
        .modifier(ScrollEdgeFade(top: true, bottom: true, topFade: 32, bottomFade: 64))
    }

    private var emptyList: some View {
        VStack(spacing: 8) {
            Image(icon: "clock.arrow.circlepath")
                .font(.sf(Tokens.TypeSize.figure, weight: .light))
                .foregroundStyle(Tokens.text4)
            Text(query.isEmpty && sourceFilter == .agent
                 ? L("history.window.empty.agent")
                 : (query.isEmpty && sourceFilter == nil
                    ? L("history.window.empty")
                    : L("history.window.empty.filtered")))
                .font(.sf(Tokens.TypeSize.form))
                .foregroundStyle(Tokens.text3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Detail (transcript)

    @ViewBuilder
    private var detail: some View {
        if let item = selected {
            HistoryDetailView(item: item, jump: { model.openCaptureInApp(item) })
                .id(item.id)
        } else {
            VStack(spacing: 10) {
                Image(icon: "text.bubble")
                    .font(.sf(Tokens.TypeSize.figure, weight: .light))
                    .foregroundStyle(Tokens.text4)
                Text(L("history.window.detail.empty"))
                    .font(.sf(Tokens.TypeSize.form))
                    .foregroundStyle(Tokens.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One source-filter pill in the master header, in the app's one tab-chip style.
/// Tapping toggles the filter.
private struct HistoryFilterPill: View {
    let title: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        TabChip(title: title, active: active, action: action)
    }
}

/// One master-list row: title + date, a trailing time/destination affordance, a
/// selected glass wash, and a right-click Delete. Selecting only sets this window's
/// selection — it does not touch the notch. The selected/hover states use the same
/// `HistoryRowStyle` glass-hint the notch's Recent rows use, not a solid accent fill.
private struct HistoryArchiveRow: View {
    let item: NotchModel.HistoryItem
    let selected: Bool
    let select: () -> Void
    /// Nil for a row that can't be deleted (the main thread).
    let delete: (() -> Void)?
    let jump: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .font(.sf(Tokens.TypeSize.form))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(selected ? Tokens.text1 : Tokens.text2)
                    Text(item.t, style: .date)
                        .font(.sf(Tokens.TypeSize.meta))
                        .foregroundStyle(Tokens.text4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(HistoryRowStyle(selected: selected))
        .liquidGlassContextMenu(
            entries: {
                guard let delete else { return [] }
                return [.item(title: L("recent.delete"), systemImage: "trash",
                              destructive: true, action: delete)]
            },
            fallback: { EmptyView() })
    }

    @ViewBuilder
    private var trailing: some View {
        if item.source.isThread {
            Text(relativeTime(item.t))
                .font(.sf(Tokens.TypeSize.meta, weight: .medium).monospacedDigit())
                .foregroundStyle(Tokens.text4)
        } else {
            CaptureJumpButton(
                title: item.source == .note ? L("recent.badge.notes") : L("recent.badge.reminders"),
                tint: item.source.tint,
                action: jump
            )
        }
    }
}

/// The detail pane: the full transcript of one conversation, rendered entirely
/// inside this window from the saved `Turn`s. A Note/Reminder capture has no
/// transcript, so it shows a short card with a jump button instead. Transparent so
/// the window glass shows through; the transcript bubbles carry their own glass.
private struct HistoryDetailView: View {
    let item: NotchModel.HistoryItem
    let jump: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            titleBar
            GlassHairline()
            if item.source.isThread {
                transcript
            } else {
                capture
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var titleBar: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayTitle)
                    .font(.sf(Tokens.TypeSize.prompt, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.t.formatted(date: .abbreviated, time: .shortened))
                        .font(.sf(Tokens.TypeSize.meta))
                        .foregroundStyle(Tokens.text4)
                    // A failed run must read as failed here too — the transcript
                    // alone can look like an ordinary answer. (Cancelled was the
                    // user's own act; success is the default — neither needs a tag.)
                    if item.source == .agent, item.agentOutcome == "failure" {
                        Text(L("history.detail.agent.failed"))
                            .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                            .foregroundStyle(Tokens.danger.opacity(0.9))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The agent record's own jump: the folder the run worked in — the same
            // affordance the Note/Reminder detail has toward its app, in the run's
            // violet. Only for rows that kept the full path (`link`).
            if item.source == .agent, let path = item.link, !path.isEmpty {
                CaptureJumpButton(title: L("agent.openFolder"), tint: Tokens.agentTint) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
            }
        }
        .padding(16)
    }

    private var transcript: some View {
        let turns = item.conversation
        let byID = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Like the list beside it: a long agent thread is dozens of bubbles
        // and only a few fit the pane, so only those near the viewport are
        // built (`VirtualStack`). The pane opens at the top.
        return AppKitScrollView {
            VirtualStack(ids: turns.map(\.id), spacing: 14,
                         estimate: { byID[$0].map(MenuBarChat.estimatedHeight) }) { id in
                if let turn = byID[id] {
                    TranscriptBubble(turn: turn)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            // The edge-fade reserve, both ends: rest rests the first / last bubble
            // outside its taper at full strength, per the shared fade discipline.
            .padding(.top, 32)
            .padding(.bottom, 64)
        }
        .modifier(ScrollEdgeFade(top: true, bottom: true, topFade: 32, bottomFade: 64))
        // Another conversation opens at its own top.
        .id(item.id)
    }

    private var capture: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.q)
                .font(.sf(Tokens.TypeSize.form))
                .foregroundStyle(Tokens.text1)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: jump) {
                HStack(spacing: 5) {
                    Text(item.source == .note ? L("recent.badge.notes") : L("recent.badge.reminders"))
                        .font(.sf(Tokens.TypeSize.label, weight: .medium))
                    Image(icon: "arrow.up.right").font(.sf(Tokens.TypeSize.caption, weight: .semibold))
                }
                .foregroundStyle(Tokens.text2)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassCapsule(in: Capsule(style: .continuous), brighter: false, tint: item.source.tint)
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(GlassPressStyle())
            Spacer()
        }
        .padding(16)
    }
}

/// One transcript bubble in the detail pane — a labelled, selectable block per
/// turn (You / Assistant), with an optional trailing model tag on answers. The
/// bubble sits on a faint glass wash (a hint, not a slab) in the panel's language:
/// the user's turn leans toward the Ask blue, the assistant's stays neutral ink.
private struct TranscriptBubble: View {
    let turn: NotchModel.Turn

    private var isUser: Bool { turn.role == "user" }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(isUser ? L("history.detail.you") : L("history.detail.assistant"))
                    .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                    .foregroundStyle(isUser ? NotchModel.Panel.chat.intentInk : Tokens.text3)
                if let model = turn.answerModel ?? turn.regenModel, !model.isEmpty {
                    Text(prettyModel(model))
                        .font(.sf(Tokens.TypeSize.caption))
                        .foregroundStyle(Tokens.text4)
                }
            }
            // What this turn was asked WITH, above what it said — click to open the
            // same in-window lightbox a chat image uses.
            if !turn.imageFiles.isEmpty {
                SavedTurnImages(files: turn.imageFiles, menu: { url in
                    ImageMenuActions.entries(for: url)
                })
            }
            Text(turn.displayText)
                .font(.sf(Tokens.TypeSize.form))
                .foregroundStyle(Tokens.text1)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(
                    RoundedRectangle.window
                        // A whisper of glass on the bubble: a faint tinted floor, a
                        // thin real-material shimmer, and a hairline rim — the same
                        // "hint of glass, not a slab" recipe the notch rows use.
                        .fill(isUser
                              ? NotchModel.Panel.chat.intentTint.opacity(0.06)
                              : Tokens.ink.opacity(0.03))
                        .overlay(
                            RoundedRectangle.window
                                .fill(.thinMaterial)
                                .opacity(0.14)
                        )
                        .overlay(
                            RoundedRectangle.window
                                .strokeBorder(Tokens.hairline, lineWidth: 0.5)
                        )
                )
            let notchi = ([turn.reaction].compactMap { $0 } + turn.modelReactions.map(\.emoji))
            if !turn.userReactions.isEmpty || !notchi.isEmpty {
                ReactionChips(reactions: turn.userReactions.map(\.emoji), modelReactions: notchi)
                    .padding(.top, ReactionChips.gap - 5)
            }
        }
    }

    /// Strip the vendor prefix / `:free` suffix so a bare model name shows, matching
    /// the notch footer's presentation.
    private func prettyModel(_ raw: String) -> String {
        if let name = ModelRatings.nonoDisplayName(for: raw) { return name }
        var s = raw
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        if s.hasSuffix(":free") { s = String(s.dropLast(":free".count)) }
        return s
    }
}

/// Settings in a standard macOS window: titlebar with traffic lights, the
/// system window shadow, and a behind-window material. Used when the panel is
/// the floating card (menu bar card / Dynamic Island screens), whose transparent
/// glass is a poor surface for a long form.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?

    var isVisible: Bool { window?.isVisible ?? false }

    private override init() {}

    func present(model: NotchModel) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = HistoryArchiveNSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsMetrics.windowWidth, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("settings.title")
        StandaloneWindowStyle.apply(to: window, toolbar: nil)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // Notchi has no Dock icon by default, so a click on another app's
        // window put Settings behind it with no way back but reopening it,
        // which read as Settings closing itself. It stays above other windows.
        window.level = .floating
        window.minSize = NSSize(width: 700, height: 480)
        window.onEscape = { [weak window, weak model] in
            guard let model else { return }
            if let section = InlineSettingsView.Section(rawValue: model.settingsSection),
               let parent = section.parent {
                model.settingsSection = parent.rawValue
            } else if window?.firstResponder is NSText {
                window?.makeFirstResponder(nil)
            } else {
                window?.performClose(nil)
            }
        }

        window.contentView = StandaloneWindowStyle.content(SettingsWindowRoot(model: model)
            .environmentObject(Localization.shared)
            .notchTooltipClipBox())
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("NotchSettingsWindow.v4")
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Keep the window alive (`isReleasedWhenClosed = false`) so reopening
        // Settings skips recreating NSHostingView(InlineSettingsView) and
        // cold-starting ThemeWidgetControlViewService (~1–2s XPC stall).
    }
}

/// Settings sized to the window: the pane takes whatever height is left under
/// the header, inside the panel's own 15pt gutter.
private struct SettingsWindowRoot: View {
    @ObservedObject var model: NotchModel

    var body: some View {
        GeometryReader { proxy in
            let pad = NotchBody.panelPadding
            // A pushed page carries the back row under the titlebar, so its pane
            // gives that height back.
            let chrome = InlineSettingsView.windowChrome(sectionRaw: model.settingsSection)
            let pane = max(200, proxy.size.height - chrome - pad)
            InlineSettingsView(model: model)
                .environment(\.settingsWindowPaneHeight, pane)
                .padding(.horizontal, pad)
                .padding(.bottom, pad)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Standalone window style

/// The one look every standalone page window wears (Settings, History): a
/// transparent titlebar over an empty unified toolbar, the `.hudWindow` material
/// behind the window, and a black veil over it so text stays readable on a light
/// wallpaper.
@MainActor
enum StandaloneWindowStyle {
    /// Opacity of the black veil over the window material. Heavy on purpose: the
    /// material alone is a thin wash, so over a bright wallpaper the desktop
    /// showed through strongly enough that the window's own text lost its
    /// footing. This keeps the blurred backdrop as a hint of what is behind while
    /// the window reads as a dark surface of its own in every lighting.
    static let veilOpacity: Double = 0.55

    /// How far a window's name is pulled up out of the content flow, into the
    /// strip the traffic lights leave empty below them. The name belongs to the
    /// window, not to the page, so it costs no content height and leaves no
    /// empty band above the first row.
    static let titleLift: CGFloat = 32

    static func apply(to window: NSWindow, toolbar id: String?) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // An empty unified toolbar gives the taller titlebar row, so the
        // traffic lights sit level with a header drawn beside them.
        if let id {
            let toolbar = NSToolbar(identifier: id)
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }
        // No pinned appearance: the window follows the system's light or dark.
        window.appearance = nil
    }

    /// The veil over the material: black in dark mode, white in light, so text
    /// keeps its footing over any wallpaper either way.
    static let veil = Tokens.adaptive(dark: .black.withAlphaComponent(veilOpacity),
                                      light: .white.withAlphaComponent(0.6))

    /// `root` hosted over the material and the veil.
    /// `sizing` limits what the content's size may impose on the window. A
    /// root that fills whatever it is given (a `GeometryReader`) has no size
    /// of its own to offer, so it passes `.minSize` and leaves the window its
    /// own frame.
    static func content<V: View>(_ root: V, sizing: NSHostingSizingOptions? = nil) -> NSView {
        let material = AppearanceMaterialView()
        material.blendingMode = .behindWindow
        material.state = .active
        let hosting = NSHostingView(rootView: root
            .background(veil.ignoresSafeArea()))
        if let sizing { hosting.sizingOptions = sizing }
        hosting.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: material.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        return material
    }
}

/// The window material: `.hudWindow` in dark mode (the look these windows had
/// before light mode), the light window background in light mode.
private final class AppearanceMaterialView: NSVisualEffectView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        updateMaterial()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        updateMaterial()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMaterial()
    }

    private func updateMaterial() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        material = dark ? .hudWindow : .underWindowBackground
    }
}

/// The window's own name, drawn at the top-left of the content just under the
/// traffic lights — the row Settings opens with, worn the same way by History so
/// every standalone window names itself in the same place.
struct StandaloneWindowTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.sf(17, weight: .semibold))
            .foregroundStyle(Tokens.text1)
            .lineLimit(1)
    }
}
