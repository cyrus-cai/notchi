import AppKit
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import simd

// ============================================================================
// Liquid Glass UI — Tier 3 Components (Verbatim 1:1 Swift + Metal Port)
//
// 1. LiquidGlassBadge      <- glass-badge.tsx (marquee text bent by glass rim, hover 3.5x speed)
// 2. LiquidGlassAccordion  <- glass-accordion.tsx (pills & bouncy tiles spring)
// 3. LiquidGlassCard       <- glass-card.tsx (static radial bend + 2-layer shadow)
// 4. LiquidGlassDialog     <- glass-dialog.tsx (spring 0.92->1.09->1 entrance over dimmed scrim)
// 5. LiquidGlassSweep      <- glass-sweep.ts (Distortion Waves Metal shader page transition)
// ============================================================================

private struct LGCanvasHost3: NSViewRepresentable {
    let configure: (LiquidGlassSurfaceView) -> Void

    func makeNSView(context: Context) -> LiquidGlassSurfaceView {
        let v = LiquidGlassSurfaceView(mode: .engine)
        v.softensLight = context.environment.inNotchiWindow
        configure(v)
        return v
    }

    func updateNSView(_ nsView: LiquidGlassSurfaceView, context: Context) {
        nsView.softensLight = context.environment.inNotchiWindow
        configure(nsView)
        nsView.invalidate()
    }
}

// MARK: - 1. GlassBadge (glass-badge.tsx)

/// Marquee text + colored square dot drawn onto `bg` beneath the glass lens so the
/// rim refracts and bends every letter as it flows through. Hovering accelerates 3.5×.
struct LiquidGlassBadge: View {
    var text: String
    var dotColor: NSColor = AppearanceStore.shared.palette.control
    var height: Double = 20

    // Verbatim constants from glass-badge.tsx
    private static let optionUnits: Double = 80
    private static let opticsScale: Double = (optionUnits * 1.35) / 120.0
    private static let baseSpeed: Double = 24 // pt/s
    private static let hoverSpeed: Double = 3.5
    private static let pad: Double = 8

    @StateObject private var sim = BadgeSim()
    @State private var hovering = false

    final class BadgeSim: ObservableObject {
        var offset: Double = 0
        var speed = LGSpring(x: 1, v: 0)
        var hovered = false
        weak var surface: LiquidGlassSurfaceView?
    }

    var body: some View {
        let pillW = max(Double(text.count) * 7.2 + 22, 46)
        Color.clear
            .frame(width: pillW, height: height)
            .overlay(alignment: .topLeading) {
                LGCanvasHost3 { view in
                    sim.surface = view
                    sim.hovered = hovering
                    let label = text
                    let dot = dotColor
                    let wPt = pillW
                    let hPt = height

                    view.cursorLightEnabled = true
                    view.onStep = { [weak sim] dt, reduced in
                        guard let s = sim else { return false }
                        if reduced { return false }
                        _ = lgStepSpring(&s.speed, target: s.hovered ? Self.hoverSpeed : 1.0, omega: 10, zeta: 1, dt: dt)
                        s.offset += Self.baseSpeed * s.speed.x * dt
                        return true
                    }
                    view.onDrawEngine = { [weak sim] bg, _, tokens, isDark, _ in
                        guard let s = sim else { return nil }
                        let unit = max(hPt / Self.optionUnits, 0.05)

                        // Clip to pill and draw scrolling marquee text + dot onto `bg`
                        bg.saveGState()
                        lgDrawRoundRect(bg, x: CGFloat(Self.pad), y: CGFloat(Self.pad), w: CGFloat(wPt), h: CGFloat(hPt), r: CGFloat(hPt / 2))
                        bg.clip()
                        bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.08 : 0.06).cgColor)
                        bg.fill(CGRect(x: Self.pad, y: Self.pad, width: wPt, height: hPt))

                        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
                        let textCol = NSColor(white: isDark ? 1 : 0, alpha: 0.90)
                        let attr = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: textCol])
                        let sz = attr.size()
                        let dotSize: CGFloat = 4
                        let gap: CGFloat = 7
                        let stride = Double(sz.width + dotSize + gap * 2)
                        let scroll = s.offset.truncatingRemainder(dividingBy: max(stride, 1))
                        let cy = CGFloat(Self.pad + hPt / 2)

                        var x = Self.pad - scroll
                        while x < Self.pad + wPt + stride {
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = NSGraphicsContext(cgContext: bg, flipped: true)
                            attr.draw(at: CGPoint(x: CGFloat(x), y: cy - sz.height / 2))
                            NSGraphicsContext.restoreGraphicsState()
                            bg.setFillColor(dot.cgColor)
                            bg.fill(CGRect(x: CGFloat(x) + sz.width + gap, y: cy - dotSize / 2, width: dotSize, height: dotSize))
                            x += stride
                        }
                        bg.restoreGState()

                        let cx = (Self.pad + wPt / 2) / unit
                        let cyU = (Self.pad + hPt / 2) / unit
                        let hx = (wPt / 2) / unit
                        let hy = (hPt / 2) / unit
                        let rad = Float(min(hx, hy))

                        var u = LGEngineUniforms()
                        u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cyU))
                        u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                        u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, Float(62 * Self.opticsScale))
                        u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                        u.corners = SIMD4<Float>(rad, rad, rad, rad)
                        u.fieldCorners = u.corners
                        u.rim_caustic_in_top = SIMD4<Float>(0.55, 0.08, 0.10, 0.30)
                        u.topBase_rimW_fres_lm = SIMD4<Float>(0.02, 1, 0.02, 0)
                        u.sh_soft_off_flush = SIMD4<Float>(0.08, 16, 8, 0)
                        u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
                        u.color_textured = SIMD4<Float>(1, 1, 1, 1) // textured clear glass refracting bg marquee!
                        u.borderW_outW_ref_mag = SIMD4<Float>(0, 0, Float(28 * Self.opticsScale), 0.08)
                        u.disp_blurC_blurE_sh = SIMD4<Float>(0.10, 0.25, 1.8, 0)
                        u.frost_fBlur_fMix_fE = SIMD4<Float>(0, 0, 1, 1)
                        u.sat_curve_eBand_sh = SIMD4<Float>(1.2, 1.6, 0.35, 0)
                        return u
                    }
                }
                .frame(width: pillW + Self.pad * 2, height: height + Self.pad * 2)
                .offset(x: -Self.pad, y: -Self.pad)
                .allowsHitTesting(false)
            }
            .onHover { inside in
                hovering = inside
                sim.hovered = inside
                sim.surface?.wake()
            }
    }
}

