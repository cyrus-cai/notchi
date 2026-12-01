import AppKit
import SwiftUI

/// The "What's New" release-notes reader. In the notch it takes over the body in
/// place of the recent list — same full-body takeover as `InlineSettingsView`,
/// reached from the menu bar, the Recent menu, or About in Settings
/// (`NotchModel.openWhatsNew`); the back chevron / Esc returns to the idle prompt.
/// The Settings window hosts the same reader as its own What's New page, which is
/// where About sends you there.
///
/// Content comes from `WhatsNewService`, whose notes are bundled into the app —
/// so the normal case is just a scrollable column of per-version sections, always
/// available, online or off. The empty state is a defensive fallback for the (not
/// expected) case of no bundled notes; it points at the Releases page so the
/// panel still hands the user somewhere to go.
///
/// The reader is TWO columns, same shape as inline Settings: a version rail on
/// the left, the notes on the right. The notes are ONE continuous scroll — no
/// version heading repeating over each block — and the rail tracks it, lighting
/// up whichever release the reading position currently sits in. Clicking a
/// version in the rail scrolls the notes to it.
struct WhatsNewView: View {
    @ObservedObject var model: NotchModel
    /// The panel draws its own back pill over the reader. The Settings window's
    /// What's New page already has one in its header, so it turns this off.
    var showsHeader: Bool = true
    /// Height both columns take. Nil keeps the panel's fixed budget
    /// (`NotchBody.immersiveListHeight`); the Settings window hands it its pane
    /// height so the reader fills the window instead of a 320pt strip.
    var height: CGFloat? = nil
    @ObservedObject private var service = WhatsNewService.shared
    /// Mirrors `MenuBarIconVisibility.current` for the switch under a blurb.
    @State private var menuBarIconShown = MenuBarIconVisibility.current == .shown

    /// Which release the notes column is currently parked in — the row the rail
    /// highlights. Empty until the first scroll report lands (see `activeVersion`),
    /// which reads as the newest release, the one the column opens on.
    @State private var active: String = ""

    /// The release a rail click asked the notes column to scroll to.
    @State private var jumpTarget: JumpTarget?

    /// While a rail jump animates, the scroll tracking stands down until this
    /// moment — otherwise every release the jump flies past would claim the rail.
    @State private var trackingResumesAt: Date = .distantPast

    /// The rail tick under the pointer, by index into `displayedEntries`.
    @State private var hoveredRailIndex: Int?

    /// Width of the version rail — the longest bar plus its inset.
    private let railWidth: CGFloat = 32

    /// How far below the viewport top a release's first line must pass before the
    /// rail calls it the one being read. A little slack, so a section counts as
    /// "current" the moment it settles under the top taper rather than the instant
    /// its first pixel appears.
    private let activationLine: CGFloat = 56

    /// Coordinate space the section probes measure in — the notes scroller itself,
    /// so a section parked at the top of the viewport reports ~0.
    private let scrollSpace = "whatsnew.notes"

    /// Both columns' height — FIXED, and borrowed from Recent, exactly as inline
    /// Settings does it: the island is the same height reading release notes as it
    /// is on the recent list. Recent's immersive layout floats its prompt over the
    /// scroll surface, so the whole 320pt is list; here the back-pill header
    /// (12 + 26 + 8) comes out of the same budget. A longer history just scrolls.
    private static let headerChrome: CGFloat = 12 + 26 + 8
    private var columnHeight: CGFloat {
        height ?? (NotchBody.immersiveListHeight - Self.headerChrome)
    }

    /// Length of the bottom taper where the notes dissolve as they scroll past the
    /// frame edge, matching the recent list's `edgeFade`.
    private let edgeFade: CGFloat = 64

    /// Empty room above the first release. The panel keeps a generous runway for
    /// its own back pill to hand off to; the Settings page already has that pill
    /// in its header, so its notes rest closer to the top of the pane.
    private var topRunway: CGFloat { showsHeader ? 28 : 8 }

    /// Keep the in-notch reader focused on the latest changes. The website is
    /// the complete archive once the bundled history grows beyond this point.
    private let inAppEntryLimit = 10

    private var displayedEntries: [WhatsNewService.Entry] {
        Array(service.entries.prefix(inAppEntryLimit))
    }

    private var hasMoreEntries: Bool {
        service.entries.count > inAppEntryLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Group {
                if !service.entries.isEmpty {
                    releaseList
                } else {
                    emptyState
                }
            }
            .animation(.easeOut(duration: 0.2), value: service.entries)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        if showsHeader { panelHeader }
    }

