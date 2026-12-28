import Accelerate
import SwiftUI

/// A bottom-rounded rectangle — the island's silhouette. Top corners are square
/// (flush with the screen edge, like the hardware notch); only the bottom
/// corners round as the form grows.
struct NotchShape: InsettableShape {
    var bottomRadius: CGFloat
    /// Radius of the **inverse (concave) top shoulders** — the flare the physical
    /// cutout has, where the black is widest right at the screen's top edge and
    /// curves inward to the body's own width a few points down. Without it the
    /// form ends in a hard vertical cut against the menu bar; with it the panel
    /// melts into the bezel the way the hardware notch does. 0 = square corners
    /// (the resting island, which lives inside the real cutout and inherits the
    /// hardware's own curve).
    var topRadius: CGFloat = 0
    /// Radius of ordinary convex top corners, for the floating card on a Dynamic
    /// Island screen, which does not touch the screen edge. When set, the shape
    /// is a plain rounded rectangle and `topRadius` is ignored.
    var topCornerRadius: CGFloat = 0
    /// Inset applied by `.strokeBorder` (and `inset(by:)`) so a stroked edge
    /// stays fully inside the fill instead of being clipped in half.
    var inset: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(bottomRadius, topRadius), topCornerRadius) }
        set {
            bottomRadius = newValue.first.first
            topRadius = newValue.first.second
            topCornerRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        let r = min(bottomRadius, min(rect.width, rect.height) / 2)
        // Plain convex top corners: only for the floating card (large shell corners,
        // never morphing into a concave shoulder). The resting capsule uses the
        // unified path below so capsule ↔ notch morphing never jumps between two
        // curve families at topRadius == 0.01.
        if topCornerRadius > 10, topRadius <= 0.01 {
            let tc = min(topCornerRadius, min(rect.width, rect.height) / 2)
            return UnevenRoundedRectangle(topLeadingRadius: tc, bottomLeadingRadius: r,
                                          bottomTrailingRadius: r, topTrailingRadius: tc,
                                          style: .continuous)
                .path(in: rect)
        }
        // The flare can never eat the bottom corners or cross the middle.
        let tr = max(0, min(topRadius,
                            min(rect.width / 2 - r, rect.height - r)))
        // A convex top corner, set in from the rect's own top corner. Both it
        // and the flare are non-zero only mid-morph between capsule and notch.
        let tc = max(0, min(topCornerRadius, min(rect.width / 2, rect.height / 2)))
        // Vertical span of the top shoulder/corner curve. Using max(tr, tc)
        // instead of |tr - tc| keeps the span positive across the crossover
        // (tr == tc) so the corner glides smoothly from convex to straight to
        // concave without collapsing into a sharp 90° vertex mid-morph.
        let drop = min(max(tr, tc), max(0, rect.height - r))
        // The shoulders curve in from the rect's own top — which IS the screen's
        // visible edge: the island's black bleeds above it via a negative top
        // padding, so the drawn form starts higher than this box does.
        let flareY = rect.minY
        // Quarter-circle cubic Bezier constant: exact circular arc for the
        // resting capsule (tr == 0) and a smooth concave shoulder open (tc == 0).
        let k: CGFloat = 0.55228475
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + tc, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - tc, y: rect.minY))
        // Top-right shoulder: the quarter-turn into the body's right edge,
        // concave for the flare, convex for a capsule's rounded top.
        if drop > 0.001 {
            let startX = rect.maxX - tc
            let endX = rect.maxX - tr
            p.addCurve(to: CGPoint(x: endX, y: flareY + drop),
                       control1: CGPoint(x: startX + (endX - startX) * k, y: flareY),
                       control2: CGPoint(x: endX, y: flareY + drop * (1 - k)))
        }
        // Bottom corners ease into the straight edges. Each may use the edge up
        // to the shoulder above it and up to the middle of the bottom edge.
        let budget = max(r, min(rect.width / 2 - tr, rect.height - drop))
        p.addSmoothCorner(at: CGPoint(x: rect.maxX - tr, y: rect.maxY),
                          from: CGVector(dx: 0, dy: 1), to: CGVector(dx: -1, dy: 0),
                          radius: r, budget: budget)
        p.addSmoothCorner(at: CGPoint(x: rect.minX + tr, y: rect.maxY),
                          from: CGVector(dx: -1, dy: 0), to: CGVector(dx: 0, dy: -1),
                          radius: r, budget: budget)
        // Top-left shoulder, mirrored.
        p.addLine(to: CGPoint(x: rect.minX + tr, y: flareY + drop))
        if drop > 0.001 {
            let startX = rect.minX + tr
            let endX = rect.minX + tc
            p.addCurve(to: CGPoint(x: endX, y: flareY),
                       control1: CGPoint(x: startX, y: flareY + drop * (1 - k)),
                       control2: CGPoint(x: endX + (startX - endX) * k, y: flareY))
        }
        p.closeSubpath()
        return p
    }

    func inset(by amount: CGFloat) -> some InsettableShape {
        var copy = self
        copy.inset += amount
        return copy
    }
}

extension Path {
    /// Adds a convex 90° corner whose curvature rises from zero at the straight
    /// edge to `1 / radius` and falls back to zero, instead of jumping as a
    /// plain arc does. `corner` is the sharp corner point, `from` the unit
    /// direction of travel into it and `to` the unit direction out of it.
    /// `budget` is how much of each edge the corner may use, measured from
    /// `corner`. With `budget` equal to `radius` the result is a plain arc, so
    /// the corner stays continuous while the shape's size animates.
    mutating func addSmoothCorner(at corner: CGPoint, from u: CGVector, to v: CGVector,
                                  radius: CGFloat, budget: CGFloat,
                                  smoothing: CGFloat = 0.6) {
        let r = min(radius, budget)
        guard r > 0.01 else {
            addLine(to: corner)
            return
        }
        let s = max(0, min(smoothing, budget / r - 1))
        let reach = (1 + s) * r
        let arcAngle = (CGFloat.pi / 2) * (1 - s)
        let arcSpan = sin(arcAngle / 2) * r * 2.squareRoot()
        let beta = (CGFloat.pi / 4) * s
        let c = r * tan((CGFloat.pi / 2 - arcAngle) / 4) * cos(beta)
        let d = c * tan(beta)
        let b = (reach - arcSpan - c - d) / 3
        let a = 2 * b
        // (along, across): distance travelled along `u` from the corner's start
        // point, and along `v`.
        func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
            CGPoint(x: corner.x + u.dx * (along - reach) + v.dx * across,
                    y: corner.y + u.dy * (along - reach) + v.dy * across)
        }
        addLine(to: point(0, 0))
        addCurve(to: point(a + b + c, d), control1: point(a, 0), control2: point(a + b, 0))
        // The circular middle, as one cubic with the two tangents the easing
        // curves end and start on.
        let k = 4 / 3 * tan(arcAngle / 4) * r
        let arcEnd = a + b + c + arcSpan
        addCurve(to: point(arcEnd, d + arcSpan),
                 control1: point(a + b + c + cos(beta) * k, d + sin(beta) * k),
                 control2: point(arcEnd - sin(beta) * k, d + arcSpan - cos(beta) * k))
        addCurve(to: point(reach, reach),
                 control1: point(arcEnd + d, d + arcSpan + c),
                 control2: point(arcEnd + d, d + arcSpan + b + c))
    }
}

/// The island background — modeled on the iOS Control-Center / Now-Playing
/// **uniform dark Liquid Glass** look: one even slab of translucent dark glass
/// that refracts the wallpaper/app icons behind it across its *whole* surface
/// (the top included).
///
/// Layers, back to front:
///  1. High-transparency native `.glassEffect(.clear)` over the whole shape —
///     real, strong refraction so the background bleeds through everywhere.
///  2. A near-solid dark veil that keeps text legible, plus a faint top-edge
///     sheen. Open, the whole material fades over the bottom band
///     (`bottomFade`), as in the iOS Siri card.
///  3. Open only: a diagonal gloss and a one-shot sweep of light.
///  4. A true-black cap over the camera zone so the top fuses with the
///     hardware notch.
/// The specular edge rim is drawn separately (`IslandRim`).
struct GlassMaterial: View {
    var bottomRadius: CGFloat
    /// The island's concave top shoulders — see `NotchShape.topRadius`.
    var topRadius: CGFloat = 0
    /// The floating card's convex top corners — see `NotchShape.topCornerRadius`.
    var topCornerRadius: CGFloat = 0
    /// Whether the island is expanded. Resting (false) blends with the physical
    /// black bezel → near-opaque dark; expanded (true) becomes the translucent
    /// Control-Center glass that refracts the background.
    var expanded: Bool = false
    /// Height of the camera/lens zone at the very top that gets extra darkening
    /// so the hardware notch stays discreet over a transparent slab.
    var cameraZone: CGFloat = Tokens.notchTopHeight
    /// Plays the light sweep on open. Off on the floating card, which arrives
    /// whole by moving its window.
    var sweepsOnOpen: Bool = true
    /// The top-right card: its tint lightens toward the bottom.
    var floating: Bool = false
    /// How much of the glass capsule on a notch-less screen
    /// (`NotchlessStyle.capsule`) shows: 1 is the translucent resting capsule,
    /// 0 the notch. The tint and the black cap fade on their own timing
    /// (`capsuleFade`), not on the shape's spring.
    var capsuleAmount: CGFloat = 0

