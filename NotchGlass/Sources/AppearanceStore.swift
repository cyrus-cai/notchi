import AppKit
import SwiftUI

/// Light or dark for the card and the windows. The island is always dark.
enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var label: String { L("theme.\(rawValue)") }

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light:  return NSAppearance(named: .aqua)
        case .dark:   return NSAppearance(named: .darkAqua)
        }
    }
}

/// The colour of the user's own messages, primary buttons, switches and
/// selection, and of the glass itself. Error, balance and the Note / Remind /
/// Agent colours stay fixed. Apart from the original look, each one takes its
/// name and colours from a well-known perfume.
enum AccentChoice: String, CaseIterable, Identifiable {
    case original
    /// Dior Sauvage: midnight blue lacquer.
    case sauvage
    /// Le Labo Santal 33: pale olive juice, cream label, black cap.
    case santal33 = "santal_33"
    /// Chanel N°5: amber gold.
    case no5 = "no_5"
    /// Maison Francis Kurkdjian Baccarat Rouge 540: crystal red.
    case baccaratRouge540 = "baccarat_rouge_540"
    /// Tom Ford Black Orchid: black plum.
    case blackOrchid = "black_orchid"
    /// Diptyque Philosykos: fig leaf green.
    case philosykos

    var id: String { rawValue }
    /// "Sauvage theme": the name says what the colours refer to.
    var label: String {
        switch self {
        case .original: return L("accent.original")
        case .sauvage: return L("accent.perfume", "Sauvage")
        case .santal33: return L("accent.perfume", "Santal 33")
        case .no5: return L("accent.perfume", "N°5")
        case .baccaratRouge540: return L("accent.perfume", "Baccarat Rouge 540")
        case .blackOrchid: return L("accent.perfume", "Black Orchid")
        case .philosykos: return L("accent.perfume", "Philosykos")
        }
    }
}

enum TextSizeChoice: String, CaseIterable, Identifiable {
    case small, standard, large, extraLarge = "extra_large"

    var id: String { rawValue }
    var label: String { L("textSize.\(rawValue)") }

    var scale: CGFloat {
        switch self {
        case .small:      return 0.92
        case .standard:   return 1
        case .large:      return 1.12
        case .extraLarge: return 1.25
        }
    }
}

/// How dense the smoked glass is: 0 clear, 0.5 the balanced look, 1 smoked. `opaque` is
/// the plain fill Reduce Transparency asks for; it is not on the slider.
struct GlassLevel: Equatable {
    let amount: Double
    let isOpaque: Bool

    static let balance = GlassLevel(amount: 0.5)
    static let opaque = GlassLevel(amount: 1, isOpaque: true)

    /// Kept to whole percents, so a drag redraws the glass at most 100 times.
    init(amount: Double, isOpaque: Bool = false) {
        self.amount = (min(max(amount, 0), 1) * 100).rounded() / 100
        self.isOpaque = isOpaque
    }

    var percent: Int { Int((amount * 100).rounded()) }

    /// From the clear end to the balanced look, constant above it.
    func lerp(_ clear: Double, _ balance: Double) -> Double {
        clear + (balance - clear) * min(amount * 2, 1)
    }
    /// Through all three marks of the slider.
    func lerp(_ clear: Double, _ balance: Double, _ smoked: Double) -> Double {
        amount <= 0.5 ? lerp(clear, balance) : balance + (smoked - balance) * (amount * 2 - 1)
    }

    /// Factor on the tint baked into the system glass and on a menu's veil.
    var tintScale: Double { lerp(0.75, 1) }
    var veilScale: Double { lerp(0.8, 1) }
}

/// The glass level, apart from `AppearanceStore`: the slider changes it on
/// every frame of a drag, so only the views that draw glass observe it.
/// Observed through the other store, each step rebuilt the whole settings page,
/// the panel and every chat row (20 fps).
final class GlassStore: ObservableObject {
    static let shared = GlassStore()

    @Published private(set) var chosen: GlassLevel
    @Published private var reducesTransparency: Bool
    /// `level` once it has held for `settle`: what the drawn chat bubbles use.
    private(set) var settled: GlassLevel
    private var settling: DispatchWorkItem?
    private static let settle: TimeInterval = 0.15

    /// What is drawn: Reduce Transparency in System Settings makes it opaque.
    var level: GlassLevel { reducesTransparency ? .opaque : chosen }

