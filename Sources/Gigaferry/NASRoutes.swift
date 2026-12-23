import Foundation
import Combine
import Network
import SystemConfiguration

// How this Mac reaches the paired NAS. A NAS often has several addresses at once — a 10 Gbps cable straight into the
// Mac (192.168.77.1), the home router (192.168.1.20), a VPN such as Tailscale (100.x) — and only one was ever stored,
// so the Mac could sit on Wi-Fi next to a 10 Gbps cable without anyone noticing. This keeps every address of the NAS,
// finds out which adapter each one leaves through (and how fast that adapter is), finds the others by the NAS's own
// name on the local network, and uses the fastest one that answers.

/// One way from this Mac to the NAS
struct NASRoute: Equatable {
    enum Medium: String { case ethernet, wifi, vpn, thisMac, other }
    enum State: Equatable { case unknown, ok, failed(String) }

    var address: String               // "http://192.168.77.1:8687"
    var adapter: String?              // "en10"
    var adapterName: String?          // "Thunderbolt Ethernet Slot 3"
    var medium: Medium = .other
    var linkMbps: Double?
    /// The NAS is on this adapter's own network and the adapter isn't the one used for the internet: a cable (or
    /// switch) between the two that doesn't involve the home router
    var direct = false
    var latencyMs: Double?
    var state: State = .unknown
    var down: Double?, up: Double?    // last speed test over this route, bytes/s
    var testedAt: Date?

    var host: String { URL(string: address)?.host ?? address }
    var isUp: Bool { state == .ok }

    /// What this route can probably move, bytes/s: measured when there's a recent test, else a careful estimate from
    /// the adapter (cable ≈ 94 % of the link, Wi-Fi about half, a VPN depends on the internet line)
    var score: Double {
        if let d = down, let u = up, let t = testedAt, Date().timeIntervalSince(t) < 30 * 86400 { return min(d, u) }
        let line = (linkMbps ?? (medium == .ethernet ? 1000 : 300)) * 1_000_000 / 8
        switch medium {
        case .ethernet, .thisMac: return line * 0.94
        case .wifi: return line * 0.5
        case .vpn: return min(line, 12_500_000) * 0.5
        case .other: return line * 0.4
        }
    }

    /// "10 Gbps direct cable", "1 Gbps cable, via the home network", "Wi-Fi, …"
    var title: String {
        let speed = linkMbps.map { FlowFormat.link(mbps: $0) + " " } ?? ""
        switch medium {
        case .ethernet: return speed + (direct ? L("网线直连", "direct cable") : L("网线，经家里的网络", "cable, via the home network"))
        case .wifi: return direct ? L("Wi-Fi 直连", "Direct Wi-Fi") : L("Wi-Fi，经家里的网络", "Wi-Fi, via the home network")
        case .vpn: return L("VPN（例如 Tailscale）", "VPN (e.g. Tailscale)")
        case .thisMac: return L("就在这台 Mac 上", "On this Mac itself")
        case .other: return L("网络", "Network")
        }
    }
    var symbol: String {
        switch medium {
        case .ethernet: return direct ? "cable.connector" : "network"
        case .wifi: return "wifi"
        case .vpn: return "lock.shield"
        case .thisMac: return "desktopcomputer"
        case .other: return "network"
        }
    }

    /// Pure: the route to use. The current one stays unless it's down or another is clearly (25 %) faster, so two
    /// similar routes don't swap back and forth.
    static func best(_ routes: [NASRoute], current: String?) -> NASRoute? {
        let up = routes.filter(\.isUp)
        guard let top = up.max(by: { $0.score < $1.score }) else { return nil }
        if let c = up.first(where: { $0.address == current }), top.score < c.score * 1.25 { return c }
        return top
    }
}

/// Which adapter a connection to a host leaves through (asks the routing table with an unsent UDP socket)
enum RouteProbe {
    struct Adapter: Equatable { var name: String; var displayName: String?; var medium: NASRoute.Medium; var linkMbps: Double?; var direct: Bool }

