import AppKit
import CoreGraphics
import Metal
import QuartzCore
import SwiftUI
import simd

// ============================================================================
// Verbatim Physics, Springs, Optics & Tokens (bilalgursen/liquid-glass v3.1.5)
// ============================================================================

struct LGSpring {
    var x: Double
    var v: Double
}

struct LGSpringSpec {
    let omega: Double
    let zeta: Double
}

/// Exact analytical damped spring solver from `controls/glass/physics.ts` & `engine.ts`.
@discardableResult
func lgStepSpring(_ s: inout LGSpring, target: Double, omega: Double, zeta: Double, dt: Double) -> Bool {
    let d = s.x - target
    if zeta > 0.9995 {
        let b = s.v + omega * d
        let e = exp(-omega * dt)
        s.x = target + (d + b * dt) * e
        s.v = (s.v - omega * b * dt) * e
    } else {
        let wd = omega * sqrt(max(1e-9, 1.0 - zeta * zeta))
        let b = (s.v + zeta * omega * d) / wd
        let e = exp(-zeta * omega * dt)
        let c = cos(wd * dt)
        let sn = sin(wd * dt)
        let x = (d * c + b * sn) * e
        s.x = target + x
        s.v = e * wd * (b * c - d * sn) - zeta * omega * x
    }
    let scale = max(1.0, abs(target))
    let settled = abs(s.x - target) < 5e-4 * scale && abs(s.v) < 0.005 * scale
    if settled {
        s.x = target
        s.v = 0
    }
    return !settled
}

@discardableResult
func lgStepSpring(_ s: inout LGSpring, target: Double, spec: LGSpringSpec, dt: Double) -> Bool {
    lgStepSpring(&s, target: target, omega: spec.omega, zeta: spec.zeta, dt: dt)
}

@inline(__always) func lgLerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func lgSaturate(_ v: Double) -> Double { min(1.0, max(0.0, v)) }
@inline(__always) func lgClamp(_ v: Double, _ lo: Double = 0.0, _ hi: Double = 1.0) -> Double { min(hi, max(lo, v)) }

enum LGSprings {
    // engine.ts `SPRINGS`, verbatim.
    static let press      = LGSpringSpec(omega: 16,    zeta: 0.6)
    static let hoverX     = LGSpringSpec(omega: 17,    zeta: 0.42)
    static let hoverY     = LGSpringSpec(omega: 12,    zeta: 0.34)
    /// engine.ts has omega 5 (about 1 s to settle); Cyrus asked for it faster.
    static let dropletOut = LGSpringSpec(omega: 12,    zeta: 0.72)
    static let dropletIn  = LGSpringSpec(omega: 13,    zeta: 0.7)
    static let budBody    = LGSpringSpec(omega: 9,     zeta: 0.6)
    static let budOut     = LGSpringSpec(omega: 10.8,  zeta: 0.75)
    static let budIn      = LGSpringSpec(omega: 31.46, zeta: 1.0)
    static let slide      = LGSpringSpec(omega: 14,    zeta: 0.75)
    static let drag       = LGSpringSpec(omega: 40,    zeta: 0.999)
}

enum LGLight {
    static let on = true
    static let strength: Double = 0.3
    static let strengthDark: Double = 0.16
    static let press: Double = 1.0
    static let size: Double = 0.9
    static let sizeMin: Double = 36
    static let sizeMax: Double = 180
    static let rise: Double = 0.24
    static let riseBounce: Double = 0.2
    static let fade: Double = 0.42
}

enum LGGlowBrief {
    static let amount: Double = 3.55
    static let reach: Double = 1.65
    static let spread: Double = 3.0
    static let hold: Double = 0.05
    static let riseSpeed: Double = 90
    static let fadeSpeed: Double = 11
    static let spreadSpeed: Double = 10
}

enum LGBud {
    static let wait: Double = 0.117
    static let lead: Double = 0.05
    static let stagger: Double = 0.02
    static let from: Double = 0.5
}

enum LGPull {
    static let on = true
    static let smallUntil: Double = 72
    static let smallReach: Double = 4
    static let smallReachPerPx: Double = 0.15
    static let reach: Double = 3
    static let reachPerPx: Double = 0.04
    static let reachMax: Double = 10
    static let resistance: Double = 0.55
    static let follow: Double = 0.18
    static let followPerPx: Double = 5e-4
    static let release: Double = 0.5
    static let releaseBounce: Double = 0.42
    static let stretch: Double = 0.5
    static let stretchPerSpeed: Double = 7e-5
    static let stretchPerDrift: Double = 5e-5
    static let smallStretchMax: Double = 0.2
    static let stretchMax: Double = 0.12
}

/// Exact rubber-band curve from `engine.ts` (`PULL`).
func lgRubberBand(_ offset: Double, limit: Double, resistance: Double = LGPull.resistance) -> Double {
    guard limit > 0 else { return 0 }
    let sign = offset < 0 ? -1.0 : 1.0
    let a = abs(offset)
    return sign * (a * limit * resistance) / (limit + a * resistance)
}

enum LGGooey {
    // engine.ts `GOOEY`, verbatim.
    static let weight: Double = 6
    static let openSpeed: Double = 11
    static let openDamping: Double = 1
    static let closeSpeed: Double = 26
    static let detachAt: Double = 0.1
    static let snapSpeed: Double = 5.6
    static let neckSoftness: Double = 50
    static let neckPull: Double = 11
    static let kick: Double = 6
    static let recoilSpeed: Double = 4
    static let recoilDamping: Double = 1
    static let triggerJolt: Double = 0
    static let panelJolt: Double = 0
    static let triggerSag: Double = 6
    static let itemsAt: Double = 0.85
    static let itemsGap: Double = 0.06
    static let itemsFade: Double = 0.22
    static let smallNeckSoftness: Double = 14
    static let smallEdgeFade: Double = 1
    static let smallEdgeReach: Double = 0.5
    static let smallNeck: Double = 0.6
    static let smallNeckWide: Double = 1.2
}

enum LGMorph {
    // engine.ts `MORPH`, verbatim.
    static let openSpeed: Double = 30
    static let openDamping: Double = 1
    static let crossSpeed: Double = 16
    static let crossDamping: Double = 0.58
    static let pinch: Double = 0
    static let calmSpeed: Double = 12
    static let closePace: Double = 1.7
    static let labelOut: Double = 0.02
    static let contentFade: Double = 0.75
    static let labelBlur: Double = 0
    static let contentBlur: Double = 5.5
    static let zoom: Double = 1
    static let closeDelay: Double = 0
    static let closeSoft: Double = 1
    static let closeSpeed: Double = 14
    static let closeFade: Double = 0.12
    static let frostFrom: Double = 0
    static let frostTo: Double = 0.05
}

enum LGMenu {
    // engine.ts `MENU`, verbatim (the default tempo).
    static let open: Double = 0.94
    static let openBounce: Double = 0.18
    static let close: Double = 0.56
    static let closeBounce: Double = 0.1
    static let lead: Double = 1.6
    static let follow: Double = 1.4
    static let round: Double = 0.34
    static let roundFrom: Double = 0.35
    static let roundUntil: Double = 0.8
    static let labelFrom: Double = 0.02
    static let labelTo: Double = 0.3
    static let labelBlur: Double = 3
    static let contentFrom: Double = 0.4
    static let contentTo: Double = 0.9
    static let closeFade: Double = 0.12
    static let contentBlur: Double = 6
    static let frostFrom: Double = 0
    static let frostTo: Double = 0.3
}

/// engine.ts `QUICK`: the same motions played faster.
enum LGQuick {
    static let stretchOpen: Double = 2.12, stretchClose: Double = 1.12
    static let morphOpen: Double = 3.4, morphClose: Double = 2.08
    static let menuOpen: Double = 0.4, menuClose: Double = 0.27
}

/// engine.ts `smooth` (smoothstep).
@inline(__always) func lgSmooth(_ a: Double, _ b: Double, _ v: Double) -> Double {
    let t = lgClamp((v - a) / (b - a))
    return t * t * (3 - 2 * t)
}

enum LGGather {
    static let span: Double = 420
    static let reach: Double = 1.15
    static let inMs: Double = 360
    static let releaseMs: Double = 220
    static let runMs: Double = 1100
    static let ramp: Double = 140
    static let ringIn: Double = 120
    static let peek: Double = 0.08
    static let tight: Double = 28
    static let pull: Double = 0.16
    static let falloff: Double = 0.45
    static let haze: Double = 16
    static let crest: Double = 22
    static let trough: Double = 8
    static let wake: Double = 14
    static let split: Double = 2
}

struct LGGatherUniforms {
    var res_dpr_span = SIMD4<Float>(1, 1, 2, 420)
    var origin_reach_scale = SIMD4<Float>(0, 0, 480, 1)
    var gather_haze_front_w = SIMD4<Float>(0, 0, 0, 50)
    var ring_lean_split = SIMD4<Float>(0, 0.16, 0.45, 2)
    var wave = SIMD4<Float>(16, 22, 8, 14)
    var keep = SIMD4<Float>(0, 0, 0, 0)
    var keepR = SIMD4<Float>(0, 0, 0, 0)
}

struct LGSweepUniforms {
    var res_progress_from = SIMD4<Float>(1, 1, 0, 0) // xy = uRes, z = uProgress (0..1), w = uFrom (0=top,1=bottom,2=left,3=right,4=center)
    var origin_wake_line = SIMD4<Float>(0.5, 0.5, 0.35, 0.04) // xy = origin norm, z = wake width, w = front line
    var c0 = SIMD4<Float>(0.094, 0.784, 1.0, 1)   // #18c8ff
    var c1 = SIMD4<Float>(0.184, 0.420, 1.0, 1)   // #2f6bff
    var c2 = SIMD4<Float>(0.357, 0.239, 1.0, 1)   // #5b3dff
    var c3 = SIMD4<Float>(0.098, 0.878, 0.769, 1) // #19e0c4
}

struct LGGlassTokens {
    let surface: SIMD3<Float>
    let track: NSColor
    /// The chosen accent (`AppearanceStore`), read at each draw.
    var accent: NSColor { AppearanceStore.shared.palette.control }
    let accentDeep: NSColor
    let frostCenter: SIMD3<Float>
    let frostEdge: SIMD3<Float>
    let text: NSColor
    let textMuted: NSColor
    let well: NSColor

    static let light = LGGlassTokens(
        surface: lgHexRGB(0xdedfe2),
        track: lgHexColor(0xc6c5c9),
        accentDeep: lgHexColor(0x02458f),
        frostCenter: lgHexRGB(0xf9fafc),
        frostEdge: lgHexRGB(0xe2e4e9),
        text: lgHexColor(0x1d1d1f),
        textMuted: lgHexColor(0x6e6e75),
        well: NSColor(white: 0, alpha: 0.055)
    )

    static let dark = LGGlassTokens(
        surface: lgHexRGB(0x17181c),
        track: lgHexColor(0x34353b),
        accentDeep: lgHexColor(0x02458f),
        frostCenter: lgHexRGB(0x2a2c31),
        frostEdge: lgHexRGB(0x1c1d21),
        text: lgHexColor(0xf5f5f7),
        textMuted: lgHexColor(0x8d8d95),
        well: NSColor(white: 1, alpha: 0.06)
    )

    static func forDark(_ isDark: Bool) -> LGGlassTokens {
        let palette = AppearanceStore.shared.palette
        return isDark ? palette.kitDark : palette.kitLight
    }
}

@inline(__always)
func lgHexRGB(_ hex: UInt32) -> SIMD3<Float> {
    SIMD3<Float>(
        Float((hex >> 16) & 0xFF) / 255.0,
        Float((hex >> 8) & 0xFF) / 255.0,
        Float(hex & 0xFF) / 255.0
    )
}

@inline(__always)
func lgHexColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: alpha
    )
}

