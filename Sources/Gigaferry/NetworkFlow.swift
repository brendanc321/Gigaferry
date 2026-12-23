import AppKit
import Combine

// Speed monitor data (gigaferry-nas docs/DASHBOARD.md): which paths Gigaferry's traffic takes right now —
// Google Drive ↔ this Mac ↔ NAS — and how fast. This Mac reports its own links to the paired NAS
// (POST /api/devices/stats); the NAS's live view (GET /api/stats/live) adds the NAS's own jobs and other Macs.
// Honesty rule: only Gigaferry's own traffic is shown, never the whole home network.

/// A directed link between two nodes ("google", "nas", "mac" = this Mac, "mac:<deviceId>" = another Mac),
/// optionally relayed through a third (the slow path: Google → this Mac → the NAS's SMB share).
struct FlowLink: Decodable, Equatable {
    var from: String
    var to: String
    var via: String?
    var bps: Double
    var jobs: Int
    /// A leg of a cloud → NAS → cloud transfer through the NAS's dock
    var dock = false

    init(from: String, to: String, via: String? = nil, bps: Double, jobs: Int, dock: Bool = false) {
        self.from = from; self.to = to; self.via = via; self.bps = bps; self.jobs = jobs; self.dock = dock
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        from = c.str("from"); to = c.str("to"); via = c.optStr("via")
        bps = c.num("bps"); jobs = c.int("jobs"); dock = c.bool("dock")
    }
    /// "google>nas", "google>nas via mac"
    var key: String { from + ">" + to + (via.map { " via " + $0 } ?? "") }
    var reportJSON: [String: Any] {
        var d: [String: Any] = ["from": from, "to": to, "bps": bps.rounded(), "jobs": jobs]
        if let via { d["via"] = via }
        return d
    }
    var isRelay: Bool { via != nil }
}

// MARK: - The home network (topology v3: the router on the horizon, internet vs home LAN)

/// What the NAS's `net` block says (gigaferry-nas docs/API-NOTES.md "Monitor: whole-home internet (WAN) vs LAN"),
/// or what this Mac knows on its own (its adapters only) when no NAS is paired. Speeds in bytes/s.
struct HomeNet: Equatable {
    struct NIC: Equatable { var name: String; var kind: String; var rx: Double; var tx: Double; var linkMbps: Double?; var isDefault = false }
    struct MacNet: Equatable { var id: String; var name: String; var nics: [NIC]; var rx: Double; var tx: Double }
    var wholeAvailable = false
    var wholeReason: String?
    var wholeDown = 0.0, wholeUp = 0.0
    var gigaferryDown = 0.0, gigaferryUp = 0.0
    var capSpeedTestDown: Double?, capSpeedTestUp: Double?
    var capRouterDown: Double?, capRouterUp: Double?
    var routerAvailable = false
    var routerName: String?, routerModel: String?, routerManufacturer: String?
    var nasAvailable = false
    var nasScope = "host"            // container: the NAS numbers are Gigaferry's own only
    var nasRx = 0.0, nasTx = 0.0
    var nasLinkBps: Double?          // the default adapter's link speed
    var nasIfaces: [NIC] = []
    var macs: [MacNet] = []
    var other: (down: Double, up: Double)?   // whole − Gigaferry; nil when the router can't tell

    static func == (a: HomeNet, b: HomeNet) -> Bool {
        a.wholeAvailable == b.wholeAvailable && a.wholeDown == b.wholeDown && a.wholeUp == b.wholeUp && a.gigaferryDown == b.gigaferryDown
            && a.gigaferryUp == b.gigaferryUp && a.routerAvailable == b.routerAvailable && a.routerModel == b.routerModel && a.nasRx == b.nasRx
            && a.nasTx == b.nasTx && a.nasLinkBps == b.nasLinkBps && a.macs == b.macs && a.other?.down == b.other?.down && a.other?.up == b.other?.up
            && a.capSpeedTestDown == b.capSpeedTestDown && a.capRouterDown == b.capRouterDown && a.nasScope == b.nasScope
    }

    /// Line capacity for the WAN (speed test first, then the router's sync rate)
    var wanCapDown: Double? { capSpeedTestDown ?? capRouterDown }
    var wanCapUp: Double? { capSpeedTestUp ?? capRouterUp }
}