    /// Numeric IPv4 addresses of a host name (or the address itself). Blocking: call off the main thread.
    static func ipv4(_ host: String) -> [String] {
        NASVolumeMatcher.systemResolve(host).filter { $0.split(separator: ".").count == 4 && !$0.contains(":") }.sorted()
    }

    /// The local address the kernel would use to reach `ip` (nothing is sent)
    static func localAddress(toward ip: String) -> String? {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(9).bigEndian; a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { return nil }
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return nil }
        defer { close(s) }
        let len = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, len) } }) == 0 else { return nil }
        var l = sockaddr_in(), n = len
        guard withUnsafeMutablePointer(to: &l, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &n) } }) == 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &l.sin_addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    /// (adapter, netmask) that owns a local IPv4 address
    static func owner(of local: String) -> (name: String, mask: UInt32)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            if let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0, String(cString: buf) == local {
                    let mask = i.pointee.ifa_netmask?.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) } ?? 0
                    return (String(cString: i.pointee.ifa_name), mask)
                }
            }
            p = i.pointee.ifa_next
        }
        return nil
    }

    static func number(_ ip: String) -> UInt32? {
        let p = ip.split(separator: ".").compactMap { UInt32($0) }
        guard p.count == 4, p.allSatisfy({ $0 < 256 }) else { return nil }
        return p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]
    }
    static func sameNetwork(_ a: String, _ b: String, mask: UInt32) -> Bool {
        guard let x = number(a), let y = number(b), mask != 0 else { return false }
        return x & mask == y & mask
    }

    /// Blocking: call off the main thread
    static func adapter(toward host: String) -> Adapter? {
        guard let ip = ipv4(host).first, let local = localAddress(toward: ip), let own = owner(of: local) else { return nil }
        if own.name.hasPrefix("lo") { return Adapter(name: own.name, displayName: nil, medium: .thisMac, linkMbps: nil, direct: true) }
        if ["utun", "ipsec", "ppp"].contains(where: { own.name.hasPrefix($0) }) {
            return Adapter(name: own.name, displayName: nil, medium: .vpn, linkMbps: nil, direct: false)
        }
        var medium = NASRoute.Medium.other
        var shown: String?
        for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] where SCNetworkInterfaceGetBSDName(i) as String? == own.name {
            shown = SCNetworkInterfaceGetLocalizedDisplayName(i) as String?
            let t = SCNetworkInterfaceGetInterfaceType(i) as String?
            if t == kSCNetworkInterfaceTypeIEEE80211 as String { medium = .wifi }
            else if t == kSCNetworkInterfaceTypeEthernet as String || own.name.hasPrefix("bridge") { medium = .ethernet }
        }
        let baud = NICSampler.counters()[own.name]?.baud ?? 0
        let direct = own.name != NICSampler.primaryInterface() && sameNetwork(ip, local, mask: own.mask)
        return Adapter(name: own.name, displayName: shown, medium: medium, linkMbps: NICSampler.linkMbps(own.name, baud: baud), direct: direct)
    }
}

/// Every known way to the paired NAS, kept fresh, with the choice between them
@MainActor
final class NASRoutes {
    static let shared = NASRoutes()

    private(set) var routes: [NASRoute] = []
    private(set) var checking = false
    private let subject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    /// Use the fastest route that answers (default). Off: the one the user picked stays, even when it's slower.
    var automatic: Bool {
        get { (Prefs.object(forKey: "cf.nas.routeAuto") as? Bool) ?? true }
        set { Prefs.set(newValue, forKey: "cf.nas.routeAuto"); subject.send(); if newValue { refresh() } }
    }
    var active: NASRoute? { routes.first { $0.address == NASLink.shared.pairing?.address } }

    private var monitor: NWPathMonitor?
    private var lastPath = ""
    private var debounce: Timer?
    private var again = false
    private var lastRun = Date.distantPast
    /// Name lookups (self-test: stands in for the local network)
    var resolver: @Sendable (String) -> [String] = { RouteProbe.ipv4($0) }

