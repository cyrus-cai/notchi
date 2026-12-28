import AppKit
import SwiftUI
import simd

// GlassTabBar (glass-tab-bar.tsx, glass-tab-bar-motion.ts, and `tabFace` in engine.ts):
// a floating bar of glass for the main sections of a page. A press lifts the selection into
// a lens that follows a drag and lands on a tab, and the bar stretches after the pointer.
//
// The motion's laws and the lens's optics are those of moerat's Liquid Glass
// (https://github.com/unzoid/liquid-glass), numbers unchanged. Its notice:
//
//   MIT License
//   Copyright (c) 2026 Glass HQ
//   Copyright (c) 2026 unzoid
//   Copyright (c) 2026 ktiays (UiUi)
//   Copyright (c) 2025-2026 ktiays (IPR)
//   Copyright (c) 2024-Present ktiays (Respring)
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this software
//   and associated documentation files (the "Software"), to deal in the Software without
//   restriction, including without limitation the rights to use, copy, modify, merge, publish,
//   distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
//   Software is furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all copies or
//   substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
//   BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
//   NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
//   DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

// MARK: - Motion (glass-tab-bar-motion.ts)

enum LGTabBar {
    struct Period { var response: Double; var damping: Double }

    static let settle = Period(response: 0.4, damping: 0.85)
    static let follow = Period(response: 0.2, damping: 0.85)
    static let size = Period(response: 0.25, damping: 1)
    static let lift: Double = 16 * scale
    static let magnify: Double = 0.16
    static let rise = Period(response: 0.25, damping: 1)
    static let fade = Period(response: 0.4, damping: 1)
    static let hang: Double = 0.22
    static let near: Double = 8
    static let pull: Double = 32

    /// Cyrus's size: words only, no icons, so the bar is 36 pt tall (62 upstream). The lens's lift
    /// and bend shrink with it.
    static let height: Double = 36
    static let scale: Double = height / 62
    static let tabWidth: Double = 80
    /// `PILL_OVER`, `ROW_IN`, `PAD` and `COVERS` in glass-tab-bar.tsx.
    static let pillOver: Double = 3
    static let rowIn: Double = 6
    static let padX: Double = 32
    static let padTop: Double = 20
    static let padBottom: Double = 44
    static let covers: Double = 0.25

    /// Within a hundredth of a point, and nearly still, it rests.
    static func step(_ s: inout LGSpring, _ target: Double, _ by: Period, _ dt: Double, unit: Double = 1) -> Bool {
        let moving = lgStepSpring(&s, target: target, omega: 2 * .pi / by.response, zeta: by.damping, dt: dt)
        if !moving || abs(s.x - target) * unit >= 0.01 || abs(s.v) * unit >= 0.2 { return moving }
        s = LGSpring(x: target, v: 0)
        return false
    }

    /// Past `low` and `high` a value goes on only a little further, and ever less.
    static func soft(_ x: Double, _ low: Double, _ high: Double) -> Double {
        let edge = lgClamp(x, low, high), tail = (high - low) / 3
        return tail > 0 ? edge + tail * tanh(0.55 * (x - edge) / tail) : edge
    }
}

/// The lens gives way to its own speed: speeding up it lengthens and thins, slowing down it gathers.
private struct LGTabFlex {
    var width = LGSpring(x: 1, v: 0), height = LGSpring(x: 1, v: 0), drift = LGSpring(x: 0, v: 0)
    private var at: Double?
    private var speed = 0.0, change = 0.0, since = 0.0
    private var sampled = false
    private var toW = 1.0, toH = 1.0, toX = 0.0
    private var by = LGTabBar.Period(response: 0.444, damping: 0.56)

    init() {}

    mutating func reset() {
        let kept = by
        self = LGTabFlex()
        by = kept
    }