    private init() {
        let stored = UserDefaults.standard.string(forKey: "appearanceGlass") // internal-state: registered in SettingsRegistry
        let chosen = stored.flatMap(Double.init).map { GlassLevel(amount: $0) } ?? .balance
        let reduces = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        self.chosen = chosen
        reducesTransparency = reduces
        settled = reduces ? .opaque : chosen
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            let reduces = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            guard let self, self.reducesTransparency != reduces else { return }
            self.reducesTransparency = reduces
            self.finish()
        }
    }

    func choose(_ level: GlassLevel) {
        guard level != chosen else { return }
        chosen = level
        settling?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle, execute: work)
    }

    /// Saves the level and redraws the chat bubbles, once per drag.
    private func finish() {
        UserDefaults.standard.set(chosen.amount, forKey: "appearanceGlass")
        settled = level
        NotificationCenter.default.post(name: .glassLevelSettled, object: nil)
    }
}

/// One accent as the surfaces use it.
struct AccentPalette {
    /// Saturated body colour, for washes over glass.
    let tint: Color
    /// The same hue near white, for text on dark glass.
    let ink: Color
    /// Marks and labels.
    let accent: Color
    /// Fill of switches and primary buttons.
    let control: NSColor

    /// What dark glass is tinted and veiled with (black in the original look).
    let smoke: NSColor
    /// What light glass is tinted and veiled with (white in the original look).
    let mist: NSColor
    /// The plain fills that replace the glass under Reduce Transparency.
    let solidDark: NSColor
    let solidLight: NSColor
    /// The light floating pages (Settings, history): grey enough that white
    /// pills, knobs and cards show on it.
    let pageLight: NSColor
    /// A dark bubble's fill in the Notchi window, a step above `solidDark`.
    let raisedDark: NSColor
    let isOriginal: Bool
    /// The control kit's surfaces in this hue.
    let kitDark: LGGlassTokens
    let kitLight: LGGlassTokens

    /// `light` is the hue dark enough to read as text on a white surface.
    private init(tint: UInt32, ink: UInt32, accent: UInt32, control: UInt32, light: UInt32,
                 smoke: UInt32, mist: UInt32) {
        // The glass is black (or white) with a trace of the hue. The colour itself
        // shows in the marks: own messages, switches, buttons, and `AccentGlow`.
        let dark = lgHexColor(smoke).blended(withFraction: 0.8, of: .black) ?? lgHexColor(smoke)
        let pale = lgHexColor(mist).blended(withFraction: 0.75, of: .white) ?? lgHexColor(mist)
        self.tint = Color(nsColor: lgHexColor(tint))
        self.ink = Tokens.adaptive(dark: lgHexColor(ink), light: lgHexColor(light))
        self.accent = Tokens.adaptive(dark: lgHexColor(accent), light: lgHexColor(light))
        self.control = lgHexColor(control).blended(withFraction: 0.2, of: .black) ?? lgHexColor(control)
        self.smoke = dark
        self.mist = pale
        isOriginal = false
        solidDark = Self.shade(0.11, from: dark, to: self.control)
        solidLight = pale
        pageLight = Self.pale(0.935, toward: self.control, by: 0.02)
        raisedDark = Self.shade(0.17, from: dark, to: self.control)
        // The kit's greys at their own brightness, in this hue.
        func rgb(_ level: Double) -> SIMD3<Float> { lgColorRGB(Self.shade(level, from: dark, to: lgHexColor(control))) }
        func lit(_ amount: CGFloat) -> NSColor {
            pale.blended(withFraction: amount * 0.25, of: lgHexColor(control)) ?? pale
        }
        kitDark = LGGlassTokens(surface: rgb(0.095),
                                track: Self.shade(0.21, from: dark, to: self.control),
                                accentDeep: LGGlassTokens.dark.accentDeep,
                                frostCenter: rgb(0.17), frostEdge: rgb(0.115),
                                text: LGGlassTokens.dark.text, textMuted: LGGlassTokens.dark.textMuted,
                                well: LGGlassTokens.dark.well)
        kitLight = LGGlassTokens(surface: lgColorRGB(lit(0.10)), track: Self.pale(0.82, toward: self.control, by: 0.08),
                                 accentDeep: LGGlassTokens.light.accentDeep,
                                 frostCenter: lgColorRGB(lit(0)), frostEdge: lgColorRGB(lit(0.07)),
                                 text: LGGlassTokens.light.text, textMuted: LGGlassTokens.light.textMuted,
                                 well: LGGlassTokens.light.well)
    }

