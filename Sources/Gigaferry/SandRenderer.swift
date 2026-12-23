import AppKit
import Metal
import QuartzCore
import simd

// What moves on the topology card: sand streaming between the devices. The devices themselves are plain icons, drawn by the
// view above this one (FlowTopologyView). Every grain is simulated on the GPU (a compute pass moves it, a render pass draws
// it), on a thread of its own in step with the display.
//
// - A flow is a rope of sand: a few strands twisting around the path, with depth. It is drawn off the rim of one device and
//   runs once around the other. More speed = more grains, faster, thicker.
// - The pointer pushes grains aside; they spring back.
//
// The view hands over a `SandScene` about once a second; every number eases toward it, so nothing jumps.

struct SandScene {
    enum Style: Int { case flowing = 0, waiting, broken }
    /// Where a device stands, and the radius at which arriving sand circles it
    struct Node { var key: String, center = SIMD2<Float>(), ring: Float = 60 }
    struct Flow {
        var key: String
        var path: [SIMD2<Float>] = []         // from the middle of one device to the middle of the next
        var from = "", to = ""
        var via: Float = -1, gate: Float = 0  // where (0…1) it passes under the router, and that one's radius
        var mb: Float = 0
        var color = SIMD3<Float>(repeating: 1), alpha: Float = 1
        var dim = false, hot = false
        var style = Style.flowing
        var thin: Float = 1                   // the home's other traffic: fewer, greyer grains
    }
    /// The point of a device's ring that faces `p`: where flows leave and arrive
    static func edge(_ n: Node, toward p: SIMD2<Float>) -> SIMD2<Float> {
        let d = p - n.center
        return n.center + d / max(1e-3, simd_length(d)) * n.ring
    }
    var size = SIMD2<Float>(1, 1)
    var dark = true, motion = true
    var filled = false                        // new flows are there at once instead of pouring out (stills)
    var geometry = ""
    var nodes: [Node] = [], flows: [Flow] = []
}

extension NSColor {
    var flowRGB: SIMD3<Float> {
        guard let c = usingColorSpace(.sRGB) else { return SIMD3(repeating: 0.5) }
        return SIMD3(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
    }
}

final class SandRenderer: NSObject, @unchecked Sendable {
    let layer = CAMetalLayer()
    private let device: MTLDevice, queue: MTLCommandQueue
    private let flowKernel: MTLComputePipelineState, grains: MTLRenderPipelineState
    private let inFlight = DispatchSemaphore(value: 2)

    static let maxFlows = 12, grainsPerFlow = 40_000, maxNodes = 8, samples = 160
    private let flowState: MTLBuffer, drawn: MTLBuffer
    private let paths: [MTLBuffer]
    private var turn = 0
    private static var total: Int { maxFlows * grainsPerFlow }

    // Handed over by the main thread
    private let lock = NSLock()
    private var next = SandScene(), fresh = false
    private var pointer: SIMD2<Float>?

    // Render thread only
    private var scene = SandScene()
    private final class FlowS { var t: SandScene.Flow; let slot: Int; var mb: Float = 0, pace: Float = 0, alpha: Float = 1, dim: Float = 0, hot: Float = 0, color: SIMD3<Float>, gone = false, left: Double = 0, len: Float = 1, used: Float = 0, spare: Double = 0, path: [SIMD2<Float>], round: Float = 0
        /// How far the rope has turned and its thick and thin spots have moved: added up frame by frame, so a change of speed
        /// changes how fast they go on, not where they are
        var spin: Double = 0, drift: Double = 0
        init(_ f: SandScene.Flow, _ s: Int) { t = f; slot = s; color = f.color; path = f.path }
        /// How long the slowest grain is under way, the turn around the device included
        var trip: Double { Double((len + round) / (0.68 * max(12, pace))) } }
    private final class NodeS { var t: SandScene.Node; let slot: Int; var center: SIMD2<Float>, ring: Float
        init(_ n: SandScene.Node, _ s: Int) { t = n; slot = s; center = n.center; ring = n.ring } }
    private var flows: [String: FlowS] = [:], nodes: [String: NodeS] = [:]
    private var clock: Double = 0, push: Float = 0, at = SIMD2<Float>(-999, -999), lastAt = SIMD2<Float>(-999, -999), swipe = SIMD2<Float>()
    /// Parts of the flows' memory to wipe: no grain of an earlier flow turns up half-way in a new one
    private var wipes: [Range<Int>] = []
    /// 1 = every grain; less when the graphics chip is slow or busy (measured)
    private var density: Float = 1, tuned: Double = 0
    private var gpuMS: Double = 0

