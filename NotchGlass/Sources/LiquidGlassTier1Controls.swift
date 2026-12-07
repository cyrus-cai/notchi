import AppKit
import CoreGraphics
import SwiftUI

// ============================================================================
// Liquid Glass UI — Tier 1 Components (Verbatim 1:1 Swift + Metal Port)
//
// 1. LiquidGlassSwitch         <- controls/Switch.tsx
// 2. LiquidGlassRangeSlider    <- controls/RangeSlider.tsx
// 3. LiquidGlassCheckbox       <- controls/Checkbox.tsx
// 4. LiquidGlassTabs           <- glass-tabs.tsx + glass-lens.tsx
// 5. LiquidGlassSlideToConfirm <- glass-slide-to-confirm.tsx
// 6. LiquidGlassActionButton   <- glass-action-button.tsx
// 7. LiquidGlassInput          <- glass-input.tsx
// 8. LiquidGlassSearch         <- glass-search.tsx
// ============================================================================

// MARK: - Shared NSViewRepresentable Host

private struct LiquidGlassCanvasHost: NSViewRepresentable {
    let mode: LiquidGlassSurfaceView.Mode
    let configure: (LiquidGlassSurfaceView) -> Void

    func makeNSView(context: Context) -> LiquidGlassSurfaceView {
        let view = LiquidGlassSurfaceView(mode: mode)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: LiquidGlassSurfaceView, context: Context) {
        configure(nsView)
        nsView.invalidate()
    }
}

// MARK: - 1. Switch (controls/Switch.tsx)

struct LiquidGlassSwitch: View {
    enum Size {
        case mini, sm, md, lg
        var trackHeight: Double {
            switch self {
            case .mini: return 16
            case .sm: return 22
            case .md: return 28
            case .lg: return 36
            }
        }
    }

    @Binding var isOn: Bool
    var size: Size = .sm
    var color: NSColor? = nil
    var lensScale: Double = 1.55
    var refraction: Double = 26
    var knobBounce: Double = 0.3

    // Verbatim constants from controls/Switch.tsx
    private static let trackW: Double = 137
    private static let trackH: Double = 60
    private static let knobW: Double = 81
    private static let knobH: Double = 51
    private static let pad: Double = (trackH - knobH) / 2
    private static let marginX: Double = 60
    private static let marginTop: Double = 50
    private static let marginBottom: Double = 130
    private static let flickSpeed: Double = 0.11 // px per ms
    private static let flickWindowMs: Double = 80

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var sim = SwitchSim()

    final class SwitchSim: ObservableObject {
        var pos = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var pressed = false
        var dragPos: Double? = nil
        var targetOn = false
        var initialized = false

        var startX: Double = 0
        var startPos: Double = 0
        var moved = false
        var dragging = false
        var trail: [(x: Double, tMs: Double)] = []
        weak var surface: LiquidGlassSurfaceView?
    }

    private var unit: Double { size.trackHeight / Self.trackH }
    private var w: Double { Self.trackW * unit }
    private var h: Double { Self.trackH * unit }
    private var travel: Double { Self.trackW - Self.knobW - Self.pad * 2 }
    private var canvasW: Double { (Self.trackW + Self.marginX * 2) * unit }
    private var canvasH: Double { (Self.trackH + Self.marginTop + Self.marginBottom) * unit }

    var body: some View {
        Color.clear
            .frame(width: w, height: h)
            .overlay(alignment: .topLeading) {
                LiquidGlassCanvasHost(mode: .control) { view in
                    sim.surface = view
                    if !sim.initialized {
                        sim.initialized = true
                        sim.pos = LGSpring(x: isOn ? 1 : 0, v: 0)
                    }
                    sim.targetOn = isOn
                    let u = unit
                    let travelUnits = travel
                    let wPt = w
                    let hPt = h
                    let accentOverride = color
                    let lScale = lensScale
                    let refr = refraction
                    let kBounce = knobBounce

                    view.cursorLightEnabled = true
                    view.onStep = { [weak sim] dt, reduced in
                        guard let s = sim else { return false }
                        let target = s.dragPos ?? (s.targetOn ? 1.0 : 0.0)
                        if reduced {
                            s.pos = LGSpring(x: target, v: 0)
                            s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                            return false
                        }
                        let travelling = s.dragPos == nil && abs(s.pos.x - target) > 0.08
                        let a = s.dragPos != nil
                            ? lgStepSpring(&s.pos, target: target, omega: 40, zeta: 1, dt: dt)
                            : lgStepSpring(&s.pos, target: target, omega: 15, zeta: 1 - kBounce, dt: dt)
                        let b = lgStepSpring(&s.press, target: (s.pressed || travelling) ? 1 : 0, spec: LGSprings.press, dt: dt)
                        return a || b
                    }
                    view.onDrawControl = { [weak sim] bg, _, tokens, _, _ in
                        guard let s = sim else { return (LGLensState(), u) }
                        lgDrawTrack(
                            bg,
                            x: CGFloat(Self.marginX * u),
                            y: CGFloat((Self.marginTop + Self.trackH / 2) * u),
                            length: CGFloat(wPt),
                            height: CGFloat(hPt),
                            fillEnd: CGFloat((Self.marginX + Self.trackW) * u),
                            track: tokens.track,
                            accent: accentOverride ?? tokens.accent,
                            fillOpacity: CGFloat(lgSaturate(s.pos.x))
                        )
                        let k = (Self.knobH * lScale) / 120.0
                        var o = LGSliderOptics.default.scaled(by: k)
                        o.refraction = refr
                        o.cornerRadius = 999
                        var lens = lgPressedLens(
                            press: s.press.x,
                            restW: Self.knobW, restH: Self.knobH,
                            lensW: Self.knobW * lScale, lensH: Self.knobH * lScale,
                            frostAtRest: 1,
                            optics: o
                        )
                        lens.x = Self.marginX + Self.pad + Self.knobW / 2 + s.pos.x * travelUnits
                        lens.y = Self.marginTop + Self.trackH / 2
                        lens.stretchX = 1
                        lens.stretchY = 1
                        lens.shiftX = 0
                        lens.frostCenter = lgHexRGB(0xffffff)
                        lens.frostEdge = lgHexRGB(0xe9ebef)
                        return (lens, u)
                    }
                }
                .frame(width: canvasW, height: canvasH)
                .offset(x: -Self.marginX * unit, y: -Self.marginTop * unit)
                .allowsHitTesting(false)
            }
            .contentShape(Capsule(style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        let nowMs = CACurrentMediaTime() * 1000.0
                        let lx = Double(value.location.x)
                        if !sim.dragging {
                            NotchPanel.exemptNextDoubleClick()
                            sim.dragging = true
                            sim.pressed = true
                            sim.startX = lx
                            sim.startPos = isOn ? 1 : 0
                            sim.moved = false
                            sim.trail = [(lx, nowMs)]
                            sim.surface?.pressOriginInView = CGPoint(
                                x: value.location.x + CGFloat(Self.marginX * unit),
                                y: value.location.y + CGFloat(Self.marginTop * unit)
                            )
                            sim.surface?.isPointerPressed = true
                            sim.surface?.wake()
                        } else {
                            sim.trail.append((lx, nowMs))
                            while sim.trail.count > 2 && nowMs - sim.trail[0].tMs > Self.flickWindowMs {
                                sim.trail.removeFirst()
                            }
                            let dx = lx - sim.startX
                            if !sim.moved && abs(dx) < 3 { return }
                            sim.moved = true
                            sim.dragPos = lgSaturate(sim.startPos + dx / (travel * unit))
                            sim.surface?.wake()
                        }
                    }
                    .onEnded { value in
                        guard sim.dragging else { return }
                        let nowMs = CACurrentMediaTime() * 1000.0
                        let lx = Double(value.location.x)
                        sim.dragging = false
                        sim.pressed = false
                        sim.surface?.isPointerPressed = false
                        let first = sim.trail.first ?? (lx, nowMs)
                        let span = nowMs - first.tMs
                        let speed = (span > 0 && span <= Self.flickWindowMs * 2) ? (lx - first.x) / span : 0
                        let next: Bool
                        if !sim.moved {
                            next = !isOn
                        } else if abs(speed) >= Self.flickSpeed {
                            next = speed > 0
                        } else {
                            next = (sim.dragPos ?? 0) > 0.5
                        }
                        sim.dragPos = nil
                        sim.targetOn = next
                        if next != isOn {
                            isOn = next
                        }
                        sim.surface?.wake()
                    }
            )
            .onChange(of: isOn) { _, newValue in
                sim.targetOn = newValue
                sim.surface?.wake()
            }
    }
}

