import AppKit
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import simd

// ============================================================================
// Liquid Glass UI — Tier 2 Components (Verbatim 1:1 Swift + Metal Port)
//
// 1. LiquidGlassButton        <- glass-button.tsx (hover wobble, press swell, PULL rubber-band, GlassSwap)
// 2. LiquidGlassButtonGroup   <- glass-button-group.tsx (shared glass, reveal hover expansion)
// 3. LiquidGlassSelect        <- glass-select.tsx (GOOEY stretch popup)
// 4. LiquidGlassDropdownMenu  <- glass-dropdown-menu.tsx (GOOEY stretch + MORPH over)
// 5. LiquidGlassPopover       <- glass-popover.tsx (MORPH popup + blur reveal)
// 6. LiquidGlassMenu          <- glass-menu.tsx (MENU directional grow pour)
// 7. LiquidGlassToast         <- glass-toast.tsx + glass-gather.ts (SURFACE_CARD + gatherPage ripple)
// ============================================================================

private struct LGCanvasHost2: NSViewRepresentable {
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

// MARK: - 1. GlassButton (glass-button.tsx + PULL + hover wobble + press swell)

struct LiquidGlassButton<Label: View>: View {
    var height: Double = 30
    var tintColor: NSColor? = nil
    var borderColor: NSColor? = nil
    var borderAlpha: Float = 0.16
    var pullEnabled: Bool = true
    /// The picked one of a row of buttons: its body is filled, darker than the
    /// others in light mode and lighter in dark.
    var selected: Bool = false
    var action: () -> Void
    @ViewBuilder var label: () -> Label

    // Verbatim constants from glass-layer.tsx / glass-button.tsx
    private static var hoverScale: Double { 1.04 }
    private static var hoverGrow: Double { 0.08 }
    private static var pressScale: Double { 1.08 }
    private static var maxGrowPx: Double { 6.0 }
    private static var pad: Double { 18 }

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var sim = ButtonSim()
    @State private var hovering = false

    final class ButtonSim: ObservableObject {
        var hoverX = LGSpring(x: 0, v: 0)
        var hoverY = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var scale = LGSpring(x: 1, v: 0)
        var pullX = LGSpring(x: 0, v: 0)
        var pullY = LGSpring(x: 0, v: 0)
        var stretchX: Double = 1
        var stretchY: Double = 1
        var flash = LGFlash()

        var hovered = false
        var pressed = false
        var dragging = false
        var targetPullX: Double = 0
        var targetPullY: Double = 0
        var startPt: CGPoint = .zero
        var size: CGSize = CGSize(width: 80, height: 30)

        @Published var tx: CGFloat = 0
        @Published var ty: CGFloat = 0
        @Published var sx: CGFloat = 1
        @Published var sy: CGFloat = 1
        weak var surface: LiquidGlassSurfaceView?
    }

    var body: some View {
        label()
            .scaleEffect(x: sim.sx, y: sim.sy)
            .offset(x: sim.tx, y: sim.ty)
            .background {
                GeometryReader { geo in
                    let w = max(Double(geo.size.width), 20)
                    let h = max(Double(geo.size.height), 20)
                    LGCanvasHost2 { view in
                        sim.surface = view
                        sim.size = geo.size
                        let tCol = tintColor
                        let bCol = borderColor
                        let bAlpha = borderAlpha
                        let isPicked = selected

                        view.usesCanvasTextures = false
                        view.cursorLightEnabled = true
                        view.onStep = { [weak sim] dt, reduced in
                            guard let s = sim else { return false }
                            if reduced {
                                s.hoverX = LGSpring(x: 0, v: 0)
                                s.hoverY = LGSpring(x: 0, v: 0)
                                s.press = LGSpring(x: 0, v: 0)
                                s.scale = LGSpring(x: 1, v: 0)
                                s.flash = LGFlash()
                                s.pullX = LGSpring(x: 0, v: 0)
                                s.pullY = LGSpring(x: 0, v: 0)
                                s.stretchX = 1
                                s.stretchY = 1
                                return false
                            }
                            let maxScale = 1.0 + (2.0 * Self.maxGrowPx) / max(Double(s.size.width), 1.0)
                            let targetScale = s.pressed
                                ? min(Self.pressScale, maxScale)
                                : (s.hovered ? min(Self.hoverScale, maxScale) : 1.0)
                            let a = lgStepSpring(&s.hoverX, target: s.hovered ? 1 : 0, spec: LGSprings.hoverX, dt: dt)
                            let b = lgStepSpring(&s.hoverY, target: s.hovered ? 1 : 0, spec: LGSprings.hoverY, dt: dt)
                            let c = lgStepSpring(&s.press, target: s.pressed ? 1 : 0, spec: LGSprings.press, dt: dt)
                            let f = lgStepSpring(&s.scale, target: targetScale, spec: LGSprings.press, dt: dt)
                            let g = s.flash.step(dt: dt)

                            // PULL spring (follow while dragged, gel release when let go)
                            let maxSide = max(Double(s.size.width), Double(s.size.height))
                            let pullOmega: Double
                            let pullZeta: Double
                            if s.dragging {
                                let period = LGPull.follow + LGPull.followPerPx * maxSide
                                pullOmega = (2.0 * .pi) / max(period, 0.05)
                                pullZeta = 1.0
                            } else {
                                pullOmega = (2.0 * .pi) / max(LGPull.release, 0.05)
                                pullZeta = min(1.0, max(0.05, 1.0 - LGPull.releaseBounce))
                            }
                            let d = lgStepSpring(&s.pullX, target: s.targetPullX, omega: pullOmega, zeta: pullZeta, dt: dt)
                            let e = lgStepSpring(&s.pullY, target: s.targetPullY, omega: pullOmega, zeta: pullZeta, dt: dt)

                            // Stretch along pull & thin perpendicularly by 1/sqrt(stretch)
                            let isSmall = maxSide <= LGPull.smallUntil
                            let maxStretch = isSmall ? LGPull.smallStretchMax : LGPull.stretchMax
                            let ax = min(maxStretch, LGPull.stretch * abs(s.pullX.x) / max(Double(s.size.width), 1) + LGPull.stretchPerSpeed * abs(s.pullX.v))
                            let ay = min(maxStretch, LGPull.stretch * abs(s.pullY.x) / max(Double(s.size.height), 1) + LGPull.stretchPerSpeed * abs(s.pullY.v))
                            s.stretchX = (1 + ax) / sqrt(1 + ay)
                            s.stretchY = (1 + ay) / sqrt(1 + ax)

                            let newTx = CGFloat(s.pullX.x)
                            let newTy = CGFloat(s.pullY.x)
                            let newSx = CGFloat(s.scale.x * s.stretchX)
                            let newSy = CGFloat(s.scale.x * s.stretchY)
                            if abs(newTx - s.tx) > 0.05 || abs(newTy - s.ty) > 0.05 || abs(newSx - s.sx) > 0.0005 || abs(newSy - s.sy) > 0.0005 {
                                DispatchQueue.main.async {
                                    s.tx = newTx
                                    s.ty = newTy
                                    s.sx = newSx
                                    s.sy = newSy
                                }
                            }
                            return a || b || c || d || e || f || g
                        }
                        view.onDrawEngine = { [weak sim] _, _, tokens, isDark, sizePt in
                            guard let s = sim else { return nil }
                            // Size from the canvas being drawn (see LiquidGlassButtonGroup).
                            let w = max(Double(sizePt.width) - Self.pad * 2, 20)
                            let h = max(Double(sizePt.height) - Self.pad * 2, 20)
                            // GlassLayer's lens() (glass-layer.tsx) on the kit's own optics:
                            // clear glass at tint 0.6, or tinted glass in the button's colour.
                            var layer = LGLayerState()
                            layer.press = s.press
                            layer.growX = s.hoverX
                            layer.growY = s.hoverY
                            layer.scale = s.scale
                            layer.flash = s.flash
                            var optics = LGOptics()
                            if let bCol {
                                optics.borderColor = lgColorRGB(bCol)
                                optics.borderAlpha = Double(bAlpha)
                            }
                            var u = lgLayerUniforms(
                                layer, w: w, h: h, padX: Self.pad, padTop: Self.pad,
                                swell: true, optics: optics, tint: 0.6, surface: tokens.surface,
                                tinted: tCol.map(lgColorRGB),
                                stretch: (s.stretchX, s.stretchY), shift: (s.pullX.x, s.pullY.x)
                            )
                            // Cyrus's tuned button material: weakened light and shadow, the app's
                            // own fills (values in units of h / 80, as tuned).
                            let f = Float(max(h / 80, 0.05) / (h / LGLayer.designHeight))
                            u.unit_devPx_rad_bev.w = 34 * f
                            if let tCol {
                                u.rim_caustic_in_top = SIMD4<Float>(0.45, 0.04, 0.05, isDark ? 0.18 : 0.06)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.02 : 0.0, 1, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(0.03, 9 * f, 4 * f, 1)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.0)
                                let rgb = lgColorRGB(tCol)
                                u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
                                let brgb = bCol.map(lgColorRGB) ?? SIMD3<Float>(1, 1, 1)
                                u.border_alpha = SIMD4<Float>(brgb.x, brgb.y, brgb.z, bAlpha)
                                u.outline = SIMD4<Float>(0, 0, 0, 0)
                                u.borderW_outW_ref_mag = SIMD4<Float>(1.0, 0, 0, 0)
                            } else {
                                u.rim_caustic_in_top = SIMD4<Float>(isDark ? 0.28 : 0.16, isDark ? 0.02 : 0.0, isDark ? 0.025 : 0.015, isDark ? 0.08 : 0.02)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(0.0, 1, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(isDark ? 0.03 : 0.055, 8 * f, 3 * f, isDark ? 1 : 0)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.0)
                                let rgb: SIMD3<Float> = isDark
                                    ? AppearanceStore.shared.palette.dark(SIMD3<Float>(0.16, 0.16, 0.17) + (isPicked ? 0.14 : 0) + (s.hovered ? 0.03 : 0))
                                    : (isPicked ? SIMD3<Float>(0.86, 0.86, 0.87) : SIMD3<Float>(1.0, 1.0, 1.0)) - (s.hovered ? SIMD3<Float>(0.025, 0.025, 0.02) : .zero)
                                u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
                                let brgb = bCol.map(lgColorRGB) ?? SIMD3<Float>(1, 1, 1)
                                u.border_alpha = SIMD4<Float>(brgb.x, brgb.y, brgb.z, isDark ? bAlpha : 0.0)
                                u.outline = isDark ? SIMD4<Float>(0, 0, 0, 0.13) : SIMD4<Float>(0, 0, 0, 0.08)
                                u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0.65 : 0.6, 0, 0)
                            }
                            return u
                        }
                    }
                    .frame(width: w + Self.pad * 2, height: h + Self.pad * 2)
                    .offset(x: -Self.pad, y: -Self.pad)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Capsule(style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { inside in
                hovering = inside
                // A disabled button does not swell under the pointer.
                sim.hovered = inside && isEnabled
                sim.surface?.wake()
            }
            .onChange(of: isEnabled) { _, on in
                sim.hovered = hovering && on
                sim.surface?.wake()
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        if !sim.dragging {
                            NotchPanel.exemptNextDoubleClick()
                            sim.dragging = true
                            sim.pressed = true
                            sim.startPt = value.startLocation
                            sim.surface?.pressOriginInView = CGPoint(
                                x: value.location.x + CGFloat(Self.pad),
                                y: value.location.y + CGFloat(Self.pad)
                            )
                            sim.surface?.isPointerPressed = true
                            // GLOW: a press lets light into the button where it lands.
                            sim.flash.fire(
                                x: Double(value.startLocation.x) - Double(sim.size.width) / 2,
                                y: Double(value.startLocation.y) - Double(sim.size.height) / 2,
                                w: Double(sim.size.width), h: Double(sim.size.height))
                            sim.flash.held = true
                            sim.surface?.wake()
                        }
                        if pullEnabled && LGPull.on {
                            let maxSide = max(Double(sim.size.width), Double(sim.size.height))
                            let isSmall = maxSide <= LGPull.smallUntil
                            let limit = isSmall
                                ? (LGPull.smallReach + LGPull.smallReachPerPx * maxSide)
                                : min(LGPull.reachMax, LGPull.reach + LGPull.reachPerPx * maxSide)
                            // Small glass: how far the pointer has gone since the press. Larger:
                            // how far past the edge it is.
                            let at = value.location
                            let dx = isSmall ? Double(at.x - sim.startPt.x)
                                : Double(at.x) - lgClamp(Double(at.x), 0, Double(sim.size.width))
                            let dy = isSmall ? Double(at.y - sim.startPt.y)
                                : Double(at.y) - lgClamp(Double(at.y), 0, Double(sim.size.height))
                            sim.targetPullX = lgRubberBand(dx, limit: limit)
                            sim.targetPullY = lgRubberBand(dy, limit: limit)
                            sim.surface?.wake()
                        }
                    }
                    .onEnded { value in
                        let wasDragging = sim.dragging
                        sim.dragging = false
                        sim.pressed = false
                        sim.targetPullX = 0
                        sim.targetPullY = 0
                        sim.flash.held = false
                        sim.surface?.isPointerPressed = false
                        sim.surface?.wake()
                        guard wasDragging, isEnabled else { return }
                        let margin: CGFloat = 18
                        let inside = value.location.x >= -margin && value.location.x <= sim.size.width + margin &&
                                     value.location.y >= -margin && value.location.y <= sim.size.height + margin
                        if inside {
                            action()
                        }
                    }
            )
    }
}

// MARK: - 2. GlassButtonGroup (glass-button-group.tsx)

struct LiquidGlassButtonGroup<Content: View>: View {
    var orientation: Axis = .horizontal
    var hovered: Bool = false
    var cornerRadius: Double? = nil
    var horizontalPadding: CGFloat = 14
    /// The body's grey in dark mode. A menu's highlight sits on a card that shows
    /// the page behind it: over a white page that card is as light as the default,
    /// and the highlight was only an outline, so it asks for a lighter one.
    var darkFill: Float = 0.16
    /// The least the body covers of what is under it, 0 to 1. A word over
    /// message text needs more than a glyph does.
    var coverage: Float = 0
    @ViewBuilder var content: () -> Content

