import AppKit
import SwiftUI
import Metal
import QuartzCore

// MARK: - A deleted message
//
// The message's picture breaks into one particle a point, which drift apart and
// up from its leading side on, while the list closes the gap. The numbers are
// Telegram Desktop's; the shaders are our own.

@MainActor
enum MessageDissolve {
    /// The list closing the gap of the message being deleted: set while the
    /// change is laid out.
    private(set) static var collapse: MessageMotion.Timing?
    private static var token = 0
    private static var stages: [DissolveStage] = []

    /// Deletes a message with `delete`, showing it go.
    static func remove(_ turnID: UUID, delete: () -> Void) {
        guard !MessageMotion.reduced,
              let row = MotionAnchors.shared.view(.cell(turnID)) ?? MotionAnchors.shared.view(.row(turnID)) else {
            delete()
            return
        }
        play(row)
        let timing = MessageMotion.collapse(height: row.bounds.height)
        collapse = timing
        token += 1
        let mine = token
        withAnimation(timing.animation) { delete() }
        // The rows are laid out within the next turns of the run loop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if token == mine { collapse = nil }
        }
    }

    static func warm() { DissolveStage.warm() }

    static func play(_ row: NSView) {
        guard let host = row.window, let content = host.contentView,
              let stage = DissolveStage(row: row, content: content, host: host) else { return }
        stages.append(stage)
        stage.run { [weak stage] in stages.removeAll { $0 === stage } }
    }
}

@MainActor
private final class DissolveStage {
    private struct Particle {
        var offset: SIMD2<Float> = .zero
        var velocity: SIMD2<Float>
        var lifetime: Float
        var pad: Float = 0
    }

    /// Shared by both shaders. Points, y up.
    private struct Uniforms {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var canvas: SIMD2<Float>
        var grid: SIMD2<UInt32>
        var step: Float
        var spread: Float
        var shrink: Float
        var pad: Float = 0
    }

    private static let maxParticles = 120_000
    private static let endPhase = 6.0