// MARK: - Which local paths are on the paired NAS

/// Decides whether a local path lives on a network volume served by the paired NAS: the volume's remount URL host
/// (e.g. `smb://Studio-NAS-1A2B._smb._tcp.local/HDD%20Tank`) is compared with the NAS address, by name and by
/// resolved IP. Lookups run in the background and are cached; callers get nil ("don't know yet") meanwhile.
final class NASVolumeMatcher: @unchecked Sendable {
    /// path → the remount URL of its volume when that volume is a network volume (nil for local disks)
    typealias VolumeLookup = @Sendable (String) -> URL?
    /// host name → its IP addresses
    typealias Resolver = @Sendable (String) -> Set<String>

    private let lock = NSLock()
    private var cache: [String: (nas: Bool, network: Bool, at: Date)] = [:]
    private var pending: Set<String> = []
    private var nasHosts: [String] = []
    let lookup: VolumeLookup
    let resolve: Resolver
    private let queue = DispatchQueue(label: "gigaferry.nas-volume-matcher", qos: .utility)

    init(lookup: @escaping VolumeLookup = NASVolumeMatcher.systemLookup, resolve: @escaping Resolver = NASVolumeMatcher.systemResolve) {
        self.lookup = lookup; self.resolve = resolve
    }

    /// The NAS changed (paired / re-paired / disconnected): forget earlier answers
    func setNAS(host: String?) { setNAS(hosts: host.map { [$0] } ?? []) }
    /// Every address of the NAS: the share may be mounted over another route than the one Gigaferry talks on
    func setNAS(hosts: [String]) {
        let h = Set(hosts.map { $0.lowercased() }).sorted()
        lock.lock(); defer { lock.unlock() }
        if h != nasHosts { nasHosts = h; cache.removeAll() }
    }

    /// (on the NAS, on any network volume) for `path`, or nil while it's being looked up
    func classify(_ path: String) -> (nas: Bool, network: Bool)? {
        lock.lock()
        if let c = cache[path], Date().timeIntervalSince(c.at) < 600 { lock.unlock(); return (c.nas, c.network) }
        let hosts = nasHosts
        let start = !pending.contains(path)
        if start { pending.insert(path) }
        lock.unlock()
        if start {
            queue.async { [self] in
                let remount = lookup(path)
                let nas = remount.map { url in hosts.contains { Self.sameHost(remount: url, nasHost: $0, resolve: resolve) } } ?? false
                lock.lock()
                cache[path] = (nas, remount != nil, Date())
                pending.remove(path)
                lock.unlock()
            }
        }
        return nil
    }

    /// Synchronous version (self-test, and the "Send to the NAS instead" action)
    func classifyNow(_ path: String) -> (nas: Bool, network: Bool) {
        let hosts: [String] = { lock.lock(); defer { lock.unlock() }; return nasHosts }()
        let remount = lookup(path)
        let nas = remount.map { url in hosts.contains { Self.sameHost(remount: url, nasHost: $0, resolve: resolve) } } ?? false
        lock.lock(); cache[path] = (nas, remount != nil, Date()); lock.unlock()
        return (nas, remount != nil)
    }

    /// Names the remount host may go by: Bonjour service instances ("Studio-NAS-1A2B._smb._tcp.local") are also
    /// tried as the device's own ".local" name.
    static func candidateHosts(_ host: String) -> [String] {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        var out = [h]
        for svc in ["._smb._tcp.local", "._afpovertcp._tcp.local", "._nfs._tcp.local", "._webdav._tcp.local", "._device-info._tcp.local"] where h.hasSuffix(svc) {
            let instance = String(h.dropLast(svc.count))
            out.append(instance + ".local")
            out.append(instance.replacingOccurrences(of: " ", with: "-") + ".local")
        }
        return Array(NSOrderedSet(array: out)) as? [String] ?? out
    }