func lgColorRGB(_ color: NSColor) -> SIMD3<Float> {
    let c = color.usingColorSpace(.sRGB) ?? color
    return SIMD3<Float>(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
}

struct LGSliderOptics {
    var refraction: Double = 37
    var restRefraction: Double = 6
    var bevelWidth: Double = 62
    var cornerRadius: Double = 126
    var magnification: Double = 0
    var dispersion: Double = 0.12
    var blurCenter: Double = 0.35
    var blurEdge: Double = 2.2
    var frostBlur: Double = 4
    var rimIntensity: Double = 0.55
    var topReflection: Double = 0.3
    var innerShading: Double = 0.1
    var causticStrength: Double = 0.08
    var shadowOpacity: Double = 0.12
    var shadowSoftness: Double = 34
    var shadowOffset: Double = 22

    static let `default` = LGSliderOptics()

    func scaled(by k: Double) -> LGSliderOptics {
        var o = self
        o.refraction *= k
        o.restRefraction *= k
        o.bevelWidth *= k
        o.shadowSoftness *= k
        o.shadowOffset *= k
        return o
    }
}

struct LGLensState {
    var x: Double = 0
    var y: Double = 0
    var hx: Double = 1
    var hy: Double = 1
    var radius: Double = 1
    var bevel: Double = 2
    var refract: Double = 0
    var mag: Double = 0
    var disp: Double = 0
    var blurCenter: Double = 0.35
    var blurEdge: Double = 2.2
    var frost: Double = 0
    var rim: Double = 0.55
    var caustic: Double = 0.08
    var inner: Double = 0.1
    var topRefl: Double = 0.3
    var shadowOpacity: Double = 0.12
    var shadowSoftness: Double = 34
    var shadowOffset: Double = 22
    var stretchX: Double = 1
    var stretchY: Double = 1
    var shiftX: Double = 0
    var frostCenter: SIMD3<Float>? = nil
    var frostEdge: SIMD3<Float>? = nil
    var visible: Bool = true
}

/// Exact port of `pressedLens` in `controls/glass/physics.ts`.
func lgPressedLens(
    press: Double,
    restW: Double, restH: Double,
    lensW: Double, lensH: Double,
    frostAtRest: Double,
    optics o: LGSliderOptics = .default
) -> LGLensState {
    let p = max(-0.12, min(1.15, press))
    let pc = lgSaturate(press)
    let hx = lgLerp(restW / 2, lensW / 2, p)
    let hy = lgLerp(restH / 2, lensH / 2, p)
    let frost = frostAtRest * (1 - pc)
    let clear = 1 - frost
    return LGLensState(
        hx: hx,
        hy: hy,
        radius: min(lgLerp(restH / 2, o.cornerRadius, pc), min(hx, hy) - 1),
        bevel: max(lgLerp(restH * 0.42, o.bevelWidth, pc), 2),
        refract: lgLerp(o.restRefraction, o.refraction, pc) * lgLerp(0.06, 1, clear),
        mag: o.magnification * pc,
        disp: o.dispersion * clear,
        blurCenter: lgLerp(o.blurCenter, o.frostBlur, frost),
        blurEdge: lgLerp(o.blurEdge, o.frostBlur, frost),
        frost: frost,
        rim: o.rimIntensity * lgLerp(0.04, 1, clear),
        caustic: o.causticStrength * clear,
        inner: o.innerShading * clear,
        topRefl: o.topReflection * clear,
        shadowOpacity: o.shadowOpacity * lgLerp(0.55, 1, pc) * clear,
        shadowSoftness: o.shadowSoftness * lgLerp(0.6, 1, pc),
        shadowOffset: o.shadowOffset * lgLerp(0.5, 1, pc)
    )
}

// ============================================================================
// Canvas2D Drawing Helpers (controls/glass/draw.ts)
// ============================================================================

func lgDrawRoundRect(_ ctx: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat) {
    let ww = max(w, 0)
    let hh = max(h, 0)
    let rr = max(0, min(r, ww / 2, hh / 2))
    let rect = CGRect(x: x, y: y, width: ww, height: hh)
    let path = CGPath(roundedRect: rect, cornerWidth: rr, cornerHeight: rr, transform: nil)
    ctx.beginPath()
    ctx.addPath(path)
}

func lgDrawTrack(
    _ ctx: CGContext,
    x: CGFloat,
    y: CGFloat,
    length: CGFloat,
    height: CGFloat,
    fillEnd: CGFloat,
    track: NSColor,
    accent: NSColor,
    fillOpacity: CGFloat = 1.0
) {
    lgDrawRoundRect(ctx, x: x, y: y - height / 2, w: length, h: height, r: height / 2)
    ctx.setFillColor(track.cgColor)
    ctx.fillPath()

    let end = max(x + height, fillEnd)
    guard fillEnd > x, fillOpacity > 0 else { return }
    ctx.saveGState()
    ctx.setAlpha(fillOpacity)
    lgDrawRoundRect(ctx, x: x, y: y - height / 2, w: end - x, h: height, r: height / 2)
    ctx.setFillColor(accent.cgColor)
    ctx.fillPath()
    ctx.restoreGState()
}

// ============================================================================
// Metal Uniform Structs (16-byte aligned, exact match to LiquidGlassShaders.metal)
// ============================================================================

struct LGControlUniforms {
    var size_unit_devPx = SIMD4<Float>(1, 1, 1, 1)
    var center_stretch = SIMD4<Float>(0, 0, 1, 1)
    var half_radius_bevel = SIMD4<Float>(1, 1, 1, 1)
    var refract_mag_disp_sh = SIMD4<Float>(0, 0, 0, 0)
    var shift_blurC_blurE = SIMD4<Float>(0, 0, 0.35, 2.2)
    var surface_topRefl = SIMD4<Float>(0.1, 0.1, 0.1, 0.3)
    var frostCenter_frost = SIMD4<Float>(0.98, 0.98, 0.99, 0)
    var frostEdge_inner = SIMD4<Float>(0.89, 0.89, 0.91, 0.1)
    var lightDir_mix_rim = SIMD4<Float>(0, -1, 0, 0.55)
    var light = SIMD4<Float>(0, 0, 1, 0)
    var caustic_on_fg_shOp = SIMD4<Float>(0.08, 1, 0, 0.12)
    var shSoft_shOff = SIMD4<Float>(34, 22, 0, 0)
}

struct LGEngineUniforms {
    var size_center = SIMD4<Float>(1, 1, 0, 0)
    var half_lightDir = SIMD4<Float>(1, 1, 0, -1)
    var unit_devPx_rad_bev = SIMD4<Float>(1, 1, 1, 1)
    var bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, 1)
    var corners = SIMD4<Float>(1, 1, 1, 1)
    var fieldCorners = SIMD4<Float>(1, 1, 1, 1)
    var drop_count = SIMD4<Float>(0, 0, 1, 0)
    var drops: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
    var rim_caustic_in_top = SIMD4<Float>(0.55, 0.08, 0.1, 0.3)
    var topBase_rimW_fres_lm = SIMD4<Float>(0.02, 1, 0.02, 0)
    var sh_soft_off_flush = SIMD4<Float>(0.12, 34, 22, 0)
    var surface_edgeClear = SIMD4<Float>(0.1, 0.1, 0.1, 0)
    var color_textured = SIMD4<Float>(1, 1, 1, 1)
    var border_alpha = SIMD4<Float>(1, 1, 1, 0)
    var outline = SIMD4<Float>(0, 0, 0, 0)
    var borderW_outW_ref_mag = SIMD4<Float>(0, 0, 0, 0)
    var disp_blurC_blurE_sh = SIMD4<Float>(0.12, 0.35, 2.2, 0)
    var frost_fBlur_fMix_fE = SIMD4<Float>(0, 0, 1, 1)
    var sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
    var glow = SIMD4<Float>(0, 0, 1, 0)
    var light = SIMD4<Float>(0, 0, 1, 0)
    var extra = SIMD4<Float>(0, 0, 0, 0) // x = showBackOutside (1 = composite uBack outside lens), y = least alpha of a clear body
}

// ============================================================================
// Shared Metal Context & Texture Upload
// ============================================================================

@MainActor
final class LiquidGlassMetalContext {
    static let shared = LiquidGlassMetalContext()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let controlPipeline: MTLRenderPipelineState?
    let enginePipeline: MTLRenderPipelineState?
    let tabPipeline: MTLRenderPipelineState?
    let gatherPipeline: MTLRenderPipelineState?
    let sweepPipeline: MTLRenderPipelineState?
    let sampler: MTLSamplerState?
    let emptyTexture: MTLTexture?

