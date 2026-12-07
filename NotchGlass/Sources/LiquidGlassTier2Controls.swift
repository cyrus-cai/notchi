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
        configure(v)
        return v
    }

    func updateNSView(_ nsView: LiquidGlassSurfaceView, context: Context) {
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

                        view.usesCanvasTextures = false
                        view.cursorLightEnabled = true
                        view.onStep = { [weak sim] dt, reduced in
                            guard let s = sim else { return false }
                            if reduced {
                                s.hoverX = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                                s.hoverY = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                                s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                                s.scale = LGSpring(x: 1, v: 0)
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
                            return a || b || c || d || e || f
                        }
                        view.onDrawEngine = { [weak sim] _, _, tokens, isDark, _ in
                            guard let s = sim else { return nil }
                            let unit = max(h / 80.0, 0.05)
                            let maxScale = 1.0 + (2.0 * Self.maxGrowPx) / max(w, 1.0)
                            let p = min(max(s.press.x, -0.12), 1.15)
                            let k = 1.0 + (min(Self.pressScale, maxScale) - 1.0) * p
                            let grow = h * Self.hoverGrow
                            let cx = (Self.pad + w / 2.0 + s.pullX.x) / unit
                            let cy = (Self.pad + h / 2.0 + s.pullY.x) / unit
                            let hx = ((w / 2.0) * k + grow * s.hoverX.x) * s.stretchX / unit
                            let hy = ((h / 2.0) * k + grow * s.hoverY.x) * s.stretchY / unit
                            let rad = Float(min(hx, hy))

                            var u = LGEngineUniforms()
                            u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cy))
                            u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                            u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, 34)
                            u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                            u.corners = SIMD4<Float>(rad, rad, rad, rad)
                            u.fieldCorners = u.corners
                            let isTinted = tCol != nil
                            if isTinted {
                                u.rim_caustic_in_top = SIMD4<Float>(0.45, 0.04, 0.05, isDark ? 0.18 : 0.06)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.02 : 0.0, 1, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(0.03, 9, 4, 1)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.0)
                                let rgb = lgColorRGB(tCol!)
                                u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
                                let brgb = bCol.map(lgColorRGB) ?? SIMD3<Float>(1, 1, 1)
                                u.border_alpha = SIMD4<Float>(brgb.x, brgb.y, brgb.z, bAlpha)
                                u.borderW_outW_ref_mag = SIMD4<Float>(1.0, 0, 0, 0)
                            } else {
                                // Unified neutral surface matching LiquidGlassFieldChrome — no outer refraction ring.
                                u.rim_caustic_in_top = SIMD4<Float>(isDark ? 0.28 : 0.16, isDark ? 0.02 : 0.0, isDark ? 0.025 : 0.015, isDark ? 0.08 : 0.02)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(0.0, 1, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(isDark ? 0.03 : 0.055, 8, 3, isDark ? 1 : 0)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.0)
                                let rgb: SIMD3<Float> = isDark
                                    ? (s.hovered ? SIMD3<Float>(0.19, 0.19, 0.20) : SIMD3<Float>(0.16, 0.16, 0.17))
                                    : (s.hovered ? SIMD3<Float>(0.975, 0.975, 0.98) : SIMD3<Float>(1.0, 1.0, 1.0))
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
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { inside in
                hovering = inside
                sim.hovered = inside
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
                            sim.surface?.wake()
                        }
                        if pullEnabled && LGPull.on {
                            let maxSide = max(Double(sim.size.width), Double(sim.size.height))
                            let isSmall = maxSide <= LGPull.smallUntil
                            let limit = isSmall
                                ? (LGPull.smallReach + LGPull.smallReachPerPx * maxSide)
                                : min(LGPull.reachMax, LGPull.reach + LGPull.reachPerPx * maxSide)
                            let dx = Double(value.location.x - sim.startPt.x)
                            let dy = Double(value.location.y - sim.startPt.y)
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
        @Published var contentScale: CGFloat = 1
        weak var surface: LiquidGlassSurfaceView?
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
                            s.hoverX = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                            s.hoverY = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                            s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                            s.scale = LGSpring(x: 1, v: 0)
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
                        let nextScale = CGFloat(s.scale.x)
                        if abs(nextScale - s.contentScale) > 0.0005 {
                            DispatchQueue.main.async {
                                s.contentScale = nextScale
                            }
                        }
                        return a || b || c || d
                    }
                    view.onDrawEngine = { [weak sim] _, _, tokens, isDark, _ in
                        guard let s = sim else { return nil }
                        let fixedCR = cornerRadius
                        let refH = fixedCR != nil ? min(min(w, h), 40.0) : min(w, h)
                        let unit = max(refH / 80.0, 0.05)
                        let maxScale = 1.0 + (2.0 * Self.maxGrowPx) / max(w, 1.0)
                        let p = min(max(s.press.x, -0.12), 1.15)
                        let k = 1.0 + (min(Self.pressScale, maxScale) - 1.0) * p
                        let grow = fixedCR != nil ? min(refH * Self.hoverGrow, 3.0) : (h * Self.hoverGrow)
                        let cx = (Self.pad + w / 2.0) / unit
                        let cy = (Self.pad + h / 2.0) / unit
                        let hx = ((w / 2.0) * k + grow * s.hoverX.x) / unit
                        let hy = ((h / 2.0) * k + grow * s.hoverY.x) / unit
                        let rad: Float = fixedCR.map { min(Float($0 / unit), Float(min(hx, hy))) } ?? Float(min(hx, hy))
                        let pc = Float(min(max(s.press.x, 0), 1))
                        let hov = Float(min(max(s.hoverX.x, 0), 1))
                        let bevel = min(Float(34 + 28 * pc), rad * 1.15)
                        var u = LGEngineUniforms()
                        u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cy))
                        u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                        u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, bevel)
                        u.bodyX_band_css_fRad = SIMD4<Float>(0, fixedCR != nil ? bevel * 0.35 : 0, 1, rad)
                        u.corners = SIMD4<Float>(rad, rad, rad, rad)
                        u.fieldCorners = u.corners
                        u.rim_caustic_in_top = SIMD4<Float>(0.62 + 0.16 * hov, 0.08 + 0.04 * hov, 0.10, isDark ? (0.22 + 0.06 * hov) : (0.05 + 0.04 * hov))
                        u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.02 : 0.0, 1.05, 0.025, 0)
                        u.sh_soft_off_flush = SIMD4<Float>(0.04 + 0.03 * hov, 10, 5, 0)
                        u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.10)
                        let rgb: SIMD3<Float> = isDark ? SIMD3<Float>(0.16, 0.16, 0.17) : SIMD3<Float>(1.0, 1.0, 1.0)
                        u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
                        u.border_alpha = SIMD4<Float>(1, 1, 1, isDark ? (isHovered ? 0.28 : 0.16) : 0.0)
                        u.outline = isDark ? SIMD4<Float>(0, 0, 0, 0) : SIMD4<Float>(0, 0, 0, 0.08)
                        u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0 : 0.6, 0, 0)
                        return u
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
                        sim.surface?.wake()
                    }
                }
                .onEnded { _ in
                    sim.pressed = false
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

enum LiquidGlassPopupOpening {
    case stretch // GlassSelect, GlassDropdownMenu (GOOEY)
    case morph   // GlassPopover, GlassDropdownMenu(over) (MORPH)
    case grow    // GlassMenu (MENU)
}

/// Shared `SURFACE_CARD` frosted glass popup wrapper with upstream opening physics
/// (`GOOEY` / `MORPH` / `MENU`) and content unblur reveal.
struct LiquidGlassPopupChrome<Content: View>: View {
    var opening: LiquidGlassPopupOpening = .stretch
    var cornerRadius: CGFloat = 20
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var appeared = false

    private var openAnimation: Animation {
        switch opening {
        case .stretch:
            return .spring(response: 0.34, dampingFraction: 0.82)
        case .morph:
            return .spring(response: 0.32, dampingFraction: 0.78)
        case .grow:
            return .spring(response: 0.34, dampingFraction: 0.80)
        }
    }

    private var initialScale: CGFloat {
        switch opening {
        case .stretch: return 0.90
        case .morph:   return 0.88
        case .grow:    return 0.90
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .opacity(appeared ? 1 : 0.01)
            .clipShape(shape)
            .scaleEffect(appeared ? 1 : initialScale, anchor: .top)
            .background {
                shape
                    .fill(.clear)
                    .nativeGlass(in: shape,
                                 tintOpacity: GlassMaterial.bakedTint,
                                 tint: colorScheme == .dark ? .black : .white,
                                 frosted: colorScheme != .dark)
                    .overlay(
                        shape.fill(colorScheme == .dark
                            ? Color.black.opacity(0.56)
                            : Color.white.opacity(0.55))
                    )
                    .overlay(
                        shape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(colorScheme == .dark ? 0.08 : 0.35), .clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                    )
                    .overlay(
                        shape.strokeBorder(
                            LinearGradient(
                                colors: colorScheme == .dark
                                    ? [Color.white.opacity(0.26), Color.white.opacity(0.08)]
                                    : [Color.white.opacity(0.92), Color.black.opacity(0.10)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                    )
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
            }
            .onAppear {
                withAnimation(openAnimation) {
                    appeared = true
                }
            }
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

    func trigger(at origin: CGPoint, sourceView: NSView) {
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
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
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
              let sampler = LiquidGlassMetalContext.shared.sampler,
              let drawable = metalLayer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else {
            displayLink?.invalidate()
            displayLink = nil
            snapshotTex = nil
            removeFromSuperview()
            return
        }

        let span = min(LGGather.span, max(Double(bounds.width), Double(bounds.height)))
        let reach = LGGather.reach * span
        let scale = min(1.0, span / 600.0)

        let gather: Double
        let haze: Double
        let ring: Double
        let front: Double

        if elapsedMs < LGGather.inMs {
            let p = lgClamp(elapsedMs / LGGather.inMs)
            let ease = p * p * (3 - 2 * p)
            gather = ease * p
            haze = ease
            ring = 0
            front = LGGather.peek * reach
        } else {
            let after = elapsedMs - LGGather.inMs
            let rel = lgClamp(1.0 - after / LGGather.releaseMs)
            gather = rel * rel
            haze = rel
            let k = lgClamp(after / LGGather.runMs)
            front = reach * (LGGather.peek + (1.0 - LGGather.peek) * (1.0 - pow(1.0 - k, 2.4)))
            ring = pow(1.0 - k, 1.2)
        }

        let width = (0.5 * reach) / sqrt(LGGather.tight)
        var u = LGGatherUniforms()
        u.res_dpr_span = SIMD4<Float>(Float(bounds.width), Float(bounds.height), Float(metalLayer.contentsScale), Float(span))
        u.origin_reach_scale = SIMD4<Float>(Float(originPt.x), Float(originPt.y), Float(reach), Float(scale))
        u.gather_haze_front_w = SIMD4<Float>(Float(gather), Float(haze), Float(front), Float(width))
        u.ring_lean_split = SIMD4<Float>(Float(ring), Float(LGGather.pull), Float(LGGather.falloff), Float(LGGather.split))
        u.wave = SIMD4<Float>(Float(LGGather.haze), Float(LGGather.crest), Float(LGGather.trough), Float(LGGather.wake))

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
                    .overlay(toastShape.fill(colorScheme == .dark ? Color.black.opacity(0.56) : Color.white.opacity(0.55)))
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

    var id: String {
        switch self {
        case .item(let id, _, _, _, _, _): return id
        case .separator(let id): return id
        }
    }
}

private struct LiquidGlassDropdownListView: View {
    let entries: [LGDropdownEntry]
    let onClose: () -> Void

    @State private var hoveredID: String? = nil
    @State private var visible = false

    var body: some View {
        LiquidGlassPopupChrome(opening: .stretch, cornerRadius: 24) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    switch entry {
                    case .separator:
                        Rectangle()
                            .fill(Tokens.ink.opacity(0.12))
                            .frame(height: 1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                    case .item(let id, let title, let symbol, let destructive, let disabled, let action):
                        let isHover = hoveredID == id && !disabled
                        Button {
                            guard !disabled else { return }
                            onClose()
                            DispatchQueue.main.async { action() }
                        } label: {
                            HStack(spacing: 8) {
                                if let symbol {
                                    Image(systemName: symbol)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .frame(width: 16, alignment: .center)
                                }
                                Text(title)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .foregroundStyle(
                                disabled
                                    ? Tokens.text3
                                    : (destructive ? Color.red : Tokens.text1)
                            )
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Tokens.ink.opacity(isHover ? 0.10 : 0))
                            )
                            .contentShape(Capsule(style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                        .onHover { inside in
                            if inside { hoveredID = id }
                            else if hoveredID == id { hoveredID = nil }
                        }
                        .opacity(visible ? 1 : 0)
                        .offset(y: visible ? 0 : 3)
                        .animation(
                            .easeOut(duration: 0.12).delay(Double(min(index, 6)) * 0.008),
                            value: visible
                        )
                    }
                }
            }
            .padding(6)
            .frame(minWidth: 168, maxWidth: 260)
        }
        .padding(20)
        .onAppear { visible = true }
    }
}

@MainActor
final class LiquidGlassContextMenuPanel {
    private static var active: LiquidGlassContextMenuPanel?

    private let panel: NSPanel
    private var monitors: [Any] = []
    private var closed = false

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

        let view = LiquidGlassDropdownListView(entries: entries) { [weak self] in
            self?.close()
        }
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hosting = NSHostingView(rootView: view)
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

    static func show(entries: [LGDropdownEntry], at screenPoint: NSPoint = NSEvent.mouseLocation, isDark: Bool = true) {
        active?.close(immediate: true)
        guard !entries.isEmpty else { return }
        active = LiquidGlassContextMenuPanel(entries: entries, at: screenPoint, isDark: isDark)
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
            if event.keyCode == 53 { // Escape
                self?.close()
                return nil
            }
            return event
        } { monitors.append(m) }
    }

    func close(immediate: Bool = false) {
        guard !closed else { return }
        closed = true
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
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in
            Task { @MainActor in
                panel.orderOut(nil)
            }
        })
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
                        ? (isSubtle ? SIMD3<Float>(0.13, 0.13, 0.14) : SIMD3<Float>(0.17, 0.17, 0.19))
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

private struct LGMenuItemRowView: View {
    let item: NSMenuItem
    let isHovered: Bool
    let onHoverChange: (Bool) -> Void
    let onSelect: () -> Void

    private var subtitleText: String? {
        if #available(macOS 14.4, *) {
            return item.subtitle?.isEmpty == false ? item.subtitle : nil
        }
        return nil
    }

    var body: some View {
        let disabled = !item.isEnabled && !item.hasSubmenu
        Button {
            if item.hasSubmenu {
                onHoverChange(true)
                return
            }
            guard item.isEnabled, item.action != nil else { return }
            onSelect()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Tokens.text1)
                    .opacity(item.state == .on ? 1 : 0)
                    .frame(width: 14, alignment: .center)

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 13, weight: item.state == .on ? .semibold : .medium))
                        .foregroundStyle(disabled ? Tokens.text3 : Tokens.text1)
                        .lineLimit(1)
                    if let sub = subtitleText {
                        Text(sub)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Tokens.text3)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 10)
                if item.hasSubmenu {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isHovered ? Tokens.text1 : Tokens.text3)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, subtitleText != nil ? 5 : 0)
            .frame(minHeight: subtitleText != nil ? 38 : 30)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Tokens.ink.opacity(isHovered && !disabled ? 0.10 : 0))
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { onHoverChange($0) }
    }
}