// MARK: - 2. GlassAccordion (glass-accordion.tsx — verbatim pills & bouncy tiles)

/// The kit's tempo for this app: `quick` (engine.ts `QUICK`, Emil Kowalski's
/// timings), the same motions played faster. Cyrus asked for the faster menu.
enum LGTempo {
    static let quick = true
}

/// glass-accordion.tsx, `variant="tiles"`: a header that opens its answer
/// below it. The height is a spring (stiffness 300, damping 20 on a mass of 1;
/// `quick`: 545 / 35); the answer clears as it comes, 0.3 s
/// `cubic-bezier(0.22,1,0.36,1)` from a 2 px blur and nothing, and back as it
/// goes. The glass is that of every surface that opens over the page
/// (`TINT` 0.6, `BLUR` 10.25, the 0.3 px line), with no shadow (`shadow: 0`).
/// `pills` keeps the same motion: the pill-into-card layout does not fit a
/// disclosure row.
struct LiquidGlassAccordion<Header: View, Content: View>: View {
    enum Variant { case pills, tiles }

    var variant: Variant = .pills
    var borderless: Bool = false
    var horizontalPadding: CGFloat = 12
    /// Long scrolling sections disable the off-screen shadow and blur transition
    /// so tall tiles don't force huge offscreen compositing passes while scrolling.
    var castsShadow: Bool = true
    var blursContent: Bool = true
    @Binding var isOpen: Bool
    var onToggle: (() -> Void)? = nil
    /// Closed, the pill is as wide as its header instead of the row; open, it takes the row.
    var hugsWhenClosed: Bool = false
    /// The pointer over the part that opens and closes.
    var onHover: ((Bool) -> Void)? = nil
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow

    /// STIFFNESS / DAMPING.bounce, or TILES_QUICK.
    static var spring: Animation {
        LGTempo.quick
            ? .interpolatingSpring(mass: 1, stiffness: 545, damping: 35)
            : .interpolatingSpring(mass: 1, stiffness: 300, damping: 20)
    }
    /// Critically damped on collapse so a tall list never overshoots past the
    /// header height and clips the pill title out of view.
    static var closeSpring: Animation {
        LGTempo.quick
            ? .spring(response: 0.22, dampingFraction: 1.0)
            : .spring(response: 0.30, dampingFraction: 1.0)
    }
    /// Above and below the header, inside a bordered tile.
    private static var headerInset: CGFloat { 8 }
    private var sideInset: CGFloat { borderless ? 0 : horizontalPadding }
    /// ANSWER.
    static var answer: Animation { .timingCurve(0.22, 1, 0.36, 1, duration: 0.3) }

    var body: some View {
        let radius: CGFloat = variant == .pills ? (isOpen ? 24 : 20) : 18
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // Cyrus's tuned tile fill, ring and shadow.
        let fillCol: Color = colorScheme == .dark
            ? Color(red: isOpen ? 0.135 : 0.12, green: isOpen ? 0.135 : 0.12, blue: isOpen ? 0.142 : 0.128).opacity(isOpen ? 0.42 : 0.34)
            : Color(white: isOpen ? 0.99 : 0.975).opacity(isOpen ? 0.66 : 0.56)
        let ringCol: Color = colorScheme == .dark
            ? Color.white.opacity(isOpen ? 0.18 : 0.13)
            : Color.black.opacity(0.08)

        VStack(alignment: .leading, spacing: 0) {
            Button {
                NotchPanel.exemptNextDoubleClick()
                let opening = !isOpen
                withAnimation(opening ? Self.spring : Self.closeSpring) {
                    if let onToggle { onToggle() } else { isOpen.toggle() }
                }
            } label: {
                // The padding is inside the button: a closed tile takes the
                // press and the pointer over its whole face.
                header()
                    .fixedSize(horizontal: hugsWhenClosed && !isOpen, vertical: false)
                    .padding(.horizontal, sideInset)
                    .padding(.vertical, borderless ? 0 : Self.headerInset)
                    .contentShape(Rectangle())
                    .onHover { onHover?($0) }
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()

            if isOpen {
                content()
                    .padding(.top, borderless ? 10 : 10 - Self.headerInset)
                    .padding(.horizontal, sideInset)
                    .padding(.bottom, borderless ? 0 : 12)
                    .transition(blursContent
                        ? AnyTransition.modifier(active: LGAnswerClear(amount: 0),
                                                 identity: LGAnswerClear(amount: 1))
                            .animation(Self.answer)
                        : AnyTransition.opacity.animation(Self.answer))
            }
        }
        .frame(maxWidth: hugsWhenClosed && !isOpen ? nil : .infinity, alignment: .topLeading)
        .clipped()
        .background {
            if !borderless, colorScheme == .light, inWindow {
                SettingsCardSurface(shape: shape)
            } else if !borderless {
                let plate = shape
                    .fill(fillCol)
                    .overlay(shape.strokeBorder(ringCol, lineWidth: 0.6))
                if castsShadow {
                    plate.shadow(color: .black.opacity(colorScheme == .dark ? 0.14 : 0.045),
                                 radius: isOpen ? 10 : 5,
                                 y: isOpen ? 4 : 2)
                } else {
                    plate
                }
            }
        }
        .animation(isOpen ? Self.spring : Self.closeSpring, value: isOpen)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// ANSWER: opacity and a 2 px blur.
private struct LGAnswerClear: ViewModifier {
    let amount: Double
    func body(content: Content) -> some View {
        content.opacity(amount).blur(radius: 2 * (1 - amount))
    }
}

// MARK: - 3. GlassCard (glass-card.tsx — static radial refraction + 2-layer shadow)

struct LiquidGlassCard<Content: View>: View {
    var cornerRadius: CGFloat = 24
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content().background {
            if colorScheme == .light, inWindow {
                SettingsCardSurface(shape: shape)
            } else {
                shape
                    .fill(.clear)
                    .nativeGlass(in: shape,
                                 tintOpacity: GlassMaterial.bakedTint,
                                 tint: colorScheme == .dark ? .black : .white,
                                 frosted: colorScheme != .dark)
                    .overlay(
                        shape.fill(colorScheme == .dark
                            ? GlassMaterial.smoke(0.56)
                            : GlassMaterial.mist(0.55))
                    )
                    .overlay(
                        shape.strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.08),
                            lineWidth: 1
                        )
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.05), radius: 10, y: 4)
            }
        }
    }
}