    // Verbatim glass-layer.tsx swell constants
    private static var hoverScale: Double { 1.04 }
    private static var hoverGrow: Double { 0.08 }
    private static var pressScale: Double { 1.08 }
    private static var maxGrowPx: Double { 6.0 }
    private static var pad: Double { 18 }

    @StateObject private var sim = GroupSim()
    @State private var localHover = false

    final class GroupSim: ObservableObject {
        var hoverX = LGSpring(x: 0, v: 0)
        var hoverY = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var scale = LGSpring(x: 1, v: 0)
        var hovered = false
        var pressed = false
        var size: CGSize = CGSize(width: 40, height: 32)
        var flash = LGFlash()
        @Published var contentScale: CGFloat = 1
        weak var surface: LiquidGlassSurfaceView?
    }

    /// The glass of the group's one body, `sizePt` being its canvas.
    private func uniforms(_ s: GroupSim, tokens: LGGlassTokens, isDark: Bool, sizePt: CGSize,
                          isHovered: Bool) -> LGEngineUniforms {
        // Size the body from the canvas actually being drawn, not the
        // GeometryReader size captured at configure time: when the content
        // changes width (a back pill whose title changes), the two disagree
        // for a frame and the body was drawn past the canvas edge, cut flat.
        let w = max(Double(sizePt.width) - Self.pad * 2, 20)
        let h = max(Double(sizePt.height) - Self.pad * 2, 20)
        // GlassLayer's lens() for the group's one body: tinted glass in the
        // group's colour (white; the app's dark fill as its `bg-*` on dark),
        // and a stack's shadow brought back to one item's (STACKED).
        var layer = LGLayerState()
        layer.press = s.press
        layer.growX = s.hoverX
        layer.growY = s.hoverY
        layer.scale = s.scale
        layer.flash = s.flash
        var optics = LGOptics()
        if orientation == .vertical {
            optics.shadowOffset = 0.35
            optics.shadowSoftness = 0.35
        }
        let fill: SIMD3<Float> = isDark ? AppearanceStore.shared.palette.dark(SIMD3<Float>(darkFill, darkFill, darkFill + 0.01)) : SIMD3<Float>(1, 1, 1)
        var u = lgLayerUniforms(
            layer, w: w, h: h, padX: Self.pad, padTop: Self.pad,
            corner: orientation == .vertical ? (cornerRadius ?? 20) : cornerRadius,
            swell: true, optics: optics, tint: 0.6, surface: tokens.surface,
            tinted: fill,
            growCap: orientation == .vertical ? 3 : nil
        )
        // Cyrus's tuned group material (values in units of refH / 80, as tuned).
        let refH = cornerRadius != nil ? min(min(w, h), 40.0) : min(w, h)
        let f = Float(max(refH / 80, 0.05) / (h / LGLayer.designHeight))
        let pc = Float(min(max(s.press.x, 0), 1))
        let hov = Float(min(max(s.hoverX.x, 0), 1))
        let bevel = min((34 + 28 * pc) * f, u.unit_devPx_rad_bev.z * 1.15)
        u.unit_devPx_rad_bev.w = bevel
        u.bodyX_band_css_fRad.y = cornerRadius != nil ? bevel * 0.35 : 0
        u.rim_caustic_in_top = SIMD4<Float>(0.62 + 0.16 * hov, 0.08 + 0.04 * hov, 0.10, isDark ? (0.22 + 0.06 * hov) : (0.05 + 0.04 * hov))
        u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.02 : 0.0, 1.05, 0.025, 0)
        u.sh_soft_off_flush = SIMD4<Float>(0.04 + 0.03 * hov, 10 * f, 5 * f, 0)
        u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.10)
        u.color_textured = SIMD4<Float>(fill.x, fill.y, fill.z, 0)
        u.border_alpha = SIMD4<Float>(1, 1, 1, isDark ? (isHovered ? 0.28 : 0.16) : 0.0)
        u.outline = isDark ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(0, 0, 0, 0.08)
        u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0 : 0.6, 0, 0)
        u.extra.y = coverage
        return u
    }

    var body: some View {
        let isHovered = hovered || localHover
        Group {
            if orientation == .horizontal {
                HStack(spacing: 2) { content() }
                    .padding(3)
            } else {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 6)
            }
        }
        .scaleEffect(sim.contentScale)
        .background {
            GeometryReader { geo in
                let w = max(Double(geo.size.width), 20)
                let h = max(Double(geo.size.height), 20)
                LGCanvasHost2 { view in
                    sim.surface = view
                    sim.size = geo.size
                    sim.hovered = isHovered
                    view.usesCanvasTextures = false
                    view.cursorLightEnabled = true
                    view.onStep = { [weak sim] dt, reduced in
                        guard let s = sim else { return false }
                        if reduced {
                            // `still` in glass-layer.tsx: the glass neither swells nor lights up.
                            s.hoverX = LGSpring(x: 0, v: 0)
                            s.hoverY = LGSpring(x: 0, v: 0)
                            s.press = LGSpring(x: 0, v: 0)
                            s.scale = LGSpring(x: 1, v: 0)
                            s.flash = LGFlash()
                            return false
                        }
                        let maxScale = 1.0 + (2.0 * Self.maxGrowPx) / max(Double(s.size.width), 1.0)
                        let targetScale = s.pressed
                            ? min(Self.pressScale, maxScale)
                            : (s.hovered ? min(Self.hoverScale, maxScale) : 1.0)
                        let a = lgStepSpring(&s.hoverX, target: s.hovered ? 1 : 0, spec: LGSprings.hoverX, dt: dt)
                        let b = lgStepSpring(&s.hoverY, target: s.hovered ? 1 : 0, spec: LGSprings.hoverY, dt: dt)
                        let c = lgStepSpring(&s.press, target: s.pressed ? 1 : 0, spec: LGSprings.press, dt: dt)
                        let d = lgStepSpring(&s.scale, target: targetScale, spec: LGSprings.press, dt: dt)
                        let g = s.flash.step(dt: dt)
                        let nextScale = CGFloat(s.scale.x)
                        if abs(nextScale - s.contentScale) > 0.0005 {
                            DispatchQueue.main.async {
                                s.contentScale = nextScale
                            }
                        }
                        return a || b || c || d || g
                    }
                    view.onDrawEngine = { [weak sim] _, _, tokens, isDark, sizePt in
                        guard let s = sim else { return nil }
                        return uniforms(s, tokens: tokens, isDark: isDark, sizePt: sizePt, isHovered: isHovered)
                    }
                }
                .frame(width: w + Self.pad * 2, height: h + Self.pad * 2)
                .offset(x: -Self.pad, y: -Self.pad)
                .allowsHitTesting(false)
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !sim.pressed {
                        sim.pressed = true
                        sim.surface?.pressOriginInView = CGPoint(
                            x: value.location.x + CGFloat(Self.pad),
                            y: value.location.y + CGFloat(Self.pad)
                        )
                        sim.surface?.isPointerPressed = true
                        sim.flash.fire(
                            x: Double(value.startLocation.x) - Double(sim.size.width) / 2,
                            y: Double(value.startLocation.y) - Double(sim.size.height) / 2,
                            w: Double(sim.size.width), h: Double(sim.size.height))
                        sim.flash.held = true
                        sim.surface?.wake()
                    }
                }
                .onEnded { _ in
                    sim.pressed = false
                    sim.flash.held = false
                    sim.surface?.isPointerPressed = false
                    sim.surface?.wake()
                }
        )
        .onHover { inside in
            localHover = inside
            sim.hovered = inside || hovered
            sim.surface?.wake()
        }
        .onChange(of: hovered) { _, newVal in
            sim.hovered = newVal || localHover
            sim.surface?.wake()
        }
    }
}

// MARK: - 3, 4, 5, 6. Popup Surface Engine (GOOEY stretch / MORPH / MENU grow)


/// The glass of everything that opens over the page (menus, popovers, cards).
struct LGSurfaceCardBackground<S: InsettableShape>: View {
    let shape: S
    /// How much of the card's shadow shows (0 while it grows out of its control).
    var shadowAmount: Double = 1
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow
    @ObservedObject private var glass = GlassStore.shared