    /// Into the notch: cross-fades across the opening bloom so the growing
    /// panel shifts cleanly into smoked glass. Back to the capsule: follows
    /// the single continuous close spring into the resting pill.
    static func capsuleFade(toCapsule: Bool) -> Animation {
        toCapsule ? .easeInOut(duration: 0.28).delay(0.06) : .easeOut(duration: 0.18)
    }
    /// The resting capsule's darkness over the glass: solid black.
    static let capsuleRestTint: Double = 1
    /// The floating card's tint at its bottom edge.
    static let floatingBottomTint: Double = 0.45
    /// The floating card's white tint in light mode, top and bottom: a slight
    /// lift at the top over an otherwise even tint.
    static let lightTopTint: Double = 0.46
    static let lightBottomTint: Double = 0.4

    /// Drives the one-shot light sweep that plays as the panel expands. Flipped
    /// by `.onChange(of: expanded)` so the shimmer travels exactly once per open.
    @State private var sweep = false
    /// Set inside a scrolling message list (`chatGlassStatic`).
    @Environment(\.chatGlassStatic) private var listGlass
    @Environment(\.inNotchiWindow) private var inWindow
    /// The system glass takes its own grey over the window's white, so in light
    /// mode everything there has the message bubbles' fill.
    private var staticGlass: ChatGlassStatic? { listGlass ?? (light && inWindow ? .window : nil) }

    /// The floating card follows the system's appearance (`SystemAppearance`):
    /// in light mode its glass is white and its ink dark. The island stays dark.
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var look = AppearanceStore.shared
    @ObservedObject private var glass = GlassStore.shared
    private var light: Bool { floating && colorScheme == .light }

    /// The base darkening baked into the native glass material as a tint (see
    /// `nativeGlass(in:)`) — chosen to match the panel's *lightest* veil value
    /// (the bottom edge), so along the bottom and corners, where the animation
    /// desync was most visible, escaped glass is indistinguishable from the
    /// settled panel. The veil subtracts this via `veilAlpha` to keep every
    /// composite target unchanged.
    static let bakedTint: Double = 0.34

    /// Whether the macOS 26 native glass (and therefore the baked tint) is in
    /// play; the legacy backdrop keeps the original full-strength veil.
    private var tintBaked: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// The veil opacity that, layered over the baked glass tint, composites to
    /// the originally tuned darkness: 1−(1−tint)(1−veil) = target.
    private func veilAlpha(_ target: Double) -> Double {
        guard tintBaked else { return target }
        let baked = GlassMaterial.bakedTint * glass.level.tintScale
        return max(0, (target - baked) / (1 - baked))
    }

