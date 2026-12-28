import AppKit
import SwiftUI

/// The one type + color system the whole notch references — a direct port of the
/// prototype's tokens (native San Francisco + a 4-level label scale that mirrors
/// macOS dark-mode label opacities). Nothing in the UI uses ad-hoc rgba values.
enum Tokens {
    /// Base "ink" for all text — a clean near-white. The idle prompt and labels
    /// live in the *upper, dark* part of the panel, so the scale is kept bright:
    /// opacity-on-dark below ~0.7 turns to muddy gray. Every level derives from this one ink so the text reads as one
    /// family, but no level drops so far that it greys out against the glass.
    /// In light mode a dark grey instead of pure black, which read too hard on
    /// the white glass.
    static let ink = adaptive(dark: .white, light: NSColor(white: 0.16, alpha: 1))

    /// A color that resolves against the view's appearance. Every notch panel
    /// is pinned to dark Aqua, so there it is always the `dark` value; only the
    /// standalone windows (Settings, History) follow the system into light.
    static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: adaptiveNS(dark: dark, light: light))
    }

    /// `adaptive` as an `NSColor`, for drawing outside SwiftUI.
    static func adaptiveNS(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? light : dark
        }
    }

    // Label scale — one ink, four levels (label / secondary / tertiary /
    // quaternary). Tuned brighter than stock macOS because our surface goes from
    // near-black at top to translucent glass at the bottom, and text must stay
    // crisp across both — a flat dim gray reads as broken on this material.
    static let text1 = ink.opacity(0.96)   // primary content (answers)
    static let text2 = ink.opacity(0.74)   // secondary (question echo)
    // The two dim levels are darker in light mode: the same opacities read
    // 3.4:1 and 2.3:1 on a white card, against 4.5:1 and 3:1 here.
    static let text3 = adaptive(dark: .white.withAlphaComponent(0.55),   // labels (RECENT / Recent)
                                light: NSColor(white: 0.16, alpha: 0.67))
    static let text4 = adaptive(dark: .white.withAlphaComponent(0.40),   // meta (timestamps)
                                light: NSColor(white: 0.16, alpha: 0.51))
    static let hairline = ink.opacity(0.12)
    /// The edge of bubbles and cards in the light Notchi window.
    static let windowRim = ink.opacity(0.09)
    /// The tint of an on switch: light ink on dark glass; the system accent in
    /// a light window, where a dark ink switch reads as a black slab.
    static let switchTint = adaptive(dark: .white.withAlphaComponent(0.74),
                                     light: .controlAccentColor)

    /// A fill that is white in both appearances, each at its own opacity.
    static func lightWhite(dark: CGFloat, light: CGFloat) -> Color {
        adaptive(dark: .white.withAlphaComponent(dark), light: .white.withAlphaComponent(light))
    }

    /// The floor of a block set inside content: code, tables, media, notices.
    /// Always drawn with a hairline rim, which is its edge in light mode.
    static let wellFill = lightWhite(dark: 0.05, light: 0.70)

    // MARK: Recessed surface
    //
    // The flat chip surface worn by controls that sit INSIDE a panel rather than
    // floating on it — the settings menus, the onboarding connect cards, the
    // "set up a model" card, the follow-up composer box. (Controls that float ON
    // the glass — the round icon chips, the filter pills, the send button — wear
    // `glassCapsule` instead; that's a different, translucent species.)
    //
    // Two states, one recipe: a faint white floor with a hairline rim at rest,
    // both lifting together when the control is hovered/focused. Route new
    // recessed controls through `recessedSurface` rather than hand-picking a pair.
    // In light mode the floor is white, like the popup buttons and the selected
    // sidebar row: ink at these opacities reads as grey on a light panel.
    static let recessFill    = lightWhite(dark: 0.06, light: 0.80)
    static let recessFillLit = lightWhite(dark: 0.10, light: 1)
    static let recessRim     = ink.opacity(0.12)
    static let recessRimLit  = ink.opacity(0.22)

    /// The same surface one step louder, for the *primary* action of a screen —
    /// the onboarding's Next/Ask, Settings' "Connect OpenRouter". One rung above
    /// the recessed rest so the eye lands on it first; it still answers a hover.
    static let prominentFill    = lightWhite(dark: 0.12, light: 1)
    static let prominentFillLit = lightWhite(dark: 0.18, light: 1)
    static let prominentRim     = ink.opacity(0.22)
    static let prominentRimLit  = ink.opacity(0.32)

    /// The one duration every *chip's* hover brighten runs at — buttons, pills,
    /// glass capsules, the ⓘ marks. Long enough to read as a fade rather than a
    /// flick, short enough to feel immediate.
    static let hoverFade: TimeInterval = 0.18
    /// The faster twin, for *list rows* — Recent, the archive, the settings
    /// sidebar, the model pickers. A cursor sweeping a list crosses several rows a
    /// second, so the wash has to keep up; at chip speed it smears behind the
    /// pointer.
    static let rowFade: TimeInterval = 0.12
    /// Cards fanning out of — or gathering back into — a stack, the way a
    /// Notification Center group opens. Springy enough that the pile reads as
    /// physical, damped enough that it never wobbles.
    static let stackSpring = Animation.spring(response: 0.34, dampingFraction: 0.86)

    // Press feedback has three forms, and a new control takes one of them:
    // glass capsules and circles squash to `chipPressScale` on `chipPressSpring`;
    // rows, plates and image cards squash to `platePressScale` on
    // `platePressSpring`; a text action with no shape of its own (Save, Test,
    // Change) only changes ink and does not deform.
    /// Glass chips squash to this on press.
    static let chipPressScale: CGFloat = 0.92
    static let chipPressSpring = Animation.spring(response: 0.25, dampingFraction: 0.6)
    /// Rows, plates, and recessed CTAs squash to this on press.
    static let platePressScale: CGFloat = 0.97
    static let platePressSpring = Animation.spring(response: 0.22, dampingFraction: 0.72)

    // MARK: Radius
    //
    // Five chrome radii. The resting notch (`notchRestRadius`, 9) is hardware
    // and stays off this ladder. Decorative ticks (≤3) stay off it too.
    enum Radius {
        /// Code blocks, inner wells, tiny chips.
        static let inset: CGFloat = 8
        /// In-panel fields, list rows, stats cards.
        static let control: CGFloat = 10
        /// Detached-window cards, archive rows, tooltips, image tiles.
        static let window: CGFloat = 12
        /// Floating menus and in-pane cards of the same family.
        static let menu: CGFloat = 18
        /// Modal glass slabs: confirmations, pickers, overlays.
        static let modal: CGFloat = 28
        /// Island and detached-window shells.
        static let shell: CGFloat = 30
    }

    // MARK: Control
    //
    // Four diameters for round buttons, and the composer box's resting height.
    // 18 / 21 / 24 / 27 / 39 were drift.
    enum Control {
        /// In-row chips: reset, close, a back chip inside a card.
        static let inline: CGFloat = 22
        /// Header back, jump-to-latest, the compact Send/Stop.
        static let header: CGFloat = 26
        /// The standard glass chip: Send/Stop, the idle cluster, image chips.
        static let chip: CGFloat = 30
        /// The bottom rail: ⋯, collapse, ⌘, the composer box and the action rows
        /// that stand in for it.
        static let rail: CGFloat = 34
        /// The composer's one-line slot inside its 6pt top and bottom padding.
        static let composerSlot: CGFloat = rail - 12
    }

    // MARK: Type
    //
    // Eight sizes. Half-point neighbors (11.5 / 12, 14 / 14.5 / 15) were drift.
    enum TypeSize {
        static let badge: CGFloat = 8
        static let caption: CGFloat = 10
        static let meta: CGFloat = 11
        static let label: CGFloat = 12.5
        static let form: CGFloat = 13
        static let reading: CGFloat = 14.5
        static let prompt: CGFloat = 16.5
        static let figure: CGFloat = 26

        /// The next size down the scale — what an answer card sets its text in,
        /// one step under the surface's reading size.
        static func stepDown(_ size: CGFloat) -> CGFloat {
            [meta, label, form, reading, prompt].last { $0 < size } ?? size
        }
    }

    // MARK: Scroll fade
    //
    // One shared taper scale for every scrolling viewport (`NotchScrollView`).
    // Keeps horizontal rails, vertical drawers, and deep threads speaking the
    // exact same edge-dissolve language instead of per-view magic numbers.
    enum ScrollFade {
        /// Horizontal rails (Pages cards, shortcut chips, tables).
        static let horizontal: CGFloat = 24
        /// Standard vertical lists, side drawers, pickers, and popovers.
        static let vertical: CGFloat = 28
        /// Deep vertical threads and full-height panels.
        static let deep: CGFloat = 64
    }

    // Danger accent — used sparingly for genuine errors and destructive actions
    // (update failure, a destructive menu item). Success/confirmation states stay
    // neutral ink instead: no coloured dots, no green pills.
    static let danger  = Color(red: 1.00, green: 0.42, blue: 0.42)

    // Connect accent — the one positive-action tint, used on the onboarding
    // "Connect OpenRouter" CTA. A soft, low-saturation blue that reads as the
    // primary path without shouting against the dark glass.
    // Follows Settings → Customize → Theme, as do `askTint` / `askInk`.
    static var accent: Color { AppearanceStore.shared.palette.accent }
    // Price teal — every mark about what a Notchi model costs: FREE and % OFF
    // tags, the picker row's discount, the detail card's sale banner.
    static let sale    = Color(red: 0.42, green: 0.80, blue: 0.76)
    // Retirement amber — marks models with a scheduled sunset date.
    static let retire  = Color(red: 0.96, green: 0.72, blue: 0.36)
    // Success — the brief checkmark when a connection lands. Muted to match the
    // glass; shown only for the ~0.6s confirmation beat, never as a standing pill.
    static let success = Color(red: 0.40, green: 0.82, blue: 0.55)

    /// Prepaid credit below this offers a top-up. The dollars themselves stay ink.
    static let lowBalanceUSD: Double = 0.1

    // MARK: Source / intent palette
    //
    // The ONE table every surface reads for "which kind of thing is this" — the
    // Ask/Note/Remind/Agent destination pill, the Recent filter chips, the
    // capture jump pills, the archive window's chips and bubbles. Each kind has
    // TWO faces: a saturated `…Tint` body for the low-opacity glass WASHES (where
    // saturation survives dilution), and the same hue lifted toward white as
    // `…Ink` for TEXT and glows — a fully saturated colour used as ink sinks into
    // the dark glass (blue especially reads as a murky shadow), while these
    // luminous pastels read as coloured *light*.
    //
    // Read through `NotchModel.HistoryItem.Source.tint` / `NotchModel.Panel`'s
    // `intentTint` / `intentInk` rather than reaching for the raw values — those
    // are the mappings, this is the palette. Never hand-roll a fourth copy.
    static var askTint: Color { AppearanceStore.shared.palette.tint }
    static var askInk: Color { AppearanceStore.shared.palette.ink }
    static let noteTint     = Color.yellow
    static let noteInk      = Color(red: 1.00, green: 0.89, blue: 0.58)
    static let reminderTint = Color.orange
    static let reminderInk  = Color(red: 1.00, green: 0.78, blue: 0.56)
    // Capture — the merged Note/Remind destination. Note and Remind keep their
    // own faces where a single leaf is named (the Recent chips, the leaf word
    // trailing the caret); the *mode* itself sits exactly between them, an amber
    // halfway along yellow→orange, so the destination pill doesn't advertise
    // itself as Note when Enter might file a reminder.
    static let captureTint  = Color(red: 1.00, green: 0.71, blue: 0.02)
    static let captureInk   = Color(red: 1.00, green: 0.84, blue: 0.57)
    static let agentTint    = Color(red: 0.40, green: 0.36, blue: 0.62)
    static let agentInk     = Color(red: 0.64, green: 0.62, blue: 0.76)

    // MARK: Prism
    //
    // The light caught in a rim, in the order it runs around it: silver, no
    // hue — bright and dim greys alternating, so the sweep reads as metal
    // catching light. The list closes on its first value so an angular sweep
    // of it has no seam.
    //
    // Two surfaces read this — the confirmation slab's edge glow and the
    // first-party aura (`BrandAura`). Both are the same idea, light caught in a
    // rim; keeping one list is what stops them drifting into two palettes.
    static let prismHues: [Color] = [
        Color(white: 0.95),
        Color(white: 0.30),
        Color(white: 1.00),
        Color(white: 0.22),
        Color(white: 0.95),
    ]

    /// Placeholder text for the prompt — a soft, faint hint, clearly LIGHTER than
    /// real typed text so it reads as a transient suggestion rather than content.
    /// Kept low on the scale so "Ask anything" whispers instead of shouting.
    static let placeholder = ink.opacity(0.38)

    // Resting notch dimensions — matched to the real MacBook hardware notch
    // (≈185pt wide × 32pt tall, ~9pt bottom corner radius) so the resting form
    // sits exactly over the bezel cutout rather than looking like a fat pill.
    static let notchWidth: CGFloat = 192
    static let notchTopHeight: CGFloat = 32        // constant black "hardware" zone
    /// The island's bottom corner radius while it's the notch — resting and under
    /// the click level's hover peek. Pinned by the hardware: the resting island's
    /// corners are drawn a point below the cutout, so they have to trace it
    /// exactly. The expanded panel keeps its own, much rounder corner
    /// (`NotchIsland.bottomRadius`).
    static let notchRestRadius: CGFloat = 9
    /// Radius of the expanded island's concave top shoulders — the flare that
    /// melts the form into the menu bar the way the physical cutout's own
    /// corners do, instead of ending in a vertical cut. Kept small and hardware-
    /// sized: a wide sweep here reads as a bite taken out of the panel, not as
    /// the bezel transition it's imitating.
    static let notchShoulderFlare: CGFloat = 7

    // Open widths per state — the island grows wider as content gets richer.
    static let openWidthIdle: CGFloat = 540
    static let openWidthLoad: CGFloat = 560
    static let openWidthResult: CGFloat = 600
    static let openWidthSettings: CGFloat = openWidthResult   // inline settings form, as wide as a chat thread
    static let openWidthWhatsNew: CGFloat = 600   // release-notes reading column
}