    /// This hue at `level` brightness (0...1), on the line from the glass colour
    /// to the control colour, almost grey: the glass and cards keep only a trace of it.
    private static func shade(_ level: Double, from: NSColor, to: NSColor) -> NSColor {
        func luma(_ c: NSColor) -> Double {
            let v = lgColorRGB(c)
            return Double(0.30 * v.x + 0.59 * v.y + 0.11 * v.z)
        }
        let low = luma(from), high = luma(to)
        guard high > low else { return from }
        let t = min(max((level - low) / (high - low), 0), 1)
        let hue = from.blended(withFraction: CGFloat(t), of: to) ?? from
        let grey = NSColor(srgbRed: level, green: level, blue: level, alpha: 1)
        return hue.blended(withFraction: 0.88, of: grey) ?? hue
    }

    /// A light grey at `level` with a trace of `hue`.
    private static func pale(_ level: CGFloat, toward hue: NSColor, by amount: CGFloat) -> NSColor {
        let grey = NSColor(srgbRed: level, green: level, blue: level, alpha: 1)
        return grey.blended(withFraction: amount, of: hue) ?? grey
    }

    /// A dark neutral fill of the original look, as this accent draws it.
    func dark(_ neutral: SIMD3<Float>) -> SIMD3<Float> {
        guard !isOriginal else { return neutral }
        return lgColorRGB(Self.shade(Double(neutral.y), from: smoke, to: control))
    }
    /// The accent over a bubble. In a perfume theme it is dark at the top and
    /// coloured at the bottom, like light through the foot of a lacquered bottle.
    func wash(_ tint: Color, _ opacity: Double) -> LinearGradient {
        let top = !isOriginal && tint == self.tint ? opacity * 0.3 : opacity
        return LinearGradient(colors: [tint.opacity(top), tint.opacity(opacity)],
                              startPoint: .top, endPoint: .bottom)
    }
    /// The same for a SwiftUI fill.
    func dark(_ red: Double, _ green: Double, _ blue: Double) -> Color {
        guard !isOriginal else { return Color(red: red, green: green, blue: blue) }
        return Color(nsColor: Self.shade(green, from: smoke, to: control))
    }

    private init() {
        isOriginal = true
        kitDark = .dark
        kitLight = .light
        tint = .blue
        ink = Color(red: 0.66, green: 0.80, blue: 1.00)
        accent = Color(red: 0.40, green: 0.62, blue: 1.00)
        control = lgHexColor(0x3291FF)
        smoke = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        mist = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        solidDark = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1)
        solidLight = NSColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1)
        pageLight = NSColor(srgbRed: 0.925, green: 0.925, blue: 0.93, alpha: 1)
        raisedDark = NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1)
    }

    /// Built once each: a dynamic colour made twice does not compare equal, and
    /// rows that hold one would redraw on every update.
    private static let all: [AccentChoice: AccentPalette] = [
        .original:   original,
        .sauvage:   AccentPalette(tint: 0x2F64AB, ink: 0xBCD4F2, accent: 0x86AEDD, control: 0x3D6FB0,
                                   light: 0x2B5488, smoke: 0x04102E, mist: 0xF0F4FB),
        .santal33: AccentPalette(tint: 0xBBAA74, ink: 0xEDE5CB, accent: 0xD3C59B, control: 0x9E9060,
                                   light: 0x6B6138, smoke: 0x12110A, mist: 0xF6F5EC),
        .no5:   AccentPalette(tint: 0xDDA136, ink: 0xF8E0AE, accent: 0xE8BE6B, control: 0xC48D2A,
                                   light: 0x875E12, smoke: 0x1C1100, mist: 0xFCF6E6),
        .baccaratRouge540:    AccentPalette(tint: 0xCB2030, ink: 0xFFC2BC, accent: 0xF0857E, control: 0xB8222F,
                                   light: 0x9C1A26, smoke: 0x230207, mist: 0xFDF1EF),
        .blackOrchid:     AccentPalette(tint: 0x85489A, ink: 0xE3C8EA, accent: 0xBE93CC, control: 0x85529A,
                                   light: 0x6A3A7B, smoke: 0x160522, mist: 0xF8F1FB),
        .philosykos:        AccentPalette(tint: 0x5C9C62, ink: 0xCBE8C4, accent: 0x93C493, control: 0x558A5A,
                                   light: 0x34633A, smoke: 0x02180D, mist: 0xF0F8EF),
    ]
    private static let original = AccentPalette()

    static func of(_ choice: AccentChoice) -> AccentPalette { all[choice] ?? original }
}