    var body: some View {
        let shape = NotchShape(bottomRadius: bottomRadius, topRadius: topRadius,
                               topCornerRadius: topCornerRadius)

        // Build the whole material — glass + tint + cap + rim — then HARD-CUT it
        // to the shape as the final step. Clipping the composited group (rather
        // than letting the system glass draw its own soft luminous edge) removes
        // the "outer ring of glass": no refraction or glow bleeds past the
        // rounded corners, so the edge is crisp and the corner reads as solid.
        // One shape mask does both the hard cut and the open bottom fade; a
        // separate `.clipShape` on top of it would be a second offscreen pass.
        ZStack {
            if let staticGlass {
                shape.fill(Self.staticFill(staticGlass, light: light, glass: glass.level))
            } else {
                backGlass(shape)
            }
            darkVeil
            // Not on a bubble: its own tint carries the colour.
            if expanded, !floating { AccentGlow() }
            // The raking diagonal gloss over the lower body — pure gradient
            // (no offscreen `.drawingGroup()` IOSurface), faded in when open.
            if expanded, !(light && inWindow) {
                diagonalGloss(shape)
            }
            // No camera zone on the floating card; with a zero zone the cap
            // would still paint its 46pt fade across the top. Kept mounted
            // across `capsuleAmount` changes so the opacity fade always plays.
            if cameraZone > 0 {
                blackCap(shape).opacity(1 - capsuleAmount)
                    .animation(Self.capsuleFade(toCapsule: capsuleAmount > 0), value: capsuleAmount)
            }
            if sweepsOnOpen && expanded {
                expandShimmer(shape)
            }
            // NOTE: the edge rim is intentionally NOT drawn here. It's stamped over
            // the island as a separate overlay *after* the bottom/left/right edge
            // fade (see `NotchIsland`), so the specular highlight keeps tracing the
            // edges crisply while the dark glass + content dissolve into them. If it
            // lived inside this masked group it would dissolve along with the fill.
        }
        .compositingGroup()
        // The shape cut and the open panel's bottom fade in one mask. Open, the
        // whole material (glass, veil, tint) fades toward clear over the
        // bottom band (down to `bottomFadeFloor`), as in the iOS
        // Siri card. At rest the plain shape fill covers the fade.
        .mask {
            GeometryReader { geo in
                ZStack {
                    // Light mode keeps the whole material: the bottom fade
                    // read as a strong change in transparency on white glass.
                    shape.fill(.black).opacity(expanded && !light ? (glass.level.isOpaque ? 1 : 0) : 1)
                    // A rectangle of the gradient, cut to the shape. Filled
                    // into the shape's path it was a CoreGraphics shading the
                    // size of the panel, redrawn on the CPU on every frame of
                    // the open spring; the pixels are the same.
                    Rectangle().fill(bottomFade(height: geo.size.height)).clipShape(shape)
                }
            }
        }
        // A tight, downward-only drop shadow for separation — small radius so it
        // doesn't smear into a halo around the corners on a bright wallpaper.
        // Resting only: under the open panel it would show through the clear
        // bottom band as a dark smudge, and floating/bubble cards never use it.
        .background {
            // Not under the capsule: on a bar that thin the blurred shadow
            // spreads into a dark smudge below it.
            if !expanded, capsuleAmount == 0 {
                shape
                    .fill(.black.opacity(0.30))
                    .blur(radius: 9)
                    .offset(y: 5)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: expanded) { _, isOpen in
            if isOpen, sweepsOnOpen {
                // Reset to the top instantly, then drive the sweep down on the
                // next runloop tick so the animation always plays from the start.
                sweep = false
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.7)) { sweep = true }
                }
            } else {
                sweep = false
            }
        }
    }

    /// The system glass under the veil. In a path of the app's own the system
    /// draws a map of the shape, the size of the panel, for every size the
    /// panel passes through: a dozen of them were in memory at once while it
    /// opened, over 100 MB with their textures. A rounded rectangle needs
    /// none. It has the same bottom corners; the shoulders beside its top are
    /// under the black cap, and the mask above cuts the glass to `shape`.
    @ViewBuilder
    private func backGlass(_ shape: NotchShape) -> some View {
        if #available(macOS 26.0, *), !glass.level.isOpaque {
            let plain = UnevenRoundedRectangle(topLeadingRadius: topCornerRadius, bottomLeadingRadius: bottomRadius,
                                               bottomTrailingRadius: bottomRadius, topTrailingRadius: topCornerRadius,
                                               style: .continuous)
            plain.fill(.clear)
                .nativeGlass(in: plain, tint: light ? .white : .black, frosted: light)
                .padding(.horizontal, topRadius)
        } else {
            shape.fill(.clear).nativeGlass(in: shape, tint: light ? .white : .black, frosted: light)
        }
    }

    /// Height of the open panel's bottom fade.
    static let bottomFadeBand: CGFloat = 40
    /// How much of the material the fade keeps at the bottom edge. Fully clear
    /// read too bright there and flickered with the wallpaper behind.
    static let bottomFadeFloor: CGFloat = 0.3

    /// The open panel's bottom fade, as a mask: opaque down to the band, then
    /// eased across it to `bottomFadeFloor` at the bottom edge. Ease-in, as in the
    /// reference — the body stays dark into the band and clears fast near the
    /// edge, where a linear ramp would leave a grey film over the whole band.
    /// Capped at 36% of the height (the reference's share) so the short frames
    /// of the open spring don't fade from the top.
    private func bottomFade(height: CGFloat) -> LinearGradient {
        let h = max(height, 1)
        let start = 1 - min(Self.bottomFadeBand, h * 0.36) / h
        let samples: [CGFloat] = [0, 0.2, 0.4, 0.6, 0.8, 1]
        return LinearGradient(
            stops: [.init(color: .black, location: 0)] + samples.map { t in
                .init(color: .black.opacity(Double(1 - (1 - Self.bottomFadeFloor) * t * t)),
                      location: start + (1 - start) * t)
            },
            startPoint: .top, endPoint: .bottom
        )
    }

    /// A one-shot specular highlight that glides down the glass as it opens — a
    /// soft diagonal band of light, brightest mid-panel, that travels from the
    /// black lip to the bottom edge once and settles. Purely cosmetic; ignores
    /// hits. Clipped to the shape by the parent's mask.
    private func expandShimmer(_ shape: NotchShape) -> some View {
        GeometryReader { geo in
            let h = max(geo.size.height, 1)
            // Travel from just above the panel to just below it.
            let travel = h + 80
            // Soft multi-stop gradient directly on the GPU — avoids allocating
            // a wide offscreen `.drawingGroup()` IOSurface per instance.
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.0),  location: 0.0),
                    .init(color: .white.opacity(0.04), location: 0.25),
                    .init(color: .white.opacity(0.11), location: 0.42),
                    .init(color: .white.opacity(0.16), location: 0.50),
                    .init(color: .white.opacity(0.11), location: 0.58),
                    .init(color: .white.opacity(0.04), location: 0.75),
                    .init(color: .white.opacity(0.0),  location: 1.0),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .frame(width: geo.size.width, height: 120)
            .offset(y: sweep ? travel - 60 : -120)
            .blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
    }

    /// A soft diagonal **specular gloss** raking across the lower body — the bright
    /// streak of light reflecting off a thick glass slab in the reference. A wide,
    /// soft bright band angled across the panel and pushed toward the lower-right,
    /// kept low and `.plusLighter` so it reads as a gloss on the obsidian rather than
    /// a white wedge. Rendered directly as a smooth multi-stop gradient without an
    /// offscreen `.drawingGroup()` IOSurface (which previously allocated ~9.76 MB
    /// per GlassMaterial instance).
    private func diagonalGloss(_ shape: NotchShape) -> some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = max(geo.size.height, 1)
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.0),  location: 0.0),
                    .init(color: .white.opacity(0.0),  location: 0.36),
                    .init(color: .white.opacity(0.025), location: 0.44),
                    .init(color: .white.opacity(0.065), location: 0.50),
                    .init(color: .white.opacity(0.095), location: 0.55),
                    .init(color: .white.opacity(0.045), location: 0.62),
                    .init(color: .white.opacity(0.0),  location: 0.72),
                    .init(color: .white.opacity(0.0),  location: 1.0),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .frame(width: w * 1.8, height: h * 1.8)
            .rotationEffect(.degrees(-18))
            .offset(x: w * 0.12, y: h * 0.30)
            .blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
    }

    /// A hard, **true #000** cap painted over the camera/notch zone, sitting
    /// ABOVE the glass and the veil. The system glass adds a faint frosted blue
    /// cast that kept the top from matching the pure-black hardware bezel; an
    /// explicit opaque black here guarantees the top fuses seamlessly with the
    /// physical notch. It fades out over the melt band so the seam into the glass
    /// below stays smooth.
    private func blackCap(_ shape: NotchShape) -> some View {
        GeometryReader { geo in
            let h = max(geo.size.height, cameraZone + 1)
            let solidEnd = min(cameraZone / h, 0.985)
            let fadeEnd = min(solidEnd + 46 / h, 0.999)
            LinearGradient(
                stops: [
                    .init(color: .black,               location: 0.0),
                    .init(color: .black,               location: solidEnd),
                    .init(color: .black.opacity(0.0),  location: fadeEnd),
                    .init(color: .black.opacity(0.0),  location: 1.0),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
        // No own `.clipShape` here: the parent `GlassMaterial.body` already clips
        // the whole composited group to `shape`, so a second cut is redundant.
        .allowsHitTesting(false)
    }

    /// The veil that tints the slab. Two behaviours:
    ///
    ///  · **Resting** — nearly opaque everywhere so the small notch blends into
    ///    the physical black bezel.
    ///  · **Expanded** — a *solid black top that melts into uniform glass*:
    ///    fully-opaque black across the camera/notch zone (so it fuses with the
    ///    hardware notch — no wallpaper showing through up there), then easing
    ///    over a soft band into the even ~0.82 smoked-glass tint that holds for
    ///    the rest of the panel. The black zone is anchored in *absolute points*
    ///    via the rendered height so it stays a constant size as the panel grows.
    private var darkVeil: some View {
        GeometryReader { geo in
            let h = max(geo.size.height, cameraZone + 1)
            // Opaque-black through the notch zone, then a melt band down to the
            // glass tint.
            let solidEnd = min(cameraZone / h, 0.985)
            let meltEnd = min(solidEnd + 60 / h, 0.999)   // ~60pt melt band
            // One even body tint under the melt — lighter than the iOS Siri
            // card's ~0.97, so the panel still reads as glass. The clearing
            // toward the bottom is not here: the material's mask fades glass
            // and veil together (`bottomFade`), which a veil
            // alone can't do over the baked tint.
            let glassBody = glass.level.lerp(0.72, 0.82)
            let bodyScale = glass.level.lerp(0.88, 1)

            ZStack {
                // The capsule's veil: one even tint, no camera zone to fuse with.
                // Kept mounted so the fade-out on open plays smoothly instead of
                // snapping away when `capsuleAmount` drops to 0.
                Color.black.opacity(veilAlpha(GlassMaterial.capsuleRestTint))
                    .opacity(capsuleAmount)
                    .animation(Self.capsuleFade(toCapsule: capsuleAmount > 0), value: capsuleAmount)
                Group {
                if expanded, light {
                    // Light mode: white glass, denser at the top.
                    LinearGradient(
                        colors: [GlassMaterial.mist(veilAlpha(GlassMaterial.lightTopTint * bodyScale)),
                                 GlassMaterial.mist(veilAlpha(GlassMaterial.lightBottomTint * bodyScale))],
                        startPoint: .top, endPoint: .bottom
                    )
                } else if expanded, floating {
                    // No camera zone to hold black: the body tint eases from
                    // the top toward a lighter bottom.
                    LinearGradient(
                        colors: [GlassMaterial.smoke(veilAlpha(glassBody)),
                                 GlassMaterial.smoke(veilAlpha(GlassMaterial.floatingBottomTint * bodyScale))],
                        startPoint: .top, endPoint: .bottom
                    )
                } else if expanded {
                    // Targets pass through `veilAlpha`, which discounts the
                    // darkening already baked into the glass tint — the
                    // composite stays exactly the tuned values above.
                    LinearGradient(
                        stops: [
                            .init(color: .black,                                  location: 0.0),
                            .init(color: .black,                                  location: solidEnd),
                            .init(color: GlassMaterial.smoke(veilAlpha(glassBody)),    location: meltEnd),
                            .init(color: GlassMaterial.smoke(veilAlpha(glassBody)),    location: 1.0),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                } else {
                    Color.black.opacity(veilAlpha(0.92))
                }
                }
                .opacity(1 - capsuleAmount)
                .animation(Self.capsuleFade(toCapsule: capsuleAmount > 0), value: capsuleAmount)

                // Subtle brighter sheen just under the black lip — depth.
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.05), location: solidEnd),
                        .init(color: .white.opacity(0.0),  location: min(solidEnd + 40 / h, 1.0)),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .blendMode(.plusLighter)
            }
        }
    }

}

/// The island's specular edge — a **lit, beveled rim** that wraps the bottom and
/// both sides, brightest where the glass is thickest at the rounded corners. This
/// is what gives the form its "slab of glass" depth in place of fading the fill to
/// nothing: the dark body holds (text stays legible) and the *edge* catches light.
/// The top shows no rim at all — it fuses with the black hardware notch.
///
/// Two passes make the bevel read as thickness, not a drawn outline:
///  • a crisp bright **outer hairline** right on the perimeter, and
///  • a soft **inner glow** just inside it (a blurred, inset stroke) so the light
///    falls off into the glass rather than stopping at a hard line.
/// Both ride a top→bottom gradient (dark at top, bright along the bottom curve),
/// so the corners — where bottom meets side — read brightest, like the reference.
///
/// Lives as its own view (not a layer inside `GlassMaterial`'s masked group) so it
/// can be stamped over the island after the body is composited — the highlight
/// traces the edge crisply instead of being masked away with the fill.
struct IslandRim<S: InsettableShape>: View, Animatable {
    var shape: S
    /// The glass capsule: it touches no bezel, so the rim runs all the way
    /// round, lit at the top as well as the bottom.
    /// 0 to 1; animatable so the top light fades in and out with the morph.
    var fullRing: CGFloat = 0
    /// Draw only the edges, in strips (`islandEdges`): for the island on a
    /// screen with the capsule; the others draw `IslandRimLayers`. Fixed for
    /// the life of the view. A switch between the two drawings while the island
    /// moves would put the new one at the final size at once, ahead of the glass.
    var inStrips = false

    var animatableData: CGFloat {
        get { fullRing }
        set { fullRing = newValue }
    }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow

    var body: some View {
        if colorScheme == .light, inWindow {
            shape.strokeBorder(Tokens.windowRim, lineWidth: 0.75).allowsHitTesting(false)
        } else if colorScheme == .light {
            lightRim.drawingGroup().allowsHitTesting(false)
        } else if inStrips {
            islandEdges
        } else {
            darkRim.drawingGroup().blendMode(.plusLighter).allowsHitTesting(false)
        }
    }

    /// The island's rim as GPU textures of its edges only. Flattened whole it
    /// was a texture the size of the panel, nearly all of it empty, and a new
    /// one for every size of a motion.
    ///
    /// The reader gets the final size as soon as a motion starts, and each strip
    /// moves there from where it was, on the shell's own spring. A strip added
    /// during the motion has nowhere to move from, so all four are there at
    /// every size.
    private var islandEdges: some View {
        GeometryReader { geo in
            let size = geo.size
            // The rim's blur reaches past the shape.
            let spill: CGFloat = 8
            // The shell's own radii: the shape's may still be on the way to them.
            let side = min(Tokens.notchShoulderFlare + spill, (size.width / 2).rounded(.down))
            let cap = (Tokens.Radius.shell * 1.6).rounded(.up) + spill
            // On whole points, so two strips meet between pixels.
            let right = max(side, (size.width - side).rounded(.down))
            let bottom = max(0, (size.height - cap).rounded(.down))
            let top = min(bottom, spill)
            ZStack(alignment: .topLeading) {
                strip(CGRect(x: -spill, y: -spill, width: side + spill, height: bottom + spill), of: size)
                strip(CGRect(x: right, y: -spill, width: size.width + spill - right, height: bottom + spill), of: size)
                // Lit only on the capsule (`fullRing`).
                strip(CGRect(x: side, y: -spill, width: right - side, height: top + spill), of: size)
                // A point past the edge: a texture is cut to whole points, and
                // cut short of the edge it lost the bottom line at heights
                // between two of them.
                strip(CGRect(x: -spill, y: bottom, width: size.width + spill * 2,
                             height: size.height.rounded(.up) + 1 - bottom), of: size)
            }
        }
        .allowsHitTesting(false)
    }

    private func strip(_ part: CGRect, of size: CGSize) -> some View {
        darkRim
            .frame(width: size.width, height: size.height)
            .offset(x: -part.minX, y: -part.minY)
            .frame(width: part.width, height: part.height, alignment: .topLeading)
            .clipped()
            .drawingGroup()
            .blendMode(.plusLighter)
            .offset(x: part.minX, y: part.minY)
    }

    /// Light mode (the floating card only; the island is pinned dark): a
    /// thin white line, plus a soft white glow inside the top edge.
    private var lightRim: some View {
        ZStack {
            shape
                .inset(by: 1)
                .stroke(
                    LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0)],
                                   startPoint: .top, endPoint: .center),
                    lineWidth: 1.5
                )
                .blur(radius: 1.5)
            shape
                .strokeBorder(Color.white.opacity(0.95), lineWidth: 0.75)
        }
    }

    private var darkRim: some View {
        ZStack {
            // Soft inner glow — a blurred stroke set in from the edge, giving the
            // bevel its luminous thickness so the light eases into the glass.
            shape
                .inset(by: 1.0)
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.035 * fullRing), location: 0.0),
                            .init(color: .white.opacity(0.025), location: 0.5),
                            .init(color: .white.opacity(0.08 - 0.045 * fullRing), location: 1.0),
                        ],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1.2
                )
                .blur(radius: 1.6)
                .blendMode(.plusLighter)

            // Crisp outer hairline right on the perimeter — the bright edge of the
            // glass catching light. Brightest along the bottom; absent at the top.
            shape
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.18 * fullRing), location: 0.0),
                            .init(color: .white.opacity(0.05), location: 0.5),
                            .init(color: .white.opacity(0.38 - 0.22 * fullRing), location: 1.0),
                        ],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 0.4
                )
                .blendMode(.plusLighter)
        }
        // Drawn as GPU textures by its users. Unflattened, the two gradient
        // strokes were CoreGraphics layers the size of the panel, redrawn on the
        // CPU on every frame the panel resized (open, thread pull, back). Adding
        // the group back with `.plusLighter` gives the same result as adding the
        // two strokes one by one.
    }
}