/// Dusty rose chip when a Notchi Balance is empty. Same face on the model
/// card and the settings wallet: fill and hairline at one muted hue, never
/// danger ink.
struct LowBalanceTag: View {
    static let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
    private static let smoke = Color(red: 0.86, green: 0.62, blue: 0.62)

    private static var label: String { L("model.detail.nono.empty") }

    var body: some View {
        Text(Self.label)
            .font(.sf(Tokens.TypeSize.badge, weight: .semibold))
            .foregroundStyle(Self.smoke.opacity(0.78))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Self.smoke.opacity(0.10), in: Self.shape)
            .overlay(Self.shape.strokeBorder(Self.smoke.opacity(0.22), lineWidth: 0.6))
    }

    /// The chip's width, for a card sized by arithmetic (the recents menu).
    static var width: CGFloat {
        let font = NSFont.systemFont(ofSize: Tokens.TypeSize.badge, weight: .semibold)
        let text = NSAttributedString(string: label,
                                      attributes: [.font: font])
        return ceil(text.size().width) + 10
    }

    /// The chip as an image, for a native `NSMenu` row, which draws images and
    /// not views — rendered from this view, as `VendorLogo.menuImage` does. Not
    /// a template: the rose is the point.
    @MainActor static let menuImage: NSImage? = render(LowBalanceTag())

    @MainActor private static func render(_ tag: LowBalanceTag) -> NSImage? {
        let renderer = ImageRenderer(content: tag)
        renderer.scale = 3
        guard let cg = renderer.cgImage else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 3,
                                                 height: CGFloat(cg.height) / 3))
    }
}

/// A $0 rate in the Notchi pricing table. `LowBalanceTag`'s face in a muted
/// teal.
struct FreeTag: View {
    var body: some View {
        PriceTag(text: L("nono.pricing.free"))
    }
}

/// An entry sold below the upstream host's list price in the Notchi pricing
/// table: "50% OFF", or "FREE" at $0. `FreeTag`'s face.
struct DiscountTag: View {
    let text: String

    var body: some View {
        PriceTag(text: text)
    }
}

/// The face `FreeTag` and `DiscountTag` share.
private struct PriceTag: View {
    let text: String
    private static let teal = Tokens.sale

    var body: some View {
        Text(text)
            .font(.sf(Tokens.TypeSize.badge, weight: .semibold))
            .foregroundStyle(Self.teal.opacity(0.85))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Self.teal.opacity(0.10), in: LowBalanceTag.shape)
            .overlay(LowBalanceTag.shape.strokeBorder(Self.teal.opacity(0.26), lineWidth: 0.6))
    }
}

/// The Add credit button's face. Settings' wallet card and the model detail
/// card draw this one view, both `compact`, one size down. Settings adds the
/// top-up icon before the title.
struct AddCreditButtonFace: View {
    let title: String
    let lit: Bool
    var compact = false
    var icon = false
    var height: CGFloat? = nil

    var body: some View {
        HStack(spacing: 5) {
            if icon {
                PhosphorIcon(mark: PhosphorIcons.circleDollarSign, size: compact ? 12 : 13)
            }
            if !title.isEmpty {
                Text(title)
                    .font(.sf(compact ? Tokens.TypeSize.label : Tokens.TypeSize.form, weight: .medium))
            }
        }
        .foregroundStyle(Tokens.text1)
        .fixedSize()
        .padding(.horizontal, compact ? 12 : 14)
        .frame(height: height ?? (compact ? 26 : 30))
        .prominentSurface(in: Capsule(style: .continuous), lit: lit)
        .contentShape(Capsule(style: .continuous))
    }
}

/// Features on by default with no row in Settings: the user turns them off or
/// back on by asking in chat (`NotchModel`'s settings tool). Keys are new, so
/// every install starts on, including one that had the old switches off.
enum ChatSwitch {
    static var emojiReactions: Bool {
        get { read("chatSwitch.emojiReactions") }
        set { UserDefaults.standard.set(newValue, forKey: "chatSwitch.emojiReactions") }
    }
    static var linkCheck: Bool {
        get { read("chatSwitch.linkCheck") }
        set { UserDefaults.standard.set(newValue, forKey: "chatSwitch.linkCheck") }
    }
    static var runCommands: Bool {
        get { read("chatSwitch.runCommands") }
        set { UserDefaults.standard.set(newValue, forKey: "chatSwitch.runCommands") }
    }

    private static func read(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}

/// Experiments that must never leak into a release build. Each flag is false by
/// default and can only be enabled from a Debug executable, so an ordinary local
/// reinstall and every shipped build keep the established UI unchanged.
enum DebugFeatureFlags {
    static let historySplitView: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "NotchiHistorySplitView")
        #else
        false
        #endif
    }()

    /// The `cloud_machine` tool and its row in Settings → Chat.
    static let cloudMachine: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "NotchiCloudMachine")
        #else
        false
        #endif
    }()
}

/// The panel's **recessed** control surface: a faint white floor plus a hairline
/// rim, both lifting together when `lit` (hovered, focused, or open). The flat
/// counterpart to `glassCapsule` — that one is for chips floating ON the glass,
/// this one for controls sunk INTO a panel. See `Tokens.recessFill` for why the
/// numbers live in one place.
struct RecessedSurface<S: InsettableShape>: ViewModifier {
    var shape: S
    var lit: Bool
    /// The louder rung, for a screen's primary action. Same recipe, brighter pair.
    var prominent: Bool = false

    func body(content: Content) -> some View {
        let explicitRadius: Double? = (shape as? RoundedRectangle).map { Double($0.cornerSize.width) }
        content
            .background {
                LiquidGlassButtonGroup(orientation: .horizontal, hovered: lit, cornerRadius: explicitRadius) {
                    Color.clear
                }
                .allowsHitTesting(false)
            }
    }
}

