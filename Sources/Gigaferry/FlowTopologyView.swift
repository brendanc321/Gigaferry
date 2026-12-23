import AppKit
import QuartzCore
import simd

// The topology card of the speed page: the home's devices as plain icons, and sand streaming between them (SandRenderer.swift):
// the sand is the traffic, nothing else is made of it.
// The internet comes in through the router; NAS and Mac stand below it. Every internet path crosses the router (cloud →
// router → NAS); a copy made through this Mac (cloud → Mac → NAS) lands on the Mac and sets off again, in amber. With a
// direct cable between the Mac and the NAS (NASRoutes), their traffic runs along the bottom and doesn't touch the router.
//
// Three layers: a plain stage, the sand (GPU, on its own thread, which eases every value between samples), and on top the
// icons, words and numbers (Core Graphics, about once a second). The mouse pushes the sand aside; what it's on stays lit, the
// rest dims, and details show at once (HoverCard).

enum FlowFormat {
    /// The unit the speed page uses (MB/s or Mbps), remembered
    static var bits: Bool {
        get { Prefs.string(forKey: "cf.speedUnit") == "bits" }
        set { Prefs.set(newValue ? "bits" : "bytes", forKey: "cf.speedUnit") }
    }
    /// Colour by load (heat ramp) instead of by direction, remembered
    static var byLoad: Bool {
        get { Prefs.string(forKey: "cf.flowColors") == "load" }
        set { Prefs.set(newValue ? "load" : "direction", forKey: "cf.flowColors") }
    }
    /// "All traffic" (whole home, default) or "Gigaferry only", remembered
    static var allTraffic: Bool {
        get { Prefs.string(forKey: "cf.flowView") != "gigaferry" }
        set { Prefs.set(newValue ? "all" : "gigaferry", forKey: "cf.flowView") }
    }
    static func rate(_ bps: Double, bits: Bool = FlowFormat.bits) -> String { bits ? Format.bits(bps) : Format.speed(bps) }
    static func other(_ bps: Double, bits: Bool = FlowFormat.bits) -> String { bits ? Format.speed(bps) : Format.bits(bps) }
    /// The topology's short form: "112 MB/s", "24.7 MB/s", "899 Mbps", "1.12 Gbps"
    static func short(_ bps: Double, bits: Bool) -> String {
        let mb = bps / 1_000_000
        if bits {
            let v = mb * 8
            return v >= 1000 ? String(format: "%.2f Gbps", v / 1000) : String(format: v >= 100 ? "%.0f Mbps" : "%.1f Mbps", v)
        }
        return String(format: mb >= 100 ? "%.0f MB/s" : "%.1f MB/s", mb)
    }
    /// Just the number in the current unit ("108", "1.12G")
    static func num(_ bps: Double, bits: Bool) -> String {
        let mb = bps / 1_000_000
        if bits { let v = mb * 8; return v >= 1000 ? String(format: "%.2fG", v / 1000) : String(format: v >= 100 ? "%.0f" : "%.1f", v) }
        return String(format: mb >= 100 ? "%.0f" : "%.1f", mb)
    }
    /// A link rate: "1 Gbps", "2.5 Gbps", "866 Mbps"
    static func link(mbps: Double) -> String {
        mbps >= 1000 ? (mbps.truncatingRemainder(dividingBy: 1000) == 0 ? String(format: "%.0f Gbps", mbps / 1000) : String(format: "%.1f Gbps", mbps / 1000))
                     : String(format: "%.0f Mbps", mbps)
    }

    /// Node names in the app's language ("google>nas via mac" → "Google Drive → NAS (through this Mac)")
    static func nodeName(_ id: String, state: FlowMonitor.State) -> String {
        switch id {
        case "google": return "Google Drive"
        case "nas": return state.nasName.isEmpty ? "NAS" : state.nasName
        case "mac": return L("这台 Mac", "This Mac")
        case "router": return L("路由器", "Router")
        case "other", "inet": return id == "inet" ? L("公网", "Internet") : L("其他设备", "Other devices")
        default:
            if let c = state.clouds.first(where: { $0.id == id }) { return c.name }
            if id.hasPrefix("remote:") { return String(id.dropFirst(7)) }
            return state.otherMacs.first { $0.id == id }?.name ?? L("另一台 Mac", "Another Mac")
        }
    }
    static func linkName(_ l: FlowLink, state: FlowMonitor.State) -> String {
        let base = nodeName(l.from, state: state) + " → " + nodeName(l.to, state: state)
        return l.via == "mac" ? L("\(base)（经过这台 Mac）", "\(base) (through this Mac)") : base
    }
}

/// Colours of the topology
enum FlowColors {
    private static func hex(_ h: UInt32) -> (CGFloat, CGFloat, CGFloat) { (CGFloat(h >> 16 & 255) / 255, CGFloat(h >> 8 & 255) / 255, CGFloat(h & 255) / 255) }
    static func c(_ h: UInt32, _ a: CGFloat = 1) -> NSColor { let (r, g, b) = hex(h); return NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
    static func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> NSColor {
        let (r1, g1, b1) = hex(a), (r2, g2, b2) = hex(b), t = max(0, min(1, t))
        return NSColor(srgbRed: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t, alpha: 1)
    }
    static func bad(_ dark: Bool) -> NSColor { c(dark ? 0xff5a4a : 0xd93a25) }
    static func text(_ dark: Bool) -> NSColor { c(dark ? 0xeef1f3 : 0x101113) }
    static func muted(_ dark: Bool) -> NSColor { c(dark ? 0x98a4ab : 0x5b656b) }
    static func panel(_ dark: Bool) -> NSColor { c(dark ? 0x131518 : 0xffffff) }
    /// What a device's icon stands on
    static func disc(_ dark: Bool, hot: Bool) -> NSColor { c(dark ? (hot ? 0x24292d : 0x171a1e) : (hot ? 0xeceff1 : 0xf8f9fa)) }
    /// The sand's own, calmer palette
    enum Sand { case down, up, relay, other, error }
    static func sand(_ s: Sand, _ dark: Bool) -> NSColor {
        switch s {
        case .down: return c(dark ? 0x6cd0c1 : 0x0f9a86)
        case .up: return c(dark ? 0xa0a9ea : 0x5159d2)
        case .relay: return c(dark ? 0xdba653 : 0xb97400)
        case .other: return c(dark ? 0x858e94 : 0x7a848b)
        case .error: return c(dark ? 0xe2695a : 0xd0402c)
        }
    }

    /// Quantised utilisation (keeps the colour / sprite caches small)
    static func q(_ u: Double) -> CGFloat { CGFloat((max(0, min(1.1, u)) * 25).rounded() / 25) }
    /// By load: blue → teal → lime → amber → red
    static func heat(_ u: Double, dark: Bool) -> NSColor {
        let stops: [(CGFloat, UInt32)] = dark ? [(0, 0x4d7cff), (0.35, 0x2ee3cc), (0.62, 0xb8f03c), (0.82, 0xffb54a), (1, 0xff4d3a)]
                                              : [(0, 0x2f62e0), (0.35, 0x0b9e92), (0.62, 0x6c9a00), (0.82, 0xc47a00), (1, 0xd4301c)]
        let t = min(1, q(u))
        for i in 1..<stops.count where t <= stops[i].0 {
            let (a, ca) = stops[i - 1], (b, cb) = stops[i]
            return mix(ca, cb, (t - a) / max(0.0001, b - a))
        }
        return c(stops.last!.1)
    }
    static func heatOf(_ u: Double, dark: Bool) -> NSColor { heat(0.3 + min(1, u) * 0.7, dark: dark) }
}

@MainActor
final class FlowTopologyView: NSView {
    /// Everything the card shows (speeds in bytes/s)
    struct Input {
        var state = FlowMonitor.State()
        var bits = false
        var byLoad = false
        var allTraffic = true
        var todayUploaded: Int64 = 0
        /// Capacity per lane key ("google>nas", "mac>nas", …) and "disk", from the speed tests; missing = never measured
        var capacity: [String: Double] = [:]
        /// A cable straight from this Mac to the NAS is in use
        var direct: Direct?
    }
    struct Direct: Equatable { var title: String; var mbps: Double?; var adapter: String? }

    static let laneKeys = ["google>nas", "nas>google", "google>mac", "mac>google", "mac>nas", "nas>mac"]
    /// Below this card width the stacked layout is used (cloud row, router, NAS + Mac side by side, other devices)
    static let narrowBelow: CGFloat = 760

    enum Role { case down, up, relay, other }
    /// One flow of the picture: a route of nodes (every hop to / from a cloud crosses the router)
    struct Flow {
        var key: String
        var route: [String]
        var roles: [Role]
        var mb: Double                    // MB/s
        var status: FlowMonitor.LaneStatus?
        var dock = false
        var isOther: Bool { roles.first == .other }
    }
    enum Icon { case cloud, router, nas, mac, laptop, screens }
    fileprivate struct Place { var c: CGPoint, r: CGFloat, icon: Icon }
    /// Sand from one device to the next (nil: the open internet, or the router itself)
    fileprivate struct Run { var key: String, flow: String, from: String?, to: String?, sids: [String], path: [SIMD2<Float>], via: Float }

    var compact = false { didSet { invalidateIntrinsicContentSize(); redraw() } }
    private var input = Input()
    private var dark = true
    private var flows: [Flow] = []
    private var places: [String: Place] = [:]
    private var segs: [String: [CGPoint]] = [:]
    private var runs: [Run] = []
    private var spots: [(Hover, CGRect)] = []          // labels and numbers the mouse can be on
    private var narrow = false
    private var k: CGFloat = 1
    private var cloudIDs: [String] = ["google"]
    private var signature = ""
    private var geoKey = ""
    private var otherShown = false
    private var hot: Hover?
    private let card = HoverCard()
    private let overlay = OverlayView()
    private let renderer = SandRenderer()
    private let movingView = FlowMetalView()
    private var stillKey = ""
    private var peakDay: [String: Double] = [:]
    private var autoWan = 12.5
    private var wasNarrow = false