/// Drop-in `ToggleStyle` backed by `LiquidGlassSwitch`.
struct NotchSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LiquidGlassSwitch(isOn: configuration.$isOn, size: .mini)
    }
}

// MARK: - 2. RangeSlider (controls/RangeSlider.tsx)

struct LiquidGlassRangeSlider: View {
    enum Size {
        case sm, md, lg, xl
        var trackHeight: Double {
            switch self {
            case .sm: return 8
            case .md: return 12
            case .lg: return 18
            case .xl: return 26
            }
        }
    }

    @Binding var value: Double
    var range: ClosedRange<Double> = 0...100
    var step: Double = 1
    var size: Size = .sm
    var color: NSColor? = nil
    var restFrost: Double = 1
    var refraction: Double = 37
    var dispersion: Double = 0.12
    var rimIntensity: Double = 0.55
    var magnification: Double = 0
    var motionStretch: Double = 3
    var motionSmoothing: Double = 30
    var pressSpeed: Double = LGSprings.press.omega
    var pressBounce: Double = 1 - LGSprings.press.zeta

    // Verbatim constants from controls/RangeSlider.tsx
    private static let track: Double = 32
    private static let lensW: Double = 245
    private static let lensH: Double = 120
    private static let restW: Double = 132
    private static let restH: Double = 68
    private static let pressLead: Double = 22
    private static let marginX: Double = 80
    private static let marginTop: Double = 80
    private static let marginBottom: Double = 220

    @StateObject private var sim = SliderSim()

    final class SliderSim: ObservableObject {
        var value = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var stretch: Double = 0
        var pressed = false
        var targetFraction: Double = 0
        var initialized = false

        var dragging = false
        var startX: Double = 0
        var startFraction: Double = 0
        var areaW: Double = 120
        weak var surface: LiquidGlassSurfaceView?
    }

    private var unit: Double { size.trackHeight / Self.track }
    private var areaH: Double { Self.restH * unit + 8 }
    private var fraction: Double {
        let span = range.upperBound - range.lowerBound
        return span > 0 ? lgSaturate((value - range.lowerBound) / span) : 0
    }

    private func glassCenter(s: SliderSim, length: Double) -> (lens: LGLensState, x: Double) {
        var o = LGSliderOptics.default
        o.refraction = refraction
        o.dispersion = dispersion
        o.rimIntensity = rimIntensity
        o.magnification = magnification
        let lens = lgPressedLens(
            press: s.press.x,
            restW: Self.restW, restH: Self.restH,
            lensW: Self.lensW, lensH: Self.lensH,
            frostAtRest: restFrost,
            optics: o
        )
        let pc = lgSaturate(s.press.x)
        let inset = lens.hx * (1 - 0.44 * pc)
        let x = min(length - inset, max(inset, s.value.x * length - Self.pressLead * pc))
        return (lens, x)
    }

    private func setFraction(_ f: Double) {
        let raw = range.lowerBound + lgSaturate(f) * (range.upperBound - range.lowerBound)
        let snapped = step > 0 ? (round(raw / step) * step) : raw
        let clamped = min(range.upperBound, max(range.lowerBound, snapped))
        if clamped != value {
            value = clamped
        }
    }

    var body: some View {
        GeometryReader { geo in
            let areaW = max(Double(geo.size.width), 20)
            let u = unit
            let length = max(areaW / u, 1)
            let canvasW = areaW + Self.marginX * 2 * u
            let canvasH = (Self.marginTop + Self.marginBottom) * u

            Color.clear
                .frame(width: areaW, height: areaH)
                .overlay(alignment: .topLeading) {
                    LiquidGlassCanvasHost(mode: .control) { view in
                        sim.surface = view
                        sim.areaW = areaW
                        if !sim.initialized {
                            sim.initialized = true
                            sim.value = LGSpring(x: fraction, v: 0)
                        }
                        sim.targetFraction = fraction
                        let mStretch = motionStretch
                        let mSmooth = motionSmoothing
                        let pSpeed = pressSpeed
                        let pBounce = pressBounce
                        let accentOverride = color

                        view.cursorLightEnabled = true
                        view.onStep = { [weak sim] dt, reduced in
                            guard let s = sim else { return false }
                            let pressTarget = s.pressed ? 1.0 : 0.0
                            let len = max(s.areaW / u, 1)
                            if reduced {
                                s.value = LGSpring(x: s.targetFraction, v: 0)
                                s.press = LGSpring(x: pressTarget, v: 0)
                                s.stretch = 0
                                return false
                            }
                            let moving = lgStepSpring(&s.value, target: s.targetFraction, omega: max(mSmooth, 0.01), zeta: 1, dt: dt)
                            let speed = s.value.v * len
                            let stretch = max(-0.04, min(0.04, speed * 3e-5 * mStretch))
                            s.stretch += (stretch - s.stretch) * min(1, dt * 18)
                            let zeta = min(1, max(0.05, 1 - pBounce))
                            let pressing = lgStepSpring(&s.press, target: pressTarget, omega: max(pSpeed, 0.01), zeta: zeta, dt: dt)
                            return moving || pressing || abs(s.stretch) > 1e-4
                        }
                        view.onDrawControl = { [weak sim] bg, _, tokens, _, _ in
                            guard let s = sim else { return (LGLensState(), u) }
                            let len = max(s.areaW / u, 1)
                            lgDrawTrack(
                                bg,
                                x: CGFloat(Self.marginX * u),
                                y: CGFloat(Self.marginTop * u),
                                length: CGFloat(s.areaW),
                                height: CGFloat(Self.track * u),
                                fillEnd: CGFloat((Self.marginX + s.value.x * len) * u),
                                track: tokens.track,
                                accent: accentOverride ?? tokens.accent
                            )
                            var (lens, gx) = glassCenter(s: s, length: len)
                            lens.x = Self.marginX + gx
                            lens.y = Self.marginTop
                            lens.stretchX = 1 + abs(s.stretch)
                            lens.stretchY = 1 - abs(s.stretch) * 0.45
                            lens.shiftX = s.stretch * -60
                            lens.frostCenter = lgHexRGB(0xffffff)
                            lens.frostEdge = lgHexRGB(0xe9ebef)
                            return (lens, u)
                        }
                    }
                    .frame(width: canvasW, height: canvasH)
                    .offset(x: -Self.marginX * u, y: areaH / 2 - Self.marginTop * u)
                    .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let lx = Double(drag.location.x)
                            if !sim.dragging {
                                NotchPanel.exemptNextDoubleClick()
                                sim.dragging = true
                                sim.pressed = true
                                let (lens, gx) = glassCenter(s: sim, length: length)
                                var start = fraction
                                if abs(lx / u - gx) > lens.hx + 8 {
                                    start = lgSaturate(lx / areaW)
                                    setFraction(start)
                                }
                                sim.startX = lx
                                sim.startFraction = start
                                sim.surface?.pressOriginInView = CGPoint(
                                    x: drag.location.x + CGFloat(Self.marginX * u),
                                    y: drag.location.y - CGFloat(areaH / 2 - Self.marginTop * u)
                                )
                                sim.surface?.isPointerPressed = true
                                sim.surface?.wake()
                            } else {
                                let dx = lx - sim.startX
                                setFraction(sim.startFraction + dx / areaW)
                                sim.surface?.wake()
                            }
                        }
                        .onEnded { _ in
                            sim.dragging = false
                            sim.pressed = false
                            sim.surface?.isPointerPressed = false
                            sim.surface?.wake()
                        }
                )
        }
        .frame(height: areaH)
        .onChange(of: value) { _, _ in
            sim.targetFraction = fraction
            sim.surface?.wake()
        }
    }
}

// MARK: - 3. Checkbox (controls/Checkbox.tsx)

struct LiquidGlassCheckbox: View {
    enum ShapeKind { case rounded, circle }

    @Binding var isOn: Bool
    var boxSize: Double = 18
    var shape: ShapeKind = .rounded
    var color: NSColor? = nil
    var swell: Double = 1.18

    // Verbatim constants from controls/Checkbox.tsx
    private static let boxUnits: Double = 100
    private static let marginX: Double = 40
    private static let marginTop: Double = 40
    private static let marginBottom: Double = 120
    private static let cap: Double = 1.2
    private static let restBend: Double = 0.55

    @StateObject private var sim = CheckboxSim()

    final class CheckboxSim: ObservableObject {
        var fill = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var pressed = false
        var targetOn = false
        var initialized = false
        weak var surface: LiquidGlassSurfaceView?
    }