    /// Cyrus's popup glass (baked tint, a top sheen, a top-lit edge, a short shadow), kept
    /// over SURFACE_CARD's look; only the motion is the kit's.
    var body: some View {
        let dark = colorScheme == .dark
        shape
            .fill(.clear)
            .nativeGlass(in: shape,
                         tintOpacity: GlassMaterial.bakedTint,
                         tint: dark ? .black : .white,
                         frosted: !dark)
            .overlay(shape.fill((dark ? GlassMaterial.smoke(0.56) : GlassMaterial.mist(0.55)).opacity(glass.level.veilScale)))
            .overlay(
                shape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(dark ? 0.08 : 0.35), .clear],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: dark
                            ? [Color.white.opacity(0.26), Color.white.opacity(0.08)]
                            : [Color.white.opacity(0.92), Color.black.opacity(0.10)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            )
            .shadow(color: .black.opacity(Self.shadowOpacity * shadowAmount * (inWindow && !dark ? 0.6 : 1)),
                    radius: Self.shadowRadius, y: Self.shadowOffset)
    }

    static var shadowOpacity: Double { 0.18 }
    static var shadowRadius: CGFloat { 12 }
    static var shadowOffset: CGFloat { 5 }
}

/// A menu card on `SURFACE_CARD` glass, in glass-menu.tsx's `rounded-3xl`.
struct LiquidGlassMenuSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        content
            .clipShape(shape)
            .background { LGSurfaceCardBackground(shape: shape) }
    }
}

/// glass-menu.tsx `GlassMenuSubContent`: the kit's one motion for a card of
/// `SURFACE_CARD` glass that is not grown out of its control. It fades in where
/// it lies and out again: `transition-[opacity,scale] duration-150
/// ease-[cubic-bezier(0.23,1,0.32,1)]`, `data-[starting-style]` and
/// `data-[ending-style]` at `scale-[0.97] opacity-0`, the ending in 100 ms.
enum LGCardMotion {
    static let scale: CGFloat = 0.97
    static let enter = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.15)
    static let exit = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.10)
    static let exitDuration: TimeInterval = 0.10
    /// For a card that leaves by being taken out of the view tree.
    static func transition(anchor: UnitPoint) -> AnyTransition {
        .asymmetric(insertion: .identity,
                    removal: AnyTransition.scale(scale: scale, anchor: anchor)
                        .combined(with: .opacity).animation(exit))
    }
}

/// Whether a card hosted in its own panel is shown: set to false, it plays
/// `LGCardMotion.exit` before the panel goes.
@MainActor
final class LGPresence: ObservableObject {
    @Published var shown = true
}

/// A popup's card: `SURFACE_CARD` glass with `LGCardMotion`. `anchor` is the
/// `--transform-origin` (the side facing what opened it).
struct LiquidGlassPopupChrome<Content: View>: View {
    var cornerRadius: CGFloat = 24
    var anchor: UnitPoint = .top
    @ObservedObject var presence: LGPresence = LGPresence()
    @ViewBuilder var content: () -> Content

    /// Set by a window that hosts the card (`MenuCardWindow`): the window plays the motion
    /// once it is on screen (`LGCardPresenceMotion`), so the card does not play its own.
    @Environment(\.lgCardMotionByHost) private var motionByHost
    /// Set by a window that draws the card's shadow itself (`MenuCardWindow` while it
    /// grows the card out of its control), so the card draws none.
    @Environment(\.lgCardShadowByHost) private var shadowByHost
    @State private var appeared = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shown = motionByHost || (appeared && presence.shown)
        content()
            .clipShape(shape)
            .background { LGSurfaceCardBackground(shape: shape, shadowAmount: shadowByHost ? 0 : 1) }
            .scaleEffect(shown ? 1 : LGCardMotion.scale, anchor: anchor)
            .opacity(shown ? 1 : 0)
            .transition(LGCardMotion.transition(anchor: anchor))
            .onAppear { withAnimation(LGCardMotion.enter) { appeared = true } }
            .animation(presence.shown ? LGCardMotion.enter : LGCardMotion.exit, value: presence.shown)
    }
}

private struct LGGrowMenuInactiveKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var lgGrowMenuInactive: Bool {
        get { self[LGGrowMenuInactiveKey.self] }
        set { self[LGGrowMenuInactiveKey.self] = newValue }
    }
}

private struct LGCardShadowByHostKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var lgCardShadowByHost: Bool {
        get { self[LGCardShadowByHostKey.self] }
        set { self[LGCardShadowByHostKey.self] = newValue }
    }
}

private struct LGCardMotionByHostKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var lgCardMotionByHost: Bool {
        get { self[LGCardMotionByHostKey.self] }
        set { self[LGCardMotionByHostKey.self] = newValue }
    }
}

/// LGCardMotion driven by the window a card lives in: `presence.shown` goes true once the
/// window is on screen (150 ms in) and false before it is taken away (100 ms out).
struct LGCardPresenceMotion: ViewModifier {
    @ObservedObject var presence: LGPresence
    var anchor: UnitPoint
    func body(content: Content) -> some View {
        content
            .environment(\.lgCardMotionByHost, true)
            .scaleEffect(presence.shown ? 1 : LGCardMotion.scale, anchor: anchor)
            .opacity(presence.shown ? 1 : 0)
            .animation(presence.shown ? LGCardMotion.enter : LGCardMotion.exit, value: presence.shown)
    }
}

// MARK: - GlassMenu grow (glass-menu.tsx + glass-popup.tsx `opening: 'grow'`)

/// glass-popup.tsx `createMorph`, the `opening: 'grow'` branch: one spring,
/// `open`, stepped every frame by `stepSpring` towards 1 (open) or 0 (shut).
/// Turned round half way, it carries on from where it is at the speed it has.
/// The stage stays mounted until the spring is back on the control
/// (`open.x <= 0.012 && |open.v| <= 0.15`), so closing is the same path back.
@MainActor
final class LGGrowDriver: ObservableObject {
    /// The per-frame values, on their own object: only the stage reads them, so
    /// the trigger and the hidden measuring copy of the list are not rebuilt every frame.
    let phase = LGGrowPhase()
    /// Out of the control and not landed back yet.
    @Published private(set) var mounted = false

    private var open = LGSpring(x: 0, v: 0)
    private var out: Double = 0
    private var goal: Double = 0
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    /// engine.ts `QUICK.menu` in place of `MENU.open` / `MENU.close` (the page's tempo is `quick`).
    var quick = LGTempo.quick

    /// The popup opened or shut. `byKey`: from the keyboard, at once and without motion.
    func set(open isOpen: Bool, byKey: Bool = false) {
        goal = isOpen ? 1 : 0
        if byKey || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            advance(dt: 0, still: true)
            return
        }
        if isOpen { mounted = true }
        start()
    }

    private func start() {
        guard link == nil else { return }
        // The screen the menu is on (it opens under the pointer), so the link runs at
        // that display's rate; ProMotion screens are asked for 120 Hz.
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = .motion
        l.add(to: .main, forMode: .common)
        link = l
        last = 0
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        // First frame: one frame of this display, not a fixed 1/60 s.
        let first = l.targetTimestamp > now ? min(l.targetTimestamp - now, 1.0 / 60.0) : 1.0 / 60.0
        let dt = last == 0 ? first : min(max(now - last, 0), 1.0 / 20.0)
        last = now
        if !advance(dt: dt, still: false) { stop() }
    }

    /// `advance` (grows) + `stepItems` (grows).
    @discardableResult
    private func advance(dt: Double, still: Bool) -> Bool {
        if still {
            open = LGSpring(x: goal, v: 0)
            stepItems(dt: dt, still: true)
            publish()
            mounted = goal > 0
            stop()
            return false
        }
        // One spring, both ways.
        let spec = LGGrow.spec(open: goal > 0, quick: quick)
        var moving = lgStepSpring(&open, target: goal, spec: spec, dt: dt)
        stepItems(dt: dt, still: false)
        // Back on the control, as good as still: the popup leaves.
        if goal == 0 && open.x <= 0.012 && abs(open.v) <= 0.15 {
            open = LGSpring(x: 0, v: 0)
            stepItems(dt: dt, still: true)
            mounted = false
            moving = false
        }
        publish()
        return moving
    }

    private func stepItems(dt: Double, still: Bool) {
        // The whole list is in its place from the start: it shows as the glass opens over it.
        let follows = still ? goal
            : lgSmooth(LGMenu.contentFrom, max(LGMenu.contentTo, LGMenu.contentFrom + 0.01), lgClamp(open.x))
        // Closing, the content goes ahead of the glass, in MENU.closeFade seconds.
        out = (!still && goal == 0)
            ? min(follows, max(0, out - dt / max(LGMenu.closeFade, 0.01)))
            : follows
    }

    private func publish() {
        let next = LGGrowPhase.Value(p: open.x, out: out)
        if phase.value != next { phase.value = next }
    }
}

/// The spring `p` (0 on the control, 1 at the menu's box, past it while it lands) and
/// `out` (how much of the list shows), published together once a frame.
@MainActor
final class LGGrowPhase: ObservableObject {
    struct Value: Equatable { var p: Double = 0; var out: Double = 0 }
    @Published var value = Value()
}

/// Reads the per-frame phase so only the stage is rebuilt on each frame.
private struct LGGrowStageHost<Content: View>: View {
    @ObservedObject var phase: LGGrowPhase
    let trigger: CGSize
    let list: CGSize
    let gap: CGFloat
    let panelRadius: CGFloat
    let hovered: Bool
    let frameBox: LGGrowFrameBox
    @ViewBuilder let content: () -> Content

    var body: some View {
        LGGrowStage(p: phase.value.p, contentOut: phase.value.out,
                    trigger: trigger, list: list, gap: gap, panelRadius: panelRadius,
                    hovered: hovered, frameBox: frameBox, content: content)
    }
}

/// GlassMenu (glass-menu.tsx on glass-popup.tsx `opening: 'grow'`): a round
/// glass trigger whose glass grows into the menu below it, trailing-aligned
/// (`align="end"`, `sideOffset` 8). Kept from upstream with one change Cyrus
/// asked for: the trigger keeps its label while the menu is out.
struct LiquidGlassGrowMenu<Label: View, Content: View>: View {
    @Binding var isOpen: Bool
    var triggerSize: CGFloat = 32
    /// Space between the trigger and the menu (`sideOffset`).
    var gap: CGFloat = 8
    /// glass-menu.tsx SURFACE `rounded-3xl`.
    var panelRadius: CGFloat = 24
    @ViewBuilder var label: () -> Label
    @ViewBuilder var content: () -> Content

