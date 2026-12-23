import Foundation
import AppKit
import Network

// MARK: - Transfer-job safety (v1.4)
//
// 1. Card identity: a card job is tied to its volume UUID (fallback: name + capacity). A card that comes back at
//    another mount path ("Untitled 1") is found again; a *different* card at the same path is never uploaded into
//    the first card's folder. While the card is out the task waits in `.waitingForCard` and resumes by itself.
// 2. Verification: every check records its result (verified / verifyState / verifyMode / verifiedAt). Checks run one
//    at a time through rcd `operations/check` (progress, cancel, keep-awake), and a check whose card isn't inserted
//    says "Insert card to verify" instead of reporting a mismatch.
// 3. Transient runtime state for the queue races (user-stopped jobs, rclone jobs still stopping) and the network monitor.

/// A requested check (`rclone check`) for a task.
struct VerifyRequest: Equatable {
    let id: UUID
    let full: Bool
    let automatic: Bool
}

/// Transient (not persisted) state used by the job-safety code. One instance per engine.
@MainActor
final class JobRuntime {
    /// Tasks the user paused / canceled / removed while rclone was running them: a later "context canceled" is theirs, not an error.
    var userStopped: Set<UUID> = []
    /// rclone job ids that were told to stop and may still be winding down (task id → rclone job id).
    var stoppingRclone: [UUID: Int] = [:]
    // Verification queue (serial)
    var verifyQueue: [VerifyRequest] = []
    var verifyRunning: VerifyRequest? = nil
    var verifyRcloneJob: Int? = nil
    var verifyCanceled: Set<UUID> = []
    var verifyProgress: [UUID: (done: Int, total: Int)] = [:]
    /// The running check's card was pulled: whatever rclone reports now is "insert card to verify", never a mismatch.
    var verifyCardPulled: Set<UUID> = []
    // Network
    var networkUp = true
    var pathMonitor: NWPathMonitor? = nil
    // Bandwidth
    var lastAppliedRate: String? = nil
    var bandwidthRetryAt: Date? = nil
    var bandwidthSuspended = false
    var speedTestRunning = false
    // Cards
    var cardRemovalNotified: Set<String> = []
    var lastWaitingScan: Date = .distantPast
    /// Names of files that failed during the current run (relative to the source folder), in order.
    var failedNames: [UUID: [String]] = [:]
    // Self-test hooks (only set by the self-tests)
    var testHookAfterStartCall: (@MainActor (UUID) async -> Void)? = nil
    var testHookAfterPollStats: (@MainActor (UUID) async -> Void)? = nil
    var testHookBeforeVerifyCall: (@MainActor (UUID) async -> Void)? = nil
    var testHookAfterVerifyStart: (@MainActor (UUID) async -> Void)? = nil
}

/// A mounted volume, as needed to recognise a card again (metadata only — never reads files on it).
struct MountedVolumeInfo {
    let url: URL
    let name: String
    let uuid: String?
    let total: Int64
}

/// Where a card job's source is right now.
enum CardSourceCheck {
    case notCard                         // not a card job: nothing to resolve
    case found(path: String, root: String)
    case missing(otherCardAtPath: Bool)  // card not mounted (and maybe a different card sits at its old path)
}

extension QueueEngine {

    // MARK: Card identity

    /// Mount root for jobs queued before v1.4 ("/Volumes/A002/DCIM" → "/Volumes/A002").
    nonisolated static func legacyCardRoot(_ path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let comps = path.split(separator: "/", omittingEmptySubsequences: true)
        guard comps.count >= 2 else { return nil }
        return "/" + comps.prefix(2).joined(separator: "/")
    }

    nonisolated static func cardRoot(of job: TransferJob) -> String? {
        job.volumeRoot ?? legacyCardRoot(job.sourceFs)
    }

    /// Source path relative to the card's root ("" = the whole card; nil = the source isn't under the recorded root,
    /// e.g. a path typed in another letter case or reached through a symlink).
    nonisolated static func cardRelPathUnderRoot(of job: TransferJob) -> String? {
        guard let root = cardRoot(of: job) else { return "" }
        let p = URL(fileURLWithPath: job.sourceFs).standardizedFileURL.path
        let r = URL(fileURLWithPath: root).standardizedFileURL.path
        if p == r { return "" }
        let rr = r.hasSuffix("/") ? r : r + "/"
        return p.hasPrefix(rr) ? String(p.dropFirst(rr.count)) : nil
    }

    /// Source path relative to the card's root ("" = the whole card). Fails closed: a source that isn't under the
    /// card's root never counts as "the whole card" (it keeps its own path instead).
    nonisolated static func cardRelPath(of job: TransferJob) -> String {
        cardRelPathUnderRoot(of: job) ?? job.sourceFs
    }