    private var unit: Double { boxSize / Self.boxUnits }
    private var canvasW: Double { (Self.boxUnits + Self.marginX * 2) * unit }
    private var canvasH: Double { (Self.boxUnits + Self.marginTop + Self.marginBottom) * unit }

    var body: some View {
        let radiusUnits: Double = shape == .circle ? Self.boxUnits / 2 : 30
        Color.clear
            .frame(width: boxSize, height: boxSize)
            .overlay(alignment: .topLeading) {
                LiquidGlassCanvasHost(mode: .control) { view in
                    sim.surface = view
                    if !sim.initialized {
                        sim.initialized = true
                        sim.fill = LGSpring(x: isOn ? 1 : 0, v: 0)
                    }
                    sim.targetOn = isOn
                    let u = unit
                    let b = boxSize
                    let sw = swell
                    let accentOverride = color

                    view.cursorLightEnabled = true
                    view.onStep = { [weak sim] dt, reduced in
                        guard let s = sim else { return false }
                        if reduced {
                            s.fill = LGSpring(x: s.targetOn ? 1 : 0, v: 0)
                            s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                            return false
                        }
                        let a = lgStepSpring(&s.fill, target: s.targetOn ? 1 : 0, omega: 18, zeta: 1, dt: dt)
                        let bStep = lgStepSpring(&s.press, target: s.pressed ? 1 : 0, spec: LGSprings.press, dt: dt)
                        return a || bStep
                    }
                    view.onDrawControl = { [weak sim] bg, _, tokens, _, _ in
                        guard let s = sim else { return (LGLensState(), u) }
                        let x = CGFloat(Self.marginX * u)
                        let y = CGFloat(Self.marginTop * u)
                        let r = CGFloat((radiusUnits / Self.boxUnits) * b)
                        lgDrawRoundRect(bg, x: x, y: y, w: CGFloat(b), h: CGFloat(b), r: r)
                        bg.setFillColor(tokens.well.cgColor)
                        bg.fillPath()

                        let p = lgSaturate(s.fill.x)
                        if p > 0 {
                            bg.saveGState()
                            bg.setAlpha(CGFloat(p))
                            lgDrawRoundRect(bg, x: x, y: y, w: CGFloat(b), h: CGFloat(b), r: r)
                            bg.setFillColor((accentOverride ?? tokens.accent).cgColor)
                            bg.fillPath()
                            if p > 0.02 {
                                let cx = x + CGFloat(b / 2)
                                let cy = y + CGFloat(b / 2)
                                let p0 = CGPoint(x: cx + CGFloat(-0.27 * b), y: cy + CGFloat(0.02 * b))
                                let p1 = CGPoint(x: cx + CGFloat(-0.08 * b), y: cy + CGFloat(0.20 * b))
                                let p2 = CGPoint(x: cx + CGFloat(0.29 * b), y: cy + CGFloat(-0.20 * b))
                                let l1 = hypot(p1.x - p0.x, p1.y - p0.y)
                                let l2 = hypot(p2.x - p1.x, p2.y - p1.y)
                                let total = l1 + l2
                                bg.setStrokeColor(NSColor.white.cgColor)
                                bg.setLineWidth(CGFloat(b * 0.13))
                                bg.setLineCap(.round)
                                bg.setLineJoin(.round)
                                bg.setLineDash(phase: total * CGFloat(1 - p), lengths: [total, total])
                                bg.beginPath()
                                bg.move(to: p0)
                                bg.addLine(to: p1)
                                bg.addLine(to: p2)
                                bg.strokePath()
                            }
                            bg.restoreGState()
                        }

                        var scaled = LGSliderOptics.default.scaled(by: (Self.boxUnits * Self.cap * sw) / 120.0)
                        scaled.restRefraction = scaled.refraction * Self.restBend
                        scaled.cornerRadius = radiusUnits * Self.cap * sw
                        var lens = lgPressedLens(
                            press: s.press.x,
                            restW: Self.boxUnits * Self.cap, restH: Self.boxUnits * Self.cap,
                            lensW: Self.boxUnits * Self.cap * sw, lensH: Self.boxUnits * Self.cap * sw,
                            frostAtRest: 0,
                            optics: scaled
                        )
                        lens.radius = radiusUnits * (lens.hy / (Self.boxUnits / 2))
                        lens.x = Self.marginX + Self.boxUnits / 2
                        lens.y = Self.marginTop + Self.boxUnits / 2
                        lens.stretchX = 1
                        lens.stretchY = 1
                        lens.shiftX = 0
                        return (lens, u)
                    }
                }
                .frame(width: canvasW, height: canvasH)
                .offset(x: -Self.marginX * unit, y: -Self.marginTop * unit)
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !sim.pressed {
                            NotchPanel.exemptNextDoubleClick()
                            sim.pressed = true
                            sim.surface?.isPointerPressed = true
                            sim.surface?.wake()
                        }
                    }
                    .onEnded { value in
                        sim.pressed = false
                        sim.surface?.isPointerPressed = false
                        let inside = value.location.x >= -6 && value.location.x <= boxSize + 6 &&
                                     value.location.y >= -6 && value.location.y <= boxSize + 6
                        if inside {
                            isOn.toggle()
                        }
                        sim.surface?.wake()
                    }
            )
            .onChange(of: isOn) { _, newValue in
                sim.targetOn = newValue
                sim.surface?.wake()
            }
    }
}

// MARK: - 4. Tabs + GlassLens (glass-tabs.tsx + glass-lens.tsx)

struct LiquidGlassTabs<Item: Hashable>: View {
    let items: [Item]
    let selection: Item
    let title: (Item) -> String
    let badge: (Item) -> String?
    let onSelect: (Item) -> Void

    // Verbatim constants from glass-lens.tsx
    private static var optionUnits: Double { 80 }
    private static var opticsScale: Double { (optionUnits * 1.35) / 120.0 }
    private static var travelW: Double { 0.12 }
    private static var travelH: Double { 0.35 }
    private static var padX: Double { 16 }

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var sim = TabsSim()
    @State private var itemFrames: [Int: CGRect] = [:]
    @State private var rootSize: CGSize = .zero
    @State private var hovered: Item?

    final class TabsSim: ObservableObject {
        struct Box { var x, y, w, h: Double }
        var mx = LGSpring(x: 0, v: 0)
        var my = LGSpring(x: 0, v: 0)
        var mw = LGSpring(x: 0, v: 0)
        var mh = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var glow = LGSpring(x: 0, v: 0)
        var glowSpread = LGSpring(x: 0, v: 0)
        var glowHold: Double = 0

        var target: Box? = nil
        var active = false
        var pressed = false
        var wasTraveling = false
        var dragX: Double? = nil
        var downX: Double = 0
        var moved = false
        var dragging = false
        var titles: [String] = []
        var badges: [String?] = []
        var boxes: [Box] = []
        var selectedIndex: Int = 0
        var lastCanvasKey: String = ""
        @Published var glassMoving = false
        @Published var glassTraveling = false
        weak var surface: LiquidGlassSurfaceView?

        func place(_ b: Box) {
            mx = LGSpring(x: b.x, v: 0)
            my = LGSpring(x: b.y, v: 0)
            mw = LGSpring(x: b.w, v: 0)
            mh = LGSpring(x: b.h, v: 0)
        }

        func triggerBriefGlow() {
            glow.x = max(glow.x, 0.01)
            glowHold = LGGlowBrief.hold
            glowSpread = LGSpring(x: 0, v: 0)
        }
    }

    private var capsule: Capsule { Capsule(style: .continuous) }

