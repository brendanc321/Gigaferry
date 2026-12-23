import AppKit

// How the queue uses the big-file engine (BigFiles.swift):
//   · When an upload (this Mac → Google Drive) or download (Google Drive → this Mac) starts, files of at least the
//     big-file size are split off into their own tasks, placed before it; rclone skips them (MaxSize) in its part.
//     A whole-card check afterwards still covers every file, so "safe to format" needs the big files too.
//   · A big task runs here, not in rclone: progress, pause / resume (continues from the byte offset), cancel.
//   · Network trouble → "Network dropped at 312.4 GB — will continue from there when it's back": waiting, no retry
//     attempt used; a probe (15 s, backing off to 2 min; at once after the Mac wakes) queues it again.
//   · A card pulled mid-file → waits for that card (volume UUID) and continues from the byte offset.

@MainActor
final class BigFileRuntime {
    static let shared = BigFileRuntime()
    var tasks: [UUID: Task<Void, Never>] = [:]
    var clients: [String: DriveClient] = [:]
    var nextProbe: Date = .distantPast
    var probeDelay: TimeInterval = 15
    var probing = false
    var lastProgress: [UUID: (Date, Int64)] = [:]
    var wakeObserver: NSObjectProtocol?
    /// Self-test: a token store / root used instead of rclone's config for this remote
    var testStores: [String: DriveTokenStore] = [:]
}

extension QueueEngine {
    private var big: BigFileRuntime { BigFileRuntime.shared }

    // MARK: Which tasks qualify