    // Derived numbers (MB/s)
    private struct Derived {
        var wanG = (down: 0.0, up: 0.0)
        var wanW: (down: Double, up: Double)?
        var cloud: [String: (down: Double, up: Double)] = [:]
        var nasG = (rx: 0.0, tx: 0.0), macG = (rx: 0.0, tx: 0.0)
        var nasW = (rx: 0.0, tx: 0.0), macW = (rx: 0.0, tx: 0.0)
        var nasWhole = false, macWhole = false
        var other: (down: Double, up: Double)?
        var diskW = 0.0, diskR = 0.0
        /// The direct cable: Gigaferry's own part, and everything on that adapter
        var directG = (toNAS: 0.0, toMac: 0.0), directW = (toNAS: 0.0, toMac: 0.0)
    }
    private var D = Derived()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        translatesAutoresizingMaskIntoConstraints = false
        movingView.renderer = renderer
        for sub in [movingView, overlay] as [NSView] {
            sub.wantsLayer = true
            sub.frame = bounds
            sub.autoresizingMask = [.width, .height]
            addSubview(sub)
        }
        overlay.owner = self
        overlay.layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(card)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { renderer?.shutdown() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        let n = bounds.width > 0 && bounds.width < Self.narrowBelow
        return NSSize(width: NSView.noIntrinsicMetric, height: n ? (compact ? 540 : 590) : (compact ? 500 : 600))
    }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Words and numbers; the stage only when a way starts or stops being used. The sand gets new targets.
    private func redraw() {
        let still = "\(geoKey)|\(dark)|\(otherShown)|\(paired)|\(Set(runs.flatMap(\.sids)).sorted())"
        if still != stillKey || renderer == nil { stillKey = still; needsDisplay = true }
        overlay.needsDisplay = true
        pushScene()
    }
    /// Screenshots of the page can't see the GPU layer: draw a still of it under the text instead
    static let stills = isTestDataDir && ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT"] != nil && ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_WINDOW"] == nil
    private var mbits: Bool { input.bits }
    private func fmt(_ mb: Double) -> String { FlowFormat.short(mb * 1e6, bits: mbits) }
    private func num(_ mb: Double) -> String { FlowFormat.num(mb * 1e6, bits: mbits) }
    private func pct(_ u: Double) -> String { "\(Int((u * 100).rounded()))%" }

    // MARK: Data in

    func update(_ inp: Input) {
        input = inp
        let s = inp.state
        // Clouds on the top row: Google first, then up to two others with traffic or accounts
        var ids = ["google"]
        let busy = Set(s.links.flatMap { [$0.from, $0.to] }.filter { $0.hasPrefix("remote:") })
        for c in s.clouds where c.id != "google" && busy.contains(c.id) && ids.count < 3 { ids.append(c.id) }
        if ids != cloudIDs { cloudIDs = ids; geoKey = "" }
        flows = Self.flows(s, direct: inp.direct != nil)
        if (inp.direct != nil) != hasDirect { hasDirect = inp.direct != nil; geoKey = "" }
        derive()
        autoWan = max(autoWan, max(D.wanG.down, D.wanG.up) * 1.15, max(D.wanW?.down ?? 0, D.wanW?.up ?? 0) * 1.1)
        let o = (D.other?.down ?? 0) + (D.other?.up ?? 0)
        otherShown = inp.allTraffic && D.other != nil && (otherShown ? o > 4 : o > 5)
        for f in flows where !f.isOther { peakDay[f.key] = max(peakDay[f.key] ?? 0, f.mb) }
        let sig = flows.map { "\($0.key)=\(Int($0.mb * 10))\($0.status.map { "\($0)" } ?? "")" }.joined(separator: ",")
            + "|\(inp.bits)|\(inp.byLoad)|\(inp.allTraffic)|\(otherShown)|\(Int((D.wanW?.down ?? -1) * 10))|\(Int((D.wanW?.up ?? -1) * 10))"
            + "|\(Int(D.directW.toNAS * 10)),\(Int(D.directW.toMac * 10)),\(inp.direct?.title ?? "")"
            + "|\(Int(D.nasW.rx * 10)),\(Int(D.nasW.tx * 10)),\(Int(D.macW.rx * 10)),\(Int(D.macW.tx * 10))|\(s.nasPaired)\(s.nasReachable)|\(cloudIDs)|\(inp.todayUploaded / 1_000_000_000)"
        if sig != signature {
            signature = sig
            buildGeometry()
            redraw()
            setAccessibilityLabel(accessibilitySummary())
        }
    }

    /// Links of the monitor → flows with routes through the router
    /// `direct`: Mac ↔ NAS over a cable of their own instead of through the router
    static func flows(_ s: FlowMonitor.State, direct: Bool = false) -> [Flow] {
        var out: [Flow] = []
        func isCloud(_ id: String) -> Bool { id == "google" || id.hasPrefix("remote:") }
        var seen = Set<String>()
        for l in s.links where l.bps > 0 || l.jobs > 0 {
            let mb = l.bps / 1e6
            var f: Flow?
            if l.via == "mac", isCloud(l.from), l.to == "nas" {
                f = direct ? Flow(key: "relay:" + l.from, route: [l.from, "router", "mac", "nas"], roles: [.relay, .relay, .relay], mb: mb)
                           : Flow(key: "relay:" + l.from, route: [l.from, "router", "mac", "router", "nas"], roles: [.relay, .relay, .relay, .relay], mb: mb)
            } else if l.via == nil, isCloud(l.from), ["nas", "mac"].contains(l.to) {
                f = Flow(key: l.key, route: [l.from, "router", l.to], roles: [.down, .down], mb: mb, dock: l.dock)
            } else if l.via == nil, ["nas", "mac"].contains(l.from), isCloud(l.to) {
                f = Flow(key: l.key, route: [l.from, "router", l.to], roles: [.up, .up], mb: mb, dock: l.dock)
            } else if l.key == "mac>nas" {
                f = direct ? Flow(key: l.key, route: ["mac", "nas"], roles: [.down], mb: mb) : Flow(key: l.key, route: ["mac", "router", "nas"], roles: [.down, .down], mb: mb)
            } else if l.key == "nas>mac" {
                f = direct ? Flow(key: l.key, route: ["nas", "mac"], roles: [.up], mb: mb) : Flow(key: l.key, route: ["nas", "router", "mac"], roles: [.up, .up], mb: mb)
            }
            guard var x = f, !seen.contains(x.key) else { continue }
            x.status = nil
            seen.insert(x.key)
            out.append(x)
        }
        // Waiting / failing lanes (no bytes moving)
        for (k, st) in s.laneStates.sorted(by: { $0.key < $1.key }) where !seen.contains(k) {
            let p = k.split(separator: ">").map(String.init)
            guard p.count == 2 else { continue }
            let down = isCloud(p[0])
            out.append(Flow(key: k, route: [p[0], "router", p[1]], roles: [down ? .down : .up, down ? .down : .up], mb: 0, status: st))
        }
        for i in out.indices where out[i].mb <= 0.3 { if let st = s.laneStates[out[i].key] { out[i].status = st } }
        // Other devices (whole − Gigaferry)
        if let o = s.home.other {
            out.append(Flow(key: "other>", route: ["inet", "router", "other"], roles: [.other, .other], mb: o.down / 1e6))
            out.append(Flow(key: "<other", route: ["other", "router", "inet"], roles: [.other, .other], mb: o.up / 1e6))
        }
        return out
    }

    private func derive() {
        var d = Derived()
        func isCloud(_ id: String) -> Bool { id == "google" || id.hasPrefix("remote:") }
        for f in flows where !f.isOther && f.mb > 0 {
            let r = f.route, v = f.mb
            for i in 0..<(r.count - 1) {
                let a = r[i], b = r[i + 1]
                if isCloud(a) { d.wanG.down += v; d.cloud[a, default: (0, 0)].down += v }
                else if isCloud(b) { d.wanG.up += v; d.cloud[b, default: (0, 0)].up += v }
                else if a == "mac" && b == "nas" { d.directG.toNAS += v }
                else if a == "nas" && b == "mac" { d.directG.toMac += v }
                else if a == "router" { if b == "nas" { d.nasG.rx += v } else { d.macG.rx += v } }
                else { if a == "nas" { d.nasG.tx += v } else { d.macG.tx += v } }
            }
            if let ni = r.firstIndex(of: "nas") { if ni > 0 { d.diskW += v }; if ni < r.count - 1 { d.diskR += v } }
        }
        let s = input.state, h = s.home
        if let w = s.diskWrite { d.diskW = w / 1e6 }
        if let r = s.diskRead { d.diskR = r / 1e6 }
        if h.wholeAvailable { d.wanW = (h.wholeDown / 1e6, h.wholeUp / 1e6) }
        d.other = h.other.map { ($0.down / 1e6, $0.up / 1e6) }
        // The stations are about the port to the router: with a direct cable, that cable's adapters are counted apart
        let direct = input.direct
        if h.nasAvailable && h.nasScope != "container" && (h.nasRx > 0 || h.nasTx > 0) {
            var rx = h.nasRx, tx = h.nasTx
            if direct != nil, let up = h.nasIfaces.first(where: \.isDefault) { rx = up.rx; tx = up.tx }
            d.nasW = (max(rx / 1e6, d.nasG.rx), max(tx / 1e6, d.nasG.tx)); d.nasWhole = true
        } else { d.nasW = d.nasG }
        let nic = s.nic.filter { direct == nil || $0.name != direct?.adapter }
        d.directW = d.directG
        if let c = direct, let n = s.nic.first(where: { $0.name == c.adapter }) { d.directW = (max(n.tx / 1e6, d.directG.toNAS), max(n.rx / 1e6, d.directG.toMac)) }
        if !nic.isEmpty {
            d.macW = (max(nic.reduce(0) { $0 + $1.rx } / 1e6, d.macG.rx), max(nic.reduce(0) { $0 + $1.tx } / 1e6, d.macG.tx)); d.macWhole = true
        } else { d.macW = d.macG }
        D = d
    }