    /// Same machine? Equal names first, then any shared IP address.
    static func sameHost(remount: URL, nasHost: String, resolve: Resolver) -> Bool {
        guard let rh = remount.host, !rh.isEmpty else { return false }
        let nas = nasHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let cands = candidateHosts(rh.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        if cands.contains(nas) { return true }
        let nasIPs = resolve(nas)
        guard !nasIPs.isEmpty else { return false }
        for c in cands where !resolve(c).isDisjoint(with: nasIPs) { return true }
        return false
    }

    /// Mounted-volume metadata of a path (or its nearest existing parent): the remount URL of a network volume
    @Sendable static func systemLookup(_ path: String) -> URL? {
        var u = URL(fileURLWithPath: path)
        let fm = FileManager.default
        while !fm.fileExists(atPath: u.path) && u.path != "/" { u = u.deletingLastPathComponent() }
        guard let v = try? u.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLForRemountingKey]) else { return nil }
        if v.volumeIsLocal == true { return nil }
        return v.volumeURLForRemounting
    }

    /// IP addresses of a host name (mDNS for .local), numeric hosts as they are
    @Sendable static func systemResolve(_ host: String) -> Set<String> {
        var hints = addrinfo(ai_flags: AI_ADDRCONFIG, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out = Set<String>()
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.insert(String(cString: buf).lowercased())
            }
            p = a.pointee.ai_next
        }
        return out
    }
}

// MARK: - This Mac's links

enum FlowLinks {
    struct JobSample { var direction: TransferDirection; var sourceFs: String; var destFs: String; var bps: Double }

    /// Merge two link lists by key (speeds and job counts add up)
    static func adding(_ a: [FlowLink], _ b: [FlowLink]) -> [FlowLink] {
        var out = a
        for l in b {
            if let i = out.firstIndex(where: { $0.key == l.key }) { out[i].bps += l.bps; out[i].jobs += l.jobs } else { out.append(l) }
        }
        return out
    }

    /// Pure: this Mac's running jobs → links. A download into the paired NAS's share is the relay "google>nas via mac";
    /// an upload from the share is "nas>mac" + "mac>google"; local copies to / from the share are "mac>nas" / "nas>mac".
    static func local(_ jobs: [JobSample], onNAS: (String) -> Bool) -> [FlowLink] {
        var acc: [String: FlowLink] = [:]
        var order: [String] = []
        func add(_ l: FlowLink) {
            if acc[l.key] == nil { order.append(l.key); acc[l.key] = l } else { acc[l.key]!.bps += l.bps; acc[l.key]!.jobs += 1 }
        }
        for j in jobs {
            switch j.direction {
            case .upload:
                // From the NAS's share: the NAS → this Mac leg on the LAN, then this Mac → Google
                // (the NAS accepts a relay only as "google>nas via mac", so the upload relay is reported as its two legs)
                if onNAS(j.sourceFs) { add(FlowLink(from: "nas", to: "mac", bps: j.bps, jobs: 1)) }
                add(FlowLink(from: "mac", to: "google", bps: j.bps, jobs: 1))
            case .download:
                add(onNAS(j.destFs) ? FlowLink(from: "google", to: "nas", via: "mac", bps: j.bps, jobs: 1) : FlowLink(from: "google", to: "mac", bps: j.bps, jobs: 1))
            case .local:
                switch (onNAS(j.sourceFs), onNAS(j.destFs)) {
                case (false, true): add(FlowLink(from: "mac", to: "nas", bps: j.bps, jobs: 1))
                case (true, false): add(FlowLink(from: "nas", to: "mac", bps: j.bps, jobs: 1))
                default: break
                }
            case .remote: break
            }
        }
        return order.compactMap { acc[$0] }
    }
}

// MARK: - Reporting to the NAS

/// Every 2 s while this Mac moves data (and once when it goes quiet), its links go to the paired NAS.
/// Network calls never block the UI; failures back off up to a minute; nothing is sent when not paired.
@MainActor
final class NASStatsReporter {
    static let shared = NASStatsReporter()
    weak var engine: QueueEngine?
    var matcher = NASVolumeMatcher()
    private var timer: Timer?
    private var wasActive = false
    private var inFlight = false
    private var skipUntil = Date.distantPast
    private var failures = 0
    private(set) var lastSent: [FlowLink] = []
    private(set) var sentCount = 0
    private(set) var lastError: String?

