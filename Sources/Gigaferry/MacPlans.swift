import AppKit
import CoreServices

// Backup plans the paired NAS assigns to this Mac (gigaferry-nas docs/BACKUP.md, route 1 for iCloud Drive: through the
// always-on Mac). The NAS keeps the plans; this Mac fetches its own (`GET /api/device/plans`), runs them and reports each
// destination (`POST /api/device/plans/{id}/report`).
//   · Sources: a folder on this Mac, or a folder in iCloud Drive (~/Library/Mobile Documents/com~apple~CloudDocs).
//   · iCloud: files that are only in iCloud ("optimised storage") are downloaded in bounded batches (never more than
//     2 GB at once, and only while ≥ 10 GB stays free), copied, then given back to iCloud (evicted) — only the ones that
//     were cloud-only before, so nothing the user keeps on this Mac is ever evicted. Files iCloud can't deliver are
//     skipped and named in the report.
//   · Destinations: a NAS folder (this Mac sends changed files with the NAS upload API) and/or a cloud folder (an upload
//     task in this Mac's queue; rclone skips what's already there).
//   · Triggers: continuous (FSEvents, 2 minutes after the last change, at most 30 minutes after the first), scheduled
//     (every N hours / daily / weekly at a time, with an optional window), manual ("Run now" on the NAS).

/// What iCloud can tell about a file (FileManager on a real Mac; a fake one in self-tests)
protocol Ubiquity: AnyObject {
    func isCloudOnly(_ url: URL) -> Bool
    /// The real size of a cloud-only file (known without downloading it)
    func logicalSize(_ url: URL) -> Int64?
    func startDownload(_ url: URL) throws
    func downloadFailed(_ url: URL) -> String?
    func evict(_ url: URL)
}

final class SystemUbiquity: Ubiquity {
    func isCloudOnly(_ url: URL) -> Bool {
        if url.lastPathComponent.hasPrefix("."), url.pathExtension == "icloud" { return true }   // older placeholder files
        guard let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]), v.isUbiquitousItem == true else { return false }
        return v.ubiquitousItemDownloadingStatus != .current && v.ubiquitousItemDownloadingStatus != .downloaded
    }
    func logicalSize(_ url: URL) -> Int64? { (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) }
    func startDownload(_ url: URL) throws { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
    func downloadFailed(_ url: URL) -> String? {
        (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?.ubiquitousItemDownloadingError?.localizedDescription
    }
    func evict(_ url: URL) { try? FileManager.default.evictUbiquitousItem(at: url) }
}

/// Self-tests: listed files are "in iCloud only" (empty on disk); a download copies them from a store after a moment
final class FakeUbiquity: Ubiquity {
    var cloudOnly: Set<String> = []      // absolute paths
    var unavailable: Set<String> = []
    var store: [String: Data] = [:]
    var downloaded: [String] = []
    var evicted: [String] = []
    func isCloudOnly(_ url: URL) -> Bool { cloudOnly.contains(url.path) }
    func logicalSize(_ url: URL) -> Int64? { store[url.path].map { Int64($0.count) } }
    /// Like iCloud: a file keeps its modification date when it's downloaded or given back
    private func keepDate(_ url: URL, _ body: () -> Void) {
        let d = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        body()
        if let d { try? FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: url.path) }
    }
    func startDownload(_ url: URL) throws {
        let p = url.path
        guard !unavailable.contains(p) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
            if let d = store[p] { keepDate(url) { try? d.write(to: url) }; cloudOnly.remove(p); downloaded.append(p) }
        }
    }
    func downloadFailed(_ url: URL) -> String? { unavailable.contains(url.path) ? "iCloud couldn't download this item" : nil }
    func evict(_ url: URL) { keepDate(url) { try? Data().write(to: url) }; cloudOnly.insert(url.path); evicted.append(url.path) }
}