    nonisolated private static let mslSource = """
#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Liquid Glass UI — Verbatim 1:1 MSL Port of bilalgursen/liquid-glass v3.1.5
//
// Contains both upstream WebGL2 GLSL ES 300 fragment shaders translated line-
// for-line without altering any mathematical formula, optical constant, or
// lighting weight:
//   1. `liquidGlassControlFragment`  <- controls/glass/runtime.ts (Switch, Slider, Checkbox)
//   2. `liquidGlassEngineFragment`   <- engine.ts (Tabs/Lens, SlideToConfirm, ActionButton, Input, Search)
// ============================================================================

struct LGVertexOut {
    float4 position [[position]];
    float2 vUv;
};

vertex LGVertexOut liquidGlassVertex(uint vid [[vertex_id]]) {
    // Exact 2-triangle full-screen quad matching QUAD in runtime.ts / engine.ts.
    // vUv.y = 1.0 at top, 0.0 at bottom (identical to WebGL).
    constexpr float2 positions[6] = {
        float2(-1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 uvs[6] = {
        float2(0.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0)
    };
    LGVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.vUv = uvs[vid];
    return out;
}

// ============================================================================
// 1. Controls Runtime Shader (controls/glass/runtime.ts)
// ============================================================================

struct LGControlUniforms {
    float4 size_unit_devPx;      // xy = uSize, z = uUnit, w = uDevicePx
    float4 center_stretch;       // xy = uCenter, zw = uStretch
    float4 half_radius_bevel;    // xy = uHalf, z = uRadius, w = uBevel
    float4 refract_mag_disp_sh;  // x = uRefract, y = uMag, z = uDisp, w = uBlurShift
    float4 shift_blurC_blurE;    // xy = uShift, z = uBlurC, w = uBlurE
    float4 surface_topRefl;      // xyz = uSurface, w = uTopRefl
    float4 frostCenter_frost;    // xyz = uFrostCenter, w = uFrost
    float4 frostEdge_inner;      // xyz = uFrostEdge, w = uInner
    float4 lightDir_mix_rim;     // xy = uLightDir, z = uLightMix, w = uRim
    float4 light;                // xyzw = uLight
    float4 caustic_on_fg_shOp;   // x = uCaustic, y = uLensOn, z = uFgHide, w = uShOp
    float4 shSoft_shOff;         // x = uShSoft, y = uShOff, zw = unused
};

static inline float4 sampleMetal(texture2d<float> tex, sampler s, float2 glUv) {
    return tex.sample(s, float2(glUv.x, 1.0 - glUv.y));
}

static inline float4 sampleMetalLod(texture2d<float> tex, sampler s, float2 glUv, float lod) {
    return tex.sample(s, float2(glUv.x, 1.0 - glUv.y), level(lod));
}

fragment float4 liquidGlassControlFragment(
    LGVertexOut in [[stage_in]],
    constant LGControlUniforms& u [[buffer(0)]],
    texture2d<float> uBack [[texture(0)]],
    texture2d<float> uFront [[texture(1)]],
    sampler texSampler [[sampler(0)]]
) {
    float2 vUv = in.vUv;
    float2 uSize = u.size_unit_devPx.xy;
    float uUnit = u.size_unit_devPx.z;
    float uDevicePx = u.size_unit_devPx.w;
    float2 uCenter = u.center_stretch.xy;
    float2 uStretch = u.center_stretch.zw;
    float2 uHalf = u.half_radius_bevel.xy;
    float uRadius = u.half_radius_bevel.z;
    float uBevel = u.half_radius_bevel.w;
    // The 0.65 / 0.72 / 0.60 factors here, and 0.58 / 0.62 / 0.55 in the engine shader, are not
    // upstream's: Cyrus asked for less refraction and edge light on every glass (2026-12-07).
    float uRefract = u.refract_mag_disp_sh.x * 0.65;
    float uMag = u.refract_mag_disp_sh.y * 0.72;
    float uDisp = u.refract_mag_disp_sh.z * 0.65;
    float uBlurShift = u.refract_mag_disp_sh.w;
    float2 uShift = u.shift_blurC_blurE.xy;
    float uBlurC = u.shift_blurC_blurE.z;
    float uBlurE = u.shift_blurC_blurE.w;
    float3 uSurface = u.surface_topRefl.xyz;
    float uTopRefl = u.surface_topRefl.w;
    float3 uFrostCenter = u.frostCenter_frost.xyz;
    float uFrost = u.frostCenter_frost.w;
    float3 uFrostEdge = u.frostEdge_inner.xyz;
    float uInner = u.frostEdge_inner.w * 0.60;
    float2 uLightDir = u.lightDir_mix_rim.xy;
    float uLightMix = u.lightDir_mix_rim.z;
    float uRim = u.lightDir_mix_rim.w * 0.65;
    float4 uLight = u.light;
    float uCaustic = u.caustic_on_fg_shOp.x * 0.60;
    float uLensOn = u.caustic_on_fg_shOp.y;
    float uFgHide = u.caustic_on_fg_shOp.z;
    float uShOp = u.caustic_on_fg_shOp.w;
    float uShSoft = u.shSoft_shOff.x;
    float uShOff = u.shSoft_shOff.y;

    float2 px = float2(vUv.x, 1.0 - vUv.y) * uSize;
    float2 p = px / float2(uUnit);
    float2 st = float2(vUv.x, vUv.y);
    float4 base = sampleMetal(uBack, texSampler, st);

    // The lens: this pixel from its centre, and how far outside its edge (negative inside)
    float2 local = (p - uCenter) / uStretch;
    float2 q = (abs(local) - uHalf) + float2(uRadius);
    float dist = (length(max(q, 0.0)) + min(max(q.x, q.y), 0.0)) - uRadius;

    // Surface normal from the bevel height field (0 at the rim, 1 across the flat middle)
    float2 qH = (abs(local) - uHalf) + float2(uRadius);
    float h = sqrt(1.0 - pow(1.0 - pow(clamp(-((length(max(qH, 0.0)) + min(max(qH.x, qH.y), 0.0)) - uRadius) / uBevel, 0.0, 1.0), 0.7142857142857143), 2.0));
    float2 qHx = (abs(local + float2(1.25, 0.0)) - uHalf) + float2(uRadius);
    float2 qHy = (abs(local + float2(0.0, 1.25)) - uHalf) + float2(uRadius);
    float hxVal = sqrt(1.0 - pow(1.0 - pow(clamp(-((length(max(qHx, 0.0)) + min(max(qHx.x, qHx.y), 0.0)) - uRadius) / uBevel, 0.0, 1.0), 0.7142857142857143), 2.0));
    float hyVal = sqrt(1.0 - pow(1.0 - pow(clamp(-((length(max(qHy, 0.0)) + min(max(qHy.x, qHy.y), 0.0)) - uRadius) / uBevel, 0.0, 1.0), 0.7142857142857143), 2.0));
    float3 normal = normalize(float3(-((float2(hxVal - h, hyVal - h) / float2(1.25)) * float2(42.0)), 1.0));
    float depth = clamp(1.0 - h, 0.0, 1.0);
    float edge = smoothstep(uBevel * 0.35, 0.0, -dist);
    float2 qDx = (abs(local + float2(1.25, 0.0)) - uHalf) + float2(uRadius);
    float2 qDy = (abs(local + float2(0.0, 1.25)) - uHalf) + float2(uRadius);
    // On the flat middle's diagonal the slope is (0, 0): the glass faces nowhere there.
    float2 sdfSlope = float2(
        ((length(max(qDx, 0.0)) + min(max(qDx.x, qDx.y), 0.0)) - uRadius) - dist,
        ((length(max(qDy, 0.0)) + min(max(qDy.x, qDy.y), 0.0)) - uRadius) - dist
    );
    float2 sdfDir = dot(sdfSlope, sdfSlope) > 0.0 ? normalize(sdfSlope) : float2(0.0);

    // Refraction with chromatic dispersion
    float2 refr = -((sdfDir * float2(uRefract)) * float2(pow(edge, 1.6)));
    float2 origin = uCenter + uShift;
    float2 magnified = local * float2(1.0 / ((uMag * h) + 1.0));
    float2 atG = ((origin + magnified) + refr) * float2(uUnit);
    float2 uvG = clamp(float2(atG.x / uSize.x, 1.0 - (atG.y / uSize.y)), float2(0.0005), float2(0.9995));
    float disp = uDisp * 0.35;
    float2 atR = ((origin + magnified) + (refr * float2(disp + 1.0))) * float2(uUnit);
    float2 uvR = clamp(float2(atR.x / uSize.x, 1.0 - (atR.y / uSize.y)), float2(0.0005), float2(0.9995));
    float lod = max(mix(uBlurC, uBlurE, pow(edge, 1.3)) + uBlurShift, 0.0);
    float4 texelR = sampleMetalLod(uBack, texSampler, uvR, lod);
    float4 texelG = sampleMetalLod(uBack, texSampler, uvG, lod);
    float2 atB = ((origin + magnified) + (refr * float2(1.0 - disp))) * float2(uUnit);
    float2 uvB = clamp(float2(atB.x / uSize.x, 1.0 - (atB.y / uSize.y)), float2(0.0005), float2(0.9995));
    float4 texelB = sampleMetalLod(uBack, texSampler, uvB, lod);
    float3 glass = float3(
        (texelR.xyz + (float3(1.0 - texelR.w) * uSurface)).x,
        (texelG.xyz + (float3(1.0 - texelG.w) * uSurface)).y,
        (texelB.xyz + (float3(1.0 - texelB.w) * uSurface)).z
    );

    // Top reflection
    float nx = local.x / uHalf.x;
    glass = glass * pow(clamp(float3(1.0) - (float3(1.0, 1.0, 0.72) * float3((((smoothstep(0.75, -0.05, local.y / uHalf.y) * ((nx * -0.12) + 1.0)) * uTopRefl) * 0.6) + 0.02)), float3(0.0), float3(1.0)), float3(0.45454545454545453));

    // Frosted resting state
    glass = mix(glass, mix(uFrostCenter, uFrostEdge, pow(depth, 1.6)), uFrost);

    // Inner shading
    float up = clamp(-sdfDir.y, 0.0, 1.0);
    float left = clamp(-sdfDir.x, 0.0, 1.0);
    float right = clamp(sdfDir.x, 0.0, 1.0);
    float down = clamp(sdfDir.y, 0.0, 1.0);
    glass = glass * float3(pow(clamp(1.0 - (((smoothstep(uBevel * -0.19, uBevel * -0.024, dist) * (((up + (left * 0.6)) + (right * 0.3)) + (down * 0.15))) * uInner) * 2.2), 0.0, 1.0), 0.45454545454545453));
    glass = glass * float3(pow(clamp(1.0 - (((smoothstep(uBevel * -0.73, uBevel * -0.13, dist) * left) * uInner) * 2.0), 0.0, 1.0), 0.45454545454545453));
    glass = glass * float3(pow(clamp(1.0 - (((exp(-pow(abs((dist + (uBevel * 0.45)) / (uBevel * 0.26)), 2.0)) * ((((right * 0.9) + (up * 0.5)) + (left * 0.4)) + (down * 0.3))) * uInner) * 1.5), 0.0, 1.0), 0.45454545454545453));

    // Rim light + fresnel
    float lightCos = dot(sdfDir, uLightDir);
    float facing = clamp(lightCos, 0.0, 1.0);
    float3 rimCol = mix(float3(1.0, 1.0, 1.0), mix(float3(0.82, 0.9, 1.08), float3(1.2, 0.95, 0.78), smoothstep(0.1, -0.5, nx)), down * 0.6);
    float away = clamp(-lightCos, 0.0, 1.0);
    float lean = uLightMix * 0.4;
    rimCol = mix(rimCol, float3(0.12, 0.6, 1.2), mix(left, away, lean) * 0.85);
    float rimW = max(uDevicePx * 1.1, 1.0);
    glass = glass + (rimCol * float3(
        ((smoothstep(rimW * 1.6, 0.0, abs(dist + (rimW * 1.8))) * mix((((pow(right, 2.0) * exp(-pow(abs(local.y / 30.0), 2.0))) * 0.9) + (pow(down, 2.0) * 0.2)) + (pow(left, 2.0) * 0.55), (pow(facing, 2.0) * 0.9) + (pow(away, 2.0) * 0.55), lean)) * uRim)
        + ((pow(clamp(1.0 - normal.z, 0.0, 1.0), 6.0) * mix(right, facing, lean)) * 0.02)
    ));

    // Caustic
    glass = glass + (float3(1.0, 0.92, 0.86) * float3((smoothstep(0.72, 0.98, depth) * down) * uCaustic));

    // Pointer light
    glass = mix(glass, float3(1.0, 1.0, 1.0), uLight.w * max(1.0 - (length((p - uCenter) - uLight.xy) / max(uLight.z, 0.001)), 0.0));

    // Edge AA
    float aa = max(fwidth(dist), 0.0001);
    float mask = smoothstep(aa, -aa, dist) * uLensOn;

    // Foreground layer
    float4 fgTexel = sampleMetal(uFront, texSampler, st);
    float4 fg = fgTexel * float4(1.0 - ((mask * (1.0 - uFrost)) * uFgHide));

    // Glass drop shadow (tight + ambient)
    float2 qNear = (abs(local - float2(0.0, uShOff)) - uHalf) + float2(uRadius);
    float2 qFar = (abs(local - float2(0.0, uShOff * 1.6)) - uHalf) + float2(uRadius);
    float keep = pow(clamp(1.0 - ((clamp((((((1.0 - smoothstep(-6.0, uShSoft, (length(max(qNear, 0.0)) + min(max(qNear.x, qNear.y), 0.0)) - uRadius)) * uShOp) + ((1.0 - smoothstep(-10.0, uShSoft * 1.5, (length(max(qFar, 0.0)) + min(max(qFar.x, qFar.y), 0.0)) - uRadius)) * uShOp)) * ((smoothstep(-0.1, 0.9, local.y / uHalf.y) * 0.92) + 0.08)) * smoothstep(-4.0, 14.0, dist)), 0.0, 0.85) * smoothstep(0.0, 14.0, min(min(px.x, px.y), min(uSize.x - px.x, uSize.y - px.y)))) * uLensOn), 0.0, 1.0), 0.45454545454545453);

    // Composite
    float4 col = fg + (mix(float4(base.xyz * float3(keep), base.w + ((1.0 - base.w) * (1.0 - keep))), float4(clamp(glass, float3(0.0), float3(1.0)), 1.0), mask) * float4(1.0 - fg.w));
    return max(float4(col.xyz, col.w), 0.0);
}

// ============================================================================
// 2. Main Engine Shader (engine.ts)
// ============================================================================

struct LGEngineUniforms {
    float4 size_center;          // xy = uSize, zw = uCenter
    float4 half_lightDir;        // xy = uHalf, zw = uLightDir
    float4 unit_devPx_rad_bev;   // x = uUnit, y = uDevicePx, z = uRadius, w = uBevel
    float4 bodyX_band_css_fRad;  // x = uBodyX, y = uBand, z = uCssPx, w = uFieldRadius
    float4 corners;              // uCorners (tl, tr, br, bl)
    float4 fieldCorners;         // uFieldCorners
    float4 drop_count;           // xyz = uDrop (x, radius, softness), w = uDropCount
    float4 drops[4];             // uDrops[4] (cx, cy, radius, softness)
    float4 rim_caustic_in_top;   // x = uRim, y = uCaustic, z = uInner, w = uTopRefl
    float4 topBase_rimW_fres_lm; // x = uTopBase, y = uRimWidth, z = uFresnel, w = uLightMix
    float4 sh_soft_off_flush;    // x = uShadow, y = uShadowSoft, z = uShadowOffset, w = uShadowFlush
    float4 surface_edgeClear;    // xyz = uSurface, w = uEdgeClear
    float4 color_textured;       // xyz = uColor, w = uTextured
    float4 border_alpha;         // xyz = uBorder, w = uBorderAlpha
    float4 outline;              // uOutline (rgb, a)
    float4 borderW_outW_ref_mag; // x = uBorderWidth, y = uOutlineWidth, z = uRefract, w = uMag
    float4 disp_blurC_blurE_sh;  // x = uDisp, y = uBlurCenter, z = uBlurEdge, w = uBlurShift
    float4 frost_fBlur_fMix_fE;  // x = uFrost, y = uFrostBlur, z = uFrostMix, w = uFrostEdge
    float4 sat_curve_eBand_sh;   // x = uSaturation, y = uBendCurve, z = uEdgeBand, w = uBezelShine
    float4 glow;                 // uGlow (x, y, reach, strength)
    float4 light;                // uLight (x, y, radius, strength)
    float4 extra;                // x = showBackOutside, y = least body alpha
};

static inline float lgRoundRect(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static inline float lgBodyRect(float2 p, float2 uHalf, float4 r) {
    return lgRoundRect(p, uHalf, p.x < 0.0 ? (p.y < 0.0 ? r.x : r.w) : (p.y < 0.0 ? r.y : r.z));
}

static inline float lgMelt(float a, float b, float k) {
    float h = clamp(0.5 + 0.5 * (a - b) / k, 0.0, 1.0);
    return mix(a, b, h) - k * h * (1.0 - h);
}

static inline float lgShape(float2 p, constant LGEngineUniforms& u) {
    float body = lgBodyRect(p - float2(u.bodyX_band_css_fRad.x, 0.0), u.half_lightDir.xy, u.corners);
    float3 uDrop = u.drop_count.xyz;
    if (uDrop.y > 0.0) {
        float d = length(p - float2(uDrop.x, 0.0)) - uDrop.y;
        float k = max(uDrop.z, 1e-3);
        float h = clamp(0.5 + 0.5 * (d - body) / k, 0.0, 1.0);
        body = mix(d, body, h) - k * h * (1.0 - h);
    }
    int count = int(u.drop_count.w + 0.5);
    for (int i = 0; i < 4; i++) {
        if (i >= count) break;
        body = lgMelt(length(p - u.drops[i].xy) - u.drops[i].z, body, max(u.drops[i].w, 1e-3));
    }
    return body;
}

static inline float lgField(float2 p, constant LGEngineUniforms& u) {
    return lgBodyRect(p - float2(u.bodyX_band_css_fRad.x, 0.0), u.half_lightDir.xy, u.fieldCorners);
}

static inline float lgDim(float k) {
    return pow(clamp(k, 0.0, 1.0), 1.0 / 2.2);
}

static inline float3 lgDim3(float3 k) {
    return pow(clamp(k, 0.0, 1.0), float3(1.0 / 2.2));
}

static inline float lgHeight(float2 p, float bevel, constant LGEngineUniforms& u) {
    float t = pow(clamp(-lgShape(p, u) / bevel, 0.0, 1.0), 1.0 / 1.4);
    return sqrt(1.0 - (1.0 - t) * (1.0 - t));
}

static inline float2 lgToMetalUv(float2 d, float uUnit, float2 uSize) {
    float2 q = d * uUnit;
    return clamp(q / uSize, float2(0.0005), float2(0.9995));
}

static inline float3 lgBackdrop(texture2d<float> uBack, sampler s, float2 st, float lod, float3 uSurface) {
    float4 c = uBack.sample(s, st, level(max(lod, 0.0)));
    return c.rgb + (1.0 - c.a) * uSurface;
}

static inline float3 lgFrosted(texture2d<float> uBack, sampler s, float2 p, float sigma, float uUnit, float2 uSize, float3 uSurface) {
    float lod = max(log2(sigma * 0.8 * uUnit) - 0.5, 0.0);
    float3 sum = float3(0.0);
    float total = 0.0;
    for (int i = 0; i < 32; i++) {
        float f = float(i) + 0.5;
        float r = sqrt(f / 32.0) * 2.5 * sigma;
        float a = f * 2.39996323;
        float w = exp(-0.5 * r * r / (sigma * sigma));
        sum += lgBackdrop(uBack, s, lgToMetalUv(p + r * float2(cos(a), sin(a)), uUnit, uSize), lod, uSurface) * w;
        total += w;
    }
    return sum / total;
}

static inline float3 lgBent(texture2d<float> uBack, sampler s, float2 p, float2 bend, float split, float lod, float uUnit, float2 uSize, float3 uSurface) {
    return float3(
        lgBackdrop(uBack, s, lgToMetalUv(p + bend * (1.0 + split), uUnit, uSize), lod, uSurface).r,
        lgBackdrop(uBack, s, lgToMetalUv(p + bend, uUnit, uSize), lod, uSurface).g,
        lgBackdrop(uBack, s, lgToMetalUv(p + bend * (1.0 - split), uUnit, uSize), lod, uSurface).b
    );
}

fragment float4 liquidGlassEngineFragment(
    LGVertexOut in [[stage_in]],
    constant LGEngineUniforms& u [[buffer(0)]],
    texture2d<float> uBack [[texture(0)]],
    texture2d<float> uFront [[texture(1)]],
    sampler texSampler [[sampler(0)]]
) {
    float2 uSize = u.size_center.xy;
    float2 uCenter = u.size_center.zw;
    float2 uHalf = u.half_lightDir.xy;
    float2 uLightDir = u.half_lightDir.zw;
    float uUnit = u.unit_devPx_rad_bev.x;
    float uDevicePx = u.unit_devPx_rad_bev.y;
    float uBevel = u.unit_devPx_rad_bev.w;
    float uBodyX = u.bodyX_band_css_fRad.x;
    float uBand = u.bodyX_band_css_fRad.y;
    float uCssPx = u.bodyX_band_css_fRad.z;
    float uRim = u.rim_caustic_in_top.x;
    float uCaustic = u.rim_caustic_in_top.y;
    float uInner = u.rim_caustic_in_top.z;
    float uTopRefl = u.rim_caustic_in_top.w;
    float uTopBase = u.topBase_rimW_fres_lm.x;
    float uRimWidth = u.topBase_rimW_fres_lm.y;
    float uFresnel = u.topBase_rimW_fres_lm.z;
    float uLightMix = u.topBase_rimW_fres_lm.w;
    float uShadow = u.sh_soft_off_flush.x;
    float uShadowSoft = u.sh_soft_off_flush.y;
    float uShadowOffset = u.sh_soft_off_flush.z;
    float uShadowFlush = u.sh_soft_off_flush.w;
    float3 uSurface = u.surface_edgeClear.xyz;
    float uEdgeClear = u.surface_edgeClear.w;
    float3 uColor = u.color_textured.xyz;
    float uTextured = u.color_textured.w;
    float3 uBorder = u.border_alpha.xyz;
    float uBorderAlpha = u.border_alpha.w;
    float4 uOutline = u.outline;
    float uBorderWidth = u.borderW_outW_ref_mag.x;
    float uOutlineWidth = u.borderW_outW_ref_mag.y;
    float uRefract = u.borderW_outW_ref_mag.z;
    float uMag = u.borderW_outW_ref_mag.w;
    float uDisp = u.disp_blurC_blurE_sh.x;
    float uBlurCenter = u.disp_blurC_blurE_sh.y;
    float uBlurEdge = u.disp_blurC_blurE_sh.z;
    float uBlurShift = u.disp_blurC_blurE_sh.w;
    float uFrost = u.frost_fBlur_fMix_fE.x;
    float uFrostBlur = u.frost_fBlur_fMix_fE.y;
    float uFrostMix = u.frost_fBlur_fMix_fE.z;
    float uFrostEdge = u.frost_fBlur_fMix_fE.w;
    float uSaturation = u.sat_curve_eBand_sh.x;
    float uBendCurve = u.sat_curve_eBand_sh.y;
    float uEdgeBand = u.sat_curve_eBand_sh.z;
    float uBezelShine = u.sat_curve_eBand_sh.w;
    float4 uGlow = u.glow;
    float4 uLight = u.light;

    // Metal in.position.xy already has y = 0 at top, matching `px` in engine.ts.
    float2 px = in.position.xy;
    float2 local = px / uUnit - uCenter;
    float dist = lgShape(local, u);

    float ny = local.y / uHalf.y;
    float nx = (local.x - uBodyX) / uHalf.x;
    float ly = local.y;

    // Drop shadow: tight + ambient, kept near the glass, faded before the canvas edge.
    float vFade = smoothstep(-0.1, 0.9, ny) * 0.92 + 0.08;
    float outside = mix(smoothstep(-4.0, 14.0, dist), 1.0, uShadowFlush);
    float nearSh = 1.0 - smoothstep(-6.0, uShadowSoft, lgShape(local - float2(0.0, uShadowOffset), u));
    float farSh = 1.0 - smoothstep(-10.0, uShadowSoft * 1.5, lgShape(local - float2(0.0, uShadowOffset * 1.6), u));
    float border = min(min(px.x, px.y), min(uSize.x - px.x, uSize.y - px.y));
    float sh = clamp((nearSh + farSh) * uShadow * vFade * outside, 0.0, 0.85) * smoothstep(0.0, 14.0, border);
    float4 baseBack = u.extra.x > 0.5 ? uBack.sample(texSampler, px / uSize) : float4(0.0);
    float keepSh = lgDim(1.0 - sh);
    float4 outsideCol = float4(baseBack.rgb * keepSh, baseBack.a + (1.0 - baseBack.a) * (1.0 - keepSh));

    // Glow
    float glowAt = 0.0;
    if (uGlow.w > 0.0) {
        float2 gd = (local - uGlow.xy) / max(uGlow.z, 1.0);
        glowAt = uGlow.w * exp(-dot(gd, gd));
    }

    // Outside the glass: early out with shadow
    float aa = max(fwidth(dist), 1e-4);
    float mask = 1.0 - smoothstep(-aa, aa, dist);
    if (mask <= 0.0) {
        return outsideCol;
    }

    // Surface normal from the bevel height field
    float e = 1.25;
    float h = lgHeight(local, uBevel, u);
    float2 grad = float2(lgHeight(local + float2(e, 0.0), uBevel, u) - h, lgHeight(local + float2(0.0, e), uBevel, u) - h) / e;
    float3 normal = normalize(float3(-grad * 42.0, 1.0));
    float depth = clamp(1.0 - h, 0.0, 1.0);
    float edge = 1.0 - smoothstep(0.0, uBevel * uEdgeBand, -dist);
    float2 dir = normalize(float2(lgShape(local + float2(e, 0.0), u) - dist, lgShape(local + float2(0.0, e), u) - dist) + 1e-6);

    float3 glass;
    if (uTextured > 0.5) {
        float bendEdge = edge;
        float2 bendDir = dir;
        if (uBand > 0.0) {
            float fd = lgField(local, u);
            bendDir = normalize(float2(lgField(local + float2(e, 0.0), u) - fd, lgField(local + float2(0.0, e), u) - fd) + 1e-6);
            bendEdge = 1.0 - smoothstep(0.0, uBand, -fd);
        }
        float2 magnified = local / (uMag * h + 1.0);
        float2 bend = -bendDir * uRefract * pow(bendEdge, uBendCurve);
        float split = uDisp * 0.35;
        float lod = max(mix(uBlurCenter, uBlurEdge, pow(bendEdge, 1.3)) + uBlurShift, 0.0);
        float2 at = uCenter + magnified;
        if (uFrostBlur > 0.0 && dist < 1.0) {
            float3 frost = lgFrosted(uBack, texSampler, at + bend, uFrostBlur * mix(1.0, uFrostEdge, pow(bendEdge, 1.3)), uUnit, uSize, uSurface);
            glass = uFrostMix < 1.0 ? mix(lgBent(uBack, texSampler, at, bend, split, lod, uUnit, uSize, uSurface), frost, uFrostMix) : frost;
        } else {
            glass = lgBent(uBack, texSampler, at, bend, split, lod, uUnit, uSize, uSurface);
        }
        if (uSaturation != 1.0) {
            glass = max(mix(float3(dot(glass, float3(0.2126, 0.7152, 0.0722))), glass, uSaturation), 0.0);
        }
    } else {
        glass = mix(uSurface, uColor, 1.0 - edge * uEdgeClear);
    }

    // Top reflection
    float top = ((1.0 - smoothstep(-0.05, 0.75, ny)) * (1.0 - nx * 0.12) * uTopRefl * 0.6 + uTopBase);
    glass *= lgDim3(1.0 - float3(1.0, 1.0, 0.72) * top);

    // Frosted resting state: a still lens is the flat highlight colour
    glass = mix(glass, uColor, uFrost * step(0.5, uTextured));

    // Inner shading (uniformly softened edge refraction/bevel)
    float up = clamp(-dir.y, 0.0, 1.0);
    float right = clamp(dir.x, 0.0, 1.0);
    float left = clamp(-dir.x, 0.0, 1.0);
    float down = clamp(dir.y, 0.0, 1.0);
    float innerScale = uInner * 0.58;
    float innerBand = smoothstep(uBevel * -0.19, uBevel * -0.024, dist);
    glass *= lgDim(1.0 - innerBand * (up + left * 0.6 + right * 0.3 + down * 0.15) * innerScale * 2.2);
    float deepBand = smoothstep(uBevel * -0.73, uBevel * -0.13, dist);
    glass *= lgDim(1.0 - deepBand * left * innerScale * 2.0);
    float hx = (dist + uBevel * 0.45) / (uBevel * 0.26);
    float ring = exp(-hx * hx);
    glass *= lgDim(1.0 - ring * (right * 0.9 + up * 0.5 + left * 0.4 + down * 0.3) * innerScale * 1.5);

    // Rim light + fresnel
    float fresnel = pow(clamp(1.0 - normal.z, 0.0, 1.0), 6.0);
    float rimW = max(uDevicePx * 1.1, 1.0) * uRimWidth;
    float rimLine = 1.0 - smoothstep(0.0, rimW * 1.6, abs(dist + rimW * 1.8));
    float fall = exp(-(ly / 30.0) * (ly / 30.0));
    float studio = right * right * fall * 0.9 + down * down * 0.2 + left * left * 0.55;
    float lightCos = dot(dir, uLightDir);
    float facing = clamp(lightCos, 0.0, 1.0);
    float away = clamp(-lightCos, 0.0, 1.0);
    float aimed = facing * facing * 0.9 + away * away * 0.55;
    float lean = uLightMix * 0.4;
    float rimDir = mix(studio, aimed, lean);
    float front = mix(right, facing, lean);
    float back = mix(left, away, lean);
    float3 bounce = float3(1.0);
    float3 rimCol = mix(float3(1.0), bounce, down * 0.6);
    rimCol = mix(rimCol, bounce * 0.6, back * 0.85);
    glass += rimCol * (rimLine * rimDir * (uRim * 0.62) + fresnel * front * (uFresnel * 0.58) * step(0.001, uRim));

    // Glow
    float glassL = max(dot(glass, float3(0.2126, 0.7152, 0.0722)), 1e-4);
    glass *= pow(glassL, 1.0 / (1.0 + glowAt)) / glassL;

    // Pointer light (LIGHT)
    float white = uLight.w > 0.0 ? uLight.w * max(1.0 - length(local - uLight.xy) / max(uLight.z, 1e-3), 0.0) : 0.0;
    if (white > 0.0) glass = mix(glass, float3(1.0), min(white, 1.0));

    // Caustic
    glass += float3(1.0, 0.92, 0.86) * smoothstep(0.72, 0.98, depth) * down * (uCaustic * 0.55);

    // Border & outline (widths are in points; convert to optics units via uCssPx)
    float bw = uBorderWidth * uCssPx;
    float ow = uOutlineWidth * uCssPx;
    float lineAlpha = step(1e-4, uBorderWidth) * uBorderAlpha;
    glass = mix(glass, uBorder, smoothstep(-bw - aa, -bw + aa, dist) * lineAlpha);
    float outLineMask = uOutlineWidth > 0.0
        ? smoothstep(-ow - aa, -ow + aa, dist) * uOutline.a
        : 0.0;
    if (outLineMask > 0.0) {
        glass = mix(glass, uOutline.rgb, outLineMask);
    }
    if (uBezelShine > 0.0) {
        float toLight = abs(dir.x + dir.y);
        float along = max(-dist, 0.0) / (1.22 * uCssPx * sqrt(max(1.0, toLight)));
        if (along < 1.0) glass = mix(glass, float3(1.0), uBezelShine * pow(min(1.0, toLight), 1.5) * (1.0 - pow(along, 1.5)));
    }

    float bodyAlpha = 1.0;
    if (uTextured < 0.5) {
        float cMax = max(uColor.r, max(uColor.g, uColor.b));
        float cMin = min(uColor.r, min(uColor.g, uColor.b));
        float chroma = cMax - cMin;
        float lightFill = smoothstep(0.78, 0.96, cMin);
        float baseA = max(mix(0.42, 0.94, smoothstep(0.08, 0.32, chroma)), mix(0.42, 0.96, lightFill));
        bodyAlpha = clamp(baseA + edge * 0.18 + rimLine * 0.38 + lineAlpha * 0.28 + outLineMask * 0.70, 0.0, 1.0);
        bodyAlpha = max(bodyAlpha, u.extra.y);
    }
    float4 glassOut = float4(clamp(glass, 0.0, 1.0) * bodyAlpha, bodyAlpha);
    float4 col = mix(outsideCol, glassOut, mask);
    // Front layer (selected labels) sits on the frosted pill and fades as the lens clears.
    float4 fg = uFront.sample(texSampler, px / uSize) * mask * uFrost * step(0.5, uTextured);
    return fg + col * (1.0 - fg.a);
}

// ============================================================================
// 3. Gather Page Ripple Shader (glass-gather.ts — GlimmScope port)
// ============================================================================

struct LGGatherUniforms {
    float4 res_dpr_span;
    float4 origin_reach_scale;
    float4 gather_haze_front_w;
    float4 ring_lean_split;
    float4 wave;
    float4 keep;
    float4 keepR;
};

static inline float4 lgGatherPage(texture2d<float> uPage, sampler s, float2 p, float2 uRes, float lod) {
    return uPage.sample(s, clamp(p / uRes, float2(0.0), float2(1.0)), level(max(lod, 0.0)));
}

static inline float4 lgGatherSoft(texture2d<float> uPage, sampler s, float2 p, float r, float2 uRes, float uDpr) {
    if (r < 0.4) return lgGatherPage(uPage, s, p, uRes, 0.0);
    float lod = max(0.0, log2(r * uDpr / 5.0));
    float4 acc = lgGatherPage(uPage, s, p, uRes, lod);
    for (int i = 1; i < 16; i++) {
        float fi = float(i);
        float a = fi * 2.39996;
        acc += lgGatherPage(uPage, s, p + float2(cos(a), sin(a)) * sqrt(fi / 16.0) * r, uRes, lod);
    }
    return acc / 16.0;
}

fragment float4 liquidGlassGatherFragment(
    LGVertexOut in [[stage_in]],
    constant LGGatherUniforms& u [[buffer(0)]],
    texture2d<float> uPage [[texture(0)]],
    sampler texSampler [[sampler(0)]]
) {
    float2 uRes = u.res_dpr_span.xy;
    float uDpr = u.res_dpr_span.z;
    float uSpan = u.res_dpr_span.w;
    float2 uO = u.origin_reach_scale.xy;
    float uReach = u.origin_reach_scale.z;
    float uScale = u.origin_reach_scale.w;
    float uGather = u.gather_haze_front_w.x;
    float uHaze = u.gather_haze_front_w.y;
    float uFront = u.gather_haze_front_w.z;
    float uWidth = u.gather_haze_front_w.w;
    float uRing = u.ring_lean_split.x;
    float2 uLean = u.ring_lean_split.yz;
    float uSplit = u.ring_lean_split.w;
    float4 uWave = u.wave;
    float4 uKeep = u.keep;
    float uKeepR = u.keepR.x;

    float2 px = float2(in.vUv.x, 1.0 - in.vUv.y) * uRes;
    float2 d = px - uO;
    float dist = length(d);
    float2 dir = dist > 0.001 ? d / dist : float2(0.0);
    float within = 1.0 - smoothstep(0.6 * uReach, uReach, dist);

    float nearG = exp(-dist / (uLean.y * uSpan));
    float2 move = d * uGather * uLean.x * nearG;
    float blur = uHaze * uWave.x * uScale * nearG * nearG * smoothstep(48.0, 48.0 + 0.22 * uSpan, dist);

    float uu = (dist - uFront) / uWidth;
    float crest = exp(-uu * uu);
    float trough = exp(-pow(abs((uu + 2.6) / 1.4), 2.0));
    move -= dir * (crest * uWave.y - trough * uWave.z) * uRing * uScale;
    blur += uWave.w * uScale * uRing * exp(-pow(abs((uu * 0.5 + 0.2) / 0.9), 2.0));

    move *= within;
    blur *= within;

    float shown = smoothstep(0.2, 1.2, length(move) + blur);
    if (uKeep.z > 0.0) {
        float2 q = abs(px - uKeep.xy) - uKeep.zw + uKeepR;
        shown *= smoothstep(-0.5, 0.5, length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - uKeepR);
    }
    if (shown <= 0.0) {
        return float4(0.0);
    }

    float2 sp = px + move;
    float4 col = lgGatherSoft(uPage, texSampler, sp, blur, uRes, uDpr);

    float split = crest * uRing * uSplit * uScale * within;
    if (split > 0.3) {
        float lod = max(0.0, log2(blur * uDpr / 5.0));
        col.r = lgGatherPage(uPage, texSampler, sp + dir * split, uRes, lod).r;
        col.b = lgGatherPage(uPage, texSampler, sp - dir * split, uRes, lod).b;
    }

    return float4(col.rgb * shown, shown);
}

// ============================================================================
// 4. Distortion Waves Sweep Shader (glass-sweep.ts / glass-wave-renderer.ts)
// ============================================================================

struct LGSweepUniforms {
    float4 res_progress_from;
    float4 origin_wake_line;
    float4 c0;
    float4 c1;
    float4 c2;
    float4 c3;
};

static inline float lgHash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

fragment float4 liquidGlassSweepFragment(
    LGVertexOut in [[stage_in]],
    constant LGSweepUniforms& u [[buffer(0)]],
    texture2d<float> uPage [[texture(0)]],
    sampler texSampler [[sampler(0)]]
) {
    float2 uv = float2(in.vUv.x, 1.0 - in.vUv.y);
    float2 uRes = u.res_progress_from.xy;
    float p = u.res_progress_from.z;
    int fromMode = int(u.res_progress_from.w + 0.5);
    float2 origin = u.origin_wake_line.xy;
    float wake = u.origin_wake_line.z;
    float lineW = u.origin_wake_line.w;

    // Distance along wave travel axis (0 -> 1.35)
    float coord = 0.0;
    float2 dir = float2(0.0, 1.0);
    if (fromMode == 0) { // top
        coord = uv.y;
        dir = float2(0.0, 1.0);
    } else if (fromMode == 1) { // bottom
        coord = 1.0 - uv.y;
        dir = float2(0.0, -1.0);
    } else if (fromMode == 2) { // left
        coord = uv.x;
        dir = float2(1.0, 0.0);
    } else if (fromMode == 3) { // right
        coord = 1.0 - uv.x;
        dir = float2(-1.0, 0.0);
    } else { // center ring
        float2 aspect = float2(uRes.x / max(uRes.y, 1.0), 1.0);
        float2 d = (uv - origin) * aspect;
        float len = length(d);
        coord = len / 1.25;
        dir = len > 1e-4 ? normalize(d) : float2(0.0, 1.0);
    }

    float front = -0.15 + p * 1.65;
    float delta = front - coord; // > 0 behind front (in wake), < 0 ahead

    // Fade in and out smoothly at start/end of sweep
    float env = smoothstep(0.0, 0.08, p) * (1.0 - smoothstep(0.82, 1.0, p));

    // Lensing crest right at the front + chromatic split
    float crest = exp(-pow(delta / max(lineW, 0.01), 2.0));
    float wakeMask = smoothstep(0.0, lineW * 1.2, delta) * exp(-max(delta, 0.0) / max(wake, 0.05));
    float strength = clamp(crest * 0.95 + wakeMask * 0.72, 0.0, 1.0) * env;
    if (strength <= 0.002) {
        return float4(0.0);
    }

    // Refracted backdrop sample with RGB chromatic split
    float2 bend = -dir * (crest * 0.032 + wakeMask * 0.012) * env;
    float2 split = dir * crest * 0.009 * env;
    float lod = clamp(wakeMask * 2.2 + crest * 1.4, 0.0, 4.0);
    float r = uPage.sample(texSampler, clamp(uv + bend + split, 0.0, 1.0), level(lod)).r;
    float g = uPage.sample(texSampler, clamp(uv + bend, 0.0, 1.0), level(lod)).g;
    float b = uPage.sample(texSampler, clamp(uv + bend - split, 0.0, 1.0), level(lod)).b;
    float3 refracted = float3(r, g, b);

    // 4-stop color wake (pale -> light -> vivid -> deep)
    float t = clamp(delta / max(wake * 1.6, 0.05), 0.0, 1.0);
    float3 bandCol = t < 0.33
        ? mix(u.c3.rgb, u.c0.rgb, t / 0.33)
        : (t < 0.66 ? mix(u.c0.rgb, u.c1.rgb, (t - 0.33) / 0.33)
                    : mix(u.c1.rgb, u.c2.rgb, (t - 0.66) / 0.34));

    // Specular pale front line + subtle wake sparkle dots
    float frontLine = exp(-pow(delta / max(lineW * 0.45, 0.005), 2.0));
    float2 cell = floor(uv * uRes * 0.14);
    float spark = step(0.985, lgHash21(cell + floor(p * 18.0))) * wakeMask * 0.65;

    float3 col = mix(refracted, bandCol, wakeMask * 0.48) + bandCol * crest * 0.45 + float3(1.0) * (frontLine * 0.55 + spark);
    float alpha = clamp(strength * 0.88, 0.0, 0.92);
    return float4(clamp(col, 0.0, 1.0) * alpha, alpha);
}

"""