    init?(preferred: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let d = preferred, let q = d.makeCommandQueue(), let lib = try? d.makeLibrary(source: Self.shaders, options: nil),
              let kf = lib.makeFunction(name: "moveFlow"), let pf = try? d.makeComputePipelineState(function: kf) else { return nil }
        let p = MTLRenderPipelineDescriptor()
        p.vertexFunction = lib.makeFunction(name: "grainV"); p.fragmentFunction = lib.makeFunction(name: "grainF")
        let a = p.colorAttachments[0]!
        a.pixelFormat = .bgra8Unorm; a.isBlendingEnabled = true
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let r = try? d.makeRenderPipelineState(descriptor: p) else { return nil }
        guard let fs = d.makeBuffer(length: 32 * Self.maxFlows * Self.grainsPerFlow, options: .storageModePrivate),
              let dr = d.makeBuffer(length: 24 * Self.total, options: .storageModePrivate) else { return nil }
        var ps: [MTLBuffer] = []
        for _ in 0..<3 { if let b = d.makeBuffer(length: 16 * Self.maxFlows * Self.samples, options: .storageModeShared) { ps.append(b) } }
        guard ps.count == 3 else { return nil }
        device = d; queue = q; flowKernel = pf; grains = r; flowState = fs; drawn = dr; paths = ps
        super.init()
        if let cb = q.makeCommandBuffer(), let e = cb.makeBlitCommandEncoder() {
            e.fill(buffer: fs, range: 0..<fs.length, value: 0); e.endEncoding(); cb.commit()
        }
        layer.device = d; layer.pixelFormat = .bgra8Unorm; layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = false; layer.framebufferOnly = true; layer.maximumDrawableCount = 3; layer.allowsNextDrawableTimeout = true
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    }

    // MARK: From the main thread

    func show(_ s: SandScene) { lock.lock(); next = s; fresh = true; lock.unlock(); wake() }
    /// Where the pointer is on the card (nil: away). Taken up in the very next frame.
    func point(_ p: SIMD2<Float>?) { lock.lock(); pointer = p; lock.unlock(); wake() }

    // MARK: Clock: its own thread, in step with the display

    private var thread: Thread?
    private var link: AnyObject?
    private var timer: Timer?
    private var wanted: Double = 0            // frames per second, 0 = stopped
    private var running = false, rate = 0.0   // render thread
    private var lastFrame: Double = 0
    private var quiet = 0

    private final class Weak: NSObject { weak var r: SandRenderer?; init(_ r: SandRenderer) { self.r = r }
        @objc func step(_ l: AnyObject) { if #available(macOS 14.0, *), let l = l as? CADisplayLink { r?.frame(at: l.targetTimestamp) } }
    }