// MARK: - 3b. GlassCard, `surface="frosted"` (glass-card.tsx 4.0 + glass-surface.tsx FROSTED)
//
// The numbers and the light are those of moerat's Liquid Glass, as glass-surface.tsx takes them
// (MIT, Copyright (c) 2026 Glass HQ, unzoid, ktiays): `faceOf`, and in engine.ts `faceFinish`,
// `faceHairline`, `faceLine`, `faceEdge`, `squircle`. Two things of the shader are not here, since
// the app has no picture of what is behind a card: the bend at the rim, and the colour that
// spills onto the rim from around it.

/// `GlassFace` for a frosted card at `amount` 0.5.
private struct LGFace {
    var gamma, lift, gain, curve, saturation, shine, sheen, hairline, hairlineCap: Double
    var shadowY, shadowSigma, shadowAlpha: Double

    static let frost: Double = 10
    static let light = LGFace(gamma: 1.4, lift: 128.0 / 255, gain: 0.55, curve: 0.06, saturation: 1.2, shine: 0.198, sheen: 0.099,
                              hairline: 0.38, hairlineCap: 0.3, shadowY: 0, shadowSigma: 1, shadowAlpha: 0)
    static let dark = LGFace(gamma: 0.8, lift: 30.0 / 255, gain: 0.83, curve: 0.405, saturation: 1.3, shine: 0.275, sheen: 0.0825,
                             hairline: 0.46, hairlineCap: 0, shadowY: 0, shadowSigma: 1, shadowAlpha: 0)

    /// `faceOf('frosted', width, height, dark)`: the shadow goes from a control's to a panel's.
    /// Glass that floats (a tab bar) casts the deeper one.
    static func of(width: Double, height: Double, dark: Bool, floating: Bool = false) -> LGFace {
        var f = dark ? Self.dark : Self.light
        if floating {
            f.shadowY = 8
            f.shadowSigma = 24
            f.shadowAlpha = dark ? 0.18 : 0.12
            return f
        }
        let panel = lgClamp((max(1, min(width, height)) - 64) / 96)
        f.shadowY = lgLerp(7, 8, panel)
        f.shadowSigma = lgLerp(2.2, 12, panel)
        f.shadowAlpha = lgLerp(0.012, 0.06, panel)
        return f
    }

    /// The tone over a page of luma `l`.
    func tone(_ l: Double) -> Double { lgClamp(lift + l * (gain - curve * l)) }
}

/// engine.ts `squircle`: corners that ease into the edges, at smoothing 0.8125.
private enum LGSquircleField {
    static func turn(_ s: Double, _ psi: Double) -> (at: Double, slope: Double) {
        let from = 1.5707963 - 0.7853982 * s
        if s < 1e-3 || psi <= from { return (1, 0) }
        let span = 1.5707963 + atan(s) - from
        let root = (1 + s * s).squareRoot()
        let m1 = s * root * span
        let k1 = s * s * (-0.76417 + s * (0.00658 + s * (1.63745 - 0.77474 * s)))
        let k2 = s * s * (0.29963 + s * (-0.15395 + s * (0.60184 + 0.57503 * s)))
        let u = lgClamp((psi - from) / span)
        let v = 1 - u
        let bump = u * u * v * v
        let bumps = 2 * u * v * v - 2 * u * u * v
        let at = 1 + u * u * ((3 - 2 * u) * (root - 1) + (u - 1) * m1) + k1 * bump + k2 * bump * u
        let slope = u * (6 * v * (root - 1) + (3 * u - 2) * m1) + k1 * bumps + k2 * (bumps * u + bump)
        return (at, slope / span)
    }

    static func smoothing(_ half: Double, _ r: Double) -> Double { lgClamp(half / r - 1, 0, 0.8125) }

    static func distance(_ px: Double, _ py: Double, hx: Double, hy: Double, radius: Double) -> Double {
        let r = min(radius, min(hx, hy))
        let qx = abs(px) - hx + r, qy = abs(py) - hy + r
        let edge = max(qx, qy) - r
        if r < 1e-3 { return edge }
        let sx = smoothing(hx, r), sy = smoothing(hy, r)
        let span = (qx * qx + qy * qy).squareRoot()
        if span < 1e-4 || qy < -sy * qx || qx < -sx * qy { return edge }
        let phi = atan2(qy, qx)
        let top = phi > 0.7853982
        let t = turn(top ? sx : sy, top ? phi : 1.5707963 - phi)
        let slope = t.slope / t.at
        return max((span - r * t.at) / (1 + slope * slope).squareRoot(), edge)
    }
}

/// The outline of `LGSquircleField`, for clipping and hit testing.
struct LGSquircle: InsettableShape {
    var cornerRadius: CGFloat
    var inset: CGFloat = 0

    func inset(by amount: CGFloat) -> LGSquircle {
        LGSquircle(cornerRadius: cornerRadius, inset: inset + amount)
    }

    func path(in full: CGRect) -> Path {
        let rect = full.insetBy(dx: inset, dy: inset)
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let hx = Double(rect.width) / 2, hy = Double(rect.height) / 2
        let r = min(max(Double(cornerRadius - inset), 0), min(hx, hy))
        guard r > 1e-3 else { return Path(rect) }
        let sx = LGSquircleField.smoothing(hx, r), sy = LGSquircleField.smoothing(hy, r)
        // From the ray (1, -sy) on the side to the ray (-sx, 1) on the end.
        let a = atan2(-sy, 1.0), b = atan2(1.0, -sx)
        let steps = 28
        let corner = (0...steps).map { i -> CGPoint in
            let phi = a + (b - a) * Double(i) / Double(steps)
            let top = phi > 0.7853982
            let at = r * LGSquircleField.turn(top ? sx : sy, top ? phi : 1.5707963 - phi).at
            return CGPoint(x: hx - r + at * cos(phi), y: hy - r + at * sin(phi))
        }
        var path = Path()
        func add(_ points: [CGPoint], _ x: CGFloat, _ y: CGFloat) {
            for p in points {
                let q = CGPoint(x: rect.midX + p.x * x, y: rect.midY + p.y * y)
                if path.isEmpty { path.move(to: q) } else { path.addLine(to: q) }
            }
        }
        add(corner, 1, 1)
        add(corner.reversed(), -1, 1)
        add(corner, -1, -1)
        add(corner.reversed(), 1, -1)
        path.closeSubpath()
        return path
    }
}

