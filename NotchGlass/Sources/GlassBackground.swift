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
        // Plain convex top corners: the floating card, and the resting capsule.
        // While the capsule opens into the notch both radii are live, and the
        // path below carries the corner from convex to concave without a jump.
        if topCornerRadius > 0, topRadius <= 0.01 {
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
        let tc = max(0, min(topCornerRadius, min(rect.width / 2, rect.height) / 2))
        // How far down the side the top corner's curve ends.
        let drop = abs(tr - tc)
        // The shoulders curve in from the rect's own top — which IS the screen's
        // visible edge: the island's black bleeds above it via a negative top
        // padding, so the drawn form starts higher than this box does.
        let flareY = rect.minY
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + tc, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - tc, y: rect.minY))
        // Top-right shoulder: the quarter-turn into the body's right edge,
        // concave for the flare, convex for a capsule's rounded top.
        p.addLine(to: CGPoint(x: rect.maxX - tc, y: flareY))
        if drop > 0 {
            p.addQuadCurve(to: CGPoint(x: rect.maxX - tr, y: flareY + drop),
                           control: CGPoint(x: rect.maxX - tr, y: flareY))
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
        if drop > 0 {
            p.addQuadCurve(to: CGPoint(x: rect.minX + tc, y: flareY),
                           control: CGPoint(x: rect.minX + tr, y: flareY))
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

    /// Into the notch: done in the first 0.1s of the open, so the growing
    /// panel is dark from the start. Back to the capsule: the island has
    /// already closed into the resting notch (`NotchIsland.syncCapsule`).
    static func capsuleFade(toCapsule: Bool) -> Animation {
        toCapsule ? .easeInOut(duration: 0.3).delay(0.12) : .easeOut(duration: 0.1)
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

    /// The floating card follows the system's appearance (`SystemAppearance`):
    /// in light mode its glass is white and its ink dark. The island stays dark.
    @Environment(\.colorScheme) private var colorScheme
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
        return max(0, (target - GlassMaterial.bakedTint) / (1 - GlassMaterial.bakedTint))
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
            shape.fill(.clear).nativeGlass(in: shape, tint: light ? .white : .black,
                                           frosted: light)
            darkVeil
            // The raking diagonal gloss over the lower body — pure gradient
            // (no offscreen `.drawingGroup()` IOSurface), faded in when open.
            if expanded {
                diagonalGloss(shape)
            }
            // No camera zone on the floating card; with a zero zone the cap
            // would still paint its 46pt fade across the top.
            if cameraZone > 0, capsuleAmount < 1 {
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
                    shape.fill(.black).opacity(expanded && !light ? 0 : 1)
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
            let glassBody = 0.82

            ZStack {
                // The capsule's veil: one even tint, no camera zone to fuse with.
                if capsuleAmount > 0 {
                    Color.black.opacity(veilAlpha(GlassMaterial.capsuleRestTint))
                        .opacity(capsuleAmount)
                        .animation(Self.capsuleFade(toCapsule: capsuleAmount > 0), value: capsuleAmount)
                }
                Group {
                if expanded, light {
                    // Light mode: white glass, denser at the top.
                    LinearGradient(
                        colors: [.white.opacity(veilAlpha(GlassMaterial.lightTopTint)),
                                 .white.opacity(veilAlpha(GlassMaterial.lightBottomTint))],
                        startPoint: .top, endPoint: .bottom
                    )
                } else if expanded, floating {
                    // No camera zone to hold black: the body tint eases from
                    // the top toward a lighter bottom.
                    LinearGradient(
                        colors: [.black.opacity(veilAlpha(glassBody)),
                                 .black.opacity(veilAlpha(GlassMaterial.floatingBottomTint))],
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
                            .init(color: .black.opacity(veilAlpha(glassBody)),    location: meltEnd),
                            .init(color: .black.opacity(veilAlpha(glassBody)),    location: 1.0),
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
struct IslandRim: View, Animatable {
    var shape: NotchShape
    /// The glass capsule: it touches no bezel, so the rim runs all the way
    /// round, lit at the top as well as the bottom.
    /// 0 to 1; animatable so the top light fades in and out with the morph.
    var fullRing: CGFloat = 0

    var animatableData: CGFloat {
        get { fullRing }
        set { fullRing = newValue }
    }
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .light {
            lightRim
        } else {
            darkRim
        }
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
        .drawingGroup()
        .allowsHitTesting(false)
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
        // Rendered as one GPU texture. Unflattened, the two gradient strokes were
        // CoreGraphics layers the size of the panel, redrawn on the CPU on every
        // frame the panel resized (open, thread pull, back). Adding the group
        // back with `.plusLighter` gives the same result as adding the two
        // strokes one by one.
        .drawingGroup()
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Apply genuine system Liquid Glass on macOS 26+, with a graceful blurred
    /// fallback on older systems. We use the **high-transparency** `.clear`
    /// variant so the wallpaper / app icons refract strongly through the whole
    /// slab (the iOS Control-Center look); our own even dark veil supplies the
    /// smoked tint and keeps text legible. Reused by the quick-tools popover so it
    /// shares the panel's glass instead of an opaque slab.
    @ViewBuilder
    func nativeGlass<S: Shape>(in shape: S, tintOpacity: Double = GlassMaterial.bakedTint,
                               tint: Color = .black, frosted: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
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
            self.glassEffect((frosted ? Glass.regular : Glass.clear)
                                .tint(tint.opacity(tintOpacity)), in: shape)
        } else {
            self.background(LegacyGlassBackdrop(light: tint == .white).clipShape(shape))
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
struct SmokedGlassSurface: ViewModifier {
    var radius: CGFloat
    var tint: Color? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatGlassCulled) private var culled

    func body(content: Content) -> some View {
        let shape = NotchShape(bottomRadius: radius, topCornerRadius: radius)
        content.background {
            if !culled {
            ZStack {
                GlassMaterial(bottomRadius: radius,
                              topCornerRadius: radius,
                              expanded: true,
                              cameraZone: 0,
                              sweepsOnOpen: false,
                              floating: true)
                // Lighter on white glass, where 0.25 read as a deep blue.
                if let tint { shape.fill(tint.opacity(colorScheme == .light ? 0.14 : 0.25)) }
            }
            .clipShape(shape)
            .overlay(IslandRim(shape: shape))
            .background(LightGlassShadow(shape: shape))
            .allowsHitTesting(false)
            }
        }
    }
}

/// A faint drop shadow under the floating card's glass in light mode, so a
/// white bubble sits above the wallpaper. Nothing in dark mode.
struct LightGlassShadow<S: Shape>: View {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .light {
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
    func smokedGlass(radius: CGFloat, tint: Color? = nil) -> some View {
        modifier(SmokedGlassSurface(radius: radius, tint: tint))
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