    /// The compiled shaders, made once on whichever thread asks first.
    private struct Compiled: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let control, engine, tab, gather, sweep: MTLRenderPipelineState?
    }
    nonisolated private static let compiled: Compiled? = compile()

    /// Compiles the shaders off the main thread, so the first glass control
    /// does not hold it.
    nonisolated static func warm() {
        DispatchQueue.global(qos: .userInitiated).async { _ = compiled }
    }

    nonisolated private static func compile() -> Compiled? {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let library = try? dev.makeLibrary(source: mslSource + LGTabLensShader.source, options: nil) else { return nil }
        let makePipeline = { (fragName: String) -> MTLRenderPipelineState? in
            guard let vf = library.makeFunction(name: "liquidGlassVertex"),
                  let ff = library.makeFunction(name: fragName) else { return nil }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = false
            return try? dev.makeRenderPipelineState(descriptor: desc)
        }
        return Compiled(device: dev, queue: queue,
                        control: makePipeline("liquidGlassControlFragment"),
                        engine: makePipeline("liquidGlassEngineFragment"),
                        tab: makePipeline("liquidGlassTabFragment"),
                        gather: makePipeline("liquidGlassGatherFragment"),
                        sweep: makePipeline("liquidGlassSweepFragment"))
    }

    private init() {
        guard let compiled = Self.compiled else {
            self.device = nil
            self.commandQueue = nil
            self.controlPipeline = nil
            self.enginePipeline = nil
            self.tabPipeline = nil
            self.gatherPipeline = nil
            self.sweepPipeline = nil
            self.sampler = nil
            self.emptyTexture = nil
            return
        }
        let dev = compiled.device
        self.device = dev
        self.commandQueue = compiled.queue
        self.controlPipeline = compiled.control
        self.enginePipeline = compiled.engine
        self.tabPipeline = compiled.tab
        self.gatherPipeline = compiled.gather
        self.sweepPipeline = compiled.sweep

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.mipFilter = .linear
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        self.sampler = dev.makeSamplerState(descriptor: sDesc)

        // 2x2 transparent fallback texture
        let tDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false)
        tDesc.usage = .shaderRead
        if let tex = dev.makeTexture(descriptor: tDesc) {
            var zeros = [UInt8](repeating: 0, count: 16)
            tex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: &zeros, bytesPerRow: 8)
            self.emptyTexture = tex
        } else {
            self.emptyTexture = nil
        }
    }

    func makeBitmapAndTexture(width: Int, height: Int, mipmapped: Bool) -> (CGContext, MTLTexture)? {
        guard let dev = device, width >= 2, height >= 2 else { return nil }
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: mipmapped
        )
        desc.usage = [.shaderRead]
        desc.storageMode = dev.hasUnifiedMemory ? .shared : .managed
        guard let tex = dev.makeTexture(descriptor: desc) else { return nil }
        return (ctx, tex)
    }
}

