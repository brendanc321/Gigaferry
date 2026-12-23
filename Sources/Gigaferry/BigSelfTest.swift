import AppKit
import CryptoKit

// GIGAFERRY_SELFTEST_RESUME=1 (with a temporary GIGAFERRY_DATA_DIR and RCLONE_CONFIG): byte-level resume for big files
// against an in-process fake Google Drive (FakeDriveServer.swift). Never talks to Google, never reads the real
// iCloud / cards / drives: the only "card" is a disk image this test creates and mounts (hidden) in its own folder.
//   1. MD5 checkpoint and CRC-32C chaining
//   2. engine under chaos (503/429, connection resets, partial commits): uploads + downloads, token refresh written
//      back, expired session, duplicate, same-name rule, a damaged partial download, a changed source
//   3. kill -9 of a worker process at random points (GIGAFERRY_SELFTEST_RESUME_KILLS per direction, default 50)
//   4. through the queue: split-off big tasks (rclone skips them), network outage (waits, no retry used, resumes
//      after "wake"), pause / resume, a card (disk image) detached mid-file and attached again elsewhere
// Prints RESUME_OK … or RESUME_FAIL …

enum BigWorker {
    /// Worker mode for the kill -9 test: GIGAFERRY_BIG_WORKER=<spec.json>; exits 0 when the file is complete
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GIGAFERRY_BIG_WORKER"] else { return }
        guard isTestDataDir, let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let api = o["api"] as? String, let tok = o["tokenFile"] as? String else { exit(2) }
        BigFiles.testAPIBase = api
        let drive = DriveClient(store: FileTokenStore(url: URL(fileURLWithPath: tok)))
        Task.detached {
            do {
                let r: BigResult
                if o["mode"] as? String == "download" {
                    r = try await BigDownloader.run(BigDownloadSpec(key: o["key"] as! String, fileID: o["fileID"] as! String, dest: o["dest"] as! String), drive: drive) { _, _, _ in }
                } else {
                    let spec = BigUploadSpec(key: o["key"] as! String, source: o["source"] as! String, parentPath: o["parentPath"] as? String ?? "",
                                             root: "root", driveID: nil, name: o["name"] as! String, conflict: "moveAside", replacedPath: nil)
                    r = try await BigUploader.run(spec, drive: drive) { _, _, _ in }
                }
                let out = ["md5": r.md5, "interruptions": r.info.interruptions, "saved": r.info.bytesSaved, "resent": r.info.resent] as [String: Any]
                if let res = o["result"] as? String, let od = try? JSONSerialization.data(withJSONObject: out) { BigJournal.atomicWrite(od, to: URL(fileURLWithPath: res)) }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("WORKER_ERR \(error.localizedDescription)\n".utf8))
                exit(3)
            }
        }
        dispatchMain()
    }
}

