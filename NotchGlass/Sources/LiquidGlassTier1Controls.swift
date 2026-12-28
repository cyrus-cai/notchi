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

struct LiquidGlassCanvasHost: NSViewRepresentable {
    let mode: LiquidGlassSurfaceView.Mode
    let configure: (LiquidGlassSurfaceView) -> Void

    func makeNSView(context: Context) -> LiquidGlassSurfaceView {
        let view = LiquidGlassSurfaceView(mode: mode)
        view.softensLight = context.environment.inNotchiWindow
        configure(view)
        return view
    }

    func updateNSView(_ nsView: LiquidGlassSurfaceView, context: Context) {
        nsView.softensLight = context.environment.inNotchiWindow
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
                        // A disabled switch must not toggle.
                        guard isEnabled else {
                            sim.dragPos = nil
                            sim.surface?.wake()
                            return
                        }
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
            .accessibilityElement()
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(isOn ? "1" : "0")
            .accessibilityAction { if isEnabled { isOn.toggle() } }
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
    /// A click (not a drag) that lands within `within` of `value` goes to `value`.
    var clickSnap: (value: Double, within: Double)? = nil
    var color: NSColor? = nil
    var restFrost: Double = 1
    /// Size of the lens while held: 1 is the full lens, down to `MIN_LENS`, where it is no
    /// taller than the thumb at rest. Its optics shrink with it.
    var lensScale: Double = 1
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
    private static let minLens: Double = restH / lensH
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
        /// The pointer has left the spot it pressed, so this is not a click.
        var moved = false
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
        let scale = min(1, max(Self.minLens, lensScale))
        if scale != 1 { o = o.scaled(by: scale) }
        let lens = lgPressedLens(
            press: s.press.x,
            restW: Self.restW, restH: Self.restH,
            lensW: Self.lensW * scale, lensH: Self.lensH * scale,
            frostAtRest: restFrost,
            optics: o
        )
        let pc = lgSaturate(s.press.x)
        let inset = lens.hx * (1 - 0.44 * pc)
        let x = min(length - inset, max(inset, s.value.x * length - Self.pressLead * scale * pc))
        return (lens, x)
    }

    /// Pointer travel, in points, that still counts as a click.
    private static let clickSlop: Double = 3

    /// Where a click at fraction `f` of the track puts the thumb, if it snaps.
    private func clickTarget(_ f: Double) -> Double? {
        let span = range.upperBound - range.lowerBound
        guard let clickSnap, span > 0,
              abs(range.lowerBound + f * span - clickSnap.value) <= clickSnap.within else { return nil }
        return (clickSnap.value - range.lowerBound) / span
    }