// ============================================================================
// Reusable Zero-Idle-Cost Metal Host View (Sleeps when springs settle)
// ============================================================================

/// Base NSView hosting a transparent `CAMetalLayer` with on-demand `CADisplayLink`.
/// Sleeps completely (0% CPU/GPU) when animations settle; wakes on `invalidate()`.
@MainActor
final class LiquidGlassSurfaceView: NSView {
    enum Mode {
        case control
        case engine
        /// A tab bar's lifted lens (LGTabLensShader).
        case tabLens
    }

    let mode: Mode
    private let metalLayer = CAMetalLayer()
    private var displayLink: CADisplayLink?
    #if DEBUG
    /// Ticks in place of the display link in a window on no display, where the
    /// link never fires: the off-screen pictures (`OffscreenSettingsShot`).
    private var offscreenTimer: Timer?
    #endif
    private var lastTimestamp: CFTimeInterval = 0
    private var dirty = true
    /// What the layer shows now. A frame equal to it is not drawn. Set only once
    /// a frame has been handed to the GPU, so one that could not be drawn is retried.
    private var shown: ShownFrame?
    private var firstPictureQueued = false
    private var failedDraws = 0
    private static let maxFailedDraws = 3
    private var simWasMoving = false
    /// `bg`/`fg` were uploaded and no frame has shown them yet.
    private var canvasPending = false
    /// The pixels last uploaded, kept only from frames drawn at rest.
    private var uploadedCanvas: (bg: Data, fg: Data)?

    private struct ShownFrame: Equatable {
        var width: Int
        var height: Int
        var scale: CGFloat
        /// The uniforms' bytes; empty when the control drew no glass.
        var uniforms: Data
    }

    private var devW = 0
    private var devH = 0
    private var dpr: CGFloat = 2
    private var bgCtx: CGContext?
    private var bgTex: MTLTexture?
    private var fgCtx: CGContext?
    private var fgTex: MTLTexture?
    private var occlusionObserver: NSObjectProtocol?
    private var texturesParked = false
    private var inFlightGPUCommands = 0

    // Cursor light & press light tracking
    private var trackingArea: NSTrackingArea?
    private var pointerLocal: CGPoint? = nil
    private var pointerMix: Double = 0
    private var pressLightGlow = LGSpring(x: 0, v: 0)