/// The light on a frosted face, its hairline and its drop shadow, worked out per pixel as the
/// shader does and kept as a picture: the middle of a large card stretches.
@MainActor
private enum LGFaceLight {
    /// Room around the card for the hairline and the shadow (2.5 deviations).
    static func pad(floating: Bool) -> Double { floating ? 70 : 40 }
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 48
        return c
    }()

    nonisolated static func cover(_ d: Double, _ px: Double) -> Double { 1 - lgSmooth(-0.8 * px, 0.8 * px, d) }
    nonisolated static func line(_ d: Double, _ width: Double, _ px: Double) -> Double {
        let l = 7 * (cover(d - width * 0.173, px) + cover(d - width * 0.827, px)) + 16 * cover(d - width * 0.5, px)
        return max(l / 30 - cover(d, px), 0)
    }
    nonisolated static func edge(_ x: Double) -> Double {
        let a = abs(x) * 0.70710678
        let t = 1 + a * (0.278393 + a * (0.230389 + a * (0.000972 + a * 0.078108)))
        let t2 = t * t
        return 0.5 * (1 + (x < 0 ? -1 : 1) * (1 - 1 / (t2 * t2)))
    }

    /// The picture for a card this large, `pad` larger on every side.
    /// `floating`: a capsule with plain round ends.
    /// `framed`: the light and the hairline alone (`frameOf` in glass-surface.tsx), for glass that
    /// has a shadow of its own.
    static func image(size: CGSize, radius: Double, dark: Bool, scale: Double, floating: Bool = false, framed: Bool = false) -> NSImage {
        let face: LGFace = {
            var f = LGFace.of(width: size.width, height: size.height, dark: dark, floating: floating)
            if framed { f.shadowAlpha = 0 }
            return f
        }()
        let pad = pad(floating: floating)
        // Past the corner, the light's 18 px and the shadow's reach, every row or column is the same.
        let cap = (max(radius * 1.8125, 18, radius + 2.5 * face.shadowSigma + face.shadowY) + 1).rounded(.up)
        let w = size.width > 2 * cap + 2 ? 2 * cap + 2 : (size.width * scale).rounded() / scale
        let h = size.height > 2 * cap + 2 ? 2 * cap + 2 : (size.height * scale).rounded() / scale
        let key = "\(w) \(h) \(radius) \(dark) \(scale) \(face.shadowSigma) \(floating) \(framed)" as NSString
        if let hit = cache.object(forKey: key) { return hit }

        let pw = Int(((w + 2 * pad) * scale).rounded()), ph = Int(((h + 2 * pad) * scale).rounded())
        let px = 1 / scale
        let hx = w / 2, hy = h / 2
        let pageLuma = dark ? 0.03 : 0.95
        let seen = face.tone(pageLuma)
        @Sendable func field(_ x: Double, _ y: Double) -> Double {
            if floating {
                let r = min(hx, hy)
                return hypot(max(abs(x) - hx + r, 0), max(abs(y) - hy + r, 0)) - r
            }
            return LGSquircleField.distance(x, y, hx: hx, hy: hy, radius: radius)
        }
        // Its light ends 18 px in, and past the hairline there is only the shadow.
        let deep = CGSize(width: hx - 18, height: hy - 18)
        var bytes = [UInt8](repeating: 0, count: pw * ph * 4)
        bytes.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer.baseAddress!
            // The rows on every core: a Debug build took 0.1 s of the main thread for one card.
            DispatchQueue.concurrentPerform(iterations: ph) { j in
                let y = (Double(j) + 0.5) * px - pad - hy
                // The card is the same left and right.
                for i in 0..<((pw + 1) / 2) {
                    let x = (Double(i) + 0.5) * px - pad - hx
                    if !floating, abs(x) < deep.width, abs(y) < deep.height, abs(x) < hx - radius || abs(y) < hy - radius { continue }
                    let d = field(x, y)
                    let inside = cover(d, px)
                    // Premultiplied: black and white are laid over what shows through.
                    var white = 0.0, alpha = 0.0
                    if d > -18 {
                        var ny = 0.0
                        if d < 2.5 {
                            let nx = field(x + 0.5, y) - d
                            ny = field(x, y + 0.5) - d
                            ny /= max((nx * nx + ny * ny).squareRoot(), 1e-6)
                        }
                        if inside > 0 {
                            // faceFinish, lit from straight above.
                            let depth = max(-d, 0)
                            let facing = -ny
                            let flank = 1 - abs(facing)
                            let bump = depth < 7 ? lgSmooth(0, 7, depth) : 1 - lgSmooth(7, 18, depth)
                            let shade = 0.019 * (max(facing, 0) * bump + flank * (1 - lgSmooth(5, 17, depth)))
                            let shine = abs(facing * facing * facing)
                            let sheen = face.sheen * shine * max(1 - depth / 6, 0)
                            // A plain addition upstream, here white laid over what is seen there.
                            let rim = min(face.shine * shine * line(-d, 1.02, px) / max(inside, 1e-4) / max(1 - seen, 0.02), 1)
                            alpha = shade
                            white = sheen
                            alpha = sheen + alpha * (1 - sheen)
                            white = rim + white * (1 - rim)
                            alpha = rim + alpha * (1 - rim)
                        }
                        if inside < 1 {
                            var dim = face.shadowAlpha > 0
                                ? face.shadowAlpha * (1 - edge(field(x, y - face.shadowY) / face.shadowSigma)) : 0
                            if d < 2.5 {
                                let hair = line(d, 0.85, px)
                                    * min(face.hairline * lgLerp(face.hairlineCap, 1, 1 - abs(ny)) / max(pageLuma, 0.35), 0.9)
                                dim += (1 - dim) * hair
                            }
                            white *= inside
                            alpha = alpha * inside + dim * (1 - inside)
                        }
                    }
                    let c = UInt8((lgClamp(white) * 255).rounded()), a = UInt8((lgClamp(alpha) * 255).rounded())
                    for k in [i, pw - 1 - i] {
                        let o = (j * pw + k) * 4
                        out[o] = c
                        out[o + 1] = c
                        out[o + 2] = c
                        out[o + 3] = a
                    }
                }
            }
        }
        let image = NSImage(size: NSSize(width: Double(pw) * px, height: Double(ph) * px))
        if let provider = CGDataProvider(data: Data(bytes) as CFData),
           let cg = CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pw * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = image.size
            image.addRepresentation(rep)
        }
        cache.setObject(image, forKey: key)
        return image
    }

    /// The part of the picture that does not stretch.
    static func insets(size: CGSize, radius: Double, floating: Bool = false) -> EdgeInsets {
        let face = LGFace.of(width: size.width, height: size.height, dark: true, floating: floating)
        let pad = pad(floating: floating)
        let cap = (max(radius * 1.8125, 18, radius + 2.5 * face.shadowSigma + face.shadowY) + 1).rounded(.up)
        let x = size.width > 2 * cap + 2 ? cap + pad : 0, y = size.height > 2 * cap + 2 ? cap + pad : 0
        return EdgeInsets(top: y, leading: x, bottom: y, trailing: x)
    }
}