    private func setFraction(_ f: Double) {
        let raw = range.lowerBound + lgSaturate(f) * (range.upperBound - range.lowerBound)
        // Steps count from the start of the range (`scrubTo`).
        let snapped = step > 0 ? range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step : raw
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
                                sim.moved = false
                                sim.pressed = true
                                let (lens, gx) = glassCenter(s: sim, length: length)
                                var start = fraction
                                if abs(lx / u - gx) > lens.hx + 8 {
                                    // A drag from here still starts under the pointer.
                                    start = lgSaturate(lx / areaW)
                                    setFraction(clickTarget(start) ?? start)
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
                                if abs(dx) > Self.clickSlop { sim.moved = true }
                                guard sim.moved || clickSnap == nil else { return }
                                setFraction(sim.startFraction + dx / areaW)
                                sim.surface?.wake()
                            }
                        }
                        .onEnded { _ in
                            // Also covers a click on the thumb itself.
                            if !sim.moved, let target = clickTarget(lgSaturate(sim.startX / areaW)) {
                                setFraction(target)
                            }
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
        .accessibilityElement()
        .accessibilityValue("\(Int((fraction * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            let by = step > 0 ? step : (range.upperBound - range.lowerBound) / 10
            let next = direction == .increment ? value + by : value - by
            value = min(range.upperBound, max(range.lowerBound, next))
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

    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var sim = CheckboxSim()

    final class CheckboxSim: ObservableObject {
        var fill = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var pressed = false
        /// The pointer went down on the box and has not come up yet.
        var down = false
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
            .opacity(isEnabled ? 1 : 0.4)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        if !sim.down {
                            NotchPanel.exemptNextDoubleClick()
                            sim.down = true
                            sim.pressed = true
                            sim.surface?.pressOriginInView = CGPoint(x: value.location.x + CGFloat(Self.marginX * unit),
                                                                     y: value.location.y + CGFloat(Self.marginTop * unit))
                            sim.surface?.isPointerPressed = true
                            sim.surface?.wake()
                        } else if sim.pressed, !CGRect(x: 0, y: 0, width: boxSize, height: boxSize).contains(value.location) {
                            // Off the box the press is let go of, and stays so (`onPointerLeave`).
                            sim.pressed = false
                            sim.surface?.wake()
                        }
                    }
                    .onEnded { value in
                        guard sim.down else { return }
                        sim.down = false
                        sim.pressed = false
                        sim.surface?.isPointerPressed = false
                        guard isEnabled else { return }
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
            .accessibilityElement()
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(isOn ? "1" : "0")
            .accessibilityAction { if isEnabled { isOn.toggle() } }
    }
}

// MARK: - 4. Tabs + GlassLens (glass-tabs.tsx + glass-lens.tsx)

struct LiquidGlassTabs<Item: Hashable>: View {
    let items: [Item]
    /// nil: no option is selected and no lens shows (glass-tabs.tsx `value={null}`).
    let selection: Item?
    let title: (Item) -> String
    let badge: (Item) -> String?
    let onSelect: (Item) -> Void
    /// `orientation="vertical"`: the options are stacked and the lens is dragged up and down.
    var vertical = false
    /// Vertical only: an option's contents (icon and label), drawn in the ink the tabs set with
    /// `.foregroundStyle`. The same view is rendered into the glass's texture, so it bends under the lens.
    var rowLabel: ((Item) -> AnyView)? = nil
    /// Vertical only: a view at the option's trailing edge that takes its own clicks.
    var rowAccessory: ((Item) -> AnyView?)? = nil
    /// Vertical only: this option starts a new group, which gets its own track background.
    var separatorBefore: (Item) -> Bool = { _ in false }
    /// Vertical only: a group's track surface, given its corner radius (nil: the tabs' own faint track).
    var groupSurface: ((CGFloat) -> AnyView)? = nil
    /// Vertical only: false draws no track; the groups are set apart by the gap alone.
    var showsTrack = true
    /// Vertical only: the option's height.
    var rowHeight: CGFloat = 28
    /// Lays out the options with no glass (a hidden copy that only holds the size).
    var staticOnly = false
    /// One weight for every option, selected or not.
    var weight: Font.Weight = .regular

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

    @MainActor final class TabsSim: ObservableObject {
        struct Box { var x, y, w, h: Double }
        var mx = LGSpring(x: 0, v: 0)
        var my = LGSpring(x: 0, v: 0)
        var mw = LGSpring(x: 0, v: 0)
        var mh = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        /// The size of glass that appears apart from the selection: it grows out of the press, 0 to 1.
        var bud = LGSpring(x: 1, v: 0)
        var flash = LGFlash()
        var rootSize: CGSize = .zero
        /// Glass that appeared under a press on another option, apart from the selection.
        var apart = false
        /// That glass going out again: the press ended and chose nothing.
        var leaving = false
        var holdWork: DispatchWorkItem?
        var graceWork: DispatchWorkItem?
        var dragY: Double? = nil
        var downY: Double = 0
        var vertical = false
        /// Vertical: each option rendered as (unselected, selected) for the glass's texture.
        var rowImages: [(back: NSImage, front: NSImage)] = []
        var rowImagesKey = ""
        /// Vertical: each group's track, in the tabs' own coordinates.
        var groupRects: [CGRect] = []
        var showsTrack = true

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
        /// The selected highlight's own fade while glass is apart from it (nil: it follows `glassMoving`).
        @Published var highlightFade: Double? = nil
        weak var surface: LiquidGlassSurfaceView?

        func place(_ b: Box) {
            mx = LGSpring(x: b.x, v: 0)
            my = LGSpring(x: b.y, v: 0)
            mw = LGSpring(x: b.w, v: 0)
            mh = LGSpring(x: b.h, v: 0)
        }

        /// glass-lens.tsx `isColumn`: every option overlaps one x, and they differ in y.
        var isColumn: Bool {
            guard boxes.count >= 2 else { return false }
            let lo = boxes.map { $0.x + $0.w / 2 }.min() ?? 0
            let hi = boxes.map { $0.x - $0.w / 2 }.max() ?? 0
            let ys = boxes.map(\.y)
            return lo > hi && (ys.max() ?? 0) - (ys.min() ?? 0) > 0.5
        }

        func nearest(_ x: Double, _ y: Double) -> Int? {
            let col = vertical && isColumn
            func dd(_ o: Box) -> Double {
                vertical
                    ? abs(o.y - y) + (col ? 0 : max(0, abs(o.x - x) - o.w / 2) * 4)
                    : abs(o.x - x) + abs(o.y - y) * 4
            }
            return boxes.indices.min(by: { dd(boxes[$0]) < dd(boxes[$1]) })
        }

        /// glass-lens.tsx `clampGoal`: the lens follows the drag along the axis, between the end options.
        func clampGoal(_ x: Double, _ y: Double, near: Box) -> Box {
            if vertical {
                let ys = boxes.map(\.y)
                return Box(x: near.x, y: lgClamp(y, ys.min() ?? y, ys.max() ?? y), w: near.w, h: near.h)
            }
            let xs = boxes.map(\.x)
            return Box(x: lgClamp(x, xs.min() ?? x, xs.max() ?? x), y: near.y, w: near.w, h: near.h)
        }

        /// `stop()` in glass-lens.tsx.
        func stop() {
            active = false
            press = LGSpring(x: 0, v: 0)
            apart = false
            leaving = false
            bud = LGSpring(x: 1, v: 0)
            if let target { place(target) }
            DispatchQueue.main.async {
                self.highlightFade = nil
                self.glassMoving = false
                self.glassTraveling = false
            }
        }

        func start() {
            guard !active, let target else { return }
            place(target)
            active = true
        }

        /// Glass appears under a press held on another option (`appear`).
        func appear() {
            holdWork = nil
            guard pressed, !active, let target else { return }
            guard !boxes.isEmpty else { return }
            let x = dragX ?? downX
            let y = dragY ?? downY
            guard let i = nearest(x, y) else { return }
            place(clampGoal(x, y, near: boxes[i]))
            _ = target
            bud = LGSpring(x: 0, v: 0)
            press = LGSpring(x: 1, v: 0)
            apart = true
            active = true
            dragX = x
            dragY = y
            // 140 ms ease-out: the highlight is gone before the glass has grown.
            highlightFade = 1
            withAnimation(.timingCurve(0, 0, 0.58, 1, duration: 0.14)) { highlightFade = 0 }
            surface?.wake()
        }

        /// The press chose nothing: the glass goes back into the point it grew from (`leave`).
        func leave() {
            graceWork = nil
            guard apart, !pressed else { return }
            leaving = true
            // `fade.reverse()`: the same 140 ms ease-out, played back.
            withAnimation(.timingCurve(0.42, 0, 1, 1, duration: 0.14)) { highlightFade = 1 }
            surface?.wake()
        }
    }

    private var capsule: Capsule { Capsule(style: .continuous) }

    /// neutral-700 (#404040).
    private static var darkHighlightWhite: Float { 0.251 }
    private static func highlightColor(dark: Bool) -> Color {
        dark ? AppearanceStore.shared.palette.dark(0.251, 0.251, 0.251) : .white
    }

    /// `Tokens.text1` in the given look, the selected option's ink, for the glass's texture.
    private static func selectedInk(dark: Bool) -> NSColor {
        NSColor(white: dark ? 1 : 0.16, alpha: 0.96)
    }

    /// Track padding (`p-1` in glass-tabs.tsx; 3 here, as the horizontal tabs).
    private static var trackPad: CGFloat { 3 }
    /// Vertical: the room between two groups' rows; their tracks stand 8pt apart.
    private static var groupGap: CGFloat { 12 }

    /// Vertical: one track per group, around its options.
    private var groupRects: [CGRect] {
        var rects: [CGRect] = []
        var current: CGRect? = nil
        for (idx, item) in items.enumerated() {
            guard let f = itemFrames[idx] else { continue }
            if idx > 0 && separatorBefore(item), let c = current {
                rects.append(c); current = nil
            }
            current = current.map { $0.union(f) } ?? f
        }
        if let c = current { rects.append(c) }
        return rects.map { $0.insetBy(dx: -Self.trackPad, dy: -Self.trackPad) }
    }

    @ViewBuilder
    private var trackBackground: some View {
        if vertical && !showsTrack {
            Color.clear
        } else if vertical {
            let r = rowHeight / 2 + Self.trackPad
            ZStack(alignment: .topLeading) {
                ForEach(Array(groupRects.enumerated()), id: \.offset) { _, rect in
                    Group {
                        if let groupSurface {
                            groupSurface(r)
                        } else {
                            RoundedRectangle(cornerRadius: r, style: .continuous)
                                .fill(Tokens.ink.opacity(0.05))
                                .overlay(RoundedRectangle(cornerRadius: r, style: .continuous)
                                    .strokeBorder(Tokens.ink.opacity(0.09), lineWidth: 0.5))
                        }
                    }
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            trackShape.fill(Tokens.ink.opacity(0.05))
                .overlay(trackShape.stroke(Tokens.ink.opacity(0.09), lineWidth: 0.5))
        }
    }
    /// glass-tabs.tsx `stacked`: the column's corners are concentric with the pill options.
    private var trackShape: AnyShape {
        vertical
            ? AnyShape(RoundedRectangle(cornerRadius: rowHeight / 2 + Self.trackPad, style: .continuous))
            : AnyShape(Capsule(style: .continuous))
    }

    private func rowInk(selected: Bool, hover: Bool) -> Color {
        selected
            ? (sim.glassTraveling ? Tokens.text3 : Tokens.text1)
            : (hover ? Tokens.text1 : Tokens.text3)
    }

    private var highlight: some View {
        // The fill is glass-tabs.tsx `bg-white dark:bg-neutral-700`, and the lens takes the same colour
        // (`resolveColor(getComputedStyle(hl).backgroundColor)`), so the frame the lens hands over on
        // matches. The rim and shadow the lens does not draw come in after it has landed, and go at once
        // when it starts moving.
        let resting = sim.highlightFade == nil && !sim.glassMoving
        return ZStack {
            capsule
                .fill(Self.highlightColor(dark: colorScheme == .dark))
                .opacity(sim.highlightFade ?? (sim.glassMoving ? 0 : 1))
            capsule
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.06),
                    lineWidth: 0.5
                )
                .background(
                    capsule
                        .fill(Self.highlightColor(dark: colorScheme == .dark))
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.12 : 0.05), radius: 2, y: 1)
                        .mask(capsule.inset(by: -6).fill().overlay(capsule.fill().blendMode(.destinationOut)).compositingGroup())
                )
                .opacity(resting ? 1 : 0)
                .animation(resting ? .easeOut(duration: 0.2) : nil, value: resting)
        }
    }

    @ViewBuilder
    private func verticalRow(_ idx: Int, _ item: Item) -> some View {
        let active = item == selection
        let isHover = hovered == item
        if idx > 0 && separatorBefore(item) {
            Color.clear.frame(height: Self.groupGap)
        }
        let accessory = rowAccessory?(item)
        HStack(spacing: 6) {
            (rowLabel?(item) ?? AnyView(Text(title(item))))
                .foregroundStyle(rowInk(selected: active, hover: isHover))
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(TabOption(label: title(item), value: nil, selected: active) { onSelect(item) })
            if let accessory { accessory.fixedSize() }
        }
            .padding(.leading, 10)
            .padding(.trailing, accessory == nil ? 10 : 3)
            .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
            .background { if active { highlight } }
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
            .animation(.easeOut(duration: 0.2), value: isHover)
    }

    /// Renders each option's contents in the two inks the glass's texture paints
    /// (glass-lens.tsx draws the options' own pixels under the lens).
    private func renderRowImages() {
        guard vertical, let rowLabel, sim.boxes.count == items.count else { return }
        let isDark = colorScheme == .dark
        let key = "\(isDark)|\(sim.boxes.map { "\(Int($0.w * 2))x\(Int($0.h * 2))" }.joined(separator: ","))|\(items.map(title).joined(separator: ","))"
        guard key != sim.rowImagesKey else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let front = Color(nsColor: Self.selectedInk(dark: isDark))
        let back = front
        var out: [(back: NSImage, front: NSImage)] = []
        for (i, item) in items.enumerated() {
            let box = sim.boxes[i]
            func shot(_ ink: Color) -> NSImage {
                let r = ImageRenderer(content:
                    rowLabel(item)
                        .foregroundStyle(ink)
                        .padding(.horizontal, 10)
                        .frame(width: box.w, height: box.h, alignment: .leading)
                        .environment(\.colorScheme, colorScheme)
                )
                r.scale = scale
                return r.nsImage ?? NSImage(size: .zero)
            }
            out.append((shot(back), shot(front)))
        }
        sim.rowImages = out
        sim.rowImagesKey = key
        sim.lastCanvasKey = ""
        sim.surface?.wake()
    }