extension View {
    /// Wear the shared recessed-control surface (see `RecessedSurface`). Pass the
    /// control's own shape so the floor, the rim and the hit area agree.
    func recessedSurface<S: InsettableShape>(in shape: S, lit: Bool) -> some View {
        modifier(RecessedSurface(shape: shape, lit: lit))
    }

    /// The prominent rung of the same surface — a screen's ONE primary action.
    func prominentSurface<S: InsettableShape>(in shape: S, lit: Bool) -> some View {
        modifier(RecessedSurface(shape: shape, lit: lit, prominent: true))
    }

    /// Wear the first-party aura (see `BrandAura`) when `active`. Off, it costs
    /// nothing — no layer, no animation.
    func brandAura<S: InsettableShape>(in shape: S, active: Bool = true,
                                       lineWidth: CGFloat = 1) -> some View {
        overlay {
            if active { BrandAura(shape: shape, lineWidth: lineWidth) }
        }
    }
}

/// The mark of a **first-party** surface: prism light caught in the rim. Worn
/// only by nono — the one backend Notchi hosts itself — so that in a list of a
/// dozen third-party vendors, ours is the one that is visibly lit.
///
/// This is the confirmation slab's edge glow (see `ConfirmationDialogGlass`) at
/// control scale, and nothing more: the same `Tokens.prismHues` sweep, stroked
/// into the shape's own border in two passes and added with `plusLighter` so it
/// brightens the surface instead of painting a coloured line on it. The blur
/// radii scale off `lineWidth` so a 30pt capsule and a 22pt-radius card each get
/// a rim proportional to themselves.
///
/// It does not move: a rotating sweep reads as a stripe travelling across the
/// panel rather than as light in an edge.
struct BrandAura<S: InsettableShape>: View {
    var shape: S
    var lineWidth: CGFloat = 1
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let sweep = AngularGradient(colors: Tokens.prismHues,
                                    center: .center, angle: .degrees(-45))
        ZStack {
            // The hairline itself, softened just enough to lose its drawn edge.
            shape.strokeBorder(sweep, lineWidth: lineWidth)
                .blur(radius: lineWidth * 1.2)
            // A wider, fainter pass that bleeds inward — the part that reads as
            // glow rather than as border.
            shape.strokeBorder(sweep, lineWidth: lineWidth * 7)
                .blur(radius: lineWidth * 7)
                .opacity(0.5)
        }
        // Clipped to the shape, so the glow lives INSIDE the surface. A blurred
        // stroke otherwise spreads past the border, and what escapes gets cut by
        // the view's rectangular bounds — which are tangent to the straight edges
        // but stand well clear of the corners. The result was a halo that
        // vanished along the sides and squared off at every corner.
        .clipShape(shape)
        .blendMode(.plusLighter)
        // Spread wide and kept faint, so the silver reads as light in the
        // glass rather than as a second border. Off in a light window: the
        // silver drawn on a light surface shows as gray smudges.
        .opacity(colorScheme == .light ? 0 : 0.6)
        .allowsHitTesting(false)
    }
}

/// Trackpad haptics — the native macOS confirmation channel (the same taps
/// Finder gives on snap-align and QuickTime on trim boundaries). Fired only on
/// *user-initiated* moments, per the HIG: the island snapping open under the
/// cursor, a drop landing, a copy confirmed, a switch flipped. Passive motion
/// (auto-collapse on leave, streaming) stays silent. No-ops on Macs without a
/// Force Touch trackpad.
enum Haptics {
    /// Something snapped into place: the island opening, a folder drop landing.
    static func alignment() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
    /// A control changed level: a settings switch flipped.
    static func levelChange() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
    /// A quiet confirmation for actions with no visible result (copy).
    static func confirm() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}

extension View {
    /// The panel's ONE caption register: the title over a full-panel module
    /// (Settings / What's New) and the section headings inside one (Features /
    /// Fixes, the model picker's provider groups). Caption size, semibold, in
    /// the case it is written in — never forced to capitals. Quiet enough to label without competing with
    /// the content it sits over.
    ///
    /// `color` exists for the one caller whose captions are also a CONTROL — the
    /// template picker's category tabs, where the selected group has to read as
    /// selected. It is the register's ink that varies there, never its size,
    /// weight, tracking, or case; anything wanting a different shape of caption
    /// wants a different register, not an argument here.
    func captionLabel(color: Color = Tokens.text4) -> some View {
        font(.sf(Tokens.TypeSize.caption, weight: .semibold))
            .foregroundStyle(color)
    }
}

/// A factor on every `sfFont` size below it. The floating card sets it, so
/// its text runs a little smaller than the island's.
private struct TextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    var textScale: CGFloat {
        get { self[TextScaleKey.self] }
        set { self[TextScaleKey.self] = newValue }
    }
}

private struct ScaledSF: ViewModifier {
    @Environment(\.textScale) private var scale
    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.sf(size * scale, weight: weight))
    }
}

extension View {
    /// `.font(.sf(size, weight:))`, scaled by the environment's `textScale`.
    func sfFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(ScaledSF(size: size, weight: weight))
    }
}

extension Font {
    /// Native SF Text with optical sizing handled by the system. SwiftUI's
    /// `.system` already maps to San Francisco, so we just size/weight it.
    static func sf(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    /// The brand wordmark voice — Prompt (Medium / 500), bundled and registered
    /// via `ATSApplicationFontsPath` so it matches the "Notch" wordmark on the
    /// landing page (its `--brand` family). Used only for the name of the thing.
    static func brand(_ size: CGFloat) -> Font {
        .custom("Prompt-Medium", fixedSize: size)
    }
}

extension RoundedRectangle {
    static var inset: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.inset, style: .continuous)
    }
    static var control: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
    }
    static var window: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.window, style: .continuous)
    }
    static var menu: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.menu, style: .continuous)
    }
    static var modal: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.modal, style: .continuous)
    }
    static var shell: RoundedRectangle {
        RoundedRectangle(cornerRadius: Tokens.Radius.shell, style: .continuous)
    }
}

/// Geometry shared with the SwiftUI tree via the environment so views know how
/// wide the transparent canvas is and can center the notch within it.
///
/// Each panel (one per screen — see `AppDelegate`) injects its own copy, which is
/// how the same `ContentView` renders a hardware-notch-hugging island on the
/// built-in display and a menu-bar-height "virtual notch" on external ones.
struct NotchMetrics {
    var canvasWidth: CGFloat
    /// Stable identifier of the display this canvas sits on (`CGDirectDisplayID`).
    /// `nil` only in previews / the environment default; live panels always set it.
    var displayID: CGDirectDisplayID? = nil
    /// Height of the resting black zone: the hardware notch height on the built-in
    /// screen, the menu-bar height on external (notch-less) screens — so the
    /// virtual notch nests inside the menu bar instead of poking below it.
    var restHeight: CGFloat = Tokens.notchTopHeight
    /// Whether this screen has a real camera housing. Drives the camera dot —
    /// drawing a fake lens on an external monitor reads as a mistake.
    var hasHardwareNotch: Bool = true
    /// Width of the REAL cutout on this screen, measured from the gap between the
    /// menu bar's two auxiliary areas (185pt on a 14"); nil where there is none.
    var hardwareNotchWidth: CGFloat? = nil
    /// The panel is a free-floating card in the screen's top-right corner rather
    /// than an island hanging from the top edge: the Dynamic Island screen, where
    /// the system owns the top centre. All four corners round, there is no black
    /// camera zone (`restHeight` is 0), and the card is pinned to the canvas's
    /// trailing edge so its right margin holds at every open width.
    var floating: Bool = false
    /// The capsule style on a notch-less screen (`NotchlessStyle.capsule`):
    /// the resting capsule's height and its gap below the screen's top edge.
    static let capsuleWidth: CGFloat = 52
    static let capsuleHeight: CGFloat = 12
    static let capsuleGap: CGFloat = 6
    /// The capsule's hover zone is wider than the capsule, so it stays easy
    /// to reach.
    static let capsuleHoverWidth: CGFloat = 120
    /// The floating card's distance from the screen's right edge. Its canvas
    /// reaches that edge, so the card can fly in from it.
    static let floatingInset: CGFloat = 16
    /// How far every floating card flies, so all of them move at one speed: the
    /// widest card but Settings, plus its inset.
    static let floatingTravel: CGFloat = Tokens.openWidthResult * floatingWidthScale + floatingInset
    /// The floating card draws narrower than the island.
    static let floatingWidthScale: CGFloat = 0.7
    /// The floating card's idle prompt width.
    static let floatingIdleWidth: CGFloat = Tokens.openWidthIdle * 0.6
    /// The floating card's thread page width.
    static let floatingWidth: CGFloat = Tokens.openWidthResult * floatingWidthScale
    /// The floating card's text runs this much of the island's size.
    static let floatingTextScale: CGFloat = 0.94
    /// The menu bar chat's column (`MenuBarChat`): its messages and its
    /// composer share this width.
    static let chatWidth: CGFloat = 380
    /// The panel's canvas height. The menu bar chat must fit inside it.
    static let canvasHeight: CGFloat = 640
    /// The menu bar chat's gap below the menu bar.
    static let chatTopGap: CGFloat = 6
    /// The result page's width on this screen.
    var resultWidth: CGFloat { floating ? Self.floatingWidth : Tokens.openWidthResult }
    var widthScale: CGFloat { floating ? Self.floatingWidthScale : 1 }

    /// The width the RESTING island draws at — the measured cutout wherever there
    /// is one, the drawing constant only on notch-less screens (there the island
    /// *is* the notch, so the constant defines it).
    ///
    /// Not `Tokens.notchWidth` (192): that overhangs the real 185pt cutout, and
    /// the island's straight side edges then paint over the hardware's curved
    /// shoulders. At the cutout's exact width the resting island sits entirely
    /// *inside* it and the rounded transition survives.
    var restWidth: CGFloat { hardwareNotchWidth ?? Tokens.notchWidth }
}