    /// The real path of an existing file or folder: symlinks resolved, letters in the case the disk stores them.
    nonisolated static func canonicalPath(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// Record which card (UUID, capacity, mount path) a new upload belongs to. Call when queueing a card job.
    func bindCard(_ job: inout TransferJob, volumeRoot: URL) {
        job.volumeRoot = volumeRoot.standardizedFileURL.path
        if let rv = try? volumeRoot.resourceValues(forKeys: [.volumeTotalCapacityKey]), let t = rv.volumeTotalCapacity {
            job.volumeTotal = Int64(t)
        }
        job.volumeLastSeen = Date()
    }

    /// Tie a new task whose source is on an external volume (card / SSD) to that volume, and ask macOS for access now.
    /// Used by every way of queueing a task from a local path (drag & drop, the new-card prompt, the New Task sheet).
    func bindCard(_ job: inout TransferJob, volume v: SourceVolume) {
        guard v.isExternal else { return }
        // Spell the source the way the card's mount path is spelled ("/volumes/ssd/Footage" typed by hand, or a path
        // through a symlink → "/Volumes/SSD/Footage"), so it is always found under the card's root later on.
        let root = v.rootURL.standardizedFileURL.path
        if let cs = Self.canonicalPath(job.sourceFs), let cr = Self.canonicalPath(root) {
            let crr = cr.hasSuffix("/") ? cr : cr + "/"
            if cs == cr { job.sourceFs = root }
            else if cs.hasPrefix(crr) { job.sourceFs = (root as NSString).appendingPathComponent(String(cs.dropFirst(crr.count))) }
        }
        job.volumeName = v.name
        job.volumeUUID = v.uuid
        bindCard(&job, volumeRoot: v.rootURL)
        probeCardAccess(v.rootURL)
    }

    /// Mount points of local file systems, read without waiting on any mount (getfsstat MNT_NOWAIT), so a hung network
    /// share can never block the main thread while we look for a card. Cards and SSDs are always local.
    nonisolated static func localMountPoints() -> Set<String> {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let cap = Int(count) + 8
        let buf = UnsafeMutablePointer<statfs>.allocate(capacity: cap)
        defer { buf.deallocate() }
        let n = getfsstat(buf, Int32(cap * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard n > 0 else { return [] }
        var out = Set<String>()
        for i in 0..<min(Int(n), cap) where buf[i].f_flags & UInt32(MNT_LOCAL) != 0 {
            let name = buf[i].f_mntonname
            let size = MemoryLayout.size(ofValue: name)
            let path = withUnsafeBytes(of: name) { raw -> String in
                let bytes = raw.prefix(size).prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            out.insert(path)
            // mountedVolumeURLs gives standardized paths ("/private/tmp/x" → "/tmp/x"): accept that spelling too
            out.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
        }
        return out
    }

    /// Is this mount point a local volume? (Unknown → true, so a failed lookup never hides a card.)
    nonisolated static func isLocalMount(_ path: String, in local: Set<String>) -> Bool {
        local.isEmpty || local.contains(path)
    }

    /// Mounted volumes (metadata only). Tests can restrict this to their own disk images with GIGAFERRY_VOLUME_FILTER=<prefix>.
    /// Network volumes are skipped before any metadata is read (a stale SMB/NFS mount can block a stat call for minutes).
    func mountedVolumesForMatching() -> [MountedVolumeInfo] {
        var prefix = ProcessInfo.processInfo.environment["GIGAFERRY_VOLUME_FILTER"]
        // Test runs (GIGAFERRY_DATA_DIR) never read the metadata of the Mac's real drives: only their own CFTEST_ images
        if isTestDataDir, (prefix ?? "").isEmpty { prefix = "CFTEST_" }
        // Test runs also see their own hidden (-nobrowse) CFTEST_ images, so they never show up in Finder
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [], options: isTestDataDir ? [] : [.skipHiddenVolumes]) ?? []
        let local = Self.localMountPoints()
        // Card-ingest test cards (GIGAFERRY_FAKE_CARDS, test runs only) count as mounted while not "ejected"
        let fakes = FakeCards.volumes().map { MountedVolumeInfo(url: $0.url.standardizedFileURL, name: $0.name, uuid: $0.uuid, total: $0.total) }
        return fakes + urls.compactMap { u in
            guard u.path != "/" else { return nil }
            if let p = prefix, !p.isEmpty, !u.lastPathComponent.hasPrefix(p) { return nil }
            guard Self.isLocalMount(u.standardizedFileURL.path, in: local) else { return nil }
            guard let rv = try? u.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeTotalCapacityKey]) else { return nil }
            return MountedVolumeInfo(url: u.standardizedFileURL, name: rv.volumeName ?? u.lastPathComponent,
                                     uuid: rv.volumeUUIDString, total: Int64(rv.volumeTotalCapacity ?? 0))
        }
    }

    private nonisolated static func sameCapacity(_ a: Int64?, _ b: Int64) -> Bool {
        guard let a, a > 0, b > 0 else { return true }
        return abs(a - b) < 8 * 1_048_576
    }

    /// Does this mounted volume hold the card this job was queued from?
    func volume(_ v: MountedVolumeInfo, matches job: TransferJob) -> Bool {
        guard job.isCardJob else { return false }
        if let u = job.volumeUUID { return v.uuid == u }
        return v.name == job.volumeName && Self.sameCapacity(job.volumeTotal, v.total)
    }

    /// Find the job's card among the mounted volumes and work out the source's current path.
    func resolveCardSource(_ job: TransferJob) -> CardSourceCheck {
        guard job.isCardJob, let root = Self.cardRoot(of: job) else { return .notCard }
        let rel = Self.cardRelPathUnderRoot(of: job)
        let vols = mountedVolumesForMatching()
        let candidates = vols.filter { volume($0, matches: job) }
        // Without a UUID several same-named cards are indistinguishable: prefer the one at the old path
        let match = candidates.first { $0.url.path == root } ?? (job.volumeUUID != nil || candidates.count == 1 ? candidates.first : nil)
        if let m = match {
            let newRoot = m.url.path
            // A source that isn't under the recorded root keeps its own path (never widened to the whole card)
            guard let rel else { return .found(path: job.sourceFs, root: newRoot) }
            return .found(path: rel.isEmpty ? newRoot : (newRoot as NSString).appendingPathComponent(rel), root: newRoot)
        }
        return .missing(otherCardAtPath: vols.contains { $0.url.path == root })
    }

    /// Point the job at its card's current mount path (logs when the card came back somewhere else).
    func applyCardPath(_ job: inout TransferJob, path: String, root: String) {
        if path != job.sourceFs {
            addLog(.info, L("「\(job.volumeName ?? job.sourceLabel)」现在挂载在 \(root)，已改用新位置",
                            "“\(job.volumeName ?? job.sourceLabel)” is now mounted at \(root); using the new location"))
            job.sourceFs = path
        }
        job.volumeRoot = root
        job.volumeLastSeen = Date()
    }

    private func cardKey(_ job: TransferJob) -> String { job.volumeUUID ?? ("name:" + (job.volumeName ?? job.sourceLabel)) }

    /// Put a task into "Waiting for card" (stops rclone if it was running).
    func setWaitingForCard(_ job: inout TransferJob, otherCardAtPath: Bool) {
        job.status = .waitingForCard
        job.jobid = nil
        job.resumeAfter = nil
        job.errorKind = nil
        job.error = otherCardAtPath
            ? L("另一张卡插在原来的位置（\(Self.cardRoot(of: job) ?? "")），不会把它传进这个任务的文件夹。",
                "A different card is mounted at \(Self.cardRoot(of: job) ?? "") — it won't be uploaded into this task's folder.")
            : nil
        addLog(.warn, L("等待插卡：", "Waiting for card: ") + job.cardDescription + " · " + job.sourceLabel
               + (otherCardAtPath ? L("（原位置是另一张卡）", " (a different card is at its old path)") : ""))
        notifyCardRemoved(job)
    }

    func markWaitingForCard(_ id: UUID, otherCardAtPath: Bool) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[i].status == .running { stopRcloneJob(jobs[i]); accumulateActiveTime(id); noteJobFinished(&jobs[i], success: false) }
        var j = jobs[i]
        setWaitingForCard(&j, otherCardAtPath: otherCardAtPath)
        jobs[i] = j
        updateKeepAwake(); scheduleSave()
    }