    /// A brief press light with no pointer behind it (engine.light `brief`): it
    /// is lit at once and fades on the light's own fade.
    func flashPressLight() {
        pressLightGlow = LGSpring(x: LGLight.press, v: 0)
        pressLightAt = .zero // The glass's centre: no pointer lit it.
        wake()
    }
    /// Where the held pointer lit the glass, from the lens centre, pt; nil until it is on
    /// the glass. The light stays at that point of the glass until the pointer lets go: it
    /// goes along with a lens that moves, and follows nothing (`lit.x`, `lit.y` in engine.ts).
    private var pressLightAt: CGPoint?
    /// Where the lighting pointer is, in this view, top-left origin (`beam`).
    private var beam: CGPoint = .zero
    var isPointerPressed: Bool = false {
        didSet {
            guard isPointerPressed != oldValue else { return }
            if isPointerPressed {
                pressLightAt = nil
                beam = pressOriginInView
            }
            wake()
        }
    }
    var pressOriginInView: CGPoint = .zero
    /// Where the cursor light last pointed, in half degrees; it stays there as the light
    /// fades out (`aimLight` in runtime.ts).
    private var aim: Double = -180
    var cursorLightEnabled: Bool = true
    var fgUnderLens: Float = 0
    /// Set to `false` for solid/tinted glass controls that never draw into `bg`/`fg`,
    /// avoiding per-frame CPU bitmap clears, texture uploads, and mipmap passes.
    var usesCanvasTextures: Bool = true
    /// Optional cache predicate for controls whose `bg`/`fg` textures stay static across
    /// animation frames (e.g. `LiquidGlassTabs`). When it returns `false`, `renderFrame`
    /// skips clearing, redrawing, uploading, and mipmapping `bg`/`fg` and reuses the
    /// already-uploaded GPU textures for locked 120fps motion.
    var shouldRedrawCanvasTextures: ((_ isDark: Bool, _ sizePt: CGSize) -> Bool)?
    private var canvasTexturesValid = false
    /// True while a draw closure is called with cleared `bg`/`fg` that will be
    /// uploaded: a control that keeps its canvas between frames must paint all
    /// of it again, whatever its own key says (the textures can be dropped
    /// while the window is hidden).
    private(set) var redrawsCanvas = false

    /// In the light Notchi window (`inNotchiWindow`): no shading inside
    /// the edge, and a fainter shadow.
    var softensLight = false

    // Callbacks supplied by each control
    var onStep: ((_ dt: Double, _ reducedMotion: Bool) -> Bool)?
    var onDrawControl: ((_ bg: CGContext, _ fg: CGContext, _ tokens: LGGlassTokens, _ isDark: Bool, _ sizePt: CGSize) -> (LGLensState, Double))?
    var onDrawEngine: ((_ bg: CGContext, _ fg: CGContext, _ tokens: LGGlassTokens, _ isDark: Bool, _ sizePt: CGSize) -> LGEngineUniforms?)?

    private static let shaderDprRef: Double = 2.27

    init(mode: Mode) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        metalLayer.device = LiquidGlassMetalContext.shared.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.backgroundColor = NSColor.clear.cgColor
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "drawableSize": NSNull(),
        ]
        layer = metalLayer
        NotificationCenter.default.addObserver(self, selector: #selector(accentChanged),
                                               name: .accentPaletteChanged, object: nil)
    }

    @objc private func accentChanged() { invalidate() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
    }

    private var canRender: Bool {
        guard let window else { return false }
        #if DEBUG
        if window.screen == nil { return true }
        #endif
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Glass canvas is purely visual; events pass through to the SwiftUI control.
        return nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleOcclusionChange() }
            }
            metalLayer.contentsScale = window.backingScaleFactor
            metalLayer.frame = bounds
            shown = nil
            // Drawn even in a window not on screen yet. Occlusion is reported
            // after the window is up, and drawn only then, the controls were
            // missing from its first frames.
            renderNowIfReady(evenHidden: true)
            if canRender {
                wake()
            } else {
                stopLink()
                parkTexturesIfIdle()
            }
        } else {
            stopLink()
            parkTexturesIfIdle()
        }
    }

    private func handleOcclusionChange() {
        if canRender {
            if dirty || shown == nil {
                renderNowIfReady()
            }
            // Nothing ticks out of sight: a control changed meanwhile, or
            // hidden half way through a move, goes on from there. One at rest
            // stops again after a tick, without drawing.
            wake()
        } else {
            stopLink()
            parkTexturesIfIdle()
        }
    }

    /// A new size is drawn on the next tick. `layout` cannot tell: AppKit has
    /// already resized the backing layer by then, and the layer goes on showing
    /// the picture of the old size. Not drawn here: a draw inside each size
    /// change of an animation drops frames.
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        guard changed else { return }
        invalidate()
        // Off screen nothing ticks: the first picture is drawn once this layout
        // is over, so the control is there when its window comes up.
        if window != nil, !canRender, shown == nil, !firstPictureQueued {
            firstPictureQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.firstPictureQueued = false
                if self.shown == nil { self.renderNowIfReady(evenHidden: true) }
            }
        }
    }

    override func layout() {
        super.layout()
        let frameChanged = metalLayer.frame != bounds
        if frameChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.frame = bounds
            CATransaction.commit()
            renderNowIfReady(evenHidden: shown == nil)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        guard cursorLightEnabled else { return }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        // Flip y to top-left CSS coordinates
        pointerLocal = CGPoint(x: pt.x, y: bounds.height - pt.y)
        wake()
    }

    override func mouseExited(with event: NSEvent) {
        pointerLocal = nil
        wake()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        canvasTexturesValid = false
        invalidate()
    }

    func invalidateCanvasTextures() {
        canvasTexturesValid = false
        invalidate()
    }

    /// - Parameter evenHidden: draws in a window that is not on screen, for a
    ///   control with no picture yet.
    func renderNowIfReady(evenHidden: Bool = false) {
        if canRender || (evenHidden && window != nil), bounds.width >= 2, bounds.height >= 2 {
            if renderFrame() {
                dirty = false
            } else {
                invalidate()
            }
        } else {
            invalidate()
        }
    }

    func invalidate() {
        dirty = true
        wake()
    }

    func wake() {
        guard canRender else { return }
        #if DEBUG
        if window?.screen == nil {
            guard offscreenTimer == nil else { return }
            lastTimestamp = 0
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.tick(now: CACurrentMediaTime(), nominalDt: 1.0 / 60)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            offscreenTimer = timer
            return
        }
        #endif
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(onTick(_:)))
            link.preferredFrameRateRange = .motion
            link.add(to: .main, forMode: .common)
            displayLink = link
            lastTimestamp = 0
        }
    }

    private func stopLink() {
        displayLink?.invalidate()
        displayLink = nil
        #if DEBUG
        offscreenTimer?.invalidate()
        offscreenTimer = nil
        #endif
        lastTimestamp = 0
    }

    private func parkTexturesIfIdle() {
        guard !canRender, inFlightGPUCommands == 0 else { return }
        if !texturesParked {
            _ = bgTex?.setPurgeableState(.volatile)
            _ = fgTex?.setPurgeableState(.volatile)
            if bgTex != nil || fgTex != nil {
                texturesParked = true
            }
        }
        uploadedCanvas = nil
    }

    private func ensureTextures(sizePt: CGSize, scale: CGFloat) -> Bool {
        if texturesParked {
            texturesParked = false
            let bgEmpty = bgTex.map { $0.setPurgeableState(.nonVolatile) == .empty } ?? true
            let fgEmpty = fgTex.map { $0.setPurgeableState(.nonVolatile) == .empty } ?? true
            if bgEmpty || fgEmpty {
                bgTex = nil
                fgTex = nil
                bgCtx = nil
                fgCtx = nil
                devW = 0
                devH = 0
                canvasTexturesValid = false
                uploadedCanvas = nil
            }
        }
        let w = max(2, Int(round(sizePt.width * scale)))
        let h = max(2, Int(round(sizePt.height * scale)))
        if w == devW && h == devH && scale == dpr && bgTex != nil && fgTex != nil {
            return true
        }
        guard let (bc, bt) = LiquidGlassMetalContext.shared.makeBitmapAndTexture(width: w, height: h, mipmapped: true),
              let (fc, ft) = LiquidGlassMetalContext.shared.makeBitmapAndTexture(width: w, height: h, mipmapped: false) else {
            return false
        }
        devW = w
        devH = h
        dpr = scale
        bgCtx = bc
        bgTex = bt
        fgCtx = fc
        fgTex = ft
        texturesParked = false
        canvasTexturesValid = false
        uploadedCanvas = nil
        metalLayer.drawableSize = CGSize(width: w, height: h)
        metalLayer.contentsScale = scale
        return true
    }

    private var isDarkAppearance: Bool {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    @objc private func onTick(_ link: CADisplayLink) {
        let now = link.timestamp
        tick(now: now, nominalDt: link.targetTimestamp > now ? min(link.targetTimestamp - now, 1.0 / 60.0) : (1.0 / 120.0))
    }

    private func tick(now: CFTimeInterval, nominalDt: Double) {
        guard canRender else {
            stopLink()
            parkTexturesIfIdle()
            return
        }
        let dt = lastTimestamp > 0 ? min(now - lastTimestamp, 1.0 / 30.0) : nominalDt
        lastTimestamp = now

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let mixTarget: Double = (cursorLightEnabled && pointerLocal != nil) ? 1.0 : 0.0
        let mixBefore = pointerMix
        if reduced {
            pointerMix = mixTarget
        } else {
            pointerMix += (mixTarget - pointerMix) * min(1.0, dt * 6.0)
            if abs(pointerMix - mixTarget) < 0.002 { pointerMix = mixTarget }
        }

        // Advance pointer press light (LIGHT in engine.ts)
        let lightTarget = (LGLight.on && isPointerPressed) ? LGLight.press : 0.0
        let lightMoving: Bool
        if reduced {
            pressLightGlow = LGSpring(x: lightTarget, v: 0)
            lightMoving = false
        } else {
            let omega = (2.0 * .pi) / max(isPointerPressed ? LGLight.rise : LGLight.fade, 0.01)
            let zeta = isPointerPressed ? min(1.0, max(0.05, 1.0 - LGLight.riseBounce)) : 1.0
            lightMoving = lgStepSpring(&pressLightGlow, target: lightTarget, omega: omega, zeta: zeta, dt: dt)
        }

        let simMoving = onStep?(dt, reduced) ?? false
        let mixMoving = pointerMix != mixTarget
        let needsDraw = dirty || simMoving || mixMoving || (pointerMix != mixBefore) || lightMoving

        // Only the light moves on the other frames, and it is all uniforms.
        let canvasMoving = simMoving || simWasMoving
        simWasMoving = simMoving

        if needsDraw {
            if renderFrame(canvasMayDiffer: dirty || canvasMoving || reduced, inMotion: canvasMoving) {
                dirty = false
                failedDraws = 0
            } else {
                dirty = true
                failedDraws += 1
            }
        }

        // After a few failures it sleeps still dirty; the next wake draws it.
        let gaveUp = failedDraws >= Self.maxFailedDraws
        if !simMoving && !mixMoving && !lightMoving && (!dirty || gaveUp) {
            failedDraws = 0
            stopLink()
        }
    }

    /// The cursor light's direction for a lens at `center` (pt). It turns in half-degree
    /// steps, less than a level of rim light each, so a cursor far off leaves the glass as it is.
    private func aimLight(center: CGPoint) -> SIMD2<Float> {
        if let pt = pointerLocal {
            let dx = Double(pt.x - center.x), dy = Double(pt.y - center.y)
            if hypot(dx, dy) > 0.5 { aim = (atan2(dy, dx) * (360 / Double.pi)).rounded() }
        }
        return SIMD2<Float>(Float(cos(aim * .pi / 360)), Float(sin(aim * .pi / 360)))
    }

    /// A held pointer lights the glass it is on, or comes onto (a lens arriving under it).
    /// `center` and `half` of the glass, pt. Returns the light's place from the centre.
    private func pressLight(center: CGPoint, half: CGSize) -> CGPoint? {
        if isPointerPressed, pressLightAt == nil {
            if NSEvent.pressedMouseButtons & 1 != 0, let window, window.screen != nil {
                let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                beam = CGPoint(x: pt.x, y: bounds.height - pt.y)
            }
            let dx = beam.x - center.x, dy = beam.y - center.y
            if abs(dx) <= half.width, abs(dy) <= half.height { pressLightAt = CGPoint(x: dx, y: dy) }
        }
        return pressLightAt
    }

    /// Draws the current state unless the layer already shows it. False when it
    /// could not be drawn.
    /// - Parameters:
    ///   - canvasMayDiffer: false when nothing `bg`/`fg` are drawn from has changed.
    ///   - inMotion: the canvas changes every frame, so it is uploaded without comparing.
    private func renderFrame(canvasMayDiffer: Bool = true, inMotion: Bool = false) -> Bool {
        let sizePt = bounds.size
        guard sizePt.width >= 2, sizePt.height >= 2 else { return false }
        let scale = min(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 2.0)
        guard let queue = LiquidGlassMetalContext.shared.commandQueue,
              let sampler = LiquidGlassMetalContext.shared.sampler,
              let emptyTex = LiquidGlassMetalContext.shared.emptyTexture else { return false }

        let w = max(2, Int(round(sizePt.width * scale)))
        let h = max(2, Int(round(sizePt.height * scale)))
        if !usesCanvasTextures {
            if w != devW || h != devH || scale != dpr {
                devW = w
                devH = h
                dpr = scale
                metalLayer.drawableSize = CGSize(width: w, height: h)
                metalLayer.contentsScale = scale
            }
        } else {
            guard ensureTextures(sizePt: sizePt, scale: scale) else { return false }
        }

        let isDark = isDarkAppearance
        let tokens = LGGlassTokens.forDark(isDark)

        let redrawCanvas: Bool
        if !usesCanvasTextures {
            redrawCanvas = false
        } else if let predicate = shouldRedrawCanvasTextures {
            redrawCanvas = !canvasTexturesValid || predicate(isDark, sizePt)
        } else {
            redrawCanvas = !canvasTexturesValid || canvasMayDiffer
        }

        redrawsCanvas = redrawCanvas
        if redrawCanvas, let bgCtx, let fgCtx {
            // Clear and orient both CGContexts to top-left CSS point coordinates
            for ctx in [bgCtx, fgCtx] {
                ctx.saveGState()
                ctx.setBlendMode(.copy)
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0))
                ctx.fill(CGRect(x: 0, y: 0, width: devW, height: devH))
                ctx.setBlendMode(.normal)
                ctx.translateBy(x: 0, y: CGFloat(devH))
                ctx.scaleBy(x: scale, y: -scale)
            }
        }

        // The closure still draws when the textures are kept; that goes to a 1x1 context.
        let activeBgCtx = redrawCanvas ? (bgCtx ?? Self.scratchContext) : Self.scratchContext
        let activeFgCtx = redrawCanvas ? (fgCtx ?? Self.scratchContext) : Self.scratchContext

        var controlUniforms: LGControlUniforms?
        var engineUniforms: LGEngineUniforms?

        switch mode {
        case .control:
            if let (lens, unit) = onDrawControl?(activeBgCtx, activeFgCtx, tokens, isDark, sizePt) {
                var u = LGControlUniforms()
                let unitPx = unit * Double(scale)
                u.size_unit_devPx = SIMD4<Float>(Float(devW), Float(devH), Float(unitPx), Float(1.0 / max(unitPx, 1e-4)))
                u.center_stretch = SIMD4<Float>(Float(lens.x), Float(lens.y), Float(lens.stretchX), Float(lens.stretchY))
                let hx = max(lens.hx, 0.5)
                let hy = max(lens.hy, 0.5)
                let rad = max(0, min(lens.radius, min(hx, hy) - 0.5))
                let bev = max(lens.bevel, 1.0)
                u.half_radius_bevel = SIMD4<Float>(Float(hx), Float(hy), Float(rad), Float(bev))
                let blurShift = log2(max(unitPx / Self.shaderDprRef, 1e-3))
                u.refract_mag_disp_sh = SIMD4<Float>(Float(lens.refract), Float(lens.mag), Float(lens.disp), Float(blurShift))
                u.shift_blurC_blurE = SIMD4<Float>(Float(lens.shiftX), 0, Float(lens.blurCenter), Float(lens.blurEdge))
                u.surface_topRefl = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, Float(lens.topRefl))
                let fc = lens.frostCenter ?? tokens.frostCenter
                let fe = lens.frostEdge ?? tokens.frostEdge
                u.frostCenter_frost = SIMD4<Float>(fc.x, fc.y, fc.z, Float(lens.frost))
                u.frostEdge_inner = SIMD4<Float>(fe.x, fe.y, fe.z, Float(lens.inner))

                let center = CGPoint(x: lens.x * unit, y: lens.y * unit)
                let dir = aimLight(center: center)
                u.lightDir_mix_rim = SIMD4<Float>(dir.x, dir.y, Float(cursorLightEnabled ? pointerMix : 0), Float(lens.rim))

                let at = lens.visible
                    ? pressLight(center: center, half: CGSize(width: lens.hx * lens.stretchX * unit, height: lens.hy * lens.stretchY * unit))
                    : pressLightAt
                let shine = lgClamp(pressLightGlow.x)
                if shine > 0, let at {
                    let strength = isDark ? LGLight.strengthDark : LGLight.strength
                    let span = min(max(LGLight.sizeMin, LGLight.sizeMax), max(LGLight.sizeMin, LGLight.size * 2.0 * max(hx * lens.stretchX, hy * lens.stretchY) * unit))
                    let k = max(unit, 1e-4)
                    u.light = SIMD4<Float>(Float(Double(at.x) / k), Float(Double(at.y) / k), Float(span / k), Float(shine * strength))
                }

                u.caustic_on_fg_shOp = SIMD4<Float>(Float(lens.caustic), lens.visible ? 1 : 0, fgUnderLens, Float(lens.shadowOpacity))
                u.shSoft_shOff = SIMD4<Float>(Float(lens.shadowSoftness), Float(lens.shadowOffset), 0, 0)
                controlUniforms = u
            }

        case .tabLens:
            if var u = onDrawEngine?(activeBgCtx, activeFgCtx, tokens, isDark, sizePt) {
                // One design unit is one point, and it takes no light but its own.
                u.size_center.x = Float(devW)
                u.size_center.y = Float(devH)
                u.unit_devPx_rad_bev.x = Float(scale)
                u.unit_devPx_rad_bev.y = Float(1.0 / scale)
                engineUniforms = u
            }

        case .engine:
            if var u = onDrawEngine?(activeBgCtx, activeFgCtx, tokens, isDark, sizePt) {
                if softensLight, !isDark {
                    u.rim_caustic_in_top.z = 0
                    u.sh_soft_off_flush.x *= 0.5
                    u.surface_edgeClear.w *= 0.3
                }
                let unitPx = Double(u.unit_devPx_rad_bev.x) * Double(scale)
                u.size_center.x = Float(devW)
                u.size_center.y = Float(devH)
                u.unit_devPx_rad_bev.x = Float(unitPx)
                u.unit_devPx_rad_bev.y = Float(1.0 / max(unitPx, 1e-4))
                u.bodyX_band_css_fRad.z = Float(Double(scale) / max(unitPx, 1e-4))
                u.disp_blurC_blurE_sh.w = Float(log2(max(unitPx / Self.shaderDprRef, 1e-3)))

                let unit = Double(u.unit_devPx_rad_bev.x) / Double(scale)
                let center = CGPoint(x: Double(u.size_center.z) * unit, y: Double(u.size_center.w) * unit)
                if cursorLightEnabled {
                    let dir = aimLight(center: center)
                    u.half_lightDir.z = dir.x
                    u.half_lightDir.w = dir.y
                    u.topBase_rimW_fres_lm.w = Float(pointerMix)
                }

                let half = CGSize(width: Double(u.half_lightDir.x) * unit, height: Double(u.half_lightDir.y) * unit)
                let bodyX = Double(u.bodyX_band_css_fRad.x) * unit
                let at = pressLight(center: CGPoint(x: center.x + bodyX, y: center.y), half: half)
                let shine = lgClamp(pressLightGlow.x)
                if shine > 0, u.light.w == 0, let at {
                    let strength = isDark ? LGLight.strengthDark : LGLight.strength
                    let span = min(LGLight.sizeMax, max(LGLight.sizeMin, LGLight.size * 2.0 * Double(max(half.width, half.height))))
                    let k = max(unit, 1e-4)
                    u.light = SIMD4<Float>(Float((Double(at.x) + bodyX) / k), Float(Double(at.y) / k), Float(span / k), Float(shine * strength))
                }
                engineUniforms = u
            }
        }

        if redrawCanvas, let bgCtx, let fgCtx, let bgTex, let fgTex {
            bgCtx.restoreGState()
            fgCtx.restoreGState()
            let bytes = devW * 4 * devH
            if let bgData = bgCtx.data, let fgData = fgCtx.data,
               inMotion || !canvasTexturesValid || !matchesUploaded(bg: bgData, fg: fgData, count: bytes) {
                let region = MTLRegionMake2D(0, 0, devW, devH)
                bgTex.replace(region: region, mipmapLevel: 0, withBytes: bgData, bytesPerRow: devW * 4)
                fgTex.replace(region: region, mipmapLevel: 0, withBytes: fgData, bytesPerRow: devW * 4)
                uploadedCanvas = inMotion ? nil : (Data(bytes: bgData, count: bytes), Data(bytes: fgData, count: bytes))
                canvasPending = true
            }
            canvasTexturesValid = true
        }

        var uniforms = Data()
        if let controlUniforms {
            uniforms = withUnsafeBytes(of: controlUniforms) { Data($0) }
        } else if let engineUniforms {
            uniforms = withUnsafeBytes(of: engineUniforms) { Data($0) }
        }
        let frame = ShownFrame(width: w, height: h, scale: scale, uniforms: uniforms)
        // Without uniforms nothing samples the canvas.
        if frame == shown && (!canvasPending || uniforms.isEmpty) { return true }

        guard let drawable = metalLayer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else { return false }

        // Generate mipmaps only when `bgTex` was updated since the last frame shown
        if canvasPending, let bgTex, let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: bgTex)
            blit.endEncoding()
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        let boundBg = usesCanvasTextures ? (bgTex ?? emptyTex) : emptyTex
        let boundFg = usesCanvasTextures ? (fgTex ?? emptyTex) : emptyTex

        if let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc) {
            enc.setFragmentTexture(boundBg, index: 0)
            enc.setFragmentTexture(boundFg, index: 1)
            enc.setFragmentSamplerState(sampler, index: 0)

            if var cu = controlUniforms, let pipe = LiquidGlassMetalContext.shared.controlPipeline {
                enc.setRenderPipelineState(pipe)
                enc.setFragmentBytes(&cu, length: MemoryLayout<LGControlUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            } else if var eu = engineUniforms, let pipe = mode == .tabLens ? LiquidGlassMetalContext.shared.tabPipeline : LiquidGlassMetalContext.shared.enginePipeline {
                enc.setRenderPipelineState(pipe)
                enc.setFragmentBytes(&eu, length: MemoryLayout<LGEngineUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
            enc.endEncoding()
        }

        inFlightGPUCommands += 1
        cmd.addCompletedHandler { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightGPUCommands = max(0, self.inFlightGPUCommands - 1)
                if self.inFlightGPUCommands == 0 {
                    self.parkTexturesIfIdle()
                }
            }
        }
        cmd.present(drawable)
        cmd.commit()
        shown = frame
        canvasPending = false
        return true
    }

    private func matchesUploaded(bg: UnsafeMutableRawPointer, fg: UnsafeMutableRawPointer, count: Int) -> Bool {
        guard let uploadedCanvas, uploadedCanvas.bg.count == count, uploadedCanvas.fg.count == count else { return false }
        return uploadedCanvas.bg.withUnsafeBytes { memcmp($0.baseAddress!, bg, count) == 0 }
            && uploadedCanvas.fg.withUnsafeBytes { memcmp($0.baseAddress!, fg, count) == 0 }
    }

    private static let scratchContext: CGContext = {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
    }()
}