    var body: some View {
        // Vertical: the canvas's margins follow one option's height, not the column's.
        let tall = vertical ? Double(rowHeight) : max(Double(rootSize.height), 24.0)
        let padTop = round(tall * 0.3 + 6)
        let padBottom = round(tall * 1.1 + 8)
        let canvasW = Double(rootSize.width) + 2 * Self.padX
        let canvasH = Double(rootSize.height) + padTop + padBottom
        let layout = vertical
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 2))

        layout {
            ForEach(Array(items.enumerated()), id: \.element) { idx, item in
              if vertical {
                verticalRow(idx, item)
              } else {
                let active = item == selection
                let isHover = hovered == item
                let badgeText = badge(item).flatMap { $0.isEmpty ? nil : $0 }

                HStack(alignment: .center, spacing: 5) {
                    Text(title(item))
                        // One weight for every option (glass-tabs.tsx `font-semibold`): a weight that changed with the
                        // selection re-laid the options out mid-slide, moving the lens's target and redrawing its texture.
                        .font(.sf(Tokens.TypeSize.meta, weight: weight))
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
                        highlight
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
                .modifier(TabOption(label: title(item), value: badgeText, selected: active) { onSelect(item) })
              }
            }
        }
        .padding(Self.trackPad)
        .background(trackBackground)
        .coordinateSpace(name: "lgTabsRoot")
        .background(
            GeometryReader { g in
                Color.clear
                    .onAppear { rootSize = g.size; sim.rootSize = g.size }
                    .onChange(of: g.size) { _, newSize in rootSize = newSize; sim.rootSize = newSize }
            }
        )
        .onPreferenceChange(TabFramePrefKey.self) { frames in
            itemFrames = frames
            // This can arrive before `onChange(of: selection)`: a new selection here still slides the lens.
            syncBoxes(slide: (selection.flatMap { items.firstIndex(of: $0) } ?? -1) != sim.selectedIndex)
        }
        .overlay(alignment: .topLeading) {
            if !staticOnly && canvasW > 2 && canvasH > 2 {
                LiquidGlassCanvasHost(mode: .engine) { view in
                    sim.surface = view
                    view.cursorLightEnabled = true
                    view.shouldRedrawCanvasTextures = { [weak sim] isDark, sizePt in
                        guard let s = sim else { return false }
                        let boxSig = s.boxes.map { "\(Int($0.x * 2)),\(Int($0.y * 2)),\(Int($0.w * 2))" }.joined(separator: ";")
                        let key = "\(isDark)|\(Int(sizePt.width))x\(Int(sizePt.height))|\(s.titles.joined(separator: ","))|\(s.badges.map { $0 ?? "" }.joined(separator: ","))|\(boxSig)|\(s.rowImagesKey)|\(s.groupRects.count)"
                        return key != s.lastCanvasKey
                    }
                    view.onStep = { [weak sim] dt, reduced in
                        TabsProbe.tick(dt)
                        guard let s = sim, s.active, let target = s.target else { return false }
                        if reduced {
                            s.stop()
                            return false
                        }
                        var goal = target
                        let dragging = s.dragX != nil || s.dragY != nil
                        if dragging, !s.boxes.isEmpty,
                           let ni = s.nearest(s.dragX ?? s.mx.x, s.dragY ?? s.my.x) {
                            goal = s.clampGoal(s.dragX ?? s.mx.x, s.dragY ?? s.my.x, near: s.boxes[ni])
                        } else if s.apart {
                            // Let go, it stays where it appeared.
                            goal = TabsSim.Box(x: s.mx.x, y: s.my.x, w: s.mw.x, h: s.mh.x)
                        }
                        let spring = dragging ? LGSprings.drag : LGSprings.slide
                        let a = lgStepSpring(&s.mx, target: goal.x, spec: spring, dt: dt)
                        let b = lgStepSpring(&s.my, target: goal.y, spec: spring, dt: dt)
                        let c = lgStepSpring(&s.mw, target: goal.w, spec: spring, dt: dt)
                        let d = lgStepSpring(&s.mh, target: goal.h, spec: spring, dt: dt)
                        // The lens stays clear until it is within 6 % of an option's size along its axis from its target.
                        let traveling = !dragging && hypot(s.mx.x - goal.x, s.my.x - goal.y) > (s.vertical ? target.h : target.w) * 0.06
                        // A lens that arrives by itself is lit softly as it lands (GLOW_BRIEF at its centre).
                        if s.wasTraveling && !traveling && !s.pressed && !s.apart && !s.leaving {
                            s.flash.fire(x: nil, y: nil, w: Double(s.rootSize.width), h: Double(s.rootSize.height), brief: true)
                        }
                        s.wasTraveling = traveling
                        // Glass apart from the selection stays clear, on its way out too.
                        let open = s.pressed || traveling || s.apart
                        let travelingFlag = open && !s.leaving && s.glassMoving
                        if s.glassTraveling != travelingFlag {
                            DispatchQueue.main.async { s.glassTraveling = travelingFlag }
                        }
                        let e = lgStepSpring(&s.press, target: open ? 1 : 0, spec: LGSprings.press, dt: dt)
                        let g = lgStepSpring(&s.bud, target: s.leaving ? 0 : 1, spec: LGSprings.press, dt: dt)
                        let lit = s.flash.step(dt: dt)
                        if s.leaving && s.bud.x < 0.02 {
                            s.stop()
                            return false
                        }
                        let moving = a || b || c || d || e || g
                        // The lens has landed, and stays for as long as its light does.
                        if !moving && !s.pressed && !s.apart && !lit && s.flash.glow.x <= 0.004 {
                            s.stop()
                            return false
                        }
                        return moving || lit
                    }
                    view.onDrawEngine = { [weak sim, weak view] bg, fg, tokens, isDark, sizePt in
                        guard let s = sim, s.active, let target = s.target else {
                            // A canvas cleared for this frame stays empty: paint it on the next one.
                            if view?.redrawsCanvas == true { sim?.lastCanvasKey = "" }
                            return nil
                        }
                        let repaint = view?.redrawsCanvas ?? true
                        if !s.glassMoving {
                            DispatchQueue.main.async {
                                s.glassMoving = true
                                s.glassTraveling = true
                            }
                        }

                        // Glass that appears apart from the selection grows out of the press: the open lens, scaled about its centre.
                        let sb = max(lgClamp(s.bud.x, 0, 1.15), 0.02)
                        let p = lgClamp(s.press.x, -0.12, 1.15)
                        let pc = lgClamp(s.press.x)
                        let frost = 1.0 - pc
                        let pTop = padTop
                        // The optics follow the lens's own height, so they scale as it changes size.
                        let unit = max((s.mh.x / Self.optionUnits) * sb, 0.01)
                        let swell = 1.0 + Self.travelH * p
                        let hxPx = (s.mw.x / 2.0) * (1.0 + Self.travelW * p) * sb
                        let hyPx = (s.mh.x / 2.0) * swell * sb
                        let hx = hxPx / unit
                        let hy = hyPx / unit
                        let bevel = lgLerp(Self.optionUnits * 0.42, 62.0 * Self.opticsScale, pc)

                        let boxSig = s.boxes.map { "\(Int($0.x * 2)),\(Int($0.y * 2)),\(Int($0.w * 2))" }.joined(separator: ";")
                        let canvasKey = "\(isDark)|\(Int(sizePt.width))x\(Int(sizePt.height))|\(s.titles.joined(separator: ","))|\(s.badges.map { $0 ?? "" }.joined(separator: ","))|\(boxSig)|\(s.rowImagesKey)|\(s.groupRects.count)"
                        if repaint && s.vertical {
                            s.lastCanvasKey = canvasKey
                            // The column's track and each option's own pixels, unselected on `back` and
                            // selected on `front`, so an option half under the lens splits along its contour.
                            let r = (s.boxes.first.map { CGFloat($0.h) } ?? 28) / 2 + Self.trackPad
                            for g in s.groupRects where s.showsTrack {
                                lgDrawRoundRect(bg, x: CGFloat(Self.padX) + g.minX, y: CGFloat(pTop) + g.minY, w: g.width, h: g.height, r: r)
                                bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: 0.05).cgColor)
                                bg.fillPath()
                            }
                            for (i, box) in s.boxes.enumerated() where i < s.rowImages.count {
                                let rect = CGRect(x: Self.padX + box.x - box.w / 2, y: pTop + box.y - box.h / 2, width: box.w, height: box.h)
                                for (ctx, img) in [(bg, s.rowImages[i].back), (fg, s.rowImages[i].front)] {
                                    NSGraphicsContext.saveGraphicsState()
                                    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                                    img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                                    NSGraphicsContext.restoreGraphicsState()
                                }
                            }
                        } else if repaint {
                            s.lastCanvasKey = canvasKey
                            // Paint track & option labels onto `back` (unselected) and `front` (selected)
                            // so labels half-covered by the lens split cleanly along the lens contour!
                            let trackRectW = sizePt.width - CGFloat(2 * Self.padX)
                            let trackRectH = CGFloat(tall)
                            lgDrawRoundRect(bg, x: CGFloat(Self.padX), y: CGFloat(pTop), w: trackRectW, h: trackRectH, r: trackRectH / 2)
                            bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: 0.05).cgColor)
                            bg.fillPath()

                            // A label under the clear lens is in whichever ink reads best on the
                            // track (`through` in glass-lens.tsx): on these tracks the selected one.
                            let selectedColor = Self.selectedInk(dark: isDark)
                            let unselectedColor = selectedColor
                            let font = NSFont.systemFont(ofSize: Tokens.TypeSize.meta, weight: weight == .regular ? .regular : .medium)
                            let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: Tokens.TypeSize.caption, weight: .regular)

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
                                        // `Tokens.text2`, the selected badge's ink.
                                        let badgeCol = NSColor(white: isDark ? 1 : 0.16, alpha: 0.74)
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
                        u.half_lightDir = SIMD4<Float>(Float(max(hx, 0.5)), Float(max(hy, 0.5)), 0, -1)
                        let rad = Float(max(0, min(999, hxPx - 0.5, hyPx - 0.5) / unit))
                        u.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, Float(max(bevel, 2)))
                        u.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
                        u.corners = SIMD4<Float>(repeating: rad)
                        u.fieldCorners = u.corners
                        // strength = pc: the lens's light and shadow come up as it opens.
                        u.rim_caustic_in_top = SIMD4<Float>(Float(0.55 * pc), Float(0.08 * pc), Float(0.1 * pc), Float(0.3 * pc))
                        u.topBase_rimW_fres_lm = SIMD4<Float>(Float(0.02 * pc), 1, 0.02, 0)
                        // Cyrus's weakened shadow, not glass-lens.tsx's 0.12 / 34 / 22.
                        let shOp = 0.05 * lgLerp(0.55, 1, pc) * pc
                        let shSoft = 18.0 * Self.opticsScale * lgLerp(0.6, 1, pc)
                        let shOff = 11.0 * Self.opticsScale * lgLerp(0.5, 1, pc)
                        u.sh_soft_off_flush = SIMD4<Float>(Float(shOp), Float(shSoft), Float(shOff), 0)
                        u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
                        // The lens is the highlight's own colour.
                        let pillRgb: SIMD3<Float> = isDark ? AppearanceStore.shared.palette.dark(SIMD3<Float>(repeating: Self.darkHighlightWhite)) : SIMD3<Float>(1, 1, 1)
                        u.color_textured = SIMD4<Float>(pillRgb.x, pillRgb.y, pillRgb.z, 1)
                        let refr = lgLerp(6, 37, pc) * Self.opticsScale * lgLerp(0.06, 1, pc)
                        u.borderW_outW_ref_mag = SIMD4<Float>(0, 0, Float(refr), Float(0.12 * pc))
                        u.disp_blurC_blurE_sh = SIMD4<Float>(Float(0.12 * pc), Float(lgLerp(0.35, 4, frost)), Float(lgLerp(2.2, 4, frost)), 0)
                        u.frost_fBlur_fMix_fE = SIMD4<Float>(Float(frost), 0, 1, 1)
                        u.sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
                        u.glow = s.flash.uniform(unit: unit)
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
                        // onDown
                        NotchPanel.exemptNextDoubleClick()
                        sim.dragging = true
                        sim.holdWork?.cancel(); sim.holdWork = nil
                        sim.graceWork?.cancel(); sim.graceWork = nil
                        // A new press ends glass that was on its way out.
                        if sim.leaving { sim.stop() }
                        sim.pressed = true
                        sim.moved = false
                        sim.downX = lx
                        sim.downY = Double(value.location.y)
                        sim.vertical = vertical
                        // On the selected option the lens opens in place, at once. On another, a quick
                        // click sends the lens travelling; held (HOLD, 100 ms) or dragged, glass appears under it.
                        let idx = sim.nearest(lx, sim.downY)
                        let other = !sim.active && idx != nil && idx != sim.selectedIndex
                        if other {
                            let work = DispatchWorkItem { [weak sim] in sim?.appear() }
                            sim.holdWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
                        } else {
                            sim.start()
                        }
                        sim.surface?.pressOriginInView = CGPoint(x: value.location.x + CGFloat(Self.padX), y: value.location.y + CGFloat(padTop))
                        sim.surface?.isPointerPressed = true
                        sim.surface?.wake()
                    } else {
                        // onMove
                        let ly = Double(value.location.y)
                        if !sim.moved && abs(vertical ? ly - sim.downY : lx - sim.downX) < 4 { return }
                        sim.moved = true
                        if vertical { sim.dragY = ly } else { sim.dragX = lx }
                        // Dragged before it was held long enough: the glass appears now.
                        if let work = sim.holdWork {
                            work.cancel()
                            sim.appear()
                        }
                        sim.surface?.wake()
                    }
                }
                .onEnded { value in
                    // onUp
                    let lx = Double(value.location.x)
                    sim.dragging = false
                    sim.holdWork?.cancel(); sim.holdWork = nil
                    sim.pressed = false
                    sim.surface?.isPointerPressed = false
                    var chosen: Int? = nil
                    if sim.moved, sim.dragX != nil || sim.dragY != nil {
                        if let near = sim.nearest(sim.dragX ?? sim.mx.x, sim.dragY ?? sim.my.x), near != sim.selectedIndex {
                            chosen = near
                        } else {
                            // Dragged back over the selected option, the glass settles on it like any dragged lens.
                            sim.apart = false
                        }
                    } else if !sim.moved, let near = sim.nearest(lx, Double(value.location.y)), near != sim.selectedIndex {
                        // The click that follows the press chooses the option under it.
                        chosen = near
                    }
                    sim.dragX = nil
                    sim.dragY = nil
                    // Let go where it appeared: no click chooses anything after GRACE (80 ms), and the glass goes out.
                    if sim.apart && chosen == nil {
                        let work = DispatchWorkItem { [weak sim] in sim?.leave() }
                        sim.graceWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                    }
                    if let chosen, chosen < items.count {
                        onSelect(items[chosen])
                    }
                    sim.surface?.wake()
                }
        )
        // The arrows move the selection, round past the ends (UI SDK's segmented control
        // upstream). Taken only by keyboard navigation: a click leaves the focus where it is.
        .focusable(!staticOnly && items.count > 1, interactions: .activate)
        .focusEffectDisabled(vertical)
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: vertical ? rowHeight / 2 : 15, style: .continuous))
        .onMoveCommand { way in
            let on: MoveCommandDirection = vertical ? .down : .right, back: MoveCommandDirection = vertical ? .up : .left
            guard !items.isEmpty, way == on || way == back else { return }
            let at = selection.flatMap { items.firstIndex(of: $0) }
            let next = way == on ? (at ?? -1) + 1 : (at ?? items.count) - 1
            let i = (next + items.count) % items.count
            if items[i] != selection { onSelect(items[i]) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityHidden(staticOnly)
        .onChange(of: selection) { _, _ in
            syncBoxes(slide: true)
        }
        .onChange(of: colorScheme) { _, _ in renderRowImages() }
        .onAppear { sim.vertical = vertical }
    }

    private func syncBoxes(slide: Bool) {
        var newBoxes: [TabsSim.Box] = []
        for idx in items.indices {
            if let f = itemFrames[idx], f.width > 1, f.height > 1 {
                newBoxes.append(TabsSim.Box(x: Double(f.midX), y: Double(f.midY), w: Double(f.width), h: Double(f.height)))
            }
        }
        guard newBoxes.count == items.count else { return }
        sim.vertical = vertical
        sim.boxes = newBoxes
        sim.groupRects = groupRects
        sim.showsTrack = showsTrack
        sim.titles = items.map(title)
        sim.badges = items.map(badge)
        renderRowImages()
        guard let selection, let selIdx = items.firstIndex(of: selection) else {
            // glass-tabs.tsx `value={null}`: no lens.
            sim.selectedIndex = -1
            if sim.active { sim.stop() }
            sim.target = nil
            return
        }
        sim.selectedIndex = selIdx
        let next = newBoxes[selIdx]
        let old = sim.target
        if let old, abs(next.x - old.x) < 0.5, abs(next.y - old.y) < 0.5,
           abs(next.w - old.w) < 0.5, abs(next.h - old.h) < 0.5 { return }
        // Glass that appeared under the press is the selection's lens from here on: it settles.
        if sim.apart {
            sim.apart = false
            sim.leaving = false
            sim.graceWork?.cancel(); sim.graceWork = nil
            sim.highlightFade = nil
        }
        guard slide, old != nil else {
            sim.target = next
            if sim.active && !sim.pressed { sim.stop() } else if !sim.active { sim.place(next) }
            return
        }
        sim.start()
        sim.target = next
        sim.surface?.wake()
    }
}