struct DevicePlan: Decodable, Equatable {
    struct Source: Decodable, Equatable { var type: String; var path: String; var kind: String?; var label: String? }
    struct Dest: Decodable, Equatable { var id: String; var endpoint: NASEndpoint }
    struct Window: Decodable, Equatable { var from: String; var to: String }
    struct Trigger: Decodable, Equatable { var kind: String; var every: String?; var hours: Int?; var at: String?; var weekday: Int?; var window: Window? }
    var id: String
    var name: String
    var enabled: Bool
    var source: Source
    var dests: [Dest]
    var trigger: Trigger
    var policy: String
    var runRequestedAt: String?
}

@MainActor
final class MacPlanRunner {
    static let shared = MacPlanRunner()

    private weak var engine: QueueEngine?
    private var timer: Timer?
    private(set) var plans: [DevicePlan] = []
    private var lastRun: [String: Date] = [:]
    private var handledRequest: [String: String] = [:]
    private var dirtySince: [String: Date] = [:]
    private var lastChange: [String: Date] = [:]
    private var running: Set<String> = []
    private var watchers: [String: FSEventStreamRef] = [:]
    private var watchedPath: [String: String] = [:]
    private var snapshots: [String: [String: (Int64, Double)]] = [:]
    private(set) var lastResult: [String: String] = [:]   // plan id → one line for the Settings card
    private(set) var runCount = 0
    var isBusy: Bool { !running.isEmpty }
    private(set) var lastNeeded: [String] = []   // self-test diagnostics: what the last run had to copy
    private var lastFetch: Date = .distantPast

    // Self-test knobs
    var ubiquity: Ubiquity = SystemUbiquity()
    var testICloudRoot: URL?
    var debounce: TimeInterval { isTestDataDir ? (Double(ProcessInfo.processInfo.environment["GIGAFERRY_PLAN_DEBOUNCE_S"] ?? "") ?? 120) : 120 }
    var fetchEvery: TimeInterval { isTestDataDir ? 2 : 60 }
    nonisolated static let batchBytes: Int64 = 2_000_000_000
    nonisolated static let reserveBytes: Int64 = 10_000_000_000