    func start(engine: QueueEngine) {
        self.engine = engine
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// This Mac's links right now (from the engine's running jobs)
    func currentLinks() -> [FlowLink] {
        guard let engine else { return [] }
        let link = NASLink.shared
        matcher.setNAS(hosts: (link.pairing?.allAddresses ?? []).compactMap { URL(string: $0)?.host })
        let samples = testSamples ?? engine.jobs.filter { $0.status == .running }.map {
            FlowLinks.JobSample(direction: $0.direction, sourceFs: $0.sourceFs, destFs: $0.destFs, bps: max(0, $0.speed))
        }
        let m = matcher
        return FlowLinks.local(samples) { p in p.hasPrefix("/") && (m.classify(p)?.nas ?? false) }
    }

    func tick() {
        let link = NASLink.shared
        guard link.isPaired, !link.isDemo, link.reach != .unauthorized, let client = link.apiClient, !testHold else { wasActive = false; return }
        let links = currentLinks()
        let active = !links.isEmpty
        // Interface totals go along every time; while Gigaferry itself is quiet they're sent every few seconds only
        idleTicks = active ? 0 : idleTicks + 1
        guard active || wasActive || idleTicks % 2 == 0 else { return }
        guard !inFlight, Date() >= skipUntil else { return }
        let nic = NICSampler.shared.sample()
        lastNIC = nic
        inFlight = true
        Task { @MainActor in
            defer { self.inFlight = false }
            do {
                try await client.postDeviceStats(links, nic: nic)
                self.wasActive = active
                self.failures = 0
                self.lastSent = links
                self.sentCount += 1
                self.lastError = nil
            } catch {
                self.failures += 1
                self.lastError = error.localizedDescription
                self.skipUntil = Date().addingTimeInterval(min(60, 2 * pow(2, Double(min(self.failures, 5)))))
                if (error as? NASError)?.code == "not_found" { self.skipUntil = Date().addingTimeInterval(300) }   // an older NAS without stats
            }
        }
    }

    private var idleTicks = 0
    /// Self-test: the timer stays quiet while a test sends its own links
    var testHold = false
    /// The interface rates sent last (the topology's home-router node uses these: internet vs. home network)
    private(set) var lastNIC: [NICRate] = []

    /// Self-test: stands in for the engine's running jobs (local copies are too fast to watch in a test)
    var testSamples: [FlowLinks.JobSample]? = nil

    /// Self-test: send these links now (bypasses the timer)
    func testSend(_ links: [FlowLink]) async throws {
        guard let client = NASLink.shared.apiClient else { throw NASError.notPaired }
        try await client.postDeviceStats(links)
    }
}

// MARK: - What the speed page shows

/// Live picture for the speed page: this Mac's own links (fresh every second) merged with the NAS's view
/// (`/api/stats/live` every 2 s while the page is visible), plus a short history per link for sparklines and
/// link capacities from the last speed tests.
@MainActor
final class FlowMonitor {
    static let shared = FlowMonitor()

    struct OtherMac: Equatable { var id: String; var name: String }
    struct CloudNode: Equatable { var id: String; var name: String; var type: String; var accounts: [String] }
    /// A lane that isn't moving because it's waiting (Google's daily limit) or stuck on an error (retrying)
    enum LaneStatus: Equatable { case wait(until: Date?), error(retryAt: Date?) }
    struct State {
        var laneStates: [String: LaneStatus] = [:]
        var links: [FlowLink] = []
        var otherMacs: [OtherMac] = []
        var nasPaired = false
        var nasReachable = false
        var nasName = ""
        var diskRead: Double? = nil, diskWrite: Double? = nil
        var todayDown: Int64? = nil, todayUp: Int64? = nil
        var accounts: [String] = []
        var liveFromNAS = false
        /// Topology v3: the home network (router, whole-home internet, adapters, other devices)
        var home = HomeNet()
        /// Clouds with traffic or accounts: "google" first, then "remote:<name>" (type = rclone backend for the icon)
        var clouds: [CloudNode] = []
        var googleQuota: (used: Int64, cap: Int64)? = nil
        var dockUsed: Int64? = nil, dockCap: Int64? = nil
        /// This Mac's network interfaces (internet one first): for the v3 topology's home-router node (WAN vs LAN)
        var nic: [NICRate] = []
        func bps(_ key: String) -> Double { links.first { $0.key == key }?.bps ?? 0 }
        func jobs(_ key: String) -> Int { links.first { $0.key == key }?.jobs ?? 0 }
        var relay: [FlowLink] { links.filter { $0.via == "mac" } }
        /// The NAS's speed-test key for this Mac's LAN result ("lan:mac:<deviceId>")
        static func lanKey(deviceID: String?) -> String? { deviceID.map { "lan:mac:" + $0 } }
    }