private struct NotchMetricsKey: EnvironmentKey {
    static let defaultValue = NotchMetrics(canvasWidth: 760)
}

extension EnvironmentValues {
    var notchMetrics: NotchMetrics {
        get { self[NotchMetricsKey.self] }
        set { self[NotchMetricsKey.self] = newValue }
    }
}

/// How far below a thread ScrollView's viewport top a *sticky* affordance must
/// park to stay legible. A code block's copy button rides the visible top edge of
/// its island (see `CodeBlockView`), and every thread scroller tops out in a
/// dissolve band — a floating header in the panel's clipped layout, a fade/blur
/// runway in a detached window. Parking at the bare viewport top would slide the
/// button under that band. Each host sets its own reach; 0 is right for content
/// that doesn't scroll.
private struct StickyScrollTopInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var stickyScrollTopInset: CGFloat {
        get { self[StickyScrollTopInsetKey.self] }
        set { self[StickyScrollTopInsetKey.self] = newValue }
    }
}

// MARK: - Scroll edge fade

/// The one soft-fade treatment every scrolling region in the panel shares, so
/// overflowing content dissolves into the glass instead of ending on a hard
/// horizontal cut. Applied as a luminance mask: a long, gentle taper at the top
/// and/or bottom edge, sized in *points* (so the dissolve looks the same whatever
/// the content height) and converted to the gradient's 0–1 space using the view's
/// own measured height. Reused by the conversation thread and the RECENT list —
/// don't hand-roll a per-view gradient; route every scroll area through here.
struct ScrollEdgeFade: ViewModifier {
    enum Axis {
        case vertical
        case horizontal
    }

    /// Whether to taper the top / bottom edge. A region pinned under a header
    /// (so its top never overflows) can fade only the bottom, and vice versa.
    var top: Bool
    var bottom: Bool
    /// Height of each taper, in points — set independently per edge so one edge can
    /// fade over a long gradient while the other only feathers a thin sliver.
    /// Generous by default so a fade reads as a gradient, not a hard cut.
    var topFade: CGFloat = 64
    var bottomFade: CGFloat = 64
    var axis: Axis = .vertical

    func body(content: Content) -> some View {
        content.mask(
            GeometryReader { geo in
                let length = max(axis == .vertical ? geo.size.height : geo.size.width, 1)
                // Clamp each taper independently, and cap the pair so they can't
                // overlap and punch a hole through a short area.
                let ft = min(topFade / length, 0.45)
                let fb = min(bottomFade / length, 0.45)
                // Smooth cubic ease-in-out taper at each enabled edge so scrolling
                // text dissolves softly into the glass without duplicating the
                // scroll subtree for an offscreen blur pass.
                let stops: [Gradient.Stop] = {
                    var result: [Gradient.Stop] = []
                    if top && ft > 0 {
                        let samples: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
                        for t in samples {
                            let alpha = Double(t * t * (3 - 2 * t))
                            result.append(.init(color: .black.opacity(alpha), location: ft * t))
                        }
                    } else {
                        result.append(.init(color: .black, location: 0))
                    }
                    if bottom && fb > 0 {
                        let start = 1 - fb
                        let samples: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
                        for t in samples {
                            let u = 1 - t
                            let alpha = Double(u * u * (3 - 2 * u))
                            result.append(.init(color: .black.opacity(alpha), location: start + fb * t))
                        }
                    } else {
                        result.append(.init(color: .black, location: 1))
                    }
                    return result
                }()
                LinearGradient(
                    stops: stops,
                    startPoint: axis == .vertical ? .top : .leading,
                    endPoint: axis == .vertical ? .bottom : .trailing
                )
            }
        )
    }
}

extension View {
    /// Apply the shared scroll edge fade (see `ScrollEdgeFade`). Pass `top` /
    /// `bottom` to choose which edges taper; usually gated on whether the content
    /// actually overflows, so a short list/thread stays crisp. `topFade` /
    /// `bottomFade` set each taper's length independently (default 64pt both).
    func scrollEdgeFade(
        top: Bool,
        bottom: Bool,
        topFade: CGFloat = 64,
        bottomFade: CGFloat = 64
    ) -> some View {
        modifier(ScrollEdgeFade(top: top, bottom: bottom, topFade: topFade, bottomFade: bottomFade))
    }

    /// Convenience: the same taper length on both edges (the common case).
    func scrollEdgeFade(top: Bool, bottom: Bool, fade: CGFloat = 64) -> some View {
        scrollEdgeFade(top: top, bottom: bottom, topFade: fade, bottomFade: fade)
    }

    /// The same shared dissolve for a horizontal scroller. `leading` and
    /// `trailing` map to the vertical helper's start/end edges, so the gradient
    /// math and softness stay identical in both orientations.
    func scrollEdgeFade(
        leading: Bool,
        trailing: Bool,
        leadingFade: CGFloat = 64,
        trailingFade: CGFloat = 64
    ) -> some View {
        modifier(ScrollEdgeFade(top: leading, bottom: trailing,
                                topFade: leadingFade, bottomFade: trailingFade,
                                axis: .horizontal))
    }
}

// MARK: - Unified scroll container

/// How `NotchScrollView` drives its edge-dissolve mask.
enum ScrollEdgeFadeMode: Equatable {
    /// Automatically dissolves whichever edge currently has off-screen content
    /// (start edge once scrolled past 0.5pt; end edge while more content
    /// remains). When content fits without overflowing, both edges stay crisp.
    /// `nil` lengths fall back to `Tokens.ScrollFade` for the scroll axis.
    case auto(start: CGFloat? = nil, end: CGFloat? = nil)
    /// Explicit edge flags and taper lengths for regions with custom runways
    /// under floating chrome (e.g. an immersive thread under a floating header).
    case custom(start: Bool, end: Bool, startFade: CGFloat, endFade: CGFloat)

    /// Convenience for a symmetric custom taper.
    static func custom(start: Bool, end: Bool, fade: CGFloat) -> ScrollEdgeFadeMode {
        .custom(start: start, end: end, startFade: fade, endFade: fade)
    }
}

/// The one scroll container used across Notchi. Wraps SwiftUI's `ScrollView`
/// with the shared `ScrollEdgeFade` built in by default so no scrolling region
/// can accidentally hard-clip at its viewport boundary.
///
/// Use `NotchScrollView` everywhere instead of raw `ScrollView` (enforced by
/// `scripts/check-scrollview.sh`).
struct NotchScrollView<Content: View>: View {
    let axis: ScrollEdgeFade.Axis
    let showsIndicators: Bool
    let fade: ScrollEdgeFadeMode
    @ViewBuilder let content: () -> Content

    @State private var autoStartFade = false
    @State private var autoEndFade = false

    init(
        _ axis: ScrollEdgeFade.Axis = .vertical,
        showsIndicators: Bool = false,
        fade: ScrollEdgeFadeMode = .auto(),
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.axis = axis
        self.showsIndicators = showsIndicators
        self.fade = fade
        self.content = content
    }

    private var swiftUIAxis: Axis.Set {
        axis == .vertical ? .vertical : .horizontal
    }

    private var resolvedFade: (start: Bool, end: Bool, startLen: CGFloat, endLen: CGFloat) {
        switch fade {
        case let .auto(start, end):
            let fallback = axis == .vertical ? Tokens.ScrollFade.vertical : Tokens.ScrollFade.horizontal
            return (autoStartFade, autoEndFade, start ?? fallback, end ?? fallback)
        case let .custom(start, end, startFade, endFade):
            return (start, end, startFade, endFade)
        }
    }

    private var isAutoMode: Bool {
        if case .auto = fade { return true }
        return false
    }

    var body: some View {
        swiftUIBody
    }

    private var swiftUIBody: some View {
        let resolved = resolvedFade
        return ScrollView(swiftUIAxis, showsIndicators: showsIndicators) { // raw-scrollview: NotchScrollView canonical implementation
            if isAutoMode {
                content()
                    .background(
                        ScrollEdgeOverflowObserver(axis: axis) { start, end in
                            if start != autoStartFade { autoStartFade = start }
                            if end != autoEndFade { autoEndFade = end }
                        }
                    )
            } else {
                content()
            }
        }
        .modifier(ScrollEdgeFade(
            top: resolved.start,
            bottom: resolved.end,
            topFade: resolved.startLen,
            bottomFade: resolved.endLen,
            axis: axis
        ))
    }
}

/// Behind a scroller's content: whether the reader is within `slack` points of
/// its end, reported only when that changes. A `GeometryReader` preference in
/// the scroller's space ran through SwiftUI on every scroll frame instead.
struct ScrollTailReader: View {
    var slack: CGFloat
    var changed: (Bool) -> Void

    var body: some View {
        ScrollEdgeOverflowObserver(axis: .vertical, endSlack: slack) { _, more in changed(!more) }
    }
}