    var body: some View {
        let tall = max(Double(rootSize.height), 24.0)
        let padTop = round(tall * 0.3 + 6)
        let padBottom = round(tall * 1.1 + 8)
        let canvasW = Double(rootSize.width) + 2 * Self.padX
        let canvasH = Double(rootSize.height) + padTop + padBottom

        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element) { idx, item in
                let active = item == selection
                let isHover = hovered == item
                let badgeText = badge(item).flatMap { $0.isEmpty ? nil : $0 }

                HStack(alignment: .center, spacing: 5) {
                    Text(title(item))
                        .font(.sf(Tokens.TypeSize.meta, weight: active ? .medium : .regular))
                        .foregroundStyle(
                            active
                                ? (sim.glassTraveling ? Tokens.text3 : Tokens.text1)
                                : (isHover ? Tokens.text1 : Tokens.text3)
                        )
                        .lineLimit(1)
                        .fixedSize()
                    if let badgeText {
                        Text(badgeText)
                            .font(.sf(Tokens.TypeSize.caption, weight: .regular).monospacedDigit())
                            .foregroundStyle(active ? Tokens.text2 : (isHover ? Tokens.text2 : Tokens.text3))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(Tokens.ink.opacity(active ? 0.12 : 0.08), in: capsule)
                    }
                }
                .padding(.leading, 11)
                .padding(.trailing, badgeText != nil ? 6 : 11)
                .frame(height: 24)
                .background {
                    if active {
                        capsule
                            .fill(colorScheme == .dark ? Color(white: 0.25) : Color.white)
                            .overlay(
                                capsule.strokeBorder(
                                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.06),
                                    lineWidth: 0.5
                                )
                            )
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.12 : 0.05), radius: 2, y: 1)
                            .opacity(sim.glassMoving ? 0 : 1)
                    }
                }
                .background(
                    GeometryReader { g in
                        Color.clear.preference(
                            key: TabFramePrefKey.self,
                            value: [idx: g.frame(in: .named("lgTabsRoot"))]
                        )
                    }
                )
                .contentShape(capsule)
                .onHover { inside in
                    if inside { hovered = item }
                    else if hovered == item { hovered = nil }
                }
            }
        }
        .padding(3)
        .background(capsule.fill(Tokens.ink.opacity(0.05)))
        .overlay(capsule.strokeBorder(Tokens.ink.opacity(0.09), lineWidth: 0.5))
        .coordinateSpace(name: "lgTabsRoot")
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { rootSize = g.size }
                    .onChange(of: g.size) { _, newSize in rootSize = newSize }
            }
        )
        .onPreferenceChange(TabFramePrefKey.self) { frames in
            itemFrames = frames
            syncBoxes(slide: false)
        }
        .overlay(alignment: .topLeading) {
            if canvasW > 2 && canvasH > 2 {
                LiquidGlassCanvasHost(mode: .engine) { view in
                    sim.surface = view
                    view.cursorLightEnabled = true
                    view.shouldRedrawCanvasTextures = { [weak sim] isDark, sizePt in
                        guard let s = sim else { return false }
                        let boxSig = s.boxes.map { "\(Int($0.x * 2)),\(Int($0.w * 2))" }.joined(separator: ";")
                        let key = "\(isDark)|\(Int(sizePt.width))x\(Int(sizePt.height))|\(s.titles.joined(separator: ","))|\(s.badges.map { $0 ?? "" }.joined(separator: ","))|\(boxSig)"
                        return key != s.lastCanvasKey
                    }
                    view.onStep = { [weak sim] dt, reduced in
                        guard let s = sim, s.active, let target = s.target else { return false }
                        if reduced {
                            s.active = false
                            s.press = LGSpring(x: 0, v: 0)
                            s.place(target)
                            DispatchQueue.main.async {
                                s.glassMoving = false
                                s.glassTraveling = false
                            }
                            return false
                        }
                        var goal = target
                        if let dx = s.dragX, !s.boxes.isEmpty {
                            let minX = s.boxes.map(\.x).min() ?? target.x
                            let maxX = s.boxes.map(\.x).max() ?? target.x
                            let near = s.boxes.min(by: { abs($0.x - dx) < abs($1.x - dx) }) ?? target
                            goal = TabsSim.Box(x: lgClamp(dx, minX, maxX), y: near.y, w: near.w, h: near.h)
                        }
                        let spring = s.dragX != nil ? LGSprings.drag : LGSprings.slide
                        let a = lgStepSpring(&s.mx, target: goal.x, spec: spring, dt: dt)
                        let b = lgStepSpring(&s.my, target: goal.y, spec: spring, dt: dt)
                        let c = lgStepSpring(&s.mw, target: goal.w, spec: spring, dt: dt)
                        let d = lgStepSpring(&s.mh, target: goal.h, spec: spring, dt: dt)

                        let traveling = s.dragX == nil && hypot(s.mx.x - goal.x, s.my.x - goal.y) > target.w * 0.06
                        if s.wasTraveling && !traveling && !s.pressed {
                            s.triggerBriefGlow()
                        }
                        s.wasTraveling = traveling

                        let open = s.pressed || traveling
                        let e = lgStepSpring(&s.press, target: open ? 1 : 0, spec: LGSprings.press, dt: dt)

                        // Brief landing glow (GLOW_BRIEF)
                        var glowMoving = false
                        if s.glowHold > 0 {
                            s.glowHold = max(0, s.glowHold - dt)
                            glowMoving = lgStepSpring(&s.glow, target: LGGlowBrief.amount, omega: LGGlowBrief.riseSpeed, zeta: 1, dt: dt) || true
                        } else if s.glow.x > 0.001 || abs(s.glow.v) > 0.001 {
                            glowMoving = lgStepSpring(&s.glow, target: 0, omega: LGGlowBrief.fadeSpeed, zeta: 1, dt: dt)
                            _ = lgStepSpring(&s.glowSpread, target: 1, omega: LGGlowBrief.spreadSpeed, zeta: 1, dt: dt)
                        } else {
                            s.glow = LGSpring(x: 0, v: 0)
                        }

                        if s.glassTraveling != open {
                            DispatchQueue.main.async { s.glassTraveling = open }
                        }

                        let moving = a || b || c || d || e || glowMoving
                        if !moving && !s.pressed {
                            s.active = false
                            s.press = LGSpring(x: 0, v: 0)
                            s.place(target)
                            DispatchQueue.main.async {
                                s.glassMoving = false
                                s.glassTraveling = false
                            }
                            return false
                        }
                        return moving
                    }
                    view.onDrawEngine = { [weak sim] bg, fg, tokens, isDark, sizePt in
                        guard let s = sim, s.active, let target = s.target else { return nil }
                        if !s.glassMoving {
                            DispatchQueue.main.async {
                                s.glassMoving = true
                                s.glassTraveling = true
                            }
                        }

                        let p = lgClamp(s.press.x, -0.12, 1.15)
                        let pc = lgClamp(s.press.x)
                        let frost = 1.0 - pc
                        let pTop = padTop
                        let unit = max(s.mh.x / Self.optionUnits, 0.05)
                        let swell = 1.0 + Self.travelH * p
                        let hx = (s.mw.x / 2.0) * (1.0 + Self.travelW * p) / unit
                        let hy = (s.mh.x / 2.0) * swell / unit
                        let bevel = lgLerp(Self.optionUnits * 0.42, 62.0 * Self.opticsScale, pc)

                        let boxSig = s.boxes.map { "\(Int($0.x * 2)),\(Int($0.w * 2))" }.joined(separator: ";")
                        let canvasKey = "\(isDark)|\(Int(sizePt.width))x\(Int(sizePt.height))|\(s.titles.joined(separator: ","))|\(s.badges.map { $0 ?? "" }.joined(separator: ","))|\(boxSig)"
                        if canvasKey != s.lastCanvasKey {
                            s.lastCanvasKey = canvasKey
                            // Paint track & option labels onto `back` (unselected) and `front` (selected)
                            // so labels half-covered by the lens split cleanly along the lens contour!
                            let trackRectW = sizePt.width - CGFloat(2 * Self.padX)
                            let trackRectH = CGFloat(tall)
                            lgDrawRoundRect(bg, x: CGFloat(Self.padX), y: CGFloat(pTop), w: trackRectW, h: trackRectH, r: trackRectH / 2)
                            bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: 0.05).cgColor)
                            bg.fillPath()

                            let unselectedColor = isDark ? NSColor(white: 1, alpha: 0.55) : NSColor(white: 0, alpha: 0.55)
                            let selectedColor = isDark ? NSColor.white : NSColor.black
                            let font = NSFont.systemFont(ofSize: Tokens.TypeSize.meta, weight: .medium)
                            let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: Tokens.TypeSize.caption, weight: .medium)

                            for (i, box) in s.boxes.enumerated() where i < s.titles.count {
                                let str = s.titles[i]
                                let badgeStr: String? = i < s.badges.count ? s.badges[i] : nil
                                for (isSel, ctx, col) in [(false, bg, unselectedColor), (true, fg, selectedColor)] {
                                    let titleAttr = NSAttributedString(string: str, attributes: [
                                        .font: font,
                                        .foregroundColor: col,
                                    ])
                                    let titleSz = titleAttr.size()
                                    let boxLeft = CGFloat(Self.padX + box.x - box.w / 2.0)
                                    let cy = CGFloat(pTop + box.y)

                                    if let badgeStr, !badgeStr.isEmpty {
                                        let badgeCol = isSel
                                            ? (isDark ? NSColor(white: 1, alpha: 0.78) : NSColor(white: 0, alpha: 0.72))
                                            : (isDark ? NSColor(white: 1, alpha: 0.48) : NSColor(white: 0, alpha: 0.48))
                                        let badgeAttr = NSAttributedString(string: badgeStr, attributes: [
                                            .font: badgeFont,
                                            .foregroundColor: badgeCol,
                                        ])
                                        let badgeSz = badgeAttr.size()
                                        let pillW = badgeSz.width + 10
                                        let pillH: CGFloat = 16
                                        let tx = boxLeft + 11
                                        let ty = cy - titleSz.height / 2
                                        let pillX = tx + titleSz.width + 5
                                        let pillY = cy - pillH / 2

                                        NSGraphicsContext.saveGraphicsState()
                                        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                                        titleAttr.draw(at: CGPoint(x: tx, y: ty))
                                        lgDrawRoundRect(ctx, x: pillX, y: pillY, w: pillW, h: pillH, r: pillH / 2)
                                        ctx.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: isSel ? 0.12 : 0.08).cgColor)
                                        ctx.fillPath()
                                        badgeAttr.draw(at: CGPoint(x: pillX + 5, y: cy - badgeSz.height / 2))
                                        NSGraphicsContext.restoreGraphicsState()
                                    } else {
                                        let tx = CGFloat(Self.padX + box.x) - titleSz.width / 2
                                        let ty = cy - titleSz.height / 2
                                        NSGraphicsContext.saveGraphicsState()
                                        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                                        titleAttr.draw(at: CGPoint(x: tx, y: ty))
                                        NSGraphicsContext.restoreGraphicsState()
                                    }
                                }
                            }
                        }

                        var u = LGEngineUniforms()
                        u.size_center = SIMD4<Float>(0, 0, Float((Self.padX + s.mx.x) / unit), Float((pTop + s.my.x) / unit))
                        u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                        let rad = Float(min(hx, hy))
                        u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, Float(bevel))
                        u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                        u.corners = SIMD4<Float>(rad, rad, rad, rad)
                        u.fieldCorners = u.corners
                        u.rim_caustic_in_top = SIMD4<Float>(Float(0.55 * pc), Float(0.08 * pc), Float(0.1 * pc), Float(0.3 * pc))
                        u.topBase_rimW_fres_lm = SIMD4<Float>(Float(0.02 * pc), 1, 0.02, 0)
                        let shOp = 0.05 * lgLerp(0.55, 1, pc) * pc
                        let shSoft = 18.0 * Self.opticsScale * lgLerp(0.6, 1, pc)
                        let shOff = 11.0 * Self.opticsScale * lgLerp(0.5, 1, pc)
                        u.sh_soft_off_flush = SIMD4<Float>(Float(shOp), Float(shSoft), Float(shOff), 0)
                        u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
                        let pillRgb: SIMD3<Float> = isDark ? SIMD3<Float>(0.24, 0.25, 0.27) : SIMD3<Float>(1, 1, 1)
                        u.color_textured = SIMD4<Float>(pillRgb.x, pillRgb.y, pillRgb.z, 1)
                        let refr = lgLerp(6, 37, pc) * Self.opticsScale * lgLerp(0.06, 1, pc)
                        u.borderW_outW_ref_mag = SIMD4<Float>(0, 0, Float(refr), Float(0.12 * pc))
                        u.disp_blurC_blurE_sh = SIMD4<Float>(Float(0.12 * pc), Float(lgLerp(0.35, 4, frost)), Float(lgLerp(2.2, 4, frost)), 0)
                        u.frost_fBlur_fMix_fE = SIMD4<Float>(Float(frost), 0, 1, 1)
                        u.sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
                        if s.glow.x > 0.001 {
                            let reach = (LGGlowBrief.reach + LGGlowBrief.spread * s.glowSpread.x) * (s.mh.x / unit)
                            u.glow = SIMD4<Float>(0, 0, Float(reach), Float(s.glow.x * 0.25))
                        }
                        return u
                    }
                }
                .frame(width: canvasW, height: canvasH)
                .offset(x: -Self.padX, y: -padTop)
                .allowsHitTesting(false)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let lx = Double(value.location.x)
                    if !sim.dragging {
                        NotchPanel.exemptNextDoubleClick()
                        sim.dragging = true
                        sim.pressed = true
                        sim.moved = false
                        sim.downX = lx
                        if let t = sim.target, !sim.active {
                            sim.place(t)
                            sim.active = true
                        }
                        sim.surface?.pressOriginInView = CGPoint(x: value.location.x + CGFloat(Self.padX), y: value.location.y + CGFloat(padTop))
                        sim.surface?.isPointerPressed = true
                        sim.surface?.wake()
                    } else if abs(lx - sim.downX) >= 4 {
                        sim.moved = true
                        sim.dragX = lx
                        sim.surface?.wake()
                    }
                }
                .onEnded { value in
                    let lx = Double(value.location.x)
                    sim.dragging = false
                    sim.pressed = false
                    sim.surface?.isPointerPressed = false
                    let pickX = sim.moved ? (sim.dragX ?? lx) : lx
                    sim.dragX = nil
                    if let bestIdx = sim.boxes.indices.min(by: { abs(sim.boxes[$0].x - pickX) < abs(sim.boxes[$1].x - pickX) }),
                       bestIdx < items.count {
                        let chosen = items[bestIdx]
                        if chosen != selection {
                            onSelect(chosen)
                        }
                    }
                    sim.surface?.wake()
                }
        )
        .onChange(of: selection) { _, _ in
            syncBoxes(slide: true)
        }
    }

    private func syncBoxes(slide: Bool) {
        var newBoxes: [TabsSim.Box] = []
        for idx in items.indices {
            if let f = itemFrames[idx], f.width > 1, f.height > 1 {
                newBoxes.append(TabsSim.Box(x: Double(f.midX), y: Double(f.midY), w: Double(f.width), h: Double(f.height)))
            }
        }
        guard newBoxes.count == items.count else { return }
        sim.boxes = newBoxes
        sim.titles = items.map(title)
        sim.badges = items.map(badge)
        guard let selIdx = items.firstIndex(of: selection) else { return }
        sim.selectedIndex = selIdx
        let next = newBoxes[selIdx]
        let old = sim.target
        sim.target = next
        if slide, let old, (abs(next.x - old.x) > 0.5 || abs(next.w - old.w) > 0.5) {
            if !sim.active {
                sim.place(old)
                sim.active = true
            }
            sim.surface?.wake()
        } else if !sim.active {
            sim.place(next)
        }
    }
}