    weak var engine: QueueEngine?
    private(set) var state = State()
    private(set) var history: [String: [Double]] = [:]
    private(set) var capacity: [String: NASSpeedResult] = [:]
    private var nasLinks: [FlowLink] = []
    private var lastOwnNIC: [NICRate] = []
    private var nasLive: NASStatsLive?
    private var nasLiveAt = Date.distantPast
    private var timer: Timer?
    private var tickCount = 0
    private var liveInFlight = false
    private var demo = false
    private let subject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    static let historyLength = 300

    /// The page is on screen: tick every second; off screen: stop (the reporter keeps running on its own)
    func setVisible(_ on: Bool, engine: QueueEngine) {
        self.engine = engine
        demo = isTestDataDir && ProcessInfo.processInfo.environment["GIGAFERRY_NAS_DEMO"] != nil
        if demo && capacity.isEmpty {   // snapshots: speed-test results so utilisation shows
            let at = Date().addingTimeInterval(-3 * 86400)
            capacity = ["google>nas": NASSpeedResult(key: "google>nas", upBps: 118e6, downBps: 118e6, writeBps: nil, readBps: nil, at: at),
                        "nas>google": NASSpeedResult(key: "nas>google", upBps: 118e6, downBps: 118e6, writeBps: nil, readBps: nil, at: at),
                        "nas.disk": NASSpeedResult(key: "nas.disk", upBps: nil, downBps: nil, writeBps: 420e6, readBps: 520e6, at: at)]
            if let id = NASLink.shared.pairing?.deviceID ?? Optional("demo") {
                capacity["lan:mac:" + id] = NASSpeedResult(key: "lan:mac:" + id, upBps: 112e6, downBps: 117e6, writeBps: nil, readBps: nil, at: at)
            }
        }
        if on {
            guard timer == nil else { return }
            tick()
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
            refreshCapacity()
        } else {
            timer?.invalidate(); timer = nil
        }
    }

    func refreshCapacity() {
        guard NASLink.shared.isPaired, !demo, let c = NASLink.shared.apiClient else { return }
        Task { @MainActor in
            if let r = try? await c.speedtestResults() { self.capacity = r; self.subject.send() }
        }
    }
    func noteCapacity(_ r: NASSpeedResult) { capacity[r.key] = r; subject.send() }

    /// Filming the demo: its clock stands still, and the film says which second it is
    var demoHeld = false
    func showDemo(_ t: Int) { guard demo else { return }; tickCount = t; state = Self.demoState(tick: t); recordHistory(); subject.send() }
    /// The NAS sends each cloud's speed twice: per account ("remote:gdrive") and added up as "google". One of them is drawn:
    /// per account when it's there, with every Google account under the one "Google Drive".
    nonisolated static func merged(_ links: [FlowLink], nodes: [NASStatsLive.Node]) -> [FlowLink] {
        let perAccount = nodes.contains { $0.id.hasPrefix("remote:") }
        let google = Set(nodes.filter { $0.id.hasPrefix("remote:") && $0.type == "drive" }.map(\.id))
        var out: [FlowLink] = []
        for l in links {
            if perAccount, l.via == nil, l.from == "google" || l.to == "google", !l.from.hasPrefix("mac"), !l.to.hasPrefix("mac") { continue }
            var x = l
            if google.contains(x.from) { x.from = "google" }
            if google.contains(x.to) { x.to = "google" }
            if let i = out.firstIndex(where: { $0.from == x.from && $0.to == x.to && $0.via == x.via }) { out[i].bps += x.bps; out[i].jobs += x.jobs; out[i].dock = out[i].dock || x.dock }
            else { out.append(x) }
        }
        return out
    }