/// One option as a screen reader has it: a choice of the control, selected or not.
private struct TabOption: ViewModifier {
    let label: String
    let value: String?
    let selected: Bool
    let choose: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value ?? "")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { choose() }
    }
}

private struct TabFramePrefKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - 5. Slide to Confirm (glass-slide-to-confirm.tsx)

/// glass-slide-to-confirm.tsx, ported line for line: `measure`, `write`
/// (thumb, fill and its bridge, the track's membrane, the wall's give, the
/// rubber band past the end, the squash at the start, the label and its copy,
/// the retreating track and its status), `tick` (every spring, the draw-in,
/// the success, the pop) and the gesture (grab, release at the end to confirm
/// it, snap back otherwise; the idle nudge). The app's actions are synchronous, so
/// `pending` lasts no frame (upstream: `await onConfirm()` resolves at once);
/// the app's `onConfirm` runs once the check has shown, because it closes the
/// sheet the slide is on.
struct LiquidGlassSlideToConfirm: View {
    var title: String
    var pendingLabel: String? = nil
    var successLabel: String? = nil
    var fillColor: NSColor = lgHexColor(0xE5484D)
    var height: Double = 48
    var threshold: Double = 0.95
    var onConfirm: () -> Void

    // glass-slide-to-confirm.tsx constants, verbatim.
    static let OPTION_UNITS: Double = 80
    static let FLICK_SPEED: Double = 0.6, FLICK_FROM: Double = 0.5, FLICK_WINDOW: Double = 80
    static let OPTICS: Double = (OPTION_UNITS * 1.35) / 120
    static let SWELL: Double = 0.12
    static let STRETCH_W: Double = 0.2, STRETCH_H: Double = 0.12
    static let TAIL = LGSpringSpec(omega: 17, zeta: 0.8)
    static let NECK_SLOPE: Double = 0.2, NECK_PINCH: Double = 0.74
    static let BULGE: Double = 0.043, BULGE_REACH: Double = 1.35, BULGE_SPEED: Double = 0.8
    static let MEMBRANE = LGSpringSpec(omega: 24, zeta: 0.32)
    static let RUBBER_TRACK: Double = 0.78
    static let OVERFLOW: Double = 16
    static let WALL_GIVE: Double = 0.75
    static let SQUASH_RATE: Double = 1.15, SQUASH: Double = 0.2, SQUASH_TALL: Double = 0.6
    static let FILL_BULGE: Double = 0.8, FILL_SHOWN: Double = 6
    static let HINT_EVERY: Double = 4.2
    static let SHIMMER_SECONDS: Double = 2, SHIMMER_SPREAD: Double = 2, SHIMMER_REACH: Double = 0.75
    static let DISSOLVE = LGSpringSpec(omega: 40, zeta: 1)
    static let MORPH = LGSpringSpec(omega: 20, zeta: 1)
    static let REFORM: Double = 0.75
    static let POP: Double = 0.12, POP_KICK_X: Double = 29, POP_KICK_Y: Double = 18.7
    static let DRAWN: Double = 0.99
    static let DRAW = LGSpringSpec(omega: 13.4, zeta: 1)
    static let CHEVRON: [Double] = [9.5, 5.5, 16, 12, 9.5, 18.5]
    static let CHECK: [Double] = [4.5, 12.75, 10.5, 18.75, 19.5, 5.25]

