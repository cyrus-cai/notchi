import AppKit
import SwiftUI

/// The archive's search text, held outside the view so the window's Esc can
/// read and clear it.
@MainActor
final class HistoryArchiveSearch: ObservableObject {
    @Published var query = ""
    /// Goes up when the caret should be in the search field (⌘F).
    @Published var focusRequest = 0
    /// The last request the field answered.
    var focusTaken = 0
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

/// The complete conversation archive, a page of the Notchi window
/// (`WorkspacePage.history`): a master list on the left (search + source filter + every
/// retained item) and a detail pane on the right that renders the selected
/// conversation's full transcript. Selecting a row only changes this page's own
/// `selection`, nothing outside it.
struct HistoryArchiveView: View {
    @ObservedObject var model: NotchModel
    @ObservedObject var search: HistoryArchiveSearch

    private var query: String { search.query }
    @FocusState private var searchFocused: Bool
    @State private var sourceFilter: NotchModel.HistoryItem.Source?
    /// Whether the Ask bucket's children (Notes / Reminders) are unfurled. Ask is
    /// the parent; its two sub-filters only appear once Ask is tapped.
    @State private var askExpanded = false
    @State private var selection: UUID? = nil
    @State private var hasLosses = false

    private func takeFocusRequest() {
        guard search.focusRequest != search.focusTaken else { return }
        search.focusTaken = search.focusRequest
        DispatchQueue.main.async { searchFocused = true }
    }

    private var filteredItems: [NotchModel.HistoryItem] {
        var items = model.history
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
        return VStack(spacing: 0) {
            WorkspacePageHeader(title: L("history.window.title")) { EmptyView() }
            HSplitView {
                master(items: items)
                    .frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
                detail
                    .frame(minWidth: 300, maxWidth: .infinity)
            }
        }
        // Opens on the newest one. The search field keeps the caret.
        .onAppear { if selected == nil { selection = items.first?.id } }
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
            if hasLosses { lossNotice }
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
        .onAppear { hasLosses = HistoryRescue.hasLosses }
    }