/// The rim of the island that hangs from the bezel (`IslandRim.darkRim`), as
/// layers a resize does not redraw. The straight edges are gradients and the
/// corners small pictures: when the panel changes size they move and stretch,
/// and only a change of the corner radii draws the pictures again. Drawn as
/// textures of the edges at the panel's size (`islandEdges`), all of it was
/// drawn again on every frame of every resize.
///
/// The capsule's rim is lit at the top as well (`IslandRim.fullRing`) and keeps
/// `islandEdges`.
struct IslandRimLayers: View, Animatable {
    var shape: NotchShape
    /// Whether the rim shows. Its opacity is the caller's (`fade`).
    var lit = true
    /// How long the caller's opacity takes to reach zero.
    static let fade: TimeInterval = 0.16

    var animatableData: NotchShape.AnimatableData {
        get { shape.animatableData }
        set { shape.animatableData = newValue }
    }

    var body: some View {
        Host(shape: shape, lit: lit).allowsHitTesting(false).accessibilityHidden(true)
    }

    private struct Host: NSViewRepresentable {
        let shape: NotchShape
        let lit: Bool
        func makeNSView(context: Context) -> IslandRimView { IslandRimView() }
        func updateNSView(_ view: IslandRimView, context: Context) {
            view.lit = lit
            view.shape = shape
        }
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: IslandRimView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }
    }
}

final class IslandRimView: NSView {
    /// The light on each line from the top of the island to the bottom: none,
    /// `middle` halfway down, `bottom` at the edge.
    private struct Light {
        let middle, bottom: CGFloat
        func at(_ y: CGFloat, of height: CGFloat) -> CGFloat {
            let down = max(0, min(y / max(height, 1) * 2, 2))
            return down < 1 ? middle * down : middle + (bottom - middle) * (down - 1)
        }
    }
    /// The hairline on the edge, and the soft glow inside it.
    private static let hair = Light(middle: 0.05, bottom: 0.38), glow = Light(middle: 0.025, bottom: 0.08)
    private static let hairWidth: CGFloat = 0.4, glowWidth: CGFloat = 1.2
    private static let glowInset: CGFloat = 1, glowBlur: CGFloat = 1.6
    /// How far the glow reaches from the middle of its line.
    private static let reach: CGFloat = 6
    /// How far the corner pictures go past the shape.
    private static let spill: CGFloat = 5

    var shape = NotchShape(bottomRadius: 0) {
        didSet { if shape.animatableData != oldValue.animatableData { needsDisplay = true } }
    }

    /// Off, the rim keeps following the shape until it has faded out, and is
    /// then left as it is: a closing island went on drawing it, invisible, for
    /// the rest of its spring.
    var lit = true {
        didSet {
            guard lit != oldValue else { return }
            dark?.cancel()
            dark = nil
            if lit {
                asleep = false
                needsDisplay = true
            } else {
                let sleep = DispatchWorkItem { [weak self] in self?.asleep = true }
                dark = sleep
                // Past the fade by a few frames.
                DispatchQueue.main.asyncAfter(deadline: .now() + IslandRimLayers.fade + 0.05, execute: sleep)
            }
        }
    }
    private var dark: DispatchWorkItem?
    private var asleep = false