/// What lies behind a card in its window, blurred by `FROSTED.frost` and drawn to the face's tone:
/// Core Animation's backdrop layer, which the window server draws, with the tone as a colour matrix.
/// Without the class it shows nothing, and the card lays the tone over the page unblurred.
private struct LGFaceBackdrop: NSViewRepresentable {
    let cornerRadius: CGFloat
    let dark: Bool
    var round = false

    static let layerClass: CALayer.Type? = NSClassFromString("CABackdropLayer") as? CALayer.Type
    static var isAvailable: Bool { layerClass != nil && filter("gaussianBlur") != nil && filter("colorMatrix") != nil }

    private static func filter(_ type: String) -> NSObject? {
        let make = NSSelectorFromString("filterWithType:")
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type, cls.responds(to: make) else { return nil }
        return cls.perform(make, with: type)?.takeUnretainedValue() as? NSObject
    }

    final class Backdrop: NSView {
        private var shownDark: Bool?
        override func makeBackingLayer() -> CALayer { LGFaceBackdrop.layerClass?.init() ?? CALayer() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(cornerRadius: CGFloat, dark: Bool, round: Bool) {
            wantsLayer = true
            layer?.cornerRadius = cornerRadius
            layer?.cornerCurve = round ? .circular : .continuous
            layer?.masksToBounds = true
            guard shownDark != dark, let blur = LGFaceBackdrop.filter("gaussianBlur"),
                  let tone = LGFaceBackdrop.filter("colorMatrix") else { return }
            shownDark = dark
            blur.setValue(LGFace.frost, forKey: "inputRadius")
            blur.setValue(true, forKey: "inputNormalizeEdges")
            // luma -> lift + gain * luma, and the colour around it times the saturation. (The
            // curve's small square term has no place in a matrix.)
            let f = dark ? LGFace.dark : LGFace.light
            let k = f.gain - f.saturation, s = f.saturation, l = f.lift
            let (r, g, b) = (0.2126 * k, 0.7152 * k, 0.0722 * k)
            let matrix: [Float] = [r + s, g, b, 0, l,
                                   r, g + s, b, 0, l,
                                   r, g, b + s, 0, l,
                                   0, 0, 0, 1, 0].map { Float($0) }
            let value = matrix.withUnsafeBytes {
                NSValue(bytes: $0.baseAddress!, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
            }
            tone.setValue(value, forKey: "inputColorMatrix")
            layer?.filters = [blur, tone]
        }
    }

    func makeNSView(context: Context) -> Backdrop {
        let v = Backdrop()
        v.show(cornerRadius: cornerRadius, dark: dark, round: round)
        return v
    }

    func updateNSView(_ v: Backdrop, context: Context) { v.show(cornerRadius: cornerRadius, dark: dark, round: round) }
}

/// `frame` of GlassOptics: a frosted Card's rim on another glass, with that glass's corners.
struct LGCardFrame: View {
    var cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            let pad = LGFaceLight.pad(floating: false)
            Image(nsImage: LGFaceLight.image(size: geo.size, radius: cornerRadius, dark: colorScheme == .dark,
                                             scale: max(displayScale, 1), framed: true))
                .resizable(capInsets: LGFaceLight.insets(size: geo.size, radius: cornerRadius), resizingMode: .stretch)
                .frame(width: geo.size.width + 2 * pad, height: geo.size.height + 2 * pad)
                .offset(x: -pad, y: -pad)
        }
        .allowsHitTesting(false)
    }
}

/// The glass of a frosted GlassCard. `tint` is `tintColor`, its strength `tintAmount`.
struct LGFrostedCardSurface: View {
    var cornerRadius: CGFloat = 28
    var tint: Color?
    var tintAmount: Double = 0.25
    /// A capsule that stands off the page, with the page scrolling under it (a tab bar).
    var floating = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow
    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var look = AppearanceStore.shared
    @ObservedObject private var glass = GlassStore.shared