private struct TabFramePrefKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - 5. Slide to Confirm (glass-slide-to-confirm.tsx)

struct LiquidGlassSlideToConfirm: View {
    var title: String
    var pendingLabel: String? = nil
    var successLabel: String? = nil
    var fillColor: NSColor = lgHexColor(0xE5484D)
    var height: Double = 48
    var threshold: Double = 0.9
    var onConfirm: () -> Void

    // Verbatim constants from glass-slide-to-confirm.tsx
    private static let optionUnits: Double = 80
    private static let opticsScale: Double = (optionUnits * 1.35) / 120.0
    private static let swell: Double = 0.12
    private static let stretchW: Double = 0.2
    private static let stretchH: Double = 0.12
    private static let tailSpring = LGSpringSpec(omega: 17, zeta: 0.8)
    private static let membraneSpring = LGSpringSpec(omega: 24, zeta: 0.32)
    private static let bulgeShare: Double = 0.085
    private static let bulgeReach: Double = 1.35
    private static let bulgeSpeed: Double = 0.8
    private static let flickSpeed: Double = 0.6
    private static let flickFrom: Double = 0.5
    private static let flickWindowMs: Double = 80
    private static let padX: Double = 24
    private static let padY: Double = 24

    @StateObject private var sim = SlideSim()
    @State private var confirmed = false

    final class SlideSim: ObservableObject {
        var pos = LGSpring(x: 0, v: 0)
        var tail = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var membrane = LGSpring(x: 0, v: 0)
        var checkMorph = LGSpring(x: 0, v: 0)
        var pressed = false
        var dragging = false
        var confirmed = false
        var dragPos: Double? = nil
        var startX: Double = 0
        var trail: [(x: Double, tMs: Double)] = []
        var width: Double = 240
        var shimmer: Double = 0
        weak var surface: LiquidGlassSurfaceView?
    }