/// Observes the enclosing `NSScrollView`'s clip bounds and document size to
/// report whether off-screen content exists past the start (top/leading) and
/// end (bottom/trailing) edges. Only fires when the boolean pair changes, so
/// mid-scroll frames trigger zero SwiftUI re-renders.
private struct ScrollEdgeOverflowObserver: NSViewRepresentable {
    var axis: ScrollEdgeFade.Axis
    /// Points past the end edge that still count as being at the end.
    var endSlack: CGFloat = 0.5
    var onChange: (Bool, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(axis: axis, endSlack: endSlack, onChange: onChange) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
        DispatchQueue.main.async { context.coordinator.refreshIfNeeded(from: nsView) }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        let axis: ScrollEdgeFade.Axis
        let endSlack: CGFloat
        var onChange: (Bool, Bool) -> Void
        weak var scrollView: NSScrollView?
        weak var clipView: NSClipView?
        weak var docView: NSView?
        private var lastReported: (Bool, Bool)?
        private var scheduled = false

        init(axis: ScrollEdgeFade.Axis, endSlack: CGFloat, onChange: @escaping (Bool, Bool) -> Void) {
            self.axis = axis
            self.endSlack = endSlack
            self.onChange = onChange
        }

        func attach(from view: NSView) {
            guard let sv = view.enclosingScrollView else { return }
            let clip = sv.contentView
            let doc = sv.documentView
            if clipView === clip, docView === doc {
                scheduleReport()
                return
            }
            detach()
            scrollView = sv
            clipView = clip
            docView = doc
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(geometryChanged(_:)),
                name: NSView.boundsDidChangeNotification, object: clip
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(geometryChanged(_:)),
                name: NSView.frameDidChangeNotification, object: clip
            )
            if let doc {
                doc.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(geometryChanged(_:)),
                    name: NSView.frameDidChangeNotification, object: doc
                )
            }
            scheduleReport()
        }

        func refreshIfNeeded(from view: NSView) {
            if clipView == nil || scrollView?.documentView !== docView {
                attach(from: view)
            } else {
                scheduleReport()
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            scrollView = nil
            clipView = nil
            docView = nil
        }

        @objc private func geometryChanged(_ note: Notification) {
            scheduleReport()
        }

        private func scheduleReport() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.evaluate()
            }
        }

        private func evaluate() {
            guard let clip = clipView, let doc = scrollView?.documentView else { return }
            let startActive: Bool
            let endActive: Bool
            let threshold: CGFloat = 0.5
            switch axis {
            case .horizontal:
                let offset = clip.bounds.origin.x
                let viewport = clip.bounds.width
                let content = doc.bounds.width
                startActive = offset > threshold
                endActive = (content - viewport - offset) > endSlack
            case .vertical:
                let viewport = clip.bounds.height
                let content = doc.bounds.height
                if clip.isFlipped {
                    let offset = clip.bounds.origin.y
                    startActive = offset > threshold
                    endActive = (content - viewport - offset) > endSlack
                } else {
                    let offsetFromBottom = clip.bounds.origin.y
                    startActive = (content - viewport - offsetFromBottom) > threshold
                    endActive = offsetFromBottom > endSlack
                }
            }
            if let last = lastReported, last.0 == startActive, last.1 == endActive {
                return
            }
            lastReported = (startActive, endActive)
            onChange(startActive, endActive)
        }
    }
}

// MARK: - Progressive top blur

/// A variable ("progressive") blur on the TOP band of a view — sharp at the
/// bottom, blurring harder the closer a pixel sits to the top edge. SwiftUI has
/// no native variable blur on the 14.0 baseline, so we approximate the smooth
/// ramp with ONE uniformly-blurred copy of the content masked to a gradient
/// band: the mask is fully opaque at the very top and tapers to clear at the
/// band's lower edge, so the frost reads as deepening upward — the look of rows
/// dissolving *behind* the floating input header — while the un-blurred original
/// shows through below.
///
/// This is the partner to `ScrollEdgeFade`: that mask handles *opacity* (rows
/// thin out toward the top), this handles *focus* (rows frost out toward the
/// top). Used together, content scrolling up under the input stays faintly
/// perceivable — present, but pushed back — instead of hard-clipping.
///
/// The blurred copy is a full render of the content (flattened once via
/// `.drawingGroup()`), so this is only worth applying to a region that actually
/// overflows and scrolls under a header. A short list that fits needs neither.
///
/// **The band must end ABOVE the first resting row, or its blurred glyphs halo.**
/// This frost works by blurring the content itself — there is no separate material
/// layer between the rows and the panel glass to blur instead (the rows draw
/// straight onto the whole-panel glass). So the only way to keep the row text out
/// of the blur is geometric: the band reaches only across the *runway* — the empty
/// inset above the first row (`immersiveTopReach`) that rows scroll up into behind
/// the floating input — and tapers fully to clear before it touches the first row's
/// resting position. At idle no row is inside the band, so nothing white is sampled
/// into a blurred copy and there is no halo. As the user scrolls, rows travel up
/// into the runway band and frost on the way out — which is the whole point. Keep
/// the band's deepest reach short of the runway height; see `immersiveBlurReach`
/// for the exact budget.
struct ProgressiveTopBlur: ViewModifier {
    var height: CGFloat
    var maxRadius: CGFloat = 7

    func body(content: Content) -> some View {
        // Duplicating a live ScrollView into a `.drawingGroup().blur(...)` overlay
        // rebuilt the entire subtree twice on mount and rasterized a full-viewport
        // offscreen blur that did not even track the real scroll offset. The smooth
        // cubic `ScrollEdgeFade` carries the edge dissolve at native 120Hz.
        content
    }
}

struct ProgressiveEdgeBlur: ViewModifier {
    var topHeight: CGFloat
    var bottomHeight: CGFloat
    var topRadius: CGFloat = 7
    var bottomRadius: CGFloat = 7

    func body(content: Content) -> some View {
        content
    }
}

struct ConditionalEdgeBlur: ViewModifier {
    var active: Bool
    var topHeight: CGFloat
    var bottomHeight: CGFloat
    var topRadius: CGFloat = 7
    var bottomRadius: CGFloat? = nil

    func body(content: Content) -> some View {
        content
    }
}

extension View {
    /// Frost the top band of a scrolling region so rows passing behind a floating
    /// header blur out progressively (see `ProgressiveTopBlur`). Pair with
    /// `scrollEdgeFade(top:)` for the matching opacity taper.
    func progressiveTopBlur(height: CGFloat, maxRadius: CGFloat = 7) -> some View {
        modifier(ProgressiveTopBlur(height: height, maxRadius: maxRadius))
    }

    /// Frost BOTH runways (see `ProgressiveEdgeBlur`). Prefer this over stacking
    /// the top and bottom modifiers — stacking quadruples the content copies.
    /// Omit `bottomRadius` when both edges share a radius; that's the case that
    /// collapses to a single blurred copy.
    func progressiveEdgeBlur(top: CGFloat, bottom: CGFloat,
                             topRadius: CGFloat = 7,
                             bottomRadius: CGFloat? = nil) -> some View {
        modifier(ProgressiveEdgeBlur(topHeight: top, bottomHeight: bottom,
                                     topRadius: topRadius,
                                     bottomRadius: bottomRadius ?? topRadius))
    }

    /// Frost the BOTTOM band — the mirror of `progressiveTopBlur`, for rows passing
    /// behind floating bottom chrome (the manage bar). Pair with
    /// `scrollEdgeFade(bottom:)` for the matching opacity taper.
    func progressiveBottomBlur(height: CGFloat, maxRadius: CGFloat = 7) -> some View {
        modifier(ProgressiveBottomBlur(height: height, maxRadius: maxRadius))
    }
}

/// The bottom-edge mirror of `ProgressiveTopBlur`: a variable blur on the BOTTOM
/// band — sharp above, blurring harder the closer a pixel sits to the bottom edge.
/// Used so rows scrolling DOWN into the runway behind the floating manage bar frost
/// out the same way rows scrolling UP behind the input do. Same single-copy
/// approximation, just with the gradient flipped.
///
/// **The band must end BELOW the last resting row**, or its blurred glyphs halo —
/// the same rule as the top, mirrored: the band reaches only across the bottom
/// *runway* (the empty inset below the last row that rows scroll down into behind
/// the manage bar), and tapers fully to clear before it touches the last row's
/// resting position. At idle no row is inside the band, so nothing haloes.
struct ProgressiveBottomBlur: ViewModifier {
    var height: CGFloat
    var maxRadius: CGFloat = 7

    func body(content: Content) -> some View {
        content
    }
}

struct ConditionalBottomBlur: ViewModifier {
    var active: Bool
    var height: CGFloat
    var maxRadius: CGFloat = 7

    func body(content: Content) -> some View {
        content
    }
}

struct ConditionalTopBlur: ViewModifier {
    var active: Bool
    var height: CGFloat
    var maxRadius: CGFloat = 7

    func body(content: Content) -> some View {
        content
    }
}

// MARK: - Pointer pause while scrolling

/// Turns off hit testing inside a scroll view's content while the reader is
/// scrolling it (a trackpad stroke with its momentum), and
/// back on once the scroll ends. While content moves under a still pointer,
/// SwiftUI hit-tests every hover region and AppKit rebuilds its tracking areas
/// on every frame; on a long thread that took most of a 120 Hz frame. Hover
/// states are not wanted mid-scroll anyway (Safari and Messages drop them too).
///
/// The scroll gesture itself is unaffected: AppKit routes it to the scroll
/// view that is tracking it, and a clear backstop under the content keeps the
/// next stroke landing on the list.
struct PausesPointerWhileScrolling: ViewModifier {
    @State private var scrolling = false

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!scrolling)
            .background {
                Color.black.opacity(0.001)
                    .background(LiveScrollObserver { active in
                        if active != scrolling { scrolling = active }
                    })
            }
    }
}

/// Reports when the enclosing `NSScrollView` starts and stops a live scroll
/// (AppKit's live-scroll notifications: a trackpad stroke and its momentum).
private struct LiveScrollObserver: NSViewRepresentable {
    var changed: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(changed: changed) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.changed = changed
        if context.coordinator.scrollView == nil {
            DispatchQueue.main.async { context.coordinator.attach(from: nsView) }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        var changed: (Bool) -> Void
        weak var scrollView: NSScrollView?
        private var live = false
        private var reported = false

        init(changed: @escaping (Bool) -> Void) { self.changed = changed }

        func attach(from view: NSView) {
            guard scrollView == nil, let sv = view.enclosingScrollView else { return }
            scrollView = sv
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(began),
                               name: NSScrollView.willStartLiveScrollNotification, object: sv)
            center.addObserver(self, selector: #selector(ended),
                               name: NSScrollView.didEndLiveScrollNotification, object: sv)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            scrollView = nil
        }

        @objc private func began() {
            live = true
            report(true)
        }

        @objc private func ended() {
            live = false
            report(false)
        }

        private func report(_ value: Bool) {
            guard value != reported else { return }
            reported = value
            // Out of AppKit's scroll pass, as a state write.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reported == value else { return }
                self.changed(value)
            }
        }
    }
}

// MARK: - Scroll offset observer

