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
    @Binding var isOpen: Bool
    var onToggle: (() -> Void)? = nil
    /// Closed, the pill is as wide as its header instead of the row; open, it takes the row.
    var hugsWhenClosed: Bool = false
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
                header()
                    .fixedSize(horizontal: hugsWhenClosed && !isOpen, vertical: false)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()

            if isOpen {
                content()
                    .padding(.top, 10)
                    .transition(.modifier(active: LGAnswerClear(amount: 0),
                                          identity: LGAnswerClear(amount: 1))
                                .animation(Self.answer))
            }
        }
        .frame(maxWidth: hugsWhenClosed && !isOpen ? nil : .infinity, alignment: .topLeading)
        .padding(.horizontal, borderless ? 0 : horizontalPadding)
        .padding(.top, borderless ? 0 : 8)
        .padding(.bottom, borderless ? 0 : (isOpen ? 12 : 8))
        .clipped()
        .background {
            if !borderless, colorScheme == .light, inWindow {
                SettingsCardSurface(shape: shape)
            } else if !borderless {
                shape
                    .fill(fillCol)
                    .overlay(shape.strokeBorder(ringCol, lineWidth: 0.6))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.14 : 0.045), radius: isOpen ? 10 : 5, y: isOpen ? 4 : 2)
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