    /// Draws a capsule track whose top and bottom edges bulge outward around `thumbCx`
    /// like an elastic membrane (exact Gaussian bell from `glass-slide-to-confirm.tsx`).
    private static func drawBulgedTrack(
        _ ctx: CGContext,
        x: Double, y: Double, w: Double, h: Double,
        thumbCx: Double, bulge: Double, sigma: Double
    ) {
        let r = h / 2.0
        let leftArcX = x + r
        let rightArcX = x + w - r
        let midY = y + r
        let steps = 36

        func bell(_ px: Double) -> Double {
            guard bulge > 0.01, sigma > 1 else { return 0 }
            let d = (px - thumbCx) / sigma
            // Taper smoothly to 0 near the semicircular ends so arcs join tangentially
            let endFade = lgClamp((px - leftArcX) / max(r * 0.6, 1)) * lgClamp((rightArcX - px) / max(r * 0.6, 1))
            return bulge * exp(-d * d) * endFade
        }

        ctx.beginPath()
        // Left semicircle (bottom to top)
        ctx.addArc(center: CGPoint(x: leftArcX, y: midY), radius: r, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: false)
        // Top edge with upward membrane bulge
        if rightArcX > leftArcX {
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let px = lgLerp(leftArcX, rightArcX, t)
                let py = y - bell(px)
                ctx.addLine(to: CGPoint(x: px, y: py))
            }
        }
        // Right semicircle (top to bottom)
        ctx.addArc(center: CGPoint(x: rightArcX, y: midY), radius: r, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
        // Bottom edge with downward membrane bulge
        if rightArcX > leftArcX {
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let px = lgLerp(rightArcX, leftArcX, t)
                let py = y + h + bell(px)
                ctx.addLine(to: CGPoint(x: px, y: py))
            }
        }
        ctx.closePath()
    }

    var body: some View {
        let thumbSize = height - 8
        let inset = 4.0

        GeometryReader { geo in
            let w = max(Double(geo.size.width), height * 2)
            let travel = max(w - thumbSize - inset * 2, 1)
            let canvasW = w + Self.padX * 2
            let canvasH = height + Self.padY * 2

            Color.clear
                .frame(width: w, height: height)
                .overlay(alignment: .topLeading) {
                    LiquidGlassCanvasHost(mode: .engine) { view in
                        sim.surface = view
                        sim.width = w
                        let fillCol = fillColor
                        let hPt = height
                        let tSize = thumbSize
                        let labelText = confirmed ? (successLabel ?? title) : title

                        view.cursorLightEnabled = true
                        if !confirmed { view.wake() }
                        view.onStep = { [weak sim] dt, reduced in
                            guard let s = sim else { return false }
                            let target = s.confirmed ? 1.0 : (s.dragPos ?? 0.0)
                            if reduced {
                                s.pos = LGSpring(x: target, v: 0)
                                s.tail = LGSpring(x: target, v: 0)
                                s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                                s.membrane = LGSpring(x: 0, v: 0)
                                s.checkMorph = LGSpring(x: s.confirmed ? 1 : 0, v: 0)
                                return false
                            }
                            let a = s.dragPos != nil
                                ? lgStepSpring(&s.pos, target: target, spec: LGSprings.drag, dt: dt)
                                : lgStepSpring(&s.pos, target: target, spec: LGSprings.slide, dt: dt)
                            let b = lgStepSpring(&s.tail, target: s.pos.x, spec: Self.tailSpring, dt: dt)
                            let open = s.pressed || (!s.confirmed && s.pos.x > 0.02)
                            let c = lgStepSpring(&s.press, target: open ? 1 : 0, spec: LGSprings.press, dt: dt)
                            let m = lgStepSpring(&s.membrane, target: (s.pressed && !s.confirmed) ? 1 : 0, spec: Self.membraneSpring, dt: dt)
                            let d = lgStepSpring(&s.checkMorph, target: s.confirmed ? 1 : 0, omega: 20, zeta: 1, dt: dt)
                            let shimmering = !s.confirmed
                            if shimmering {
                                s.shimmer = (s.shimmer + dt / 2.2).truncatingRemainder(dividingBy: 1.0)
                            }
                            return a || b || c || m || d || shimmering
                        }
                        view.onDrawEngine = { [weak sim] bg, fg, tokens, isDark, _ in
                            guard let s = sim else { return nil }
                            let tr = max(s.width - tSize - inset * 2, 1)
                            let p = lgClamp(s.press.x, -0.12, 1.15)
                            let pc = lgClamp(s.press.x)
                            let frost = 1.0 - pc
                            let unit = max(tSize / Self.optionUnits, 0.05)

                            let cx = Self.padX + inset + tSize / 2 + s.pos.x * tr
                            let cy = Self.padY + hPt / 2

                            // Speed & elastic membrane bulge (MEMBRANE {24, 0.32})
                            let speedNorm = lgClamp(abs(s.pos.v) * 0.18, 0, 1)
                            let bulgePx = max(0, s.membrane.x) * hPt * Self.bulgeShare
                            let bulgeSigma = (tSize / 2.0) * Self.bulgeReach * (1.0 + Self.bulgeSpeed * speedNorm)

                            // 1. Draw bulged track on `bg` so the top/bottom edges visibly deform around the thumb
                            Self.drawBulgedTrack(bg, x: Self.padX, y: Self.padY, w: s.width, h: hPt, thumbCx: cx, bulge: bulgePx, sigma: bulgeSigma)
                            bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.13 : 0.08).cgColor)
                            bg.fillPath()
                            Self.drawBulgedTrack(bg, x: Self.padX, y: Self.padY, w: s.width, h: hPt, thumbCx: cx, bulge: bulgePx, sigma: bulgeSigma)
                            bg.setStrokeColor(NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.20 : 0.12).cgColor)
                            bg.setLineWidth(0.75)
                            bg.strokePath()

                            // 2. Draw trailing fill on `bg` beneath the glass lens
                            if s.tail.x > 0.005 {
                                let fillW = inset + tSize / 2 + s.tail.x * tr + tSize / 2
                                Self.drawBulgedTrack(bg, x: Self.padX + inset, y: Self.padY + inset, w: fillW, h: tSize, thumbCx: cx, bulge: bulgePx * 0.8, sigma: bulgeSigma)
                                bg.setFillColor(fillCol.cgColor)
                                bg.fillPath()
                            }

                            // 3. Draw instruction text on `bg` with sweeping shimmer highlight
                            //    so the clear glass lens refracts & bends every shimmering letter!
                            let font = NSFont.systemFont(ofSize: Tokens.TypeSize.label, weight: .medium)
                            let attr = NSMutableAttributedString(string: labelText, attributes: [.font: font])
                            let chars = Array(labelText)
                            let totalChars = max(chars.count, 1)
                            let beam = lgLerp(-0.35, 1.35, s.shimmer)
                            var utf16Offset = 0
                            for (idx, ch) in chars.enumerated() {
                                let u = Double(idx) / Double(max(totalChars - 1, 1))
                                let dist = (u - beam) / 0.18
                                let glow = s.confirmed ? 1.0 : exp(-(dist * dist))
                                let baseA = isDark ? 0.42 : 0.44
                                let peakA = isDark ? 0.98 : 0.94
                                let alpha = s.confirmed ? 0.95 : lgLerp(baseA, peakA, glow)
                                let col = NSColor(white: isDark ? 1 : 0, alpha: alpha)
                                let len = ch.utf16.count
                                attr.addAttribute(.foregroundColor, value: col, range: NSRange(location: utf16Offset, length: len))
                                utf16Offset += len
                            }
                            let sz = attr.size()
                            let tx = CGFloat(Self.padX + (s.width + tSize * 0.35) / 2.0) - sz.width / 2
                            let ty = CGFloat(cy) - sz.height / 2
                            NSGraphicsContext.saveGraphicsState()
                            NSGraphicsContext.current = NSGraphicsContext(cgContext: bg, flipped: true)
                            attr.draw(at: CGPoint(x: tx, y: ty))
                            NSGraphicsContext.restoreGraphicsState()

                            // 4. Draw chevron -> checkmark morph on `fg` centered on the thumb
                            let k = lgSaturate(s.checkMorph.x)
                            let chev = [9.5, 5.5, 16.0, 12.0, 9.5, 18.5]
                            let chk  = [4.5, 12.75, 10.5, 18.75, 19.5, 5.25]
                            let iconScale = tSize * 0.48 / 24.0
                            let ox = cx - 12.0 * iconScale
                            let oy = cy - 12.0 * iconScale
                            let pt0 = CGPoint(x: ox + lgLerp(chev[0], chk[0], k) * iconScale, y: oy + lgLerp(chev[1], chk[1], k) * iconScale)
                            let pt1 = CGPoint(x: ox + lgLerp(chev[2], chk[2], k) * iconScale, y: oy + lgLerp(chev[3], chk[3], k) * iconScale)
                            let pt2 = CGPoint(x: ox + lgLerp(chev[4], chk[4], k) * iconScale, y: oy + lgLerp(chev[5], chk[5], k) * iconScale)
                            for (ctx, col) in [(bg, NSColor.white), (fg, s.confirmed ? NSColor.white : NSColor.black)] {
                                ctx.saveGState()
                                ctx.setStrokeColor(col.cgColor)
                                ctx.setLineWidth(2.2)
                                ctx.setLineCap(.round)
                                ctx.setLineJoin(.round)
                                ctx.beginPath()
                                ctx.move(to: pt0)
                                ctx.addLine(to: pt1)
                                ctx.addLine(to: pt2)
                                ctx.strokePath()
                                ctx.restoreGState()
                            }

                            // Velocity-driven stretch (STRETCH_W = 0.2, STRETCH_H = 0.12)
                            let swellF = 1.0 + Self.swell * p
                            let hx = (tSize / 2) * swellF * (1 + Self.stretchW * speedNorm) / unit
                            let hy = (tSize / 2) * swellF * (1 - Self.stretchH * speedNorm) / unit
                            let bevel = lgLerp(Self.optionUnits * 0.42, 62.0 * Self.opticsScale, pc)

                            var u = LGEngineUniforms()
                            u.size_center = SIMD4<Float>(0, 0, Float(cx / unit), Float(cy / unit))
                            u.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
                            let rad = Float(min(hx, hy))
                            u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, Float(bevel))
                            u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                            u.corners = SIMD4<Float>(rad, rad, rad, rad)
                            u.fieldCorners = u.corners
                            u.rim_caustic_in_top = SIMD4<Float>(Float(0.55 * pc), Float(0.08 * pc), Float(0.1 * pc), Float(0.3 * pc))
                            u.topBase_rimW_fres_lm = SIMD4<Float>(Float(0.02 * pc), 1, 0.02, 0)
                            u.sh_soft_off_flush = SIMD4<Float>(Float(0.05 * pc), Float(18 * Self.opticsScale), Float(11 * Self.opticsScale), 0)
                            u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
                            let restCol = s.confirmed ? lgColorRGB(fillCol) : SIMD3<Float>(1, 1, 1)
                            u.color_textured = SIMD4<Float>(restCol.x, restCol.y, restCol.z, 1)
                            let refr = lgLerp(6, 37, pc) * Self.opticsScale * lgLerp(0.06, 1, pc)
                            u.borderW_outW_ref_mag = SIMD4<Float>(0, 0, Float(refr), Float(0.16 * pc))
                            u.disp_blurC_blurE_sh = SIMD4<Float>(Float(0.12 * pc), Float(lgLerp(0.35, 4, frost)), Float(lgLerp(2.2, 4, frost)), 0)
                            u.frost_fBlur_fMix_fE = SIMD4<Float>(Float(frost), 0, 1, 1)
                            u.sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
                            u.extra = SIMD4<Float>(1, 0, 0, 0)
                            return u
                        }
                    }
                    .frame(width: canvasW, height: canvasH)
                    .offset(x: -Self.padX, y: -Self.padY)
                    .allowsHitTesting(false)
                }
                .contentShape(Capsule(style: .continuous))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !sim.confirmed else { return }
                            let nowMs = CACurrentMediaTime() * 1000.0
                            let lx = Double(value.location.x)
                            if !sim.dragging {
                                NotchPanel.exemptNextDoubleClick()
                                sim.dragging = true
                                sim.pressed = true
                                sim.startX = lx
                                sim.trail = [(lx, nowMs)]
                                sim.surface?.isPointerPressed = true
                                sim.surface?.wake()
                            } else {
                                sim.trail.append((lx, nowMs))
                                while sim.trail.count > 2 && nowMs - sim.trail[0].tMs > Self.flickWindowMs {
                                    sim.trail.removeFirst()
                                }
                                let f = lgSaturate((lx - sim.startX) / travel)
                                sim.dragPos = f
                                sim.surface?.wake()
                            }
                        }
                        .onEnded { value in
                            guard sim.dragging else { return }
                            let nowMs = CACurrentMediaTime() * 1000.0
                            let lx = Double(value.location.x)
                            sim.dragging = false
                            sim.pressed = false
                            sim.surface?.isPointerPressed = false
                            if !sim.confirmed {
                                let first = sim.trail.first ?? (lx, nowMs)
                                let span = nowMs - first.tMs
                                let speed = (span > 0 && span <= Self.flickWindowMs * 2) ? (lx - first.x) / span : 0
                                let f = sim.dragPos ?? 0
                                if f >= threshold || (f >= Self.flickFrom && speed >= Self.flickSpeed) {
                                    finishConfirm()
                                }
                            }
                            sim.dragPos = nil
                            sim.surface?.wake()
                        }
                )
        }
        .frame(height: height)
    }

    private func finishConfirm() {
        guard !sim.confirmed else { return }
        sim.confirmed = true
        sim.pressed = false
        sim.dragPos = nil
        confirmed = true
        Haptics.levelChange()
        sim.surface?.wake()
        LiquidGlassSweepController.shared.sweep(
            in: NSApp.keyWindow,
            from: .left,
            colors: (lgHexRGB(0xff6b6b), lgHexRGB(0xe5484d), lgHexRGB(0x9b1c24), lgHexRGB(0xffb4a2)),
            durationSeconds: 0.72
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            onConfirm()
        }
    }
}

