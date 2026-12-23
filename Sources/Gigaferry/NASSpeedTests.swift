import Foundation
import Combine

/// The speed tests the NAS runs by itself — NAS ↔ Google Drive and the NAS's own disks — started and followed from the
/// Mac (gigaferry-nas `/api/speedtest`). The numbers are the NAS's: nothing goes through this Mac.
@MainActor
final class NASSpeedTests {
    static let shared = NASSpeedTests()
    enum Kind: String { case google, disk }
    struct Run: Equatable {
        var running = false
        var phase = ""                     // prepare | upload | download | write | read | cleanup
        var fraction: Double = 0           // of the current phase
        var bps: Double = 0
        var error: String?
        var target = ""
    }

    private(set) var google = Run()
    private(set) var disk = Run()
    private(set) var results: [Kind: NASSpeedResult] = [:]
    private let subject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    var running: Bool { google.running || disk.running }

    private init() {}

    func state(_ k: Kind) -> Run { k == .google ? google : disk }
    private func set(_ k: Kind, _ f: (inout Run) -> Void) {
        if k == .google { f(&google) } else { f(&disk) }
        subject.send()
    }
    private static func key(_ k: Kind) -> String { k == .google ? "google>nas" : "nas.disk" }

    /// Latest results the NAS has (also tests started from its web page)
    func reload() async {
        guard let c = NASLink.shared.apiClient, !NASLink.shared.isDemo, let all = try? await c.speedtestResults() else { return }
        for k in [Kind.google, .disk] { results[k] = all[Self.key(k)] }
        subject.send()
    }

    /// Runs one test to the end. `sizeMB` 0: a size that takes a few seconds on a fast line
    @discardableResult
    func run(_ kind: Kind, remote: String? = nil, root: String? = nil, sizeMB: Int = 0) async -> Bool {
        let link = NASLink.shared
        guard !running, let client = link.apiClient, !link.isDemo else { return false }
        let mb = sizeMB > 0 ? sizeMB : kind == .google ? 512 : 1024
        set(kind) { $0 = Run(running: true, phase: "prepare", target: remote ?? root ?? "") }
        do {
            let started = try await client.startSpeedtest(kind: kind.rawValue, remote: remote, root: root, sizeMB: mb)
            var misses = 0
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                do {
                    guard let p = try await client.speedtestCurrent(), p.id == started.id else { break }
                    misses = 0
                    set(kind) { $0.phase = p.phase; $0.bps = p.bps; $0.fraction = p.totalBytes > 0 ? min(1, Double(p.bytes) / Double(p.totalBytes)) : 0 }
                } catch {
                    misses += 1                     // a hiccup isn't the end: the NAS goes on by itself
                    if misses >= 6 { throw error }
                }
            }
            let all = try await client.speedtestResults()
            guard let r = all[Self.key(kind)], r.id == started.id else {
                // Failed: the NAS keeps the reason in its log
                let line = (try? await client.logTail(80))?.last { $0.contains(started.id) && $0.contains("failed") }
                let why = line?.components(separatedBy: "failed: ").last
                throw NASError.server(code: "speedtest_failed", message: Self.plain(why), status: 0)
            }
            results[kind] = r
            for v in all.values { FlowMonitor.shared.noteCapacity(v) }
            set(kind) { $0 = Run(target: $0.target) }
            let a = Format.speed((kind == .google ? r.downBps : r.readBps) ?? 0), b = Format.speed((kind == .google ? r.upBps : r.writeBps) ?? 0)
            link.engine?.addLog(.success, kind == .google
                ? L("测速：NAS ↔ Google Drive：下载 \(a)，上传 \(b)", "Speed test: NAS ↔ Google Drive: down \(a), up \(b)")
                : L("测速：NAS 硬盘：读 \(a)，写 \(b)", "Speed test: NAS disks: read \(a), write \(b)"))
            return true
        } catch {
            let e = error as? NASError
            let text: String
            switch e?.code {
            case "busy": text = L("NAS 正在传输。先暂停 NAS 的任务再测，不然测不准。", "The NAS is transferring. Pause its tasks first, or the numbers mean little.")
            case "speedtest_running": text = L("NAS 正在跑另一个测速，等它结束再试。", "The NAS is already running a speed test. Try again when it's done.")
            default: text = error.localizedDescription
            }
            set(kind) { $0 = Run(error: text, target: $0.target) }
            return false
        }
    }

    /// The NAS's reason in plain words
    static func plain(_ why: String?) -> String {
        guard let w = why?.trimmingCharacters(in: .whitespacesAndNewlines), !w.isEmpty else {
            return L("测速没有完成，NAS 没说原因。", "The test didn't finish and the NAS gave no reason.")
        }
        if w.contains("no space left") { return L("NAS 上的空间不够测速用。", "There isn't enough free space on the NAS for the test.") }
        if w.contains("rateLimitExceeded") || w.contains("userRateLimitExceeded") || w.contains("rate_limit") {
            return L("Google 说现在请求太多，过几分钟再试。", "Google says there are too many requests right now. Try again in a few minutes.")
        }
        if w.contains("storageQuotaExceeded") { return L("这个 Google Drive 满了，没法测上传。", "This Google Drive is full, so upload can't be tested.") }
        if w.contains("invalid_grant") || w.contains("token") { return L("NAS 上的 Google 登录过期了。在「设置 → Gigaferry NAS」里再发送一次。", "The NAS's Google sign-in has expired. Send it again in Settings → Gigaferry NAS.") }
        return L("测速没有完成：", "The test didn't finish: ") + w
    }

    func testSet(google g: NASSpeedResult?, disk d: NASSpeedResult?) { results = [:]; results[.google] = g; results[.disk] = d; subject.send() }
}