    /// Set on a copy that is drawn but not shown: it ignores `isOpen`, so only the copy
    /// on screen grows its menu (the shared flag is read by both).
    @Environment(\.lgGrowMenuInactive) private var inactive
    @StateObject private var driver = LGGrowDriver()
    @State private var hovering = false
    @State private var listSize: CGSize = .zero
    @State private var monitor: Any?
    @State private var frameBox = LGGrowFrameBox()
    @State private var closingByKey = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            label()
                .frame(width: triggerSize - 6, height: triggerSize - 6)
                .background {
                    LiquidGlassButtonGroup(orientation: .horizontal, hovered: hovering || isOpen) {
                        Color.clear.frame(width: triggerSize - 6, height: triggerSize - 6)
                    }
                }
                .padding(3)
                .contentShape(Circle())
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { hovering = $0 }
        .overlay(alignment: .topTrailing) {
            if driver.mounted {
                LGGrowStageHost(phase: driver.phase,
                            trigger: CGSize(width: triggerSize, height: triggerSize),
                            list: listSize, gap: gap, panelRadius: panelRadius,
                            hovered: hovering && !isOpen,
                            frameBox: frameBox,
                            content: { content().fixedSize() })
                    .allowsHitTesting(isOpen)
            }
        }
        // The list is measured before the first open, off screen.
        .background {
            content().fixedSize()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { listSize = $0 }
                .hidden()
                .allowsHitTesting(false)
        }
        .onChange(of: isOpen && !inactive) { _, open in
            driver.set(open: open, byKey: closingByKey)
            closingByKey = false
            if open { installMonitor() } else { removeMonitor() }
        }
        .onDisappear { removeMonitor() }
    }

    /// A press anywhere but the trigger and the menu closes it; Esc shuts it at
    /// once (glass-popup.tsx: a key opens and shuts the surface without motion).
    private func installMonitor() {
        removeMonitor()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    closingByKey = true
                    isOpen = false
                    return nil
                }
                return event
            }
            guard let view = event.window?.contentView else {
                DispatchQueue.main.async { isOpen = false }
                return event
            }
            let p = view.convert(event.locationInWindow, from: nil)
            let top = CGPoint(x: p.x, y: view.isFlipped ? p.y : view.bounds.height - p.y)
            if let frame = frameBox.frame, !frame.contains(top) {
                DispatchQueue.main.async { isOpen = false }
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// This menu's open frame (trigger + list) in its window, top-left origin, for
/// its dismissal monitor.
final class LGGrowFrameBox { var frame: CGRect? }

/// The list's clip while the glass is smaller than it: the glass's rounded rect in
/// the stage, or the whole stage once it is not.
private struct LGGrowClip: InsettableShape {
    var rect: CGRect?
    var radius: Double
    var inset: CGFloat = 0
    func path(in bounds: CGRect) -> Path {
        guard let rect else { return Path(bounds) }
        let r = rect.insetBy(dx: inset, dy: inset)
        guard r.width > 0, r.height > 0 else { return Path() }
        return Path(roundedRect: r, cornerRadius: max(CGFloat(radius) - inset, 0), style: .continuous)
    }
    func inset(by amount: CGFloat) -> LGGrowClip {
        var c = self
        c.inset += amount
        return c
    }
}

/// `LGSurfaceCardBackground` for the growing shape. The native glass stays at the
/// menu's own box for the whole motion and is cut to the shape: resizing a
/// `glassEffect` every frame is slow, and the window server moves its geometry on its
/// own clock, so it trails the shape drawn over it. The veil, sheen, edge and shadow
/// are paths and follow the shape exactly.
private struct LGGrowCardGlass: View {
    let stage: CGSize
    let shapeRect: CGRect
    let radius: Double
    let restRect: CGRect
    let restRadius: CGFloat
    let shadowAmount: Double
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.inNotchiWindow) private var inWindow

    var body: some View {
        let dark = colorScheme == .dark
        let shape = LGGrowClip(rect: shapeRect, radius: radius)
        let rest = RoundedRectangle(cornerRadius: restRadius, style: .continuous)
        let H = max(stage.height, 1)
        let top = UnitPoint(x: 0.5, y: shapeRect.minY / H)
        let mid = UnitPoint(x: 0.5, y: shapeRect.midY / H)
        let bottom = UnitPoint(x: 0.5, y: shapeRect.maxY / H)
        ZStack(alignment: .topLeading) {
            rest.fill(.clear)
                .nativeGlass(in: rest,
                             tintOpacity: GlassMaterial.bakedTint,
                             tint: dark ? .black : .white,
                             frosted: !dark)
                .frame(width: restRect.width, height: restRect.height)
                .offset(x: restRect.minX, y: restRect.minY)
                .frame(width: stage.width, height: stage.height, alignment: .topLeading)
                .clipShape(shape)
            // The shadow is the veil path's, not the whole group's, so there is no offscreen
            // pass every frame. A shadow takes its source's alpha: divided back out here.
            let veil = dark ? 0.56 : 0.55
            shape.fill(dark ? GlassMaterial.smoke(veil) : GlassMaterial.mist(veil))
                .shadow(color: .black.opacity(min((inWindow && !dark ? 0.11 : 0.18) * shadowAmount / veil, 1)), radius: 12, y: 5)
            shape.fill(LinearGradient(colors: [Color.white.opacity(dark ? 0.08 : 0.35), .clear],
                                      startPoint: top, endPoint: mid))
            shape.strokeBorder(
                LinearGradient(colors: dark
                                   ? [Color.white.opacity(0.26), Color.white.opacity(0.08)]
                                   : [Color.white.opacity(0.92), Color.black.opacity(0.10)],
                               startPoint: top, endPoint: bottom),
                lineWidth: 1)
        }
        .frame(width: stage.width, height: stage.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// glass-popup.tsx `measure` (the `grown` shape), `lensFor` (the control's
/// glass giving way to the card's by `card`), the card's CSS shadow at `out`,
/// and `carry` (the list cut to the glass while it is smaller, softened while
/// it fades). Laid out in a stage whose top-trailing corner is the trigger's.
private struct LGGrowStage<Content: View>: View {
    let p: Double
    let contentOut: Double
    let trigger: CGSize
    let list: CGSize
    let gap: CGFloat
    let panelRadius: CGFloat
    let hovered: Bool
    let frameBox: LGGrowFrameBox
    @ViewBuilder let content: () -> Content

    var body: some View {
        let W = max(Double(list.width), Double(trigger.width))
        let H = Double(trigger.height + gap) + Double(list.height)
        // The control's box (body) and the surface's (c), in the stage.
        let bhx = Double(trigger.width) / 2, bhy = Double(trigger.height) / 2
        let bcx = W - bhx, bcy = bhy
        let cW = Double(list.width), cH = Double(list.height)
        let ccx = W - cW / 2, ccy = Double(trigger.height + gap) + cH / 2
        // The surface lies below the control: it pours down first (alongY).
        // (Past the end the spring is followed as it is: the shape lands a little past its box and comes back.)
        let px = LGGrow.ease(p, leads: false), py = LGGrow.ease(p, leads: true)
        let hx = max(lgLerp(bhx, cW / 2, px), 0.5)
        let hy = max(lgLerp(bhy, cH / 2, py), 0.5)
        let cx = lgLerp(bcx, ccx, px)
        let cy = lgLerp(bcy, ccy, py)
        // Corners: from the control's (a pill) to the surface's own, no tighter than MENU.round of the shorter side on the way.
        let half = min(hx, hy)
        let far = lgClamp(p)
        let own = lgLerp(min(bhx, bhy), min(Double(panelRadius), half), far)
        let roundR = min(half, max(own, 2 * LGMenu.round * half))
        let r = min(half, lgLerp(own, roundR, 1 - lgSmooth(LGMenu.roundFrom, max(LGMenu.roundUntil, LGMenu.roundFrom + 0.01), far)))
        // How far the surface sticks out of the control: its shadow comes with it.
        let shapeOut = lgSmooth(0, 48, 2 * max(hx - bhx, hy - bhy))
        let card = lgSmooth(LGMenu.frostFrom, max(LGMenu.frostTo, LGMenu.frostFrom + 0.01), far)
        let out = contentOut
        // The list is cut to the glass only while it shows and the glass is still smaller on some side.
        let inset = [ (cy - hy) - (ccy - cH / 2), (ccx + cW / 2) - (cx + hx),
                      (ccy + cH / 2) - (cy + hy), (cx - hx) - (ccx - cW / 2) ]
        let cut = out > 0 && inset.contains { $0 > 0.5 }
        let soft = out > 0 && out < 1 ? LGMenu.contentBlur * (1 - out) : 0
        ZStack(alignment: .topLeading) {
            ZStack {
                // The control's glass (clear, lit), `strength: 1 - card`. Its Metal view is
                // resized and redrawn on every frame it is in the tree, so it leaves once the
                // card's glass covers it (`card` reaches 1 at far = MENU.frostTo).
                if card < 0.999 {
                    LiquidGlassButtonGroup(orientation: .horizontal, hovered: hovered, cornerRadius: r) {
                        Color.clear.frame(width: max(2 * hx - 6, 1), height: max(2 * hy - 6, 1))
                    }
                    .opacity(1 - card)
                }
            }
            .frame(width: 2 * hx, height: 2 * hy)
            .position(x: cx, y: cy)

            // The card's glass (SURFACE_CARD), its CSS shadow at `out`.
            LGGrowCardGlass(stage: CGSize(width: W, height: H),
                            shapeRect: CGRect(x: cx - hx, y: cy - hy, width: 2 * hx, height: 2 * hy),
                            radius: r,
                            restRect: CGRect(x: ccx - cW / 2, y: ccy - cH / 2, width: cW, height: cH),
                            restRadius: panelRadius,
                            shadowAmount: shapeOut)
                .opacity(card)

            // The list stays in its place; the glass opens over it.
            content()
                .frame(width: list.width, height: list.height)
                .position(x: ccx, y: ccy)
                // A clip path, not a mask: a mask renders the list and the mask
                // into offscreen layers on every frame.
                .clipShape(LGGrowClip(rect: cut ? CGRect(x: cx - hx, y: cy - hy, width: 2 * hx, height: 2 * hy) : nil,
                                      radius: r))
                .opacity(out)
                .blur(radius: soft > 0.05 ? soft : 0)
                .allowsHitTesting(out > 0.5)
        }
        .frame(width: W, height: H, alignment: .topLeading)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frameBox.frame = $0 }
    }
}

#if DEBUG
/// Off-screen pictures: the grow menu held at frames of its opening and closing (120 a second).
struct LGGrowStills<Content: View>: View {
    let list: CGSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        let opening = LGGrow.frames(from: LGSpring(x: 0, v: 0), open: true)
        let closing = LGGrow.frames(from: LGSpring(x: 1, v: 0), open: false)
        HStack(alignment: .top, spacing: 14) {
            ForEach([4, 8, 12, 18, 30, 60], id: \.self) { still(opening[min($0, opening.count - 1)].x, closing: false) }
            ForEach([6, 12, 18], id: \.self) { still(closing[min($0, closing.count - 1)].x, closing: true) }
        }
    }

    private func still(_ p: Double, closing: Bool) -> some View {
        LGGrowStage(p: p, contentOut: closing ? 0 : LGGrow.content(p), trigger: CGSize(width: 32, height: 32),
                    list: list, gap: 8, panelRadius: 24, hovered: false, frameBox: LGGrowFrameBox(), content: content)
    }
}
#endif

// MARK: - 6b. GlassSwap (glass-layer.tsx)

/// What a button says, changing: the new words come in letter by letter, each out of a blur
/// and the dark (`glass-letter`: 0.4 s ease-out, 0.01 s apart, 10 px). Nothing plays for the
/// words that were there from the start. Under reduced motion they fade in, 0.15 s.
struct LGSwapText: View {
    let text: String
    @State private var shown = LGSwapTurn()

    var body: some View {
        let turn = shown.turn(for: text)
        if turn == 0 {
            Text(text)
        } else {
            LGSwapLetters(text: text).id(turn)
        }
    }
}

/// An icon that changes rises in as one piece out of a soft blur (`glass-in`: 0.38 s
/// cubic-bezier(.2,.8,.2,1) from 4 px below, 3 px of blur).
struct LGSwapIcon: View {
    let name: String
    @State private var shown = LGSwapTurn()

    var body: some View {
        let turn = shown.turn(for: name)
        if turn == 0 {
            Image(icon: name)
        } else {
            LGSwapRise(name: name).id(turn)
        }
    }
}

/// Counted while the view is drawn, so the new look is there in the same frame as the change.
@MainActor private final class LGSwapTurn {
    private var look: String?
    private var count = 0
    func turn(for next: String) -> Int {
        if let look, look != next { count += 1 }
        look = next
        return count
    }
}

private struct LGSwapLetters: View {
    let text: String
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Each letter is the whole text with the others clear, so it stands where it stands in it.
        ZStack {
            ForEach(Array(text.indices.enumerated()), id: \.offset) { i, at in
                Text(only(at))
                    .blur(radius: on || reduceMotion ? 0 : 10)
                    .brightness(on || reduceMotion ? 0 : -1)
                    .opacity(on ? 1 : 0)
                    .animation(reduceMotion ? .easeOut(duration: 0.15) : .easeOut(duration: 0.4).delay(Double(i) * 0.01), value: on)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .onAppear { on = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private func only(_ at: String.Index) -> AttributedString {
        var before = AttributedString(text[..<at]), after = AttributedString(text[text.index(after: at)...])
        before.foregroundColor = .clear
        after.foregroundColor = .clear
        return before + AttributedString(String(text[at])) + after
    }
}

private struct LGSwapRise: View {
    let name: String
    @State private var on = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(icon: name)
            .blur(radius: on || reduceMotion ? 0 : 3)
            .offset(y: on || reduceMotion ? 0 : 4)
            .opacity(on ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.38), value: on)
            .onAppear { on = true }
    }
}

// MARK: - 7. Gather Page Ripple Overlay (glass-gather.ts)

/// Plays the verbatim GlimmScope / `gatherPage` Metal shader (360ms inward pull +
/// 220ms release + 1100ms radial crest/trough/wake + RGB split) when a toast arrives.
@MainActor
final class LiquidGlassGatherView: NSView {
    private let metalLayer = CAMetalLayer()
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var originPt: CGPoint = .zero
    private var snapshotTex: MTLTexture?
    /// The ring of blur around the place the page leans in towards (pt):
    /// GATHER.haze, or ARRIVE.haze (40) for a toast.
    private var haze: Double = LGGather.haze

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

    func trigger(at origin: CGPoint, sourceView: NSView, haze: Double = LGGather.haze) {
        self.haze = haze
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let dev = LiquidGlassMetalContext.shared.device,
              let queue = LiquidGlassMetalContext.shared.commandQueue else { return }
        let scale = min(window?.backingScaleFactor ?? 2.0, 2.0)
        let w = max(2, Int(round(bounds.width * scale)))
        let h = max(2, Int(round(bounds.height * scale)))
        guard let (ctx, tex) = LiquidGlassMetalContext.shared.makeBitmapAndTexture(width: w, height: h, mipmapped: true) else { return }

        // Snapshot source view into the mipmapped Metal texture
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        sourceView.layer?.render(in: ctx)
        ctx.restoreGState()
        if let data = ctx.data {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        }
        if let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
        }
        _ = dev
        snapshotTex = tex
        originPt = origin
        metalLayer.drawableSize = CGSize(width: w, height: h)
        metalLayer.contentsScale = scale
        startTime = CACurrentMediaTime()
        displayLink?.invalidate()
        let link = self.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = .motion
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let elapsedMs = (link.timestamp - startTime) * 1000.0
        let totalMs = LGGather.inMs + LGGather.runMs
        guard elapsedMs < totalMs,
              let tex = snapshotTex,
              let pipe = LiquidGlassMetalContext.shared.gatherPipeline,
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

        let span = min(LGGather.span, max(Double(bounds.width), Double(bounds.height)))
        let reach = LGGather.reach * span
        let scale = lgClamp(span / 600.0, 0.25, 1)

        /// How far in the page is; the haze goes with it.
        let gather: Double
        let ring: Double
        let front: Double

        if elapsedMs < LGGather.inMs {
            let p = lgClamp(elapsedMs / LGGather.inMs)
            gather = lgSmooth(0, 1, p) * p
            ring = 0
            front = 0
        } else {
            let since = elapsedMs - LGGather.inMs
            let k = lgClamp(since / LGGather.runMs)
            gather = pow(max(0, 1 - since / LGGather.releaseMs), 2)
            front = reach * (LGGather.peek + (1.0 - LGGather.peek) * (1.0 - pow(1.0 - k, 2.4)))
            ring = pow(1.0 - k, 1.2) * lgSmooth(0, 1, since / LGGather.ramp) * lgSmooth(0, 1, since / LGGather.ringIn)
        }

        let width = (0.5 * reach) / sqrt(LGGather.tight)
        var u = LGGatherUniforms()
        u.res_dpr_span = SIMD4<Float>(Float(bounds.width), Float(bounds.height), Float(metalLayer.contentsScale), Float(span))
        u.origin_reach_scale = SIMD4<Float>(Float(originPt.x), Float(originPt.y), Float(reach), Float(scale))
        u.gather_haze_front_w = SIMD4<Float>(Float(gather), Float(gather), Float(front), Float(width))
        u.ring_lean_split = SIMD4<Float>(Float(ring), Float(LGGather.pull), Float(LGGather.falloff), Float(LGGather.split))
        u.wave = SIMD4<Float>(Float(haze), Float(LGGather.crest), Float(LGGather.trough), Float(LGGather.wake))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
            enc.setRenderPipelineState(pipe)
            enc.setFragmentBytes(&u, length: MemoryLayout<LGGatherUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

/// Reusable Toast card with `SURFACE_CARD` frosted glass and swipe-to-dismiss.
struct LiquidGlassToastCard<Content: View>: View {
    var onDismiss: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var dragX: CGFloat = 0

    var body: some View {
        content()
            .background {
                let toastShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
                toastShape
                    .fill(.clear)
                    .nativeGlass(in: toastShape,
                                 tintOpacity: GlassMaterial.bakedTint,
                                 tint: colorScheme == .dark ? .black : .white,
                                 frosted: colorScheme != .dark)
                    .overlay(toastShape.fill(colorScheme == .dark ? GlassMaterial.smoke(0.56) : GlassMaterial.mist(0.55)))
                    .overlay(toastShape.strokeBorder(colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.10), lineWidth: 1))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.08), radius: 16, y: 6)
            }
            .offset(x: dragX)
            .opacity(max(0.2, 1.0 - Double(abs(dragX)) / 180.0))
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in dragX = value.translation.width }
                    .onEnded { value in
                        if abs(value.translation.width) > 80 {
                            withAnimation(.easeOut(duration: 0.18)) {
                                dragX = value.translation.width > 0 ? 240 : -240
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                onDismiss?()
                            }
                        } else {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                                dragX = 0
                            }
                        }
                    }
            )
    }
}