    /// A conversation or the index could not be read; opens the folder that
    /// has the originals (`HistoryRescue`).
    private var lossNotice: some View {
        Button { NSWorkspace.shared.open(HistoryRescue.folder) } label: {
            Text(L("history.unreadable"))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func header(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(icon: "magnifyingglass")
                    .sfFont(Tokens.TypeSize.label, weight: .medium)
                    .foregroundStyle(Tokens.text3)
                TextField(L("history.window.search"), text: $search.query)
                    .focused($searchFocused)
                    .onAppear { takeFocusRequest() }
                    .onChange(of: search.focusRequest) { takeFocusRequest() }
                    .textFieldStyle(.plain)
                    .sfFont(Tokens.TypeSize.form)
                    .foregroundStyle(Tokens.text1)
                if !query.isEmpty {
                    HistorySearchClear { search.query = "" }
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

    /// Ask, with Notes and Reminders inside it, and Agent.
    private func filterRow(count: Int) -> some View {
        let askGroupActive = sourceFilter == .ask || sourceFilter == .note || sourceFilter == .reminder
        let subsShown = askExpanded || askGroupActive
        let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
        return HStack(spacing: 6) {
            filterPill(.ask, L("history.window.filter.ask"), active: askGroupActive) {
                withAnimation(spring) {
                    if sourceFilter == .ask {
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
            // Agent — the other bucket. Folds the Ask children when picked.
            filterPill(.agent, L("history.window.filter.agent")) {
                withAnimation(spring) {
                    sourceFilter = sourceFilter == .agent ? nil : .agent
                    askExpanded = false
                }
            }
            Spacer()
            Text(L("history.window.count", count))
                .sfFont(Tokens.TypeSize.meta)
                .foregroundStyle(Tokens.text3)
                .monospacedDigit()
        }
        .animation(spring, value: subsShown)
    }

    private func filterPill(_ source: NotchModel.HistoryItem.Source?, _ title: String,
                            active: Bool? = nil, action: (() -> Void)? = nil) -> some View {
        HistoryFilterPill(
            title: title,
            active: active ?? (sourceFilter == source),
            // Notes and Reminders sit inside Ask: a second click goes back to it.
            action: action ?? { sourceFilter = sourceFilter == source ? .ask : source }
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
                            if selection == item.id { selection = Self.neighbour(of: id, in: items.map(\.id)) }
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

    /// The row that takes the selection when `id` is deleted: the one under it,
    /// else the one over it.
    static func neighbour(of id: UUID, in ids: [UUID]) -> UUID? {
        guard let i = ids.firstIndex(of: id) else { return ids.first }
        return i + 1 < ids.count ? ids[i + 1] : (i > 0 ? ids[i - 1] : nil)
    }

    private var emptyList: some View {
        VStack(spacing: 8) {
            Image(icon: "clock.arrow.circlepath")
                .sfFont(Tokens.TypeSize.figure, weight: .light)
                .foregroundStyle(Tokens.text4)
            Text(query.isEmpty && sourceFilter == .agent
                 ? L("history.window.empty.agent")
                 : (query.isEmpty && sourceFilter == nil
                    ? L("history.window.empty")
                    : L("history.window.empty.filtered")))
                .sfFont(Tokens.TypeSize.form)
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
                // Reading the conversation may be what found it damaged.
                .onAppear { hasLosses = HistoryRescue.hasLosses }
        } else {
            VStack(spacing: 10) {
                Image(icon: "text.bubble")
                    .sfFont(Tokens.TypeSize.figure, weight: .light)
                    .foregroundStyle(Tokens.text4)
                Text(L("history.window.detail.empty"))
                    .sfFont(Tokens.TypeSize.form)
                    .foregroundStyle(Tokens.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Empties the search field.
private struct HistorySearchClear: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(icon: "xmark")
                .sfFont(Tokens.TypeSize.caption, weight: .semibold)
                .foregroundStyle(hovering ? Tokens.text1 : Tokens.text3)
                // The click area reaches the field's edges; the field keeps its height.
                .padding(8)
                .contentShape(Rectangle())
                .padding(-8)
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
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
                        .sfFont(Tokens.TypeSize.form)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(selected ? Tokens.text1 : Tokens.text2)
                    Text(item.t, style: .date)
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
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
                .sfFont(Tokens.TypeSize.meta).monospacedDigit()
                .foregroundStyle(Tokens.text3)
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
                    .sfFont(Tokens.TypeSize.prompt)
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.t.formatted(date: .abbreviated, time: .shortened))
                        .sfFont(Tokens.TypeSize.meta)
                        .foregroundStyle(Tokens.text3)
                    // A failed run must read as failed here too — the transcript
                    // alone can look like an ordinary answer. (Cancelled was the
                    // user's own act; success is the default — neither needs a tag.)
                    if item.source == .agent, item.agentOutcome == "failure" {
                        Text(L("history.detail.agent.failed"))
                            .sfFont(Tokens.TypeSize.meta)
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
                .sfFont(Tokens.TypeSize.form)
                .foregroundStyle(Tokens.text1)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: jump) {
                HStack(spacing: 5) {
                    Text(item.source == .note ? L("recent.badge.notes") : L("recent.badge.reminders"))
                        .sfFont(Tokens.TypeSize.label)
                    Image(icon: "arrow.up.right").sfFont(Tokens.TypeSize.caption, weight: .semibold)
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
                    .sfFont(Tokens.TypeSize.meta)
                    .foregroundStyle(isUser ? NotchModel.Panel.chat.intentInk : Tokens.text3)
                if let model = turn.answerModel ?? turn.regenModel, !model.isEmpty {
                    Text(prettyModel(model))
                        .sfFont(Tokens.TypeSize.caption)
                        .foregroundStyle(Tokens.text3)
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
                .sfFont(Tokens.TypeSize.form)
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

// MARK: - Standalone window style

/// The Notchi window's look: a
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

    /// The veil over the material: dark in dark mode, light in light, in the
    /// accent's glass colours, so text keeps its footing over any wallpaper.
    private struct Veil: View {
        @Environment(\.colorScheme) private var colorScheme
        @ObservedObject private var look = AppearanceStore.shared
        @ObservedObject private var glass = GlassStore.shared

        var body: some View {
            let light = colorScheme == .light
            let base = look.palette.isOriginal ? (light ? 0.6 : veilOpacity) : (light ? 0.72 : 0.8)
            // The glass slider: more or less of the material shows through.
            let opacity = glass.level.isOpaque ? 1 : 1 - (1 - base) * glass.level.lerp(1.25, 1, 0.5)
            Color(nsColor: light ? look.palette.mist : look.palette.smoke).opacity(opacity)
                .overlay(AccentGlow())
        }
    }

    /// The veil on its own, for a window whose content is not in yet.
    static func veil() -> NSView { NSHostingView(rootView: Veil().ignoresSafeArea()) }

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
            .background(Veil().ignoresSafeArea()))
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

/// A page's name, in the title row of its card or above a Settings pane.
struct StandaloneWindowTitle: View {
    let text: String
    @ObservedObject private var look = AppearanceStore.shared

    var body: some View {
        Text(text)
            .font(.sf(17 * look.textScale))
            .foregroundStyle(Tokens.text1)
            .lineLimit(1)
    }
}
