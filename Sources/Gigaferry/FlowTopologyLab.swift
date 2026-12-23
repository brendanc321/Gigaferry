import AppKit

// Measuring and looking at the topology card's motion (test data folder only, with GIGAFERRY_NAS_DEMO):
// GIGAFERRY_TOPO_LAB=<folder> shows the speed page in a real window, measures the time between frames for
// GIGAFERRY_TOPO_SECONDS (8) while the numbers change every second as usual, then writes
// GIGAFERRY_TOPO_FRAMES (0) frames of the card at 60 fps as PNGs (for a film; GIGAFERRY_TOPO_MOUSE=1 sweeps the mouse
// through the sand, GIGAFERRY_TOPO_FROM is the demo's second it starts at). GIGAFERRY_TOPO_WIDTH is the window's width (1300). Prints TOPO_LAB …, then quits.
@MainActor
enum FlowTopologyLab {
    static func run(dir: String, root: RootSplitVC, window: NSWindow?, engine: QueueEngine) {
        let env = ProcessInfo.processInfo.environment
        let secs = Double(env["GIGAFERRY_TOPO_SECONDS"] ?? "") ?? 8, frames = Int(env["GIGAFERRY_TOPO_FRAMES"] ?? "") ?? 0
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        Task { @MainActor in
            root.selectSection(.speedtest)
            window?.setContentSize(NSSize(width: Double(env["GIGAFERRY_TOPO_WIDTH"] ?? "") ?? 1300, height: 1000))
            window?.orderFrontRegardless()
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let vc = root.currentVC as? SpeedTestVC, let r = vc.testTopology.testRenderer else { out("TOPO_LAB no renderer"); exit(1) }
            let card = vc.testTopology
            r.resetMeasure()
            try? await Task.sleep(nanoseconds: UInt64(secs * 1e9))
            let iv = r.frameIntervals.sorted()
            if iv.count > 10 {
                let mean = iv.reduce(0, +) / Double(iv.count), med = iv[iv.count / 2]
                let late = iv.filter { $0 > med * 1.5 }.count
                out(String(format: "TOPO_LAB gpu=%.2fms display=%dHz pace=%@ frames=%d fps=%.1f median=%.2fms p99=%.2fms worst=%.2fms late=%d", r.gpuMilliseconds, window?.screen?.maximumFramesPerSecond ?? 0, "\(card.pace)",
                           iv.count, 1 / mean, med * 1000, iv[Int(Double(iv.count) * 0.99)] * 1000, iv.last! * 1000, late))
            } else { out("TOPO_LAB too few frames: \(iv.count) (window hidden?)") }
            if frames > 0 {
                let first = Int(env["GIGAFERRY_TOPO_FROM"] ?? "") ?? 10
                FlowMonitor.shared.demoHeld = true; FlowMonitor.shared.showDemo(first)
                r.run(fps: 0, in: card)
                try? await Task.sleep(nanoseconds: 400_000_000)
                let size = card.bounds.size, sc: CGFloat = 2
                // As on screen: the stage, the sand, then icons and words
                var stage: CGImage?, words: CGImage?
                func shot(_ v: NSView) -> CGImage? { guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }; v.cacheDisplay(in: v.bounds, to: rep); return rep.cgImage }
                for i in 0..<frames {
                    if i % 60 == 0 {        // the next second of the demo, then the card's still parts
                        FlowMonitor.shared.showDemo(first + i / 60)
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        r.run(fps: 0, in: card)
                        card.displayIfNeeded()
                        let top = vc.testTopology.testOverlay
                        words = shot(top); top.isHidden = true; stage = shot(card); top.isHidden = false
                    }
                    if env["GIGAFERRY_TOPO_MOUSE"] != nil {      // the mouse sweeps through the sand between Mac and NAS
                        let t = Double(i % 600) / 60 - 2, w = Double(size.width), h = Double(size.height)
                        r.point(t > 0 && t < 2.6 ? SIMD2(Float(w * (0.36 + 0.13 * t)), Float(h * (0.83 + 0.03 * sin(t * 4)))) : nil)
                    }
                    guard let light = r.image(scale: sc, settle: i == 0 ? 6 : 0, step: 1 / 60),
                          let c = CGContext(data: nil, width: Int(size.width * sc), height: Int(size.height * sc), bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                    let box = CGRect(x: 0, y: 0, width: c.width, height: c.height)
                    c.setFillColor(CGColor(srgbRed: 0.11, green: 0.115, blue: 0.12, alpha: 1)); c.fill(box)
                    for part in [stage, light, words] { if let part { c.draw(part, in: box) } }
                    if let img = c.makeImage() {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(format: "%@/f%05d.png", dir, i)))
                    }
                }
                out("TOPO_LAB wrote \(frames) frames \(Int(size.width * sc))x\(Int(size.height * sc))")
            }
            engine.shutdown()
            exit(0)
        }
    }
    private static func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
}