    mutating func step(_ dt: Double, x: Double, w: Double, h: Double) -> Bool {
        since += dt
        let drawn = x + drift.x * width.x
        if at == nil || since > 0.05 + 1e-9 {
            sampled = false
            at = drawn
            speed = 0; change = 0; since = 0
        } else if let was = at, since >= 0.4 / 120 {
            let next = was + 0.3 * (drawn - was)
            let weight = sampled ? 0.3 : 1
            let now = speed + weight * ((next - was) / since - speed)
            change += weight * ((abs(now) - abs(speed)) / since - change)
            speed = now
            at = next
            sampled = true
            since = 0
        }
        let a = LGTabBar.step(&width, toW, by, dt, unit: w)
        let b = LGTabBar.step(&height, toH, by, dt, unit: h)
        let c = LGTabBar.step(&drift, toX, by, dt)
        let t = lgClamp((min(w, h) - 37) / 33)
        let room = 10 + 90 * t
        let low = 0.9 - 0.15 * t, high = 1.1 + 0.05 * t
        let push = abs(change) < 0.001 ? 0 : change / (2000 + 500 * t)
        let widest = min(high, 1 + room / w), thinnest = max(low, 1 - room / h)
        let sx = LGTabBar.soft(1 + push * (widest - 1), max(low, 1 - room / w), widest)
        let sy = LGTabBar.soft(1 + push * (thinnest - 1), thinnest, min(high, 1 + room / h))
        toW = sx
        toH = sy
        toX = (1 - sx) * w / 2 * (speed < -0.001 ? -1 : 1)
        by = LGTabBar.Period(response: 0.444 + 0.056 * t, damping: 0.56 + 0.34 * t)
        return a || b || c || abs(sx - width.x) > 1e-4 || abs(sy - height.x) > 1e-4
    }
}

/// `createTabBarMotion`: numbers in, numbers out.
struct LGTabBarMotion {
    struct Slot: Equatable { var x: Double; var w: Double }
    struct Frame: Equatable {
        var barX = 0.0, barY = 0.0, barSX = 1.0, barSY = 1.0
        var x = 0.0, w = 0.0, grow = 0.0, sy = 1.0
        /// How far the glass is up (0–1), and its size with it.
        var up = 0.0, size = 0.0
        var moving = false
    }
    private struct Hold { var index: Int; var from: CGPoint; var over: Int; var dragged = false }

    private(set) var w = 1.0, h = LGTabBar.height
    private(set) var slots: [Slot] = []
    private(set) var index = 0
    private var x = LGSpring(x: 0, v: 0), wide = LGSpring(x: 0, v: 0)
    private var goal = 0.0, goalW = 0.0
    private var how = LGTabBar.settle
    private var lift = LGSpring(x: 0, v: 0), clear = LGSpring(x: 0, v: 0)
    private var raised = false, lowering = false, arriving = false, bending = false
    private var raisedFor = 0.0
    private var flex = LGTabFlex()
    private var grow = LGSpring(x: 1, v: 0), pullX = LGSpring(x: 0, v: 0), pullY = LGSpring(x: 0, v: 0), strain = LGSpring(x: 0, v: 0)
    private var toGrow = 1.0, toX = 0.0, toY = 0.0, toStrain = 0.0
    private var hold: Hold?

    var held: Bool { hold != nil }

    /// `weigh`: longer bars swell less, taller ones are heavier.
    private var weight: (scale: Double, threshold: Double, hold: LGTabBar.Period, release: LGTabBar.Period) {
        let long = max(w, h), small = long < 120
        let t = small ? 0 : lgClamp((min(w, h) - 44) / 116), s = small ? 0 : lgClamp((long - 44) / 116)
        return (1 + (16 - 12 * t) / max(long, 1), small ? 2000 : 6000 + 18000 * t,
                .init(response: 0.262 + 0.052 * s, damping: 0.625),
                .init(response: 0.4 - 0.04 * s, damping: 0.375 + 0.225 * s))
    }

    private func centre(_ i: Int) -> Double { slots.indices.contains(i) ? slots[i].x : w / 2 }

    private func tabAt(_ px: Double) -> Int? {
        func inside(_ s: Slot) -> Bool { px >= s.x - s.w / 2 && px < s.x + s.w / 2 }
        if slots.indices.contains(index), inside(slots[index]) { return index }
        return slots.firstIndex(where: inside)
    }

    private func nearest(_ px: Double) -> Int {
        slots.indices.min { abs(slots[$0].x - px) < abs(slots[$1].x - px) } ?? 0
    }

    private mutating func travel(_ i: Int, _ target: Double, _ by: LGTabBar.Period) {
        goal = target
        if slots.indices.contains(i) { goalW = slots[i].w }
        how = by
    }

    private mutating func pull(to p: CGPoint) {
        guard let from = hold?.from else { return }
        let weight = weight
        // Within the bar only a quarter of the way counts; past its edge, all of it.
        func along(_ now: Double, _ start: Double, _ length: Double) -> Double {
            let way = now - start
            let inside = lgClamp(now, 0, length) - lgClamp(start, 0, length)
            let sign: Double = way > 0 ? 1 : way < 0 ? -1 : 0
            return sign * min(LGTabBar.pull / max(1, length), (abs(way) - 0.75 * abs(inside)) / weight.threshold)
        }
        let dx = along(p.x, from.x, w), dy = along(p.y, from.y, h)
        toGrow = weight.scale
        toX = dx * w
        toY = dy * h
        toStrain = abs(dx) - abs(dy)
    }