    /// One notification per removed card (not one per task).
    private func notifyCardRemoved(_ job: TransferJob) {
        let key = cardKey(job)
        guard !runtime.cardRemovalNotified.contains(key) else { return }
        runtime.cardRemovalNotified.insert(key)
        let n = jobs.filter { cardKey($0) == key && !$0.status.isFinal }.count
        notify(L("储存卡\(job.cardDescription)不在了", "Card \(job.cardDescription) is out"),
               L("\(max(n, 1)) 个任务会在卡插回后自动继续，已传完的文件不会重传。",
                 "\(max(n, 1)) task(s) will continue when you put it back. Finished files won't be re-sent."))
    }

    /// How long a task that failed because its card was out (version 1.3 and older didn't wait for cards) is still
    /// resumed automatically when that card comes back. Older failures are left for the user to retry: the card may hold
    /// new footage by now, which belongs in today's folder rather than the old task's.
    nonisolated static let autoResumeFailedWindow: TimeInterval = 6 * 3600

    /// A volume was mounted: re-queue the tasks (and pending checks) that were waiting for this card.
    /// Returns true when something resumed, so the caller can skip the "new drive" prompt.
    @discardableResult
    func resumeJobsWaiting(forVolumeAt url: URL) -> Bool {
        let u = url.standardizedFileURL
        if let p = ProcessInfo.processInfo.environment["GIGAFERRY_VOLUME_FILTER"], !p.isEmpty, !u.lastPathComponent.hasPrefix(p) { return false }
        guard Self.isLocalMount(u.path, in: Self.localMountPoints()),
              let rv = try? u.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeTotalCapacityKey]) else { return false }
        let v = MountedVolumeInfo(url: u, name: rv.volumeName ?? u.lastPathComponent, uuid: rv.volumeUUIDString,
                                  total: Int64(rv.volumeTotalCapacity ?? 0))
        var resumed: [String] = []
        var olderFailures = 0
        for i in jobs.indices where volume(v, matches: jobs[i]) {
            runtime.cardRemovalNotified.remove(cardKey(jobs[i]))
            let failedCardOut = jobs[i].status == .failed && jobs[i].errorKind == .sourceMissing
            let recent = Date().timeIntervalSince(jobs[i].finishedAt ?? jobs[i].createdAt) < Self.autoResumeFailedWindow
            if failedCardOut && !recent { olderFailures += 1; continue }
            guard jobs[i].status == .waitingForCard || failedCardOut else { continue }
            var j = jobs[i]
            if case .found(let path, let root) = resolveCardSource(j) { applyCardPath(&j, path: path, root: root) }
            j.status = .queued; j.error = nil; j.errorKind = nil; j.resumeAfter = nil; j.autoRetries = nil
            jobs[i] = j
            resumed.append(j.sourceLabel)
        }
        var checks = 0
        var staleChecks = Set<UUID>()
        for r in jobs + history where volume(v, matches: r) && r.verifyPending == true && !verifyingJobs.contains(r.id) {
            // A check that has waited for the card for hours isn't run by itself: the card may hold new clips by now,
            // which would read as "missing" and mark a complete backup as failed. The user can still click Verify.
            if isStaleCardCheck(r) { staleChecks.insert(r.id); continue }
            enqueueVerify(r.id, full: r.verifyPendingFull ?? true, automatic: true)
            checks += 1
        }
        if !resumed.isEmpty {
            addLog(.success, L("\(v.name) 插回来了，继续 \(resumed.count) 个任务", "\(v.name) is back — resuming \(resumed.count) task(s)"))
            notify(L("\(v.name) 插回来了", "\(v.name) is back"), L("继续备份，已传完的文件不会重传。", "Resuming the backup. Finished files won't be re-sent."))
            scheduleSave()
        }
        if checks > 0 { addLog(.info, L("\(v.name) 插回来了，继续 \(checks) 个校验", "\(v.name) is back — running \(checks) pending check(s)")) }
        if !staleChecks.isEmpty {
            addLog(.info, L("有 \(staleChecks.count) 个「\(v.name)」的校验等卡已经很久，没有自动开始（卡上可能已有新素材）；需要的话在任务上点「校验」。",
                            "\(staleChecks.count) check(s) for \(v.name) waited a long time for the card and weren't started automatically (it may hold new clips by now) — click Verify on the task if you still want them."))
        }
        if olderFailures > 0 {
            addLog(.info, L("队列里有 \(olderFailures) 个更早的「\(v.name)」任务因为当时卡不在而失败，没有自动重新开始；需要的话在队列里点「重试」。",
                            "\(olderFailures) older task(s) for \(v.name) failed earlier because the card was out; they weren't restarted automatically — click Retry in the queue if you still want them."))
        }
        // Only resumed tasks replace the new-card prompt: pending checks must never hide it (new footage on the card)
        return !resumed.isEmpty
    }

    /// A check waiting for its card for longer than the auto-resume window (see `autoResumeFailedWindow`).
    func isStaleCardCheck(_ r: TransferJob, now: Date = Date()) -> Bool {
        guard r.verifyState == .needsCard, let since = r.verifyNeedsCardSince else { return false }
        return now.timeIntervalSince(since) >= Self.autoResumeFailedWindow
    }

    /// A volume was unmounted: a running task on that card stops and waits for it (instead of burning rclone's retries),
    /// and a check running on that card is stopped and waits for the card ("insert card to verify", never a mismatch).
    func handleVolumeUnmounted(_ url: URL?) {
        guard let url else { return }
        let path = url.standardizedFileURL.path
        if let r = runtime.verifyRunning, let rec = record(r.id), rec.isCardJob, Self.cardRoot(of: rec) == path,
           case .missing = resolveCardSource(rec) {
            runtime.verifyCardPulled.insert(r.id)
            if let jid = runtime.verifyRcloneJob, let client { Task { _ = try? await client.call("job/stop", ["jobid": jid]) } }
        }
        for j in jobs where j.isCardJob && !j.status.isFinal && j.status != .waitingForCard && Self.cardRoot(of: j) == path {
            guard case .missing(let other) = resolveCardSource(j) else { continue }   // came back elsewhere already
            if j.status == .running {
                markWaitingForCard(j.id, otherCardAtPath: other)
            } else {
                notifyCardRemoved(j)   // queued ones are handled when their turn comes
            }
        }
    }

    /// Safety net for missed mount notifications (e.g. card inserted while the app was closed): every few seconds,
    /// re-queue tasks whose card is mounted again.
    func rescanWaitingCards() {
        guard Date().timeIntervalSince(runtime.lastWaitingScan) > 5 else { return }
        runtime.lastWaitingScan = Date()
        guard jobs.contains(where: { $0.status == .waitingForCard }) else { return }
        for i in jobs.indices where jobs[i].status == .waitingForCard {
            let check = resolveCardSource(jobs[i])
            if case .missing(let other) = check {
                // Say so when a different card now sits at the task's old path (it is never uploaded into this task)
                let note: String? = other
                    ? L("另一张卡插在原来的位置（\(Self.cardRoot(of: jobs[i]) ?? "")），不会把它传进这个任务的文件夹。",
                        "A different card is mounted at \(Self.cardRoot(of: jobs[i]) ?? "") — it won't be uploaded into this task's folder.")
                    : nil
                if jobs[i].error != note { jobs[i].error = note }
                continue
            }
            guard case .found(let path, let root) = check else { continue }
            var j = jobs[i]
            applyCardPath(&j, path: path, root: root)
            j.status = .queued; j.error = nil
            jobs[i] = j
            runtime.cardRemovalNotified.remove(cardKey(j))
            addLog(.success, L("\(j.volumeName ?? j.sourceLabel) 已插入，继续任务", "\(j.volumeName ?? j.sourceLabel) is mounted — resuming"))
            scheduleSave()
        }
    }

    /// Ask macOS for removable-volume access right away (while the user is at the Mac), instead of mid-backup at night.
    func probeCardAccess(_ root: URL) {
        let path = root.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var denied = false
            do { _ = try FileManager.default.contentsOfDirectory(atPath: path) }
            catch {
                let ns = error as NSError
                let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
                denied = posix == Int(EPERM) || posix == Int(EACCES) || ns.code == NSFileReadNoPermissionError
            }
            guard denied else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.cardAccessDenied(root: path) }
            }
        }
    }

    /// macOS refused access to a card that was just queued: say so on its waiting tasks right away (with the Privacy
    /// settings button), instead of letting them fail later — possibly in the middle of the night.
    func cardAccessDenied(root path: String) {
        addLog(.warn, L("macOS 不允许 Gigaferry 读取 \(path)。请到「系统设置 → 隐私与安全性 → 文件与文件夹」里允许访问「可移除的宗卷」。",
                        "macOS won't let Gigaferry read \(path). Allow Removable Volumes under System Settings → Privacy & Security → Files & Folders."))
        var n = 0
        for i in jobs.indices where jobs[i].status == .queued && jobs[i].isCardJob && Self.cardRoot(of: jobs[i]) == path {
            jobs[i].status = .failed
            jobs[i].errorKind = .permission
            jobs[i].error = "open \(path): operation not permitted"
            jobs[i].finishedAt = Date()
            n += 1
        }
        if n > 0 { scheduleSave() }
    }

    // MARK: Network

    func startNetworkMonitor() {
        guard runtime.pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.networkChanged(up) } }
        }
        m.start(queue: DispatchQueue(label: "com.gigaferry.netmon", qos: .utility))
        runtime.pathMonitor = m
    }

    var networkUp: Bool { runtime.networkUp }

    func networkChanged(_ up: Bool) {
        let was = runtime.networkUp
        runtime.networkUp = up
        guard up != was else { return }
        addLog(up ? .info : .warn, up ? L("网络已恢复", "Back online") : L("网络断开", "Network connection lost"))
        guard up else { return }
        // Give DNS / Wi-Fi a moment, then resume tasks that were waiting for the internet
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { self?.resumeOfflineJobs() }
        }
    }

    func resumeOfflineJobs() {
        guard runtime.networkUp else { return }
        var n = 0
        for i in jobs.indices where jobs[i].status == .waitingRetry && jobs[i].errorKind == .offline {
            jobs[i].status = .queued; jobs[i].resumeAfter = nil; n += 1
        }
        if n > 0 { addLog(.info, L("网络恢复，继续 \(n) 个任务", "Back online — resuming \(n) task(s)")); scheduleSave() }
    }

    // MARK: Queue-race helpers

    /// Tell rclone to stop a run and remember it, so a quick resume waits for it to wind down first.
    func stopRclone(jobid: Int, for id: UUID) {
        runtime.userStopped.insert(id)
        runtime.stoppingRclone[id] = jobid
        guard let client else { return }
        Task { _ = try? await client.call("job/stop", ["jobid": jobid]) }
    }

    /// Wait (≤ 10 s) until an rclone job has really finished.
    func waitForRcloneStop(_ jobid: Int) async {
        guard let client else { return }
        for _ in 0..<40 {
            guard let st = try? await client.call("job/status", ["jobid": jobid]) else { return }
            if st["finished"] as? Bool ?? true { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Still the same queued task we set out to start? (paused / canceled / removed / Pause all while we awaited)
    func stillStartable(_ id: UUID) -> Bool {
        guard !globalPaused, let j = jobs.first(where: { $0.id == id }) else { return false }
        return j.status == .queued
    }

    // MARK: Retry helpers

    /// How many automatic retries a task gets (Settings → Reliability). Delays: 2, 10, 30 min, then every 30 min.
    nonisolated static func maxAutoRetries(_ job: TransferJob) -> Int { min(max(job.settings.retries, 0), 20) }
    nonisolated static func retryDelay(_ n: Int) -> TimeInterval { n < retryDelays.count ? retryDelays[n] : retryDelays.last ?? 1800 }

    /// New task that re-sends only the files that failed last time.
    func retryFailedFiles(_ id: UUID) {
        guard let j = jobs.first(where: { $0.id == id }) ?? history.first(where: { $0.id == id }),
              let names = j.failedFiles, !names.isEmpty else { return }
        let dir = j.isSingleFile == true ? Self.splitParent(j.sourceFs).0 : j.sourceFs
        var n = TransferJob(sourceFs: dir, sourceLabel: L("\(names.count) 个出错的文件 · ", "\(names.count) failed file(s) · ") + j.sourceLabel,
                            destFs: j.destFs, destLabel: j.destLabel, direction: j.direction, presetName: j.presetName, settings: j.settings)
        n.includeFiles = names.map { j.isSingleFile == true ? ($0 as NSString).lastPathComponent : $0 }
        n.isSingleFile = false
        n.presetID = j.presetID
        n.volumeName = j.volumeName; n.volumeUUID = j.volumeUUID; n.volumeTotal = j.volumeTotal
        n.volumeRoot = j.volumeRoot ?? Self.cardRoot(of: j); n.volumeLastSeen = j.volumeLastSeen
        jobs.append(n)
        addLog(.info, L("只重试出错的 \(names.count) 个文件：", "Retrying just the \(names.count) failed file(s): ") + j.sourceLabel)
        scheduleSave()
    }

    /// Why a typed destination can't be used for this task (nil = fine). Cloud tasks need "remote:folder" with one of
    /// the connected remotes; a bare path would make rclone write to a folder on this Mac instead of the cloud.
    func destinationProblem(_ newFs: String, for job: TransferJob) -> String? {
        let fs = newFs.trimmingCharacters(in: .whitespacesAndNewlines)
        if fs.isEmpty { return L("请填写目的地。", "Enter a destination.") }
        if fs.hasPrefix("/") {
            return job.destIsLocal ? nil
                : L("这个任务是传到网盘的，请用「网盘名:文件夹」的格式，例如 gdrive:Gigaferry-Backup/A002。",
                    "This task goes to the cloud — use remote:folder, e.g. gdrive:Gigaferry-Backup/A002.")
        }
        guard let name = remoteName(of: fs), !name.isEmpty else {
            return L("开头要写网盘名和冒号，例如 gdrive:Gigaferry-Backup/A002。", "Start with the remote's name and a colon, e.g. gdrive:Gigaferry-Backup/A002.")
        }
        guard remote(named: name) != nil else {
            let names = remotes.map { $0.name }.joined(separator: ", ")
            return L("没有叫「\(name)」的网盘。", "There's no remote called “\(name)”.")
                + (names.isEmpty ? "" : L("已连接：", " Connected: ") + names + L("。", "."))
        }
        return nil
    }

    /// Send a failed task somewhere else (shared folder became read-only, destination deleted…).
    /// Returns a plain-language problem (and changes nothing) when the destination isn't usable.
    @discardableResult
    func changeDestination(_ id: UUID, to newFs: String) -> String? {
        let fs = newFs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status != .running else { return nil }
        if let problem = destinationProblem(fs, for: jobs[i]) { return problem }
        jobs[i].destFs = fs
        if let c = fs.firstIndex(of: ":"), !fs.hasPrefix("/") {
            jobs[i].destLabel = destLabel(spec: String(fs[..<c]), path: String(fs[fs.index(after: c)...]))
        } else { jobs[i].destLabel = fs }
        jobs[i].status = .queued; jobs[i].error = nil; jobs[i].errorKind = nil; jobs[i].failedFiles = nil
        jobs[i].autoRetries = nil; jobs[i].resumeAfter = nil
        addLog(.info, L("已改目的地并重新排队：", "Destination changed and re-queued: ") + "\(jobs[i].sourceLabel) → \(fs)")
        scheduleSave()
        return nil
    }

    /// Account-level "storage full" stop: resume the queue after the user freed up space.
    func resumeAfterStorageFull() {
        storageFullSince = nil
        for i in jobs.indices where jobs[i].status == .queued && jobs[i].errorKind == .storageFull {
            jobs[i].errorKind = nil; jobs[i].error = nil
        }
        addLog(.info, L("队列已恢复（之前网盘空间已满）", "Queue resumed (cloud storage was full)"))
        scheduleSave()
    }

    // MARK: Settings & presets for queued tasks

    nonisolated static let pendingStatuses: Set<JobStatus> = [.queued, .paused, .waitingRetry, .waitingForCard, .waitingDailyCap]

    /// Same transfer settings? (the bandwidth limit is global and applies live, so it doesn't count)
    nonisolated static func sameTransferSettings(_ a: TransferSettings, _ b: TransferSettings) -> Bool {
        var x = a, y = b
        // Process-wide in rclone (applied live / at start-up), so they don't make a queued task "different"
        x.bwLimit = ""; y.bwLimit = ""
        x.tpsLimit = 0; y.tpsLimit = 0; x.tpsLimitBurst = 0; y.tpsLimitBurst = 0
        return x == y
    }

    /// A waiting task that still carries settings from before the last change (a preset the user picked for that one
    /// task from its row menu is deliberate, not "older").
    func hasOlderSettings(_ j: TransferJob) -> Bool {
        Self.pendingStatuses.contains(j.status) && j.presetPinned != true && !Self.sameTransferSettings(j.settings, settings)
    }

    /// Waiting tasks that still carry settings from before the last change.
    var pendingJobsWithOlderSettings: [TransferJob] { jobs.filter { hasOlderSettings($0) } }

    func applyCurrentSettingsToPending() {
        var n = 0
        for i in jobs.indices where hasOlderSettings(jobs[i]) {
            jobs[i].settings = settings
            jobs[i].presetName = selectedPresetName
            jobs[i].presetID = nil
            n += 1
        }
        if n > 0 { addLog(.info, L("已把当前设置应用到 \(n) 个等待中的任务", "Applied the current settings to \(n) waiting task(s)")) }
        scheduleSave()
    }

    /// Per-task preset (row menu). nil = the current Settings page.
    func setPreset(_ preset: Preset?, forJob id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), Self.pendingStatuses.contains(jobs[i].status) else { return }
        if let p = preset {
            var s = p.settings
            s.bwLimit = settings.bwLimit
            jobs[i].settings = s; jobs[i].presetName = p.name; jobs[i].presetID = p.id
            jobs[i].presetPinned = true
        } else {
            jobs[i].settings = settings; jobs[i].presetName = selectedPresetName; jobs[i].presetID = nil
            jobs[i].presetPinned = nil
        }
        addLog(.info, L("「\(jobs[i].sourceLabel)」改用：", "“\(jobs[i].sourceLabel)” now uses: ") + jobs[i].presetName)
        scheduleSave()
    }

    /// Short preset name shown as a tag on queued rows ("Custom" when the settings were tweaked).
    func presetTag(for job: TransferJob) -> String {
        if let id = job.presetID, let p = Preset.all.first(where: { $0.id == id }),
           Self.sameTransferSettings(job.settings, p.settings) { return Self.presetShortName(p.id) }
        if let p = Preset.all.first(where: { Self.sameTransferSettings(job.settings, $0.settings) }) { return Self.presetShortName(p.id) }
        return L("自定义", "Custom")
    }

    nonisolated static func presetShortName(_ id: String) -> String {
        switch id {
        case "balanced": return L("省心默认", "Balanced")
        case "many-small": return L("照片卡", "Photo card")
        case "one-huge": return L("大文件", "Huge file")
        case "overnight": return L("通宵", "Overnight")
        default: return L("自定义", "Custom")
        }
    }
}

// MARK: - Verification queue

extension QueueEngine {

    /// Is this task's check running right now (vs. waiting its turn)?
    func isVerifyRunning(_ id: UUID) -> Bool { runtime.verifyRunning?.id == id }
    func verifyProgress(_ id: UUID) -> (done: Int, total: Int)? { runtime.verifyProgress[id] }

    /// Would asking for this check do anything? False when the same or a stronger check is already running or waiting
    /// (menus hide those items). A full check asked for while a quick one runs is queued right after it.
    func verifyWouldQueue(_ id: UUID, full: Bool) -> Bool {
        guard verifyingJobs.contains(id) else { return true }
        guard full else { return false }
        let fullRunning = runtime.verifyRunning?.id == id && runtime.verifyRunning?.full == true
        return !fullRunning && !runtime.verifyQueue.contains { $0.id == id && $0.full }
    }

    private func record(_ id: UUID) -> TransferJob? {
        jobs.first(where: { $0.id == id }) ?? history.first(where: { $0.id == id })
    }

    /// Change a task in the queue and its History record together.
    func updateRecords(_ id: UUID, _ change: (inout TransferJob) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[i]) }
        if let h = history.firstIndex(where: { $0.id == id }) { change(&history[h]); scheduleHistorySave() }
        scheduleSave()
    }

    /// Queue a check. Runs one at a time; a card that isn't inserted gets "Insert card to verify" (never a mismatch).
    func enqueueVerify(_ id: UUID, full: Bool, automatic: Bool) {
        guard let job = record(id) else { return }
        if verifyingJobs.contains(id) {
            if let q = runtime.verifyQueue.firstIndex(where: { $0.id == id }) {
                // Waiting its turn: a full request upgrades a waiting quick one
                if full && !runtime.verifyQueue[q].full {
                    runtime.verifyQueue[q] = VerifyRequest(id: id, full: true, automatic: automatic && runtime.verifyQueue[q].automatic)
                    updateRecords(id) { $0.verifyPendingFull = true }
                }
                return
            }
            if let running = runtime.verifyRunning, running.id == id, full, !running.full {
                // A quick check is running: run the full one right after it (never drop the user's request)
                runtime.verifyQueue.append(VerifyRequest(id: id, full: true, automatic: automatic))
                updateRecords(id) { $0.verifyPending = true; $0.verifyPendingFull = true }
                addLog(.info, L("完整校验已排在当前的快速核对之后：", "Full check queued after the current quick check: ") + job.sourceLabel)
            } else if !automatic {
                addLog(.info, L("这个任务已经在校验：", "Already being checked: ") + job.sourceLabel)
            }
            return
        }
        if case .missing = resolveCardSource(job) { setNeedsCard(id, full: full, requested: !automatic); return }
        updateRecords(id) { $0.verifyPending = true; $0.verifyPendingFull = full }
        guard client != nil, engineAlive else { return }   // engine not ready / restarting: resumePendingVerifies() picks it up
        verifyingJobs.insert(id)
        runtime.verifyQueue.append(VerifyRequest(id: id, full: full, automatic: automatic))
        pumpVerify()
    }

    /// `requested`: the user asked for this check just now (restarts the wait, so it still runs when the card is back).
    private func setNeedsCard(_ id: UUID, full: Bool, requested: Bool = false) {
        guard let job = record(id) else { return }
        // Keep the stronger request when a full check was already waiting
        let wantFull = full || (job.verifyPending == true && job.verifyPendingFull == true)
        updateRecords(id) {
            $0.verifyNeedsCardSince = (!requested && $0.verifyState == .needsCard ? $0.verifyNeedsCardSince : nil) ?? Date()
            $0.verifyPending = true; $0.verifyPendingFull = wantFull; $0.verifyState = .needsCard
        }
        addLog(.info, L("要校验「\(job.sourceLabel)」，请插入储存卡\(job.cardDescription)；插回后会自动校验",
                        "To verify “\(job.sourceLabel)”, insert card \(job.cardDescription) — the check runs by itself when it's back"))
    }

    /// Cancel a waiting, running or waiting-for-the-card check (and a full check queued behind a running quick one).
    func cancelVerify(_ id: UUID) {
        runtime.verifyQueue.removeAll { $0.id == id }
        if runtime.verifyRunning?.id == id {
            runtime.verifyCanceled.insert(id)
            // A check still starting is stopped as soon as rclone hands back its job id (see runVerify)
            if let jid = runtime.verifyRcloneJob, let client { Task { _ = try? await client.call("job/stop", ["jobid": jid]) } }
        } else {
            verifyingJobs.remove(id)
        }
        // A canceled request leaves the previous verdict standing
        updateRecords(id) { $0.verifyPending = nil; $0.verifyPendingFull = nil; if $0.verifyState == .needsCard { $0.verifyState = .canceled } }
        addLog(.info, L("已取消校验：", "Check canceled: ") + (record(id)?.sourceLabel ?? ""))
    }

    /// Re-queue checks that were interrupted (quit / crash / engine restart) or waiting for a card.
    func resumePendingVerifies() {
        var seen = Set<UUID>()
        for r in jobs + history where r.verifyPending == true && !seen.contains(r.id) {
            seen.insert(r.id)
            if isStaleCardCheck(r) { continue }   // waits for the user (see resumeJobsWaiting)
            enqueueVerify(r.id, full: r.verifyPendingFull ?? true, automatic: true)
        }
    }

    private func pumpVerify() {
        guard runtime.verifyRunning == nil, !runtime.verifyQueue.isEmpty, client != nil, engineAlive else { return }
        let req = runtime.verifyQueue.removeFirst()
        runtime.verifyRunning = req
        updateKeepAwake()
        Task { [weak self] in
            guard let self else { return }
            let runAgain = await self.runVerify(req)
            self.runtime.verifyRunning = nil
            self.runtime.verifyRcloneJob = nil
            self.runtime.verifyProgress[req.id] = nil
            self.runtime.verifyCanceled.remove(req.id)
            self.runtime.verifyCardPulled.remove(req.id)
            // A full check may be queued right behind this quick one: the task is still "being checked"
            if !self.runtime.verifyQueue.contains(where: { $0.id == req.id }) { self.verifyingJobs.remove(req.id) }
            self.updateKeepAwake()
            // Card ingest: a whole-card backup whose check just passed may eject the card (Settings → auto-eject).
            // Only once no further check of it is queued, so the card isn't busy any more.
            if !runAgain, !self.verifyingJobs.contains(req.id), let r = self.record(req.id), r.verifyState == .passed, r.safeToFormat {
                self.cardBackupVerified(req.id)
            }
            // The engine died mid-check: run it again on the new engine — now if it's already back, otherwise
            // restartEngine() → resumePendingVerifies() picks it up (verifyPending is still set)
            if runAgain && self.engineAlive { self.enqueueVerify(req.id, full: req.full, automatic: req.automatic) }
            self.pumpVerify()
        }
    }

    /// The card of a card task isn't mounted (any more).
    private func cardIsGone(_ job: TransferJob) -> Bool {
        guard job.isCardJob else { return false }
        if case .missing = resolveCardSource(job) { return true }
        if let root = Self.cardRoot(of: job), !FileManager.default.fileExists(atPath: root) { return true }
        return false
    }

    /// One `rclone check` through the engine (operations/check, async, own stats group).
    /// Returns true when the engine went away mid-check and the check should simply run again.
    private func runVerify(_ req: VerifyRequest) async -> Bool {
        guard let client, var job = record(req.id) else { return false }
        let id = req.id, full = req.full
        // The card may have been pulled (or moved to another mount path) since the check was queued
        switch resolveCardSource(job) {
        case .missing: setNeedsCard(id, full: full, requested: !req.automatic); return false
        case .found(let path, let root):
            if path != job.sourceFs {
                applyCardPath(&job, path: path, root: root)   // logs the new location once
                let (p, r, seen) = (job.sourceFs, job.volumeRoot, job.volumeLastSeen)
                updateRecords(id) { $0.sourceFs = p; $0.volumeRoot = r; $0.volumeLastSeen = seen }
            }
        case .notCard: break
        }
        if job.sourceIsLocal && !FileManager.default.fileExists(atPath: job.sourceFs) {
            finishVerify(id, req: req, state: .error, note: L("来源已经不在了（被移走或删除），无法校验", "The source is gone (moved or deleted), so it can't be checked"))
            return false
        }
        let mode = full ? L("完整哈希比对", "full hash compare") : L("快速核对文件清单和大小", "quick file-list & size check")
        addLog(.info, (req.automatic ? L("自动校验：", "Auto-verify: ") : L("开始校验：", "Verifying: ")) + job.sourceLabel + "（\(mode)）")

        var body: [String: Any] = ["oneWay": true, "combined": true, "_async": true,
                                   "_group": "cf-v-" + id.uuidString.prefix(8).lowercased(),
                                   "_config": ["Checkers": 8, "SizeOnly": !full] as [String: Any]]
        if job.isSingleFile == true {
            let (parent, name) = Self.splitParent(job.sourceFs)
            guard let list = writeFileList(for: job, names: [name]) else {
                finishVerify(id, req: req, state: .error, note: L("无法写入临时清单", "Couldn't write a temporary file list")); return false
            }
            body["srcFs"] = parent
            body["_filter"] = ["FilesFromRaw": [list.path]]
        } else if let names = job.includeFiles {
            let keep = job.settings.excludeSystemJunk ? names.filter { !Self.isJunkName(($0 as NSString).lastPathComponent) } : names
            guard let list = writeFileList(for: job, names: keep) else {
                finishVerify(id, req: req, state: .error, note: L("无法写入临时清单", "Couldn't write a temporary file list")); return false
            }
            body["srcFs"] = job.sourceFs
            body["_filter"] = ["FilesFromRaw": [list.path]]
        } else {
            body["srcFs"] = job.sourceFs
            let ex = excludeRules(job.settings)
            if !ex.isEmpty { body["_filter"] = ["ExcludeRule": ex] }
        }
        body["dstFs"] = job.destFs

        if let hook = runtime.testHookBeforeVerifyCall { await hook(id) }
        let jid: Int
        do {
            let resp = try await client.call("operations/check", body)
            guard let n = (resp["jobid"] as? NSNumber)?.intValue else {
                finishVerify(id, req: req, state: .error, note: L("后台服务没有返回任务号", "The engine didn't return a job id")); return false
            }
            jid = n
        } catch {
            finishVerify(id, req: req, state: .error, note: error.localizedDescription); return false
        }
        runtime.verifyRcloneJob = jid
        if let hook = runtime.testHookAfterVerifyStart { await hook(id) }
        let group = body["_group"] as? String ?? ""
        var lastUI = Date.distantPast
        var output: [String: Any]? = nil
        var jobError = ""
        var stopSent = false
        var statusFailures = 0
        var engineLost = false
        while true {
            // Canceled (also while rclone was still starting) or the card was pulled: stop rclone's check right away
            if !stopSent && (runtime.verifyCanceled.contains(id) || runtime.verifyCardPulled.contains(id)) {
                stopSent = true
                _ = try? await client.call("job/stop", ["jobid": jid])
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let st = try? await client.call("core/stats", ["group": group]) {
                let done = (st["checks"] as? NSNumber)?.intValue ?? 0
                let total = (st["totalChecks"] as? NSNumber)?.intValue ?? 0
                runtime.verifyProgress[id] = (done, total)
                if Date().timeIntervalSince(lastUI) > 1 { lastUI = Date(); objectWillChange.send() }
            }
            guard let st = try? await client.call("job/status", ["jobid": jid]) else {
                // The engine went away (crash → automatic restart): run the check again on the new engine
                statusFailures += 1
                if self.client !== client || !engineAlive { engineLost = true; break }
                if statusFailures >= 20 { jobError = L("后台服务里找不到这次校验", "The engine lost track of this check"); break }
                continue
            }
            statusFailures = 0
            if st["finished"] as? Bool ?? false {
                output = st["output"] as? [String: Any]
                jobError = st["error"] as? String ?? ""
                break
            }
        }
        if engineLost {
            addLog(.warn, L("后台服务重启，校验被打断，会自动重新开始：", "The engine restarted during a check; it will run again: ") + job.sourceLabel)
            return true
        }
        _ = try? await client.call("core/stats-delete", ["group": group])
        if runtime.verifyCanceled.contains(id) {
            addLog(.info, L("校验已取消：", "Check canceled: ") + job.sourceLabel)
            return false
        }
        let out = output ?? [:]
        // combined: "= a" match, "+ a" missing in the cloud, "* a" different, "! a" couldn't be read (rclone 1.74, verified)
        let combined = out["combined"] as? [String] ?? []
        func entries(_ p: String) -> [String] { combined.filter { $0.hasPrefix(p) }.map { String($0.dropFirst(2)) } }
        let matching = entries("= ").count
        let missing = entries("+ "), differ = entries("* "), errs = entries("! ")
        let success = out["success"] as? Bool ?? false
        let status = out["status"] as? String ?? ""
        let ok = output != nil && jobError.isEmpty && success && missing.isEmpty && differ.isEmpty && errs.isEmpty
        // The card was pulled during the check (or is gone now): whatever rclone saw is not a verdict — wait for the card.
        // A clean pass stays a pass: every file was read and matched before the card left.
        if !ok && job.isCardJob {
            var gone = runtime.verifyCardPulled.contains(id) || cardIsGone(job)
            if !gone && (!errs.isEmpty || !jobError.isEmpty || output == nil) {
                // Read errors can arrive a moment before macOS reports the unmount: look again shortly
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                gone = runtime.verifyCardPulled.contains(id) || cardIsGone(job)
            }
            if gone { setNeedsCard(id, full: full, requested: !req.automatic); return false }
        }
        // The check itself couldn't run to the end
        if output == nil || !jobError.isEmpty {
            finishVerify(id, req: req, state: .error, note: String(jobError.prefix(300)))
            return false
        }
        if !success && combined.isEmpty {
            // Nothing was compared at all (e.g. "directory not found" on the source): that's not a verdict either way
            finishVerify(id, req: req, state: .error, note: status.isEmpty ? L("rclone 没有给出结果", "rclone gave no result") : String(status.prefix(300)))
            return false
        }
        var parts = [L("\(matching) 个文件一致", "\(matching) files match")]
        func names(_ a: [String]) -> String {
            a.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (a.count > 3 ? "…" : "")
        }
        if !missing.isEmpty { parts.append(L("\(missing.count) 个缺失（", "\(missing.count) missing (") + names(missing) + L("）", ")")) }
        if !differ.isEmpty { parts.append(L("\(differ.count) 个不一致（", "\(differ.count) different (") + names(differ) + L("）", ")")) }
        if !errs.isEmpty { parts.append(L("\(errs.count) 个读取出错（", "\(errs.count) couldn't be read (") + names(errs) + L("）", ")")) }
        finishVerify(id, req: req, state: ok ? .passed : .failed, note: parts.joined(separator: L("，", ", ")))
        return false
    }

    /// Record a check's outcome on the task and its History record. `verified` always reflects the latest completed check.
    private func finishVerify(_ id: UUID, req: VerifyRequest, state: VerifyState, note: String) {
        guard let job = record(id) else { return }
        let modeTag = req.full ? L("完整哈希", "full hash") : L("快速核对", "quick check")
        let ok = state == .passed
        let next = runtime.verifyQueue.first { $0.id == id }   // e.g. a full check queued behind this quick one
        updateRecords(id) { j in
            j.verifyPending = next == nil ? nil : true
            j.verifyPendingFull = next.map { $0.full }
            j.verifyState = state
            if state == .passed || state == .failed {
                j.verified = ok
                j.verifyMode = req.full ? "full" : "quick"
                j.verifiedAt = Date()
                j.verifyNote = (ok ? "✓ " : "✗ ") + note + " · " + modeTag
            } else {
                // Couldn't check: the previous result (if any) still stands, but say why this one didn't run
                j.verifyNote = "? " + note + " · " + modeTag
            }
        }
        let label = job.sourceLabel
        switch state {
        case .passed:
            let safe = record(id)?.safeToFormat ?? false
            let tail = safe ? L(" 与网盘一致，可放心格式化储存卡", " matches the cloud — safe to format the card") : L(" 校验一致", " matches")
            addLog(.success, L("校验通过：", "Verified: ") + label + tail + "（\(note)）")
            if !req.automatic { notify(L("校验通过", "Verified"), label + L(" 校验一致", " matches")) }
        case .failed:
            addLog(.error, L("校验发现差异：", "Verify found differences: ") + "\(label) — \(note)")
            // Automatic checks are reported in the end-of-queue summary (QueueLive)
            if !req.automatic { notify(L("校验发现差异", "Verify found differences"), label + " — " + note) }
        default:
            addLog(.warn, L("无法校验：", "Couldn't verify: ") + "\(label) — \(note)")
        }
    }
}