    @StateObject private var sim = SlideSim()

    final class SlideSim: ObservableObject {
        enum Input { case none, drag }
        // Geometry (pt): track width and height, thumb diameter and inset, the thumb's travel.
        var W: Double = 240, h: Double = 48, d: Double = 40, pad: Double = 4, travel: Double = 1
        /// How far the bed and the fill reach past the track (the `-inset-y-2` and `-top-1`).
        var margin: Double = 8, rim: Double = 8
        var input: Input = .none
        var locked = false
        var arrived = false
        var dragGoal: Double = 0
        var grab: Double = 0
        var trail: [(x: Double, t: Double)] = []
        var nudged = false
        var sinceNudge: Double = 0
        var x = LGSpring(x: 0, v: 0)
        var tail = LGSpring(x: 0, v: 0)
        var swell = LGSpring(x: 0, v: 0)
        var press = LGSpring(x: 0, v: 0)
        var collapse = LGSpring(x: 0, v: 0)
        var dissolve = LGSpring(x: 0, v: 0)
        var morph = LGSpring(x: 0, v: 0)
        var popX = LGSpring(x: 0, v: 0)
        var popY = LGSpring(x: 0, v: 0)
        var success = false
        var greeted = false
        var stretchX: Double = 1, stretchY: Double = 1
        var shown: Double = 0
        var shimmer: Double = 0
        var ran = false
        var onRun: (() -> Void)?
        weak var surface: LiquidGlassSurfaceView?
    }

    private static func markPoints(_ k: Double) -> [Double] {
        (0..<6).map { lgLerp(CHEVRON[$0], CHECK[$0], k) }
    }

    /// `tick`.
    private static func tick(_ s: SlideSim, dt: Double, still: Bool) -> Bool {
        let goalBase = s.locked ? s.travel : 0
        var goal = goalBase
        if s.input == .drag {
            // The finger may pass the start: the thumb follows it there ever less.
            goal = s.dragGoal < 0 ? (s.pad * s.dragGoal) / (s.d / 2 - s.dragGoal) : min(s.dragGoal, s.travel)
        }
        var moving = false
        if still {
            s.x = LGSpring(x: goal, v: 0); s.tail = LGSpring(x: goal, v: 0); s.swell = LGSpring(x: 0, v: 0)
        } else {
            let following = s.input == .drag
            // Let go short of the end, it goes back on the slide's own spring and squashes
            // against the start; HOME upstream is for a track that has reopened, which this one never does.
            let a = lgStepSpring(&s.x, target: goal, spec: following ? LGSprings.drag : LGSprings.slide, dt: dt)
            // The lens stays clear until it is within 6% of the thumb's width from its target.
            let open = following || abs(s.x.x - goal) > s.d * 0.06
            let b = lgStepSpring(&s.press, target: open ? 1 : 0, spec: LGSprings.press, dt: dt)
            let c = lgStepSpring(&s.tail, target: s.x.x, spec: TAIL, dt: dt)
            let e = lgStepSpring(&s.swell, target: following ? 1 : 0, spec: MEMBRANE, dt: dt)
            moving = a || b || c || e
        }
        // The thumb reached the end: the action starts and the track draws into the thumb.
        if s.locked && !s.arrived && abs(s.x.x - s.travel) <= s.d * 0.06 {
            s.arrived = true
            s.nudged = true
            s.success = true
        }
        let closing = still ? false : lgStepSpring(&s.collapse, target: s.arrived ? 1 : 0, spec: DRAW, dt: dt)
        if still { s.collapse = LGSpring(x: s.arrived ? 1 : 0, v: 0) }
        // A success shows once the track has drawn in around the thumb.
        let confirmed = s.success && s.input == .none && s.collapse.x > DRAWN
        if confirmed && !s.greeted && !still {
            s.popX.v += POP_KICK_X
            s.popY.v += POP_KICK_Y
            // Lit as it swells, as a button is by a press.
            s.surface?.flashPressLight()
            if !s.ran {
                s.ran = true
                let run = s.onRun
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { run?() }
            }
        }
        s.greeted = confirmed
        let dissolveGoal: Double = confirmed ? 1 : 0
        var marking = false
        if !still {
            let b = lgStepSpring(&s.dissolve, target: dissolveGoal, spec: DISSOLVE, dt: dt)
            let c = lgStepSpring(&s.morph, target: confirmed ? 1 : 0, spec: MORPH, dt: dt)
            let f = lgStepSpring(&s.popX, target: 0, spec: LGSprings.hoverX, dt: dt)
            let g = lgStepSpring(&s.popY, target: 0, spec: LGSprings.hoverY, dt: dt)
            marking = b || c || f || g
        }
        // The idle nudge: a small push the spring returns, until the thumb has been touched.
        if !s.nudged && !s.locked && s.input == .none && !still {
            s.sinceNudge += dt
            if s.sinceNudge >= HINT_EVERY {
                s.sinceNudge = 0
                s.x.v = 8 * s.d
                moving = true
            }
        }
        // The shimmer's band runs while the label shows.
        let fadeNow = (1 - 0.7 * lgClamp(s.x.x / s.travel)) * (1 - lgSmooth(0, 1.0 / 3.0, lgClamp(s.collapse.x)))
        let shimmering = !still && fadeNow > 0.01
        if shimmering { s.shimmer = (s.shimmer + dt / SHIMMER_SECONDS).truncatingRemainder(dividingBy: 1) }
        return moving || closing || marking || shimmering || !s.nudged
    }