    // Capacities (MB/s)
    private func capOf(_ k: String) -> Double? { input.capacity[k].flatMap { $0 > 0 ? $0 / 1e6 : nil } }
    private var wanCap: (down: Double, up: Double, known: Bool) {
        let h = input.state.home
        if let d = h.wanCapDown { return (d / 1e6, (h.wanCapUp ?? d) / 1e6, true) }
        if let d = capOf("google>nas") ?? capOf("google>mac") { return (d, capOf("nas>google") ?? capOf("mac>google") ?? d, true) }
        return (autoWan, autoWan, false)
    }
    private var nasCap: (mb: Double, known: Bool) {
        if let l = input.state.home.nasLinkBps { return (l / 1e6, true) }
        if let c = capOf("mac>nas") ?? capOf("nas>mac") { return (c, true) }
        return (max(118, autoWan), false)
    }
    private var macNIC: NICRate? { input.state.nic.first { input.direct == nil || $0.name != input.direct?.adapter } ?? input.state.nic.first }
    private var directCap: Double { input.direct?.mbps.map { $0 / 8 } ?? 1250 }
    private var macHalf: Bool { macNIC?.kind == "wifi" }
    private var macCap: (mb: Double, known: Bool) {
        if let m = macNIC?.linkMbps, m > 0 { return (m / 8, true) }
        return (max(118, autoWan), false)
    }
    private var view_all: Bool { input.allTraffic }
    private var wanShown: (down: Double, up: Double, gDown: Double, gUp: Double, whole: Bool) {
        if view_all, let w = D.wanW { return (w.down, w.up, D.wanG.down, D.wanG.up, true) }
        return (D.wanG.down, D.wanG.up, D.wanG.down, D.wanG.up, false)
    }
    private func devShown(_ id: String) -> (rx: Double, tx: Double, u: Double, whole: Bool) {
        let isMac = id == "mac"
        let w = isMac ? D.macW : D.nasW, g = isMac ? D.macG : D.nasG
        let cap = isMac ? macCap.mb : nasCap.mb, half = isMac && macHalf
        let v = view_all ? w : g
        return (v.rx, v.tx, (half ? v.rx + v.tx : max(v.rx, v.tx)) / cap, view_all && (isMac ? D.macWhole : D.nasWhole))
    }
    private func segCap(_ sid: String) -> Double {
        sid == "direct" ? directCap : sid == "lan:nas" ? nasCap.mb : sid == "lan:mac" ? macCap.mb : wanCap.down
    }
    private func segUtil(_ sid: String) -> Double {
        if sid == "direct" { return max(D.directW.toNAS, D.directW.toMac) / directCap }
        if sid == "lan:nas" { return devShown("nas").u }
        if sid == "lan:mac" { return devShown("mac").u }
        if sid == "lan:other" { return ((D.other?.down ?? 0) + (D.other?.up ?? 0)) / wanCap.down }
        let w = wanShown; return max(w.down / wanCap.down, w.up / wanCap.up)
    }
    private func accessibilitySummary() -> String {
        let w = wanShown
        var parts = [L("公网下载 \(fmt(w.down))，上传 \(fmt(w.up))", "Internet down \(fmt(w.down)), up \(fmt(w.up))")]
        if w.whole { parts.append(L("其中 Gigaferry 下载 \(fmt(w.gDown))，上传 \(fmt(w.gUp))", "of which Gigaferry down \(fmt(w.gDown)), up \(fmt(w.gUp))")) }
        if D.nasG.rx + D.nasG.tx > 0.5 { parts.append(L("NAS 收 \(fmt(D.nasW.rx))，发 \(fmt(D.nasW.tx))", "NAS receives \(fmt(D.nasW.rx)), sends \(fmt(D.nasW.tx))")) }
        if flows.contains(where: { $0.key.hasPrefix("relay:") && $0.mb > 0.5 }) { parts.append(L("文件绕道经过 Mac", "files detour through this Mac")) }
        if otherShown, let o = D.other { parts.append(L("其他设备下载 \(fmt(o.down))", "other devices down \(fmt(o.down))")) }
        return parts.joined(separator: "; ")
    }

    // MARK: Layout: where the devices stand, and the ways between them

    /// Where sand circles a device: just outside its disc
    private func ring(_ id: String) -> CGFloat { places[id].map { $0.r + 6 * k } ?? 0 }
    private func edge(_ id: String, toward q: CGPoint) -> CGPoint {
        guard let p = places[id] else { return q }
        let dx = q.x - p.c.x, dy = q.y - p.c.y, l = max(1, hypot(dx, dy)), r = ring(id)
        return CGPoint(x: p.c.x + dx / l * r, y: p.c.y + dy / l * r)
    }

    private func makePlaces() {
        let W = bounds.width, H = bounds.height, n = cloudIDs.count
        narrow = W < Self.narrowBelow
        var P: [String: Place] = [:]
        func put(_ id: String, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ icon: Icon) { P[id] = Place(c: CGPoint(x: (W * x).rounded(), y: (H * y).rounded()), r: (r * k).rounded(), icon: icon) }
        let own: Icon = Self.isLaptop ? .laptop : .mac
        let nas = wantsWhole      // without one, this Mac stands under the router
        if narrow {
            k = max(0.68, min(1.1, W / 640))
            let xs: [CGFloat] = n == 1 ? [0.5] : n == 2 ? [0.3, 0.7] : [0.18, 0.5, 0.82]
            for (i, id) in cloudIDs.enumerated() { put(id, xs[i], 0.13, n == 1 ? 48 : 42, .cloud) }
            put("router", 0.5, 0.40, 32, .router); if nas { put("nas", 0.21, 0.70, 52, .nas) }; put("mac", nas ? 0.79 : 0.5, 0.70, 52, own); put("other", 0.885, 0.31, 24, .screens)
        } else {
            k = max(0.72, min(1.35, min(W / 850, H / 610)))
            let xs: [CGFloat] = n == 1 ? [0.5] : n == 2 ? [0.3, 0.66] : [0.2, 0.47, 0.74]
            for (i, id) in cloudIDs.enumerated() { put(id, xs[i], 0.155, n == 1 ? 58 : 50, .cloud) }
            put("router", 0.5, 0.455, 40, .router); if nas { put("nas", 0.205, 0.725, 66, .nas) }; put("mac", nas ? 0.795 : 0.5, 0.725, 66, own); put("other", 0.885, 0.355, 34, .screens)
        }
        places = P
    }