    private func tick() {
        tickCount += 1
        let link = NASLink.shared
        if demo {
            if demoHeld { return }
            showDemo(tickCount); return
        }
        // This Mac's links, plus its own transfers with the NAS's file API (the NAS counts pushes itself, so they're
        // shown here but not reported)
        let own = FlowLinks.adding(NASStatsReporter.shared.currentLinks(), NASTransfers.shared.liveLinks)
        // The NAS's view, every 2 s
        if link.isPaired, link.reach != .unauthorized, let c = link.apiClient, !liveInFlight, tickCount % 2 == 1 {
            liveInFlight = true
            Task { @MainActor in
                defer { self.liveInFlight = false }
                if let live = try? await c.statsLive() { self.nasLive = live; self.nasLiveAt = Date() }
            }
        }
        var s = State()
        // Interface rates: the reporter samples them while paired; otherwise the monitor does (every 2 s)
        if link.isPaired && !link.isDemo { s.nic = NASStatsReporter.shared.lastNIC }
        else if tickCount % 2 == 0 { lastOwnNIC = NICSampler.shared.sample() }
        if s.nic.isEmpty { s.nic = lastOwnNIC }
        s.nasPaired = link.isPaired
        s.nasReachable = link.isReachable
        s.nasName = link.hostname
        let fresh = nasLive.map { _ in Date().timeIntervalSince(nasLiveAt) < 8 } ?? false
        var links = own
        if link.isPaired, fresh, let live = nasLive {
            s.liveFromNAS = true
            let me = link.pairing?.deviceID.map { "mac:" + $0 }
            func norm(_ id: String) -> String { id == me ? "mac" : id }
            for l in Self.merged(live.links, nodes: live.nodes) {
                var x = l
                x.from = norm(x.from); x.to = norm(x.to); x.via = x.via.map(norm)
                if x.from == "mac" || x.to == "mac" || x.via == "mac" { continue }   // ours: the local numbers are fresher
                links.append(x)
            }
            s.otherMacs = live.nodes.filter { $0.id.hasPrefix("mac:") && $0.id != me }.map { OtherMac(id: $0.id, name: $0.name) }
            for l in links where l.from.hasPrefix("mac:") || l.to.hasPrefix("mac:") {
                let id = l.from.hasPrefix("mac:") ? l.from : l.to
                if !s.otherMacs.contains(where: { $0.id == id }) { s.otherMacs.append(OtherMac(id: id, name: L("另一台 Mac", "Another Mac"))) }
            }
            s.accounts = live.nodes.first { $0.id == "google" }?.accounts ?? []
            s.diskRead = live.diskRead; s.diskWrite = live.diskWrite
            s.todayDown = live.todayDown; s.todayUp = live.todayUp
            s.clouds = live.nodes.filter { $0.id == "google" || ($0.id.hasPrefix("remote:") && $0.type != "drive") }.map {
                CloudNode(id: $0.id, name: $0.id == "google" ? "Google Drive" : ($0.name.isEmpty ? String($0.id.dropFirst(7)) : $0.name),
                          type: $0.id == "google" ? "drive" : $0.type, accounts: $0.accounts)
            }
            s.googleQuota = live.googleQuota
            s.dockUsed = live.dockUsed; s.dockCap = live.dockCap
            if var net = live.net {
                // This Mac's own adapters are fresher here than the NAS's copy of them
                if let i = net.macs.firstIndex(where: { "mac:" + $0.id == me || $0.id == me }) { net.macs.remove(at: i) }
                s.home = net
            }
        } else if link.isPaired, link.isReachable {
            // An older NAS without /api/stats: its running jobs still show as Google → NAS
            let running = link.jobs.filter { $0.state == .running }
            let down = running.filter { $0.kind == "download" }, up = running.filter { $0.kind == "upload" }
            if !down.isEmpty { links.append(FlowLink(from: "google", to: "nas", bps: down.reduce(0) { $0 + $1.progress.speed }, jobs: down.count)) }
            if !up.isEmpty { links.append(FlowLink(from: "nas", to: "google", bps: up.reduce(0) { $0 + $1.progress.speed }, jobs: up.count)) }
        }
        if s.accounts.isEmpty, let e = engine { s.accounts = e.googleAccounts.map { e.displayName(forRemote: $0.name) } }
        if !s.clouds.contains(where: { $0.id == "google" }) {
            s.clouds.insert(CloudNode(id: "google", name: "Google Drive", type: "drive", accounts: s.accounts), at: 0)
        } else if let i = s.clouds.firstIndex(where: { $0.id == "google" }), s.clouds[i].accounts.isEmpty {
            s.clouds[i].accounts = s.accounts
        }
        s.laneStates = laneStates(link: link)
        s.links = links.filter { $0.bps > 0 || $0.jobs > 0 }
        state = s
        recordHistory()
        subject.send()
    }