// MARK: - 8. Liquid Glass Dropdown / Context Menu (glass-dropdown-menu.tsx)

enum LGDropdownEntry: Identifiable {
    case item(
        id: String = UUID().uuidString,
        title: String,
        systemImage: String? = nil,
        destructive: Bool = false,
        disabled: Bool = false,
        action: () -> Void
    )
    case separator(id: String = UUID().uuidString)
    /// A row of emoji reactions; `selected` are the ones the message has.
    case reactions(id: String = UUID().uuidString, selected: [String], toggle: (String) -> Void)

    var id: String {
        switch self {
        case .item(let id, _, _, _, _, _): return id
        case .separator(let id): return id
        case .reactions(let id, _, _): return id
        }
    }

    var isSeparator: Bool {
        if case .separator = self { return true }
        return false
    }
}

/// The keyboard's row in an open `LGMenuList` (UI SDK's Menu, which owns the keys
/// upstream): the arrows move it past separators and disabled rows, Home and End go to
/// the ends, letters go to the next row that starts with them, Return and Space pick.
@MainActor
final class LGMenuCursor: ObservableObject {
    @Published private(set) var id: String?
    private var typed = ""
    private var typedAt = 0.0

    /// A menu that opens again starts with no row marked.
    func reset() {
        if id != nil { id = nil }
        typed = ""
    }

    private static func rows(_ entries: [LGDropdownEntry]) -> [(id: String, title: String, action: () -> Void)] {
        entries.compactMap {
            if case .item(let id, let title, _, _, let disabled, let action) = $0, !disabled { return (id, title, action) }
            return nil
        }
    }

    /// Whether the key was the menu's. `close` runs before a picked row's action.
    func handle(_ event: NSEvent, entries: [LGDropdownEntry], close: () -> Void) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let rows = Self.rows(entries)
        guard !rows.isEmpty else { return false }
        let at = rows.firstIndex { $0.id == id }
        func go(_ i: Int) {
            MenuHoverScope.keyboardMoved()
            id = rows[(i + rows.count) % rows.count].id
        }
        switch event.keyCode {
        case 125: go(at.map { $0 + 1 } ?? 0)
        case 126: go(at.map { $0 - 1 } ?? rows.count - 1)
        case 115: go(0)
        case 119: go(rows.count - 1)
        case 36, 76, 49:
            guard let at else { return false }
            let action = rows[at].action
            close()
            DispatchQueue.main.async { action() }
        default:
            guard let text = event.charactersIgnoringModifiers, let c = text.unicodeScalars.first,
                  CharacterSet.alphanumerics.contains(c) else { return false }
            let now = event.timestamp
            typed = now - typedAt < 0.5 ? typed + text : text
            typedAt = now
            // One letter starts at the next row; more letters may stay on this one.
            let from = (at ?? -1) + (typed.count > 1 ? 0 : 1)
            for k in 0..<rows.count {
                let i = (max(from, 0) + k) % rows.count
                if rows[i].title.lowercased().hasPrefix(typed.lowercased()) { go(i); break }
            }
        }
        return true
    }
}

/// The shared menu list: `MenuCardRow` rows at the model picker's metrics, each with its
/// icon, red destructive rows and a `current/15` rule for separators.
struct LGMenuList: View {
    let entries: [LGDropdownEntry]
    @ObservedObject var cursor = LGMenuCursor()
    var onClose: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let ink: Color = colorScheme == .dark ? .white : Color(red: 23 / 255, green: 23 / 255, blue: 23 / 255)
        let red: Color = colorScheme == .dark
            ? Color(red: 248 / 255, green: 113 / 255, blue: 113 / 255)   // red-400
            : Color(red: 220 / 255, green: 38 / 255, blue: 38 / 255)     // red-600
        VStack(alignment: .leading, spacing: MenuCard.rowSpacing) {
            ForEach(entries) { entry in
                switch entry {
                case .separator:
                    Rectangle()
                        .fill(ink.opacity(0.15))
                        .frame(height: 1)
                        .padding(.horizontal, MenuCard.pickerRowPad)
                        .padding(.vertical, MenuCard.pickerRuleGap)
                case .reactions(_, let selected, let toggle):
                    Color.clear
                        .frame(height: MenuCard.pickerRowHeight)
                        .overlay(alignment: .leading) {
                            LGReactionRow(ink: ink, selected: selected) { emoji in
                                onClose()
                                DispatchQueue.main.async { toggle(emoji) }
                            }
                        }
                case .item(let id, let title, let systemImage, let destructive, let disabled, let action):
                    // The menu cards' row (`MenuCardRow` at the picker's metrics), so a
                    // right-click menu reads like every other menu.
                    MenuCardRow(
                        title: title,
                        symbol: systemImage,
                        dimmed: disabled,
                        tint: destructive ? red : nil,
                        fontSize: MenuCard.pickerFontSize,
                        height: MenuCard.pickerRowHeight,
                        horizontalPadding: MenuCard.pickerRowPad,
                        selected: cursor.id == id) {
                            guard !disabled else { return }
                            onClose()
                            DispatchQueue.main.async { action() }
                        }
                }
            }
        }
        .environment(\.menuCardLight, colorScheme == .light)
        .padding(MenuCard.cardPad)
        .frame(minWidth: MenuCard.pickerCardWidth, alignment: .leading)
        .fixedSize()
    }
}