    var body: some View {
        let shape = floating ? AnyShape(Capsule(style: .circular)) : AnyShape(LGSquircle(cornerRadius: cornerRadius))
        let dark = colorScheme == .dark
        if !dark, inWindow, !floating {
            // Cyrus's light window card.
            SettingsCardSurface(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay { dye(shape) }
        } else {
            ZStack {
                if glass.level.isOpaque {
                    shape.fill(dark ? GlassMaterial.opaqueDark : GlassMaterial.opaqueLight)
                    tone(shape, dark: dark)
                } else if !inWindow || floating, LGFaceBackdrop.isAvailable {
                    LGFaceBackdrop(cornerRadius: cornerRadius, dark: dark, round: floating)
                } else {
                    // The window's own background is behind it: nothing there to blur.
                    tone(shape, dark: dark)
                }
                // The theme's glass colour, as every other surface takes it.
                if look.accent != .original {
                    shape.fill(Color(nsColor: dark ? look.palette.solidDark : look.palette.solidLight).opacity(0.25))
                }
                dye(shape)
                GeometryReader { geo in
                    let pad = LGFaceLight.pad(floating: floating)
                    Image(nsImage: LGFaceLight.image(size: geo.size, radius: cornerRadius, dark: dark, scale: max(displayScale, 1), floating: floating))
                        .resizable(capInsets: LGFaceLight.insets(size: geo.size, radius: cornerRadius, floating: floating), resizingMode: .stretch)
                        .frame(width: geo.size.width + 2 * pad, height: geo.size.height + 2 * pad)
                        .offset(x: -pad, y: -pad)
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// The face's tone as a layer over the page: lift + gain * page.
    private func tone(_ shape: AnyShape, dark: Bool) -> some View {
        let f = dark ? LGFace.dark : LGFace.light
        return shape.fill(Color(white: min(f.lift / (1 - f.gain), 1)).opacity(1 - f.gain))
    }

    @ViewBuilder private func dye(_ shape: AnyShape) -> some View {
        if let tint { shape.fill(tint.opacity(tintAmount)) }
    }

    /// uFaceLight: the light and the hairline of a frosted face.
    static func light(dark: Bool) -> SIMD4<Float> {
        let f = dark ? LGFace.dark : LGFace.light
        return SIMD4(Float(f.shine), Float(f.sheen), Float(f.hairline), Float(f.hairlineCap))
    }

    /// How bright the face is over a page of one colour.
    static func luma(surface: SIMD3<Float>, dark: Bool) -> Double {
        (dark ? LGFace.dark : LGFace.light)
            .tone(0.2126 * Double(surface.x) + 0.7152 * Double(surface.y) + 0.0722 * Double(surface.z))
    }

    /// A floating bar's glass as a tab bar's lens shows it, over a page of one colour.
    static func paintBar(_ ctx: CGContext, rect: CGRect, surface: SIMD3<Float>, dark: Bool) {
        let f = dark ? LGFace.dark : LGFace.light
        let page = SIMD3<Double>(Double(surface.x), Double(surface.y), Double(surface.z))
        let luma = 0.2126 * page.x + 0.7152 * page.y + 0.0722 * page.z
        let face = (page - luma) * f.saturation + f.tone(luma)
        lgDrawRoundRect(ctx, x: rect.minX, y: rect.minY, w: rect.width, h: rect.height, r: rect.height / 2)
        ctx.setFillColor(CGColor(srgbRed: lgClamp(face.x), green: lgClamp(face.y), blue: lgClamp(face.z), alpha: 1))
        ctx.fillPath()
        let radius = Double(rect.height) / 2, pad = LGFaceLight.pad(floating: true)
        let insets = LGFaceLight.insets(size: rect.size, radius: radius, floating: true)
        let light = LGFaceLight.image(size: rect.size, radius: radius, dark: dark, scale: 2, floating: true)
        light.capInsets = NSEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing)
        light.resizingMode = .stretch
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        light.draw(in: rect.insetBy(dx: -pad, dy: -pad), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - 4. GlassDialog (glass-dialog.tsx)

/// A CSS `linear(...)` easing: evenly spaced output stops over `duration`.
struct LGLinearEasing: CustomAnimation {
    let stops: [Double]
    let duration: TimeInterval

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        if time >= duration { return nil }
        let t = max(0, time / duration) * Double(stops.count - 1)
        let i = min(Int(t), stops.count - 2)
        let f = t - Double(i)
        return value.scaled(by: stops[i] + (stops[i + 1] - stops[i]) * f)
    }
}

/// glass-dialog.tsx `MOTION`: in, up from 92% on a spring (omega 16, zeta
/// 0.6, sampled over 0.6 s as a `linear()` curve) while it fades up in 0.2 s
/// ease-out; out, it sinks to 97% and goes in 0.15 s
/// `cubic-bezier(0.23,1,0.32,1)`. The pane is `TINT` 0.6 / `BLUR` 10.25 glass
/// with the 0.3 px line, the card's two-layer `SHADOW` and a deeper
/// `0 28px 70px / .16` under it.
enum LGDialogMotion {
    static let scaleIn = Animation(LGLinearEasing(stops: [0, 0.094, 0.303, 0.54, 0.752, 0.914, 1.02, 1.076, 1.094, 1.089, 1.07, 1.048, 1.027, 1.011, 1, 0.993, 0.991, 0.991, 0.993, 0.995, 1], duration: 0.6))
    static let fadeIn = Animation.easeOut(duration: 0.2)
    static let out = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.15)
}

struct LiquidGlassDialog<Content: View>: View {
    var cornerRadius: CGFloat = 28
    @ViewBuilder var content: () -> Content

    @State private var grown = false
    @State private var shown = false

    var body: some View {
        // The app's own card look (Cyrus's tuning); the motion is glass-dialog.tsx's.
        LiquidGlassCard(cornerRadius: cornerRadius) {
            content()
        }
            .scaleEffect(grown ? 1.0 : 0.92)
            .opacity(shown ? 1.0 : 0)
            .transition(.asymmetric(
                insertion: .identity,
                removal: AnyTransition.scale(scale: 0.97).combined(with: .opacity)
                    .animation(LGDialogMotion.out)))
            .onAppear {
                withAnimation(LGDialogMotion.scaleIn) { grown = true }
                withAnimation(LGDialogMotion.fadeIn) { shown = true }
            }
    }
}

// MARK: - 5. Sweep (glass-sweep.ts — Distortion Waves Metal Page Transition)

enum LiquidGlassSweepFrom: Int {
    case top = 0
    case bottom = 1
    case left = 2
    case right = 3
    case center = 4
}

@MainActor
final class LiquidGlassSweepController {
    static let shared = LiquidGlassSweepController()

    /// Plays the Distortion Waves Metal sweep shader across the given window's content view.
    func sweep(
        in window: NSWindow?,
        from: LiquidGlassSweepFrom = .center,
        originNorm: CGPoint = CGPoint(x: 0.5, y: 0.5),
        colors: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? = nil,
        durationSeconds: Double = 0.85
    ) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let contentView = window?.contentView,
              contentView.bounds.width > 10,
              contentView.bounds.height > 10 else { return }

        let overlay = LiquidGlassSweepOverlayView(frame: contentView.bounds)
        overlay.autoresizingMask = [.width, .height]
        contentView.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.start(
            sourceView: contentView,
            from: from,
            originNorm: originNorm,
            colors: colors,
            duration: durationSeconds
        )
    }
}

@MainActor
private final class LiquidGlassSweepOverlayView: NSView {
    private let metalLayer = CAMetalLayer()
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var duration: Double = 0.85
    private var fromMode: LiquidGlassSweepFrom = .center
    private var originNorm: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private var palette: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) = (
        lgHexRGB(0x18c8ff),
        lgHexRGB(0x2f6bff),
        lgHexRGB(0x5b3dff),
        lgHexRGB(0x19e0c4)
    )
    private var snapshotTex: MTLTexture?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.device = LiquidGlassMetalContext.shared.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.backgroundColor = NSColor.clear.cgColor
        metalLayer.framebufferOnly = true
        layer = metalLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func start(
        sourceView: NSView,
        from: LiquidGlassSweepFrom,
        originNorm: CGPoint,
        colors: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?,
        duration: Double
    ) {
        guard let queue = LiquidGlassMetalContext.shared.commandQueue else {
            removeFromSuperview()
            return
        }
        let scale = min(window?.backingScaleFactor ?? 2.0, 2.0)
        let w = max(2, Int(round(bounds.width * scale)))
        let h = max(2, Int(round(bounds.height * scale)))
        guard let (ctx, tex) = LiquidGlassMetalContext.shared.makeBitmapAndTexture(width: w, height: h, mipmapped: true) else {
            removeFromSuperview()
            return
        }

        isHidden = true
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        sourceView.layer?.render(in: ctx)
        ctx.restoreGState()
        isHidden = false

        if let data = ctx.data {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        }
        if let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
        }

        self.snapshotTex = tex
        self.fromMode = from
        self.originNorm = originNorm
        self.duration = duration
        if let colors { self.palette = colors }
        metalLayer.drawableSize = CGSize(width: w, height: h)
        metalLayer.contentsScale = scale

        startTime = CACurrentMediaTime()
        let link = self.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = .motion
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let t = (link.timestamp - startTime) / max(duration, 0.1)
        guard t < 1.0,
              let tex = snapshotTex,
              let pipe = LiquidGlassMetalContext.shared.sweepPipeline,
              let queue = LiquidGlassMetalContext.shared.commandQueue,
              let sampler = LiquidGlassMetalContext.shared.sampler else {
            displayLink?.invalidate()
            displayLink = nil
            snapshotTex = nil
            removeFromSuperview()
            return
        }
        guard let drawable = metalLayer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else {
            return
        }

        // Smooth ease-out progression for the wave front
        let p = 1.0 - pow(1.0 - lgClamp(t), 1.8)
        var u = LGSweepUniforms()
        u.res_progress_from = SIMD4<Float>(Float(bounds.width), Float(bounds.height), Float(p), Float(fromMode.rawValue))
        u.origin_wake_line = SIMD4<Float>(Float(originNorm.x), Float(originNorm.y), 0.34, 0.045)
        u.c0 = SIMD4<Float>(palette.0.x, palette.0.y, palette.0.z, 1)
        u.c1 = SIMD4<Float>(palette.1.x, palette.1.y, palette.1.z, 1)
        u.c2 = SIMD4<Float>(palette.2.x, palette.2.y, palette.2.z, 1)
        u.c3 = SIMD4<Float>(palette.3.x, palette.3.y, palette.3.z, 1)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
            enc.setRenderPipelineState(pipe)
            enc.setFragmentBytes(&u, length: MemoryLayout<LGSweepUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

// MARK: - 6. GlassCounter (glass-counter.tsx)

/// `REEL` in glass-counter.tsx, the "Spinning counter" of Transitions.dev, verbatim (ms, em).
private enum LGReel {
    static let stepDur = 130.0
    static let stagger = 90.0
    static let sideScale = 0.7, sideOffset = 0.52, sideOpacity = 0.17
    static let centerScale = 0.9, centerBlur = 0.042
    static let anticDur = 100.0, anticScale = 0.94, anticLift = 0.125
    static let landDur = 740.0, landPeak = 1.03

    static let step = 50 * Double.pi / 180  // drum angle between two digits
    static let enterMs = 120.0              // rest to rolling
    static let fadeEnd = 1.8                // steps from the middle where a digit is gone
    static let landAt = 0.6                 // steps from the middle where the target starts landing
    static let arriveAt = 0.29              // share of the spring where it reaches the middle
    static let clearMs = 200.0              // blur + neighbours clearing at the start of the spring

    /// The neighbours' blur at a font size.
    static func sideBlur(_ em: Double) -> Double { max(0.067 * em, 0.171 * em - 2.1) }

    /// `bezier(REEL.ease)`: [0.35, -0.02, 0.43, 1].
    static func ease(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        func at(_ a: Double, _ b: Double, _ t: Double) -> Double {
            3 * a * t * (1 - t) * (1 - t) + 3 * b * t * t * (1 - t) + t * t * t
        }
        var lo = 0.0, hi = 1.0, t = x
        for _ in 0..<20 {
            if at(0.35, 0.43, t) < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return at(-0.02, 1, t)
    }

    /// Damped wave: starts at 1, crosses 0, swings negative (the bounce), ends at 0.
    static func wave(_ s: Double) -> Double {
        s >= 1 ? 0 : exp(-3 * s) * cos(3 * .pi * s) * (1 - s)
    }
    static let waveTrough: Double = -(1..<400).map { wave(Double($0) / 400) }.min()!
}

/// One digit's drum (`Column`, `step`, `place` in glass-counter.tsx). Times are ms.
private struct LGReelColumn {
    struct Cell: Identifiable, Equatable {
        var id: Int
        var y = 0.0, scale = 1.0, blur = 0.0, opacity = 1.0, z = 0.0
    }
    struct Look { var angle: Double, scale: Double, back: Double }

    var digit: Int
    var pos: Double
    var from: Double
    var total = 0.0
    var dir = 1.0
    var start = 0.0
    /// Went on from a drum that was already turning: no wait, no easing in, a steady speed.
    var carried = false
    var landAt: Double?
    var landFrom: Look?
    var done = true

    init(digit: Int) {
        self.digit = digit
        pos = Double(digit)
        from = pos
    }

    static func look(_ dist: Double, _ middle: Double) -> Look {
        let angle = min(dist * LGReel.step, .pi / 2)
        // 1 in the middle, 0 at one step away, below 0 further back.
        let face = (cos(angle) - cos(LGReel.step)) / (1 - cos(LGReel.step))
        return Look(angle: angle,
                    scale: LGReel.sideScale + (middle - LGReel.sideScale) * face,
                    back: dist <= 1 ? 1 + (LGReel.sideOpacity - 1) * dist
                        : LGReel.sideOpacity * (1 - (dist - 1) / (LGReel.fadeEnd - 1)))
    }

    /// One frame at `t`: what the drum shows, for a font of `em` points.
    mutating func step(_ t: Double, em: Double) -> [Cell] {
        if done { return [Cell(id: digit)] }
        let local = t - start
        if local <= 0 { return [Cell(id: Int(from.rounded()) % 10)] }
        // Time per number is fixed, so a longer roll takes longer.
        let share = total > 0 ? local / (total * LGReel.stepDur) : 1
        let left = total * (1 - (carried ? min(1, share) : LGReel.ease(share)))
        pos = from + dir * (total - left)
        let enter = carried ? 1 : min(1, local / LGReel.enterMs)
        if landAt == nil && left < LGReel.landAt { landAt = t }
        let since = landAt.map { t - $0 } ?? -1
        if since >= LGReel.anticDur + LGReel.landDur {
            pos = Double(digit)
            done = true
            return [Cell(id: digit)]
        }
        let middle = 1 + (LGReel.centerScale - 1) * enter
        var spread = enter
        var land: (scale: Double, lift: Double, opacity: Double, arrive: Double)?
        if since >= 0 {
            // Start from how the target looks right now, so nothing jumps.
            let was = landFrom ?? Self.look(left, middle)
            landFrom = was
            let lift = LGReel.anticLift * em
            let arrive = 1 - lgSmooth(0, 1, since / (LGReel.anticDur + LGReel.landDur * LGReel.arriveAt))
            if since < LGReel.anticDur {
                // Anticipation: eases to anticScale, pulling back against the roll.
                let a = lgSmooth(0, 1, since / LGReel.anticDur)
                land = (was.scale + (LGReel.anticScale - was.scale) * a, -lift * a, was.back + (1 - was.back) * a, arrive)
            } else {
                // Spring: snaps into the middle, past 100%, then settles.
                let sp = since - LGReel.anticDur, sn = sp / LGReel.landDur, w = LGReel.wave(sn)
                land = (sn < 1.0 / 6 ? 1 + (LGReel.anticScale - 1) * w : 1 - ((LGReel.landPeak - 1) * w) / LGReel.waveTrough,
                        -lift * w, 1, arrive)
                spread = 1 - min(1, sp / LGReel.clearMs)
            }
        }
        // `place`
        let radius = LGReel.sideOffset * em / sin(LGReel.step)
        let centerBlur = LGReel.centerBlur * em, sideBlur = LGReel.sideBlur(em)
        return (0..<10).compactMap { d in
            var p = (Double(d) - pos).truncatingRemainder(dividingBy: 10)
            if p < 0 { p += 10 }
            if p > 5 { p -= 10 }
            let dist = abs(p)
            guard dist < LGReel.fadeEnd else { return nil }
            let l = Self.look(dist, middle)
            // Upcoming digits sit above the middle, so the drum turns downward.
            var cell = Cell(id: d)
            cell.y = (p < 0 ? 1 : -1) * radius * sin(l.angle)
            let blur = (centerBlur + (sideBlur - centerBlur) * min(dist, 1)) * spread
            cell.blur = blur > 0.01 ? blur : 0
            cell.opacity = l.back * (1 - (1 - spread) * lgClamp((dist - 0.3) / 0.5))
            cell.scale = l.scale
            cell.z = 100 - (dist * 10).rounded()
            if let land, d == digit {
                cell.y = cell.y * land.arrive + land.lift
                cell.scale = land.scale
                cell.opacity = land.opacity
                cell.z = 200
            }
            return cell
        }
    }
}

/// A number whose digits turn to their new value on drums (glass-counter.tsx). `text` is
/// the number as it is written; everything in it but the digits stands still. `follow`: the
/// drums turn the way the value went; else always onward.
struct LiquidGlassCounter: View {
    let text: String
    let value: Double
    var follow = false
    let size: CGFloat
    var font: Font

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reel = Reel()
    /// Bumped as the drums start and stop.
    @State private var turning = false

    @MainActor private final class Reel {
        var text = ""
        var value = 0.0
        var columns: [LGReelColumn] = []

        static func digits(_ s: String) -> [Int] { s.compactMap { $0.isASCII ? $0.wholeNumberValue : nil } }

        /// True when some drum has somewhere to go.
        func set(_ next: String, value v: Double, follow: Bool, still: Bool, em: Double) -> Bool {
            defer { value = v }
            guard next != text else { return columns.contains { !$0.done } }
            let before = columns
            let old = Self.digits(text)
            let fresh = text.isEmpty
            let way: Double = follow && v < value ? -1 : 1
            text = next
            columns = Self.digits(next).map(LGReelColumn.init(digit:))
            if fresh || still { return false }
            let now = CACurrentMediaTime() * 1000
            for i in columns.indices {
                // Each column starts where its drum was, aligned from the right.
                let fromEnd = columns.count - 1 - i
                let was = before.count > fromEnd ? before[before.count - 1 - fromEnd] : nil
                var c = columns[i]
                c.carried = was.map { !$0.done } ?? false
                // Still on its way to the same digit: it goes on exactly as it was.
                if let was, c.carried, was.digit == c.digit, was.start <= now {
                    columns[i] = was
                    continue
                }
                if let was, c.carried {
                    let p = was.pos.truncatingRemainder(dividingBy: 10)
                    c.from = p < 0 ? p + 10 : p
                } else {
                    c.from = Double(old.count > fromEnd ? old[old.count - 1 - fromEnd] : 0)
                }
                c.dir = way
                var total = ((Double(c.digit) - c.from) * way).truncatingRemainder(dividingBy: 10)
                if total < 0 { total += 10 }
                c.total = total
                // A drum caught a hair past its digit goes back to it, not all the way round.
                if c.carried && c.total > 9.5 {
                    c.dir = -way
                    c.total = 10 - c.total
                }
                c.start = c.carried ? now : now + Double(i) * LGReel.stagger
                c.done = !c.carried && c.from == Double(c.digit)
                c.pos = c.from
                columns[i] = c
            }
            return columns.contains { !$0.done }
        }

        func cells(_ i: Int, em: Double) -> [LGReelColumn.Cell] {
            guard columns.indices.contains(i) else { return [] }
            return columns[i].step(CACurrentMediaTime() * 1000, em: em)
        }
    }

    var body: some View {
        // The drums are aimed before they are drawn, so a new number never shows for a frame.
        let moving = reel.set(text, value: value, follow: follow, still: reduceMotion, em: Double(size))
        TimelineView(.animation(paused: !(moving || turning))) { _ in
            HStack(spacing: 0) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    if let column = part.column {
                        Text("0")
                            .hidden()
                            .overlay {
                                ZStack {
                                    ForEach(reel.cells(column, em: Double(size))) { cell in
                                        Text(String(cell.id))
                                            .fixedSize()
                                            .scaleEffect(cell.scale)
                                            .offset(y: cell.y)
                                            .blur(radius: cell.blur)
                                            .opacity(cell.opacity)
                                            .zIndex(cell.z)
                                    }
                                }
                            }
                    } else {
                        Text(part.text)
                    }
                }
            }
        }
        .font(font)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .task(id: text) {
            guard moving else { return }
            turning = true
            // The longest roll: nine numbers, the last column's wait, and the landing.
            let ms = 9 * LGReel.stepDur + Double(text.count) * LGReel.stagger + LGReel.anticDur + LGReel.landDur
            try? await Task.sleep(for: .milliseconds(ms + 100))
            if !Task.isCancelled { turning = false }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    /// The text cut into digits (their column) and the pieces between them.
    private var parts: [(text: String, column: Int?)] {
        var out: [(String, Int?)] = []
        var column = 0
        for ch in text {
            if ch.isASCII, ch.wholeNumberValue != nil {
                out.append((String(ch), column))
                column += 1
            } else if let last = out.last, last.1 == nil {
                out[out.count - 1].0.append(ch)
            } else {
                out.append((String(ch), nil))
            }
        }
        return out
    }
}