    /// Waiting / erroring paths: this Mac's queue (daily cap, retry after an error) and the NAS's (waiting jobs)
    private func laneStates(link: NASLink) -> [String: LaneStatus] {
        var out: [String: LaneStatus] = [:]
        for j in engine?.jobs ?? [] {
            let key: String? = j.direction == .upload ? "mac>google" : j.direction == .download ? "google>mac" : nil
            guard let key else { continue }
            switch j.status {
            case .waitingDailyCap: out[key] = .wait(until: j.resumeAfter)
            case .waitingRetry: if out[key] == nil { out[key] = .error(retryAt: j.resumeAfter) }
            default: break
            }
        }
        if link.isPaired {
            for j in link.jobs where j.state == .waiting {
                let key = j.kind == "upload" ? "nas>google" : j.kind == "download" ? "google>nas" : nil
                guard let key else { continue }
                if j.error?.code == "daily_limit" { out[key] = .wait(until: j.retryDate) }
                else if out[key] == nil { out[key] = .error(retryAt: j.retryDate) }
            }
        }
        return out
    }

    private func recordHistory() {
        var keys = Set(history.keys).union(state.links.map(\.key))
        keys.insert("google>mac"); keys.insert("mac>google")
        for k in keys {
            var h = history[k] ?? []
            h.append(state.bps(k))
            if h.count > Self.historyLength { h.removeFirst(h.count - Self.historyLength) }
            history[k] = h
        }
    }