    private static func pill(_ ctx: CGContext, x: Double, y: Double, w: Double, h: Double) {
        let r = min(h / 2, w / 2)
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: max(w, 0), height: h), cornerWidth: max(r, 0), cornerHeight: max(r, 0), transform: nil))
    }

    /// `write`, drawn: the bed (with its membrane), the label (dim, its band lit),
    /// the fill (its bridge) with the copy on it, the status; returns the thumb's lens.
    private static func draw(_ s: SlideSim, bg: CGContext, fg: CGContext, ox: Double, oy: Double,
                             isDark: Bool, fill: NSColor, title: String, status: String,
                             tokens: LGGlassTokens) -> LGEngineUniforms {
        let W = s.W, h = s.h, d = s.d, pad = s.pad, travel = s.travel
        let p = lgClamp(s.x.x / travel)
        let c = lgClamp(s.collapse.x)
        let off = c * travel
        let r = d / 2
        let push = s.input == .drag ? 0 : max(0, -s.x.x)
        let squash = min(SQUASH, (SQUASH_RATE * push) / d)
        let at = max(s.x.x, -(pad + r * squash))
        s.shown = at
        let back = min(0, s.shown + r * squash)
        let tailAt = max(0, s.tail.x - off - back)
        let headAt = max(0, s.shown - off - back)
        let gap = headAt - tailAt
        let shift = 12 * p
        let speed = lgClamp(abs(s.x.v) / (22 * d))
        let lead = min(OVERFLOW, WALL_GIVE * min(pad, max(0, -at)))
        let stretch = min(OVERFLOW, RUBBER_TRACK * max(0, at - travel))
        s.stretchX = (1 + STRETCH_W * speed) * (1 - squash) * (1 + POP * s.popX.x)
        s.stretchY = (1 - STRETCH_H * speed) * (1 + SQUASH_TALL * squash) * (1 + POP * s.popY.x)
        let fade = (1 - 0.7 * p) * (1 - lgSmooth(0, 1.0 / 3.0, c))
        let amp = max(0, s.swell.x) * BULGE * h * (1 + BULGE_SPEED * speed)
        let reach = (BULGE_REACH * d) / 2
        let u = lgClamp(s.dissolve.x)
        let k = lgClamp(s.morph.x)
        let ink = NSColor.white
        let fillRGB = lgColorRGB(fill)

        // The track (bed): a pill whose long edges rise in a bell around the thumb.
        let trackL = ox + off - lead
        let width = W - off + lead + stretch
        bg.saveGState()
        bg.beginPath()
        if amp > 0.02 && width - h > 1 {
            let R = h / 2
            let centre = pad + s.shown + d / 2 - off + lead
            func rise(_ a: Double) -> Double { amp * exp(-pow((a - centre) / reach, 2)) }
            let steps = max(2, Int(((width - h) / 6).rounded()))
            let top = oy, bottom = oy + h
            bg.move(to: CGPoint(x: trackL + R, y: top - rise(R)))
            for i in 0...steps {
                let a = R + (width - h) * Double(i) / Double(steps)
                bg.addLine(to: CGPoint(x: trackL + a, y: top - rise(a)))
            }
            let endR = rise(width - R)
            bg.addEllipseArc(center: CGPoint(x: trackL + width - R, y: oy + R), rx: R, ry: R + endR, from: -.pi / 2, to: .pi / 2)
            for i in stride(from: steps, through: 0, by: -1) {
                let a = R + (width - h) * Double(i) / Double(steps)
                bg.addLine(to: CGPoint(x: trackL + a, y: bottom + rise(a)))
            }
            let startR = rise(R)
            bg.addEllipseArc(center: CGPoint(x: trackL + R, y: oy + R), rx: R, ry: R + startR, from: .pi / 2, to: 3 * .pi / 2)
            bg.closePath()
        } else {
            pill(bg, x: trackL, y: oy, w: width, h: h)
        }
        // bg-black/[0.06] dark:bg-white/[0.1]; it gives way as the disc dissolves.
        bg.setFillColor(NSColor(white: isDark ? 1 : 0, alpha: (isDark ? 0.1 : 0.06) * (1 - u)).cgColor)
        bg.fillPath()
        bg.restoreGState()

        // The status: right of nothing, left of the retreating track's edge (`right-full pr-3`).
        let statusOpacity = lgSmooth(0.5, 1, c)
        let font = NSFont.systemFont(ofSize: Tokens.TypeSize.label, weight: .medium)
        func text(_ ctx: CGContext, _ str: String, color: NSColor, x: Double, centerY: Double, alignRight: Bool = false) {
            let attr = NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color])
            let sz = attr.size()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            attr.draw(at: CGPoint(x: alignRight ? x - sz.width : x, y: centerY - sz.height / 2))
            NSGraphicsContext.restoreGraphicsState()
        }
        if statusOpacity > 0.001 && !status.isEmpty {
            text(bg, status, color: NSColor(white: isDark ? 1 : 0.09, alpha: statusOpacity),
                 x: trackL - 12, centerY: oy + h / 2, alignRight: true)
        }

        // The label, centred in `left-[h] right-0`, moved by `shift`, faded by `fade`.
        let labelAttr = NSAttributedString(string: title, attributes: [.font: font])
        let lsz = labelAttr.size()
        let labelX = ox + h + (W - h - lsz.width) / 2 + shift
        let midY = oy + h / 2
        if fade > 0.001 {
            // Dim (neutral-400 / neutral-500), and the same label lit under the band.
            let dim = isDark ? NSColor(white: 0x73 / 255.0, alpha: fade) : NSColor(white: 0xa3 / 255.0, alpha: fade)
            text(bg, title, color: dim, x: labelX, centerY: midY)
            let half = SHIMMER_SPREAD * Double(title.count)
            let laneMid = labelX + lsz.width / 2 + (s.shimmer * 2 - 1) * SHIMMER_REACH * lsz.width
            // The lit label under a mask shaped like the band: `linear-gradient(90deg,#0000,#000,#0000)`.
            bg.saveGState()
            bg.beginTransparencyLayer(auxiliaryInfo: nil)
            text(bg, title, color: NSColor(white: isDark ? 1 : 0, alpha: fade), x: labelX, centerY: midY)
            bg.setBlendMode(.destinationIn)
            let clear = CGColor(gray: 0, alpha: 0), full = CGColor(gray: 0, alpha: 1)
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [clear, full, clear] as CFArray, locations: [0, 0.5, 1]) {
                bg.drawLinearGradient(g, start: CGPoint(x: laneMid - half, y: 0), end: CGPoint(x: laneMid + half, y: 0),
                                      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            bg.endTransparencyLayer()
            bg.restoreGState()
        }

        // The fill: the tail's pill and the thumb's disc, joined by a bridge that thins as they pull apart.
        let fx = ox + 4 + off + back      // `left-1`, translated
        let fy = oy - 4                   // `-top-1`
        let lift = amp * FILL_BULGE
        let out = max(tailAt, headAt) - 0.5
        let show = lgLerp(lgClamp(s.press.x), 1, lgClamp(out / FILL_SHOWN))
        if show > 0.01 && out > -0.5 {
            let a = tailAt + r
            let b = headAt + r
            func rise(_ t: Double) -> Double { lift * exp(-pow((t - b) / reach, 2)) }
            let rim = s.rim
            let path = CGMutablePath()
            let steps = max(1, Int(((a - r) / 6).rounded()))
            path.move(to: CGPoint(x: fx + r, y: fy + rim - rise(r)))
            for i in 0...steps {
                let t = r + (a - r) * Double(i) / Double(steps)
                path.addLine(to: CGPoint(x: fx + t, y: fy + rim - rise(t)))
            }
            var end = a
            if gap > 0.5 {
                let waist = min(NECK_SLOPE * gap, NECK_PINCH * r)
                let mid = fx + a + gap / 2
                path.addCurve(to: CGPoint(x: fx + b, y: fy + rim - rise(b)),
                              control1: CGPoint(x: mid, y: fy + rim + waist), control2: CGPoint(x: mid, y: fy + rim + waist))
                end = b
            }
            let last = rise(end)
            path.addEllipseArc(center: CGPoint(x: fx + end, y: fy + rim + r), rx: r, ry: r + last, from: -.pi / 2, to: .pi / 2)
            if gap > 0.5 {
                let waist = min(NECK_SLOPE * gap, NECK_PINCH * r)
                let mid = fx + a + gap / 2
                path.addCurve(to: CGPoint(x: fx + a, y: fy + rim + d + rise(a)),
                              control1: CGPoint(x: mid, y: fy + rim + d - waist), control2: CGPoint(x: mid, y: fy + rim + d - waist))
            }
            for i in stride(from: steps, through: 0, by: -1) {
                let t = r + (a - r) * Double(i) / Double(steps)
                path.addLine(to: CGPoint(x: fx + t, y: fy + rim + d + rise(t)))
            }
            let first = rise(r)
            path.addEllipseArc(center: CGPoint(x: fx + r, y: fy + rim + r), rx: r, ry: r + first, from: .pi / 2, to: 3 * .pi / 2)
            path.closeSubpath()
            bg.saveGState()
            bg.setAlpha(show)
            bg.addPath(path)
            bg.clip()
            bg.setFillColor(fill.cgColor)
            bg.fill(CGRect(x: fx, y: fy, width: max(tailAt, headAt) + d, height: d + 2 * rim))
            // The copy on the fill stays exactly over the label.
            if fade > 0.001 { text(bg, title, color: ink.withAlphaComponent(fade), x: labelX, centerY: midY) }
            bg.restoreGState()
        }

        // The thumb's mark: the chevron bending into the check (`markPath(k)`), on the glass.
        let cx = ox + pad + s.shown + d / 2
        let cy = oy + h / 2
        let icon = h >= 56 ? 20.0 : h >= 48 ? 18.0 : 16.0
        let sc = icon / 24
        let pts = markPoints(k)
        let traveling = s.press.x > 0.05 || s.input != .none
        let markColor = u > 0.5 || traveling ? ink : NSColor(white: 0.09, alpha: 1)
        fg.saveGState()
        fg.setStrokeColor(markColor.cgColor)
        fg.setLineWidth(2.25 * sc)
        fg.setLineCap(.round)
        fg.setLineJoin(.round)
        fg.move(to: CGPoint(x: cx + (pts[0] - 12) * sc, y: cy + (pts[1] - 12) * sc))
        fg.addLine(to: CGPoint(x: cx + (pts[2] - 12) * sc, y: cy + (pts[3] - 12) * sc))
        fg.addLine(to: CGPoint(x: cx + (pts[4] - 12) * sc, y: cy + (pts[5] - 12) * sc))
        fg.strokePath()
        fg.restoreGState()

        // The lens (`view.lens`).
        let pl = lgClamp(s.press.x, -0.12, 1.15)
        let pc = lgClamp(s.press.x)
        let frost = 1 - pc
        let unit = d / OPTION_UNITS
        let hx = (d / 2) * (1 + SWELL * pl) * s.stretchX / unit
        let hy = (d / 2) * (1 + SWELL * pl) * s.stretchY / unit
        let rad = Float(min(hx, hy))
        var uni = LGEngineUniforms()
        uni.size_center = SIMD4<Float>(0, 0, Float(cx / unit), Float(cy / unit))
        uni.half_lightDir = SIMD4<Float>(Float(hx), Float(hy), 0, -1)
        uni.unit_devPx_rad_bev = SIMD4<Float>(Float(unit), 1, rad, Float(max(lgLerp(OPTION_UNITS * 0.42, 62 * OPTICS, pc), 2)))
        uni.bodyX_band_css_fRad = SIMD4<Float>(0, 0, 1, rad)
        uni.corners = SIMD4<Float>(rad, rad, rad, rad)
        uni.fieldCorners = uni.corners
        // Cyrus's tuning (weakened light and shadow), not engine.ts's.
        uni.rim_caustic_in_top = SIMD4<Float>(Float(0.55 * pc), Float(0.08 * pc), Float(0.1 * pc), Float(0.3 * pc))
        uni.topBase_rimW_fres_lm = SIMD4<Float>(Float(0.02 * pc), 1, 0.02, 0)
        uni.sh_soft_off_flush = SIMD4<Float>(Float(0.05 * pc), Float(18 * OPTICS), Float(11 * OPTICS), 0)
        uni.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0)
        let base = SIMD3<Float>(1, 1, 1)
        let col = base + (fillRGB - base) * Float(u)
        uni.color_textured = SIMD4<Float>(col.x, col.y, col.z, 1)
        let refract = lgLerp(6, 37, pc) * OPTICS * lgLerp(0.06, 1, pc)
        uni.borderW_outW_ref_mag = SIMD4<Float>(0, 0, Float(refract), Float(0.12 * pc))
        uni.disp_blurC_blurE_sh = SIMD4<Float>(Float(0.12 * pc), Float(lgLerp(0.35, 4, frost)), Float(lgLerp(2.2, 4, frost)), 0)
        uni.frost_fBlur_fMix_fE = SIMD4<Float>(Float(frost), 0, 1, 1)
        uni.sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
        uni.extra = SIMD4<Float>(1, 0, 0, 0)
        return uni
    }

    var body: some View {
        // Sizes (sm/md/lg): the thumb is the track's height less 8, 4 in from each side.
        let d = height - 8
        let padX = (d * 0.75 + 12).rounded() + Self.OVERFLOW + 72
        let padTop = (d * 0.3 + 6).rounded() + 72
        let padBottom = (d * 1.1 + 8).rounded() + 72

        GeometryReader { geo in
            let W = max(Double(geo.size.width), height * 2)
            Color.clear
                .frame(width: W, height: height)
                .overlay(alignment: .topLeading) {
                    LiquidGlassCanvasHost(mode: .engine) { view in
                        let s = sim
                        s.surface = view
                        s.W = W; s.h = height; s.d = d; s.pad = 4
                        s.travel = max(1, W - height)
                        if s.arrived && s.input == .none { s.x.x = s.travel; s.tail.x = s.travel }
                        s.onRun = onConfirm
                        let fillCol = fillColor
                        let label = title
                        let status = (successLabel ?? pendingLabel) ?? ""
                        view.cursorLightEnabled = true
                        view.onStep = { [weak s] dt, reduced in
                            guard let s else { return false }
                            return Self.tick(s, dt: dt, still: reduced)
                        }
                        view.onDrawEngine = { [weak s] bg, fg, tokens, isDark, _ in
                            guard let s else { return nil }
                            return Self.draw(s, bg: bg, fg: fg, ox: padX, oy: padTop, isDark: isDark,
                                             fill: fillCol, title: label, status: s.success ? status : "",
                                             tokens: tokens)
                        }
                        view.wake()
                    }
                    .frame(width: W + padX * 2, height: height + padTop + padBottom)
                    .offset(x: -padX, y: -padTop)
                    .allowsHitTesting(false)
                }
                .contentShape(Capsule(style: .continuous))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let s = sim
                            let t = CACurrentMediaTime() * 1000
                            let at = Double(value.location.x)
                            if s.input != .drag {
                                // Only the thumb starts a slide: a press elsewhere on the track does nothing.
                                guard !s.locked else { return }
                                let left = s.pad + s.x.x
                                let startAt = Double(value.startLocation.x)
                                guard startAt >= left - 10 && startAt <= left + s.d + 10 else { return }
                                NotchPanel.exemptNextDoubleClick()
                                s.nudged = true
                                s.input = .drag
                                s.grab = startAt - s.x.x
                                s.dragGoal = s.x.x
                                s.trail = [(s.x.x, t)]
                                s.surface?.pressOriginInView = CGPoint(x: value.location.x + padX, y: value.location.y + padTop)
                                s.surface?.isPointerPressed = true
                            }
                            s.dragGoal = at - s.grab
                            s.trail.append((s.dragGoal, t))
                            while s.trail.count > 2 && t - s.trail[0].t > Self.FLICK_WINDOW { s.trail.removeFirst() }
                            // Reaching the end confirms nothing: the thumb holds there until the finger lifts.
                            s.surface?.wake()
                        }
                        .onEnded { value in
                            let s = sim
                            guard s.input == .drag else { return }
                            s.surface?.isPointerPressed = false
                            let way = lgClamp(s.dragGoal, 0, s.travel) / s.travel
                            s.trail = []
                            // Confirms only when released at the end; anywhere short of it, the thumb returns to the start.
                            if way >= threshold {
                                s.locked = true
                            }
                            s.input = .none
                            s.surface?.wake()
                        }
                )
        }
        .frame(height: height)
    }
}