    /// One side: the straight line and its glow, the shoulder and the corner.
    private struct Side {
        let hair = CAGradientLayer(), glow = CAGradientLayer(), across = CAGradientLayer()
        let shoulder = CAGradientLayer(), shoulderPicture = CALayer()
        let corner = CAGradientLayer(), cornerPicture = CALayer()
        var lights: [CAGradientLayer] { [hair, glow, shoulder, corner] }
    }
    private let sides = [Side(), Side()]
    /// The bottom edge between the corners: the last column of the corner's
    /// picture, stretched. As layers of its own it fell on other pixels than
    /// the corners at a height between two of them, brighter or darker.
    private let bottom = CAGradientLayer(), bottomPicture = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for side in sides {
            side.across.startPoint = CGPoint(x: 0, y: 0.5)
            side.across.endPoint = CGPoint(x: 1, y: 0.5)
            Self.profile(side.across)
            side.glow.mask = side.across
            side.shoulder.mask = side.shoulderPicture
            side.corner.mask = side.cornerPicture
        }
        bottom.mask = bottomPicture
        for layer in sides.flatMap(\.lights) + [bottom] {
            layer.compositingFilter = "plusL"
            self.layer?.addSublayer(layer)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        super.setFrameSize(size)
        if changed { needsDisplay = true }
    }

    /// Once a frame: a motion changes the size and the shape in turn, and each
    /// placed the layers and drew the corners by itself. Not in `layout()`:
    /// asking for one laid the whole window out again on each frame.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        if !asleep { place() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    private func place() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let scale = window?.backingScaleFactor ?? 2
        // The hairline as whole pixels with the same light in all.
        let line = (Self.hairWidth * scale).rounded(.up) / scale, share = Self.hairWidth / line
        let corner = CGSize(width: min(64, (size.width / 2).rounded(.down)),
                            height: min(56, (size.height / 2).rounded(.down)))
        let shoulder = CGSize(width: 15, height: min(15, size.height - corner.height))
        let straight = max(0, size.height - corner.height - shoulder.height)
        let edge = shape.topRadius
        draw(corner: corner, shoulder: shoulder, of: size, scale: scale)

        for (side, right) in zip(sides, [false, true]) {
            func put(_ layer: CAGradientLayer, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                     _ light: Light, _ strength: CGFloat = 1) {
                layer.frame = CGRect(x: right ? size.width - x - width : x, y: y, width: width, height: height)
                let bend = max(0, min((size.height / 2 - y) / max(height, 1), 1))
                layer.locations = [0, bend as NSNumber, 1]
                layer.colors = [y, y + bend * height, y + height].map {
                    CGColor(gray: 1, alpha: light.at($0, of: size.height) * strength)
                }
            }
            put(side.hair, x: edge, y: shoulder.height, width: line, height: straight, Self.hair, share)
            put(side.glow, x: edge + Self.glowInset - Self.reach, y: shoulder.height,
                width: Self.reach * 2, height: straight, Self.glow)
            side.across.frame = side.glow.bounds
            put(side.shoulder, x: 0, y: 0, width: shoulder.width, height: shoulder.height, Self.hair)
            put(side.corner, x: -Self.spill, y: size.height - corner.height,
                width: corner.width + Self.spill, height: corner.height + Self.spill, Self.hair)
        }
        bottom.frame = CGRect(x: corner.width, y: size.height - corner.height,
                              width: max(0, size.width - corner.width * 2), height: corner.height + Self.spill)
        bottom.locations = sides[0].corner.locations
        bottom.colors = sides[0].corner.colors
        bottomPicture.frame = bottom.bounds
    }

    /// What the pictures on screen were drawn for.
    private struct Drawn {
        let bottom, top: CGFloat, corner, shoulder, form: CGSize, scale: CGFloat

        /// Whether a picture for `other` would be the same to within a level of
        /// 255. The end of a spring is some twenty frames of such steps.
        func serves(_ other: Drawn) -> Bool {
            func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.005 }
            return corner == other.corner && shoulder == other.shoulder && scale == other.scale
                && near(bottom, other.bottom) && near(top, other.top)
                && near(form.width, other.form.width) && near(form.height, other.form.height)
        }
    }
    private var drawn: Drawn?

    /// Draws the left corner and shoulder, which the right side mirrors. The
    /// shape they are cut from is no larger than its corners need, so the
    /// panel's own size does not reach them.
    private func draw(corner: CGSize, shoulder: CGSize, of size: CGSize, scale: CGFloat) {
        let form = CGSize(width: min(size.width, 160), height: min(size.height, 120))
        let now = Drawn(bottom: shape.bottomRadius, top: shape.topRadius, corner: corner, shoulder: shoulder,
                        form: form, scale: scale)
        if let drawn, drawn.serves(now) { return }
        drawn = now
        // The glow is under one level of 255 up at the shoulders.
        let shoulderImage = picture(CGRect(origin: .zero, size: shoulder), of: form, scale: scale, glow: 0)
        // One picture for both lines, under the hairline's light: over a corner
        // the glow's light is an almost constant share of it.
        let middle = form.height - corner.height * 0.4
        let share = Self.glow.at(middle, of: form.height) / Self.hair.at(middle, of: form.height)
        let cornerImage = picture(CGRect(x: -Self.spill, y: form.height - corner.height,
                                         width: corner.width + Self.spill, height: corner.height + Self.spill),
                                  of: form, scale: scale, glow: share)
        bottomPicture.contents = cornerImage
        bottomPicture.contentsScale = scale
        if let columns = cornerImage?.width {
            bottomPicture.contentsRect = CGRect(x: 1 - 1 / CGFloat(columns), y: 0, width: 1 / CGFloat(columns), height: 1)
        }
        for (side, right) in zip(sides, [false, true]) {
            for (layer, image, box) in [
                (side.shoulderPicture, shoulderImage, shoulder),
                (side.cornerPicture, cornerImage,
                 CGSize(width: corner.width + Self.spill, height: corner.height + Self.spill)),
            ] {
                layer.contents = image
                layer.contentsScale = scale
                layer.transform = CATransform3DMakeScale(right ? -1 : 1, 1, 1)
                layer.bounds = CGRect(origin: .zero, size: box)
                layer.position = CGPoint(x: box.width / 2, y: box.height / 2)
            }
        }
    }

    /// The lines of a shape of `form`'s size where they cross `part`, white.
    /// No loop over the pixels here: it runs on every frame of an open.
    private func picture(_ part: CGRect, of form: CGSize, scale: CGFloat, glow: CGFloat) -> CGImage? {
        let width = Int((part.width * scale).rounded()), height = Int((part.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        let rect = CGRect(origin: .zero, size: form)
        func stroke(_ path: Path, _ lineWidth: CGFloat, in context: CGContext) {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -part.minX, y: -part.minY)
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineWidth(lineWidth)
            context.addPath(path.cgPath)
            context.strokePath()
        }
        guard let ink = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if glow > 0, let soft = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            stroke(shape.inset(by: Self.glowInset).path(in: rect), Self.glowWidth, in: soft)
            Self.blur(soft, radius: Self.glowBlur * scale)
            if let mask = soft.makeImage() {
                let whole = CGRect(x: 0, y: 0, width: width, height: height)
                ink.saveGState()
                ink.clip(to: whole, mask: mask)
                ink.setFillColor(gray: 1, alpha: glow)
                ink.fill(whole)
                ink.restoreGState()
                ink.setBlendMode(.plusLighter)
            }
        }
        stroke(shape.inset(by: Self.hairWidth / 2).path(in: rect), Self.hairWidth, in: ink)
        return ink.makeImage()
    }

    /// A Gaussian of `radius` pixels over a grey picture.
    private static func blur(_ context: CGContext, radius: CGFloat) {
        guard let data = context.data else { return }
        let half = Int((radius * 3).rounded(.up))
        var kernel = (-half...half).map { Float(exp(-Double($0 * $0) / Double(2 * radius * radius))) }
        let sum = kernel.reduce(0, +)
        for i in kernel.indices { kernel[i] /= sum }
        let row = context.bytesPerRow, height = context.height
        guard let copy = malloc(row * height) else { return }
        defer { free(copy) }
        memcpy(copy, data, row * height)
        var from = vImage_Buffer(data: copy, height: vImagePixelCount(height),
                                 width: vImagePixelCount(context.width), rowBytes: row)
        var to = vImage_Buffer(data: data, height: from.height, width: from.width, rowBytes: row)
        vImageSepConvolve_Planar8(&from, &to, nil, 0, 0, kernel, UInt32(kernel.count),
                                  kernel, UInt32(kernel.count), 0, 0, vImage_Flags(kvImageEdgeExtend))
    }

    /// The glow across its line, `reach` to each side of the middle: the line's
    /// width under the blur.
    private static func profile(_ layer: CAGradientLayer) {
        let places: [CGFloat] = [0, 0.15, 0.25, 0.32, 0.4, 0.5, 0.6, 0.68, 0.75, 0.85, 1]
        let spread = glowBlur * 2.0.squareRoot()
        layer.locations = places.map { $0 as NSNumber }
        layer.colors = places.map { place in
            let x = (place * 2 - 1) * reach
            let light = (erf((x + glowWidth / 2) / spread) - erf((x - glowWidth / 2) / spread)) / 2
            return CGColor(gray: 1, alpha: light)
        }
    }
}