// MARK: - 6. Action Button (glass-action-button.tsx)

struct LiquidGlassActionButton: View {
    var title: String
    var loading: Bool = false
    var systemImage: String? = nil
    var height: Double = 30
    var tintColor: NSColor = lgHexColor(0x3291FF)
    var action: () -> Void

    // Verbatim constants from glass-action-button.tsx & glass-layer.tsx
    private static let dropletGap: Double = 0.25
    private static let mergedShift: Double = 3
    private static let pad: Double = 14

    @StateObject private var sim = ActionSim()
    @State private var hovering = false

    final class ActionSim: ObservableObject {
        var drop = LGSpring(x: 1, v: 0) // 1 = apart, 0 = merged
        var hoverX = LGSpring(x: 0, v: 0)
        var hoverY = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var apart = true
        var hovered = false
        var pressed = false
        weak var surface: LiquidGlassSurfaceView?
    }

    var body: some View {
        let sidePad: Double = 13
        let apartExtra = sidePad + height * (1.0 + Self.dropletGap)
        let mergedExtra = height + 4

        Button {
            NotchPanel.exemptNextDoubleClick()
            action()
        } label: {
            HStack(spacing: 0) {
                Text(title)
                    .font(.sf(Tokens.TypeSize.meta, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .padding(.leading, sidePad)
                Spacer()
                    .frame(width: loading ? mergedExtra : apartExtra)
            }
            .frame(height: height)
            .overlay(alignment: .trailing) {
                Group {
                    if loading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else {
                        Image(icon: systemImage ?? "arrow.right")
                            .font(.sf(11, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }
                }
                .frame(width: height, height: height)
                .offset(x: loading ? -Self.mergedShift : 0)
            }
            .background {
                GeometryReader { geo in
                    let w = Double(geo.size.width)
                    let h = Double(geo.size.height)
                    LiquidGlassCanvasHost(mode: .engine) { view in
                        sim.surface = view
                        sim.apart = !loading
                        sim.hovered = hovering
                        let col = tintColor

                        view.usesCanvasTextures = false
                        view.cursorLightEnabled = true
                        view.onStep = { [weak sim] dt, reduced in
                            guard let s = sim else { return false }
                            let wantApart = s.apart && !s.pressed
                            if reduced {
                                s.drop = LGSpring(x: wantApart ? 1 : 0, v: 0)
                                s.hoverX = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                                s.hoverY = LGSpring(x: s.hovered ? 1 : 0, v: 0)
                                s.press = LGSpring(x: s.pressed ? 1 : 0, v: 0)
                                return false
                            }
                            let a = lgStepSpring(&s.drop, target: wantApart ? 1 : 0, spec: wantApart ? LGSprings.dropletOut : LGSprings.dropletIn, dt: dt)
                            let b = lgStepSpring(&s.hoverX, target: s.hovered ? 1 : 0, spec: LGSprings.hoverX, dt: dt)
                            let c = lgStepSpring(&s.hoverY, target: s.hovered ? 1 : 0, spec: LGSprings.hoverY, dt: dt)
                            let d = lgStepSpring(&s.press, target: s.pressed ? 1 : 0, spec: LGSprings.press, dt: dt)
                            return a || b || c || d
                        }
                        view.onDrawEngine = { [weak sim] _, _, tokens, _, _ in
                            guard let s = sim else { return nil }
                            let unit = max(h / 80.0, 0.05)
                            let d = lgClamp(s.drop.x, 0, 1.15)
                            let dropR = (h / 2.0) / unit
                            let bodyFullW = w / unit
                            let bodyShrink = d * (h * (1.0 + Self.dropletGap)) / unit
                            let bodyW = max(h / unit, bodyFullW - bodyShrink)
                            let sx = 1.0 + 0.04 * s.hoverX.x + 0.06 * s.press.x
                            let sy = 1.0 + 0.04 * s.hoverY.x + 0.06 * s.press.x

                            let cx = (Self.pad + w / 2.0) / unit
                            let cy = (Self.pad + h / 2.0) / unit
                            let bodyX = -bodyShrink / 2.0
                            let dropX = (w / 2.0 - h / 2.0) / unit
                            let softness = lgLerp(14.0, 6.0, lgClamp(d))

                            var u = LGEngineUniforms()
                            u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cy))
                            u.half_lightDir = SIMD4<Float>(Float((bodyW / 2.0) * sx), Float((h / 2.0 / unit) * sy), 0, -1)
                            let rad = Float((h / 2.0 / unit) * sy)
                            u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, 34)
                            u.bodyX_band_css_fRad = SIMD4<Float>(Float(bodyX), 0, 1, rad)
                            u.corners = SIMD4<Float>(rad, rad, rad, rad)
                            u.fieldCorners = u.corners
                            u.drop_count = SIMD4<Float>(Float(dropX), Float(dropR * sy), Float(softness), 0)
                            u.rim_caustic_in_top = SIMD4<Float>(0.55, 0.08, 0.10, 0.30)
                            u.topBase_rimW_fres_lm = SIMD4<Float>(0.02, 1, 0.02, 0)
                            u.sh_soft_off_flush = SIMD4<Float>(0.045, 10, 5, 0)
                            u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.15)
                            let rgb = lgColorRGB(col)
                            u.color_textured = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0) // tinted glass
                            u.border_alpha = SIMD4<Float>(1, 1, 1, 0.18)
                            u.borderW_outW_ref_mag = SIMD4<Float>(1.0, 0, 0, 0)
                            return u
                        }
                    }
                    .frame(width: w + Self.pad * 2, height: h + Self.pad * 2)
                    .offset(x: -Self.pad, y: -Self.pad)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain).exemptsDoubleClickPin()
        .onHover { inside in
            hovering = inside
            sim.hovered = inside
            sim.surface?.wake()
        }
        .onChange(of: loading) { _, newVal in
            sim.apart = !newVal
            sim.surface?.wake()
        }
    }
}

// MARK: - 7. Input & 8. Search (glass-input.tsx & glass-search.tsx)

/// Shared frosted field glass with trailing clear-button droplet (`APART = 1.25`)
/// and Lué Studio validation shake (`INPUT_SHAKE`: [0, -2, 2, -2, 2, 0] over 200ms).
struct LiquidGlassFieldChrome: View {
    var hasText: Bool
    var isFocused: Bool
    var invalid: Bool = false
    var height: Double? = 34
    var showClearButton: Bool = true
    var onClear: () -> Void