private extension CGContext {
    /// An arc of an ellipse (CSS `A rx ry`), from angle `a0` to `a1`, clockwise in a flipped space.
    func addEllipseArc(center: CGPoint, rx: Double, ry: Double, from a0: Double, to a1: Double) {
        let steps = 16
        for i in 0...steps {
            let a = a0 + (a1 - a0) * Double(i) / Double(steps)
            addLine(to: CGPoint(x: center.x + rx * cos(a), y: center.y + ry * sin(a)))
        }
    }
}

private extension CGMutablePath {
    func addEllipseArc(center: CGPoint, rx: Double, ry: Double, from a0: Double, to a1: Double) {
        let steps = 16
        for i in 0...steps {
            let a = a0 + (a1 - a0) * Double(i) / Double(steps)
            addLine(to: CGPoint(x: center.x + rx * cos(a), y: center.y + ry * sin(a)))
        }
    }
}

// MARK: - 6. Action Button (glass-action-button.tsx)

struct LiquidGlassActionButton: View {
    var title: String
    var loading: Bool = false
    var systemImage: String? = nil
    var height: Double = 30
    var tintColor: NSColor = AppearanceStore.shared.palette.control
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
struct LiquidGlassFieldChrome: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasText == rhs.hasText
            && lhs.isFocused == rhs.isFocused
            && lhs.invalid == rhs.invalid
            && lhs.height == rhs.height
            && abs(lhs.contentHeight - rhs.contentHeight) <= 0.5
            && lhs.showClearButton == rhs.showClearButton
            && lhs.showsDroplet == rhs.showsDroplet
    }

    var hasText: Bool
    var isFocused: Bool
    var invalid: Bool = false
    var height: Double? = 34
    /// Optional measured content height from the host (`ComposerBox`) so a
    /// height change (e.g. reply quote chip appearing or multiline wrap)
    /// always invalidates this view and redraws the Metal surface immediately.
    var contentHeight: Double = 0
    var showClearButton: Bool = true
    /// Draw the glass droplet the body pinches off. Off where the slot holds a
    /// send button that has its own circle (`ComposerBox`): the body still
    /// pulls back to make room, with no glass ring around the button.
    var showsDroplet: Bool = true
    var onClear: () -> Void

    /// glass-input.tsx: GlassLayer `tint` 0.74 and Search's OPTICS, `swell={false}`.
    private static let tint = 0.74
    private static let optics = LGOptics.search
    /// `ease` in glass-input.tsx: cubic-bezier(.2,.8,.2,1).
    private static func ease(_ duration: Double) -> Animation { .timingCurve(0.2, 0.8, 0.2, 1, duration: duration) }

    @StateObject private var sim = FieldSim()
    @State private var shakeX: CGFloat = 0
    @State private var shakeToken = 0

    final class FieldSim: ObservableObject {
        var layer = LGLayerState()
        var initialized = false
        var height: Double = 34
        weak var surface: LiquidGlassSurfaceView?
    }

    /// `droplet={out ? 'apart' : 'merged'}`. The droplet pinches off whenever there is
    /// text, with or without the clear button: the composer's send button sits in it.
    /// A multi-line field (taller than 44pt) keeps one body.
    private var out: Bool { hasText }

    var body: some View {
        GeometryReader { geo in
            let w = Double(geo.size.width)
            let h = contentHeight > 0 ? contentHeight : Double(geo.size.height)
            let pads = lgLayerPads(w: w, h: h, swell: false, optics: Self.optics, reach: w / 2)
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: w, height: h)
                    .overlay(alignment: .topLeading) {
                        LiquidGlassCanvasHost(mode: .engine) { view in
                            let heightChanged = abs(sim.height - h) > 0.5
                            sim.surface = view
                            sim.layer.hasDroplet = true
                            sim.height = h
                            sim.layer.apart = out && h <= 44
                            if !sim.initialized {
                                sim.initialized = true
                                _ = sim.layer.step(dt: 0, still: true, swell: false, width: w)
                            }
                            view.usesCanvasTextures = false
                            view.cursorLightEnabled = true
                            view.onStep = { [weak sim] dt, reduced in
                                guard let s = sim else { return false }
                                return s.layer.step(dt: dt, still: reduced, swell: false, width: w)
                            }
                            view.onDrawEngine = { [weak sim] _, _, tokens, isDark, _ in
                                guard let s = sim else { return nil }
                                var u = lgLayerUniforms(
                                    s.layer, w: w, h: h, padX: pads.x, padTop: pads.top,
                                    corner: h > 44 ? 16 : nil, swell: false,
                                    optics: Self.optics, tint: Self.tint, surface: tokens.surface
                                )
                                // Cyrus's tuned field material (values in units of h / 80, as tuned).
                                let refH = h > 44 ? 36.0 : h
                                let f = Float(max(refH / 80, 0.05) / max(h / LGLayer.designHeight, 0.01))
                                let rad = Double(u.unit_devPx_rad_bev.z)
                                u.unit_devPx_rad_bev.w = min(34 * f, Float(rad * 1.15))
                                u.rim_caustic_in_top = SIMD4<Float>(0.52, 0.06, 0.08, isDark ? 0.16 : 0.04)
                                u.topBase_rimW_fres_lm = SIMD4<Float>(isDark ? 0.015 : 0.0, 1.0, 0.02, 0)
                                u.sh_soft_off_flush = SIMD4<Float>(isDark ? 0.04 : 0.045, 8 * f, 3 * f, 0)
                                u.surface_edgeClear = SIMD4<Float>(tokens.surface.x, tokens.surface.y, tokens.surface.z, 0.08)
                                let fill: SIMD3<Float> = isDark
                                    ? AppearanceStore.shared.palette.dark(isFocused ? SIMD3<Float>(0.20, 0.20, 0.21) : SIMD3<Float>(0.16, 0.16, 0.17))
                                    : SIMD3<Float>(1.0, 1.0, 1.0)
                                u.color_textured = SIMD4<Float>(fill.x, fill.y, fill.z, 0)
                                let borderCol: SIMD3<Float> = invalid ? SIMD3<Float>(0.9, 0.28, 0.30) : SIMD3<Float>(1, 1, 1)
                                u.border_alpha = SIMD4<Float>(borderCol.x, borderCol.y, borderCol.z, invalid ? 0.65 : (isDark ? (isFocused ? 0.28 : 0.16) : 0.0))
                                u.outline = isDark
                                    ? SIMD4<Float>(0, 0, 0, 0)
                                    : SIMD4<Float>(0, 0, 0, invalid ? 0 : (isFocused ? 0.14 : 0.08))
                                u.borderW_outW_ref_mag = SIMD4<Float>(isDark ? 0.85 : 0, isDark ? 0 : 0.6, 0, 0)
                                u.sat_curve_eBand_sh = SIMD4<Float>(1, 1.6, 0.35, 0)
                                if !showsDroplet { u.drop_count = .zero }
                                return u
                            }
                            if heightChanged {
                                view.invalidate()
                            }
                        }
                        .frame(width: w + pads.x * 2, height: h + pads.top + pads.bottom)
                        .offset(x: -pads.x, y: -pads.top)
                        .transaction { $0.animation = nil }
                        .allowsHitTesting(false)
                    }

                if showClearButton {
                    // The droplet's button: always there, its cross comes in out of a blur once
                    // the droplet has pinched off (delay 150 ms, 300 ms) and goes in 150 ms.
                    Button {
                        NotchPanel.exemptNextDoubleClick()
                        onClear()
                    } label: {
                        LGInputCross()
                            .frame(width: 14, height: 14)
                            .foregroundStyle(Tokens.text1)
                            .opacity(out ? 0.7 : 0)
                            .scaleEffect(out ? 1 : 0.4)
                            .blur(radius: out ? 0 : 6)
                            .animation(out ? Self.ease(0.3).delay(0.15) : Self.ease(0.15), value: out)
                            .frame(width: h, height: h)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).exemptsDoubleClickPin()
                    .allowsHitTesting(out)
                }
            }
            .frame(width: w, height: h)
        }
        .frame(height: height.map { CGFloat($0) })
        .offset(x: shakeX)
        .onChange(of: out) { _, newVal in
            sim.layer.apart = newVal && sim.height <= 44
            sim.surface?.wake()
        }
        .onChange(of: invalid) { _, isInvalid in
            guard isInvalid, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            // INPUT_SHAKE: translateX [0, -2, 2, -2, 2, 0] px over 200 ms, easeIn on each step.
            shakeToken += 1
            let token = shakeToken
            let steps: [CGFloat] = [-2, 2, -2, 2, 0]
            let step = 0.2 / Double(steps.count)
            shakeX = 0
            for (i, x) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * step) {
                    guard token == shakeToken else { return }
                    withAnimation(.timingCurve(0.42, 0, 1, 1, duration: step)) { shakeX = x }
                }
            }
        }
    }
}

/// `Cross` in glass-input.tsx: `M7 7l10 10M17 7 7 17` in a 24 box, stroke 2.25, round caps.
struct LGInputCross: View {
    var body: some View {
        GeometryReader { geo in
            let k = geo.size.width / 24
            Path { p in
                p.move(to: CGPoint(x: 7 * k, y: 7 * k)); p.addLine(to: CGPoint(x: 17 * k, y: 17 * k))
                p.move(to: CGPoint(x: 17 * k, y: 7 * k)); p.addLine(to: CGPoint(x: 7 * k, y: 17 * k))
            }
            .stroke(style: StrokeStyle(lineWidth: 2.25 * k, lineCap: .round))
        }
    }
}


// TEMP PROBE
@MainActor enum TabsProbe {
    static var last = 0.0
    static var lines: [String] = []
    static func tick(_ dt: Double) {
        let now = CACurrentMediaTime()
        if lines.isEmpty {
            last = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let path = "/tmp/tabsprobe.txt"
                let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                try? (old + "----\n" + lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
                lines = []
            }
        }
        lines.append(String(format: "gap %6.1f ms  dt %5.1f", last == 0 ? 0 : (now - last) * 1000, dt * 1000))
        last = now
    }
}