    static func bez(_ p: [CGPoint], _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u*u*u*p[0].x + 3*u*u*t*p[1].x + 3*u*t*t*p[2].x + t*t*t*p[3].x,
                       y: u*u*u*p[0].y + 3*u*u*t*p[1].y + 3*u*t*t*p[2].y + t*t*t*p[3].y)
    }
    static func nrm(_ p: [CGPoint], _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        var x = 3*u*u*(p[1].x - p[0].x) + 6*u*t*(p[2].x - p[1].x) + 3*t*t*(p[3].x - p[2].x)
        var y = 3*u*u*(p[1].y - p[0].y) + 6*u*t*(p[2].y - p[1].y) + 3*t*t*(p[3].y - p[2].y)
        var l = hypot(x, y)
        if l < 1e-6 { x = p[3].x - p[0].x; y = p[3].y - p[0].y; l = max(1, hypot(x, y)) }
        return CGPoint(x: -y / l, y: x / l)
    }
    private func cloudID(_ id: String) -> Bool { id == "google" || id.hasPrefix("remote:") }

    private func buildSegs() {
        segs = [:]
        guard let R = places["router"]?.c else { return }
        let gate = places["router"]!.r + 3 * k, top = CGPoint(x: R.x, y: R.y - gate)
        for id in cloudIDs {
            let a = edge(id, toward: CGPoint(x: places[id]?.c.x ?? 0, y: 9e3)), d = top.y - a.y
            segs["wan:" + id] = [a, CGPoint(x: a.x, y: a.y + d * 0.55), CGPoint(x: top.x, y: top.y - d * 0.55), top]
        }
        let up = (top.y - (places[cloudIDs[0]]?.c.y ?? 0)) * 0.5
        segs["inet"] = [CGPoint(x: top.x, y: top.y - up), CGPoint(x: top.x, y: top.y - up * 0.66), CGPoint(x: top.x, y: top.y - up * 0.33), top]
        for (id, side) in [("nas", CGFloat(-1)), ("mac", 1)] {
            guard let n = places[id] else { continue }
            let s = places["nas"] == nil ? 0 : side      // alone under the router: straight down
            // Out at the lower side of the router, in at the upper side of the device
            let a = CGPoint(x: R.x + s * gate * 0.56, y: R.y + gate * (s == 0 ? 1 : 0.83)), e = edge(id, toward: CGPoint(x: n.c.x - s * 110 * k, y: n.c.y - 130 * k)), d = e.y - a.y, w = abs(e.x - a.x)
            segs["lan:" + id] = [a, CGPoint(x: a.x + s * w * 0.20, y: a.y + d * 0.56), CGPoint(x: e.x - s * w * 0.30, y: e.y - d * 0.62), e]
        }
        if places["other"] != nil {
            let a = CGPoint(x: R.x + gate, y: R.y), e = edge("other", toward: CGPoint(x: R.x, y: R.y)), w = e.x - a.x
            segs["lan:other"] = [a, CGPoint(x: a.x + w * 0.34, y: a.y), CGPoint(x: a.x + w * 0.66, y: e.y), e]
        }
        if hasDirect, let n = places["nas"]?.c, let m = places["mac"]?.c {
            let a = edge("nas", toward: CGPoint(x: m.x, y: n.y + 60 * k)), b = edge("mac", toward: CGPoint(x: n.x, y: m.y + 60 * k)), w = b.x - a.x, sag = (narrow ? 40 : 52) * k
            segs["direct"] = [a, CGPoint(x: a.x + w * 0.30, y: a.y + sag), CGPoint(x: b.x - w * 0.30, y: b.y + sag), b]
        }
    }
    private var hasDirect = false

    /// A hop between two nodes → the segment it rides (rev = against the segment's drawing direction)
    private func segOf(_ a: String, _ b: String) -> (sid: String, rev: Bool) {
        if a == "nas" && b == "mac" { return ("direct", false) }
        if a == "mac" && b == "nas" { return ("direct", true) }
        if cloudID(a) { return ("wan:" + a, false) }
        if cloudID(b) { return ("wan:" + b, true) }
        if a == "inet" { return ("inet", false) }
        if b == "inet" { return ("inet", true) }
        return a == "router" ? ("lan:" + b, false) : ("lan:" + a, true)
    }
    private func active(_ f: Flow) -> Bool {
        if f.key.hasPrefix("rest:") { return true }
        return f.isOther ? otherShown && f.mb > 0.05 : (f.mb > 0.05 || f.status != nil)
    }
    /// Whole-home traffic on our cables that isn't Gigaferry's (a Finder copy to the NAS, say): grey sand
    private var rest: [Flow] {
        guard view_all, paired else { return [] }
        func f(_ k: String, _ r: [String], _ mb: Double) -> Flow? { mb > 3 ? Flow(key: "rest:" + k, route: r, roles: r.dropFirst().map { _ in .other }, mb: mb) : nil }
        var out = [hasDirect ? f("direct>nas", ["mac", "nas"], D.directW.toNAS - D.directG.toNAS) : nil, hasDirect ? f("direct>mac", ["nas", "mac"], D.directW.toMac - D.directG.toMac) : nil]
        if D.nasWhole { out += [f("nas.rx", ["router", "nas"], D.nasW.rx - D.nasG.rx), f("nas.tx", ["nas", "router"], D.nasW.tx - D.nasG.tx)] }
        if D.macWhole { out += [f("mac.rx", ["router", "mac"], D.macW.rx - D.macG.rx), f("mac.tx", ["mac", "router"], D.macW.tx - D.macG.tx)] }
        return out.compactMap { $0 }
    }

    /// Every flow becomes one run of sand per pair of devices: a detour through the Mac lands there, and sets off again
    private func buildGeometry() {
        let key = "\(Int(bounds.width))x\(Int(bounds.height))|\(cloudIDs)|\(hasDirect)"
        if key != geoKey { geoKey = key; makePlaces(); buildSegs() }
        let all = (flows + rest).filter { active($0) && (paired || !$0.route.contains("nas")) }
        // Side by side where several share a way: what goes one direction on one side, the other on the other
        var lanes: [String: [(id: String, rank: Int)]] = [:]
        for f in all {
            for i in 0..<(f.route.count - 1) {
                let s = segOf(f.route[i], f.route[i + 1]), wan = s.sid == "inet" || s.sid.hasPrefix("wan:")
                lanes[wan ? "wan" : s.sid, default: []].append((f.key + "|\(i)", (s.rev ? 10 : 0) + (f.isOther ? (s.rev ? 5 : -5) : 0)))
            }
        }
        var off: [String: CGFloat] = [:]
        for (sid, l) in lanes {
            // Many side by side move closer together: as wide as the router at most, and clear of the words
            let gap = min((sid == "direct" ? 34 : sid == "wan" ? 22 : 20) * k, (sid == "wan" ? 1.5 * (places["router"]?.r ?? 40) : 62 * k) / CGFloat(max(1, l.count - 1)))
            for (i, e) in l.sorted(by: { ($0.rank, $0.id) < ($1.rank, $1.id) }).enumerated() { off[e.id] = (CGFloat(i) - CGFloat(l.count - 1) / 2) * gap }
        }
        runs = []
        for f in all {
            var i = 0
            while i < f.route.count - 1 {
                let a = f.route[i]
                var pts: [SIMD2<Float>] = [], sids: [String] = [], turn: Int?
                repeat {
                    let s = segOf(f.route[i], f.route[i + 1])
                    guard let c = segs[s.sid] else { pts = []; i = f.route.count; break }
                    if !pts.isEmpty { turn = pts.count }
                    let o = off[f.key + "|\(i)"] ?? 0, bell = !(s.sid == "inet" || s.sid.hasPrefix("wan:"))
                    for q in 0...40 {
                        let t = CGFloat(q) / 40, tt = s.rev ? 1 - t : t, v = Self.bez(c, tt), n = Self.nrm(c, tt), w = o * (bell ? pow(max(0, sin(.pi * tt)), 0.7) : 1)
                        pts.append(SIMD2(Float(v.x + n.x * w), Float(v.y + n.y * w)))
                    }
                    sids.append(s.sid); i += 1
                } while i < f.route.count - 1 && f.route[i] == "router"
                guard pts.count > 1 else { break }
                var via: Float = -1
                if let turn {
                    var s: Float = 0, at: Float = 0
                    for q in 1..<pts.count { let d = simd_distance(pts[q], pts[q - 1]); if q == turn { at = s + d / 2 }; s += d }
                    via = at / max(1, s)
                }
                let b = f.route[min(i, f.route.count - 1)]
                func body(_ id: String) -> String? { id == "inet" || id == "router" ? nil : id }
                runs.append(Run(key: f.key + "|\(runs.count { $0.flow == f.key })", flow: f.key, from: body(a), to: body(b), sids: sids, path: pts, via: via))
            }
        }
    }
    private var paired: Bool { input.state.nasPaired }
    /// The whole home's numbers come from a NAS; without one there is nothing missing to point out
    private var wantsWhole: Bool { paired || NASLink.shared.isOffered }
    private func flow(_ key: String) -> Flow? { flows.first { $0.key == key } ?? rest.first { $0.key == key } }
    /// The narrowest place on a flow's way
    private func bottleneck(_ f: Flow) -> Double { runs.filter { $0.flow == f.key }.flatMap(\.sids).map(segCap).min() ?? wanCap.down }
    private func color(_ f: Flow) -> NSColor {
        switch f.status { case .error?: return FlowColors.sand(.error, dark); case .wait?: return FlowColors.sand(.relay, dark); case nil: break }
        if f.isOther { return FlowColors.sand(.other, dark) }
        if f.roles.first == .relay { return FlowColors.sand(.relay, dark) }
        if input.byLoad { return FlowColors.heat(runs.filter { $0.flow == f.key }.flatMap(\.sids).map(segUtil).max() ?? 0, dark: dark) }
        return FlowColors.sand(f.roles.first == .up ? .up : .down, dark)
    }

    override func layout() {
        super.layout()
        let n = bounds.width < Self.narrowBelow
        if n != wasNarrow { wasNarrow = n; invalidateIntrinsicContentSize() }
        let key = "\(Int(bounds.width))x\(Int(bounds.height))|\(cloudIDs)|\(hasDirect)"
        if key != geoKey { buildGeometry(); redraw() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        needsDisplay = true
        redraw()
    }

    // MARK: The still ground: a plain stage, and where a cable lies idle, a fine dotted line

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if places.isEmpty { buildGeometry() }
        ctx.addPath(chamferCGPath(bounds, 14)); ctx.setFillColor(FlowColors.panel(dark).cgColor); ctx.fillPath()
        let used = Set(runs.flatMap(\.sids))
        ctx.setLineWidth(1); ctx.setLineCap(.round); ctx.setLineDash(phase: 0, lengths: [0.5, 5])
        for (sid, c) in segs where !used.contains(sid) && sid != "inet" {
            if sid == "lan:other" && !otherShown || sid == "direct" && !paired { continue }
            ctx.setStrokeColor(FlowColors.muted(dark).withAlphaComponent((dark ? 0.42 : 0.5) * (sid == "lan:nas" && !paired ? 0.5 : 1)).cgColor)
            ctx.move(to: c[0]); ctx.addCurve(to: c[3], control1: c[1], control2: c[2]); ctx.strokePath()
        }
        ctx.setLineDash(phase: 0, lengths: [])
        guard renderer == nil else { return }
        // No GPU (some virtual machines): plain lines
        for r in runs {
            guard let f = flow(r.flow) else { continue }
            ctx.setStrokeColor(color(f).cgColor); ctx.setLineWidth(CGFloat(1.5 + 1.4 * log2(1 + f.mb / 20)))
            ctx.addLines(between: r.path.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }); ctx.strokePath()
        }
    }

    // MARK: The devices: a disc and a line icon, above the sand

    /// Icons of our own on a 24-point grid, all drawn with the same fine line
    static func iconPath(_ i: Icon) -> CGPath {
        let p = CGMutablePath()
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: CGFloat) { p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerWidth: c, cornerHeight: c) }
        func l(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) { p.move(to: CGPoint(x: x0, y: y0)); p.addLine(to: CGPoint(x: x1, y: y1)) }
        switch i {
        case .cloud:
            p.move(to: CGPoint(x: -6.5, y: 5.5))
            p.addCurve(to: CGPoint(x: -7, y: -1.6), control1: CGPoint(x: -11, y: 5.5), control2: CGPoint(x: -11.5, y: -1))
            p.addCurve(to: CGPoint(x: 4, y: -3), control1: CGPoint(x: -6.6, y: -7.6), control2: CGPoint(x: 2.2, y: -8.6))
            p.addCurve(to: CGPoint(x: 5.6, y: 5.5), control1: CGPoint(x: 9.6, y: -4), control2: CGPoint(x: 11, y: 5.5))
            p.closeSubpath()
        case .router: r(-10, 0, 20, 7, 2); l(-6, 0, -6, -7); l(6, 0, 6, -7); l(-5.5, 3.5, -5.4, 3.5); l(-2, 3.5, -1.9, 3.5)
        case .nas: r(-8, -9.5, 16, 19, 2); for x in [-4.8, -1.6, 1.6, 4.8] as [CGFloat] { l(x, -6, x, 3) }; l(-5, 6.4, -4.9, 6.4)
        case .mac: r(-10, -5.5, 20, 9, 3); l(5.8, 0, 5.9, 0); l(-6, 6, 6, 6)
        case .laptop: r(-8, -7.5, 16, 11, 1.6); l(-10.5, 6.5, 10.5, 6.5)
        case .screens: r(-10, -7, 13, 10, 1.6); r(4.5, -3, 5.5, 10, 1.4); l(-6, 6.5, -1, 6.5)
        }
        return p
    }
    /// The Mac's name without its owner: "Anna's Mac mini" → "Mac mini"
    static func deviceTitle(_ s: String) -> String {
        for sep in ["’s ", "'s ", "的"] { if let r = s.range(of: sep), !s[r.upperBound...].isEmpty { return String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces) } }
        return s
    }
    private func title(_ id: String) -> String {
        switch id {
        case "router": return L("路由器", "Router")
        case "other": return L("其他设备", "Other devices")
        case "nas": return input.state.nasName.isEmpty ? "NAS" : input.state.nasName
        case "mac": return Self.deviceTitle(NASLink.shared.pairing?.deviceName ?? NASAddress.deviceName())
        default: return input.state.clouds.first { $0.id == id }?.name ?? (id == "google" ? "Google Drive" : String(id.dropFirst(7)))
        }
    }

    private func drawDevices(_ ctx: CGContext) {
        let ink = FlowColors.text(dark), line = dark ? NSColor.white : .black
        for (id, p) in places.sorted(by: { $0.key < $1.key }) where id != "other" || otherShown {
            let there: CGFloat = id != "nas" ? 1 : !paired ? 0.45 : input.state.nasReachable ? 1 : 0.6, a = light(node: id) * there
            let box = CGRect(x: p.c.x - p.r, y: p.c.y - p.r, width: 2 * p.r, height: 2 * p.r)
            // The disc covers the sand that passes underneath; under the mouse it lifts a little
            ctx.setFillColor(FlowColors.disc(dark, hot: hot == .node(id)).cgColor); ctx.fillEllipse(in: box)
            ctx.setStrokeColor(line.withAlphaComponent((dark ? 0.08 : 0.10) * max(0.4, a)).cgColor); ctx.setLineWidth(1); ctx.strokeEllipse(in: box.insetBy(dx: 0.5, dy: 0.5))
            let inside = id != "router" && id != "other", size = p.r * (inside ? 0.52 : 0.68), y = p.c.y - (inside ? p.r * 0.19 : 0)
            ctx.saveGState()
            ctx.translateBy(x: p.c.x.rounded(), y: y.rounded()); ctx.scaleBy(x: size / 24, y: size / 24)
            ctx.addPath(Self.iconPath(p.icon)); ctx.setStrokeColor(ink.withAlphaComponent(a).cgColor); ctx.setLineWidth((narrow ? 1.25 : 1.5) * 24 / size); ctx.setLineCap(.round); ctx.setLineJoin(.round); ctx.strokePath()
            ctx.restoreGState()
            guard inside else { continue }
            let t = title(id), room = p.r * 1.56
            var f = NSFont.systemFont(ofSize: ((narrow ? 12.5 : 13.5) * k).rounded(), weight: .semibold)
            let w = Self.textWidth(t, font: f)
            if w > room { f = .systemFont(ofSize: max(9, f.pointSize * max(0.70, room / w)), weight: .semibold) }
            Self.text(t, at: CGPoint(x: p.c.x, y: p.c.y + p.r * 0.40), font: f, color: ink.withAlphaComponent(a), align: .center, maxWidth: room + 4)
        }
    }

    // MARK: Words and numbers, above the sand

    /// 1 for what the mouse is on (or when it's on nothing), faint for the rest
    private func light(_ f: Flow) -> CGFloat { hot.map { concerns(f, $0) } ?? true ? 1 : 0.28 }
    private func light(node id: String) -> CGFloat {
        guard let h = hot else { return 1 }
        if h == .node(id) { return 1 }
        return (flows + rest).contains { active($0) && concerns($0, h) && $0.route.contains(id) } ? 1 : 0.28
    }
    private func short(_ id: String) -> String { id == "nas" ? "NAS" : id == "mac" ? "Mac" : id == "google" ? "Google Drive" : FlowFormat.nodeName(id, state: input.state) }
    private func caption(_ f: Flow) -> String { short(f.route.first ?? "") + " → " + short(f.route.last ?? "") }
    /// "NAS → Google Drive": the arrow has the colour of the sand it's about. `extra` follows in the text's colour.
    @discardableResult
    private func caption(_ f: Flow, extra: String = "", at p: CGPoint, font: NSFont, align: NSTextAlignment, alpha: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let t = caption(f) + extra, w = min(Self.textWidth(t, font: font), maxWidth), x = align == .right ? p.x - w : align == .center ? p.x - w / 2 : p.x
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let a = NSMutableAttributedString(string: t, attributes: [.font: font, .foregroundColor: FlowColors.muted(dark).withAlphaComponent(alpha), .paragraphStyle: para])
        a.addAttribute(.foregroundColor, value: color(f).withAlphaComponent(alpha), range: (t as NSString).range(of: "→"))
        a.draw(with: CGRect(x: x, y: p.y - font.ascender, width: w + 1, height: ceil(font.ascender - font.descender) + 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return w
    }

    fileprivate func drawOverlay(_ ctx: CGContext) {
        guard !places.isEmpty else { return }
        if Self.stills, let r = renderer, bounds.width > 1, let img = r.image(scale: 2, settle: 1.2) {
            ctx.saveGState(); ctx.translateBy(x: 0, y: bounds.height); ctx.scaleBy(x: 1, y: -1); ctx.draw(img, in: bounds); ctx.restoreGState()
        }
        spots = []
        drawDevices(ctx)
        drawInternet(); drawLabels(); drawNumbers()
    }

    /// The internet line, top left: whole home, and how full it is
    private func drawInternet() {
        if narrow && cloudIDs.count > 1 { return }
        let w = wanShown, cap = wanCap, x: CGFloat = narrow ? 16 : 28, muted = FlowColors.muted(dark), a: CGFloat = hot.map { $0 == .wan || $0 == .node("router") ? 1 : 0.28 } ?? 1
        var y: CGFloat = narrow ? 28 : 38
        var head = L("公网", "Internet") + (lineLabel.map { narrow ? " · " + $0 : L(" · 宽带 \($0)", " · \($0) line") } ?? "")
        if !narrow { if !view_all { head += L(" · 只看 Gigaferry", " · Gigaferry only") } else if D.wanW == nil, wantsWhole { head += L(" · 只有 Gigaferry 的数", " · Gigaferry's numbers only") } }
        let x0 = x, limit = (places[cloudIDs[0]].map { $0.c.x - ring(cloudIDs[0]) } ?? 300) - x - 8, y0 = y
        Self.text(head, at: CGPoint(x: x, y: y), font: .systemFont(ofSize: narrow ? 10.5 : 11.5, weight: .medium), color: muted.withAlphaComponent(a), maxWidth: limit)
        for (arrow, v, c, col) in [("↓", w.down, cap.down, FlowColors.Sand.down), ("↑", w.up, cap.up, .up)] {
            y += narrow ? 17 : 20
            let on = v > 0.05, u = v / c, full = cap.known && u >= 0.95
            var tx = x + Self.text(arrow, at: CGPoint(x: x, y: y), font: Typo.number(narrow ? 11 : 13, .semibold), color: (on ? FlowColors.sand(col, dark) : muted).withAlphaComponent(a)) + 5
            tx += Self.text(on ? fmt(v) : "—", at: CGPoint(x: tx, y: y), font: Typo.number(narrow ? 11 : 13, .semibold), color: (on ? FlowColors.text(dark) : muted).withAlphaComponent(a)) + 8
            if on, cap.known { Self.text(full ? L("满载", "Full") : pct(u), at: CGPoint(x: tx, y: y), font: Typo.number(narrow ? 10 : 11.5, .medium), color: (u > 0.85 ? FlowColors.heatOf(u, dark: dark) : muted).withAlphaComponent(a)) }
        }
        spots.append((.wan, CGRect(x: x0 - 6, y: y0 - 16, width: min(limit, 200) + 12, height: y - y0 + 24)))
    }

    private func label(_ id: String, _ lines: [(String, NSFont, NSColor)], at p: CGPoint, align: NSTextAlignment, step: CGFloat, maxWidth: CGFloat = 1e4, alpha: CGFloat = 1) {
        var y = p.y, box = CGRect.null
        for (i, l) in lines.enumerated() where !l.0.isEmpty {
            if i > 0 { y += step }
            let w = Self.text(l.0, at: CGPoint(x: p.x, y: y), font: l.1, color: l.2.withAlphaComponent(l.2.alphaComponent * alpha * light(node: id)), align: align, maxWidth: maxWidth)
            box = box.union(CGRect(x: align == .right ? p.x - w : align == .center ? p.x - w / 2 : p.x, y: y - l.1.ascender, width: w, height: l.1.ascender + 4))
        }
        spots.append((.node(id), box.insetBy(dx: -6, dy: -4)))
    }

    private func drawLabels() {
        let s = input.state, muted = FlowColors.muted(dark), ink = FlowColors.text(dark), cap = wanCap
        let name = NSFont.systemFont(ofSize: narrow ? 12.5 : 14.5, weight: .semibold), sub = Typo.number(narrow ? 10 : 11.5, .medium), step: CGFloat = narrow ? 14 : 17, W = bounds.width
        for (i, id) in cloudIDs.enumerated() {
            guard let p = places[id], !(narrow && cloudIDs.count > 1) else { continue }
            let n = s.clouds.first { $0.id == id }?.accounts.count ?? 0
            let info = n == 1 ? L("1 个账号", "1 account") : n > 1 ? L("\(n) 个账号", "\(n) accounts") : ""
            let today = id == "google" ? L("今日上传 ", "Uploaded today ") + "\(Int(Double(s.googleQuota?.used ?? s.todayUp ?? input.todayUploaded) / 1e9)) / 750 GB" : ""
            let x = p.c.x + ring(id) + (narrow ? 12 : 18), next = i + 1 < cloudIDs.count ? places[cloudIDs[i + 1]].map { $0.c.x - ring(cloudIDs[i + 1]) - 10 } ?? W : W - 16
            label(id, [(info, sub, muted), (today, sub, muted)].filter { !$0.0.isEmpty }, at: CGPoint(x: x, y: p.c.y - (today.isEmpty ? -4 : 4)), align: .left, step: step, maxWidth: next - x)
        }
        if let p = places["router"] {
            let h = s.home, model = [h.routerManufacturer, h.routerModel].compactMap { $0 }.joined(separator: " ")
            label("router", [(title("router"), name, ink), (h.routerAvailable || h.wholeAvailable ? model : wantsWhole ? L("无全家流量数据", "No whole-home numbers") : "", sub, muted)],
                  at: CGPoint(x: p.c.x - ring("router") - (narrow ? 6 : 12), y: p.c.y - 2 * k), align: .right, step: step, maxWidth: p.c.x - ring("router") - 24)
        }
        if let p = places["nas"] {
            let y = p.c.y + ring("nas") + (narrow ? 22 : 27) * k, mw = min(2 * p.c.x - 20, narrow ? W * 0.44 : W * 0.34)
            if paired {
                let ds = devShown("nas"), disk = capOf("disk") ?? 420
                let port = [L("NAS 网口", "NAS port") + (s.home.nasLinkBps.map { " " + FlowFormat.link(mbps: $0 * 8 / 1e6) } ?? ""), nasCap.known && ds.u > 0.01 ? pct(ds.u) : nil].compactMap { $0 }.joined(separator: " · ")
                var lines = [(s.nasReachable ? port : L("连不上", "Not reachable"), sub, s.nasReachable ? muted : FlowColors.bad(dark))]
                if flows.contains(where: { $0.dock && $0.mb > 0.5 }) { lines.append((L("中转站 · 边下边传", "Dock · downloading and uploading at once"), sub, FlowColors.sand(.up, dark))) }
                if D.diskW > 0.5 || D.diskR > 0.5 {
                    let rd = D.diskR > 0.5 ? L(" · 读 ", " · read ") + fmt(D.diskR) : ""
                    lines.append((D.diskW > 0.5 ? L("硬盘 写 ", "Disks write ") + fmt(D.diskW) + rd : String(rd.dropFirst(3)), sub, muted))
                }
                if !narrow, D.diskW / disk >= 0.9, max(ds.u, segUtil("direct")) < 0.8 { lines.append((L("硬盘写入快到头了，网络还有余量", "The disks are nearly full speed; the network has room"), .systemFont(ofSize: 11, weight: .semibold), FlowColors.sand(.relay, dark))) }
                label("nas", lines, at: CGPoint(x: p.c.x, y: y), align: .center, step: step, maxWidth: mw, alpha: s.nasReachable ? 1 : 0.7)
            } else {
                label("nas", [(L("还没有配对 NAS", "No NAS paired"), sub, ink), (L("设置 → Gigaferry NAS", "Settings → Gigaferry NAS"), sub, muted)], at: CGPoint(x: p.c.x, y: y), align: .center, step: step, maxWidth: mw, alpha: 0.75)
            }
        }
        if let p = places["mac"] {
            let nic = macNIC, ms = devShown("mac"), kind = nic?.kind == "wifi" ? "Wi-Fi" : nic?.kind == "ethernet" ? L("以太网", "Ethernet") : L("网络", "Network")
            let net = nic.map { kind + ($0.linkMbps.map { " " + FlowFormat.link(mbps: $0) } ?? "") + (macCap.known && ms.u > 0.01 ? " · " + pct(ms.u) : "") } ?? L("这台 Mac", "This Mac")
            var lines = [(net, sub, muted)]
            if flows.contains(where: { $0.key.hasPrefix("relay:") && $0.mb > 0.5 }) {
                lines.append((L("⚠ 绕道经过 Mac", "⚠ Detour through this Mac"), .systemFont(ofSize: narrow ? 10.5 : 11.5, weight: .semibold), FlowColors.sand(.relay, dark)))
                lines.append((narrow ? L("改成「下载到 NAS」可直达", "Use “Download to NAS”") : L("改成「下载到 NAS」可直达，Mac 可合盖", "Use “Download to NAS” to go direct — your Mac can sleep"), .systemFont(ofSize: narrow ? 10 : 11, weight: .medium), muted))
            }
            label("mac", lines, at: CGPoint(x: p.c.x, y: p.c.y + ring("mac") + (narrow ? 22 : 27) * k), align: .center, step: step, maxWidth: min(2 * (W - p.c.x) - 20, narrow ? W * 0.44 : W * 0.38))
        }
        if let p = places["other"], view_all {
            let small = NSFont.systemFont(ofSize: narrow ? 11 : 13, weight: .semibold), y = p.c.y + ring("other") + (narrow ? 18 : 24) * k, mw = 2 * (W - p.c.x) - 12
            if otherShown, let o = D.other {
                label("other", [(title("other"), small, ink), ("↓ " + fmt(o.down) + (narrow ? "" : " · " + pct(o.down / cap.down)), sub, muted), (!narrow && o.up > 0.5 ? "↑ " + fmt(o.up) : "", sub, muted)],
                      at: CGPoint(x: p.c.x, y: y), align: .center, step: step, maxWidth: mw)
            } else if D.other == nil, !narrow, wantsWhole {
                label("other", [(L("看不到其他设备", "Can't see other devices"), .systemFont(ofSize: 11.5, weight: .medium), muted)], at: CGPoint(x: W - 28, y: p.c.y + 4), align: .right, step: step, maxWidth: W * 0.3, alpha: 0.8)
            }
        }
    }

    /// "322 MB/s": the number large, the unit small. Returns the width.
    @discardableResult
    private func number(_ mb: Double, at p: CGPoint, size: CGFloat, align: NSTextAlignment, alpha: CGFloat, color: NSColor? = nil) -> CGFloat {
        let t = fmt(mb).split(separator: " ").map(String.init), f = Typo.number(size.rounded(), .semibold), g = NSFont.systemFont(ofSize: max(10, (size * 0.44).rounded()), weight: .medium)
        let a = Self.textWidth(t[0], font: f), b = Self.textWidth(t.count > 1 ? t[1] : "", font: g), gap = size * 0.16, w = a + gap + b
        let x = align == .right ? p.x - w : align == .center ? p.x - w / 2 : p.x
        Self.text(t[0], at: CGPoint(x: x, y: p.y), font: f, color: (color ?? FlowColors.text(dark)).withAlphaComponent(alpha))
        if t.count > 1 { Self.text(t[1], at: CGPoint(x: x + a + gap, y: p.y), font: g, color: FlowColors.muted(dark).withAlphaComponent(alpha)) }
        return w
    }

    private func drawNumbers() {
        let muted = FlowColors.muted(dark), cf = NSFont.systemFont(ofSize: narrow ? 10.5 : 12, weight: .medium), big = (narrow ? 17 : 25) * k
        func status(_ f: Flow) -> (String, String)? {
            switch f.status {
            case .wait(let u)?: return (L("等待额度", "Waiting for quota"), u.map { L("\(Format.clockDay($0)) 恢复", "back \(Format.clockDay($0))") } ?? "")
            case .error(let u)?: return (L("网络中断", "Connection lost"), u.map { L("\(Format.clockDay($0)) 重试", "retry \(Format.clockDay($0))") } ?? "")
            case nil: return nil
            }
        }
        // Beside the way to the NAS (left of it) and to the Mac (right of it)
        for (id, side) in [("nas", NSTextAlignment.right), ("mac", .left)] {
            guard let c = segs["lan:" + id], id == "mac" || paired else { continue }
            let list = flows.filter { !$0.isOther && active($0) && ($0.mb > 0.3 || $0.status != nil) && $0.route.contains(where: cloudID) && ($0.roles.first == .relay ? id == "mac" : $0.route.contains(id)) }.sorted { $0.mb > $1.mb }
            let q = Self.bez(c, narrow ? 0.5 : 0.64), dir: CGFloat = side == .left ? 1 : -1, y = q.y - (narrow ? 30 : 41) * k
            var x = q.x + dir * ((narrow ? 22 : 40) + CGFloat(max(0, runs.count { $0.sids.contains("lan:" + id) } - 1)) * 7) * k
            let x0 = x
            for f in list.prefix(narrow ? 1 : 3) {
                let a = light(f), room = side == .left ? bounds.width - 12 - x : x - 12
                guard room > (x == x0 ? 50 : Self.textWidth(caption(f), font: cf)) else { break }
                var w: CGFloat, extra = ""
                if let (head, sub) = status(f) {
                    w = Self.text(head, at: CGPoint(x: x, y: y), font: .systemFont(ofSize: narrow ? 12 : 15, weight: .semibold), color: color(f).withAlphaComponent(a), align: side, maxWidth: room)
                    if !sub.isEmpty { extra = " · " + sub }
                } else { w = number(f.mb, at: CGPoint(x: x, y: y), size: big, align: side, alpha: a) }
                if Self.textWidth(caption(f) + extra, font: cf) > room, !extra.isEmpty { w = max(w, Self.text(String(extra.dropFirst(3)), at: CGPoint(x: x, y: y + (narrow ? 14 : 19)), font: cf, color: muted.withAlphaComponent(a), align: side, maxWidth: room)) }
                else { w = max(w, caption(f, extra: extra, at: CGPoint(x: x, y: y + (narrow ? 14 : 19)), font: cf, align: side, alpha: a, maxWidth: room)) }
                spots.append((.flow(f.key), CGRect(x: side == .left ? x : x - w, y: y - big, width: w, height: big + 24)))
                x += dir * (w + (narrow ? 14 : 21))
            }
        }
        // Between the Mac and the NAS: the largest numbers on the card
        guard paired, let n = places["nas"]?.c, let m = places["mac"]?.c else { return }
        let d = segs["direct"], mid = CGPoint(x: (n.x + m.x) / 2, y: d.map { Self.bez($0, 0.5).y } ?? n.y + 40 * k)
        var here = flows.filter { ["mac>nas", "nas>mac"].contains($0.key) && active($0) }
        if here.isEmpty { here = rest.filter { $0.key.hasPrefix("rest:direct") } }
        here.sort { $0.route[0] > $1.route[0] }                     // → Mac on the right, where the Mac stands
        let y = mid.y - (d == nil ? 0 : (narrow ? 50 : 58)) * k, size = (narrow ? 26 : here.count > 1 ? 34 : 46) * k
        for (i, f) in here.enumerated() {
            let x = here.count == 1 ? mid.x : mid.x + (CGFloat(i) * 2 - 1) * (narrow ? 44 : 92) * k, a = light(f)
            if let (head, _) = status(f) { Self.text(head, at: CGPoint(x: x, y: y), font: .systemFont(ofSize: 15, weight: .semibold), color: color(f).withAlphaComponent(a), align: .center); continue }
            let w = number(f.mb, at: CGPoint(x: x, y: y), size: size, align: .center, alpha: a, color: f.isOther ? muted : nil)
            if d == nil || here.count > 1 { caption(f, at: CGPoint(x: x, y: y + 20 * k), font: cf, align: .center, alpha: a, maxWidth: 200) }
            spots.append((f.isOther ? .seg("direct") : .flow(f.key), CGRect(x: x - w / 2, y: y - size, width: w, height: size + 22)))
        }
        if d != nil, let c = input.direct {
            let a: CGFloat = hot == nil || hot == .seg("direct") || hot == .node("nas") || hot == .node("mac") || here.contains { hot == .flow($0.key) } ? 1 : 0.28
            let at = CGPoint(x: mid.x, y: mid.y + (narrow ? 50 : 58) * k), room = m.x - n.x - (narrow ? 60 : 150) * k
            if here.count == 1 { caption(here[0], extra: " · " + c.title, at: at, font: cf, align: .center, alpha: a, maxWidth: room) }
            else { Self.text(c.title, at: at, font: cf, color: muted.withAlphaComponent(a), align: .center, maxWidth: room) }
        }
    }

    /// "1 Gbps" from the router's line rate, or "≈ 944 Mbps" from a speed test
    private var lineLabel: String? {
        let h = input.state.home
        if let r = h.capRouterDown { return FlowFormat.link(mbps: (r * 8 / 1e6 / 10).rounded() * 10) }
        if let t = h.capSpeedTestDown ?? input.capacity["google>nas"] ?? input.capacity["google>mac"] { return "≈ " + FlowFormat.link(mbps: (t * 8 / 1e6).rounded()) }
        return nil
    }
    static let isLaptop: Bool = {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf).lowercased().contains("book")
    }()

    // MARK: Text

    @discardableResult
    static func text(_ s: String, at p: CGPoint, font: NSFont, color: NSColor, align: NSTextAlignment = .left, maxWidth: CGFloat? = nil) -> CGFloat {
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
        var w = ceil(a.size().width)
        if let m = maxWidth { w = min(w, max(0, m)) }
        let x = align == .right ? p.x - w : align == .center ? p.x - w / 2 : p.x
        a.draw(with: CGRect(x: x, y: p.y - font.ascender, width: w + 1, height: ceil(font.ascender - font.descender) + 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return w
    }
    static func textWidth(_ s: String, font: NSFont) -> CGFloat { ceil(NSAttributedString(string: s, attributes: [.font: font]).size().width) }

    // MARK: The sand: new targets for the renderer, and when it runs

    private var visibleOnScreen: Bool { window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }

    private func pushScene() {
        guard let r = renderer, !places.isEmpty, bounds.width > 1 else { return }
        var sc = SandScene()
        sc.size = SIMD2(Float(bounds.width), Float(bounds.height)); sc.dark = dark; sc.motion = !reduceMotion; sc.filled = Self.stills
        sc.geometry = geoKey
        for run in runs {
            guard let f = flow(run.flow) else { continue }
            var s = SandScene.Flow(key: run.key, path: run.path, from: run.from ?? "", to: run.to ?? "", via: run.via, gate: Float(places["router"]?.r ?? 0), mb: Float(f.mb), color: color(f).flowRGB)
            s.alpha = f.isOther ? 0.55 : 1; s.thin = f.isOther ? 0.4 : 1
            switch f.status { case .wait?: s.style = .waiting; case .error?: s.style = .broken; case nil: s.style = .flowing }
            s.dim = hot.map { !concerns(f, $0) } ?? false; s.hot = hot == .flow(f.key)
            sc.flows.append(s)
        }
        sc.flows.sort { $0.mb > $1.mb }
        for (id, p) in places where id != "other" || otherShown { sc.nodes.append(SandScene.Node(key: id, center: SIMD2(Float(p.c.x), Float(p.c.y)), ring: Float(ring(id)))) }
        r.show(sc)
        updatePace()
    }

    /// Frames per second: as fast as looks smooth on this display while Gigaferry is in front; calmer while the card is
    /// only being glanced at beside another app, or in Low Power Mode; nothing while it can't be seen.
    enum Pace: Equatable { case stopped, rest, calm, full }
    var pace: Pace {
        if let forced = Self.forcedPace { return forced }
        guard visibleOnScreen else { return .stopped }
        if inside && NSApp.isActive { return .full }                      // the sand answers the mouse
        guard flows.contains(where: { !$0.isOther && $0.mb > 0.3 }) else { return runs.isEmpty ? .rest : .calm }
        return NSApp.isActive && !ProcessInfo.processInfo.isLowPowerModeEnabled ? .full : .calm
    }
    /// Measurements only (test data folder): GIGAFERRY_TOPO_PACE=full|calm|stopped
    static let forcedPace: Pace? = {
        guard isTestDataDir else { return nil }
        switch ProcessInfo.processInfo.environment["GIGAFERRY_TOPO_PACE"] { case "full": return .full; case "calm": return .calm; case "rest": return .rest; case "stopped": return .stopped; default: return nil }
    }()
    /// The display's own rate in front (at least 120 where it can), half of it otherwise. Always an even fraction, so every
    /// frame stays up equally long: 160 Hz → 160 / 80, 240 → 120 / 60, 120 → 120 / 60, 60 → 60
    static func frameRate(display: Int, pace: Pace) -> Double {
        let top = Double(max(30, display)), want: Double = pace == .full ? 120 : pace == .calm ? 60 : 30
        return pace == .stopped ? 0 : top / max(1, (top / want).rounded(.down))
    }
    private func updatePace() {
        guard let r = renderer, !Self.stills else { return }
        r.run(fps: Self.frameRate(display: (window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60, pace: pace), in: self)
    }

    private var observers: [NSObjectProtocol] = []
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        guard let w = window else { updatePace(); return }
        for n in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeScreenNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePace() }
            })
        }
        for n in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePace() }
            })
        }
        updatePace()
    }

    // MARK: Hover → highlighted lane / node + tooltip

    enum Hover: Equatable { case node(String), flow(String), wan, seg(String) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let h = hit(p)
        // Our own card: the system's tool tip waits more than a second before it shows
        if let h { card.show(tooltip(h), at: p, in: bounds) } else { card.hide() }
        renderer?.point(SIMD2(Float(p.x), Float(p.y)))      // the sand makes way in the very next frame
        if !inside { inside = true; updatePace() }
        guard h != hot else { return }
        hot = h
        pushScene(); overlay.needsDisplay = true
    }
    private func hit(_ p: CGPoint) -> Hover? {
        for (id, n) in places where id != "other" || otherShown {
            if hypot(p.x - n.c.x, p.y - n.c.y) < n.r + 2 { return .node(id) }
        }
        if let s = spots.first(where: { $0.1.contains(p) }) { return s.0 == .node("other") && !otherShown ? nil : s.0 }
        var best: (d: Float, run: Run)?
        let q = SIMD2(Float(p.x), Float(p.y))
        for r in runs {
            guard let f = flow(r.flow) else { continue }
            let reach = max(12, SandRenderer.radius(Float(f.mb)) + 4)
            let d = r.path.reduce(Float(1e9)) { min($0, simd_distance($1, q)) }
            if d < reach, d < best?.d ?? 1e9 { best = (d, r) }
        }
        guard let b = best else { return nil }
        return b.run.flow.hasPrefix("rest:") ? .seg(b.run.sids[0]) : .flow(b.run.flow)
    }
    private var inside = false
    /// Does this flow pass what the mouse is on?
    private func concerns(_ f: Flow, _ h: Hover) -> Bool {
        switch h {
        case .flow(let k): return f.key == k
        case .node(let id): return f.route.contains(id) || (id == "router" && f.isOther)
        case .wan: return f.route.contains("router") && f.route.contains { cloudID($0) || $0 == "inet" }
        case .seg(let sid):
            let ends: [String] = sid == "direct" ? ["mac", "nas"] : ["router", String(sid.dropFirst(4))]
            return zip(f.route, f.route.dropFirst()).contains { Set([$0, $1]) == Set(ends) }
        }
    }
    override func mouseExited(with event: NSEvent) {
        inside = false; renderer?.point(nil); updatePace()
        guard hot != nil else { return }
        hot = nil; card.hide(); pushScene(); overlay.needsDisplay = true
    }

    private func routeName(_ f: Flow) -> String { f.route.map { FlowFormat.nodeName($0, state: input.state) }.joined(separator: " → ") }

    private func tooltip(_ h: Hover) -> String {
        let s = input.state, cap = wanCap
        switch h {
        case .flow(let k):
            guard let f = flows.first(where: { $0.key == k }) else { return "" }
            if f.isOther {
                return L("其他设备 · 估算", "Other devices · estimate") + "\n" + fmt(f.mb) + " · " + FlowFormat.other(f.mb * 1e6, bits: mbits)
                    + "\n" + L("全家上网流量减去 Gigaferry（也包括这台 Mac 上其他 App 的流量）", "Whole-home internet traffic minus Gigaferry (includes other apps on this Mac)")
            }
            let bott = bottleneck(f)
            var t = routeName(f) + "\n"
            switch f.status {
            case .wait(let until)?: t += L("等待 750 GB 额度", "Waiting for the 750 GB quota") + (until.map { " · ≈ " + Format.clockDay($0) } ?? "")
            case .error(let at)?: t += L("网络中断，会自动重试", "Connection lost — retrying by itself") + (at.map { " · " + Format.clockDay($0) } ?? "")
            case nil: t += fmt(f.mb) + " · " + FlowFormat.other(f.mb * 1e6, bits: mbits) + L(" · 占瓶颈 \(pct(f.mb / bott))", " · \(pct(f.mb / bott)) of the bottleneck")
            }
            if f.roles.first == .relay { t += "\n" + L("同一批数据走了两遍内网：先进 Mac，再出 Mac 到 NAS", "The same data crosses the home network twice: into this Mac, then out to the NAS") }
            if f.dock, let u = s.dockUsed, let c = s.dockCap { t += "\n" + L("NAS 当中转站：中转站已用 \(Format.bytes(u)) / \(Format.bytes(c))", "The NAS as a dock: \(Format.bytes(u)) of \(Format.bytes(c)) in use") }
            t += "\n" + L("瓶颈 ", "Bottleneck ") + fmt(bott) + L(" · 今日峰值 ", " · peak today ") + fmt(peakDay[k] ?? 0)
            return t
        case .wan, .node("router"):
            var t = L("公网", "Internet") + (lineLabel.map { L(" · 宽带 \($0)", " · \($0) line") } ?? "") + "\n"
            if let w = D.wanW {
                let o = D.other ?? (0, 0)
                t += L("↓ 全家 \(fmt(w.down)) · \(pct(w.down / cap.down))   Gigaferry \(num(D.wanG.down)) · 其他 \(num(o.down))",
                       "↓ whole home \(fmt(w.down)) · \(pct(w.down / cap.down))   Gigaferry \(num(D.wanG.down)) · other \(num(o.down))") + "\n"
                t += L("↑ 全家 \(fmt(w.up)) · \(pct(w.up / cap.up))   Gigaferry \(num(D.wanG.up)) · 其他 \(num(o.up))",
                       "↑ whole home \(fmt(w.up)) · \(pct(w.up / cap.up))   Gigaferry \(num(D.wanG.up)) · other \(num(o.up))")
                let model = [s.home.routerManufacturer, s.home.routerModel].compactMap { $0 }.joined(separator: " ")
                if !model.isEmpty { t += "\n" + L("路由器 ", "Router ") + model + L(" · UPnP 每 2.5 秒读一次", " · read over UPnP every 2.5 s") }
            } else {
                t += "↓ Gigaferry \(fmt(D.wanG.down))   ↑ Gigaferry \(fmt(D.wanG.up))\n"
                t += paired ? L("路由器未提供全家流量：在路由器设置里开启 UPnP 后就能看到其他设备", "The router doesn't report whole-home traffic: turn on UPnP in its settings to see other devices")
                            : NASLink.shared.isOffered ? L("配对 Gigaferry NAS 后能看到全家流量", "Pair a Gigaferry NAS to see the whole home's traffic") : ""
            }
            return t
        case .node("other"):
            let o = D.other ?? (0, 0)
            return L("其他设备 · 估算", "Other devices · estimate") + "\n↓ \(fmt(o.down)) · " + L("占宽带 ", "of line ") + pct(o.down / cap.down) + "   ↑ \(fmt(o.up))\n"
                + L("全家上网流量减去 Gigaferry。也包括这台 Mac 上其他 App 的流量", "Whole-home internet minus Gigaferry. Includes other apps on this Mac")
        case .node(let id) where cloudID(id):
            let (dn, up) = D.cloud[id] ?? (0, 0)
            var t = FlowFormat.nodeName(id, state: s) + "\n↓ " + fmt(dn) + "   ↑ " + fmt(up)
            if id == "google" { t += "\n" + L("今日上传 ", "Uploaded today ") + "\(Int(Double(s.googleQuota?.used ?? s.todayUp ?? input.todayUploaded) / 1e9)) / 750 GB" }
            return t
        case .seg("direct"):
            return (input.direct?.title ?? "") + "\n→ NAS \(fmt(D.directW.toNAS)) · Gigaferry \(num(D.directG.toNAS))\n→ Mac \(fmt(D.directW.toMac)) · Gigaferry \(num(D.directG.toMac))\n"
                + L("占用 ", "In use ") + pct(segUtil("direct"))
        default:
            let dev: String
            if case .node(let id) = h { dev = id } else if case .seg(let sid) = h { dev = String(sid.dropFirst(4)) } else { return "" }
            let isMac = dev == "mac", w = isMac ? D.macW : D.nasW, g = isMac ? D.macG : D.nasG, ds = devShown(dev)
            var t = isMac ? (NASLink.shared.pairing?.deviceName ?? NASAddress.deviceName()) : (s.nasName.isEmpty ? "NAS" : s.nasName)
            t += "\n" + L("↓ 收 ", "↓ in ") + fmt(w.rx) + "   Gigaferry " + num(g.rx) + "\n" + L("↑ 发 ", "↑ out ") + fmt(w.tx) + "   Gigaferry " + num(g.tx)
            t += "\n" + L("占用 ", "In use ") + pct(ds.u) + (isMac && macHalf ? L("（Wi-Fi 收发共用一条线）", " (Wi-Fi shares one channel for both directions)") : "")
            if !isMac {
                t += "\n" + L("硬盘 写 ", "Disks write ") + fmt(D.diskW) + L(" · 读 ", " · read ") + fmt(D.diskR)
                if s.home.nasScope == "container" { t += "\n" + L("NAS 用的是容器网络：只能看到 Gigaferry 自己的流量", "The NAS runs in container networking: only Gigaferry's own traffic is visible") }
                let ifs = s.home.nasIfaces.filter { $0.rx + $0.tx > 0 || $0.isDefault }
                if !ifs.isEmpty { t += "\n" + ifs.map { "\($0.name) \($0.kind) ↓\(num($0.rx / 1e6)) ↑\(num($0.tx / 1e6))" + ($0.linkMbps.map { " · " + FlowFormat.link(mbps: $0) } ?? "") }.joined(separator: "\n") }
            }
            return t
        }
    }

    // Self-test hooks
    var testActiveLanes: [String] {
        flows.filter { !$0.isOther && $0.mb > 0.3 }.map { f in f.key.hasPrefix("relay:") ? "google>nas via mac" : f.key }
    }
    var testParticleLanes: [String] { flows.filter { !$0.isOther && $0.status == nil && $0.mb > 0.05 }.map(\.key).filter { k in runs.contains { $0.flow == k } }.sorted() }
    var testRenderer: SandRenderer? { renderer }
    var testOverlay: NSView { overlay }
    /// Self-test: the mouse at a tile; returns (card shown, seconds it took)
    func testHover(_ id: String) -> (shown: Bool, took: Double) {
        guard let n = places[id]?.c, let w = window else { return (false, 9) }
        let at = convert(CGPoint(x: n.x, y: n.y), to: nil), t = CACurrentMediaTime()
        guard let e = NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { return (false, 9) }
        mouseMoved(with: e)
        let r = (!card.isHidden && toolTip == nil, CACurrentMediaTime() - t)
        mouseExited(with: e)
        return r
    }
    var testShowsOther: Bool { otherShown }
    var testRouterSub: String { input.state.home.routerAvailable ? "router" : "none" }
}