    mutating func layout(width: Double, slots next: [Slot]) {
        w = width
        slots = next
        if hold == nil { travel(index, centre(index), LGTabBar.settle) }
    }

    mutating func rest(_ i: Int) {
        index = i
        travel(i, centre(i), LGTabBar.settle)
        x = LGSpring(x: goal, v: 0)
        wide = LGSpring(x: goalW, v: 0)
    }

    mutating func press(_ p: CGPoint) -> Bool {
        guard let i = tabAt(p.x) else { return false }
        arriving = false
        lowering = false
        hold = Hold(index: i, from: p, over: i)
        pull(to: p)
        travel(i, centre(i), LGTabBar.settle)
        raised = true
        raisedFor = 0
        return true
    }

    mutating func move(_ p: CGPoint) {
        guard var held = hold else { return }
        let way = Double(p.x - held.from.x)
        held.over = tabAt(p.x) ?? nearest(p.x)
        hold = held
        pull(to: p)
        if way == 0 && !held.dragged { return }
        hold?.dragged = true
        let half = (slots.indices.contains(held.over) ? slots[held.over].w : goalW) / 2
        travel(held.over, lgClamp(centre(held.index) + way, half, max(half, w - half)), LGTabBar.follow)
    }

    @discardableResult
    mutating func release(choose: Bool) -> Int {
        guard let held = hold else { return index }
        hold = nil
        toGrow = 1; toX = 0; toY = 0; toStrain = 0
        if choose, slots.indices.contains(held.over) { index = held.over }
        travel(index, centre(index), LGTabBar.settle)
        arriving = abs(x.x - goal) >= LGTabBar.near
        lowering = !arriving
        return index
    }

    /// Chosen from outside: the pill slides there, and stays a pill.
    mutating func select(_ i: Int) {
        if hold != nil || i == index { return }
        index = i
        travel(i, centre(i), LGTabBar.settle)
    }

    mutating func step(_ dt: Double) -> Frame {
        let a = LGTabBar.step(&x, goal, how, dt)
        let b = LGTabBar.step(&wide, goalW, LGTabBar.size, dt)
        if arriving && abs(x.x - goal) < LGTabBar.near {
            arriving = false
            lowering = true
        }
        raisedFor += dt
        if lowering && raisedFor >= LGTabBar.hang { raised = false; lowering = false }
        let c = LGTabBar.step(&lift, raised ? 1 : 0, LGTabBar.rise, dt, unit: LGTabBar.lift)
        let d = LGTabBar.step(&clear, raised ? 1 : 0, raised ? LGTabBar.rise : LGTabBar.fade, dt, unit: 2)
        let by = hold != nil ? weight.hold : weight.release
        let e = LGTabBar.step(&grow, toGrow, by, dt, unit: w)
        let f = LGTabBar.step(&pullX, toX, by, dt)
        let g = LGTabBar.step(&pullY, toY, by, dt)
        let k = LGTabBar.step(&strain, toStrain, by, dt, unit: w)
        let sx = max(0.01, grow.x + strain.x), sy = max(0.01, grow.x - strain.x)
        if raised || c || d || bending {
            let up = raised ? LGTabBar.lift : 0
            bending = flex.step(dt, x: w / 2 + pullX.x * sx + (x.x - w / 2) * sx, w: goalW + up, h: h - 2 * LGTabBar.pillOver + up)
        } else {
            flex.reset()
        }
        return Frame(barX: pullX.x * sx, barY: pullY.x * sy, barSX: sx, barSY: sy,
                     x: x.x + flex.drift.x * flex.width.x, w: (wide.x + LGTabBar.lift * lift.x) * flex.width.x,
                     grow: LGTabBar.lift * lift.x, sy: flex.height.x,
                     up: lgClamp(clear.x), size: lift.x,
                     moving: a || b || c || d || e || f || g || k || bending || arriving || lowering || hold != nil)
    }
}

// MARK: - Lens (`tabFace` in engine.ts)