private struct LGMenuSurfaceContentView: View {
    let menu: NSMenu
    let activeSubmenuIndex: Int?
    let onHoverItem: (Int?, NSMenuItem?, CGRect) -> Void
    let onSelectItem: (NSMenuItem) -> Void

    @State private var hoveredIdx: Int? = nil

    private func isHeader(_ item: NSMenuItem) -> Bool {
        if #available(macOS 14.0, *) {
            return item.isSectionHeader
        }
        return !item.isEnabled && !item.isSeparatorItem && item.action == nil && !item.hasSubmenu
    }

    var body: some View {
        LiquidGlassPopupChrome(opening: .stretch, cornerRadius: 24) {
            NotchScrollView(fade: .auto(start: 10, end: 12)) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(menu.items.enumerated()), id: \.offset) { idx, item in
                        if item.isHidden {
                            EmptyView()
                        } else if item.isSeparatorItem {
                            Rectangle()
                                .fill(Tokens.ink.opacity(0.12))
                                .frame(height: 1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                        } else if isHeader(item) {
                            Text(item.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Tokens.text3)
                                .padding(.horizontal, 12)
                                .padding(.top, 5)
                                .padding(.bottom, 2)
                        } else {
                            let isHot = hoveredIdx == idx || activeSubmenuIndex == idx
                            LGMenuItemRowView(
                                item: item,
                                isHovered: isHot,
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
                .padding(6)
            }
            .frame(minWidth: 196, maxWidth: 268)
            .frame(maxHeight: 420)
        }
        .padding(18)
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
        self.hosting = h
        p.contentView = h
        rebuildContent()

        let fit = h.fittingSize
        let width = min(max(fit.width, 232), 304)
        let height = min(fit.height, 456)

        let margin: CGFloat = 18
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
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel, weak hostWindow] in
            Task { @MainActor in
                hostWindow?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        })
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