extension View {
    /// Apply genuine system Liquid Glass on macOS 26+, with a graceful blurred
    /// fallback on older systems. We use the **high-transparency** `.clear`
    /// variant so the wallpaper / app icons refract strongly through the whole
    /// slab (the iOS Control-Center look); our own even dark veil supplies the
    /// smoked tint and keeps text legible. Reused by the quick-tools popover so it
    /// shares the panel's glass instead of an opaque slab.
    /// The glass level chosen in Settings applies here, for every surface:
    /// lighter tint toward clear, a plain fill under Reduce Transparency.
    func nativeGlass<S: Shape>(in shape: S, tintOpacity: Double = GlassMaterial.bakedTint,
                               tint: Color = .black, frosted: Bool = false) -> some View {
        modifier(NativeGlass(shape: shape, tintOpacity: tintOpacity, tint: tint, frosted: frosted))
    }
}

private struct NativeGlass<S: Shape>: ViewModifier {
    let shape: S
    let tintOpacity: Double
    let tint: Color
    let frosted: Bool
    @ObservedObject private var look = AppearanceStore.shared
    @ObservedObject private var glass = GlassStore.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        // Callers say black or white glass; the accent says which black or white.
        let body = tint == .white ? GlassMaterial.mist : tint == .black ? GlassMaterial.smoke : tint
        let fill = tint == .white ? GlassMaterial.opaqueLight : GlassMaterial.opaqueDark
        if glass.level.isOpaque {
            content.background(shape.fill(fill))
        } else if #available(macOS 26.0, *) {
            // The tint bakes the panel's BASE darkening into the glass material
            // itself instead of leaving it all to the SwiftUI veil above. The
            // system renders the glass in its own backdrop layer whose geometry
            // animates out of sync with SwiftUI's per-frame spring layout (the
            // window server interpolates it independently) — during the open
            // spring, slivers of glass routinely escape the veil along the
            // growing edges. A tinted material can never desync from itself, so
            // an escaped sliver now reads as the same smoked glass as the panel
            // body instead of a bright unveiled band. `darkVeil` subtracts this
            // tint from its own stops so the settled look is unchanged.
            // `frosted`: the blurred `.regular` glass, for the light card,
            // where the `.clear` glass's refraction showed through the text.
            content
                .glassEffect((frosted ? Glass.regular : Glass.clear)
                                    .tint(body.opacity(tintOpacity * glass.level.tintScale)), in: shape)
        } else {
            content
                .background(LegacyGlassBackdrop(light: tint == .white).clipShape(shape))
        }
    }
}

/// Pre-macOS 26 fallback: an `NSVisualEffectView` dark blur (best we can do
/// without the native Liquid Glass material).
struct LegacyGlassBackdrop: NSViewRepresentable {
    var light = false
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: light ? .vibrantLight : .vibrantDark)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: light ? .vibrantLight : .vibrantDark)
    }
}

/// One message of the menu bar chat (`MenuBarChat`), which has no panel
/// behind it: the floating card's own glass (`GlassMaterial` with `floating`),
/// dark at the top and lighter toward the bottom, with the island's lit rim.
/// `tint` colours it (the user's own messages wear Ask blue, as they do on the
/// panel).
/// What a message bubble's glass sits on, inside a scrolling list. Set there,
/// the glass is a fixed fill instead of the system glass: system glass samples
/// and blurs what is behind it, and every bubble on screen re-rendered that on
/// every scroll frame (33 ms a frame with a long thread in the Notchi window,
/// 4.7 ms with a fill). The veil, gloss and rim above it are unchanged.
enum ChatGlassStatic {
    /// The Notchi window: its own background is behind the bubbles.
    case window
    /// The menu bar card: the desktop is behind the bubbles, so the fill is
    /// denser, to keep the text readable on any wallpaper.
    case card
    /// The notch's thread: the panel's faint fill and hairline
    /// (`AnswerBubbleBackground`, `QuestionBubbleBackground`), not glass.
    case panel
}

private struct ChatGlassStaticKey: EnvironmentKey {
    static let defaultValue: ChatGlassStatic? = nil
}

private struct InNotchiWindowKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// In the Notchi window or on a page over it. Its light background is
    /// plain and nearly white, so light mode draws the surfaces there flat: a
    /// grey hairline and a short shadow, without the gloss, white rim and
    /// bevel that hold an edge over a wallpaper.
    var inNotchiWindow: Bool {
        get { self[InNotchiWindowKey.self] }
        set { self[InNotchiWindowKey.self] = newValue }
    }
}

extension EnvironmentValues {
    var chatGlassStatic: ChatGlassStatic? {
        get { self[ChatGlassStaticKey.self] }
        set { self[ChatGlassStaticKey.self] = newValue }
    }
}

extension GlassMaterial {
    /// The colours the glass is made of, from the accent chosen in Settings.
    /// Black and white in the original look.
    /// `smoke(_:)` and `mist(_:)` are the veils over it. A coloured glass is
    /// smoked slightly darker, so a white page behind does not grey its hue.
    static func smoke(_ opacity: Double) -> Color { smoke.opacity(dense(opacity)) }
    static func mist(_ opacity: Double) -> Color { mist.opacity(dense(opacity)) }
    private static func dense(_ opacity: Double) -> Double {
        guard opacity > 0 else { return opacity }
        // The share of light each veil lets through, next to its own opacity.
        // Toward Smoked it drops, but never to 0: the glass stays see-through.
        let level = GlassStore.shared.level
        let through = AppearanceStore.shared.palette.isOriginal ? level.lerp(1, 1, 0.55) : level.lerp(1, 0.7, 0.38)
        return 1 - (1 - opacity) * through
    }
    static var smoke: Color { Color(nsColor: AppearanceStore.shared.palette.smoke) }
    static var mist: Color { Color(nsColor: AppearanceStore.shared.palette.mist) }
    /// The plain fills drawn in place of glass at `GlassLevel.opaque`.
    static var opaqueDark: Color { Color(nsColor: AppearanceStore.shared.palette.solidDark) }
    static var opaqueLight: Color { Color(nsColor: AppearanceStore.shared.palette.solidLight) }

    /// The fill that stands in for the system glass (`ChatGlassStatic`): the
    /// glass's own tint (`bakedTint`) over the light it lets through. On the
    /// card the desktop's blur is under it (`StaticGlassSnapshot.LayerView`),
    /// so the fill is the tint alone and the wallpaper shows through as it
    /// did through the system glass.
    static func staticFill(_ backdrop: ChatGlassStatic, light: Bool, glass: GlassLevel) -> Color {
        let palette = AppearanceStore.shared.palette
        if glass.isOpaque { return light ? opaqueLight : opaqueDark }
        let base: (color: NSColor, alpha: Double)
        switch (backdrop, light) {
        case (.window, true):  base = (palette.mist, 0.9)
        case (.window, false): base = (palette.raisedDark, 0.55)
        case (.card, _):
            if #available(macOS 26.0, *) { return .clear }
            base = (light ? palette.mist : palette.smoke, 0.46)
        case (.panel, _): return .clear
        }
        return Color(nsColor: base.color).opacity(base.alpha)
    }
}

struct SmokedGlassSurface: ViewModifier {
    var radius: CGFloat
    var tint: Color? = nil
    /// Below 1 the glass is fading in or out under its content.
    var opacity: Double = 1
    @Environment(\.colorScheme) private var colorScheme
    /// Set inside a scrolling message list: the glass is a picture there
    /// (`StaticGlassSnapshot`).
    @Environment(\.chatGlassStatic) private var staticGlass

    func body(content: Content) -> some View {
        content.background {
            Group {
                if let staticGlass {
                    StaticGlassSnapshot(radius: radius, tint: tint, backdrop: staticGlass, scheme: colorScheme)
                } else {
                    SmokedGlassDrawing(radius: radius, tint: tint)
                }
            }
            .opacity(opacity)
            .allowsHitTesting(false)
        }
    }
}

/// The smoked glass itself: the floating card's material cut to the bubble,
/// its tint, rim and (light mode) shadow.
struct SmokedGlassDrawing: View {
    var radius: CGFloat
    var tint: Color? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatGlassStatic) private var staticGlass

    /// On macOS 26 light-mode cards, `StaticGlassSnapshot.LayerView` places
    /// the real `NSGlassEffectView` at z = 0 and draws the shadow at z = -1
    /// behind it; painting `LightGlassShadow` into the z = 1 bitmap would put
    /// its 10% black fill ON TOP of the glass.
    private var drawsOwnShadow: Bool {
        if #available(macOS 26.0, *), staticGlass == .card, colorScheme == .light {
            return false
        }
        return true
    }

    var body: some View {
        let shape = NotchShape(bottomRadius: radius, topCornerRadius: radius)
        ZStack {
            GlassMaterial(bottomRadius: radius,
                          topCornerRadius: radius,
                          expanded: true,
                          cameraZone: 0,
                          sweepsOnOpen: false,
                          floating: true)
            // Lighter on white glass, where 0.25 read as a deep blue.
            if let tint { shape.fill(AppearanceStore.shared.palette.wash(tint, colorScheme == .light ? 0.14 : 0.25)) }
        }
        .clipShape(shape)
        .overlay(IslandRim(shape: shape))
        .background { if drawsOwnShadow { LightGlassShadow(shape: shape) } }
    }
}