/// The perfume theme's colour rising from the bottom edge of a window or the
/// island. Nothing in the original look.
struct AccentGlow: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var look = AppearanceStore.shared

    var body: some View {
        if !look.palette.isOriginal {
            let peak = colorScheme == .dark ? 0.10 : 0.05
            LinearGradient(stops: [.init(color: look.palette.tint.opacity(0), location: 0.6),
                                   .init(color: look.palette.tint.opacity(peak * 0.3), location: 0.82),
                                   .init(color: look.palette.tint.opacity(peak), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
    }
}

/// Settings → Customize → Look: theme, accent colour and text size.
/// The glass level is in `GlassStore`.
/// Every surface reads them from here. A view that draws with one of them
/// observes this object, because rows and glass are cached and are not redrawn
/// by a change they do not see.
final class AppearanceStore: ObservableObject {
    static let shared = AppearanceStore()

    @Published var theme: AppTheme {
        didSet {
            guard theme != oldValue else { return }
            UserDefaults.standard.set(theme.rawValue, forKey: "appearanceTheme")
            applyTheme()
        }
    }
    @Published var accent: AccentChoice {
        didSet {
            guard accent != oldValue else { return }
            UserDefaults.standard.set(accent.rawValue, forKey: "appearanceAccent")
            palette = AccentPalette.of(accent)
        }
    }
    @Published var textSize: TextSizeChoice {
        didSet {
            guard textSize != oldValue else { return }
            UserDefaults.standard.set(textSize.rawValue, forKey: "appearanceTextSize")
        }
    }
    @Published private(set) var palette: AccentPalette {
        didSet {
            paletteVersion += 1
            NotificationCenter.default.post(name: .accentPaletteChanged, object: nil)
        }
    }
    private var paletteVersion = 0

    var textScale: CGFloat { textSize.scale }

    /// ⌘+ and ⌘-: one size up or down, stopping at the ends. 0 is ⌘0, standard.
    func stepTextSize(_ step: Int) {
        let sizes = TextSizeChoice.allCases
        guard let current = sizes.firstIndex(of: textSize) else { return }
        let next = step == 0 ? .standard : sizes[min(max(current + step, 0), sizes.count - 1)]
        guard next != textSize else { return }
        Haptics.levelChange()
        textSize = next
    }

    /// What a cached row was drawn with. Part of the row's `==`.
    struct Look: Equatable {
        var paletteVersion: Int
        var textSize: TextSizeChoice
        /// Rows name the bot: under a reaction, in its own local lines.
        var botName: String
    }
    var look: Look { Look(paletteVersion: paletteVersion, textSize: textSize, botName: BotName.current) }

    private init() {
        let defaults = UserDefaults.standard // internal-state: the three keys below are registered in SettingsRegistry
        let accent = defaults.string(forKey: "appearanceAccent").flatMap(AccentChoice.init) ?? .original
        theme = defaults.string(forKey: "appearanceTheme").flatMap(AppTheme.init) ?? .system
        self.accent = accent
        textSize = defaults.string(forKey: "appearanceTextSize").flatMap(TextSizeChoice.init) ?? .standard
        palette = AccentPalette.of(accent)
    }

    /// Every window without an appearance of its own follows `NSApp`'s, and
    /// `SystemAppearance` reports it to the card.
    func applyTheme() {
        NSApp.appearance = theme.appearance
    }

    /// macOS's own light or dark, whatever the theme is. The Dock icon follows
    /// this one.
    static var macOSIsDark: Bool {
        guard NSApp.appearance != nil else {
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" // internal-state: macOS's own key
    }
}

extension Notification.Name {
    static let glassLevelSettled = Notification.Name("glassLevelSettled")
    static let accentPaletteChanged = Notification.Name("accentPaletteChanged")
}

/// The theme and text size for the root of a window of its own.
private struct FollowsAppLook: ViewModifier {
    @ObservedObject private var appearance = SystemAppearance.shared
    @ObservedObject private var look = AppearanceStore.shared

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, appearance.colorScheme)
            .environment(\.menuCardLight, !appearance.isDark)
            .environment(\.textScale, look.textScale)
    }
}

extension View {
    func followsAppLook() -> some View { modifier(FollowsAppLook()) }
}