    /// Start, change speed or stop (0). `view` tells which display to follow.
    @MainActor func run(fps: Double, in view: NSView) {
        guard fps != wanted else { return }
        wanted = fps
        if thread == nil, fps > 0 {
            let t = Thread { [weak self] in
                Self.onTime()
                let rl = RunLoop.current
                rl.add(NSMachPort(), forMode: .default)
                while let s = self, !(s.thread?.isCancelled ?? true) { _ = s; autoreleasepool { _ = rl.run(mode: .default, before: Date(timeIntervalSinceNow: 1)) } }
            }
            t.name = "Gigaferry topology"; t.qualityOfService = .userInteractive
            thread = t
            t.start()
        }
        if link == nil, fps > 0, #available(macOS 14.0, *) {
            let l = view.displayLink(target: Weak(self), selector: #selector(Weak.step(_:)))
            l.isPaused = true
            link = l
            on { l.add(to: .current, forMode: .default) }
        }
        on { [self] in setRate(fps) }
    }
    /// Ask the scheduler for a short slice every frame (what audio threads do), so a busy machine delays the picture less
    private static func onTime() {
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        func ticks(_ ms: Double) -> UInt32 { UInt32(ms * 1e6 * Double(tb.denom) / Double(tb.numer)) }
        var pol = thread_time_constraint_policy_data_t(period: ticks(6), computation: ticks(0.8), constraint: ticks(3), preemptible: 1)
        let n = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &pol) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, n) }
        }
    }
    private func on(_ f: @escaping () -> Void) {
        guard let t = thread else { return }
        Block(f).perform(#selector(Block.go), on: t, with: nil, waitUntilDone: false)
    }
    private final class Block: NSObject { let f: () -> Void; init(_ f: @escaping () -> Void) { self.f = f }; @objc func go() { f() } }

    private func setRate(_ fps: Double) {       // render thread
        running = fps > 0; rate = fps
        lastFrame = 0; quiet = 0
        if #available(macOS 14.0, *), let l = link as? CADisplayLink {
            if fps > 0 { l.preferredFrameRateRange = CAFrameRateRange(minimum: Float(fps * 0.5), maximum: Float(fps), preferred: Float(fps)) }
            l.isPaused = fps <= 0
        } else {
            timer?.invalidate(); timer = nil
            guard fps > 0 else { return }
            let t = Timer(timeInterval: 1 / fps, repeats: true) { [weak self] _ in self?.frame(at: CACurrentMediaTime()) }
            RunLoop.current.add(t, forMode: .default); timer = t
        }
    }
    private static let restAfter = 240
    private func wake() { on { [self] in if running, quiet > Self.restAfter { quiet = 0; lastFrame = 0; if #available(macOS 14.0, *), let l = link as? CADisplayLink { l.isPaused = false } } } }

    /// The card is going away for good
    func shutdown() {
        if #available(macOS 14.0, *) { (link as? CADisplayLink)?.invalidate() }
        timer?.invalidate(); thread?.cancel(); link = nil
    }

    // Measured frame times (self-test and tuning)
    private var intervals: [Double] = []
    var frameIntervals: [Double] { lock.lock(); defer { lock.unlock() }; return intervals }
    var gpuMilliseconds: Double { lock.lock(); defer { lock.unlock() }; return gpuMS }
    /// Self-test: as if the card had been open this long
    func testClock(_ t: Double) { clock = t }
    func resetMeasure() { lock.lock(); intervals = []; lock.unlock() }

    private func frame(at time: Double) {
        guard running else { return }
        let dt = lastFrame > 0 ? time - lastFrame : 1 / 60
        if lastFrame > 0 { lock.lock(); if intervals.count > 4000 { intervals.removeFirst(2000) }; intervals.append(dt); lock.unlock() }
        lastFrame = time
        take()
        let moving = advance(min(0.05, max(0.001, dt)))
        quiet = moving ? 0 : quiet + 1
        if quiet > Self.restAfter { if #available(macOS 14.0, *), let l = link as? CADisplayLink { l.isPaused = true }; return }
        guard layer.drawableSize.width > 1, let d = layer.nextDrawable() else { return }
        draw(into: d.texture, dt: Float(min(0.05, max(0.001, dt)))) { $0.present(d) }
    }

    /// A still for screenshots, the self-test and films: `settle` seconds pass first, then `step`
    func image(scale: CGFloat, settle: Double = 0, step: Double = 0) -> CGImage? {
        take()
        let w = max(1, Int(CGFloat(scene.size.x) * scale)), h = max(1, Int(CGFloat(scene.size.y) * scale))
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        var left = settle, cb: MTLCommandBuffer?
        while left > 0 { _ = advance(1 / 60); cb = draw(into: tex, dt: 1 / 60) { _ in }; cb?.waitUntilCompleted(); left -= 1 / 60 }
        let dt = step > 0 ? step : 1 / 120
        _ = advance(dt)
        cb = draw(into: tex, dt: Float(dt)) { _ in }
        cb?.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        tex.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // Light has more colour than alpha; a CGImage can't: raise the alpha to the brightest channel
        for i in stride(from: 0, to: bytes.count, by: 4) { bytes[i + 3] = max(bytes[i + 3], bytes[i], bytes[i + 1], bytes[i + 2]) }
        guard let p = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: The next numbers

    private func take() {
        lock.lock()
        let s = fresh ? next : nil, p = pointer
        fresh = false
        lock.unlock()
        if let p { if push < 0.01 { lastAt = p }; at = p; push = 1 } else { push = 0 }
        guard let s else { return }
        let moved = s.geometry != scene.geometry
        scene = s
        var seen = Set<String>()
        for n in s.nodes {
            seen.insert(n.key)
            if let st = nodes[n.key] { st.t = n; if moved { st.center = n.center; st.ring = n.ring } }
            else if let slot = (0..<Self.maxNodes).first(where: { i in !nodes.values.contains { $0.slot == i } }) { nodes[n.key] = NodeS(n, slot) }
        }
        for k in nodes.keys where !seen.contains(k) && !flows.values.contains(where: { $0.t.to == k || $0.t.from == k }) { nodes[k] = nil }
        seen = []
        for f in s.flows {
            seen.insert(f.key)
            if let st = flows[f.key] { st.t = f; st.gone = false; st.left = 0 }
            else if let slot = (0..<Self.maxFlows).first(where: { i in !flows.values.contains { $0.slot == i } }) { flows[f.key] = FlowS(f, slot); wipes.append(slot * Self.grainsPerFlow..<(slot + 1) * Self.grainsPerFlow) }
            if let st = flows[f.key] { var l: Float = 0; for (a, b) in zip(f.path, f.path.dropFirst()) { l += simd_distance(a, b) }; st.len = max(1, l); st.round = (nodes[f.to]?.t.ring ?? 0) * 5.2; if moved || st.path.count != f.path.count { st.path = f.path } }
        }
        for (k, st) in flows where !seen.contains(k) && !st.gone {          // the last grains still run to the end
            _ = k; st.gone = true; st.left = st.t.style == .flowing ? min(16, st.trip) : 0.8
        }
    }

    /// One step in time; false when nothing on the card moves any more
    private func advance(_ dt: Double) -> Bool {
        clock += dt
        let still = !scene.motion
        func k(_ tau: Double) -> Float { still ? 1 : Float(1 - exp(-dt / tau)) }
        let slow = k(0.5), quick = k(0.25), touch = k(0.04)
        var moving = !still && (!flows.isEmpty || push > 0)
        func ease(_ v: inout Float, _ t: Float, _ a: Float, _ eps: Float = 0.002) { let d = t - v; if abs(d) < eps { v = t } else { v += d * a; moving = true } }
        for (key, f) in flows {
            let speed = f.t.style == .flowing ? Self.speed(f.t.mb) : f.t.style == .waiting ? 5 : 0
            if f.pace == 0 { f.pace = speed }
            if f.gone { f.left -= dt } else { ease(&f.mb, f.t.mb, slow, 0.02); ease(&f.pace, speed, slow, 0.05) }
            f.spin = (f.spin + dt * Double(0.5 + 0.9 * Self.load(f.mb))).truncatingRemainder(dividingBy: 2 * .pi); f.drift += dt * Double(f.pace)
            // Slots in use: grows at once, shrinks when the grains on their way have arrived
            let want = f.gone ? 0 : Self.grains(max(f.mb, f.t.style == .flowing ? 0 : 14)) * f.t.thin * density
            if want >= f.used { f.used = want; f.spare = 0 } else {
                f.spare += dt
                if f.spare > f.trip { wipes.append(f.slot * Self.grainsPerFlow + min(Self.grainsPerFlow - 1, Int(want) + 1)..<(f.slot + 1) * Self.grainsPerFlow); f.used = want; f.spare = 0 }
            }
            ease(&f.alpha, f.gone && f.left < 0.8 ? 0 : f.t.alpha, quick)
            ease(&f.dim, f.t.dim ? 1 : 0, touch); ease(&f.hot, f.t.hot ? 1 : 0, touch)
            f.color += (f.t.color - f.color) * slow
            // A neighbour joins or leaves: the rope moves over, it doesn't jump
            if f.path.count == f.t.path.count { let a = k(0.35); for i in f.path.indices { f.path[i] += (f.t.path[i] - f.path[i]) * a } }
            if f.gone, f.left < 0, f.alpha < 0.004 || still { flows[key] = nil }
        }
        for n in nodes.values { n.center += (n.t.center - n.center) * quick; n.ring += (n.t.ring - n.ring) * quick }
        // How fast the pointer sweeps: a quick swipe carries the sand along
        let v = push > 0 ? (at - lastAt) / Float(dt) : .zero
        swipe += (simd_clamp(v, SIMD2(repeating: -1400), SIMD2(repeating: 1400)) - swipe) * Float(1 - exp(-dt / 0.05)); lastAt = at
        // A slower graphics chip (or a busy one) gets less sand rather than fewer frames
        tuned += dt
        if tuned > 0.8, rate > 0 {
            tuned = 0
            lock.lock(); let load = gpuMS * rate / 1000; lock.unlock()
            if load > 0.55 { density = max(0.35, density * 0.85) } else if load < 0.42, density < 1 { density = min(1, density + 0.05) }
        }
        return moving
    }

    // MARK: Drawing

    private struct Frame { var size: SIMD2<Float>, time: Float, dt: Float; var pointer: SIMD2<Float>, swipe: SIMD2<Float>; var push: Float, dark: Float, motion: Float, filled: Float }
    private struct FlowU { var color = SIMD4<Float>(), a = SIMD4<Float>(), b = SIMD4<Float>(), c = SIMD4<Float>(), d = SIMD4<Float>() }

    /// How many grains a flow has, how fast they run (points/s) and how thick the rope is (points): all grow with the speed
    static func grains(_ mb: Float) -> Float { mb < 0.05 ? 0 : min(Float(grainsPerFlow), 2200 + 2500 * pow(mb, 0.44)) }
    static func load(_ mb: Float) -> Float { min(1, mb / 400) }
    static func speed(_ mb: Float) -> Float { 30 + 46 * log2(1 + mb / 9) }
    static func radius(_ mb: Float) -> Float { min(34, 4.5 + 1.55 * pow(mb, 0.42)) }

    @discardableResult
    private func draw(into tex: MTLTexture, dt: Float, then present: (MTLCommandBuffer) -> Void) -> MTLCommandBuffer? {
        inFlight.wait()
        let sem = inFlight
        guard let cb = queue.makeCommandBuffer() else { sem.signal(); return nil }
        cb.addCompletedHandler { [weak self] b in
            sem.signal()
            guard let s = self else { return }
            let ms = (b.gpuEndTime - b.gpuStartTime) * 1000
            s.lock.lock(); s.gpuMS += (ms - s.gpuMS) * 0.05; s.lock.unlock()
        }
        turn = (turn + 1) % 3
        let pb = paths[turn], ptr = pb.contents().bindMemory(to: SIMD4<Float>.self, capacity: Self.maxFlows * Self.samples)
        var fu = [FlowU](repeating: FlowU(), count: Self.maxFlows)
        for f in flows.values {
            resample(f, into: ptr + f.slot * Self.samples)
            let style = f.t.style, mb = max(f.mb, style == .flowing ? 0 : 14)
            fu[f.slot] = FlowU(color: SIMD4(f.color, f.alpha),
                               a: SIMD4(f.gone ? 0 : min(Self.grains(mb) * f.t.thin * density, f.used), f.pace, Self.radius(mb) * (f.t.thin < 1 ? 0.75 : 1), f.len),
                               b: SIMD4(Float(nodes[f.t.from]?.slot ?? -1), Float(nodes[f.t.to]?.slot ?? -1), f.t.via, Float(style.rawValue)),
                               c: SIMD4(f.dim, f.hot, f.t.gate, Self.load(mb)), d: SIMD4(Float(f.spin), Float(f.drift.truncatingRemainder(dividingBy: 4e6)), 0, 0))
        }
        var nu = [SIMD4<Float>](repeating: .zero, count: Self.maxNodes)
        for n in nodes.values { nu[n.slot] = SIMD4(n.center.x, n.center.y, n.ring, 0) }
        var fr = Frame(size: scene.size, time: Float(clock.truncatingRemainder(dividingBy: 4000)), dt: dt, pointer: at, swipe: swipe, push: push, dark: scene.dark ? 1 : 0, motion: scene.motion ? 1 : 0, filled: scene.filled ? 1 : 0)

        if !wipes.isEmpty, let e = cb.makeBlitCommandEncoder() {
            for w in wipes { e.fill(buffer: flowState, range: w.lowerBound * 32..<w.upperBound * 32, value: 0) }
            e.endEncoding(); wipes = []
        }
        if let e = cb.makeComputeCommandEncoder() {
            e.setBytes(&fr, length: MemoryLayout<Frame>.stride, index: 0)
            e.setBytes(&fu, length: MemoryLayout<FlowU>.stride * Self.maxFlows, index: 1)
            e.setBytes(&nu, length: 16 * Self.maxNodes, index: 2)
            e.setBuffer(pb, offset: 0, index: 3)
            e.setBuffer(flowState, offset: 0, index: 5); e.setBuffer(drawn, offset: 0, index: 6)
            // Only the grains there are
            e.setComputePipelineState(flowKernel)
            for f in flows.values { run(e, flowKernel, UInt32(f.slot * Self.grainsPerFlow), slots(f)) }
            e.endEncoding()
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let e = cb.makeRenderCommandEncoder(descriptor: pass) {
            e.setRenderPipelineState(grains)
            e.setVertexBuffer(drawn, offset: 0, index: 0); e.setVertexBytes(&fr, length: MemoryLayout<Frame>.stride, index: 1)
            e.setFragmentBytes(&fr, length: MemoryLayout<Frame>.stride, index: 1)
            for f in flows.values.sorted(by: { $0.slot < $1.slot }) where slots(f) > 0 { e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: slots(f), baseInstance: f.slot * Self.grainsPerFlow) }
            e.endEncoding()
        }
        present(cb)
        cb.commit()
        return cb
    }

    private func slots(_ f: FlowS) -> Int { min(Self.grainsPerFlow, Int(f.used) + 1) }
    private func run(_ e: MTLComputeCommandEncoder, _ k: MTLComputePipelineState, _ base: UInt32, _ n: Int) {
        guard n > 0 else { return }
        var b = base
        e.setBytes(&b, length: 4, index: 8)
        e.dispatchThreads(MTLSize(width: n, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: min(512, k.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
    }

    /// The path as evenly spaced points with their sideways direction
    private func resample(_ f: FlowS, into out: UnsafeMutablePointer<SIMD4<Float>>) {
        let p = f.path, n = Self.samples
        guard p.count > 1 else { return }
        var cum: [Float] = [0]
        for i in 1..<p.count { cum.append(cum[i - 1] + simd_distance(p[i], p[i - 1])) }
        let total = max(1e-3, cum[p.count - 1])
        var j = 1
        for i in 0..<n {
            let s = Float(i) / Float(n - 1) * total
            while j < p.count - 1, cum[j] < s { j += 1 }
            let t = (s - cum[j - 1]) / max(1e-4, cum[j] - cum[j - 1]), q = p[j - 1] + (p[j] - p[j - 1]) * t
            let a = p[max(0, j - 2)], b = p[min(p.count - 1, j + 1)], d = simd_normalize(b - a + SIMD2(1e-5, 0))
            out[i] = SIMD4(q.x, q.y, -d.y, d.x)
        }
    }

    // MARK: Shaders (compiled when the card is first shown; no Xcode needed to build the app)

    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;
    constant uint PER_FLOW = \(grainsPerFlow), SAMPLES = \(samples);
    struct Frame { float2 size; float time, dt; float2 pointer, swipe; float push, dark, motion, filled; };
    struct FlowU { float4 color, a, b, c, d; };
    struct Grain { float4 a, b; };                      // a: along, angle, distance, round · b: pushed aside by, and its speed
    struct Drawn { float2 p, v; float size; uint c; };         // c: colour and alpha, 8 bits each

    static uint mixb(uint x) { x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16; return x; }
    static float rnd(uint a, uint b) { return float(mixb(a * 747796405u + b * 2891336453u + 1u) & 0xffffffu) / 16777215.0; }
    static float2 hash2(float2 p) { uint h = mixb(uint(int(p.x) + 4096) * 73856093u ^ uint(int(p.y) + 4096) * 19349663u); return float2(h & 0xffffu, h >> 16) / 32767.5 - 1; }
    static float noise(float2 p) {
        float2 i = floor(p), f = fract(p), u = f * f * f * (f * (f * 6 - 15) + 10);
        return mix(mix(dot(hash2(i), f), dot(hash2(i + float2(1, 0)), f - float2(1, 0)), u.x), mix(dot(hash2(i + float2(0, 1)), f - float2(0, 1)), dot(hash2(i + float2(1, 1)), f - float2(1, 1)), u.x), u.y);
    }
    /// A swirling drift without sources or sinks: sand eddies, it doesn't pile up
    static float2 curl(float2 p) { const float e = 0.12; return float2(noise(p + float2(0, e)) - noise(p - float2(0, e)), noise(p - float2(e, 0)) - noise(p + float2(e, 0))) / (2 * e); }

    /// The pointer's hand in the sand: pushes outward, drags along, then a spring brings each grain home
    static void hand(thread float4& b, float2 at, constant Frame& F, float reach, float stiff) {
        float2 d = b.xy, v = b.zw, f = -stiff * d - 2 * sqrt(stiff) * 0.72 * v;
        if (F.push > 0.5) {
            float2 r = at + d - F.pointer; float l = length(r), k = saturate(1 - l / reach); k = k * k;
            f += k * (r / max(l, 0.5) * 5200 + F.swipe * 9);
        }
        v += f * F.dt; d += v * F.dt;
        b = float4(d, v);
    }

    kernel void moveFlow(uint at0 [[thread_position_in_grid]], constant uint& base [[buffer(8)]], constant Frame& F [[buffer(0)]], constant FlowU* U [[buffer(1)]], constant float4* NS [[buffer(2)]],     // devices: middle, ring
                         const device float4* path [[buffer(3)]], device Grain* G [[buffer(5)]], device Drawn* out [[buffer(6)]]) {
        uint id = base + at0, fl = id / PER_FLOW, j = id % PER_FLOW;
        constant FlowU& f = U[fl];
        Drawn o; o.p = float2(-9e3); o.v = 0; o.size = 0; o.c = 0;
        Grain g = G[id];
        if (f.color.a < 0.003) { G[id].a = 0; G[id].b = 0; out[id] = o; return; }
        bool wanted = float(j) < f.a.x, still = F.motion < 0.5;
        float len = f.a.w, R = f.a.z; int style = int(f.b.w + 0.5), to = int(f.b.y);
        float ring = to >= 0 ? NS[to].z : 0, orbit = to >= 0 && style == 0 ? ring * 5.2 / len : 0, whole = 1 + orbit;
        if (g.a.w == 0) {                                   // not on its way: start, spread over one trip, so a new flow pours out
            if (!wanted) { out[id] = o; return; }
            g.a = float4((still || style != 0 || F.filled > 0.5 ? rnd(id, 1u) : rnd(id, 1u) - 1) * whole, 0, 0, 1); g.b = 0;
        }
        uint life = uint(g.a.w);
        float r01 = sqrt(mix(0.02, 1.0, rnd(id + life * 131071u, 4u)));
        // Two thirds of the grains keep to one of a few strands, the rest is loose
        float strands = 4, pick = floor(rnd(id, 5u) * strands), loose = step(0.66, rnd(id, 6u));
        float spread = rnd(id + life * 7u, 7u) + rnd(id, 8u) + rnd(id + life, 9u) - 1.5;
        float ang = mix((pick + spread * 0.34) / strands, rnd(id + life * 3u, 10u), loose) * 6.2831853;
        r01 = mix(0.74 + 0.42 * (rnd(id + life, 11u) - 0.5), r01 * r01 * 1.45, loose);
        // Like water in a pipe: quickest in the middle
        float pace = f.a.y * (1.16 - 0.30 * min(1.0, r01 * r01)) * (0.86 + 0.28 * rnd(id, 12u));
        if (!still) g.a.x += pace * F.dt / len;
        if (g.a.x >= whole) {                               // there: go again, or not when there is less to carry now
            if (!wanted) { G[id].a = 0; G[id].b = 0; out[id] = o; return; }
            g.a.x = fmod(g.a.x - whole, whole); g.a.w = float((life % 4000u) + 1u);
        }
        if (g.a.x < 0) { G[id] = g; out[id] = o; return; }
        float u = min(g.a.x, 1.0), w = saturate((g.a.x - 1) / max(orbit, 1e-4)), s = u * len;

        float x = u * float(SAMPLES - 1); uint i0 = min(uint(x), SAMPLES - 2u);
        float4 q = mix(path[fl * SAMPLES + i0], path[fl * SAMPLES + i0 + 1u], x - float(i0));
        float2 n = normalize(q.zw + 1e-5), tan = float2(n.y, -n.x);
        float open = smoothstep(0.0, 0.22, u) * (1 - smoothstep(0.80, 1.0, u));
        if (f.b.z > 0) open = min(open, mix(0.30, 1.0, smoothstep(f.c.z, f.c.z + 70, abs(u - f.b.z) * len)));      // under the router
        float rr = R * mix(0.40, 1.0, open) * r01;
        float turn = ang + s / mix(190.0, 120.0, f.c.w) * 3.1415927 - f.d.x;
        float side = cos(turn), depth = sin(turn);
        float2 at = q.xy + n * side * rr;
        at += curl(at * 0.011 + float2(0, F.time * 0.12)) * (1.4 + R * 0.22) * open;
        float away = 1;

        int from = int(f.b.x);
        if (from >= 0) {                                    // drawn off an arc of the rim of the device it leaves
            float4 N = NS[from]; float k = 1 - smoothstep(0.0, clamp(N.z * 0.95 / len, 0.05, 0.36), u);
            if (k > 0) {
                float2 d = q.xy - N.xy; float a = atan2(d.y, d.x) + (rnd(id + life * 977u, 13u) + rnd(id + life * 31u, 14u) - 1) * 1.25;
                float r = N.z + (rnd(id + life, 21u) - 0.5) * (3 + R * 0.35);
                at = mix(at, N.xy + float2(cos(a), sin(a)) * r, k * k * (3 - 2 * k)); depth = mix(depth, 0.2, k);
            }
            away *= smoothstep(0.0, 14.0, s);
        }
        if (to >= 0 && g.a.x > 1) {                         // once around the rim of the device it reaches, some left, some right
            float4 N = NS[to]; float2 rel = at - N.xy; float a0 = atan2(rel.y, rel.x), r0 = length(rel), dir = rnd(id, 17u) < 0.5 ? -1 : 1;
            float a = a0 + dir * 5.2 * w * (0.72 + 0.48 * rnd(id + life, 18u)), wide = rnd(id + life, 19u) + rnd(id + life, 20u) - 1;
            float rad = mix(r0, N.z + wide * (2.6 + R * 0.24) + 1.2 * sin(a * 3 + F.time * 0.9), smoothstep(0.0, 0.16, w));
            at = N.xy + float2(cos(a), sin(a)) * rad; tan = float2(-sin(a), cos(a)) * dir; depth = mix(depth, 0.35 - 0.6 * abs(wide), smoothstep(0.0, 0.2, w));
            away *= 1 - smoothstep(0.50, 1.0, w);
        }
        if (from < 0) away *= smoothstep(0.0, 0.14, u);          // out of the open internet, or back into it
        if (to < 0) away *= 1 - smoothstep(0.86, 1.0, u);
        if (style == 2) away *= smoothstep(0.02, 0.09, abs(u - 0.5));

        float4 b = g.b; hand(b, at, F, 74, 60); g.b = b;
        G[id] = g;

        float nearer = depth * 0.5 + 0.5, spark = pow(rnd(id + life * 5u, 15u), 9.0);
        float clump = 0.70 + 0.55 * smoothstep(-0.25, 0.45, noise(float2((s - f.d.y) * 0.016, float(fl) * 9.1 + side * 0.8)));
        float3 c = f.color.rgb;
        c = F.dark > 0.5 ? mix(c * (0.55 + 0.45 * nearer), float3(1), 0.04 * nearer + 0.45 * spark) : c * (1.10 - 0.28 * nearer);
        float bright = (0.22 + 0.78 * nearer) * clump * mix(0.70, 1.0, rnd(id, 16u));
        if (style == 1) bright *= 0.62 + 0.38 * sin(F.time * 1.6 + s * 0.02);
        float alpha = saturate(f.color.a * away * bright * (1 - 0.86 * f.c.x) * (1 + 0.25 * f.c.y));
        o.p = at + b.xy; o.v = tan * pace * (still ? 0 : 1) + b.zw;
        o.size = 0.27 + 0.19 * nearer + 0.34 * spark;
        o.c = pack_float_to_unorm4x8(float4(saturate(c), alpha));
        out[id] = o;
    }

    struct VO { float4 pos [[position]]; float2 uv; float2 half_ [[flat]]; float3 c [[flat]]; float a [[flat]]; };
    vertex VO grainV(uint i [[vertex_id]], uint id [[instance_id]], const device Drawn* D [[buffer(0)]], constant Frame& F [[buffer(1)]]) {
        Drawn d = D[id]; VO o;
        float4 col = unpack_unorm4x8_to_float(d.c); float a = col.a, r = d.size;
        if (a <= 0.004) { o.pos = float4(2, 2, 0, 1); o.uv = 0; o.half_ = 1; o.c = 0; o.a = 0; return o; }
        // Moving grains are drawn as long as the shutter is open: speed reads as a streak, not as dots jumping
        float v = length(d.v), streak = min(v * 0.0045, 3.6); float2 dir = v > 1 ? d.v / v : float2(1, 0), side = float2(-dir.y, dir.x);
        float2 h = float2(r + streak * 0.5, r) + 0.7, c = float2(i & 1 ? 1 : -1, i & 2 ? 1 : -1) * h;
        float2 p = d.p - dir * streak * 0.5 + dir * c.x + side * c.y;
        o.pos = float4(p.x / F.size.x * 2 - 1, 1 - p.y / F.size.y * 2, 0, 1);
        o.uv = c; o.half_ = float2(streak * 0.5, r);
        float thin = mix(1.0, 0.62, saturate(streak / 3.6));
        o.c = col.rgb * a * thin; o.a = a * thin; return o;
    }
    fragment float4 grainF(VO in [[stage_in]], constant Frame& F [[buffer(1)]]) {
        float2 q = float2(max(0.0, abs(in.uv.x) - in.half_.x), in.uv.y);
        float d = length(q), m = 1 - smoothstep(in.half_.y - 0.45, in.half_.y + 0.45, d);
        m *= mix(1.0, 0.35 + 0.65 * smoothstep(-in.half_.x - in.half_.y, in.half_.x, in.uv.x), saturate(in.half_.x / 2));      // the tail thins out
        return float4(in.c * m, in.a * m * 1.0);
    }
    """
}