    /// Snapshot / demo: Google → NAS downloading fast, this Mac uploading a card, a relay through this Mac, another Mac on the LAN
    static func demoState(tick: Int) -> State {
        let w = sin(Double(tick) / 3)
        var s = State()
        s.nic = [NICRate(name: "en0", kind: "ethernet", rx: 31_000_000, tx: 68_000_000, linkMbps: 10_000, primary: true)]
        func home(_ gDown: Double, _ gUp: Double, other: (Double, Double)?, router: Bool = true, nasRx: Double, nasTx: Double) -> HomeNet {
            var h = HomeNet()
            h.wholeAvailable = router && other != nil; h.routerAvailable = router
            h.routerModel = router ? "RT-AX86U" : nil; h.routerManufacturer = router ? "ASUS" : nil
            h.gigaferryDown = gDown; h.gigaferryUp = gUp
            if let o = other { h.wholeDown = gDown + o.0; h.wholeUp = gUp + o.1; h.other = (o.0, o.1) }
            h.capSpeedTestDown = 118_000_000; h.capSpeedTestUp = 118_000_000; h.capRouterDown = 125_000_000; h.capRouterUp = 125_000_000
            h.nasAvailable = true; h.nasRx = nasRx; h.nasTx = nasTx; h.nasLinkBps = 625_000_000
            h.nasIfaces = [HomeNet.NIC(name: "eth0", kind: "ethernet", rx: nasRx, tx: nasTx, linkMbps: 5000, isDefault: true)]
            return h
        }
        let scene = ProcessInfo.processInfo.environment["GIGAFERRY_NAS_DEMO"]
        if scene == "solo" {      // no NAS: a card going up while a folder comes down
            s.accounts = ["you@example.com"]; s.clouds = [CloudNode(id: "google", name: "Google Drive", type: "drive", accounts: s.accounts)]
            s.links = [FlowLink(from: "mac", to: "google", bps: 98_000_000 + w * 3_000_000, jobs: 1), FlowLink(from: "google", to: "mac", bps: 54_000_000 + w * 2_000_000, jobs: 1)]
            s.nic = [NICRate(name: "en0", kind: "ethernet", rx: 57_000_000 + w * 2_000_000, tx: 100_000_000 + w * 3_000_000, linkMbps: 2500, primary: true)]
            return s
        }
        if scene == "studio" || scene == "idle" {
            // A day's work: footage into the NAS and a selection on to Google, a breath, then editing from the NAS
            let t = tick % 40, idle = scene == "idle" || (16..<21).contains(t), out = t >= 21
            s.nasPaired = true; s.nasReachable = true; s.nasName = "studio-nas"; s.liveFromNAS = true
            s.accounts = ["you@example.com"]; s.clouds = [CloudNode(id: "google", name: "Google Drive", type: "drive", accounts: s.accounts)]
            if !idle {
                s.links = out ? [FlowLink(from: "nas", to: "mac", bps: 1_118_000_000 + w * 21_000_000, jobs: 1), FlowLink(from: "google", to: "mac", bps: 46_000_000 + w * 2_000_000, jobs: 1)]
                              : [FlowLink(from: "mac", to: "nas", bps: 322_000_000 + w * 7_000_000, jobs: 1), FlowLink(from: "nas", to: "google", bps: 76_000_000 + w * 2_000_000, jobs: 1)]
                s.diskWrite = out ? 0 : 322_000_000 + w * 7_000_000; s.diskRead = out ? 1_118_000_000 : 76_000_000
            }
            s.googleQuota = (82_000_000_000, 750_000_000_000)
            s.home = home(idle || !out ? 0 : 46_000_000, idle || out ? 0 : 76_000_000, other: (20_000_000 + w * 2_000_000, 1_400_000), nasRx: 600_000, nasTx: idle || out ? 400_000 : 77_000_000)
            s.nic = [NICRate(name: "en1", kind: "wifi", rx: idle || !out ? 300_000 : 47_000_000, tx: 200_000, linkMbps: 1200, primary: true)]
            return s
        }
        if scene == "trouble" {
            s.nasPaired = true; s.nasReachable = true; s.nasName = "studio-nas"; s.liveFromNAS = true
            s.links = [FlowLink(from: "google", to: "nas", bps: 41_000_000 + w * 2_000_000, jobs: 1)]
            s.laneStates = ["nas>google": .wait(until: Date().addingTimeInterval(3 * 3600)), "mac>google": .error(retryAt: Date().addingTimeInterval(120))]
            s.accounts = ["you@example.com"]
            s.clouds = [CloudNode(id: "google", name: "Google Drive", type: "drive", accounts: s.accounts)]
            s.todayDown = 412_000_000_000; s.todayUp = 750_000_000_000
            s.googleQuota = (750_000_000_000, 750_000_000_000)
            s.home = home(41_000_000, 0, other: nil, router: false, nasRx: 43_000_000, nasTx: 1_000_000)
            s.nic = [NICRate(name: "en1", kind: "wifi", rx: 400_000, tx: 200_000, linkMbps: 1200, primary: true)]
            return s
        }
        s.nasPaired = true; s.nasReachable = true; s.nasName = "studio-nas"; s.liveFromNAS = true
        s.links = [
            FlowLink(from: "google", to: "nas", bps: 112_400_000 + w * 4_000_000, jobs: 2),
            FlowLink(from: "mac", to: "google", bps: 41_800_000 + w * 2_000_000, jobs: 1),
            FlowLink(from: "google", to: "nas", via: "mac", bps: 23_600_000 + w * 1_500_000, jobs: 1),
            FlowLink(from: "nas", to: "mac:edit", bps: 286_000_000 + w * 9_000_000, jobs: 1),
        ]
        s.links.append(FlowLink(from: "remote:baidu", to: "nas", bps: 26_000_000 + w * 1_000_000, jobs: 1, dock: true))
        s.otherMacs = [OtherMac(id: "mac:edit", name: "Edit Bay")]
        s.accounts = ["you@example.com", "studio@example.com"]
        s.clouds = [CloudNode(id: "google", name: "Google Drive", type: "drive", accounts: s.accounts),
                    CloudNode(id: "remote:baidu", name: "百度网盘", type: "baidu", accounts: ["SVIP"])]
        s.diskRead = 291_000_000; s.diskWrite = 118_000_000
        s.todayDown = 1_284_000_000_000; s.todayUp = 212_000_000_000
        s.googleQuota = (312_000_000_000, 750_000_000_000)
        s.dockUsed = 12_000_000_000; s.dockCap = 200_000_000_000
        s.home = home(162_000_000 + w * 5_000_000, 41_800_000, other: (19_000_000 + w * 3_000_000, 2_400_000), nasRx: 168_000_000, nasTx: 292_000_000)
        return s
    }
    var isDemo: Bool { demo }
}