    // Verbatim constants from glass-input.tsx / glass-search.tsx
    private static let apartFactor: Double = 1.07
    private static let pad: Double = 8

    @StateObject private var sim = FieldSim()
    @State private var shakeX: CGFloat = 0

    final class FieldSim: ObservableObject {
        var drop = LGSpring(x: 0, v: 0) // 1 = clear droplet pinched off, 0 = merged
        var apart = false
        var initialized = false
        weak var surface: LiquidGlassSurfaceView?
    }

    var body: some View {
        GeometryReader { geo in
            let w = Double(geo.size.width)
            let h = Double(geo.size.height)
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: w, height: h)
                    .overlay(alignment: .topLeading) {
                        LiquidGlassCanvasHost(mode: .engine) { view in
                            sim.surface = view
                            if !sim.initialized {
                                sim.initialized = true
                                sim.drop = LGSpring(x: hasText ? 1 : 0, v: 0)
                            }
                            sim.apart = hasText

                            view.usesCanvasTextures = false
                            view.cursorLightEnabled = true
                            view.onStep = { [weak sim] dt, reduced in
                                guard let s = sim else { return false }
                                let target = s.apart ? 1.0 : 0.0
                                if reduced {
                                    s.drop = LGSpring(x: target, v: 0)
                                    return false
                                }
                                return lgStepSpring(&s.drop, target: target, spec: s.apart ? LGSprings.dropletOut : LGSprings.dropletIn, dt: dt)
                            }
                            view.onDrawEngine = { [weak sim] _, _, tokens, isDark, _ in
                                guard let s = sim else { return nil }
                                let isMultiline = h > 44.0
                                let refH = isMultiline ? 36.0 : h
                                let unit = max(refH / 80.0, 0.05)
                                let d = isMultiline ? 0.0 : lgClamp(s.drop.x, 0, 1.15)
                                let dropR = (refH / 2.0) / unit
                                let bodyShrink = d * (refH * Self.apartFactor) / unit
                                let bodyW = max(refH / unit, w / unit - bodyShrink)
                                let cx = (Self.pad + w / 2.0) / unit
                                let cy = (Self.pad + h / 2.0) / unit
                                let bodyX = -bodyShrink / 2.0
                                let dropX = (w / 2.0 - refH / 2.0) / unit
                                let softness = lgLerp(14.0, 3.0, lgClamp(d))

                                var u = LGEngineUniforms()
                                u.size_center = SIMD4<Float>(0, 0, Float(cx), Float(cy))
                                u.half_lightDir = SIMD4<Float>(Float(bodyW / 2.0), Float(h / 2.0 / unit), 0, -1)
                                let rad = Float((isMultiline ? 16.0 : h / 2.0) / unit)
                                let bevel = min(Float(34.0), rad * 1.15)
                                u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, bevel)
                                u.bodyX_band_css_fRad = SIMD4<Float>(Float(bodyX), isMultiline ? bevel * 0.35 : 0, 1, rad)
                                u.corners = SIMD4<Float>(rad, rad, rad, rad)
                                u.fieldCorners = u.corners
                                if d > 0.005 {
                                    u.drop_count = SIMD4<Float>(Float(dropX), Float(dropR * lgClamp(d * 1.4, 0, 1)), Float(softness), 0)
                                }
                                // Crisp Liquid Glass field optics matching adjacent glass chips
                                u.rim_caustic_in_top = SIMD4<Float>(0.52, 0.06, 0.08, isDark ? 0.16 : 0.04)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.015 : 0.0, 1.0, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(isDark ? 0.04 : 0.045, 8, 3, 0)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.08)
                                let fill: SIMD3<Float> = isDark
                                    ? (isFocused ? SIMD3<Float>(0.20, 0.20, 0.21) : SIMD3<Float>(0.16, 0.16, 0.17))
                                    : SIMD3<Float>(1.0, 1.0, 1.0)
                                u.color_textured = SIMD4<Float>(fill.x, fill.y, fill.z, 0)
                                let borderCol: SIMD3<Float> = invalid ? SIMD3<Float>(0.9, 0.28, 0.30) : SIMD3<Float>(1, 1, 1)
                                u.border_alpha = SIMD4<Float>(borderCol.x, borderCol.y, borderCol.z, invalid ? 0.65 : (isDark ? (isFocused ? 0.28 : 0.16) : 0.0))
                                u.outline = isDark
                                    ? SIMD4<Float>(0, 0, 0, 0)
                                    : SIMD4<Float>(0, 0, 0, invalid ? 0 : (isFocused ? 0.14 : 0.08))
                                u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0 : 0.6, 0, 0)
                                return u
                            }
                        }
                        .frame(width: w + Self.pad * 2, height: h + Self.pad * 2)
                        .offset(x: -Self.pad, y: -Self.pad)
                        .allowsHitTesting(false)
                    }

                if showClearButton && hasText {
                    Button {
                        NotchPanel.exemptNextDoubleClick()
                        onClear()
                    } label: {
                        Image(icon: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Tokens.text2)
                            .frame(width: h, height: h)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .frame(width: w, height: h)
        }
        .frame(height: height.map { CGFloat($0) })
        .offset(x: shakeX)
        .onChange(of: hasText) { _, newVal in
            sim.apart = newVal
            sim.surface?.wake()
        }
        .onChange(of: isFocused) { _, _ in
            sim.surface?.invalidate()
        }
        .onChange(of: invalid) { _, isInvalid in
            guard isInvalid else { return }
            // Exact INPUT_SHAKE: [0, -2, 2, -2, 2, 0] over 200ms
            let steps: [CGFloat] = [-2, 2, -2, 2, 0]
            for (i, x) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.04) {
                    withAnimation(.easeIn(duration: 0.04)) { shakeX = x }
                }
            }
        }
    }
}