/// What the measured numbers mean for the things people do with a NAS: the slowest part decides
enum SpeedVerdict {
    enum Part { case network, disk, internet }
    struct Line: Equatable { var bps: Double; var slowest: Part }

    /// Pure: the slowest of the measured parts; nil until every part has been measured
    static func slowest(_ parts: [(Part, Double?)]) -> Line? {
        var best: Line?
        for (p, v) in parts {
            guard let v, v > 0 else { return nil }
            if best == nil || v < best!.bps { best = Line(bps: v, slowest: p) }
        }
        return best
    }
    /// A read much faster than the write came out of the NAS's memory (ZFS keeps what was just written)
    static func readIsCached(_ r: NASSpeedResult) -> Bool {
        guard let rd = r.readBps, let wr = r.writeBps, wr > 0 else { return false }
        return rd > wr * 2
    }
    /// What the disks can be counted on for when reading: the write speed when the read was served from memory
    static func honestRead(_ r: NASSpeedResult) -> Double? { readIsCached(r) ? r.writeBps : r.readBps }
    static func name(_ p: Part) -> String {
        switch p {
        case .network: return L("这台 Mac 和 NAS 之间的网络", "the network between this Mac and the NAS")
        case .disk: return L("NAS 的硬盘", "the NAS's disks")
        case .internet: return L("家里的宽带或 Google", "your internet line or Google")
        }
    }
    /// Time for 1 TB, with Google's 750 GB a day for uploads
    static func perTB(_ bps: Double, toGoogle: Bool) -> String {
        let secs = 1e12 / bps
        if toGoogle, bps * 86400 > 750e9 {
            return L("1 TB 要分两天：Google 每天最多收 750 GB（传 750 GB 约 \(rough(750e9 / bps))）。", "1 TB takes two days: Google accepts 750 GB a day (750 GB in about \(rough(750e9 / bps))).")
        }
        return L("1 TB 约 \(rough(secs))。", "1 TB in about \(rough(secs)).")
    }
    static func rough(_ secs: Double) -> String {
        if secs < 5400 { return L("\(max(1, Int((secs / 60).rounded()))) 分钟", "\(max(1, Int((secs / 60).rounded()))) min") }
        if secs < 48 * 3600 { let h = String(format: "%.1f", secs / 3600); return L("\(h) 小时", "\(h) hours") }
        let d = String(format: "%.1f", secs / 86400); return L("\(d) 天", "\(d) days")
    }
}