    static var iCloudRoot: URL {
        if isTestDataDir, let t = MacPlanRunner.shared.testICloudRoot { return t }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    func start(engine: QueueEngine) {
        self.engine = engine
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refreshNow() { lastFetch = .distantPast; tick() }

    private func tick() {
        let link = NASLink.shared
        guard link.isPaired, !link.isDemo, let client = link.apiClient else { stopAllWatchers(); plans = []; return }
        if Date().timeIntervalSince(lastFetch) >= fetchEvery {
            lastFetch = Date()
            Task { @MainActor in
                guard let (st, data) = try? await client.raw("GET", "device/plans"), st == 200,
                      let list = try? JSONDecoder().decode([DevicePlan].self, from: data) else { return }
                if list != self.plans { self.plans = list; self.syncWatchers() }
                self.evaluate()
            }
        } else {
            evaluate()
        }
    }

    func sourceURL(_ p: DevicePlan) -> URL {
        if p.source.kind == "icloud" {
            let rel = p.source.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return rel.isEmpty ? Self.iCloudRoot : Self.iCloudRoot.appendingPathComponent(rel, isDirectory: true)
        }
        return URL(fileURLWithPath: (p.source.path as NSString).expandingTildeInPath, isDirectory: true)
    }

    // MARK: When to run

    private func evaluate(now: Date = Date()) {
        for p in plans where p.enabled && !running.contains(p.id) {
            if let r = p.runRequestedAt, handledRequest[p.id] != r { handledRequest[p.id] = r; run(p, why: L("NAS 上点了「立即运行」", "“Run now” on the NAS")); continue }
            guard Self.insideWindow(p.trigger.window, now) else { continue }
            switch p.trigger.kind {
            case "continuous":
                if lastRun[p.id] == nil { run(p, why: L("第一次完整备份", "first full backup")); continue }
                if let first = dirtySince[p.id], let last = lastChange[p.id],
                   now.timeIntervalSince(last) >= debounce || now.timeIntervalSince(first) >= 1800 {
                    run(p, why: L("有文件改动", "files changed"))
                }
            case "schedule":
                if let due = Self.nextDue(p.trigger, after: lastRun[p.id]), due <= now { run(p, why: L("按计划", "scheduled")) }
            default: break
            }
        }
    }

    nonisolated static func insideWindow(_ w: DevicePlan.Window?, _ now: Date) -> Bool {
        guard let w, let a = minutes(w.from), let b = minutes(w.to), a != b else { return true }
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return a < b ? (m >= a && m < b) : (m >= a || m < b)
    }
    nonisolated static func minutes(_ s: String) -> Int? {
        let p = s.split(separator: ":").compactMap { Int($0) }
        return p.count == 2 ? p[0] * 60 + p[1] : nil
    }
    /// The next scheduled run after the last one (no last run → now: a missed run happens once at start)
    nonisolated static func nextDue(_ t: DevicePlan.Trigger, after last: Date?) -> Date? {
        guard let last else { return Date.distantPast }
        let cal = Calendar.current
        switch t.every {
        case "hours": return last.addingTimeInterval(Double(max(1, t.hours ?? 24)) * 3600)
        case "day", "week":
            guard let m = minutes(t.at ?? "03:00") else { return nil }
            var d = cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: last) ?? last
            if d <= last { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
            if t.every == "week", let wd = t.weekday {
                while (cal.component(.weekday, from: d) - 1) != wd { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
            }
            return d
        default: return nil
        }
    }

    // MARK: FSEvents (continuous plans)

    private func syncWatchers() {
        let wanted = Dictionary(uniqueKeysWithValues: plans.filter { $0.enabled && $0.trigger.kind == "continuous" }.map { ($0.id, sourceURL($0).path) })
        for (id, s) in watchers where wanted[id] != watchedPath[id] {
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            watchers[id] = nil; watchedPath[id] = nil
        }
        for (id, path) in wanted where watchers[id] == nil {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let ctx = Unmanaged.passRetained(WatchBox(id: id)).toOpaque()
            var context = FSEventStreamContext(version: 0, info: ctx, retain: nil, release: { p in p.map { Unmanaged<WatchBox>.fromOpaque($0).release() } }, copyDescription: nil)
            let cb: FSEventStreamCallback = { _, info, n, paths, _, _ in
                guard let info else { return }
                let box = Unmanaged<WatchBox>.fromOpaque(info).takeUnretainedValue()
                let arr = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
                let id = box.id
                DispatchQueue.main.async { MainActor.assumeIsolated { MacPlanRunner.shared.changed(id, paths: Array(arr.prefix(n))) } }
            }
            guard let s = FSEventStreamCreate(nil, cb, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                              FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)) else { continue }
            FSEventStreamSetDispatchQueue(s, DispatchQueue.global(qos: .utility))
            FSEventStreamStart(s)
            watchers[id] = s; watchedPath[id] = path
        }
    }
    private func stopAllWatchers() {
        for (_, s) in watchers { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
        watchers = [:]; watchedPath = [:]
    }

    /// A change counts only if a file's size or time differs from what the last run copied (iCloud downloads and
    /// evictions done by the backup itself don't trigger another run)
    private var pendingEvents: [String: [String]] = [:]
    func changed(_ id: String, paths: [String]) {
        // While the plan runs its own downloads / evictions cause events: look at them once it's done
        if running.contains(id) { pendingEvents[id, default: []] += paths; return }
        let snap = snapshots[id] ?? [:]
        let fm = FileManager.default
        let real = paths.contains { p in
            let name = (p as NSString).lastPathComponent
            if name == ".DS_Store" || JunkFiles.isJunkPath(name) { return false }
            guard let a = try? fm.attributesOfItem(atPath: p) else { return snap[p] != nil }   // deleted
            if (a[.type] as? FileAttributeType) == .typeDirectory { return false }
            let u = URL(fileURLWithPath: p)
            let size = ubiquity.isCloudOnly(u) ? (ubiquity.logicalSize(u) ?? -1) : ((a[.size] as? NSNumber)?.int64Value ?? -1)
            let mt = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            guard let s = snap[p] else { return true }
            return s.0 != size || abs(s.1 - mt) > 1
        }
        guard real else { return }
        if dirtySince[id] == nil { dirtySince[id] = Date() }
        lastChange[id] = Date()
    }

    // MARK: Running a plan

    private func run(_ p: DevicePlan, why: String) {
        guard let client = NASLink.shared.apiClient else { return }
        running.insert(p.id)
        runCount += 1
        dirtySince[p.id] = nil; lastChange[p.id] = nil
        engine?.addLog(.info, L("备份计划「\(p.name)」开始（\(why)）", "Backup plan “\(p.name)” started (\(why))"))
        Task { @MainActor in
            await self.execute(p, client: client)
            self.running.remove(p.id)
            self.lastRun[p.id] = Date()
            if let ev = self.pendingEvents.removeValue(forKey: p.id), !ev.isEmpty { self.changed(p.id, paths: ev) }
        }
    }

    struct Item { var url: URL; var rel: String; var size: Int64; var mtime: Date; var cloudOnly: Bool }

    /// Files under the source (junk and Gigaferry's own folders left out), and what couldn't be read. A file that is only
    /// missing from the list because its folder couldn't be opened must never count as deleted.
    func listSource(_ root: URL) -> (items: [Item], unread: [String]) {
        let fm = FileManager.default
        var unread: [String] = []
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isDirectoryKey], options: [],
                                     errorHandler: { u, _ in unread.append(u.lastPathComponent); return true }) else { return ([], [root.lastPathComponent]) }
        var out: [Item] = []
        let base = root.standardizedFileURL.path
        while let u = en.nextObject() as? URL {
            let name = u.lastPathComponent
            if name.hasPrefix("_Gigaferry-") || name.hasPrefix("_CloudFerry-") { en.skipDescendants(); continue }
            var url = u, cloud = false
            if name.hasPrefix("."), u.pathExtension == "icloud" {   // ".clip.mov.icloud" stands for "clip.mov"
                url = u.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7)))
                cloud = true
            } else if name.hasPrefix(".") || JunkFiles.isJunkPath(name) { continue }
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else { unread.append(name); continue }
            guard v.isRegularFile == true || cloud else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            cloud = cloud || ubiquity.isCloudOnly(url)
            let size = cloud ? (ubiquity.logicalSize(url) ?? Int64(v.fileSize ?? 0)) : Int64(v.fileSize ?? 0)
            out.append(Item(url: url, rel: rel, size: size, mtime: v.contentModificationDate ?? Date(), cloudOnly: cloud))
        }
        return (out.sorted { $0.rel < $1.rel }, unread)
    }

    /// Cloud-only files in batches: each ≤ 2 GB and never leaving less than 10 GB free (pure; self-tested)
    nonisolated static func batches(_ sizes: [Int64], free: Int64, cap: Int64 = MacPlanRunner.batchBytes, reserve: Int64 = MacPlanRunner.reserveBytes) -> [[Int]]? {
        let room = min(cap, free - reserve)
        guard room > 0 else { return sizes.isEmpty ? [] : nil }
        var out: [[Int]] = [], cur: [Int] = [], sum: Int64 = 0
        for (i, s) in sizes.enumerated() {
            if !cur.isEmpty && sum + s > room { out.append(cur); cur = []; sum = 0 }
            if s > room && cur.isEmpty { if s > free - reserve { return nil } }
            cur.append(i); sum += s
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private func report(_ client: NASClient, _ p: DevicePlan, leg: String, _ body: [String: Any]) async {
        var b = body; b["leg"] = leg
        _ = try? await client.raw("POST", "device/plans/\(NASClient.encode(p.id))/report", body: b)
    }

    private func execute(_ p: DevicePlan, client: NASClient) async {
        let root = sourceURL(p)
        let iso = ISO8601DateFormatter()
        let started = iso.string(from: Date())
        for d in p.dests { await report(client, p, leg: d.id, ["state": "running", "startedAt": started, "bytes": 0, "files": 0]) }
        guard FileManager.default.fileExists(atPath: root.path) else {
            let msg = p.source.kind == "icloud" ? L("这台 Mac 的 iCloud 云盘里没有「\(p.source.path)」。", "“\(p.source.path)” isn't in this Mac's iCloud Drive.")
                                                : L("这台 Mac 上没有「\(p.source.path)」。", "“\(p.source.path)” isn't on this Mac.")
            for d in p.dests { await report(client, p, leg: d.id, ["state": "failed", "bytes": 0, "files": 0, "error": ["code": "source_missing", "message": msg]]) }
            finishNote(p, ok: false, msg)
            return
        }
        let (items, unread) = listSource(root)
        let protectedBytes = items.reduce(Int64(0)) { $0 + $1.size }
        // What each destination already has (same size and time = nothing to do; iCloud files are only downloaded
        // when some destination still needs them)
        var have: [String: [String: (Int64, Date?)]] = [:]
        var totals: [String: (bytes: Int64, files: Int64, error: String?)] = [:]
        for d in p.dests {
            do { have[d.id] = try await existing(d, client: client) }
            catch { totals[d.id] = (0, 0, error.localizedDescription) }
        }
        func needs(_ d: DevicePlan.Dest, _ it: Item) -> Bool {
            guard let t = have[d.id]?[it.rel] else { return true }
            return t.0 != it.size || abs((t.1?.timeIntervalSince1970 ?? 0) - it.mtime.timeIntervalSince1970) > 2
        }
        let needed = items.filter { it in p.dests.contains { totals[$0.id]?.error == nil && needs($0, it) } }
        lastNeeded = needed.map(\.rel)
        let local = needed.filter { !$0.cloudOnly }, cloud = needed.filter(\.cloudOnly)
        var skipped: [String] = []
        var groups: [[Item]] = local.isEmpty ? [] : [local]
        if !cloud.isEmpty {
            let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? Int64.max / 4
            guard let bs = Self.batches(cloud.map(\.size), free: free) else {
                let msg = L("磁盘空间不够，没法先把 iCloud 文件下载下来（至少要留 10 GB）。", "Not enough free space to fetch the iCloud files first (at least 10 GB must stay free).")
                for d in p.dests { await report(client, p, leg: d.id, ["state": "waiting", "bytes": 0, "files": 0, "error": ["code": "disk_full", "message": msg]]) }
                finishNote(p, ok: false, msg)
                return
            }
            groups += bs.map { $0.map { cloud[$0] } }
        }
        for g in groups {
            var batch = g
            let fetched = batch.filter(\.cloudOnly)
            if !fetched.isEmpty {
                // Download this batch from iCloud and wait for it
                for it in fetched { try? ubiquity.startDownload(it.url) }
                let deadline = Date().addingTimeInterval(isTestDataDir ? 30 : 1800)
                while Date() < deadline {
                    let pending = fetched.filter { ubiquity.isCloudOnly($0.url) && ubiquity.downloadFailed($0.url) == nil }
                    if pending.isEmpty { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                let bad = fetched.filter { ubiquity.isCloudOnly($0.url) }
                skipped += bad.map(\.rel)
                batch = batch.filter { b in !bad.contains { $0.url == b.url } }
            }
            for d in p.dests where totals[d.id]?.error == nil {
                let mine = batch.filter { needs(d, $0) }
                let r = await copy(mine, root: root, to: d, plan: p, client: client)
                var t = totals[d.id] ?? (0, 0, nil)
                t.bytes += r.bytes; t.files += r.files; t.error = r.error
                totals[d.id] = t
            }
            // Give back to iCloud what was only there before (nothing the user keeps on this Mac)
            for it in fetched where !skipped.contains(it.rel) { ubiquity.evict(it.url) }
        }
        let sourceRels = Set(items.map(\.rel))
        // Mirror: files gone from the source go to the destination's _Gigaferry-trash (never deleted outright); refused for
        // an empty source, and when part of the source couldn't be read
        if p.policy == "mirror", !items.isEmpty, unread.isEmpty {
            for d in p.dests where totals[d.id]?.error == nil {
                guard let gone = have[d.id]?.keys.filter({ !sourceRels.contains($0) && Self.mirrored($0) }).sorted(), !gone.isEmpty else { continue }
                var left = 0
                if d.endpoint.type == "local" {
                    do { _ = try await client.localDelete(gone.map { NASPaths.join(d.endpoint.path, $0) }) } catch { left = gone.count }
                } else { left = await trashInCloud(gone, of: d) }
                if left < gone.count { engine?.addLog(.info, L("备份计划「\(p.name)」：源里已删除的 \(gone.count - left) 个文件移到了目的地的 _Gigaferry-trash", "Backup plan “\(p.name)”: \(gone.count - left) file(s) deleted at the source were moved to _Gigaferry-trash at the destination")) }
                if left > 0 {
                    let t = totals[d.id] ?? (0, 0, nil)
                    totals[d.id] = (t.bytes, t.files, L("\(left) 个源里已删除的文件没能移到目的地的 _Gigaferry-trash，下次再试。", "\(left) file(s) deleted at the source couldn't be moved to _Gigaferry-trash at the destination; the next run tries again."))
                }
            }
        }
        // Report
        let finished = iso.string(from: Date())
        var snap: [String: (Int64, Double)] = [:]
        for it in items { if let a = try? FileManager.default.attributesOfItem(atPath: it.url.path) {
            let size = ubiquity.isCloudOnly(it.url) ? (ubiquity.logicalSize(it.url) ?? 0) : ((a[.size] as? NSNumber)?.int64Value ?? 0)
            snap[it.url.path] = (size, (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) } }
        snapshots[p.id] = snap
        var allOK = true
        for d in p.dests {
            let t = totals[d.id] ?? (0, 0, nil)
            var body: [String: Any] = ["startedAt": started, "finishedAt": finished, "bytes": t.bytes, "files": t.files,
                                       "protectedBytes": protectedBytes, "protectedFiles": items.count - skipped.count, "verify": "skipped"]
            if let e = t.error {
                body["state"] = "failed"; body["error"] = ["code": "copy_failed", "message": String(e.prefix(480))]
                allOK = false
            } else if !skipped.isEmpty {
                body["state"] = "failed"
                let names = skipped.prefix(5).joined(separator: ", ") + (skipped.count > 5 ? "…" : "")
                body["error"] = ["code": "icloud_unavailable",
                                 "message": String(L("\(skipped.count) 个 iCloud 文件下载不下来，这次没有备份：\(names)", "\(skipped.count) iCloud file(s) couldn't be downloaded and weren't backed up: \(names)").prefix(480)),
                                 "hint": L("在访达里打开一次，或者检查 iCloud 空间，然后在 NAS 上点「立即运行」。", "Open them once in Finder or check your iCloud storage, then press Run now on the NAS.")]
                allOK = false
            } else if !unread.isEmpty {
                body["state"] = "failed"
                let names = unread.prefix(5).joined(separator: ", ") + (unread.count > 5 ? "…" : "")
                body["error"] = ["code": "source_unreadable",
                                 "message": String(L("读不了这些，所以没有备份：\(names)", "Couldn't be read, so not backed up: \(names)").prefix(480)),
                                 "hint": p.policy == "mirror" ? L("这次没有清理目的地：读不到的文件不算删除。请检查这台 Mac 上的权限。", "Nothing was removed at the destination: files that can't be read don't count as deleted. Check the permissions on this Mac.")
                                                              : L("请检查这台 Mac 上的权限。", "Check the permissions on this Mac.")]
                allOK = false
            } else {
                body["state"] = "ok"
            }
            await report(client, p, leg: d.id, body)
        }
        let copied = totals.values.reduce(Int64(0)) { $0 + $1.files }
        finishNote(p, ok: allOK, allOK ? L("已备份，复制了 \(copied) 个文件", "Backed up — \(copied) file(s) copied")
                                    : (skipped.isEmpty ? (totals.values.contains { $0.error != nil } ? L("有目的地失败", "A destination failed") : L("有文件读不了", "Some files couldn't be read")) : L("\(skipped.count) 个 iCloud 文件跳过", "\(skipped.count) iCloud file(s) skipped")))
    }

    private func finishNote(_ p: DevicePlan, ok: Bool, _ s: String) {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
        lastResult[p.id] = (ok ? "✓ " : "⚠ ") + s + " · " + f.string(from: Date())
        engine?.addLog(ok ? .success : .warn, L("备份计划「\(p.name)」：", "Backup plan “\(p.name)”: ") + s)
        NASLink.shared.refreshNow()
    }

    /// What a destination already holds: relative path → (size, mtime)
    private func existing(_ d: DevicePlan.Dest, client: NASClient) async throws -> [String: (Int64, Date?)] {
        if d.endpoint.type == "local" {
            if (try? await client.browseLocal(d.endpoint.path)) == nil { return [:] }   // not there yet
            return try await nasFiles(d.endpoint.path, client: client)
        }
        guard let engine, let c = engine.client, let spec = macSpec(d) else { return [:] }
        guard let r = try? await c.call("operations/list", ["fs": spec + ":", "remote": d.endpoint.path, "opt": ["recurse": true, "filesOnly": true]], timeout: 600),
              let list = r["list"] as? [[String: Any]] else { return [:] }   // the folder doesn't exist yet
        var out: [String: (Int64, Date?)] = [:]
        // rc's operations/list gives paths from the remote's top ("iCloudCopy/Edit/b.mov"): make them relative
        let prefix = d.endpoint.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for f in list {
            guard var path = f["Path"] as? String else { continue }
            if !prefix.isEmpty, path.hasPrefix(prefix + "/") { path = String(path.dropFirst(prefix.count + 1)) }
            out[path] = ((f["Size"] as? NSNumber)?.int64Value ?? -1, Format.parseModTime(f["ModTime"] as? String))
        }
        return out
    }

    /// What a mirror looks after: not Gigaferry's own folders, nor junk the backup leaves out anyway
    nonisolated static func mirrored(_ rel: String) -> Bool {
        !rel.split(separator: "/").contains { $0.hasPrefix("_Gigaferry-") || $0.hasPrefix("_CloudFerry-") || $0.hasPrefix(".") || JunkFiles.isJunkPath(String($0)) }
    }
    /// "_Gigaferry-trash/2026-12-22/<destination>/<file>", as on the NAS; a name already there today keeps both
    nonisolated static func trashPath(_ rel: String, dest: String, day: String, taken: Set<String>, time: String) -> String {
        let p = ["_Gigaferry-trash", day, dest.trimmingCharacters(in: CharacterSet(charactersIn: "/")), rel].filter { !$0.isEmpty }.joined(separator: "/")
        guard taken.contains(p) else { return p }
        let ext = (p as NSString).pathExtension, stem = (p as NSString).deletingPathExtension
        return stem + " (" + time + ")" + (ext.isEmpty ? "" : "." + ext)
    }
    /// Move files a cloud destination no longer needs into its _Gigaferry-trash. The NAS empties old days (the plan's
    /// "keep for N days"). Returns how many are still where they were.
    private func trashInCloud(_ gone: [String], of d: DevicePlan.Dest) async -> Int {
        guard let c = engine?.client, let spec = macSpec(d) else { return gone.count }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let day = f.string(from: Date()); f.dateFormat = "HHmmss"; let time = f.string(from: Date())
        let fs = spec + ":", base = d.endpoint.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var taken = Set<String>()
        if let r = try? await c.call("operations/list", ["fs": fs, "remote": "_Gigaferry-trash/" + day, "opt": ["recurse": true, "filesOnly": true]], timeout: 300), let l = r["list"] as? [[String: Any]] {
            taken = Set(l.compactMap { $0["Path"] as? String })
        }
        var left = 0
        for start in stride(from: 0, to: gone.count, by: 4) {       // a few at a time: clouds limit how fast one may ask
            let part = Array(gone[start..<min(gone.count, start + 4)])
            left += await withTaskGroup(of: Bool.self) { g in
                for rel in part {
                    let to = Self.trashPath(rel, dest: base, day: day, taken: taken, time: time), from = base.isEmpty ? rel : base + "/" + rel
                    g.addTask { (try? await c.call("operations/movefile", ["srcFs": fs, "srcRemote": from, "dstFs": fs, "dstRemote": to], timeout: 300)) != nil }
                }
                var bad = 0
                for await ok in g where !ok { bad += 1 }
                return bad
            }
        }
        return left
    }

    /// The NAS's account name → this Mac's remote (same name, or the same Google account), with a Shared drive
    private func macSpec(_ d: DevicePlan.Dest) -> String? {
        guard let engine else { return nil }
        let nasRemote = d.endpoint.remote ?? ""
        let account = NASLink.shared.remotes.first { $0.name == nasRemote }?.account?.lowercased()
        guard let mac = engine.remote(named: nasRemote)?.name
                ?? engine.remotes.first(where: { r in account != nil && engine.accountEmail(for: r.name)?.lowercased() == account })?.name else { return nil }
        if let drv = d.endpoint.drive, !drv.isEmpty { return RemoteSpec.sharedDrive(remote: mac, id: drv) }
        return mac
    }

    /// Everything under a NAS folder: relative path → (size, mtime)
    private func nasFiles(_ dir: String, client: NASClient) async throws -> [String: (Int64, Date?)] {
        var out: [String: (Int64, Date?)] = [:]
        var queue = [("", dir)]
        while let (rel, abs) = queue.first {
            queue.removeFirst()
            let l = try await client.browseLocal(abs)
            for e in l.entries {
                let r = rel.isEmpty ? e.name : rel + "/" + e.name
                if e.isDir { if !e.name.hasPrefix("_Gigaferry-") { queue.append((r, NASPaths.join(abs, e.name))) } }
                else { out[r] = (e.size, Format.parseModTime(e.modTime)) }
            }
        }
        return out
    }

    /// One batch to one destination. NAS: send new / changed files (same size and time = already there).
    /// Cloud: an upload task in this Mac's queue for exactly these files (rclone skips what's already there).
    private func copy(_ batch: [Item], root: URL, to d: DevicePlan.Dest, plan: DevicePlan, client: NASClient) async -> (bytes: Int64, files: Int64, error: String?) {
        guard !batch.isEmpty else { return (0, 0, nil) }
        if d.endpoint.type == "local" {
            do {
                try? await client.mkdir(d.endpoint.path)
                let todo = batch
                let id = NASTransfers.shared.pushFiles(todo.map { ($0.url, $0.rel) }, toDir: d.endpoint.path, title: plan.name, conflict: "replace")
                let st = await NASTransfers.shared.wait(id)
                if st.state != .done { return (0, 0, st.error ?? L("复制到 NAS 失败", "Copy to the NAS failed")) }
                return (todo.reduce(0) { $0 + $1.size }, Int64(todo.count), nil)
            }
        }
        guard let engine else { return (0, 0, "engine") }
        guard let spec = macSpec(d) else {
            let nasRemote = d.endpoint.remote ?? ""
            return (0, 0, L("这台 Mac 没有 NAS 上的账号「\(nasRemote)」，没法从这里传到那个网盘。", "This Mac doesn't have the NAS's account “\(nasRemote)”, so it can't copy there."))
        }
        var job = TransferJob(sourceFs: root.path, sourceLabel: L("\(plan.name)（\(batch.count) 个文件）", "\(plan.name) (\(batch.count) files)"),
                              destFs: spec + ":" + d.endpoint.path, destLabel: (d.endpoint.path as NSString).lastPathComponent,
                              direction: .upload, presetName: engine.selectedPresetName, settings: engine.settings)
        job.isSingleFile = false
        job.includeFiles = batch.map(\.rel)
        engine.jobs.append(job)
        engine.scheduleSave()
        while true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let j = engine.jobs.first(where: { $0.id == job.id }) else { return (0, 0, L("任务被移除了", "The task was removed")) }
            switch j.status {
            case .completed: return (j.doneBytes, Int64(max(j.transfersDone, 0)), nil)
            case .failed, .canceled: return (0, 0, j.error ?? j.status.label)
            default: continue
            }
        }
    }

    /// For the Settings card: one line per plan
    var summaryLines: [String] {
        plans.map { p in "\(p.source.kind == "icloud" ? "☁︎ " : "")\(p.name) — " + (running.contains(p.id) ? L("正在备份…", "backing up…") : (lastResult[p.id] ?? L("等待中", "waiting"))) }
    }
}

private final class WatchBox { let id: String; init(id: String) { self.id = id } }