// MARK: - The glass as a picture, in a scrolling list
//
// Drawn live, each bubble's glass is a masked, composited group (the
// material's bottom fade) with a rim flattened by `.drawingGroup()`: SwiftUI
// renders the rim with Metal on the main thread when the bubble is built, and
// the window server composites the masked group off screen on every frame the
// list moves. With a long thread on screen that was most of SwiftUI's drawing
// time and seconds of window-server CPU per scroll.
//
// In a list (`chatGlassStatic` set) the glass depends on nothing behind it,
// only on the bubble's size: it is drawn once by the same views
// (`SmokedGlassDrawing`) into a bitmap, and a plain layer shows the bitmap. A
// scroll moves a picture. While the size is still changing (a bubble growing)
// the last picture is stretched, its corners kept whole, and drawn again once
// the size holds.

struct StaticGlassSnapshot: NSViewRepresentable {
    var radius: CGFloat
    var tint: Color?
    var backdrop: ChatGlassStatic
    var scheme: ColorScheme
    @ObservedObject private var look = AppearanceStore.shared

    init(radius: CGFloat, tint: Color?, backdrop: ChatGlassStatic, scheme: ColorScheme) {
        self.radius = radius
        self.tint = tint
        self.backdrop = backdrop
        self.scheme = scheme
    }

    struct Inputs: Equatable {
        var radius: CGFloat
        var tint: Color?
        var backdrop: ChatGlassStatic
        var scheme: ColorScheme
        /// The accent the picture was drawn with.
        var look: AppearanceStore.Look
    }