    private struct Pipeline: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let move: MTLComputePipelineState
        let draw: MTLRenderPipelineState
    }
    nonisolated private static let pipeline: Pipeline? = makePipeline()
    /// Compiles the shaders off the main thread, so the first delete does not wait.
    nonisolated static func warm() { DispatchQueue.global(qos: .utility).async { _ = pipeline } }

    private let pipeline: Pipeline
    private let panel: NSPanel
    private let metal = CAMetalLayer()
    private let texture: MTLTexture
    private let particles: MTLBuffer
    private let grid: SIMD2<UInt32>
    private let rect: CGRect
    private var link: ThreadPullDisplayLink?
    private var phase = 0.0
    private var last: CFTimeInterval?

    init?(row: NSView, content: NSView, host: NSWindow) {
        guard let pipeline = Self.pipeline else { return nil }
        // Only what is in the list's viewport breaks up.
        let shown = row.visibleRect.intersection(row.bounds)
        guard shown.width >= 4, shown.height >= 4, let onScreen = row.onScreen(shown),
              let image = Self.picture(of: row, in: shown, scale: host.backingScaleFactor),
              let texture = Self.texture(image, device: pipeline.device) else { return nil }
        var w = max(1, Int(shown.width.rounded())), h = max(1, Int(shown.height.rounded()))
        if w * h > Self.maxParticles {
            let k = (Double(Self.maxParticles) / Double(w * h)).squareRoot()
            w = max(1, Int(Double(w) * k))
            h = max(1, Int(Double(h) * k))
        }
        let start = (0..<(w * h)).map { _ -> Particle in
            let angle = Float.random(in: 0..<(2 * .pi))
            let speed = Float.random(in: 0.1...0.2) * 320
            return Particle(velocity: SIMD2(cos(angle), sin(angle)) * speed, lifetime: .random(in: 1.5...3))
        }
        guard let particles = pipeline.device.makeBuffer(bytes: start, length: MemoryLayout<Particle>.stride * start.count) else { return nil }
        self.pipeline = pipeline
        self.texture = texture
        self.particles = particles
        grid = SIMD2(UInt32(w), UInt32(h))
        panel = MotionPanel.make(over: host)
        let canvas = panel.frame, scale = host.backingScaleFactor
        rect = onScreen.offsetBy(dx: -canvas.minX, dy: -canvas.minY)
        metal.device = pipeline.device
        metal.pixelFormat = .bgra8Unorm
        metal.framebufferOnly = true
        metal.isOpaque = false
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.contentsScale = scale
        metal.frame = CGRect(origin: .zero, size: canvas.size)
        metal.drawableSize = CGSize(width: canvas.width * scale, height: canvas.height * scale)
        panel.contentView?.layer?.addSublayer(metal)
    }

    func run(ended: @escaping () -> Void) {
        // The first frame is the whole picture, up before the row goes.
        metal.presentsWithTransaction = true
        draw(step: 0, waits: true)
        panel.orderFrontRegardless()
        CATransaction.flush()
        metal.presentsWithTransaction = false
        link = ThreadPullDisplayLink(screen: panel.screen ?? NSScreen.main) { [self] now in
            let dt = min(max(0, now - (last ?? now)), 0.1)
            last = now
            // It speeds up once it is well apart.
            let late = min(max((phase - 1) / 2.5, 0), 1)
            let speed = phase < 1 ? 1 : 1 + 1.2 * (late * late * late * (late * (late * 6 - 15) + 10))
            let step = dt * speed * 1.65
            phase += step
            guard phase < Self.endPhase else {
                panel.orderOut(nil)
                DispatchQueue.main.async(execute: ended)
                return false
            }
            draw(step: Float(step), waits: false)
            return true
        }
    }

    private func draw(step: Float, waits: Bool) {
        guard let drawable = metal.nextDrawable(), let commands = pipeline.queue.makeCommandBuffer() else { return }
        let gone = min(max((phase - 0.9) / 5.1, 0), 1)
        var u = Uniforms(origin: SIMD2(Float(rect.minX), Float(rect.minY)),
                         size: SIMD2(Float(rect.width), Float(rect.height)),
                         canvas: SIMD2(Float(metal.frame.width), Float(metal.frame.height)),
                         grid: grid, step: step,
                         spread: Float(min(phase, 0.8) / 0.8),
                         shrink: Float(pow(1 - gone, 3)))
        let count = Int(grid.x * grid.y)
        if step > 0, let e = commands.makeComputeCommandEncoder() {
            e.setComputePipelineState(pipeline.move)
            e.setBuffer(particles, offset: 0, index: 0)
            e.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            let width = pipeline.move.threadExecutionWidth
            e.dispatchThreadgroups(MTLSize(width: (count + width - 1) / width, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            e.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(pipeline.draw)
        e.setVertexBuffer(particles, offset: 0, index: 0)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        e.setFragmentTexture(texture, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        e.endEncoding()
        if waits {
            commands.commit()
            commands.waitUntilScheduled()
            drawable.present()
        } else {
            commands.present(drawable)
            commands.commit()
        }
    }

    // MARK: The message's picture

    /// The row as its layers draw it. Glass the window server composites is
    /// not in them; its body is filled in with the bubble's own colour.
    static func picture(of row: NSView, in shown: CGRect, scale: CGFloat) -> CGImage? {
        guard let layer = row.layer ?? row.superview?.layer,
              let context = CGContext(data: nil, width: Int(ceil(shown.width * scale)), height: Int(ceil(shown.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // An anchor stands for its row: the row is drawn from the layer of the
        // view that holds it.
        let source: NSView
        if row is MotionAnchor.Anchor, let holder = row.enclosingScrollView?.documentView { source = holder } else { source = row }
        let from = source.layer ?? layer
        let area = source.convert(shown, from: row)
        context.scaleBy(x: scale, y: scale)
        // `render` turns a layer whose geometry is flipped the right way up by
        // itself; one that takes its direction from the layers above does not.
        let height = source.bounds.height
        let turns = source.isFlipped && !from.isGeometryFlipped
        if turns {
            context.translateBy(x: 0, y: shown.height)
            context.scaleBy(x: 1, y: -1)
        }
        let place: (CGRect) -> CGRect = { r in
            source.isFlipped && !turns ? CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height) : r
        }
        let drawn = place(area)
        context.translateBy(x: -drawn.minX, y: -drawn.minY)
        context.clip(to: drawn)
        // Drawn into a picture, system glass is a white box: it stays out, and
        // is back before the screen is drawn again.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let glass = fillGlass(in: source, area: area, place: place, context: context)
        glass.forEach { $0.isHidden = true }
        from.render(in: context)
        glass.forEach { $0.isHidden = false }
        CATransaction.commit()
        return context.makeImage()
    }

    private static func fillGlass(in source: NSView, area: CGRect, place: (CGRect) -> CGRect, context: CGContext) -> [CALayer] {
        var out: [CALayer] = []
        let dark = source.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        func visit(_ view: NSView) {
            var glass = view is NSVisualEffectView
            if #available(macOS 26.0, *) { glass = glass || view is NSGlassEffectView }
            if glass, !view.isHiddenOrHasHiddenAncestor {
                let r0 = source.convert(view.bounds, from: view)
                guard r0.intersects(area) else { return }
                let r = place(r0)
                let radius = min(ChatBubbleChrome.glassRadius(forHeight: r.height), r.width / 2, r.height / 2)
                context.setFillColor(dark ? CGColor(gray: 0.16, alpha: 0.55)
                                     : CGColor(red: 0.82, green: 0.85, blue: 0.89, alpha: 0.8))
                context.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
                if let layer = view.layer, !layer.isHidden { out.append(layer) }
                return
            }
            view.subviews.forEach(visit)
        }
        visit(source)
        return out
    }

    private static func texture(_ image: CGImage, device: MTLDevice) -> MTLTexture? {
        let w = image.width, h = image.height
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        return t
    }

    // MARK: Shaders

    nonisolated private static func makePipeline() -> Pipeline? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: shaders, options: nil),
              let move = library.makeFunction(name: "dissolveMove"),
              let compute = try? device.makeComputePipelineState(function: move) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "dissolveVertex")
        d.fragmentFunction = library.makeFunction(name: "dissolveFragment")
        let color = d.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let render = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        return Pipeline(device: device, queue: queue, move: compute, draw: render)
    }

    nonisolated private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    struct Particle { float2 offset; float2 velocity; float lifetime; float pad; };
    struct Uniforms {
        float2 origin; float2 size; float2 canvas; uint2 grid;
        float step; float spread; float shrink; float pad;
    };

    // The effect reaches a column when the front passes it, from the leading side.
    static float started(float spread, float column) {
        const float width = 0.8;
        float front = mix(-width, 1.0, spread);
        return 1.0 - saturate((column - front) / width);
    }

    kernel void dissolveMove(device Particle *all [[buffer(0)]],
                             constant Uniforms &u [[buffer(1)]],
                             uint id [[thread_position_in_grid]]) {
        if (id >= u.grid.x * u.grid.y) return;
        float column = float(id % u.grid.x) / float(u.grid.x);
        float dt = u.step * started(u.spread, column);
        device Particle &p = all[id];
        p.offset += p.velocity * dt;
        p.velocity.y += 80.0 * dt;
        p.lifetime = max(0.0, p.lifetime - 0.6 * dt);
    }

    struct Dot { float4 position [[position]]; float2 uv; float alpha; };

    vertex Dot dissolveVertex(uint corner [[vertex_id]], uint id [[instance_id]],
                              const device Particle *all [[buffer(0)]],
                              constant Uniforms &u [[buffer(1)]]) {
        float2 cell = u.size / float2(u.grid);
        float2 at = float2(id % u.grid.x, id / u.grid.x);
        float2 unit = float2(corner & 1, corner >> 1);
        // Rows count from the picture's top; the canvas's y is up.
        float2 middle = float2((at.x + 0.5) * cell.x, u.size.y - (at.y + 0.5) * cell.y);
        float2 place = u.origin + middle + all[id].offset
            + (unit - 0.5) * float2(1, -1) * cell * u.shrink;
        Dot out;
        out.position = float4(place / u.canvas * 2.0 - 1.0, 0, 1);
        out.uv = (at + unit) / float2(u.grid);
        out.alpha = saturate(all[id].lifetime / 0.6) * u.shrink;
        return out;
    }

    fragment float4 dissolveFragment(Dot in [[stage_in]], texture2d<float> picture [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return picture.sample(s, in.uv) * in.alpha;
    }
    """
}