enum LGTabLensShader {
    /// Joined to the kit's shaders when they are compiled. Of `LGEngineUniforms` it reads `corners`
    /// as uTab (lift, size, zoom, dark) and `fieldCorners` as uFaceLight (shine, sheen, hairline,
    /// hairlineCap); one design unit is one point.
    static let source = """

struct LGTabCtx {
    float2 size; float2 center; float2 half_; float unit; float px;
    float4 tab; float4 light; float3 surface;
};
static float tabProfile(float within, float band) {
    float t = clamp(within / max(band, 1e-4), 0.0, 1.0);
    return 1.0 - sqrt(t * (2.0 - t));
}
static float faceCover(float d, float px) { return 1.0 - smoothstep(-0.8 * px, 0.8 * px, d); }
static float faceLine(float d, float width, float px) {
    float line = 7.0 * (faceCover(d - width * 0.173, px) + faceCover(d - width * 0.827, px)) + 16.0 * faceCover(d - width * 0.5, px);
    return max(line / 30.0 - faceCover(d, px), 0.0);
}
static float faceEdge(float x) {
    float a = abs(x) * 0.70710678;
    float t = 1.0 + a * (0.278393 + a * (0.230389 + a * (0.000972 + a * 0.078108)));
    float t2 = t * t;
    return 0.5 * (1.0 + sign(x) * (1.0 - 1.0 / (t2 * t2)));
}
static float3 faceFinish(float3 seen, float2 n, float d, float px, float2 light) {
    if (d <= -18.0) return seen;
    float depth = max(-d, 0.0);
    float facing = -n.y;
    float flank = 1.0 - abs(facing);
    float bump = depth < 7.0 ? smoothstep(0.0, 7.0, depth) : 1.0 - smoothstep(7.0, 18.0, depth);
    seen *= 1.0 - 0.019 * (max(facing, 0.0) * bump + flank * (1.0 - smoothstep(5.0, 17.0, depth)));
    float shine = abs(facing * facing * facing);
    seen += (1.0 - seen) * light.y * shine * max(1.0 - depth / 6.0, 0.0);
    return min(seen + light.x * shine * faceLine(-d, 1.02, px) / max(faceCover(d, px), 1e-4), float3(1.0));
}
static float faceHairline(float3 page, float2 n, float d, float px, float2 dark) {
    return faceLine(d, 0.85, px) * min(dark.x * mix(dark.y, 1.0, 1.0 - abs(n.y)) / max(dot(page, float3(0.2126, 0.7152, 0.0722)), 0.35), 0.9);
}
static float3 tabField(float2 p, float2 h) {
    float r = min(h.x, h.y);
    float2 v = p - clamp(p, r - h, h - r);
    float l = length(v);
    return float3(l > 1e-4 ? v / l : float2(0.0, -1.0), l - r);
}
static float2 tabUv(float2 p, thread const LGTabCtx& c) {
    return clamp((c.center + p) * c.unit / c.size, float2(0.0005), float2(0.9995));
}
static float3 tabBack(float2 p, thread const LGTabCtx& c, texture2d<float> back, sampler s) {
    float4 t = back.sample(s, tabUv(p, c), level(0.0));
    return t.rgb + (1.0 - t.a) * c.surface;
}
static float3 tabSeen(float2 p, float2 h, thread const LGTabCtx& c, texture2d<float> back, texture2d<float> front, sampler s) {
    float3 f = tabField(p, h);
    if (f.z >= 0.0) return tabBack(p, c, back, s);
    float within = -f.z;
    float size = 2.0 * min(h.x, h.y);
    float inner = min(60.0, 0.15 * size) * c.tab.x * tabProfile(within, min(0.1 * size, 20.0) * c.tab.x);
    float below = 9.0 * c.tab.y * tabProfile(within + inner, 36.0);
    float3 ground = tabBack(p + f.xy * (below * c.tab.x - inner), c, back, s);
    float material = 0.2 * size * c.tab.x * tabProfile(within, 0.16 * size);
    float content = 17.5 * c.tab.x * tabProfile(within + material, 11.2);
    float4 label = front.sample(s, tabUv((p - f.xy * (material + content)) / max(c.tab.z, 1e-3), c), level(0.0));
    label.rgb = min(label.rgb + label.a * c.tab.w * 0.62 * max(ground - 0.06, 0.0), float3(label.a));
    return label.rgb + ground * (1.0 - label.a);
}
static float3 tabLens(float2 p, thread const LGTabCtx& c, texture2d<float> back, texture2d<float> front, sampler s) {
    float2 h = c.half_;
    float3 f = tabField(p, h);
    float2 n = f.xy;
    float depth = max(-f.z, 0.0);
    float3 seen = tabSeen(p, h, c, back, front, s);
    if (depth < 14.0) {
        float2 way = float2x2(float2(-0.258819, 0.965926), float2(0.965926, 0.258819)) * n * (2.0 * min(h.x, h.y) * c.tab.x / 57.0);
        float3 w1 = tabSeen(p + way, h, c, back, front, s);
        float3 c1 = tabSeen(p - way, h, c, back, front, s);
        float3 w2 = tabSeen(p + 2.0 * way, h, c, back, front, s);
        float3 c2 = tabSeen(p - 2.0 * way, h, c, back, front, s);
        float3 w3 = tabSeen(p + 3.0 * way, h, c, back, front, s);
        float3 c3 = tabSeen(p - 3.0 * way, h, c, back, front, s);
        float3 parted = float3(
            (w1.r + 2.0 * w2.r + 3.0 * w3.r) / 6.0,
            (3.0 * seen.g + 2.0 * (w1.g + c1.g) + w2.g + c2.g) / 9.0,
            (c1.b + 2.0 * c2.b + 3.0 * c3.b) / 6.0);
        seen = mix(seen, parted, (1.0 - depth / 14.0) * smoothstep(0.0, c.px, depth) * c.tab.x);
    }
    return seen;
}
fragment float4 liquidGlassTabFragment(
    LGVertexOut in [[stage_in]],
    constant LGEngineUniforms& u [[buffer(0)]],
    texture2d<float> uBack [[texture(0)]],
    texture2d<float> uFront [[texture(1)]],
    sampler s [[sampler(0)]]
) {
    LGTabCtx c;
    c.size = u.size_center.xy;
    c.center = u.size_center.zw;
    c.half_ = u.half_lightDir.xy;
    c.unit = u.unit_devPx_rad_bev.x;
    c.px = u.unit_devPx_rad_bev.y;
    c.tab = u.corners;
    c.light = u.fieldCorners;
    c.surface = u.surface_edgeClear.xyz;
    float2 p = float2(in.vUv.x, 1.0 - in.vUv.y) * c.size / c.unit - c.center;
    float2 h = c.half_;
    float3 f = tabField(p, h);
    float2 n = f.xy;
    float d = f.z;
    float cover = faceCover(d, c.px);
    float dark = 0.0;
    if (cover < 1.0) {
        float sigma = mix(1.0, 3.0, c.tab.x);
        float drop = tabField(p - float2(0.0, 8.0), h).z;
        dark = 0.1 * c.tab.x * (faceEdge((drop + 4.0) / sigma) - faceEdge(drop / sigma));
        dark += min((1.45 + 0.6 * abs(n.y)) * faceHairline(tabBack(p, c, uBack, s), n, d, c.px, c.light.zw), 0.95) * c.tab.x * (1.0 - dark);
    }
    if (cover <= 0.0) return float4(0.0, 0.0, 0.0, dark);
    // The bend is measured for a bar 62 tall: on another, one of its px is this many points (uFaceCast.w).
    float k = u.bodyX_band_css_fRad.x;
    LGTabCtx b = c;
    b.center /= k;
    b.half_ /= k;
    b.unit *= k;
    b.px /= k;
    float3 seen = tabLens(p / k, b, uBack, uFront, s);
    float depth = max(-d, 0.0);
    float weight = c.tab.x * (1.0 - smoothstep(0.16, 0.4, depth / min(h.x, h.y)));
    if (weight > 0.0) {
        float3 lit = faceFinish(seen, n, d, c.px, c.light.xy);
        lit *= 1.0 - min(faceLine(-d, c.px * 0.9, c.px) / max(cover, 1e-4), 1.0) * mix(0.16, 0.07 * (1.0 - abs(n.y)), c.tab.w);
        seen = mix(seen, lit, weight);
    }
    return float4(seen * cover, cover + dark * (1.0 - cover));
}
"""
}