/// A menu of actions that grows out of the control it belongs to (glass-menu.tsx): the
/// menu cards' window (`MenuCardWindow`) with the list and its keys. For a control a click
/// opens; a right click has no control to grow from (`LiquidGlassContextMenuPanel`).
struct LGActionMenu: ViewModifier {
    @Binding var isOpen: Bool
    let entries: () -> [LGDropdownEntry]
    @Environment(\.colorScheme) private var scheme
    @State private var cursor = LGMenuCursor()

    func body(content: Content) -> some View {
        content
            .modifier(MenuCardWindow(open: isOpen, onDismiss: { _ in isOpen = false }, card: {
                AnyView(LiquidGlassPopupChrome {
                    LGMenuList(entries: entries(), cursor: cursor, onClose: { isOpen = false })
                }
                .environment(\.colorScheme, scheme))
            }))
            .environment(\.menuCardLight, scheme == .light)
            .holdsPanelWhilePresented(isOpen)
            .modifier(LGMenuKeys(isOpen: isOpen, cursor: cursor, entries: entries, close: { isOpen = false }))
            .onDisappear { isOpen = false }
    }
}

/// The keyboard of an open menu that is not a window of its own keys: `LGMenuCursor`'s, and
/// Escape. (Entries need ids of their own: the keys and the list each make them.)
struct LGMenuKeys: ViewModifier {
    let isOpen: Bool
    let cursor: LGMenuCursor
    let entries: () -> [LGDropdownEntry]
    let close: () -> Void
    /// Off for a menu that takes Escape itself (`LiquidGlassGrowMenu`).
    var escapes = true
    @State private var keys: Any?

    func body(content: Content) -> some View {
        content
            .onChange(of: isOpen) { _, open in open ? listen() : silence() }
            .onDisappear { silence() }
    }

    private func listen() {
        silence()
        cursor.reset()
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if escapes, event.keyCode == 53 {
                close()
                return nil
            }
            return cursor.handle(event, entries: entries(), close: close) ? nil : event
        }
    }

    private func silence() {
        if let keys { NSEvent.removeMonitor(keys) }
        keys = nil
    }
}

/// The one highlight every menu, dropdown and picker row uses: pointer hover,
/// the keyboard cursor, and the row whose submenu is open. It is the pin /
/// sidebar capsule's glass (`LiquidGlassButtonGroup`). On hover the glass
/// body swells past its frame by `LGLayer.hoverGrow` of its height on every
/// side, and its springs overshoot that by about a third; a menu's scroll
/// view clips at the row's edges and cut the pill's ends off. The pill is
/// inset by that peak plus its 1pt rim, so it stays inside the row.
struct MenuHighlight: View {
    static let fade = Animation.easeOut(duration: 0.14)

    var body: some View {
        GeometryReader { geo in
            let inset = min(geo.size.width, geo.size.height) * LGLayer.hoverGrow * 1.35 + 1
            LiquidGlassButtonGroup(orientation: .horizontal, hovered: true, darkFill: 0.44) { Color.clear }
                .padding(inset)
        }
        .allowsHitTesting(false)
        .transition(.opacity.animation(Self.fade))
    }
}

/// Which menu row the pointer is on, app-wide (there is one pointer). A row's
/// `selected` highlight (keyboard cursor, armed value) shows only while no row
/// is under the pointer, so a menu never shows two highlights. An arrow key
/// hands the highlight back to the keyboard cursor (`keyboardMoved`).
@MainActor
final class MenuHoverScope: ObservableObject {
    static let shared = MenuHoverScope()
    @Published private(set) var hovered: UUID?

    func hover(_ id: UUID, _ inside: Bool) {
        if inside { if hovered != id { hovered = id } }
        else if hovered == id { hovered = nil }
    }

    static func keyboardMoved() {
        if shared.hovered != nil { shared.hovered = nil }
    }
}

/// Message reactions offered at the top of a message's context menu.
enum MessageReactions {
    static let all = ["👌", "❌", "❓", "👍", "👎", "❤️", "🎉", "👀", "🚀", "🙏"]
}

/// The emoji row at the top of a context menu: horizontally scrollable strip
/// constrained to the menu's width, with leading alignment matching menu rows.
struct LGReactionRow: View {
    let ink: Color
    let selected: [String]
    let pick: (String) -> Void
    @State private var hovered: String? = nil
    @State private var id = UUID()

    var body: some View {
        NotchScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(MessageReactions.all, id: \.self) { emoji in
                    let on = selected.contains(emoji)
                    Button {
                        ReactionPickSource.picked(emoji, in: id)
                        pick(emoji)
                    } label: {
                        Text(emoji)
                            .font(.system(size: (emoji == "❌" || emoji == "❓") ? 13 : 15))
                            .scaleEffect(hovered == emoji ? MessageMotion.emojiHoverScale : 1)
                            .animation(MessageMotion.emojiHover.animation, value: hovered == emoji)
                            .modifier(ReactionPickSource(picker: id, emoji: emoji))
                            .frame(width: 30, height: 30)
                            .background {
                                if on {
                                    Circle().fill(ink.opacity(0.08))
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside {
                            if hovered != emoji {
                                hovered = emoji
                                Haptics.alignment()
                            }
                        } else if hovered == emoji {
                            hovered = nil
                        }
                    }
                }
            }
            .padding(.horizontal, MenuCard.pickerRowPad - 4)
        }
    }
}

private struct LiquidGlassDropdownListView: View {
    let entries: [LGDropdownEntry]
    let cursor: LGMenuCursor
    let presence: LGPresence
    let onClose: () -> Void

    var body: some View {
        LiquidGlassPopupChrome(cornerRadius: 24, anchor: .topLeading, presence: presence) {
            LGMenuList(entries: entries, cursor: cursor, onClose: onClose)
        }
        .padding(20)
    }
}

@MainActor
final class LiquidGlassContextMenuPanel {
    private static var active: LiquidGlassContextMenuPanel?

    private let panel: NSPanel
    private let presence = LGPresence()
    private let entries: [LGDropdownEntry]
    private let cursor = LGMenuCursor()
    private var monitors: [Any] = []
    private var closed = false
    /// Runs once when the menu goes, however it goes.
    private var onClosed: (() -> Void)?

    private init(entries: [LGDropdownEntry], at screenPoint: NSPoint, isDark: Bool) {
        let p = NonKeyDropdownPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        self.panel = p
        self.entries = entries

        let view = LiquidGlassDropdownListView(entries: entries, cursor: cursor, presence: presence) { [weak self] in
            self?.close()
        }
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        let size = hosting.fittingSize
        p.contentView = hosting

        let margin: CGFloat = 20
        let visible = (NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = screenPoint.x - margin
        var y = screenPoint.y - size.height + margin
        if x + size.width - margin > visible.maxX {
            x = visible.maxX - size.width + margin
        }
        if x + margin < visible.minX {
            x = visible.minX - margin
        }
        if y + margin < visible.minY {
            y = min(visible.maxY - size.height + margin, screenPoint.y - margin)
        }
        p.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        InfoPopoverGate.enter()
        installMonitors()
    }

    private final class NonKeyDropdownPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    static func show(entries: [LGDropdownEntry], at screenPoint: NSPoint = NSEvent.mouseLocation,
                     isDark: Bool = true, onClosed: (() -> Void)? = nil) {
        active?.close(immediate: true)
        guard !entries.isEmpty else { onClosed?(); return }
        let panel = LiquidGlassContextMenuPanel(entries: entries, at: screenPoint, isDark: isDark)
        panel.onClosed = onClosed
        active = panel
    }

    static func dismiss() {
        active?.close()
    }

    private func installMonitors() {
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            if !self.panel.frame.insetBy(dx: 16, dy: 16).contains(NSEvent.mouseLocation) {
                self.close()
            }
            return event
        } { monitors.append(m) }

        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        } { monitors.append(m) }

        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Escape
                self.close()
                return nil
            }
            return self.cursor.handle(event, entries: self.entries, close: { self.close() }) ? nil : event
        } { monitors.append(m) }
    }

    func close(immediate: Bool = false) {
        guard !closed else { return }
        closed = true
        onClosed?()
        onClosed = nil
        InfoPopoverGate.exit()
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
        if LiquidGlassContextMenuPanel.active === self {
            LiquidGlassContextMenuPanel.active = nil
        }
        if immediate {
            panel.orderOut(nil)
            return
        }
        // The card plays its ending (LGCardMotion.exit), then the panel goes.
        presence.shown = false
        let panel = self.panel
        DispatchQueue.main.asyncAfter(deadline: .now() + LGCardMotion.exitDuration + 0.02) {
            panel.orderOut(nil)
        }
    }
}

private struct RightClickCatcher: NSViewRepresentable {
    let onRightClick: (NSPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onRightClick = onRightClick
        return v
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onRightClick = onRightClick
    }

    final class CatcherView: NSView {
        var onRightClick: ((NSPoint) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local), let event = NSApp.currentEvent else { return nil }
            let isContext = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return isContext ? self : nil
        }

        override func rightMouseDown(with event: NSEvent) {
            onRightClick?(NSEvent.mouseLocation)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                onRightClick?(NSEvent.mouseLocation)
            } else {
                super.mouseDown(with: event)
            }
        }
    }
}

struct LiquidGlassContextMenuModifier<FallbackMenu: View>: ViewModifier {
    let entries: () -> [LGDropdownEntry]
    @ViewBuilder let fallback: () -> FallbackMenu

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.overlay {
            RightClickCatcher { point in
                let items = entries()
                if !items.isEmpty {
                    LiquidGlassContextMenuPanel.show(
                        entries: items,
                        at: point,
                        isDark: colorScheme == .dark
                    )
                }
            }
        }
    }
}

extension View {
    func liquidGlassContextMenu<FallbackMenu: View>(
        entries: @escaping () -> [LGDropdownEntry],
        @ViewBuilder fallback: @escaping () -> FallbackMenu
    ) -> some View {
        modifier(LiquidGlassContextMenuModifier(entries: entries, fallback: fallback))
    }
}

/// Pure Metal Liquid Glass pill lens (subtle edge refraction + specular ring + hover swell)
/// used for active tab / sidebar selection and hover indicators.
struct LiquidGlassSelectionPill: View {
    var hovered: Bool = false
    var subtle: Bool = false

    private static let hoverGrow: Double = 0.08
    private static let pad: Double = 14

    @StateObject private var sim = PillSim()