    final class LayerView: NSView {
        var inputs: Inputs? { didSet { if inputs != oldValue { needsLayout = true } } }
        private let picture = CALayer()
        /// On the card: the desktop behind the window, blurred by the window
        /// server, under the picture. Moving it costs the app nothing.
        private var blur: NSVisualEffectView?
        private var lightGlassClip: NSView?
        private var lightGlass: NSView?
        private let lightShadow = CALayer()
        private var blurShape: (radius: CGFloat, light: Bool, look: AppearanceStore.Look, level: GlassLevel)?
        /// `width`: the picture's own, without the margin (`pictureWidth`).
        private var drawn: (inputs: Inputs, level: GlassLevel, size: CGSize, width: CGFloat, scale: CGFloat)?
        /// Follows the glass slider once it holds still: a picture per bubble
        /// is too slow for every step of a drag.
        private var level = GlassStore.shared.settled
        private var lastDraw: CFTimeInterval = 0
        private var redrawQueued = false
        /// The picture's pixels, in a surface of the view's own, so that the
        /// system may have the memory while nobody sees the bubble (`park`).
        private var surface: IOSurface?
        private var parked = false
        /// Room around the bubble for its shadow: the light-mode glass's (blur
        /// 2.5, 1 pt down), or the panel's (blur 8, 3 pt down).
        private var margin: CGFloat { inputs?.backdrop == .panel ? 24 : 5 }
        /// Sizes changing faster than this are stretched, then drawn once settled.
        private static let settle: CFTimeInterval = 0.15

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
            lightShadow.zPosition = -1
            lightShadow.isHidden = true
            lightShadow.shadowColor = NSColor.black.cgColor
            lightShadow.shadowOpacity = 0.10
            lightShadow.shadowRadius = 2.5
            lightShadow.shadowOffset = CGSize(width: 0, height: 1)
            lightShadow.actions = ["bounds": NSNull(), "position": NSNull(),
                                   "shadowPath": NSNull(), "hidden": NSNull()]
            layer?.addSublayer(lightShadow)
            picture.zPosition = 1
            picture.contentsGravity = .resize
            picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                               "contentsCenter": NSNull()]
            layer?.addSublayer(picture)
            NotificationCenter.default.addObserver(self, selector: #selector(glassLevelSettled),
                                                   name: .glassLevelSettled, object: nil)
        }

        @objc private func glassLevelSettled() {
            guard level != GlassStore.shared.settled else { return }
            level = GlassStore.shared.settled
            needsLayout = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let m = margin
            picture.frame = bounds.insetBy(dx: -m, dy: -m)
            guard let inputs, bounds.width > 0, bounds.height > 0 else { return }
            placeBlur(inputs)
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            if let drawn, drawn.inputs == inputs, drawn.level == level, drawn.size == bounds.size, drawn.scale == scale { return }
            let now = CACurrentMediaTime()
            // Only wider or narrower, and the picture serves any width.
            if let drawn, drawn.inputs == inputs, drawn.level == level, drawn.scale == scale,
               drawn.size.height == bounds.height, drawn.width < drawn.size.width,
               Self.pictureWidth(inputs, bounds.width, scale: scale) == drawn.width {
                self.drawn?.size = bounds.size
                return
            }
            // Growing: stretch what there is, keeping the corners, and draw
            // again when the size holds.
            if let drawn, drawn.inputs == inputs, drawn.level == level, drawn.scale == scale, now - lastDraw < Self.settle {
                let total = CGSize(width: drawn.width + 2 * m, height: drawn.size.height + 2 * m)
                let corner = min(inputs.radius + m + 2, min(total.width, total.height) / 2 - 1)
                picture.contentsCenter = CGRect(x: corner / total.width, y: corner / total.height,
                                                width: max(0, 1 - 2 * corner / total.width),
                                                height: max(0, 1 - 2 * corner / total.height))
                queueRedraw()
                return
            }
            // Off screen while the list moves: when a frame has time for it.
            if drawn == nil, let list = enclosingScrollView?.documentView as? MessageTable.Document,
               list.coordinator?.drawsLater(self) == true { return }
            benchTime("glass") { draw(inputs, scale: scale) }
        }

        /// The picture rendered ahead whose pixels are being copied to a
        /// surface off the main thread: half of what a picture costs.
        private var filling: CGImage?
        private static let fills = DispatchQueue(label: "notch.bubble-glass", qos: .userInteractive)
        var isFilling: Bool { filling != nil }
        /// The picture is on the layer.
        var isDrawn: Bool { drawn != nil && filling == nil }

        #if DEBUG
        var showsPicture: Bool { picture.contents != nil }
        #endif

        /// `drawNow` for a bubble still off screen.
        func drawAhead() {
            guard drawn == nil, let inputs, bounds.width > 0, bounds.height > 0 else { return }
            benchTime("glass") {
                draw(inputs, scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, ahead: true)
            }
        }

        private func fill(from image: CGImage) {
            filling = image
            Self.fills.async { [weak self] in
                let made = Self.surface(image)
                DispatchQueue.main.async {
                    guard let self, self.filling === image else { return }
                    self.filling = nil
                    self.surface = made
                    self.parked = false
                    self.picture.contents = made ?? image
                }
            }
        }

        /// A picture `layout` left for later (`MessageTable.Coordinator.drawsLater`).
        func drawNow() {
            // In view before its surface is ready: the image itself, until it is.
            if let filling { picture.contents = filling; return }
            guard drawn == nil, let inputs, bounds.width > 0, bounds.height > 0 else { return }
            benchTime("glass") {
                draw(inputs, scale: window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
            }
        }

        /// The bubble is far off screen, or its list is closed: its pixels
        /// stay, but the system may take the memory when it needs it, and it
        /// does not count as the app's. Loom parks its idle images the same
        /// way (`LoomPurgeableImages`). A long list held 100 MB of these.
        func park() {
            guard !parked, let surface else { return }
            parked = true
            picture.contents = nil
            surface.setPurgeable(.purgeableVolatile, oldState: nil)
        }

        /// Back near the screen: the same pixels, or drawn again if the system
        /// took them.
        func unpark() {
            guard parked, let surface else { return }
            parked = false
            var was: IOSurfacePurgeabilityState = []
            surface.setPurgeable([], oldState: &was)
            if was == .purgeableEmpty {
                self.surface = nil
                drawn = nil
                needsLayout = true
            } else {
                picture.contents = surface
            }
        }

        /// `image` in a surface that can be parked. The same bytes, reordered
        /// to the layer's own format.
        private nonisolated static func surface(_ image: CGImage) -> IOSurface? {
            guard image.bitsPerPixel == 32, let space = image.colorSpace, space.model == .rgb,
                  let surface = IOSurface(properties: [.width: image.width, .height: image.height,
                                                       .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA])
            else { return nil }
            surface.lock(options: [], seed: nil)
            defer { surface.unlock(options: [], seed: nil) }
            guard let context = CGContext(data: surface.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                              | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            if let list = space.copyPropertyList() {
                IOSurfaceSetValue(surface as IOSurfaceRef, kIOSurfaceColorSpace, list)
            }
            return surface
        }

        private func placeBlur(_ inputs: Inputs) {
            guard inputs.backdrop == .card else {
                blur?.removeFromSuperview()
                blur = nil
                lightGlassClip?.removeFromSuperview()
                lightGlassClip = nil
                lightGlass = nil
                lightShadow.isHidden = true
                blurShape = nil
                return
            }
            let light = inputs.scheme == .light
            let radius = min(inputs.radius, min(bounds.width, bounds.height) / 2)
            if #available(macOS 26.0, *) {
                blur?.removeFromSuperview()
                blur = nil
                let clip = lightGlassClip ?? {
                    let container = NSView(frame: bounds)
                    container.wantsLayer = true
                    container.layer?.masksToBounds = true
                    container.layer?.cornerCurve = .continuous
                    container.layer?.zPosition = 0
                    let v = NSGlassEffectView(frame: container.bounds)
                    v.autoresizingMask = [.width, .height]
                    container.addSubview(v)
                    addSubview(container)
                    lightGlassClip = container
                    lightGlass = v
                    return container
                }()
                clip.frame = bounds
                lightGlass?.frame = clip.bounds
                lightShadow.isHidden = !light
                if light {
                    lightShadow.frame = bounds
                    lightShadow.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius,
                                                    cornerHeight: radius, transform: nil)
                }
                if blurShape?.radius != radius || blurShape?.light != light || blurShape?.look != inputs.look
                    || blurShape?.level != level {
                    clip.layer?.cornerRadius = radius
                    if let glass = lightGlass as? NSGlassEffectView {
                        let palette = AppearanceStore.shared.palette
                        glass.style = light ? .regular : .clear
                        glass.tintColor = (light ? palette.mist : palette.smoke)
                            .withAlphaComponent(GlassMaterial.bakedTint * level.tintScale)
                        glass.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                        glass.cornerRadius = radius
                    }
                    blurShape = (radius, light, inputs.look, level)
                }
                return
            }
            lightGlassClip?.removeFromSuperview()
            lightGlassClip = nil
            lightGlass = nil
            lightShadow.isHidden = true
            let view = blur ?? {
                let v = NSVisualEffectView(frame: bounds)
                v.blendingMode = .behindWindow
                v.state = .active
                v.material = .hudWindow
                v.wantsLayer = true
                v.layer?.zPosition = 0
                addSubview(v)
                blur = v
                return v
            }()
            view.frame = bounds
            if blurShape?.radius != radius || blurShape?.light != light || blurShape?.look != inputs.look
                    || blurShape?.level != level {
                view.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                view.material = light ? .popover : .hudWindow
                view.maskImage = Self.roundedMask(radius: radius)
                blurShape = (radius, light, inputs.look, level)
            }
        }

        /// A stretchable rounded rect for `NSVisualEffectView.maskImage`.
        private static func roundedMask(radius: CGFloat) -> NSImage {
            let edge = radius * 2 + 1
            let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            image.resizingMode = .stretch
            return image
        }

        private func queueRedraw() {
            guard !redrawQueued else { return }
            redrawQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
                guard let self else { return }
                self.redrawQueued = false
                self.lastDraw = 0
                self.needsLayout = true
            }
        }

        @ViewBuilder
        private func drawing(_ inputs: Inputs) -> some View {
            let shape = RoundedRectangle(cornerRadius: inputs.radius, style: .continuous)
            if inputs.backdrop != .panel {
                SmokedGlassDrawing(radius: inputs.radius, tint: inputs.tint)
            } else if let tint = inputs.tint {
                QuestionBubbleBackground(shape: shape, tint: tint)
            } else {
                AnswerBubbleBackground(shape: shape)
            }
        }

        /// How wide a picture a bubble `width` wide needs. The panel's fill
        /// (`AnswerBubbleBackground`, `QuestionBubbleBackground`) changes only
        /// from top to bottom: between its corners every column of pixels is
        /// the same, so one narrow picture stretched there is the full one, at
        /// a fraction of its memory. The smoked glass has a diagonal gloss and
        /// needs its full width.
        private static func pictureWidth(_ inputs: Inputs, _ width: CGFloat, scale: CGFloat) -> CGFloat {
            // Off the pixel grid the right corner would land between pixels.
            guard inputs.backdrop == .panel, (width * scale).rounded() == width * scale else { return width }
            return min(width, 2 * sliceEdge(inputs) + 2)
        }

        /// The part at each side that is not the same all along: a continuous
        /// corner's reach (1.53 radii) and the shadow's blur.
        private static func sliceEdge(_ inputs: Inputs) -> CGFloat { (inputs.radius * 1.6).rounded(.up) + 24 }

        private func draw(_ inputs: Inputs, scale: CGFloat, ahead: Bool = false) {
            let m = margin
            let size = CGSize(width: Self.pictureWidth(inputs, bounds.width, scale: scale), height: bounds.height)
            let view = drawing(inputs)
                .frame(width: size.width, height: size.height)
                .padding(m)
                .environment(\.colorScheme, inputs.scheme)
                .environment(\.chatGlassStatic, inputs.backdrop)
                .environment(\.inNotchiWindow, inputs.backdrop == .window)
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            renderer.isOpaque = false
            #if DEBUG
            BenchCount.hit("glassDrawn")
            if let drawn { BenchCount.hit(drawn.size != bounds.size ? "glassAgainSize" : drawn.inputs != inputs ? "glassAgainInputs" : "glassAgainOther") }
            #endif
            // The renderer's textures go now, not when the app next takes an
            // event: a scroll draws dozens of these.
            autoreleasepool {
                let image = renderer.cgImage
                filling = nil
                if ahead, let image { fill(from: image); return }
                surface = image.flatMap(Self.surface)
                parked = false
                picture.contents = surface ?? image
            }
            picture.contentsScale = scale
            if size.width < bounds.width {
                let total = size.width + 2 * m
                picture.contentsCenter = CGRect(x: (total / 2 - 0.5) / total, y: 0, width: 1 / total, height: 1)
            } else {
                picture.contentsCenter = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            drawn = (inputs, level, bounds.size, size.width, scale)
            lastDraw = CACurrentMediaTime()
        }
    }

    func makeNSView(context: Context) -> LayerView { LayerView(frame: .zero) }

    func updateNSView(_ view: LayerView, context: Context) {
        view.inputs = Inputs(radius: radius, tint: tint, backdrop: backdrop, scheme: scheme, look: look.look)
    }
}

/// A faint drop shadow under the floating card's glass in light mode, so a
/// white bubble sits above the wallpaper. Nothing in dark mode.
struct LightGlassShadow<S: Shape>: View {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow

    var body: some View {
        if colorScheme == .light, inWindow {
            // Only outside the shape: under the see-through fill it greyed the
            // whole bubble.
            shape
                .fill(Color.black.opacity(0.05))
                .blur(radius: 2)
                .offset(y: 1)
                .overlay { shape.fill(.black).blendMode(.destinationOut) }
                .compositingGroup()
                .allowsHitTesting(false)
        } else if colorScheme == .light {
            shape
                .fill(Color.black.opacity(0.10))
                // Within the chat's 6 pt gutter: the scroll view clips
                // anything wider, which showed as a cut-off grey band.
                .blur(radius: 2.5)
                .offset(y: 1)
                .allowsHitTesting(false)
        }
    }
}

extension View {
    func smokedGlass(radius: CGFloat, tint: Color? = nil, opacity: Double = 1) -> some View {
        modifier(SmokedGlassSurface(radius: radius, tint: tint, opacity: opacity))
    }
}

/// The system's light or dark appearance. The notch windows are pinned to dark
/// Aqua, so their own `colorScheme` never changes; the floating card reads this
/// instead and follows the system.
final class SystemAppearance: ObservableObject {
    static let shared = SystemAppearance()
    @Published private(set) var isDark: Bool
    private var observation: NSKeyValueObservation?

    private init() {
        isDark = Self.read()
        observation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                let dark = Self.read()
                if self?.isDark != dark { self?.isDark = dark }
            }
        }
    }

    private static func read() -> Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    var colorScheme: ColorScheme { isDark ? .dark : .light }
}