// MARK: - The bar

/// Two to five main sections, each one short word. A choice of view inside one
/// section is `SettingsTabs`.
struct LiquidGlassTabBar<Item: Hashable>: View {
    let items: [Item]
    let selection: Item
    let title: (Item) -> String
    var badge: (Item) -> String? = { _ in nil }
    let onSelect: (Item) -> Void
    #if DEBUG
    /// Off-screen pictures: held here, this far along the bar (0–1).
    var heldAt: Double?
    #endif

    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    @StateObject private var sim = Sim()

    @MainActor final class Sim: ObservableObject {
        /// nil: the bar is still.
        @Published var frame: LGTabBarMotion.Frame?
        var motion = LGTabBarMotion()
        var running = false
        var pressing = false
        var labels: CGImage?
        /// The bar's own light under a press: a quarter of a button's flash (`FLASH`), and the
        /// soft white light every glass takes (LIGHT).
        var flash = LGFlash()
        var light = LGSpring(x: 0, v: 0)
        var lightAt: CGPoint = .zero
        weak var surface: LiquidGlassSurfaceView?

        /// Both lights a frame on; true while either still changes.
        func stepLight(_ dt: Double) -> Bool {
            let held = motion.held
            flash.held = held
            let a = flash.step(dt: dt)
            let b = lgStepSpring(&light, target: held ? LGLight.press : 0,
                                 omega: 2 * .pi / max(held ? LGLight.rise : LGLight.fade, 0.01),
                                 zeta: held ? lgClamp(1 - LGLight.riseBounce, 0.05, 1) : 1, dt: dt)
            return a || b
        }