    final class PillSim: ObservableObject {
        var hoverX = LGSpring(x: 0, v: 0)
        var hoverY = LGSpring(x: 0, v: 0)
        var hovered = false
        weak var surface: LiquidGlassSurfaceView?
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(Double(geo.size.width), 20)
            let h = max(Double(geo.size.height), 20)
            LGCanvasHost2 { view in
                sim.surface = view
                sim.hovered = hovered
                let isSubtle = subtle
                view.usesCanvasTextures = false
                view.cursorLightEnabled = true
                view.onStep = { [weak sim] dt, reduced in
                    guard let s = sim else { return false }
                    if reduced {
                        s.hoverX = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                        s.hoverY = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                        return false
                    }
                    let a = lgStepSpring(&s.hoverX, target: s.hovered ? 1 : 0, spec: LGSprings.hoverX, dt: dt)
                    let b = lgStepSpring(&s.hoverY, target: s.hovered ? 1 : 0, spec: LGSprings.hoverY, dt: dt)
                    return a || b
                }
                view.onDrawEngine = { [weak sim] _, _, tokens, isDark, _ in
                    guard let s = sim else { return nil }
                    let unit = max(h / 80.0, 0.05)
                    let grow = min(h * Self.hoverGrow, 3.0)
                    let cx = (Self.pad + w / 2.0) / unit
                    let cy = (Self.pad + h / 2.0) / unit
                    let hx = (w / 2.0 + grow * s.hoverX.x) / unit
                    let hy = (h / 2.0 + grow * s.hoverY.x) / unit
                    let rad = Float(min(hx, hy))
                    let hov = Float(min(max(s.hoverX.x, 0), 1))

                    var u = LGEngineUniforms()
                    u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cy))
                    u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                    u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, isSubtle ? 20 : 26)
                    u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                    u.corners = SIMD4<Float>(rad, rad, rad, rad)
                    u.fieldCorners = u.corners
                    let rimStr: Float = isSubtle ? (0.34 + 0.14 * hov) : (0.48 + 0.14 * hov)
                    u.rim_caustic_in_top = SIMD4<Float>(rimStr, 0.05, isSubtle ? 0.06 : 0.09, isDark ? (isSubtle ? 0.10 : 0.16) : 0.04)
                    u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.01 : 0.0, 1.0, 0.02, 0)
                    u.sh_soft_off_flush = SIMD4<Float>(isDark ? (isSubtle ? 0.02 : 0.04) : (isSubtle ? 0.02 : 0.055), 8, 3, 0)
                    u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.08)
                    let rgb: SIMD3<Float> = isDark
                        ? AppearanceStore.shared.palette.dark(isSubtle ? SIMD3<Float>(0.13, 0.13, 0.14) : SIMD3<Float>(0.17, 0.17, 0.19))
                        : (isSubtle ? SIMD3<Float>(0.94, 0.945, 0.95) : SIMD3<Float>(1.0, 1.0, 1.0))
                    u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
                    u.border_alpha = SIMD4<Float>(1, 1, 1, isDark ? (isSubtle ? 0.12 : 0.18) : 0.0)
                    u.outline = isDark ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(0, 0, 0, isSubtle ? 0.06 : 0.08)
                    u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0 : 0.6, 0, 0)
                    return u
                }
            }
            .frame(width: w + Self.pad * 2, height: h + Self.pad * 2)
            .offset(x: -Self.pad, y: -Self.pad)
            .allowsHitTesting(false)
        }
        .onChange(of: hovered) { _, newVal in
            sim.hovered = newVal
            sim.surface?.wake()
        }
    }
}

// MARK: - 9. Liquid Glass Cascading NSMenu Presenter (Model Picker & Select Menus)

/// Row metrics shared with `LGMenuList`, so an `NSMenu` drawn here and a
/// context menu read as the same menu.
private enum LGNSMenuMetrics {
    static let rowHeight: CGFloat = 26
    static let subtitleRowHeight: CGFloat = 34
    static let headerHeight: CGFloat = 22
    static let separatorHeight: CGFloat = 7
    static let listPad: CGFloat = 6
    /// Tallest list before it scrolls.
    static let maxListHeight: CGFloat = 420
}

private struct LGMenuItemRowView: View {
    let item: NSMenuItem
    /// Hold a leading slot for the check; on only when some row in the menu is ticked.
    let showsCheck: Bool
    let isHovered: Bool
    let onHoverChange: (Bool) -> Void
    let onSelect: () -> Void

    static func subtitle(of item: NSMenuItem) -> String? {
        if #available(macOS 14.4, *) {
            return item.subtitle?.isEmpty == false ? item.subtitle : nil
        }
        return nil
    }

    var body: some View {
        let disabled = !item.isEnabled && !item.hasSubmenu
        let subtitle = Self.subtitle(of: item)
        Button {
            if item.hasSubmenu {
                onHoverChange(true)
                return
            }
            guard item.isEnabled, item.action != nil else { return }
            onSelect()
        } label: {
            HStack(spacing: 6) {
                if showsCheck {
                    Image(systemName: "checkmark")
                        .font(.system(size: Tokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(Tokens.text1)
                        .opacity(item.state == .on ? 1 : 0)
                        .frame(width: 12, alignment: .center)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.sf(Tokens.TypeSize.meta, weight: .regular))
                        .foregroundStyle(disabled ? Tokens.text3 : Tokens.text1)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.sf(Tokens.TypeSize.caption, weight: .regular))
                            .foregroundStyle(Tokens.text3)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 10)
                if item.hasSubmenu {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? Tokens.text1 : Tokens.text3)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: subtitle != nil ? LGNSMenuMetrics.subtitleRowHeight : LGNSMenuMetrics.rowHeight)
            .background {
                if isHovered && !disabled {
                    MenuHighlight()
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { onHoverChange($0) }
    }
}

private struct LGMenuSurfaceContentView: View {
    let menu: NSMenu
    let presence: LGPresence
    let anchor: UnitPoint
    let activeSubmenuIndex: Int?
    let onHoverItem: (Int?, NSMenuItem?, CGRect) -> Void
    let onSelectItem: (NSMenuItem) -> Void

    @State private var hoveredIdx: Int? = nil

    private static func isHeader(_ item: NSMenuItem) -> Bool {
        if #available(macOS 14.0, *) {
            return item.isSectionHeader
        }
        return !item.isEnabled && !item.isSeparatorItem && item.action == nil && !item.hasSubmenu
    }

    /// The list's natural height, summed from the fixed row metrics, so the
    /// card is sized before layout and only a list taller than
    /// `maxListHeight` scrolls.
    private var naturalHeight: CGFloat {
        menu.items.reduce(LGNSMenuMetrics.listPad * 2) { total, item in
            if item.isHidden { return total }
            if item.isSeparatorItem { return total + LGNSMenuMetrics.separatorHeight }
            if Self.isHeader(item) { return total + LGNSMenuMetrics.headerHeight }
            return total + (LGMenuItemRowView.subtitle(of: item) != nil
                            ? LGNSMenuMetrics.subtitleRowHeight : LGNSMenuMetrics.rowHeight)
        }
    }

    private var showsCheck: Bool { menu.items.contains { $0.state == .on } }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(menu.items.enumerated()), id: \.offset) { idx, item in
                if item.isHidden {
                    EmptyView()
                } else if item.isSeparatorItem {
                    Rectangle()
                        .fill(Tokens.ink.opacity(0.15))
                        .frame(height: 1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                } else if Self.isHeader(item) {
                    Text(item.title)
                        .font(.sf(Tokens.TypeSize.caption, weight: .regular))
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: LGNSMenuMetrics.headerHeight, alignment: .bottomLeading)
                } else {
                    LGMenuItemRowView(
                        item: item,
                        showsCheck: showsCheck,
                        isHovered: hoveredIdx == idx || activeSubmenuIndex == idx,
                        onHoverChange: { inside in
                            if inside {
                                hoveredIdx = idx
                                onHoverItem(idx, item, .zero)
                            } else if hoveredIdx == idx {
                                hoveredIdx = nil
                            }
                        },
                        onSelect: { onSelectItem(item) }
                    )
                }
            }
        }
        .padding(LGNSMenuMetrics.listPad)
        .frame(minWidth: 180, maxWidth: 260, alignment: .leading)
    }

    var body: some View {
        let height = naturalHeight
        LiquidGlassPopupChrome(cornerRadius: 24, anchor: anchor, presence: presence) {
            if height > LGNSMenuMetrics.maxListHeight {
                NotchScrollView { list.fixedSize(horizontal: false, vertical: true) }
                    .frame(height: LGNSMenuMetrics.maxListHeight)
            } else {
                list
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(LiquidGlassNSMenuPanel.margin)
    }
}

@MainActor
final class LiquidGlassNSMenuPanel {
    private static var root: LiquidGlassNSMenuPanel?

    private let menu: NSMenu
    private let panel: NSPanel
    private weak var hostWindow: NSWindow?
    private let anchorScreenRect: NSRect
    private let isDark: Bool
    private var child: LiquidGlassNSMenuPanel?
    private weak var parent: LiquidGlassNSMenuPanel?
    private var activeSubIdx: Int?
    private var monitors: [Any] = []
    private var onClose: (() -> Void)?
    private var closed = false
    private var hosting: NSHostingView<AnyView>?
    private let presence = LGPresence()
    /// The card's `--transform-origin`: the side facing its anchor.
    private var anchorPoint: UnitPoint = .top

    /// Room around the card for its shadow; the window is this much larger
    /// than the card on every side.
    static let margin: CGFloat = 18

    private final class NonKeySelectPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    static func show(
        menu: NSMenu,
        anchoredTo view: NSView,
        centered: Bool,
        isDark: Bool,
        onClose: @escaping () -> Void
    ) {
        root?.closeAll(immediate: true)
        guard let win = view.window else {
            onClose()
            return
        }
        let rectInWin = view.convert(view.bounds, to: nil)
        let screenRect = win.convertToScreen(rectInWin)
        let presenter = LiquidGlassNSMenuPanel(
            menu: menu,
            anchorScreenRect: screenRect,
            centered: centered,
            cascadeFromParent: false,
            isDark: isDark,
            hostWindow: win,
            parent: nil,
            onClose: onClose
        )
        root = presenter
    }

    static func dismiss() {
        root?.closeAll()
    }

    private init(
        menu: NSMenu,
        anchorScreenRect: NSRect,
        centered: Bool,
        cascadeFromParent: Bool,
        isDark: Bool,
        hostWindow: NSWindow?,
        parent: LiquidGlassNSMenuPanel?,
        onClose: (() -> Void)?
    ) {
        self.menu = menu
        self.hostWindow = hostWindow
        self.anchorScreenRect = anchorScreenRect
        self.isDark = isDark
        self.parent = parent
        self.onClose = onClose

        let p = NonKeySelectPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 260),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        self.panel = p

        let h = NSHostingView(rootView: AnyView(EmptyView()))
        h.sizingOptions = []
        self.hosting = h
        p.contentView = h
        rebuildContent()

        // The card sizes itself (`LGMenuSurfaceContentView`); the window takes
        // exactly that size, so nothing is cut by the window's edge.
        let fit = h.fittingSize
        let width = fit.width
        let height = fit.height

        let margin = Self.margin
        let screen = (NSScreen.screens.first { $0.frame.intersects(anchorScreenRect) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x: CGFloat
        var y: CGFloat
        if cascadeFromParent {
            // Try opening to the right of the parent panel; flip left if clipped
            let rightX = anchorScreenRect.maxX - margin * 2 + 4
            if rightX + width - margin <= screen.maxX {
                x = rightX
            } else {
                x = anchorScreenRect.minX - width + margin * 2 - 4
            }
            y = anchorScreenRect.maxY - height
        } else {
            x = centered
                ? anchorScreenRect.midX - width / 2
                : anchorScreenRect.minX - margin
            y = anchorScreenRect.minY - height + margin - 4
        }

        if x + width - margin > screen.maxX { x = screen.maxX - width + margin }
        if x + margin < screen.minX { x = screen.minX - margin }
        if y + margin < screen.minY {
            if cascadeFromParent {
                y = screen.minY - margin
            } else {
                // Flip above anchor if not enough room below
                let aboveY = anchorScreenRect.maxY - margin + 4
                y = aboveY + height - margin <= screen.maxY ? aboveY : screen.minY - margin
            }
        }
        if y + height - margin > screen.maxY {
            y = screen.maxY - height + margin
        }

        // The side facing what opened it: a submenu's own side, else above or below.
        if cascadeFromParent {
            anchorPoint = x >= anchorScreenRect.midX ? .topLeading : .topTrailing
        } else {
            anchorPoint = y + height / 2 < anchorScreenRect.midY ? .top : .bottom
        }
        rebuildContent()
        p.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        if let hostWindow {
            hostWindow.addChildWindow(p, ordered: .above)
        } else {
            p.level = .popUpMenu
            p.orderFrontRegardless()
        }

        if parent == nil {
            installMonitors()
        }
    }

    private func rebuildContent() {
        let view = LGMenuSurfaceContentView(
            menu: menu,
            presence: presence,
            anchor: anchorPoint,
            activeSubmenuIndex: activeSubIdx,
            onHoverItem: { [weak self] idx, item, _ in
                self?.handleHover(index: idx, item: item)
            },
            onSelectItem: { [weak self] item in
                self?.handleSelect(item)
            }
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
        hosting?.rootView = AnyView(view)
    }

    private func handleHover(index: Int?, item: NSMenuItem?) {
        guard let index, let item else { return }
        if let sub = item.submenu {
            if activeSubIdx == index, child != nil { return }
            child?.closeBranch(immediate: true)
            activeSubIdx = index
            rebuildContent()
            // Position submenu aligned roughly to the mouse Y on the parent's side
            let mouseY = NSEvent.mouseLocation.y
            let anchor = NSRect(x: panel.frame.minX, y: mouseY - 24, width: panel.frame.width, height: 48)
            child = LiquidGlassNSMenuPanel(
                menu: sub,
                anchorScreenRect: anchor,
                centered: false,
                cascadeFromParent: true,
                isDark: isDark,
                hostWindow: panel,
                parent: self,
                onClose: nil
            )
        } else {
            if child != nil {
                child?.closeBranch(immediate: true)
                child = nil
                activeSubIdx = nil
                rebuildContent()
            }
        }
    }

    private func handleSelect(_ item: NSMenuItem) {
        guard !item.hasSubmenu else { return }
        let target = item.target
        let action = item.action
        let rootRef = findRoot()
        rootRef.closeAll()
        if let action {
            DispatchQueue.main.async {
                if let obj = target as? NSObject, !obj.responds(to: action) {
                    return
                }
                NSApp.sendAction(action, to: target, from: item)
            }
        }
    }

    private func findRoot() -> LiquidGlassNSMenuPanel {
        var cur = self
        while let p = cur.parent { cur = p }
        return cur
    }

    private func containsScreenPoint(_ pt: NSPoint) -> Bool {
        if panel.frame.insetBy(dx: 14, dy: 14).contains(pt) { return true }
        return child?.containsScreenPoint(pt) ?? false
    }

    private func installMonitors() {
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            let pt = NSEvent.mouseLocation
            if !self.containsScreenPoint(pt) {
                let onAnchor = self.anchorScreenRect.contains(pt)
                self.closeAll()
                if onAnchor { return nil }
            }
            return event
        } { monitors.append(m) }

        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closeAll()
        } { monitors.append(m) }

        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.closeAll()
                return nil
            }
            return event
        } { monitors.append(m) }
    }

    private func closeBranch(immediate: Bool = false) {
        child?.closeBranch(immediate: immediate)
        child = nil
        if immediate {
            hostWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            return
        }
        // The card plays its ending (LGCardMotion.exit), then the panel goes.
        presence.shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + LGCardMotion.exitDuration + 0.02) { [panel, weak hostWindow] in
            hostWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    func closeAll(immediate: Bool = false) {
        guard !closed else { return }
        closed = true
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
        if LiquidGlassNSMenuPanel.root === self {
            LiquidGlassNSMenuPanel.root = nil
        }
        let cb = onClose
        onClose = nil
        closeBranch(immediate: immediate)
        cb?()
    }
}