/// Reports a SwiftUI `ScrollView`'s live vertical scroll offset by reaching the
/// AppKit `NSScrollView` underneath it. The pure-SwiftUI routes (a GeometryReader
/// preference probe, or an onAppear/onDisappear sentinel) are unreliable on the
/// classic macOS 14 `ScrollView` — it neither exposes a stable offset nor recycles
/// off-screen children — so we observe the real clip view's bounds instead, which
/// is exact and immune to how SwiftUI composes (e.g. the blur overlay's content
/// copies). Drop this as a zero-size `background` on the scroll *content*; it finds
/// its enclosing scroll view at runtime and calls `onChange` with the clip view's
/// origin along `axis` — `bounds.origin.y` (0 at the top, growing as the user
/// scrolls down) or, for a horizontal rail, `bounds.origin.x`.
struct ScrollOffsetObserver: NSViewRepresentable {
    var axis: ScrollEdgeFade.Axis = .vertical
    var onChange: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(axis: axis, onChange: onChange) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        // Defer the hookup: the view isn't in the window's hierarchy yet during
        // make, so the enclosing NSScrollView can't be found until the next runloop.
        DispatchQueue.main.async { context.coordinator.attach(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onChange = onChange
        // Re-attach if the scroll view wasn't ready at make time (or got replaced).
        if context.coordinator.clipView == nil {
            DispatchQueue.main.async { context.coordinator.attach(from: nsView) }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        let axis: ScrollEdgeFade.Axis
        var onChange: (CGFloat) -> Void
        weak var clipView: NSClipView?
        private var pendingOffset: CGFloat?

        init(axis: ScrollEdgeFade.Axis, onChange: @escaping (CGFloat) -> Void) {
            self.axis = axis
            self.onChange = onChange
        }

        func attach(from view: NSView) {
            guard let scrollView = view.enclosingScrollView else { return }
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clipView = clip
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(boundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: clip
            )
            // Report the initial offset so a list that opens already-scrolled is
            // classified correctly on first paint.
            report(clip)
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            clipView = nil
            pendingOffset = nil
        }

        @objc private func boundsChanged(_ note: Notification) {
            guard let clip = note.object as? NSClipView else { return }
            report(clip)
        }

        private func report(_ clip: NSClipView) {
            let offset = axis == .vertical ? clip.bounds.origin.y : clip.bounds.origin.x
            let shouldSchedule = pendingOffset == nil
            pendingOffset = offset
            guard shouldSchedule else { return }
            // Defer out of AppKit's synchronous bounds-change pass so SwiftUI
            // state writes don't re-enter layout mid-scroll.
            DispatchQueue.main.async { [weak self] in
                guard let self, let latest = self.pendingOffset else { return }
                self.pendingOffset = nil
                self.onChange(latest)
            }
        }
    }
}

extension View {
    /// Observe the enclosing scroll view's offset along `axis` (see
    /// `ScrollOffsetObserver`). Vertical by default; pass `.horizontal` for a rail,
    /// where the reported value is `bounds.origin.x` (0 at the leading edge).
    func onScrollOffsetChange(
        axis: ScrollEdgeFade.Axis = .vertical,
        _ action: @escaping (CGFloat) -> Void
    ) -> some View {
        background(ScrollOffsetObserver(axis: axis, onChange: action))
    }
}

// MARK: - Tooltip

/// Hover hints are drawn ONCE PER WINDOW, by a layer that sits above the whole
/// surface — not by an overlay hanging off each control. `notchTooltipClipBox()`
/// installs that layer (the island, the detached window, the archive window);
/// `notchTooltip(_:)` on a control only publishes "here is my rectangle, here is
/// my text".
///
/// That split keeps the capsule from being sliced at the panel's edges. Drawn
/// inside the control's own subtree, it has to guess from down there how much
/// room is left (an ancestor's bounds can arrive a frame late, an enclosing
/// ScrollView may be what clips it), and any wrong guess lets the glass cut it
/// in half.
///
/// Three things keep this version honest:
///
/// - the control publishes a SwiftUI **`Anchor`**, not a rectangle. An anchor is
///   resolved BY the layer, in the layer's own space (`geo[request.anchor]`), so
///   there is no global-frame arithmetic to get wrong and no copy of the
///   control's position to keep in sync — scroll it, resize the window, and the
///   next layout pass simply resolves somewhere else;
/// - the layer is a SIBLING of the clipped content, not a descendant, so neither
///   the island's shape nor any ScrollView can chop it. A clamp that is off by a
///   few points reads as slightly off-centre instead of losing half the text;
/// - the capsule is placed with `alignmentGuide`, which hands the layer the
///   capsule's real laid-out size DURING the same pass that positions it — no
///   measure-then-place round trip, so the first frame is already in place.
///
/// The one number the layer can't derive is how far inside its own layout frame
/// the DRAWN wall sits — the island's frame carries the two shoulder flares its
/// glass body doesn't (`ContentView.topFlare`), the detached window keeps a
/// transparent margin for its shadow. Each surface passes that as `inset`.

/// What a hovered control publishes: the text, the side it wants, and its own
/// bounds as an anchor for the layer to resolve.
private struct TooltipRequest {
    let text: String
    let edge: VerticalEdge
    let anchor: Anchor<CGRect>
}

/// Carries the request up to the window's layer. Only a hovered control
/// publishes one, so the reduce is simply "the last non-nil wins".
private struct TooltipRequestKey: PreferenceKey {
    static let defaultValue: TooltipRequest? = nil
    static func reduce(value: inout TooltipRequest?, nextValue: () -> TooltipRequest?) {
        if let next = nextValue() { value = next }
    }
}

/// Draws the capsule for whichever control currently owns the tip, clamped
/// inside this layer's own box.
private struct TooltipLayerView: View {
    let request: TooltipRequest
    /// How far inside this view's frame the drawn wall sits (see the note above).
    let inset: CGFloat

    /// Space between the capsule and the control it describes.
    private static let gap: CGFloat = 6
    /// Space between the capsule and the wall.
    private static let margin: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            // The control's rectangle, resolved in THIS view's coordinates.
            let anchor = geo[request.anchor]
            let wall = inset + Self.margin
            let available = max(geo.size.width - wall * 2, 80)
            let wraps = TooltipTextMetrics.oneLineWidth(request.text) > available
            ZStack(alignment: .topLeading) {
                // Fills the layer, so the guides below measure against the whole
                // surface rather than against the capsule itself.
                Color.clear
                TooltipLabel(text: request.text, width: wraps ? available : nil)
                    // Size to the text (or to the wrap width), never to the
                    // layer it is drawn in.
                    .fixedSize()
                    // `alignmentGuide` is what makes this exact: `d.width` /
                    // `d.height` ARE the capsule's laid-out size, in the same
                    // pass that places it. Returning `-x` puts its origin at x.
                    .alignmentGuide(HorizontalAlignment.leading) { d in
                        -Self.originX(width: d.width, anchor: anchor,
                                      wall: wall, host: geo.size)
                    }
                    .alignmentGuide(VerticalAlignment.top) { d in
                        -Self.originY(height: d.height, anchor: anchor,
                                      edge: request.edge, wall: wall, host: geo.size)
                    }
                    // A hint handed to another control is a new capsule, not one
                    // sliding across the panel.
                    .id(request.text)
                    .transition(.opacity)
            }
        }
        // Purely a readout: it never takes the click meant for the control.
        .allowsHitTesting(false)
    }

    /// Centred on the control, then pushed off whichever wall it would cross.
    private static func originX(width: CGFloat, anchor: CGRect,
                                wall: CGFloat, host: CGSize) -> CGFloat {
        let lower = wall
        let upper = host.width - wall - width
        // Wider than the room even after wrapping: centre it, both ends as far
        // in as they can be.
        guard upper > lower else { return (host.width - width) / 2 }
        return min(max(anchor.midX - width / 2, lower), upper)
    }

    /// The requested side when it fits, the other side when it doesn't — a
    /// control near the top edge gets its hint below rather than half off the
    /// panel.
    private static func originY(height: CGFloat, anchor: CGRect, edge: VerticalEdge,
                                wall: CGFloat, host: CGSize) -> CGFloat {
        let above = anchor.minY - gap - height
        let below = anchor.maxY + gap
        let fitsAbove = above >= wall
        let fitsBelow = below + height <= host.height - wall
        let y: CGFloat
        switch edge {
        case .top:    y = (fitsAbove || !fitsBelow) ? above : below
        case .bottom: y = (fitsBelow || !fitsAbove) ? below : above
        }
        return min(max(y, wall), max(host.height - wall - height, wall))
    }
}

/// One-line width of a tip, measured through AppKit with the same font the
/// capsule draws in.
///
/// It answers ONE question — does this text still fit on a single line between
/// the walls — so a fraction of a point of disagreement with SwiftUI's own
/// layout is harmless: either answer looks right, and the capsule is placed from
/// its real size regardless — this never feeds the POSITION.
@MainActor
private enum TooltipTextMetrics {
    private static var cache: [String: CGFloat] = [:]

    static func oneLineWidth(_ text: String) -> CGFloat {
        if let hit = cache[text] { return hit }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: Tokens.TypeSize.meta, weight: .medium),
            .kern: 0.1,
        ]
        let width = (text as NSString).size(withAttributes: attrs).width.rounded(.up)
            + TooltipLabel.hPadding * 2
        if cache.count > 400 { cache.removeAll(keepingCapacity: true) }
        cache[text] = width
        return width
    }
}

/// Posted when a menu, popover, or menu card becomes the front chrome — hover
/// hints (tooltips, the source popup) should get out of its way. Depth is tracked
/// by `TooltipOverlayGate`; this fires only on the 0→1 edge.
extension Notification.Name {
    static let notchOverlayChromePresented = Notification.Name("notchOverlayChromePresented")
}