/// Details of what the mouse is on: there in the same frame, follows the pointer, never takes the mouse
final class HoverCard: NSView {
    private let text = NSTextField(labelWithString: "")
    private var shown = "", size = NSSize.zero
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.zPosition = 10
        shadow = NSShadow()
        layer?.shadowOpacity = 0.35; layer?.shadowRadius = 14; layer?.shadowOffset = CGSize(width: 0, height: -6)
        text.maximumNumberOfLines = 0
        addSubview(text)
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ s: String, at p: CGPoint, in box: CGRect) {
        guard !s.isEmpty else { hide(); return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if s != shown {
            shown = s
            let lines = s.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let para = NSMutableParagraphStyle(); para.lineSpacing = 3.5
            let a = NSMutableAttributedString(string: lines[0], attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: FlowColors.text(dark), .paragraphStyle: para])
            if lines.count > 1 { a.append(NSAttributedString(string: "\n" + lines[1], attributes: [.font: Typo.number(11.5), .foregroundColor: FlowColors.muted(dark), .paragraphStyle: para])) }
            text.attributedStringValue = a
            text.preferredMaxLayoutWidth = 340
            let t = text.sizeThatFits(NSSize(width: 340, height: 1000))
            size = NSSize(width: ceil(t.width) + 28, height: ceil(t.height) + 22)
            text.frame = NSRect(x: 14, y: 11, width: ceil(t.width) + 2, height: ceil(t.height))
        }
        layer?.backgroundColor = FlowColors.c(dark ? 0x23282c : 0xffffff).cgColor
        var x = p.x + 16, y = p.y + 18
        if x + size.width > box.maxX - 6 { x = p.x - size.width - 14 }
        if y + size.height > box.maxY - 6 { y = p.y - size.height - 12 }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        frame = NSRect(x: max(6, x.rounded()), y: max(6, y.rounded()), width: size.width, height: size.height)
        isHidden = false
        CATransaction.commit()
    }
    func hide() { isHidden = true; shown = "" }
}

/// Hosts the GPU layer; never takes the mouse (the topology view below tracks hover)
final class FlowMetalView: NSView {
    var renderer: SandRenderer?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func makeBackingLayer() -> CALayer { renderer?.layer ?? CALayer() }
    override var wantsUpdateLayer: Bool { true }
    private func resize() {
        guard let r = renderer else { return }
        let sc = window?.backingScaleFactor ?? 2
        r.layer.contentsScale = sc
        let size = CGSize(width: max(1, (bounds.width * sc).rounded()), height: max(1, (bounds.height * sc).rounded()))
        if r.layer.drawableSize != size { r.layer.drawableSize = size }
    }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); resize() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resize() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); resize() }
}

/// Words and numbers, above the sand
@MainActor
final class OverlayView: NSView {
    weak var owner: FlowTopologyView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        owner?.drawOverlay(ctx)
    }
}