// MARK: - The grow, shared (glass-popup.tsx `opening: 'grow'`)

/// The GlassMenu grow as plain functions, for everything that opens the way a
/// select's menu does: the menu card (`MenuCardWindow`) and a question bubble's
/// Show more.
///
enum LGGrow {
    static func spec(open: Bool, quick: Bool = LGTempo.quick) -> LGSpringSpec {
        open
            ? LGSpringSpec(omega: 2 * .pi / max(quick ? LGQuick.menuOpen : LGMenu.open, 0.05),
                           zeta: 1 - lgClamp(LGMenu.openBounce, 0, 0.95))
            : LGSpringSpec(omega: 2 * .pi / max(quick ? LGQuick.menuClose : LGMenu.close, 0.05),
                           zeta: 1 - lgClamp(LGMenu.closeBounce, 0, 0.95))
    }

    /// The spring stepped at 120 Hz from `start` to its goal: the opening runs until
    /// it is still, the closing until the shape is back on the control
    /// (`open.x <= 0.012 && |open.v| <= 0.15`), as `advance` does upstream.
    static func frames(from start: LGSpring, open: Bool) -> [LGSpring] {
        var s = start
        var frames = [s]
        let goal: Double = open ? 1 : 0
        let spec = Self.spec(open: open)
        for _ in 0..<360 {
            let moving = lgStepSpring(&s, target: goal, spec: spec, dt: 1.0 / 120.0)
            if !open && s.x <= 0.012 && abs(s.v) <= 0.15 {
                frames.append(LGSpring(x: 0, v: 0))
                break
            }
            frames.append(s)
            if open && !moving { break }
        }
        return frames
    }

    /// The opening's `open` from the opener, still, to the full shape.
    static let openFrames: [LGSpring] = frames(from: LGSpring(x: 0, v: 0), open: true)
    static var openDuration: Double { Double(max(openFrames.count - 1, 1)) / 120.0 }

    /// Longer answer bubbles grow slightly gentler than short pills:
    /// 1.0 up to ~2 lines (72pt), easing up to 1.38 at 240pt+.
    static func pace(forHeight height: CGFloat) -> Double {
        let t = lgClamp(Double((height - 72) / (240 - 72)))
        return lgLerp(1.0, 1.38, t)
    }

    /// Approximate pace from text length when height isn't measured yet:
    /// 1.0 up to ~40 chars, easing up to 1.38 at 180+ chars.
    static func pace(forTextLength length: Int) -> Double {
        let t = lgClamp(Double(length - 40) / 140.0)
        return lgLerp(1.0, 1.38, t)
    }

    /// `open.x` at `t` seconds into the opening; nil once it is still.
    static func progress(at t: Double) -> Double? {
        let f = t * 120
        let i = Int(f)
        guard i < openFrames.count - 1 else { return nil }
        let a = openFrames[max(i, 0)].x, b = openFrames[max(i, 0) + 1].x
        return lgLerp(a, b, f - Double(max(i, 0)))
    }

    /// The leading side ahead of the spring, the other behind it; past 1 both
    /// are the spring itself.
    static func ease(_ p: Double, leads: Bool) -> Double {
        p >= 1 ? p : (leads ? 1 - pow(1 - max(p, 0), LGMenu.lead) : pow(max(p, 0), LGMenu.follow))
    }

    /// How much of the content shows at `p`.
    static func content(_ p: Double) -> Double {
        lgSmooth(LGMenu.contentFrom, max(LGMenu.contentTo, LGMenu.contentFrom + 0.01), lgClamp(p))
    }

    /// How far the opener's label has gone at `p` (0 there, 1 gone).
    static func labelOut(_ p: Double) -> Double {
        lgSmooth(LGMenu.labelFrom, max(LGMenu.labelTo, LGMenu.labelFrom + 0.01), lgClamp(p))
    }

    /// `measure`'s grown shape at `p`: the opener's outline (`body`) grows into the
    /// full one (`card`), vertically ahead of horizontally, its corners going from
    /// the opener's round to `cardRadius`.
    static func shape(p: Double, body: CGRect, card: CGRect, cardRadius: CGFloat = 24) -> (rect: CGRect, radius: CGFloat) {
        let px = ease(p, leads: false), py = ease(p, leads: true)
        let bhx = Double(body.width) / 2, bhy = Double(body.height) / 2
        let hx = max(lgLerp(bhx, Double(card.width) / 2, px), 0.5)
        let hy = max(lgLerp(bhy, Double(card.height) / 2, py), 0.5)
        let cx = lgLerp(Double(body.midX), Double(card.midX), px)
        let cy = lgLerp(Double(body.midY), Double(card.midY), py)
        let half = min(hx, hy)
        let far = lgClamp(p)
        let own = lgLerp(min(bhx, bhy), min(Double(cardRadius), half), far)
        let roundR = min(half, max(own, 2 * LGMenu.round * half))
        let r = min(half, lgLerp(own, roundR, 1 - lgSmooth(LGMenu.roundFrom, max(LGMenu.roundUntil, LGMenu.roundFrom + 0.01), far)))
        return (CGRect(x: cx - hx, y: cy - hy, width: 2 * hx, height: 2 * hy), CGFloat(r))
    }
}

/// The grow's opening as a SwiftUI animation, for views SwiftUI lays out: a
/// size on the leading side's curve (`lead`) or the following side's
/// (`follow`), content showing (`content`), the opener's label going
/// (`label`).
struct LGGrowAnimation: CustomAnimation {
    /// `raw`: the spring itself, for a value that eases on its own (`LGGrowEffect`).
    enum Part: Hashable { case lead, follow, content, label, raw }
    var part: Part
    var pace: Double = 1

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard let p = LGGrow.progress(at: time / max(pace, 0.01)) else { return nil }
        let f: Double
        switch part {
        case .lead: f = LGGrow.ease(p, leads: true)
        case .follow: f = LGGrow.ease(p, leads: false)
        case .content: f = LGGrow.content(p)
        case .label: f = LGGrow.labelOut(p)
        case .raw: f = p
        }
        return value.scaled(by: f)
    }
}

extension Animation {
    /// The select menu's opening (`LGGrow`), for `part`.
    static func lgGrow(_ part: LGGrowAnimation.Part = .lead, pace: Double = 1) -> Animation {
        Animation(LGGrowAnimation(part: part, pace: pace))
    }
}

// MARK: - The grow on a SwiftUI view

/// The grown shape at `p` inside the view's own rect: from `start` (in the
/// view's coordinates; nil is a one-line pill at its top-leading corner) to
/// the whole bubble. Settled (`p == 1`) it covers everything around the view,
/// so nothing outside the bubble (a hover pill, a code block's outset) is cut.
struct LGGrowShape: Shape {
    var p: Double
    var start: CGRect?
    var animatableData: Double {
        get { p }
        set { p = newValue }
    }

    static let pill: CGFloat = 36

    static func shape(p: Double, start: CGRect?, in rect: CGRect) -> (rect: CGRect, radius: CGFloat) {
        let from = start ?? CGRect(x: rect.minX, y: rect.minY,
                                   width: min(pill, rect.width), height: min(pill, rect.height))
        let (r, cr) = LGGrow.shape(p: p, body: from, card: rect,
                                   cardRadius: ChatBubbleChrome.glassRadius(forHeight: rect.height))
        return (r, min(cr, r.width / 2, r.height / 2))
    }

    func path(in rect: CGRect) -> Path {
        if p == 1 { return Path(rect.insetBy(dx: -400, dy: -400)) }
        let (r, cr) = Self.shape(p: p, start: start, in: rect)
        return Path(roundedRect: r, cornerRadius: cr, style: .continuous)
    }
}
