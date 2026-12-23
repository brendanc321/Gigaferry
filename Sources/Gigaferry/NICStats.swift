import Foundation
import SystemConfiguration
import IOKit

// This Mac's network interfaces (Ethernet, Wi-Fi…) with their live receive / send rates, for the NAS dashboard's
// public-internet / home-network split (POST /api/devices/stats "nic"). 64-bit counters from the routing socket
// (NET_RT_IFLIST2, if_data64); loopback and virtual interfaces (utun, awdl, llw, bridge…) are left out; the interface
// macOS uses for the internet comes first.

struct NICRate: Equatable {
    var name: String
    var kind: String          // ethernet | wifi | other
    var rx: Double            // bytes/s
    var tx: Double
    var linkMbps: Double?
    var primary: Bool
    var json: [String: Any] {
        var o: [String: Any] = ["name": name, "kind": kind, "rx": rx.rounded(), "tx": tx.rounded()]
        if let l = linkMbps { o["linkMbps"] = l.rounded() }
        return o
    }
}

final class NICSampler {
    static let shared = NICSampler()
    private var last: (Date, [String: (UInt64, UInt64)])?
    private var kinds: [String: String] = [:]
    private var kindsAt = Date.distantPast

    nonisolated static func skipped(_ name: String) -> Bool {
        ["lo", "utun", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap", "ipsec", "ppp", "vmenet", "vnic", "pktap", "XHC", "fw", "p2p"].contains { name.hasPrefix($0) }
    }

    /// Counters per interface: name → (rx bytes, tx bytes, link bps, up)
    static func counters() -> [String: (rx: UInt64, tx: UInt64, baud: UInt64, up: Bool)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }
        var out: [String: (UInt64, UInt64, UInt64, Bool)] = [:]
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.load(fromByteOffset: off, as: if_msghdr.self)
                let msglen = Int(hdr.ifm_msglen)
                guard msglen > 0 else { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                    let h2 = raw.load(fromByteOffset: off, as: if_msghdr2.self)
                    var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                    if if_indextoname(UInt32(h2.ifm_index), &nameBuf) != nil {
                        let name = String(cString: nameBuf)
                        let up = (h2.ifm_flags & Int32(IFF_UP)) != 0 && (h2.ifm_flags & Int32(IFF_RUNNING)) != 0
                        out[name] = (h2.ifm_data.ifi_ibytes, h2.ifm_data.ifi_obytes, h2.ifm_data.ifi_baudrate, up)
                    }
                }
                off += msglen
            }
        }
        return out.mapValues { (rx: $0.0, tx: $0.1, baud: $0.2, up: $0.3) }
    }

    /// The adapter's link speed in bit/s. The routing socket's number is really 32 bits wide: 10 Gbps comes back as
    /// 4 294 967 295 ("4.3 Gbps"), so from there on the driver's own number counts; without one, nothing is claimed.
    static func linkBits(baud: UInt64, driver: () -> UInt64?) -> UInt64? {
        if baud > 0 && baud < UInt64(UInt32.max) { return baud }
        guard baud > 0, let d = driver(), d > 0 else { return nil }
        return d
    }
    static func linkMbps(_ name: String, baud: UInt64) -> Double? { linkBits(baud: baud) { driverSpeed(name) }.map { Double($0) / 1e6 } }
    private static func driverSpeed(_ name: String) -> UInt64? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        return (IORegistryEntrySearchCFProperty(s, kIOServicePlane, "IOLinkSpeed" as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? NSNumber)?.uint64Value
    }

    /// The interface macOS sends internet traffic through (e.g. "en0")
    static func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Gigaferry" as CFString, nil, nil),
              let v = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else { return nil }
        return v["PrimaryInterface"] as? String
    }

    private func kind(_ name: String) -> String {
        if Date().timeIntervalSince(kindsAt) > 300 {
            kinds = [:]
            for i in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] {
                guard let bsd = SCNetworkInterfaceGetBSDName(i) as String?, let t = SCNetworkInterfaceGetInterfaceType(i) as String? else { continue }
                kinds[bsd] = t == (kSCNetworkInterfaceTypeIEEE80211 as String) ? "wifi" : t == (kSCNetworkInterfaceTypeEthernet as String) ? "ethernet" : "other"
            }
            kindsAt = Date()
        }
        return kinds[name] ?? "other"
    }

    /// Rates since the previous call (the first call gives zeros)
    func sample(now: Date = Date()) -> [NICRate] {
        let c = Self.counters().filter { !Self.skipped($0.key) && $0.value.up }
        let primary = Self.primaryInterface()
        let prev = last
        last = (now, c.mapValues { ($0.rx, $0.tx) })
        let dt = prev.map { now.timeIntervalSince($0.0) } ?? 0
        var out: [NICRate] = []
        for (name, v) in c {
            var rx = 0.0, tx = 0.0
            if dt > 0.2, let p = prev?.1[name] {
                rx = v.rx >= p.0 ? Double(v.rx - p.0) / dt : 0
                tx = v.tx >= p.1 ? Double(v.tx - p.1) / dt : 0
            }
            // Interfaces that never moved anything (unused ports) stay out
            if v.rx == 0 && v.tx == 0 { continue }
            out.append(NICRate(name: name, kind: kind(name), rx: rx, tx: tx, linkMbps: Self.linkMbps(name, baud: v.baud), primary: name == primary))
        }
        return out.sorted { ($0.primary ? 0 : 1, $0.name) < ($1.primary ? 0 : 1, $1.name) }
    }
}