    private var panelHeader: some View {
        HStack(spacing: 10) {
            PanelBackPill(title: L("whatsnew.title"), help: L("whatsnew.back")) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    model.closeWhatsNew()
                }
            }

            Spacer()
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    // MARK: - Release list

    /// Rail on the left, notes on the right. Each column owns its OWN
    /// `ScrollViewReader` — one reader wrapping both left the jump ambiguous
    /// between two scrollers — and they talk through state: a rail click writes
    /// `jumpTarget`, which the notes column scrolls to; scrolling the notes writes
    /// `active`, which the rail follows.
    private var releaseList: some View {
        HStack(alignment: .top, spacing: 0) {
            versionRail

            notesColumn
                .padding(.leading, 14)
        }
        .onAppear {
            if active.isEmpty { active = displayedEntries.first?.version ?? "" }
        }
    }

    // MARK: - Version rail

    /// The left column: one quiet row per release, the one being read lit up.
    /// Scrolls on its own once the history outgrows the panel, and follows the
    /// reading position so the active row is always in sight.
    private var versionRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(displayedEntries.indices, id: \.self) { index in
                let entry = displayedEntries[index]
                VersionItem(
                    version: entry.version,
                    selected: entry.version == active,
                    hoverDistance: hoveredRailIndex.map { abs($0 - index) },
                    onHover: { inside in
                        if inside { hoveredRailIndex = index }
                        else if hoveredRailIndex == index { hoveredRailIndex = nil }
                    }
                ) {
                    active = entry.version
                    // Hand the jump to the notes column. A fresh token each
                    // time, so clicking the same row twice still fires.
                    jumpTarget = JumpTarget(version: entry.version)
                }
            }
        }
        .padding(.leading, 6)
        // The rail's first tick sits level with the notes' first line: both
        // columns sit below the same runway (see `notesColumn`).
        .padding(.top, topRunway + 2)
        .frame(width: railWidth, height: columnHeight, alignment: .topLeading)
    }

    private static func railID(_ version: String) -> String { "whatsnew.rail." + version }

    /// A rail click, carried to the notes column. Identity is the token, not the
    /// version, so re-picking the same release still scrolls.
    private struct JumpTarget: Equatable {
        var version: String
        var token = UUID()
    }

    // MARK: - Notes column

    /// The right column: every release's notes end to end, in one scroll. No
    /// per-version heading — the rail names what you're reading — just a hairline
    /// between releases so one block's FEATURES can't be mistaken for the next.
    private var notesColumn: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(displayedEntries.enumerated()), id: \.element.id) { index, entry in
                        VStack(alignment: .leading, spacing: 0) {
                            if index > 0 {
                                Rectangle()
                                    .fill(Tokens.hairline)
                                    .frame(height: 0.5)
                                    .padding(.vertical, 26)
                            }

                            releaseSection(entry)
                        }
                        // The jump anchor sits ABOVE the divider, so landing on a
                        // release parks its rule at the viewport's faded top edge
                        // and the notes themselves start clear of it.
                        .id(entry.id)
                        // Zero-size probe: where this release sits inside the
                        // viewport, which is what the rail tracks.
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: SectionOffsetsKey.self,
                                    value: [entry.id: g.frame(in: .named(scrollSpace)).minY]
                                )
                            }
                        )
                    }

                    if hasMoreEntries {
                        Button(L("whatsnew.viewAllReleaseNotes")) {
                            LinkGate.shared.open(UpdaterService.releaseNotesPage)
                        }
                        .buttonStyle(.plain).exemptsDoubleClickPin()
                        .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                        .foregroundStyle(Tokens.text2)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 34)
                    }
                }
                .padding(.horizontal, 4)
                // Breathing room the top taper falls across, so the newest release
                // rests below the gradient at full strength before any scrolling.
                .padding(.top, topRunway)
                .padding(.bottom, 20)
            }
            .onChange(of: jumpTarget) { _, target in
                guard let target else { return }
                // The jump sweeps past every release in between; freeze the
                // tracking for its duration so the rail doesn't strobe through
                // them on the way.
                trackingResumesAt = Date().addingTimeInterval(0.4)
                withAnimation(.easeOut(duration: 0.28)) {
                    proxy.scrollTo(target.version, anchor: .top)
                }
            }
        }
        .frame(height: columnHeight)
        .scrollIndicators(.never)
        .coordinateSpace(name: scrollSpace)
        // Both edges taper, so the notes dissolve into the header the same
        // way they dissolve into the bottom.
        .scrollEdgeFade(top: true, bottom: true, topFade: 28, bottomFade: edgeFade)
        .onPreferenceChange(SectionOffsetsKey.self) { offsets in
            guard Date() >= trackingResumesAt else { return }
            if let version = activeVersion(from: offsets), version != active {
                active = version
            }
        }
    }

    /// The lowest release whose first line has passed the activation line — the
    /// one the reader is actually inside. Falls back to the newest entry while the
    /// column still sits at the very top.
    private func activeVersion(from offsets: [String: CGFloat]) -> String? {
        let ordered = displayedEntries.compactMap { entry in
            offsets[entry.id].map { (entry.version, $0) }
        }
        guard !ordered.isEmpty else { return nil }
        return (ordered.last { $0.1 <= activationLine } ?? ordered[0]).0
    }

    /// One release's notes: a quiet version/date meta line — the rail says where
    /// you are, this says it again in the column so two adjacent blocks can't blur
    /// together — over its Feature / Improvement / Fix sub-sections, each present
    /// only when it has lines. The newest entry leads the column.
    private func releaseSection(_ entry: WhatsNewService.Entry) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.version)
                    .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                    .foregroundStyle(Tokens.text3)
                if entry.version == UpdaterService.currentVersion {
                    CurrentBadge()
                }
                Spacer(minLength: 0)
                if let date = entry.date, !date.isEmpty {
                    Text(date)
                        .font(.sf(Tokens.TypeSize.meta, weight: .medium))
                        .foregroundStyle(Tokens.text4)
                }
            }

            // The headline and its image are one block: 10pt apart rather than
            // the 18 between groups, so the picture reads as the headline's
            // and not as the section that follows it.
            if entry.headline?.isEmpty == false || entry.heroAssetName != nil
                || entry.blurb?.isEmpty == false {
                VStack(alignment: .leading, spacing: 10) {
                    if let headline = entry.headline, !headline.isEmpty {
                        // The release's one story, set like the card headlines
                        // in Settings (16.5 medium, tracking -0.35, `text1`)
                        // over the 12.5 bullets below — the same step those
                        // cards use to tell a headline from its gloss.
                        Text(headline)
                            .font(.sf(Tokens.TypeSize.prompt, weight: .medium))
                            .foregroundStyle(Tokens.text1)
                            .tracking(-0.35)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let heroAssetName = entry.heroAssetName {
                        // The asset's own proportions, not a fixed 2:1 — the
                        // shape is a property of the art, and a promo cropped
                        // to fit a number here is a worse promo.
                        Image(heroAssetName)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            // No hairline: promos since 0.8.3 bake in their own
                            // larger rounded corners, and a stroke at the window
                            // radius shows outside them.
                            .clipShape(RoundedRectangle.window)
                            .accessibilityHidden(true)
                    }

                    if let blurb = entry.blurb, !blurb.isEmpty {
                        // The picture's caption: the panel's own 12.5 bullet
                        // size, one step quieter in ink (`text3`), so it reads
                        // as the image explaining itself rather than as a
                        // fourth note that lost its dot.
                        Text(blurb)
                            .font(.sf(Tokens.TypeSize.label))
                            .foregroundStyle(Tokens.text3)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let blurbSwitch = entry.blurbSwitch {
                        blurbSwitchRow(blurbSwitch)
                    }

                    if let blurbAction = entry.blurbAction, shouldShowAction(blurbAction) {
                        actionButton(blurbAction)
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !entry.features.isEmpty {
                noteGroup(heading: L("whatsnew.section.features"),
                          lines: entry.features,
                          action: entry.action,
                          actionAfter: entry.actionAfter)
            }
            if !entry.improvements.isEmpty {
                noteGroup(heading: L("whatsnew.section.improvements"), lines: entry.improvements)
            }
            if !entry.fixes.isEmpty {
                noteGroup(heading: L("whatsnew.section.fixes"), lines: entry.fixes)
            }
            if !entry.others.isEmpty {
                noteGroup(heading: L("whatsnew.section.others"), lines: entry.others)
            }

            // Only when it has no line to hang under (see `noteGroup`).
            if let action = entry.action, entry.actionAfter == nil {
                actionBlock(action)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The setting the headline is about, as a switch under the blurb.
    private func blurbSwitchRow(_ kind: WhatsNewService.Entry.BlurbSwitch) -> some View {
        HStack(spacing: 10) {
            Text(L("general.menuBarIcon.toggle"))
                .font(.sf(Tokens.TypeSize.label, weight: .medium))
                .foregroundStyle(Tokens.text2)
            Spacer(minLength: 0)
            switch kind {
            case .menuBarIcon:
                Toggle("", isOn: Binding(
                    get: { menuBarIconShown },
                    set: { on in
                        Haptics.levelChange()
                        menuBarIconShown = on
                        MenuBarIconVisibility.current = on ? .shown : .hidden
                        NotificationCenter.default.post(name: .menuBarIconVisibilityChanged, object: nil)
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Tokens.switchTint)
            }
        }
        .padding(.top, 2)
    }

    /// A release's call to action, under its notes: the switch the release is
    /// about, one click from the line that announces it. Reading "force click
    /// selected text" and then having to go find the pressure setting is the
    /// scavenger hunt this exists to skip.
    private func actionButton(_ action: WhatsNewService.Entry.Action) -> some View {
        Button {
            switch action {
            case .forceClickPressure:
                model.settingsSection = InlineSettingsView.Section.appearance.rawValue
                model.openSettings()
            case .audit:
                SettingsNewMarks.auditSeen = true
                model.settingsSection = InlineSettingsView.Section.privacy.rawValue
                model.openSettings()
            case .signal:
                model.settingsSection = InlineSettingsView.Section.channels.rawValue
                model.openSettings()
                if SignalBridge.shared.state == .off {
                    Task { await SignalBridge.shared.beginSetup() }
                }
            }
        } label: {
            Text(action.title)
                .font(.sf(Tokens.TypeSize.label, weight: .medium))
                .foregroundStyle(Tokens.text1)
                .padding(.horizontal, 14)
                .frame(height: 28)
        }
        .buttonStyle(WhatsNewActionStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shouldShowAction(_ action: WhatsNewService.Entry.Action) -> Bool {
        switch action {
        case .forceClickPressure:
            !model.forceClickPressure.isEnabled
        case .audit, .signal:
            true
        }
    }

    /// Keep the release's direct action and its visual hand-off together. The same
    /// Trackpad crop appears in the conflict dialog; seeing it here makes the
    /// destination recognizable before System Settings opens.
    private func actionBlock(_ action: WhatsNewService.Entry.Action) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if shouldShowAction(action) {
                actionButton(action)
            }

            switch action {
            case .forceClickPressure:
                Text(L("whatsnew.forceClick.caption"))
                    .font(.sf(Tokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(Tokens.text2)

                Image("TrackpadLookupHint")
                    .resizable()
                    .aspectRatio(1400 / 692, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle.window)
                    .overlay(
                        RoundedRectangle.window
                            .strokeBorder(Tokens.hairline, lineWidth: 0.75)
                    )
                    .accessibilityHidden(true)
            case .audit, .signal:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A titled sub-section — a small caps heading ("FEATURES" / "FIXES") over its
    /// own bullet list.
    private func noteGroup(
        heading: String,
        lines: [String],
        action: WhatsNewService.Entry.Action? = nil,
        actionAfter: Int? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading)
                .captionLabel()

            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                let emphasized = action != nil && actionAfter == index
                bulletLine(line, emphasized: emphasized)
                // The button belongs to the line that announces it, not to the
                // bottom of the release — a switch named in a bullet should be
                // reachable from that bullet.
                if let action, actionAfter == index {
                    actionBlock(action)
                        .padding(.leading, 13)   // onto the bullet's text column
                        .padding(.top, 2)
                }
            }
        }
    }

    /// One release-note bullet: a small leading dot and the line, wrapping freely.
    private func bulletLine(_ text: String, emphasized: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(Tokens.text4)
                .overlay {
                    if emphasized {
                        Circle()
                            .fill(
                                AngularGradient(
                                    colors: [.pink, .orange, .yellow, .green, .cyan, .blue, .purple, .pink],
                                    center: .center
                                )
                            )
                            .shadow(color: .cyan.opacity(0.28), radius: 4)
                    }
                }
                .frame(width: emphasized ? 5 : 3, height: emphasized ? 5 : 3)
                .padding(.top, emphasized ? 6 : 7)   // nudge the dot onto the first line's x-height
            Text(text)
                .font(.sf(Tokens.TypeSize.label, weight: emphasized ? .medium : .regular))
                .lineSpacing(4)     // let wrapped lines breathe
                .foregroundStyle(emphasized ? Tokens.text1 : Tokens.text2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Empty fallback

    /// No bundled notes (not expected) — a quiet line plus a link to the canonical
    /// releases page, so the panel still hands the user somewhere to go.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("whatsnew.empty"))
                .font(.sf(Tokens.TypeSize.label))
                .foregroundStyle(Tokens.text3)
                .fixedSize(horizontal: false, vertical: true)

            Button(L("whatsnew.viewReleases")) {
                LinkGate.shared.open(UpdaterService.releaseNotesPage)
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()
            .font(.sf(Tokens.TypeSize.meta, weight: .medium))
            .foregroundStyle(Tokens.text2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.vertical, 16)
    }

    // MARK: - Rail row

    /// One release in the rail, drawn as a `RailTick` with no number. The
    /// version shows as a tooltip.
    private struct VersionItem: View {
        var version: String
        var selected: Bool
        var hoverDistance: Int?
        var onHover: (Bool) -> Void
        var action: () -> Void

        var body: some View {
            RailTick(selected: selected, hoverDistance: hoverDistance, alignment: .leading,
                     onHover: onHover, action: action)
                .notchTooltip(version)
                .accessibilityLabel(version)
        }
    }
}

/// A short horizontal tick in a navigation rail: one per entry, the selected one
/// in full white, the rest dim. While the pointer is over a tick, that tick is
/// the longest and its neighbours lengthen by how close they are
/// (`hoverDistance`). Used by the What's New version rail and the loop round
/// column.
struct RailTick: View {
    static let rowHeight: CGFloat = 12
    static let hitWidth: CGFloat = 24
    var selected: Bool
    /// Rows between this tick and the hovered one; nil when no tick is hovered.
    var hoverDistance: Int?
    var alignment: Alignment = .leading
    var onHover: (Bool) -> Void
    var action: () -> Void

    private static let hoverWidths: [CGFloat] = [20, 14, 10, 7]

    private var width: CGFloat {
        guard let d = hoverDistance else { return 5 }
        return d < Self.hoverWidths.count ? Self.hoverWidths[d] : 5
    }

    var body: some View {
        Button(action: action) {
            Capsule(style: .continuous)
                .fill(selected || hoverDistance == 0 ? Tokens.text1 : Tokens.text4)
                .frame(width: width, height: 1.5)
                .frame(width: Self.hitWidth, height: Self.rowHeight, alignment: alignment)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover(perform: onHover)
        .animation(.easeOut(duration: 0.14), value: hoverDistance)
        .animation(.easeOut(duration: 0.2), value: selected)
    }
}

/// The running build's release, marked beside its version in the notes column:
/// caps inside a hairline outline at the panel's small-tag radius.
private struct CurrentBadge: View {
    var body: some View {
        Text(L("whatsnew.currentBadge"))
            .font(.sf(Tokens.TypeSize.badge, weight: .semibold))
            .tracking(0.5)
            .lineLimit(1)
            .foregroundStyle(Tokens.text2)
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .overlay(
                RoundedRectangle.inset
                    .strokeBorder(Tokens.hairline, lineWidth: 0.5)
            )
    }
}

/// Where each release's notes currently sit inside the notes viewport, keyed by
/// version — the reading position the rail follows.
private struct SectionOffsetsKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}


/// The release-note call-to-action button: the island's own glass capsule, at the
/// size the notes column reads at. Nothing but the label inside — a glyph on it
/// would be a second thing to look at in a column that is otherwise pure text.
private struct WhatsNewActionStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule(style: .continuous)
        configuration.label
            .exemptsDoubleClickPin(pressed: configuration.isPressed)
            // Painted translucent capsule rather than `.glassCapsule`
            // (`.glassEffect`): lives inside a `.scrollEdgeFade`-masked ScrollView
            // over the panel's own Liquid Glass.
            .background(
                shape.fill(Tokens.ink.opacity(hovering ? 0.14 : 0.08))
                    .overlay(shape.strokeBorder(Tokens.ink.opacity(hovering ? 0.24 : 0.14), lineWidth: 0.5))
            )
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? Tokens.chipPressScale : 1)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
            .animation(Tokens.chipPressSpring, value: configuration.isPressed)
    }
}