// ============================================================================
// GlassLayer (glass-layer.tsx) — the lens a host's glass is drawn with
// ============================================================================

/// `GlassOptics` (glass-layer.tsx): each value multiplies the kit's own; 1 = the kit's look.
struct LGOptics {
    var rim = 1.0
    var rimWidth = 1.0
    var fresnel = 1.0
    var inner = 1.0
    var reflection = 1.0
    var caustic = 1.0
    var mirror = 1.0
    var saturation = 1.0
    var shadow = 1.0
    var shadowSoftness = 1.0
    var shadowOffset = 1.0
    var shadowFlush = false
    var bevel = 1.0
    var bendDepth = 1.0
    var bendCurve = 1.6
    var outlineColor = SIMD3<Float>(0, 0, 0)
    var outlineAlpha = 0.0
    var outlineWidth = 1.0
    var borderColor: SIMD3<Float>? = nil
    var borderAlpha = 0.0
    var borderWidth = 1.0

    /// `OPTICS` in glass-search.tsx / glass-input.tsx: Search's field glass.
    static let search = LGOptics(
        rim: 0.75, inner: 0.25, reflection: 0.25, caustic: 0.25, mirror: 0.25, saturation: 2,
        shadow: 1.74, shadowSoftness: 4.17, shadowOffset: 1.82, shadowFlush: true,
        outlineColor: SIMD3<Float>(0, 0, 0), outlineAlpha: 0.13, outlineWidth: 0.85
    )
}

/// GlassLayer's constants (glass-layer.tsx).
enum LGLayer {
    static let pressScale = 1.08
    static let hoverScale = 1.04
    static let hoverGrow = 0.08
    static let maxGrowPx = 6.0
    static let dropletGap = 0.25
    static let designHeight = 120.0
}

/// The springs and state of one GlassLayer (`view.step` in glass-layer.tsx).
struct LGLayerState {
    var press = LGSpring(x: 0, v: 0)
    var growX = LGSpring(x: 0, v: 0)
    var growY = LGSpring(x: 0, v: 0)
    var scale = LGSpring(x: 1, v: 0)
    var drop = LGSpring(x: 0, v: 0)
    /// How much the droplet is on its way in (0–1).
    var closing = 1.0
    var hovered = false
    var pressed = false
    var apart = false
    var hasDroplet = false
    var flash = LGFlash()