    private init() {}

    /// Watch for cables and Wi-Fi coming and going (NASLink.start; harmless until paired)
    func start() {
        guard monitor == nil, !NASLink.shared.isDemo else { if NASLink.shared.isDemo { loadDemo() }; return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let sig = "\(path.status)|" + path.availableInterfaces.map(\.name).joined(separator: ",")
            Task { @MainActor in NASRoutes.shared.pathChanged(sig) }
        }
        m.start(queue: DispatchQueue(label: "gigaferry.nas-routes"))
        monitor = m
    }

    private func pathChanged(_ sig: String) {
        guard sig != lastPath else { return }
        lastPath = sig
        debounce?.invalidate()
        // An adapter needs a moment to get its address after a cable goes in
        let t = Timer(timeInterval: 2, repeats: false) { _ in MainActor.assumeIsolated { NASRoutes.shared.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        debounce = t
    }

    /// The NAS stopped answering on the current route: look for another way (at most every 20 s)
    func currentRouteFailed() {
        guard automatic, Date().timeIntervalSince(lastRun) > 20 else { return }
        refresh()
    }

    func reset() { routes = []; subject.send() }

    func refresh() { Task { await check() } }

    /// Check every address, look for new ones, and switch when a clearly better one answers
    func check() async {
        let link = NASLink.shared
        guard let p = link.pairing, !link.isDemo else { return }
        if checking { again = true; return }
        checking = true; lastRun = Date(); subject.send()
        repeat {
            again = false
            guard let now = link.pairing, now.token == p.token else { break }     // read again: an address may be new
            await pass(now)
        } while again
        checking = false
        subject.send()
    }

    private func pass(_ paired: NASPairing) async {
        let link = NASLink.shared
        // 1. The addresses we have: show and use them right away
        let known = paired.allAddresses
        var found: [NASRoute] = []
        await withTaskGroup(of: NASRoute.self) { g in
            for a in known { g.addTask { await Self.probe(a) } }
            for await r in g { found.append(r) }
        }
        guard link.pairing?.token == paired.token else { return }    // disconnected or paired again meanwhile
        publish(found, order: known)

        // 2. Every other address the NAS's own name leads to, on the port we already use (http only: an https
        //    certificate is for one name)
        guard let u = paired.url, u.scheme == "http", let name = paired.hostname, !name.isEmpty, !name.contains(" ") else { return }
        let port = u.port ?? NASAddress.defaultPort
        let look = resolver
        let ips = await Task.detached { look(name.contains(".") ? name : name + ".local") }.value
        let candidates = ips.prefix(8).map { "http://\($0):\(port)" }.filter { !known.contains($0) }
        guard !candidates.isEmpty else { return }
        var new: [NASRoute] = []
        await withTaskGroup(of: NASRoute?.self) { g in
            // Counts only when the same NAS answers there: it must accept this Mac's pairing
            for a in candidates {
                g.addTask {
                    let r = await Self.probe(a)
                    guard r.isUp, await Self.sameNAS(a, token: paired.token, hostname: paired.hostname) else { return nil }
                    return r
                }
            }
            for await r in g { if let r { new.append(r) } }
        }
        guard link.pairing?.token == paired.token, !new.isEmpty else { return }
        link.addAddresses(new.map(\.address))
        publish(found + new, order: known + candidates)
    }

    private func publish(_ found: [NASRoute], order: [String]) {
        let link = NASLink.shared
        routes = found.sorted { (order.firstIndex(of: $0.address) ?? 99) < (order.firstIndex(of: $1.address) ?? 99) }.map(withResults)
        if automatic, let b = NASRoute.best(routes, current: link.pairing?.address), b.address != link.pairing?.address { link.use(b) }
        subject.send()
    }

    /// Does a Gigaferry NAS answer here, how fast, and through which adapter? (No token is sent.)
    nonisolated static func probe(_ address: String) async -> NASRoute {
        var r = NASRoute(address: address)
        guard let u = URL(string: address), let host = u.host else { r.state = .failed(NASError.badAddress.localizedDescription); return r }
        if let a = await Task.detached(operation: { RouteProbe.adapter(toward: host) }).value {
            r.adapter = a.name; r.adapterName = a.displayName; r.medium = a.medium; r.linkMbps = a.linkMbps; r.direct = a.direct
        }
        let c = NASClient(base: u, token: nil, timeout: 4)
        do {
            _ = try await c.health()             // opens the connection
            let t = Date()
            _ = try await c.health()             // the round trip alone
            r.latencyMs = Date().timeIntervalSince(t) * 1000
            r.state = .ok
        } catch { r.state = .failed((error as? NASError)?.shortReason ?? error.localizedDescription) }
        return r
    }

    nonisolated static func sameNAS(_ address: String, token: String, hostname: String?) async -> Bool {
        guard let u = URL(string: address), let st = try? await NASClient(base: u, token: token, timeout: 5).status() else { return false }
        guard let h = hostname, !h.isEmpty else { return true }
        return st.hostname == h
    }

    // MARK: What the user does

    func use(_ address: String) {
        guard let r = routes.first(where: { $0.address == address }) else { return }
        Prefs.set(false, forKey: "cf.nas.routeAuto")
        NASLink.shared.use(r)
        subject.send()
    }

    /// Add an address by hand (a VPN address, say). Accepted only when this same NAS answers there.
    func add(_ raw: String) async throws {
        let link = NASLink.shared
        guard let p = link.pairing else { throw NASError.notPaired }
        guard let u = NASAddress.normalize(raw) else { throw NASError.badAddress }
        guard !p.allAddresses.contains(u.absoluteString) else { return }
        let r = await Self.probe(u.absoluteString)
        if case .failed(let why) = r.state { throw NASError.unreachable(why) }
        guard await Self.sameNAS(u.absoluteString, token: p.token, hostname: p.hostname) else {
            throw NASError.server(code: "other_nas", message: L("这个地址上是另一台 NAS，不是「\(link.hostname)」。", "A different NAS answers there, not “\(link.hostname)”."), status: 0)
        }
        link.addAddresses([u.absoluteString])
        await check()
    }

    func remove(_ address: String) {
        NASLink.shared.removeAddress(address)
        routes.removeAll { $0.address == address }
        subject.send()
    }

    // MARK: Speed-test results per route

    private static let resultsKey = "cf.nas.routeResults"
    func noteResult(_ address: String, down: Double, up: Double) {
        var all = Prefs.dictionary(forKey: Self.resultsKey) ?? [:]
        all[address] = ["down": down, "up": up, "at": Date()] as [String: Any]
        Prefs.set(all, forKey: Self.resultsKey)
        routes = routes.map(withResults)
        subject.send()
    }
    private func withResults(_ r: NASRoute) -> NASRoute {
        guard let d = Prefs.dictionary(forKey: Self.resultsKey)?[r.address] as? [String: Any] else { return r }
        var r = r
        r.down = d["down"] as? Double; r.up = d["up"] as? Double; r.testedAt = d["at"] as? Date
        return r
    }

    // MARK: Snapshots

    func loadDemo() {
        let at = Date().addingTimeInterval(-3600)
        routes = [NASRoute(address: "http://192.168.77.1:8686", adapter: "en10", adapterName: "Thunderbolt Ethernet", medium: .ethernet, linkMbps: 10_000,
                           direct: true, latencyMs: 0.6, state: .ok, down: 912e6, up: 874e6, testedAt: at),
                  NASRoute(address: "http://192.168.1.20:8686", adapter: "en1", adapterName: "Wi-Fi", medium: .wifi, linkMbps: 1200,
                           direct: false, latencyMs: 5.2, state: .ok, down: 78e6, up: 71e6, testedAt: at),
                  NASRoute(address: "http://100.84.12.7:8686", adapter: "utun4", medium: .vpn, state: .failed(L("没有回应", "No answer")))]
        subject.send()
    }
    func testSet(_ r: [NASRoute]) { routes = r; subject.send() }
}