        /// White laid over the bar, from a centre out: its strength at even steps to `radius`.
        struct Light { var center: CGPoint; var radius: Double; var stops: [Double] }

        /// What the two lights come to on the bar's face over a page of this colour.
        func lights(surface: SIMD3<Float>, dark: Bool) -> [Light] {
            var out: [Light] = []
            let glow = flash.uniform(unit: 1)
            if glow.w > 0 {
                let L = max(LGFrostedCardSurface.luma(surface: surface, dark: dark), 1e-4)
                out.append(Light(center: CGPoint(x: motion.w / 2 + Double(glow.x), y: LGTabBar.height / 2 + Double(glow.y)),
                                 radius: Double(glow.z) * 2.5,
                                 stops: (0...16).map { i in
                                     let g = Double(glow.w) * exp(-pow(Double(i) / 16 * 2.5, 2))
                                     return lgClamp((pow(L, 1 / (1 + g)) - L) / max(1 - L, 1e-3))
                                 }))
            }
            let shine = lgClamp(light.x) * (dark ? LGLight.strengthDark : LGLight.strength)
            if shine > 0 {
                out.append(Light(center: lightAt, radius: lgClamp(LGLight.size * motion.w, LGLight.sizeMin, LGLight.sizeMax),
                                 stops: [shine, 0]))
            }
            return out
        }

        func run() {
            running = true
            surface?.wake()
        }

        func stop() {
            running = false
            frame = nil
            flash = LGFlash()
            light = LGSpring(x: 0, v: 0)
        }
    }

    private var chosen: Int { items.firstIndex(of: selection) ?? 0 }
    private var ideal: Double { Double(items.count) * LGTabBar.tabWidth + 2 * LGTabBar.rowIn }