/// Counts live overlay chrome (NSMenu, NSPopover, the island's menu cards) so a
/// hover hint can refuse to show — and can hide — while one of those is up.
/// Hover stays true on the control that opened the overlay, and a brief
/// mouse-exited/entered flicker as the overlay window appears would otherwise
/// reschedule the tip on top of it.
@MainActor
enum TooltipOverlayGate {
    private(set) static var depth = 0
    static var blocked: Bool { depth > 0 }
    private static var installed = false

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in enter() }
        }
        nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in exit() }
        }
        nc.addObserver(forName: NSPopover.willShowNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in enter() }
        }
        nc.addObserver(forName: NSPopover.didCloseNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in exit() }
        }
    }

    static func enter() {
        depth += 1
        if depth == 1 {
            NotificationCenter.default.post(name: .notchOverlayChromePresented, object: nil)
        }
    }

    static func exit() {
        depth = max(0, depth - 1)
    }
}

/// Counts the ⓘ popovers that are up. An `NSPopover` hung off a settings row
/// draws in its OWN window, and a tall one overhangs the panel — so the pointer
/// moving down into the part of it that hangs past the island's edge reads as
/// leaving the island, and the panel folds out from under what is being read.
/// The `/` menu card has the same shape of problem and the same answer (see
/// `NotchModel.isFloatingCardOpen`): while one is up, leave-folding stands down.
///
/// A counter rather than a flag, because two marks can be open across a
/// re-render, and `depth` is floored at zero so an unbalanced exit cannot wedge
/// the panel permanently open.
@MainActor
enum InfoPopoverGate {
    private(set) static var depth = 0
    static var open: Bool { depth > 0 }
    /// Fired when `depth` returns to zero so a held leave-collapse can resume.
    static var onAllClosed: (() -> Void)?

    static func enter() { depth += 1 }
    static func exit() {
        let wasOpen = depth > 0
        depth = max(0, depth - 1)
        if wasOpen, depth == 0 {
            onAllClosed?()
        }
    }
}

extension Notification.Name {
    /// The last permission prompt Notchi raised was answered. Posted on the main
    /// thread when `PermissionPromptGate` drops back to zero.
    static let permissionPromptEnded = Notification.Name("notchPermissionPromptEnded")
}

/// Counts the macOS permission prompts Notchi has raised and not yet seen
/// answered (Calendar, Reminders, Contacts, Photos, Location, Notifications,
/// Automation). The prompt is a system window outside the island, so moving the
/// pointer to it reads as leaving and would fold the panel while the user is
/// answering. While `open`, the leave-fold stands down; on the way back to zero
/// `.permissionPromptEnded` re-runs the leave check.
///
/// `enter` / `exit` may be called from any thread; the count lives on the main
/// thread. Floored at zero, so an unbalanced exit cannot hold the panel open.
enum PermissionPromptGate {
    private static var depth = 0
    /// Main thread only.
    static var open: Bool { depth > 0 }

    static func enter() {
        DispatchQueue.main.async { depth += 1 }
    }

    static func exit() {
        DispatchQueue.main.async {
            guard depth > 0 else { return }
            depth -= 1
            if depth == 0 { NotificationCenter.default.post(name: .permissionPromptEnded, object: nil) }
        }
    }

    /// Runs `body`, which may raise a prompt, with the panel held.
    static func during<T>(_ body: () async throws -> T) async rethrows -> T {
        enter()
        defer { exit() }
        return try await body()
    }

    /// Last observed TCC Automation status for an app bundle ID, cached so the
    /// permissions list can show a known state without launching a dormant app.
    enum AutomationCachedStatus: String {
        case granted
        case denied
        case notDetermined
    }

    private static let automationCachePrefix = "notchi.automationPermission."

    static func cachedAutomationStatus(for bundleID: String) -> AutomationCachedStatus? {
        guard let raw = UserDefaults.standard.string(forKey: automationCachePrefix + bundleID) else {
            return nil
        }
        return AutomationCachedStatus(rawValue: raw)
    }

    static func recordAutomationStatus(_ status: OSStatus, for bundleID: String) {
        let cached: AutomationCachedStatus
        switch status {
        case noErr:
            cached = .granted
        case OSStatus(errAEEventNotPermitted):
            cached = .denied
        case OSStatus(errAEEventWouldRequireUserConsent):
            cached = .notDetermined
        default:
            return
        }
        UserDefaults.standard.set(cached.rawValue, forKey: automationCachePrefix + bundleID)
    }

    /// Runs `body`, which sends Apple Events to `bundleID`, with the panel held
    /// when that may raise the Automation prompt. Blocks the calling thread, like
    /// the Apple Events it wraps; never call it on the main thread.
    static func automating<T>(_ bundleID: String, _ body: () -> T) -> T {
        let mayAsk = automationMayAsk(bundleID)
        if mayAsk { enter() }
        defer {
            if mayAsk {
                // Re-probe if the target is now running so the user's answer is
                // reflected in the cached status even after the app quits.
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
                    let status = AEDeterminePermissionToAutomateTarget(
                        target.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
                    recordAutomationStatus(status, for: bundleID)
                }
                exit()
            }
        }
        return body()
    }

    /// Whether Apple Events to `bundleID` may raise the Automation prompt: not
    /// yet answered, or the app is not running, so its status can't be read
    /// before the script launches it.
    static func automationMayAsk(_ bundleID: String) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return true }
        return automationMayAsk(pid: app.processIdentifier, bundleID: bundleID)
    }

    static func automationMayAsk(pid: pid_t, bundleID: String? = nil) -> Bool {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let status = AEDeterminePermissionToAutomateTarget(
            target.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
        if let bundleID {
            recordAutomationStatus(status, for: bundleID)
        }
        return status == OSStatus(errAEEventWouldRequireUserConsent)
    }
}

extension View {
    /// Hold the panel open while this view's popover is presented, and release
    /// the hold if the view goes away still showing (a panel closed by Esc, a
    /// settings pane swapped) — otherwise that hold would never be given back.
    func holdsPanelWhilePresented(_ showing: Bool) -> some View {
        modifier(PanelHoldWhilePresented(showing: showing))
    }
}

private struct PanelHoldWhilePresented: ViewModifier {
    let showing: Bool
    @State private var held = false

    func body(content: Content) -> some View {
        content
            .onChange(of: showing) { _, now in sync(now) }
            .onDisappear { sync(false) }
    }

    private func sync(_ now: Bool) {
        guard now != held else { return }
        held = now
        if now { InfoPopoverGate.enter() } else { InfoPopoverGate.exit() }
    }
}

/// A hover tooltip drawn in the notch's own visual language instead of AppKit's
/// stock yellow `.help()` bubble — the flat OS tooltip that hasn't changed in
/// decades and reads as a foreign chip on the dark glass. This one is a small
/// dark capsule (a whisper of glass, a hairline rim, a soft drop shadow) with the
/// label in the same SF/text-token scale as the rest of the island, so a hover
/// hint over the answer's action icons feels like part of the surface.
///
/// Behaviour matches a real tooltip: it waits a beat (`delay`) after the cursor
/// settles before appearing — so brushing past an icon doesn't flash it — and
/// dismisses the instant the cursor leaves, the instant the user clicks, or the
/// instant overlay chrome (a menu, a popover, a menu card) presents. Hover stays
/// true while a menu is open under the pointer, so leave alone would leave the
/// capsule sitting on top of its own menu; a click also suppresses the tip until
/// the pointer actually leaves, so a hover flicker as the menu appears cannot
/// bring it back.
///
/// This modifier draws nothing: while the pointer rests here it publishes a
/// request, and the window's layer (see `notchTooltipClipBox`) does the drawing
/// and the clamping.
private struct NotchTooltip: ViewModifier {
    let text: String
    /// Which side of the control the tip floats on. Footer icons live at the
    /// panel's bottom, so `.top` (up, into the answer) is the default; controls
    /// pinned near the top edge pass `.bottom`. Either way the layer flips it
    /// when the chosen side has no room.
    var edge: VerticalEdge = .top
    /// Seconds the cursor must rest on the control before the tip appears.
    var delay: TimeInterval = 0.45
    /// When `false`, the modifier stays structurally attached (preserving the
    /// wrapped control's SwiftUI identity when `shows` toggles dynamically) but
    /// never schedules a tip or installs the click-dismiss monitor.
    var shows: Bool = true

    @State private var hovering = false
    @State private var shown = false
    /// True after a click or overlay presentation, until the pointer leaves.
    @State private var suppressed = false
    /// Cancels a pending show if the cursor leaves before `delay` elapses.
    @State private var showTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            // The whole contribution from down here: this control's own bounds,
            // as an anchor the layer resolves into its own space, and only while
            // the tip is actually up.
            .anchorPreference(key: TooltipRequestKey.self, value: .bounds) { anchor in
                (shows && shown) ? TooltipRequest(text: text, edge: edge, anchor: anchor) : nil
            }
            .onHover { inside in
                hovering = inside
                showTask?.cancel()
                if inside && shows {
                    scheduleShow()
                } else {
                    suppressed = false
                    if shown {
                        withAnimation(.easeOut(duration: 0.10)) { shown = false }
                    }
                }
            }
            .onChange(of: shows) { _, enabled in
                showTask?.cancel()
                if !enabled {
                    suppressed = false
                    if shown {
                        withAnimation(.easeOut(duration: 0.10)) { shown = false }
                    }
                } else if hovering {
                    scheduleShow()
                }
            }
            // A control can leave while its hint is up (a row scrolls away, the
            // panel folds under the pointer): take the capsule with it.
            .onDisappear {
                showTask?.cancel()
                hovering = false
                suppressed = false
                shown = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .notchOverlayChromePresented)) { _ in
                hide()
            }
            // Mounted only while the pointer is here. Left mounted, every
            // control with a tip kept an AppKit view that a scrolling list
            // had to move on every frame.
            .background {
                if shows && hovering { TooltipClickDismiss(enabled: true, hide: hide) }
            }
    }

    private func scheduleShow() {
        guard shows, !suppressed, !TooltipOverlayGate.blocked else { return }
        let d = delay
        showTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(d))
            guard !Task.isCancelled, shows, hovering, !suppressed, !TooltipOverlayGate.blocked else { return }
            withAnimation(.easeOut(duration: 0.14)) { shown = true }
        }
    }

    private func hide() {
        showTask?.cancel()
        suppressed = true
        guard shown else { return }
        withAnimation(.easeOut(duration: 0.10)) { shown = false }
    }
}