@MainActor
enum BigSelfTest {
    static func run(engine: QueueEngine) {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        var fails: [String] = []
        var checks = 0
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        func check(_ ok: Bool, _ what: String) { checks += 1; out((ok ? "RESUME_CHECK ok  " : "RESUME_CHECK FAIL ") + what); if !ok { fails.append(what) } }
        @Sendable func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
        /// A word to look for in a message (tests run in English or Chinese); not a UI string
        func word(_ zh: String, _ en: String) -> String { Loc.current == .zh ? zh : en }
        func md5(_ d: Data) -> String { Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined() }
        func blob(_ n: Int, _ seed: UInt8) -> Data {
            var d = Data(count: n)
            d.withUnsafeMutableBytes { p in
                let b = p.bindMemory(to: UInt8.self)
                var x = UInt32(seed) &* 2654435761 &+ 1
                for i in 0..<n { x = x &* 1103515245 &+ 12345; b[i] = UInt8(truncatingIfNeeded: x >> 16) }
            }
            return d
        }
        var mounted: [String] = []
        func finishRun(_ extra: String) -> Never {
            for m in mounted { _ = shell("/usr/bin/hdiutil", ["detach", "-force", m]) }
            if fails.isEmpty { out("RESUME_OK checks=\(checks) " + extra) } else { out("RESUME_FAIL " + fails.joined(separator: " | ")) }
            exit(fails.isEmpty ? 0 : 1)
        }
        guard isTestDataDir, let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") else {
            out("RESUME_FAIL unsafe environment: needs GIGAFERRY_DATA_DIR and a temporary RCLONE_CONFIG"); exit(1)
        }
        Task { @MainActor in
            let base = AppPaths.supportDir.appendingPathComponent("resume-selftest", isDirectory: true)
            try? fm.removeItem(at: base)
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
            let fake = FakeDriveServer(refresh: "1//selftest-refresh")
            do { try fake.start() } catch { out("RESUME_FAIL fake drive didn't start"); exit(1) }
            BigFiles.testAPIBase = fake.base
            out("fake drive at \(fake.base) · chunk \(BigFiles.chunkBytes / 1024) KiB · segment \(BigFiles.segmentBytes / 1024) KiB · big ≥ \(Format.bytes(BigFiles.thresholdBytes))")
            let tokFile = base.appendingPathComponent("token.json")
            func writeToken(_ access: String) {
                let tok = "{\"access_token\":\"\(access)\",\"token_type\":\"Bearer\",\"refresh_token\":\"1//selftest-refresh\",\"expiry\":\"2030-01-01T00:00:00Z\"}"
                let o: [String: Any] = ["token": tok, "client_id": "selftest.apps.googleusercontent.com", "client_secret": "selftest-secret"]
                BigJournal.atomicWrite(try! JSONSerialization.data(withJSONObject: o), to: tokFile)
            }
            writeToken("ya29.not-valid")   // the stored token is stale: the first call refreshes it

            // 1. Pure parts
            do {
                let d = blob(3_000_001, 1)
                var m = MD5State(); m.update(d.prefix(1_234_567))
                let saved = m.data
                var r = MD5State(data: saved)!; r.update(d.suffix(from: 1_234_567))
                check(r.hex == md5(d), "MD5 state survives a checkpoint")
                check(CRC32C.checksum(d) == CRC32C.checksum(d.suffix(from: 1000), seed: CRC32C.checksum(d.prefix(1000))), "CRC-32C chains")
                check(DriveClient.apiError(403, Data(#"{"error":{"message":"The user has exceeded their Drive storage quota","errors":[{"reason":"storageQuotaExceeded"}]}}"#.utf8)) == .storageFull, "quota error → storage full")
                check(DriveClient.apiError(403, Data(#"{"error":{"message":"User rate limit exceeded.","errors":[{"reason":"uploadLimitExceeded"}]}}"#.utf8)) == .dailyCap, "upload limit → daily cap")
                if case .busy = DriveClient.apiError(503, Data()) { check(true, "503 → busy") } else { check(false, "503 → busy") }
                check(DriveClient.classify(URLError(.notConnectedToInternet)) == .network(URLError(.notConnectedToInternet).localizedDescription), "offline → network")
            }

            // 2. Engine under chaos (in-process)
            let drive = DriveClient(store: FileTokenStore(url: tokFile))
            let srcDir = base.appendingPathComponent("src", isDirectory: true)
            try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
            func upload(_ spec: BigUploadSpec, maxRuns: Int = 80) async -> (BigResult?, Int, String) {
                var runs = 0, last = ""
                while runs < maxRuns {
                    runs += 1
                    do { return (try await BigUploader.run(spec, drive: drive) { _, _, _ in }, runs, "") }
                    catch { last = "\(error)"; await sleep(0.05) }
                }
                return (nil, runs, last)
            }
            func download(_ spec: BigDownloadSpec, maxRuns: Int = 80) async -> (BigResult?, Int, String) {
                var runs = 0, last = ""
                while runs < maxRuns {
                    runs += 1
                    do { return (try await BigDownloader.run(spec, drive: drive) { _, _, _ in }, runs, "") }
                    catch { last = "\(error)"; await sleep(0.05) }
                }
                return (nil, runs, last)
            }
            let a = blob(24 << 20, 2)
            let aURL = srcDir.appendingPathComponent("A001.mov"); try? a.write(to: aURL)
            fake.chaos = .init(failRate: 0.08, resetRate: 0.08, partialRate: 0.1)
            let before = fake.stats()
            let (ra, runsA, errA) = await upload(BigUploadSpec(key: "t-a", source: aURL.path, parentPath: "Chaos/Day 1", root: "root", driveID: nil, name: "A001.mov", conflict: "moveAside", replacedPath: "_Gigaferry-replaced/x/Chaos/Day 1"))
            let afterA = fake.stats()
            check(ra?.md5 == md5(a) && fake.sha256(name: "A001.mov") == [hex(a)], "chaos upload completes, identical (\(runsA) run(s)) \(errA)")
            check(afterA.refreshes - before.refreshes >= 1, "stale token refreshed")
            let savedTok = (try? Data(contentsOf: tokFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["token"] as? String ?? ""
            check(!savedTok.contains("ya29.not-valid") && savedTok.contains("ya29.fake-"), "refreshed token written back")
            let resentA = afterA.received - before.received - Int64(a.count)
            out("chaos upload: \(runsA) run(s), \(Format.bytes(afterA.received - before.received)) sent for \(Format.bytes(Int64(a.count))) (extra \(Format.bytes(resentA)))")
            check(fake.folderID(named: "Day 1") != nil, "folders created on the way")

            let b = blob(20 << 20, 3)
            let bid = fake.seed(name: "B002.mov", data: b)
            let dlDir = base.appendingPathComponent("dl", isDirectory: true)
            try? fm.createDirectory(at: dlDir, withIntermediateDirectories: true)
            let (rb, runsB, errB) = await download(BigDownloadSpec(key: "t-b", fileID: bid, dest: dlDir.appendingPathComponent("B002.mov").path))
            check(rb != nil && (try? Data(contentsOf: dlDir.appendingPathComponent("B002.mov"))).map(hex) == hex(b), "chaos download completes, identical (\(runsB) run(s)) \(errB)")
            check(!fm.fileExists(atPath: BigDownloader.partPath(dlDir.appendingPathComponent("B002.mov").path)), "no part file left")
            fake.chaos = .init()

            // Expired session: stop mid-way, sessions forgotten (a week later), continue
            let c = blob(12 << 20, 4)
            let cURL = srcDir.appendingPathComponent("C003.mov"); try? c.write(to: cURL)
            let cSpec = BigUploadSpec(key: "t-c", source: cURL.path, parentPath: "Exp", root: "root", driveID: nil, name: "C003.mov", conflict: "moveAside", replacedPath: nil)
            let tc = Task.detached { try await BigUploader.run(cSpec, drive: drive) { _, _, _ in } }
            for _ in 0..<200 { await sleep(0.01); if (BigJournal.load(UploadJournal.self, key: "t-c")?.offset ?? 0) > 2 << 20 { break } }
            tc.cancel(); _ = try? await tc.value
            fake.expireSessions()
            let (rc, _, _) = await upload(cSpec)
            check(rc?.md5 == md5(c) && (rc?.info.notes.contains { $0.contains(word("过期", "expired")) } ?? false), "expired session: started again and said so")

            // Duplicate: the same file again is recognised, nothing uploaded
            let s0 = fake.stats().received
            let (rdup, _, _) = await upload(BigUploadSpec(key: "t-dup", source: aURL.path, parentPath: "Chaos/Day 1", root: "root", driveID: nil, name: "A001.mov", conflict: "moveAside", replacedPath: "_Gigaferry-replaced/x/Chaos/Day 1"))
            check(rdup?.skipped == true && fake.stats().received == s0 && fake.liveFiles(named: "A001.mov") == 1, "duplicate: already on Drive, nothing sent")
            // Same name, different content: the old one goes to the safety folder
            let a2 = blob(6 << 20, 5); try? a2.write(to: aURL)
            let (ra2, _, _) = await upload(BigUploadSpec(key: "t-a2", source: aURL.path, parentPath: "Chaos/Day 1", root: "root", driveID: nil, name: "A001.mov", conflict: "moveAside", replacedPath: "_Gigaferry-replaced/x/Chaos/Day 1"))
            check(ra2?.md5 == md5(a2) && fake.liveFiles(named: "A001.mov") == 2 && fake.folderID(named: "_Gigaferry-replaced") != nil, "same name: old one moved to _Gigaferry-replaced")

            // A damaged byte in a finished segment of a partial download is caught and fetched again
            let d = blob(16 << 20, 6)
            let did = fake.seed(name: "D004.mov", data: d)
            let dDest = dlDir.appendingPathComponent("D004.mov").path
            let dSpec = BigDownloadSpec(key: "t-d", fileID: did, dest: dDest)
            let td = Task.detached { try await BigDownloader.run(dSpec, drive: drive) { _, _, _ in } }
            for _ in 0..<300 { await sleep(0.01); if (BigJournal.load(DownloadJournal.self, key: "t-d")?.done.count ?? 0) >= 3 { break } }
            td.cancel(); _ = try? await td.value
            if let jd = BigJournal.load(DownloadJournal.self, key: "t-d"), let seg = jd.done.keys.sorted().first, let h = FileHandle(forUpdatingAtPath: BigDownloader.partPath(dDest)) {
                let off = UInt64(Int64(seg) * jd.segment + 777)
                try? h.seek(toOffset: off); let byte = (try? h.read(upToCount: 1)) ?? Data([0])
                try? h.seek(toOffset: off); try? h.write(contentsOf: Data([byte[0] ^ 0xFF])); try? h.close()
            }
            let (rd, _, _) = await download(dSpec)
            check(rd != nil && (try? Data(contentsOf: URL(fileURLWithPath: dDest))).map(hex) == hex(d), "damaged partial download repaired, identical")
            check(rd?.info.notes.contains { $0.contains(word("损坏", "damaged")) } ?? false, "says a damaged segment was fetched again")

            // The source changed between interruptions: start over and say so
            let e1 = blob(10 << 20, 7); let eURL = srcDir.appendingPathComponent("E005.mov"); try? e1.write(to: eURL)
            let eSpec = BigUploadSpec(key: "t-e", source: eURL.path, parentPath: "Changed", root: "root", driveID: nil, name: "E005.mov", conflict: "overwrite", replacedPath: nil)
            let te = Task.detached { try await BigUploader.run(eSpec, drive: drive) { _, _, _ in } }
            for _ in 0..<200 { await sleep(0.01); if (BigJournal.load(UploadJournal.self, key: "t-e")?.offset ?? 0) > 1 << 20 { break } }
            te.cancel(); _ = try? await te.value
            let e2 = blob(11 << 20, 8); try? e2.write(to: eURL)
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: eURL.path)
            let (re, _, _) = await upload(eSpec)
            check(re?.md5 == md5(e2) && (re?.info.notes.contains { $0.contains(word("改过", "changed")) } ?? false), "changed source: started again and said so")

            // 3. kill -9 at random points (a worker process: the app binary in worker mode)
            let kills = Int(env["GIGAFERRY_SELFTEST_RESUME_KILLS"] ?? "") ?? 50
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            func worker(_ spec: [String: Any], name: String) -> Process {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                var e = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIGAFERRY_SELFTEST") && !$0.key.hasPrefix("GIGAFERRY_SNAPSHOT") }
                let sp = base.appendingPathComponent("worker-\(name).json")
                var s = spec; s["api"] = fake.base; s["tokenFile"] = tokFile.path
                BigJournal.atomicWrite(try! JSONSerialization.data(withJSONObject: s), to: sp)
                e["GIGAFERRY_BIG_WORKER"] = sp.path
                p.environment = e
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                return p
            }
            for mode in ["upload", "download"] {
                fake.latency = mode == "upload" ? 0.02 : 0.08
                var killed = 0, completed = 0, fileN = 0, launched = 0, maxExtra: Int64 = 0
                let s0 = fake.stats()
                var bytesDone: Int64 = 0
                var ok = true
                while killed < kills && fileN < 40 {
                    fileN += 1
                    let data = blob(32 << 20, UInt8(40 + fileN))
                    let name = "K\(mode.prefix(1))\(fileN).mov"
                    var spec: [String: Any] = ["mode": mode, "key": "kill-\(mode)-\(fileN)", "result": base.appendingPathComponent("res-\(name).json").path]
                    var dest = ""
                    if mode == "upload" {
                        let u = srcDir.appendingPathComponent(name); try? data.write(to: u)
                        spec["source"] = u.path; spec["name"] = name; spec["parentPath"] = "Kill"
                    } else {
                        spec["fileID"] = fake.seed(name: name, data: data)
                        dest = dlDir.appendingPathComponent(name).path; spec["dest"] = dest
                    }
                    var done = false
                    while !done {
                        let p = worker(spec, name: name)
                        do { try p.run() } catch { ok = false; break }
                        launched += 1
                        let life = Double.random(in: 0.2...0.7)
                        let t0 = Date()
                        while p.isRunning && Date().timeIntervalSince(t0) < life { await sleep(0.01) }
                        if p.isRunning && killed < kills {
                            kill(p.processIdentifier, SIGKILL); p.waitUntilExit(); killed += 1
                        } else {
                            while p.isRunning { await sleep(0.02) }
                            if p.terminationStatus == 0 { done = true; completed += 1 } else if p.terminationStatus != 9 { ok = false; out("worker exit \(p.terminationStatus)"); break }
                        }
                    }
                    if !ok { break }
                    bytesDone += Int64(data.count)
                    if mode == "upload" { ok = ok && fake.sha256(name: name) == [hex(data)] }
                    else { ok = ok && (try? Data(contentsOf: URL(fileURLWithPath: dest))).map(hex) == hex(data) && !fm.fileExists(atPath: BigDownloader.partPath(dest)) }
                    let res = (try? Data(contentsOf: URL(fileURLWithPath: spec["result"] as! String))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                    maxExtra = max(maxExtra, (res?["resent"] as? NSNumber)?.int64Value ?? 0)
                    // Keep memory and disk small: this file is done
                    fake.delete(named: name)
                    try? fm.removeItem(at: srcDir.appendingPathComponent(name)); if !dest.isEmpty { try? fm.removeItem(atPath: dest) }
                }
                let s1 = fake.stats()
                let moved = mode == "upload" ? s1.received - s0.received : s1.served - s0.served
                let extra = moved - bytesDone
                let perKill = killed > 0 ? Double(extra) / Double(killed) : 0
                // Upload: under one chunk per kill. Download: the segments in flight (one per stream) plus what was
                // already in the network buffers when the process died — about one more segment
                let unit = mode == "upload" ? Int64(BigFiles.chunkBytes) : BigFiles.segmentBytes * Int64(BigFiles.downloadStreams + 1)
                out("kill -9 \(mode): \(killed) kills over \(launched) launches, \(completed) file(s) complete; moved \(Format.bytes(moved)) for \(Format.bytes(bytesDone)); re-sent \(Format.bytes(max(0, extra))) (\(Format.bytes(Int64(perKill))) per kill)")
                check(ok && killed >= kills, "kill -9 \(mode): \(killed) kills, every file identical")
                check(perKill < Double(unit), "kill -9 \(mode): less than \(mode == "upload" ? "one chunk" : "the segments in flight") re-sent per kill")
                let leftovers = (fm.enumerator(atPath: dlDir.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".gfpart") && $0.hasPrefix("K") }
                check(leftovers.isEmpty, "kill -9 \(mode): no part files left")
            }
            fake.latency = 0

            // 4. Through the queue
            let alias = base.appendingPathComponent("aliasdest", isDirectory: true)
            try? fm.createDirectory(at: alias, withIntermediateDirectories: true)
            _ = try? await engine.client?.call("config/create", ["name": "fakegd", "type": "alias", "parameters": ["remote": alias.path], "opt": ["nonInteractive": true]])
            await engine.refreshRemotes()
            BigFileRuntime.shared.testStores["fakegd"] = FileTokenStore(url: tokFile)
            @MainActor func waitJob(_ id: UUID, _ want: Set<JobStatus>, _ secs: Double = 60) async -> TransferJob? {
                for _ in 0..<Int(secs * 10) {
                    if let j = engine.jobs.first(where: { $0.id == id }), want.contains(j.status) { return j }
                    await sleep(0.1)
                }
                return engine.jobs.first { $0.id == id }
            }
            // a. A folder with small files and a big one: the big one becomes its own task first, rclone skips it
            let q = base.appendingPathComponent("Shoot", isDirectory: true)
            try? fm.createDirectory(at: q.appendingPathComponent("CLIP"), withIntermediateDirectories: true)
            let big1 = blob(9 << 20, 9), small1 = blob(40_000, 10)
            try? big1.write(to: q.appendingPathComponent("CLIP/C0001.MP4")); try? small1.write(to: q.appendingPathComponent("CLIP/C0001M01.XML"))
            engine.autoVerify = false
            engine.addUploadJobs(sources: [q], destRemote: "fakegd", destPath: "QTest", intoChosenFolder: true)
            guard let parent = engine.jobs.last(where: { $0.sourceFs == q.path }) else { check(false, "queue: task added"); finishRun("") }
            let pj = await waitJob(parent.id, [.completed, .failed], 90)
            let kid = engine.jobs.first { $0.bigFile == true && $0.sourceFs.hasSuffix("CLIP/C0001.MP4") }
            check(kid != nil && kid?.status == .completed && kid?.verified == true, "queue: the big file was its own task, checked by MD5")
            check(pj?.status == .completed, "queue: the folder task finished (\(pj?.status.rawValue ?? "-") \(pj?.error ?? ""))")
            check(fake.sha256(name: "C0001.MP4") == [hex(big1)], "queue: big file on Drive, identical")
            let aliasFiles = fm.enumerator(atPath: alias.path)?.allObjects as? [String] ?? []
            check(aliasFiles.contains { $0.hasSuffix("C0001M01.XML") } && !aliasFiles.contains { $0.hasSuffix("C0001.MP4") }, "queue: rclone moved the small file and skipped the big one")
            if let ki = engine.jobs.firstIndex(where: { $0.id == kid?.id }), let pi = engine.jobs.firstIndex(where: { $0.id == parent.id }) { check(ki < pi, "queue: big task placed before its folder") }

            // a2. A download of a folder: the big file comes from Drive with Range requests, rclone brings the rest
            let dlFolder = fake.makeFolder("QDown")
            let big5 = blob(7 << 20, 14), small5 = blob(30_000, 15)
            fake.seed(name: "Big5.mov", data: big5, parent: dlFolder)
            try? fm.createDirectory(at: alias.appendingPathComponent("QDown"), withIntermediateDirectories: true)
            try? big5.write(to: alias.appendingPathComponent("QDown/Big5.mov")); try? small5.write(to: alias.appendingPathComponent("QDown/notes.txt"))
            let dlTo = base.appendingPathComponent("QDownLocal", isDirectory: true)
            try? fm.createDirectory(at: dlTo, withIntermediateDirectories: true)
            engine.addJob(sourceFs: "fakegd:QDown", sourceLabel: "QDown", destFs: dlTo.path, destLabel: "QDownLocal", direction: .download, isSingleFile: false)
            if let dj = engine.jobs.last(where: { $0.sourceFs == "fakegd:QDown" }) {
                _ = await waitJob(dj.id, [.completed, .failed], 90)
                let dk = engine.jobs.first { $0.bigFile == true && $0.direction == .download && $0.sourceFs.hasSuffix("QDown/Big5.mov") }
                if let dk { _ = await waitJob(dk.id, [.completed, .failed], 90) }
                check(dk?.sourceFs == "fakegd:QDown/Big5.mov", "queue download: the big file is its own task (\(dk?.sourceFs ?? "-"))")
                check((try? Data(contentsOf: dlTo.appendingPathComponent("Big5.mov"))).map(hex) == hex(big5) && (try? Data(contentsOf: dlTo.appendingPathComponent("notes.txt"))).map(hex) == hex(small5),
                      "queue download: both files arrived, identical")
            }

            // b. Network outage mid-file: waits (no retry used), continues after "wake" from where it stopped
            fake.latency = 0.03
            let big2 = blob(30 << 20, 11); let b2URL = base.appendingPathComponent("Outage.mov"); try? big2.write(to: b2URL)
            engine.addUploadJobs(sources: [b2URL], destRemote: "fakegd", destPath: "QOut", intoChosenFolder: true)
            guard let oj = engine.jobs.last(where: { $0.sourceFs == b2URL.path }) else { check(false, "outage: task added"); finishRun("") }
            for _ in 0..<300 { await sleep(0.05); if (engine.jobs.first { $0.id == oj.id }?.bytes ?? 0) > 6 << 20 { break } }
            let port = fake.port
            fake.stop()
            let w = await waitJob(oj.id, [.waitingRetry, .failed], 60)
            check(w?.status == .waitingRetry && w?.errorKind == .offline && w?.autoRetries == nil, "outage: waiting for the network, no retry used")
            check(w?.error?.contains(word("断开", "Network dropped at")) == true, "outage: says where it stopped (\(w?.error?.components(separatedBy: "\n").first ?? "-"))")
            await sleep(2)
            try? fake.start(port: port)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)   // a wake probes at once
            let ow = await waitJob(oj.id, [.completed, .failed], 90)
            check(ow?.status == .completed && fake.sha256(name: "Outage.mov") == [hex(big2)], "outage: continued and finished, identical")
            check((ow?.resume?.interruptions ?? 0) >= 1 && (ow?.resume?.bytesSaved ?? 0) > 4 << 20, "outage: resumed from the byte offset (\(ow?.resume?.notes.last ?? "-"))")
            check((ow?.resume?.resent ?? Int64.max) < Int64(BigFiles.chunkBytes) * 2, "outage: less than a chunk or two sent again (\(Format.bytes(ow?.resume?.resent ?? -1)))")

            // c. Pause and resume
            let big3 = blob(20 << 20, 12); let b3URL = base.appendingPathComponent("Pause.mov"); try? big3.write(to: b3URL)
            engine.addUploadJobs(sources: [b3URL], destRemote: "fakegd", destPath: "QPause", intoChosenFolder: true)
            if let pjb = engine.jobs.last(where: { $0.sourceFs == b3URL.path }) {
                for _ in 0..<300 { await sleep(0.05); if (engine.jobs.first { $0.id == pjb.id }?.bytes ?? 0) > 4 << 20 { break } }
                engine.pause(pjb.id)
                await sleep(1)
                engine.resume(pjb.id)
                let pr = await waitJob(pjb.id, [.completed, .failed], 90)
                check(pr?.status == .completed && fake.sha256(name: "Pause.mov") == [hex(big3)] && (pr?.resume?.bytesSaved ?? 0) > 2 << 20, "pause / resume: continued from where it stopped")
            }
            fake.latency = 0

            // d. A card (disk image, mounted hidden in this test's folder) detached mid-file, back at another path
            let dmg = base.appendingPathComponent("card.dmg").path
            let mnt1 = base.appendingPathComponent("m1/CFTEST_RESUME").path, mnt2 = base.appendingPathComponent("m2/CFTEST_RESUME").path
            try? fm.createDirectory(atPath: mnt1, withIntermediateDirectories: true); try? fm.createDirectory(atPath: mnt2, withIntermediateDirectories: true)
            let made = shell("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "HFS+", "-volname", "CFTEST_RESUME", "-layout", "NONE", "-quiet", dmg])
            if made == 0, shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mnt1, dmg]) == 0 {
                mounted.append(mnt1)
                let big4 = blob(40 << 20, 13)
                let cardFile = mnt1 + "/A002C001.MOV"
                try? big4.write(to: URL(fileURLWithPath: cardFile))
                let rv = try? URL(fileURLWithPath: mnt1).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeTotalCapacityKey])
                var cj = TransferJob(sourceFs: cardFile, sourceLabel: "A002C001.MOV", destFs: "fakegd:QCard", destLabel: "QCard", direction: .upload,
                                     presetName: engine.selectedPresetName, settings: engine.settings)
                cj.isSingleFile = true; cj.volumeName = "CFTEST_RESUME"; cj.volumeUUID = rv?.volumeUUIDString
                cj.volumeTotal = Int64(rv?.volumeTotalCapacity ?? 0); cj.volumeRoot = mnt1
                engine.jobs.append(cj)
                fake.latency = 0.08
                for _ in 0..<300 { await sleep(0.05); if (engine.jobs.first { $0.id == cj.id }?.bytes ?? 0) > 5 << 20 { break } }
                let at = engine.jobs.first { $0.id == cj.id }?.bytes ?? 0
                check(at > 4 << 20, "card: uploading from the card (\(Format.bytes(at)) before it was pulled)")
                _ = shell("/usr/bin/hdiutil", ["detach", "-force", mnt1]); mounted.removeAll { $0 == mnt1 }
                let wc = await waitJob(cj.id, [.waitingForCard, .failed], 60)
                check(wc?.status == .waitingForCard, "card pulled mid-file: waits for that card (\(wc?.status.rawValue ?? "-") \(wc?.error ?? ""))")
                if shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-mountpoint", mnt2, dmg]) == 0 { mounted.append(mnt2) }
                let cw = await waitJob(cj.id, [.completed, .failed], 120)
                fake.latency = 0
                check(cw?.status == .completed && fake.sha256(name: "A002C001.MOV") == [hex(big4)], "card back at another path: finished, identical")
                let std = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.path }
                check(cw.map { std($0.sourceFs).hasPrefix(std(mnt2)) } == true, "card: the task followed the card to its new mount point")
                check((cw?.resume?.bytesSaved ?? 0) >= at - Int64(BigFiles.chunkBytes), "card: continued from the byte offset (\(cw?.resume?.notes.last ?? "-"))")
                for m in mounted { _ = shell("/usr/bin/hdiutil", ["detach", "-force", m]) }
                mounted.removeAll()
            } else {
                check(false, "card: disk image could not be created / attached")
            }
            try? fm.removeItem(atPath: dmg)

            fake.stop()
            finishRun("chunk=\(BigFiles.chunkBytes / 1024)KiB kills=\(kills)")
        }
    }

    @discardableResult
    static func shell(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