    var body: some View {
        GeometryReader { geo in
            bar(width: Double(geo.size.width))
                .onAppear { measure(Double(geo.size.width)) }
                .onChange(of: geo.size.width) { _, w in measure(Double(w)) }
        }
        .frame(maxWidth: ideal)
        .frame(height: LGTabBar.height)
        .contentShape(Capsule())
        .gesture(press)
        // The arrows go to the tab beside, round past the ends (UI SDK's Tabs upstream).
        // Taken only by keyboard navigation: a click leaves the focus where it is.
        .focusable(items.count > 1, interactions: .activate)
        .contentShape(.focusEffect, Capsule())
        .onMoveCommand { way in
            guard !items.isEmpty, way == .left || way == .right else { return }
            let i = (chosen + (way == .right ? 1 : items.count - 1)) % items.count
            if items[i] != selection { onSelect(items[i]) }
        }
        .onChange(of: selection) { _, _ in slide() }
        .accessibilityElement(children: .contain)
        #if DEBUG
        .onAppear {
            guard let heldAt else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                sim.motion.rest(chosen)
                takeLabels()
                let at = CGPoint(x: slots(sim.motion.w)[chosen].x, y: LGTabBar.height / 2)
                guard sim.motion.press(at) else { return }
                lightUp(at: at)
                sim.motion.move(CGPoint(x: sim.motion.w * heldAt, y: LGTabBar.height / 2))
                sim.run()
            }
        }
        #endif
    }

    private func slots(_ width: Double) -> [LGTabBarMotion.Slot] {
        let column = (width - 2 * LGTabBar.rowIn) / Double(max(items.count, 1))
        return items.indices.map {
            .init(x: LGTabBar.rowIn + column * (Double($0) + 0.5), w: column + 2 * LGTabBar.pillOver)
        }
    }

    private func measure(_ width: Double) {
        guard width > 1 else { return }
        sim.motion.layout(width: width, slots: slots(width))
        if !sim.running { sim.motion.rest(chosen) }
    }

    private func bar(width: Double) -> some View {
        let f = sim.frame
        let all = slots(width)
        let rest = all.indices.contains(chosen) ? all[chosen] : .init(x: 0, w: 0)
        let pillH = (LGTabBar.height - 2 * LGTabBar.pillOver + (f?.grow ?? 0)) * (f?.sy ?? 1)
        let up = f?.up ?? 0
        return ZStack(alignment: .topLeading) {
            LGFrostedCardSurface(cornerRadius: LGTabBar.height / 2, floating: true)
                .frame(width: max(width, 0), height: LGTabBar.height)
            if f != nil { pressLight(width: width) }
            Capsule()
                .fill(.black.opacity(scheme == .dark ? 0.34 : 0.075))
                .frame(width: max(f?.w ?? rest.w, 0), height: max(pillH, 0))
                .position(x: f?.x ?? rest.x, y: LGTabBar.height / 2)
                .opacity(1 - up)
            row(width: width, lensed: false)
            LiquidGlassCanvasHost(mode: .tabLens, configure: configure)
                .frame(width: width + 2 * LGTabBar.padX, height: LGTabBar.height + LGTabBar.padTop + LGTabBar.padBottom)
                .offset(x: -LGTabBar.padX, y: -LGTabBar.padTop)
                .opacity(min(1, up / LGTabBar.covers))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: LGTabBar.height, alignment: .topLeading)
        .scaleEffect(x: f?.barSX ?? 1, y: f?.barSY ?? 1)
        .offset(x: f?.barX ?? 0, y: f?.barY ?? 0)
    }

    /// The bar's glass under a press: GLOW, which lifts its brightness L to L^(1 / (1 + glow))
    /// (as the white that takes the bar's grey there), and LIGHT laid over it.
    private func pressLight(width: Double) -> some View {
        let dark = scheme == .dark
        let lights = sim.lights(surface: LGGlassTokens.forDark(dark).surface, dark: dark)
        return Canvas { ctx, size in
            ctx.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2))
            for light in lights {
                let stops = light.stops.enumerated().map {
                    Gradient.Stop(color: .white.opacity($0.element), location: Double($0.offset) / Double(light.stops.count - 1))
                }
                ctx.fill(Path(CGRect(origin: .zero, size: size)),
                         with: .radialGradient(Gradient(stops: stops), center: light.center, startRadius: 0, endRadius: light.radius))
            }
        }
        .frame(width: max(width, 0), height: LGTabBar.height)
        .allowsHitTesting(false)
    }

    /// `lensed`: every tab in the chosen one's colour, as the lens shows them.
    private func row(width: Double, lensed: Bool) -> some View {
        // Under the lens, the tabs around it read as unchosen.
        let covered = (sim.frame?.up ?? 0) >= LGTabBar.covers
        return HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                let on = lensed || (item == selection && !covered)
                HStack(spacing: 5) {
                    Text(title(item))
                        .font(.sf(Tokens.TypeSize.meta, weight: .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let badge = badge(item) {
                        Text(badge)
                            .font(.sf(10, weight: .regular).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 14, minHeight: 14)
                            .background(Color.red, in: Capsule())
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(on ? Tokens.accent : Tokens.text1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title(item))
                .accessibilityValue(badge(item) ?? "")
                .accessibilityAddTraits(item == selection ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { onSelect(item) }
            }
        }
        .padding(.horizontal, LGTabBar.rowIn)
        .frame(width: width, height: LGTabBar.height)
    }

    // MARK: Press, drag, release

    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || sim.surface == nil }

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !sim.pressing {
                    NotchPanel.exemptNextDoubleClick()
                    sim.pressing = true
                    guard !still else { return }
                    if !sim.running { sim.motion.rest(chosen) }
                    takeLabels()
                    guard sim.motion.press(value.startLocation) else { return }
                    lightUp(at: value.startLocation)
                }
                guard sim.motion.held else { return }
                if value.translation != .zero { sim.motion.move(value.location) }
                sim.run()
            }
            .onEnded { value in
                sim.pressing = false
                if sim.motion.held {
                    let i = sim.motion.release(choose: true)
                    sim.run()
                    if items.indices.contains(i), items[i] != selection { onSelect(items[i]) }
                } else if let i = slots(sim.motion.w).firstIndex(where: { abs($0.x - value.location.x) <= $0.w / 2 }),
                          items[i] != selection {
                    onSelect(items[i])
                }
            }
    }

    /// `FLASH` in glass-tab-bar.tsx: a press lights the bar as it lights a button, only less.
    private func lightUp(at p: CGPoint) {
        let w = sim.motion.w, h = LGTabBar.height
        sim.lightAt = p
        sim.flash.fire(x: Double(p.x) - w / 2, y: Double(p.y) - h / 2, w: w, h: h, share: 0.25)
    }

    private func slide() {
        guard !sim.motion.held, sim.motion.index != chosen else { return }
        if still {
            sim.motion.rest(chosen)
            sim.stop()
        } else {
            takeLabels()
            sim.motion.select(chosen)
            sim.run()
        }
    }

    // MARK: Lens

    private func takeLabels() {
        let renderer = ImageRenderer(content: row(width: sim.motion.w, lensed: true)
            .environment(\.colorScheme, scheme))
        renderer.scale = max(displayScale, 1)
        sim.labels = renderer.cgImage
    }

    private func configure(_ view: LiquidGlassSurfaceView) {
        sim.surface = view
        view.cursorLightEnabled = false
        view.onStep = { [weak sim] dt, reduced in
            guard let sim, sim.running else { return false }
            if reduced {
                sim.motion.release(choose: false)
                sim.motion.rest(sim.motion.index)
                sim.stop()
                return false
            }
            let f = sim.motion.step(dt)
            let lit = sim.stepLight(dt)
            if f.moving || lit { sim.frame = f } else { sim.stop() }
            return f.moving || lit
        }
        view.onDrawEngine = { [weak sim] bg, fg, tokens, isDark, size in
            guard let sim, let f = sim.frame, f.up >= 0.002 else { return nil }
            let w = sim.motion.w, h = LGTabBar.height
            let lensH = (h - 2 * LGTabBar.pillOver + f.grow) * f.sy
            // The page's colour, the bar's glass on it, and the pill while it fades.
            bg.setFillColor(CGColor(srgbRed: CGFloat(tokens.surface.x), green: CGFloat(tokens.surface.y), blue: CGFloat(tokens.surface.z), alpha: 1))
            bg.fill(CGRect(origin: .zero, size: size))
            let bar = CGRect(x: LGTabBar.padX, y: LGTabBar.padTop, width: w, height: h)
            LGFrostedCardSurface.paintBar(bg, rect: bar, surface: tokens.surface, dark: isDark)
            // The lens sees the bar as it is lit.
            bg.saveGState()
            lgDrawRoundRect(bg, x: bar.minX, y: bar.minY, w: bar.width, h: bar.height, r: bar.height / 2)
            bg.clip()
            for light in sim.lights(surface: tokens.surface, dark: isDark) {
                let colors = light.stops.map { CGColor(gray: 1, alpha: $0) } as CFArray
                let at = light.stops.indices.map { CGFloat($0) / CGFloat(light.stops.count - 1) }
                guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: at) else { continue }
                let c = CGPoint(x: bar.minX + light.center.x, y: bar.minY + light.center.y)
                bg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: light.radius, options: [])
            }
            bg.restoreGState()
            if f.up < 1 {
                lgDrawRoundRect(bg, x: bar.minX + f.x - f.w / 2, y: bar.midY - lensH / 2, w: f.w, h: lensH, r: min(f.w, lensH) / 2)
                bg.setFillColor(NSColor(white: 0, alpha: (isDark ? 0.34 : 0.075) * (1 - f.up)).cgColor)
                bg.fillPath()
            }
            if let labels = sim.labels {
                // The context counts down from the top; a picture is drawn the other way up.
                fg.saveGState()
                fg.translateBy(x: bar.minX, y: bar.maxY)
                fg.scaleBy(x: 1, y: -1)
                fg.draw(labels, in: CGRect(x: 0, y: 0, width: w, height: h))
                fg.restoreGState()
            }
            var u = LGEngineUniforms()
            u.size_center = SIMD4(0, 0, Float(LGTabBar.padX + f.x), Float(LGTabBar.padTop + h / 2))
            u.half_lightDir = SIMD4(Float(max(f.w / 2, 0.5)), Float(max(lensH / 2, 0.5)), 0, -1)
            u.unit_devPx_rad_bev = SIMD4(1, 1, 1, 1)
            u.bodyX_band_css_fRad = SIMD4(Float(LGTabBar.scale), 0, 1, 1)
            u.corners = SIMD4(Float(max(f.up, 1e-4)), Float(f.size), Float(1 + LGTabBar.magnify * f.size), isDark ? 1 : 0)
            u.fieldCorners = LGFrostedCardSurface.light(dark: isDark)
            u.surface_edgeClear = SIMD4(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
            return u
        }
    }
}