    /// `step(dt, still)` for a single droplet (no row, no pulse).
    mutating func step(dt: Double, still: Bool, swell: Bool, width w: Double) -> Bool {
        let maxScale = 1 + (2 * LGLayer.maxGrowPx) / max(w, 1)
        if still {
            press = LGSpring(x: 0, v: 0); growX = press; growY = press
            drop = LGSpring(x: hasDroplet && apart ? 1 : 0, v: 0)
            closing = drop.x != 0 ? 0 : 1
            scale = LGSpring(x: 1, v: 0)
            return false
        }
        let hov = (swell && hovered) ? 1.0 : 0.0
        let down = swell && pressed
        let target = down ? min(LGLayer.pressScale, maxScale) : hov > 0 ? min(LGLayer.hoverScale, maxScale) : 1
        let a = lgStepSpring(&press, target: down ? 1 : 0, spec: LGSprings.press, dt: dt)
        let b = lgStepSpring(&growX, target: hov, spec: LGSprings.hoverX, dt: dt)
        let c = lgStepSpring(&growY, target: hov, spec: LGSprings.hoverY, dt: dt)
        let d = lgStepSpring(&scale, target: target, spec: LGSprings.press, dt: dt)
        let isApart = apart && !(swell && pressed)
        let e = hasDroplet ? lgStepSpring(&drop, target: isApart ? 1 : 0, spec: isApart ? LGSprings.dropletOut : LGSprings.dropletIn, dt: dt) : false
        closing = lgClamp(closing + (isApart ? -1 : 1) * dt * 12)
        let f = flash.step(dt: dt)
        return a || b || c || d || e || f
    }
}

/// GLOW (engine.ts) and GLOW_SMALL / GLOW_BRIEF.
struct LGGlowTune {
    var amount = 3.55, stack = 3.0, select = 0.45, selectReach = 1.6, selectSpread = 1.2
    var reach = 1.65, spread = 3.0, hold = 0.2, riseSpeed = 60.0, fadeSpeed = 5.5, spreadSpeed = 5.0
    static let glow = LGGlowTune()
    static let small = LGGlowTune(reach: 0.7, spread: 0.7, riseSpeed: 24)
    static func of(small k: Double, brief: Bool) -> LGGlowTune {
        var t: LGGlowTune
        if k <= 0 { t = glow } else if k >= 1 { t = small } else {
            let a = glow, b = small
            t = LGGlowTune(
                amount: lgLerp(a.amount, b.amount, k), stack: lgLerp(a.stack, b.stack, k),
                select: lgLerp(a.select, b.select, k), selectReach: lgLerp(a.selectReach, b.selectReach, k),
                selectSpread: lgLerp(a.selectSpread, b.selectSpread, k), reach: lgLerp(a.reach, b.reach, k),
                spread: lgLerp(a.spread, b.spread, k), hold: lgLerp(a.hold, b.hold, k),
                riseSpeed: lgLerp(a.riseSpeed, b.riseSpeed, k), fadeSpeed: lgLerp(a.fadeSpeed, b.fadeSpeed, k),
                spreadSpeed: lgLerp(a.spreadSpeed, b.spreadSpeed, k))
        }
        // The Tabs landing light. GLOW_BRIEF (rise 90, fade 11, 3.55) peaked in about one
        // frame and was gone in 0.2 s, which read as a flicker: it now comes up in about
        // 0.1 s, holds 0.08 s and fades over about 0.5 s, peaking at 0.9.
        if brief { t.hold = 0.08; t.riseSpeed = 28; t.fadeSpeed = 6; t.spreadSpeed = 5; t.amount = 0.9 }
        return t
    }
}

/// A button's flash (`flash`, `stepFlash`, `flashOf` in engine.ts): a press lets light in where it lands.
struct LGFlash {
    var glow = LGSpring(x: 0, v: 0)
    var spread = LGSpring(x: 0, v: 0)
    var x = 0.0, y = 0.0, hold = 0.0, level = 0.0, small = 0.0, height = 0.0
    var held = false
    var brief = false

    /// A press at (x, y) from the host's centre, pt; nil = its centre.
    /// `share`: how much of a button's flash this glass takes (`flash` on GlassLayer).
    mutating func fire(x px: Double?, y py: Double?, w: Double, h: Double, brief b: Bool = false, share: Double = 1) {
        if glow.x < 0.08 { spread = LGSpring(x: 0, v: 0) }
        x = px.map { lgClamp($0, -w / 2, w / 2) } ?? 0
        y = py.map { lgClamp($0, -h / 2, h / 2) } ?? 0
        brief = b
        height = h
        small = 1 - lgSmooth(2, 2.4, w / max(h, 1))
        let t = LGGlowTune.of(small: small, brief: brief)
        level = min(max(glow.x, 0) + share, t.stack * share)
        hold = t.hold
    }

    mutating func step(dt: Double) -> Bool {
        if glow.x == 0 && hold == 0 && !held { return false }
        let lit = held || hold > 0
        let holding = hold > 0
        hold = max(0, hold - dt)
        let t = LGGlowTune.of(small: small, brief: brief)
        let a = lgStepSpring(&glow, target: lit ? level : 0, omega: lit ? t.riseSpeed : t.fadeSpeed, zeta: 1, dt: dt)
        let b = lgStepSpring(&spread, target: lit || glow.x > 0.004 ? 1 : 0, omega: t.spreadSpeed, zeta: 1, dt: dt)
        if !a && !lit && glow.x <= 0.004 { glow = LGSpring(x: 0, v: 0) }
        return holding || held || a || (b && glow.x > 0.004)
    }

    /// `uGlow`: centre from the lens centre, radius, amount, in design units of `unit` pt.
    func uniform(unit: Double, k: Double = 1) -> SIMD4<Float> {
        guard glow.x > 0.004 else { return SIMD4<Float>(0, 0, 1, 0) }
        let t = LGGlowTune.of(small: small, brief: brief)
        let reach = t.reach + t.spread * lgClamp(spread.x)
        return SIMD4<Float>(Float(x / unit), Float(y / unit), Float(height * reach / unit), Float(max(0, glow.x) * t.amount))
    }
}

/// `lens()` in glass-layer.tsx and the uniforms engine.ts sets from it, for clear glass.
/// The app has no picture of what is behind a control, so the glass is drawn untextured: its
/// fill is the tint over the page by `tint` (the share clear glass frosts the backdrop toward it).
/// `padX`/`padTop`: where the host sits in the canvas, pt. `corner`: nil = a pill.
func lgLayerUniforms(
    _ s: LGLayerState, w: Double, h: Double, padX: Double, padTop: Double,
    corner: Double? = nil, swell: Bool, optics o: LGOptics, tint: Double,
    surface: SIMD3<Float>, tinted: SIMD3<Float>? = nil,
    stretch: (x: Double, y: Double) = (1, 1), shift: (x: Double, y: Double) = (0, 0),
    hostScaled: Bool = false, growCap: Double? = nil
) -> LGEngineUniforms {
    // Upstream the host (and the canvas in it) is scaled by `scale` and the glass divides it back
    // out; here the canvas is not scaled with the host, so the glass carries the whole of it.
    let maxScale = 1 + (2 * LGLayer.maxGrowPx) / max(w, 1)
    let p = lgClamp(s.press.x, -0.12, 1.15)
    let sc = hostScaled ? max(0.5, s.scale.x) : 1
    let k = lgLerp(1, min(LGLayer.pressScale, maxScale), p) / sc
    // `growCap`: the most the swell adds per side, pt. A tall card would
    // otherwise grow by 8% of its height.
    let grow = swell ? min(h * LGLayer.hoverGrow, growCap ?? .infinity) / sc : 0
    let t = s.hasDroplet ? lgClamp(s.drop.x, 0, 1.06) : 0
    let pull = h * (1 + LGLayer.dropletGap) * t
    let sh = max(1, h)
    let hy = (h / 2) * k + grow * s.growY.x
    let dropX = (w / 2 - h / 2) * k + grow * lgLerp(s.growX.x - s.growY.x, s.growX.x * 0.5, lgSmooth(0, 0.15, t))
    let pc = lgClamp(s.press.x)
    let unit = sh / LGLayer.designHeight
    let bevel = lgLerp(LGLayer.designHeight * 0.42, 62, pc)
    let radius = corner.map { $0 * (hy / (h / 2)) } ?? 999
    let bridge = h * 0.34 * stretch.y * lgSmooth(0, 0.15, t) * (1 - lgSmooth(0.8, 1, t))
    let dip = hypot(hy * stretch.y, (pull * k * stretch.x) / 2) - hy * stretch.y
    let hx = (w / 2 - pull / 2) * k + grow * s.growX.x
    let bodyX = (-pull / 2) * k
    let bevelOut = (corner == nil ? bevel : min(bevel, (radius / unit) * 1.2)) * max(0.05, o.bevel)
    let band = (corner == nil || s.hasDroplet) ? 0 : bevel * 0.35 * max(0.05, o.bendDepth)
    let shadow = 0.12 * lgLerp(0.55, 1, pc) * max(0, o.shadow)
    let shadowSoft = 34 * lgLerp(0.6, 1, pc) * max(0.05, o.shadowSoftness)
    let shadowOff = 22 * lgLerp(0.5, 1, pc) * max(0, o.shadowOffset)

    // Clear glass: white on a light page, black on a dark one.
    let lum = 0.2126 * Double(surface.x) + 0.7152 * Double(surface.y) + 0.0722 * Double(surface.z)
    let tc: SIMD3<Float> = lum > 0.5 ? SIMD3<Float>(1, 1, 1) : SIMD3<Float>(0, 0, 0)
    let fill = tinted ?? (surface + (tc - surface) * Float(lgClamp(tint)))
    let px = stretch.x, py = stretch.y

    var u = LGEngineUniforms()
    let lhx = hx * px, lhy = hy * py
    u.size_center = SIMD4<Float>(0, 0, Float((padX + w / 2 + shift.x) / unit), Float((padTop + h / 2 + shift.y) / unit))
    u.half_lightDir = SIMD4<Float>(Float(max(lhx / unit, 0.5)), Float(max(lhy / unit, 0.5)), 0, -1)
    let r = max(0, min(radius, lhx - 0.5, lhy - 0.5) / unit)
    let fieldR = min(max(r, band), max(0, (min(lhx, lhy) - 0.5) / unit))
    u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, Float(r), Float(max(bevelOut, 2)))
    u.bodyX_band_css_fRad = SIMD4<Float>(Float(bodyX * px / unit), Float(band), 1, Float(fieldR))
    u.corners = SIMD4<Float>(repeating: Float(r))
    u.fieldCorners = SIMD4<Float>(repeating: Float(fieldR))
    if t > 0.001 {
        let dk = lgLerp(bridge, min(bridge, 4 * dip), s.closing)
        u.drop_count = SIMD4<Float>(Float(dropX * px / unit), Float(hy * py / unit), Float(dk / unit), 0)
    } else {
        u.drop_count = SIMD4<Float>(0, 0, 0, 0)
    }
    u.rim_caustic_in_top = SIMD4<Float>(Float(0.55 * o.rim), Float(0.08 * o.caustic), Float(0.1 * o.inner), Float(0.3 * o.reflection))
    u.topBase_rimW_fres_lm = SIMD4<Float>(Float(0.02 * o.reflection), Float(max(0.05, o.rimWidth)), Float(0.02 * o.fresnel), 0)
    u.sh_soft_off_flush = SIMD4<Float>(Float(shadow), Float(shadowSoft), Float(shadowOff), o.shadowFlush ? 1 : 0)
    u.surface_edgeClear = SIMD4<Float>(surface.x, surface.y, surface.z, 0.2)
    u.color_textured = SIMD4<Float>(fill.x, fill.y, fill.z, 0)
    u.sat_curve_eBand_sh = SIMD4<Float>(Float(max(0, o.saturation)), Float(max(0.05, o.bendCurve)), Float(0.35 * max(0.05, o.bendDepth)), 0)
    // Under an outline the border line is as much wider as the outline covers of it (widths in pt).
    let outlined = o.outlineAlpha > 0 ? max(0, o.outlineWidth) : 0
    if let bc = o.borderColor, o.borderAlpha > 0 {
        u.border_alpha = SIMD4<Float>(bc.x, bc.y, bc.z, Float(lgClamp(o.borderAlpha)))
        u.borderW_outW_ref_mag = SIMD4<Float>(Float(max(0, o.borderWidth) + outlined), Float(outlined), 0, 0)
    } else {
        u.border_alpha = SIMD4<Float>(fill.x, fill.y, fill.z, 1)
        u.borderW_outW_ref_mag = SIMD4<Float>(0, Float(outlined), 0, 0)
    }
    u.outline = SIMD4<Float>(o.outlineColor.x, o.outlineColor.y, o.outlineColor.z, outlined > 0 ? Float(lgClamp(o.outlineAlpha)) : 0)
    let g = s.flash.uniform(unit: unit)
    u.glow = g
    return u
}

/// The room a GlassLayer's canvas keeps around its host (`padX`, `above`, `padBottom` in lens()).
func lgLayerPads(w: Double, h: Double, swell: Bool, optics o: LGOptics, reach: Double) -> (x: Double, top: Double, bottom: Double) {
    let sh = max(1, h)
    let cast = o.shadow > 0
    let softly = (swell ? 34 : 34 * 0.6) * max(0.05, o.shadowSoftness) * 1.5
    let below = ((swell ? 22 : 22 * 0.5) * max(0, o.shadowOffset) * 1.6 + softly) / LGLayer.designHeight
    let beside = cast && o.shadowSoftness > 1 ? ceil((sh * softly) / LGLayer.designHeight) + 8 : 0
    let hy = h / 2 * LGLayer.pressScale + (swell ? h * LGLayer.hoverGrow : 0)
    let padX = max(8, ceil(reach - w / 2 + 2), beside)
    let above = max(10, ceil(hy - h / 2 + 2), ceil(beside / 3))
    let padBottom = max(!cast ? above : (sh * max(0.8, below + 0.08)).rounded() + 4 + (beside > 0 ? 8 : 0), 0)
    return (padX, above, padBottom)
}