/// Drops the tip on mouse-down without eating the click, so the Menu / Button
/// still receives it. Installed only while the pointer is on this control.
private struct TooltipClickDismiss: NSViewRepresentable {
    var enabled: Bool
    var hide: () -> Void

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.hide = hide
        context.coordinator.setEnabled(enabled)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.setEnabled(false)
    }

    final class Coordinator {
        var hide: () -> Void = {}
        private var monitor: Any?

        func setEnabled(_ enabled: Bool) {
            if enabled {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                    self?.hide()
                    return event
                }
            } else if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit { setEnabled(false) }
    }
}

/// The capsule itself — factored out so the shadow/rim/material live in one place.
///
/// Built in the island's **Liquid Glass** language rather than as a flat dark
/// wafer: real `.glassEffect(.clear)` on macOS 26+ (blurred `NSVisualEffectView`
/// below) so the wafer refracts what's behind it, plus the two touches that make
/// glass read as glass instead of a painted board — a top-down sheen and a
/// directional specular rim, bright along the top edge and fading down the sides.
/// Same recipe as `glassCapsule`; don't hand-roll another one.
///
/// The veil over the glass is deliberate, not a leftover. Bare `.clear` glass
/// composites to only ~0.34 and 11pt text sitting on arbitrary wallpaper or body
/// copy goes to mud; 0.30 over the 0.34 baked tint lands ≈0.54 — airy while
/// still occluding enough to stay legible.
private struct TooltipLabel: View {
    let text: String
    /// An exact capsule width for a tip that has to wrap, or `nil` for the
    /// ordinary one-line capsule that sizes to its own text.
    let width: CGFloat?
    @Environment(\.colorScheme) private var colorScheme

    init(text: String, width: CGFloat? = nil) {
        self.text = text
        self.width = width
    }

    /// Horizontal padding inside the capsule, on each side.
    static let hPadding: CGFloat = 9

    /// The capsule's content at its exact final size, without the glass behind it.
    ///
    /// With no `width`, one line, sized to the text. With one, an EXACT frame —
    /// not `maxWidth`, which is the trap here: a flexible frame under
    /// `.fixedSize()` gets a nil proposal, hands the Text a nil proposal too, and
    /// the Text answers with its full one-line width; the frame then reports the
    /// clamped width while the text inside it stays laid out long and spills out
    /// both ends. A fixed frame proposes its own width down no matter what the
    /// parent proposed, so the text actually wraps.
    @ViewBuilder
    static func sizedText(_ text: String, width: CGFloat? = nil) -> some View {
        let base = Text(text)
            .font(.sf(Tokens.TypeSize.meta, weight: .medium))
            .tracking(0.1)
            .foregroundStyle(Tokens.text2)
        if let width {
            base
                .multilineTextAlignment(.leading)
                .frame(width: max(width - hPadding * 2, 80), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, hPadding)
                .padding(.vertical, 5)
        } else {
            base
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, hPadding)
                .padding(.vertical, 5)
        }
    }

    var body: some View {
        // A rounded rect at the one-line capsule's own radius — identical to
        // `Capsule` for a single line, but a two-line tip keeps square-ish ends
        // instead of blowing its corners out into half-circles that eat into the
        // text.
        let shape = RoundedRectangle.window
        let light = colorScheme == .light
        Self.sizedText(text, width: width)
            .background(
                ZStack {
                    shape.fill(.clear)
                        .nativeGlass(in: shape,
                                     tintOpacity: GlassMaterial.bakedTint,
                                     tint: light ? .white : .black,
                                     frosted: light)
                        .overlay(shape.fill(light ? GlassMaterial.mist(0.42) : GlassMaterial.smoke(0.30)))
                    if light {
                        shape.fill(LinearGradient(colors: [.white.opacity(0.40), .clear],
                                                  startPoint: .top, endPoint: .center))
                        shape.strokeBorder(Color.white.opacity(0.95), lineWidth: 0.75)
                    } else {
                        shape
                            .fill(LinearGradient(colors: [.white.opacity(0.12), .clear],
                                                 startPoint: .top, endPoint: .center))
                            .blendMode(.plusLighter)
                        shape.strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.08)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.6)
                    }
                }
            )
            .shadow(color: .black.opacity(light ? 0.14 : 0.35), radius: 8, y: 3)
    }
}

extension View {
    /// Installs the window's tooltip layer. Apply once per independently drawn
    /// surface (island, detached window, archive window), as far OUT as it goes —
    /// past the surface's own `clipShape`, so the capsule it draws can't be cut.
    ///
    /// `inset` is how far inside this view's layout frame the drawn wall sits:
    /// the island's frame carries the shoulder flares its glass body doesn't, the
    /// compact detached window keeps a transparent margin for its shadow. Pass
    /// that and every hint below stops at the glass, not at the frame.
    func notchTooltipClipBox(inset: CGFloat = 0) -> some View {
        overlayPreferenceValue(TooltipRequestKey.self) { request in
            if let request {
                TooltipLayerView(request: request, inset: inset)
            }
        }
        // Consume the request so an outer clip box never draws a second copy.
        .transformPreference(TooltipRequestKey.self) { $0 = nil }
        .onAppear { TooltipOverlayGate.installIfNeeded() }
    }

    /// Attach a `NotchTooltip` — the in-house replacement for `.help()`. Use it on
    /// the answer-footer action icons (copy / save / regenerate / info / pin) and
    /// any other island control that wants a hover hint in the panel's own voice.
    /// Pass `shows: false` to keep the control a silent chip (hover shows nothing)
    /// while the accessibility label still rides the caller's own `.accessibilityLabel`.
    func notchTooltip(_ text: String, edge: VerticalEdge = .top, delay: TimeInterval = 0.45, shows: Bool = true) -> some View {
        modifier(NotchTooltip(text: text, edge: edge, delay: delay, shows: shows))
    }
}

// MARK: - Grab cursor

/// The hand cursor for a tear-off grip. The grips are deliberately invisible —
/// transparent sheets behind the content (see `NotchBody.detachGrip`) — so
/// without a cursor change the only way to find one is to guess and pull. The
/// open hand is the affordance: cross the strip, the pointer says "pull me."
///
/// Push/pop rather than `NSCursor.set()`: a bare `set` is undone by the next
/// mouse-moved event that finds no cursor rect under the pointer, so the hand
/// flickers back to the arrow while the cursor is still sitting on the grip.
/// The `pushed` flag keeps that stack balanced — `onHover` can repeat a value,
/// and the panel folds (unmounting the grip mid-hover) on every mouse-out,
/// which would otherwise leave the hand cursor pushed system-wide.
private struct GrabCursor: ViewModifier {
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                guard inside != pushed else { return }
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                pushed = inside
            }
            .onDisappear {
                if pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
    }
}

/// The plain arrow, re-asserted for a control that sits INSIDE a `grabCursor()`
/// strip. The grip's hand is pushed for the whole strip, so a button riding on it
/// inherits "pull me" when it means "click me". Pushing the arrow on top of that
/// stack wins while the pointer is on the control and pops straight back to the
/// hand on the way out — same balanced push/pop discipline as `GrabCursor`.
private struct ArrowCursor: ViewModifier {
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                guard inside != pushed else { return }
                if inside { NSCursor.arrow.push() } else { NSCursor.pop() }
                pushed = inside
            }
            .onDisappear {
                if pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
    }
}

extension View {
    /// Mark a strip as draggable: the pointer becomes an open hand over it.
    /// Layout-free — it only changes the cursor, never the hit-testing or the
    /// frame, so it can ride the same transparent sheets the tear-off grips use.
    func grabCursor() -> some View {
        modifier(GrabCursor())
    }

    /// Keep the normal pointer over a control that lives on a `grabCursor()` strip.
    func arrowCursor() -> some View {
        modifier(ArrowCursor())
    }

    /// Re-assert the normal arrow cursor across a non-activating panel surface
    /// whenever the pointer is not over editable or selectable text, preventing
    /// an underlying app's I-beam cursor from bleeding through the glass.
    func panelArrowCursor(bleed: CGFloat = 0) -> some View {
        background {
            PanelArrowCursorSurface()
                .padding(-bleed)
                .allowsHitTesting(false)
        }
    }
}

private struct PanelArrowCursorSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ nsView: CursorView, context: Context) {}

    final class CursorView: NSView {
        private var tracking: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .arrow)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.cursorUpdate, .mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }

        override func cursorUpdate(with event: NSEvent) {
            enforceArrowIfNeeded(for: event)
        }

        override func mouseEntered(with event: NSEvent) {
            enforceArrowIfNeeded(for: event)
        }

        override func mouseMoved(with event: NSEvent) {
            enforceArrowIfNeeded(for: event)
        }

        private func enforceArrowIfNeeded(for event: NSEvent) {
            guard let window else { return }
            let p = event.locationInWindow
            guard bounds.contains(convert(p, from: nil)) else { return }
            let current = NSCursor.current
            if current == NSCursor.openHand || current == NSCursor.closedHand
                || current == NSCursor.pointingHand {
                return
            }
            NSCursor.arrow.set()
        }
    }
}

// MARK: - Double-click pin

extension View {
    /// A double-click on blank glass pins the panel or the window; on a control
    /// it only runs the control. A SwiftUI control has no AppKit view for the
    /// window to hit-test, so it reports its own press here
    /// (see `NotchPanel.exemptNextDoubleClick`).
    func exemptsDoubleClickPin() -> some View {
        simultaneousGesture(TapGesture().onEnded { NotchPanel.exemptNextDoubleClick() })
    }

    /// The same report from inside a `ButtonStyle`.
    func exemptsDoubleClickPin(pressed: Bool) -> some View {
        onChange(of: pressed) { _, now in
            if now { NotchPanel.exemptNextDoubleClick() }
        }
    }
}