    /// The Drive remote (base name) and its spec when big files to / from `fs` can use the engine
    func bigDriveSpec(_ fs: String) -> (remote: String, spec: String, path: String)? {
        guard BigFiles.thresholdBytes > 0, !fs.hasPrefix("/"), let c = fs.firstIndex(of: ":") else { return nil }
        let spec = String(fs[..<c]), path = String(fs[fs.index(after: c)...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = RemoteSpec.base(spec)
        if RemoteSpec.param("shared_with_me", in: spec) == "true" || RemoteSpec.param("root_folder_id", in: spec) != nil { return nil }
        let isDrive = remote(named: base)?.isDrive == true
        let testDrive = isTestDataDir && big.testStores[base] != nil
        guard isDrive || testDrive else { return nil }
        return (base, spec, path)
    }

    func bigEligible(_ job: TransferJob) -> Bool {
        switch job.direction {
        case .upload: return job.sourceIsLocal && bigDriveSpec(job.destFs) != nil
        case .download: return job.destIsLocal && bigDriveSpec(job.sourceFs) != nil
        default: return false
        }
    }

    // MARK: Splitting a task (called by startJob)

    /// Returns true when startJob must stop here (the task became a big task and was started, or it waits behind its
    /// new big tasks, or there's nothing left for rclone).
    func prepareBigFiles(_ id: UUID) async -> Bool {
        guard let i0 = jobs.firstIndex(where: { $0.id == id }) else { return true }
        var job = jobs[i0]
        if job.bigFile == true { startBigJob(id); return true }
        guard bigEligible(job) else { return false }
        let t = BigFiles.thresholdBytes
        var found: [(rel: String, size: Int64, fileID: String?)] = []
        if job.direction == .upload {
            if job.isSingleFile == true {
                let size = ((try? FileManager.default.attributesOfItem(atPath: job.sourceFs))?[.size] as? NSNumber)?.int64Value ?? 0
                if size >= t {   // the task itself is one big file
                    job.bigFile = true
                    job.bigConflict = bigConflictMode(job)
                    commit(job); scheduleSave()
                    startBigJob(id)
                    return true
                }
                return false
            }
            found = await Task.detached(priority: .utility) { [names = job.includeFiles, src = job.sourceFs, junk = job.settings.excludeSystemJunk] in
                Self.scanBigLocal(src, names: names, threshold: t, skipJunk: junk)
            }.value
        } else {
            guard let client, let d = bigDriveSpec(job.sourceFs) else { return false }
            if job.isSingleFile == true {
                guard let st = try? await client.call("operations/stat", ["fs": d.spec + ":", "remote": d.path], timeout: 60),
                      let item = st["item"] as? [String: Any], let size = (item["Size"] as? NSNumber)?.int64Value, size >= t else { return false }
                job.bigFile = true
                job.bigFileID = item["ID"] as? String
                commit(job); scheduleSave()
                startBigJob(id)
                return true
            }
            guard let r = try? await client.call("operations/list", ["fs": d.spec + ":", "remote": d.path, "opt": ["recurse": true, "filesOnly": true]], timeout: 600),
                  let list = r["list"] as? [[String: Any]] else { return false }
            let prefix = d.path.isEmpty ? "" : d.path + "/"
            for f in list {
                // rc's operations/list gives paths from the remote's top: make them relative to the task's folder
                guard let size = (f["Size"] as? NSNumber)?.int64Value, size >= t, var p = f["Path"] as? String else { continue }
                if !prefix.isEmpty, p.hasPrefix(prefix) { p = String(p.dropFirst(prefix.count)) }
                if job.includeFiles != nil && !(job.includeFiles ?? []).contains(p) { continue }
                found.append((p, size, f["ID"] as? String))
            }
        }
        guard stillStartable(id), let i = jobs.firstIndex(where: { $0.id == id }) else { return true }
        job = jobs[i]
        let known = Set(job.bigSplit ?? [])
        let new = found.filter { !known.contains($0.rel) }
        if job.bigSplit == nil || !new.isEmpty { job.bigSplit = (job.bigSplit ?? []) + new.map(\.rel) }
        guard !new.isEmpty else { commit(job); return false }
        // One task per big file, before this one
        var kids: [TransferJob] = []
        for f in new {
            let parentRel = (f.rel as NSString).deletingLastPathComponent
            let name = (f.rel as NSString).lastPathComponent
            var k: TransferJob
            if job.direction == .upload {
                let dest = parentRel.isEmpty ? job.destFs : Self.joinFs(job.destFs, parentRel)
                k = TransferJob(sourceFs: (job.sourceFs as NSString).appendingPathComponent(f.rel), sourceLabel: name, destFs: dest,
                                destLabel: job.destLabel, direction: .upload, presetName: job.presetName, settings: job.settings)
                k.volumeName = job.volumeName; k.volumeUUID = job.volumeUUID; k.volumeTotal = job.volumeTotal
                k.volumeRoot = job.volumeRoot; k.volumeLastSeen = job.volumeLastSeen
                k.bigConflict = bigConflictMode(job)
            } else {
                let dest = parentRel.isEmpty ? job.destFs : (job.destFs as NSString).appendingPathComponent(parentRel)
                k = TransferJob(sourceFs: Self.joinFs(job.sourceFs, f.rel), sourceLabel: name, destFs: dest,
                                destLabel: job.destLabel, direction: .download, presetName: job.presetName, settings: job.settings)
                k.bigFileID = f.fileID
            }
            k.isSingleFile = true
            k.bigFile = true
            k.totalBytes = f.size
            k.shootDate = job.shootDate; k.project = job.project; k.shoot = job.shoot; k.camera = job.camera
            kids.append(k)
        }
        // Files left for rclone? (a folder of only big files has nothing else to do)
        if job.includeFiles != nil {
            job.includeFiles = job.includeFiles?.filter { n in !new.contains { $0.rel == n } }
        }
        jobs.remove(at: i)
        jobs.insert(contentsOf: kids, at: i)
        jobs.insert(job, at: i + kids.count)
        addLog(.info, L("「\(job.sourceLabel)」里有 \(kids.count) 个大文件（≥ \(Format.bytes(t))），改由断点续传单独传：中断后从断点继续，不用从头传",
                        "\(kids.count) big file(s) (≥ \(Format.bytes(t))) in “\(job.sourceLabel)” go as their own tasks with byte-level resume: if anything interrupts them, they continue where they stopped"))
        if job.includeFiles?.isEmpty == true {
            // Only big files were listed: nothing left for rclone
            if let k = jobs.firstIndex(where: { $0.id == id }) {
                var p = jobs[k]
                p.status = .completed; p.finishedAt = Date(); p.verified = false
                p.verifyNote = L("全部是大文件，已拆成单独的任务", "All files were big — each one is its own task")
                jobs[k] = p
                recordHistory(p)
            }
        }
        scheduleSave()
        return true   // the first big task starts at the next tick
    }

    nonisolated static func joinFs(_ fs: String, _ rel: String) -> String {
        if fs.hasSuffix(":") || fs.hasSuffix("/") { return fs + rel }
        return fs + "/" + rel
    }

    func bigConflictMode(_ job: TransferJob) -> String {
        guard let m = conflictMode(for: job) else { return "moveAside" }
        return m.rawValue
    }

    /// Files ≥ threshold under a local folder (or among `names` in it), relative paths
    nonisolated static func scanBigLocal(_ root: String, names: [String]?, threshold: Int64, skipJunk: Bool) -> [(rel: String, size: Int64, fileID: String?)] {
        let fm = FileManager.default
        var out: [(String, Int64, String?)] = []
        if let names {
            for n in names where !(skipJunk && JunkFiles.isJunkPath(n)) {
                if let s = (try? fm.attributesOfItem(atPath: (root as NSString).appendingPathComponent(n)))?[.size] as? NSNumber, s.int64Value >= threshold {
                    out.append((n, s.int64Value, nil))
                }
            }
            return out
        }
        let base = URL(fileURLWithPath: root).standardizedFileURL
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) else { return [] }
        while let u = en.nextObject() as? URL {
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true,
                  let size = v.fileSize, Int64(size) >= threshold else { continue }
            let rel = String(u.standardizedFileURL.path.dropFirst(base.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if skipJunk && JunkFiles.isJunkPath(rel) { continue }
            out.append((rel, Int64(size), nil))
        }
        return out.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
    }

    /// rclone's part of a task with big files split off skips files that big
    func bigFilterMaxSize(_ job: TransferJob) -> String? {
        guard !(job.bigSplit ?? []).isEmpty, BigFiles.thresholdBytes > 0 else { return nil }
        return "\(BigFiles.thresholdBytes - 1)B"
    }

    // MARK: Running a big task

    private func driveClient(remote: String) async throws -> (DriveClient, root: String) {
        var rootFolder = "root"
        if let c = client, let cfg = try? await c.call("config/get", ["name": remote], timeout: 20), let r = cfg["root_folder_id"] as? String, !r.isEmpty {
            rootFolder = r
        }
        if let d = big.clients[remote] { return (d, rootFolder) }
        let store: DriveTokenStore
        if isTestDataDir, let s = big.testStores[remote] { store = s }
        else {
            guard let c = client else { throw BigError.network(L("后台服务还没准备好", "engine not ready")) }
            store = RcloneTokenStore(remote: remote, client: c, rclonePath: rclonePath)
        }
        let d = DriveClient(store: store)
        big.clients[remote] = d
        return (d, rootFolder)
    }

    func startBigJob(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), big.tasks[id] == nil else { return }
        var job = jobs[i]
        // A card task: find that card (it may be mounted somewhere else now)
        switch resolveCardSource(job) {
        case .missing(let other):
            setWaitingForCard(&job, otherCardAtPath: other)
            commit(job); scheduleSave()
            return
        case .found(let path, let root): applyCardPath(&job, path: path, root: root)
        case .notCard: break
        }
        job.status = .running
        job.error = nil; job.errorKind = nil; job.failedFiles = nil; job.jobid = nil
        job.speed = 0; job.etaSeconds = nil
        job.totalTransfers = 1; job.transfersDone = 0
        if job.startedAt == nil { job.startedAt = Date() }
        commit(job)
        runStartedAt[id] = Date()
        noteJobStarted(job)
        updateKeepAwake()
        installWakeObserver()
        addLog(.info, "▶ " + L("开始传输（断点续传）：", "Started (resumable): ") + "\(job.sourceLabel) → \(job.destFs)")
        let snapshot = job
        big.tasks[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = Date()
            do {
                let result = try await self.runBig(snapshot)
                self.bigFinished(id, result: result, error: nil, started: started)
            } catch {
                self.bigFinished(id, result: nil, error: DriveClient.classify(error), started: started)
            }
            self.big.tasks[id] = nil
        }
    }

    private func runBig(_ job: TransferJob) async throws -> BigResult {
        let id = job.id
        let progress: @Sendable (Int64, Int64, ResumeInfo) -> Void = { done, total, info in
            Task { @MainActor [weak self] in self?.bigProgress(id, done: done, total: total, info: info) }
        }
        if job.direction == .upload {
            guard let d = bigDriveSpec(job.destFs) else { throw BigError.api(0, "", "not a Google Drive destination") }
            let (drive, rootFolder) = try await driveClient(remote: d.remote)
            let team = RemoteSpec.teamDrive(d.spec)
            let mode = job.bigConflict ?? bigConflictMode(job)
            var replaced: String?
            if mode == ConflictMode.moveAside.rawValue {
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
                replaced = "\(Self.replacedFolder)/\(f.string(from: Date()))" + (d.path.isEmpty ? "" : "/" + d.path)
            }
            let spec = BigUploadSpec(key: BigJournal.key("u:" + id.uuidString), source: job.sourceFs, parentPath: d.path,
                                     root: team ?? rootFolder, driveID: team, name: (job.sourceFs as NSString).lastPathComponent,
                                     conflict: mode, replacedPath: replaced)
            let t = Task.detached { try await BigUploader.run(spec, drive: drive, progress: progress) }
            return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
        } else {
            guard let d = bigDriveSpec(job.sourceFs) else { throw BigError.api(0, "", "not a Google Drive source") }
            let (drive, rootFolder) = try await driveClient(remote: d.remote)
            let team = RemoteSpec.teamDrive(d.spec)
            var fid = job.bigFileID
            if fid == nil {
                let parent = try await drive.resolve(root: team ?? rootFolder, driveID: team, path: (d.path as NSString).deletingLastPathComponent, create: false)
                fid = try await drive.children(parent, name: (d.path as NSString).lastPathComponent, driveID: team).first { !$0.isFolder }?.id
            }
            guard let fileID = fid else { throw BigError.notFound(d.path) }
            let spec = BigDownloadSpec(key: BigJournal.key("d:" + id.uuidString), fileID: fileID,
                                       dest: (job.destFs as NSString).appendingPathComponent((d.path as NSString).lastPathComponent))
            let t = Task.detached { try await BigDownloader.run(spec, drive: drive, progress: progress) }
            return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
        }
    }

    private func bigProgress(_ id: UUID, done: Int64, total: Int64, info: ResumeInfo) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status == .running, jobs[i].bigFile == true else { return }
        var j = jobs[i]
        if done > j.bytes { noteTransferred(j, done - j.bytes) }
        let now = Date()
        if let (t, b) = big.lastProgress[id] {
            let dt = now.timeIntervalSince(t)
            if dt >= 0.5 {
                let inst = Double(max(0, done - b)) / dt
                j.speed = j.speed > 0 ? j.speed * 0.6 + inst * 0.4 : inst
                big.lastProgress[id] = (now, done)
            }
        } else { big.lastProgress[id] = (now, done) }
        j.bytes = done; j.totalBytes = total
        j.etaSeconds = j.speed > 0 ? Int(Double(total - done) / j.speed) : nil
        j.resume = info
        j.transferringNames = [j.sourceLabel]
        liveFiles = [LiveFile(name: j.sourceLabel, size: total, bytes: done, percent: total > 0 ? Int(done * 100 / total) : 0,
                              speed: j.speed, speedAvg: j.speed, eta: j.etaSeconds)]
        jobs[i] = j
    }

    private func bigFinished(_ id: UUID, result: BigResult?, error: BigError?, started: Date) {
        big.lastProgress[id] = nil
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        var job = jobs[i]
        guard job.status == .running else { return }   // paused / canceled while it ran: their state stands
        accumulateActiveTime(id)
        job.activeSeconds = jobs[i].activeSeconds
        if let r = result {
            job.bytes = r.bytes; job.totalBytes = r.bytes
            job.transfersDone = r.skipped ? 0 : 1
            job.resume = r.info
            job.verified = !r.md5.isEmpty
            job.verifyState = r.md5.isEmpty ? nil : .passed
            job.verifiedAt = Date(); job.verifyMode = "full"
            job.verifyNote = r.skipped ? (r.info.notes.last ?? "") : L("✓ MD5 与 Google Drive 一致（\(r.md5.prefix(8))…）", "✓ MD5 matches Google Drive (\(r.md5.prefix(8))…)")
            if r.info.interruptions > 0 {
                addLog(.success, L("断点续传：「\(job.sourceLabel)」中断 \(r.info.interruptions) 次，省下重传 \(Format.bytes(r.info.bytesSaved))",
                                   "Resumed: “\(job.sourceLabel)” — \(r.info.interruptions) interruption(s), \(Format.bytes(r.info.bytesSaved)) not sent again"))
            }
            finish(&job, success: true, error: "")
            commit(job)
            return
        }
        let e = error ?? .api(0, "", "?")
        let at = Format.bytes(job.bytes)
        switch e {
        case .canceled:
            job.status = .paused
        case .network(let m):
            noteJobFinished(&job, success: false)
            job.status = .waitingRetry
            job.errorKind = .offline
            job.resumeAfter = Date().addingTimeInterval(120)
            job.error = (job.direction == .upload
                ? L("网络在 \(at) 处断开，恢复后从那里继续", "Network dropped at \(at) — will continue from there when it's back")
                : L("网络在 \(at) 处断开，恢复后从那里继续下载", "Network dropped at \(at) — the download continues from there when it's back"))
                + "\n" + m
            big.nextProbe = Date().addingTimeInterval(15); big.probeDelay = 15
            addLog(.warn, L("网络断开（断点续传会从断点继续，不算重试次数）：", "Network dropped (resumable; continues from where it stopped, no retry used): ") + job.sourceLabel)
            updateKeepAwake(); scheduleSave()
        case .sourceGone(let p):
            if job.isCardJob, case .missing(let other) = resolveCardSource(job) {
                noteJobFinished(&job, success: false)
                setWaitingForCard(&job, otherCardAtPath: other)
                job.error = L("「\(job.volumeName ?? "储存卡")」被拔掉了，停在 \(at)。插回去就从那里继续。",
                              "Card \(job.volumeName ?? "") was removed at \(at) — plug it back in to continue from there.")
                updateKeepAwake(); scheduleSave()
            } else {
                finish(&job, success: false, error: BigError.sourceGone(p).errorDescription ?? "", kind: .sourceMissing)
            }
        case .diskFull(let n):
            noteJobFinished(&job, success: false)
            job.status = .paused
            job.error = L("磁盘空间不够：还需要大约 \(Format.bytes(n))。腾出空间后点「继续」，会从 \(at) 处接着下。",
                          "Needs about \(Format.bytes(n)) more free space. Free some up, then Resume — it continues from \(at).")
            addLog(.error, job.error ?? "")
            updateKeepAwake(); scheduleSave()
        case .auth: finish(&job, success: false, error: "oauth2: cannot fetch token: invalid_grant", kind: .auth)
        case .dailyCap: finish(&job, success: false, error: e.errorDescription ?? "", kind: .dailyCap)
        case .storageFull: finish(&job, success: false, error: e.errorDescription ?? "", kind: .storageFull)
        case .notFound: finish(&job, success: false, error: e.errorDescription ?? "", kind: job.direction == .upload ? .destMissing : .sourceMissing)
        case .sourceRead(let m): finish(&job, success: false, error: "input/output error: " + m, kind: job.direction == .upload ? .cardRead : .other)
        default: finish(&job, success: false, error: e.errorDescription ?? "", kind: .other)
        }
        commit(job)
    }

    /// Pause / cancel / remove of a running big task
    func stopBigJob(_ id: UUID) {
        big.tasks[id]?.cancel()
        big.tasks[id] = nil
        big.lastProgress[id] = nil
    }

    /// Cancel / remove: the journal and a partial download go too (a finished file is never touched)
    func discardBigState(_ job: TransferJob) {
        guard job.bigFile == true else { return }
        BigJournal.remove(BigJournal.key("u:" + job.id.uuidString))
        let dk = BigJournal.key("d:" + job.id.uuidString)
        BigJournal.remove(dk)
        if job.direction == .download, let d = bigDriveSpec(job.sourceFs) {
            let dest = (job.destFs as NSString).appendingPathComponent((d.path as NSString).lastPathComponent)
            try? FileManager.default.removeItem(atPath: BigDownloader.partPath(dest))
        }
    }

    // MARK: Waiting for the network: probe, and right after the Mac wakes

    func bigTick() {
        let waiting = jobs.contains { $0.bigFile == true && $0.status == .waitingRetry && $0.errorKind == .offline }
        guard waiting, !big.probing, Date() >= big.nextProbe else { return }
        big.probing = true
        Task { @MainActor [weak self] in
            let ok = await BigProbe.reachable()
            guard let self else { return }
            self.big.probing = false
            if ok {
                var n = 0
                for i in self.jobs.indices where self.jobs[i].bigFile == true && self.jobs[i].status == .waitingRetry && self.jobs[i].errorKind == .offline {
                    self.jobs[i].status = .queued; self.jobs[i].resumeAfter = nil; n += 1
                }
                self.big.probeDelay = 15
                if n > 0 { self.addLog(.info, L("网络回来了，\(n) 个大文件从断点继续", "Connection is back — \(n) big file(s) continue where they stopped")); self.scheduleSave() }
            } else {
                self.big.probeDelay = min(120, self.big.probeDelay * 2)
                self.big.nextProbe = Date().addingTimeInterval(self.big.probeDelay)
            }
        }
    }

    func installWakeObserver() {
        guard big.wakeObserver == nil else { return }
        big.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { BigFileRuntime.shared.nextProbe = .distantPast; BigFileRuntime.shared.probeDelay = 15 }
        }
    }

    var bigRunningIDs: Set<UUID> { Set(big.tasks.keys) }
}
