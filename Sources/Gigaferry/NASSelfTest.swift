import AppKit
import CryptoKit

// Self-test: GIGAFERRY_SELFTEST_NAS=1 + GIGAFERRY_NAS_BIN=<built gigaferry-nas server binary>, test data dir and a
// temporary RCLONE_CONFIG with a local alias remote (GIGAFERRY_SELFTEST_NAS_REMOTE, default "fakedrive") only.
// Starts the real NAS server on 127.0.0.1 with a temp config folder and a temp root, then checks: pairing (bad code
// refused, good code → token in a 0600 file, never logged), token auth, handing over the fake remote, NAS folders
// (roots, listing, New Folder), the download plan, download jobs from the fake remote into the NAS root until done
// (files arrive), pause / resume / cancel / retry / remove, the Transfers section, the Download to NAS sheet, and
// Disconnect. GIGAFERRY_SNAPSHOT_NAS=<dir> also writes PNGs of the Settings card, the Transfers section and the sheet.
// Prints NAS_OK … or NAS_FAIL …, then quits.
@MainActor
enum NASSelfTest {
    static func run(engine: QueueEngine, root: RootSplitVC) {
        Task { @MainActor in await Runner(engine: engine, root: root).go() }
    }

    @MainActor
    final class Runner {
        let engine: QueueEngine
        let root: RootSplitVC
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        var fails: [String] = []
        var server: Process?
        var cfgDir: URL!
        var notes: [String] = []
        var serverEnv: [String: String] = [:]
        var serverBin = ""
        var serverLog: URL?

        /// Start (or restart) the NAS server with the same folders and port; nil if it doesn't answer /api/health
        func startServer(_ baseURL: URL) async -> NASHealth? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: serverBin)
            p.environment = serverEnv
            if let u = serverLog, let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); p.standardOutput = h; p.standardError = h }
            do { try p.run() } catch { out("server didn't start: \(error.localizedDescription)"); return nil }
            server = p
            let open = NASClient(base: baseURL, token: nil)
            for _ in 0..<80 {
                if let h = try? await open.health() { return h }
                if !p.isRunning { return nil }
                await sleep(0.25)
            }
            return nil
        }

        init(engine: QueueEngine, root: RootSplitVC) { self.engine = engine; self.root = root }

        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        func check(_ ok: Bool, _ what: String) {
            if ok { out("NAS_CHECK ok  " + what) } else { fails.append(what); out("NAS_CHECK FAIL " + what) }
        }
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        func finish() -> Never {
            stopServer()
            NASPairing.delete()
            if fails.isEmpty { out("NAS_OK " + notes.joined(separator: " ")) }
            else { out("NAS_FAIL " + fails.joined(separator: " | ")) }
            engine.shutdown()
            exit(fails.isEmpty ? 0 : 1)
        }

        func go() async {
            guard isTestDataDir, let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") else {
                fails.append("unsafe environment: needs GIGAFERRY_DATA_DIR and a temporary RCLONE_CONFIG"); finish()
            }
            guard let bin = env["GIGAFERRY_NAS_BIN"], fm.isExecutableFile(atPath: bin) else {
                fails.append("GIGAFERRY_NAS_BIN must point at the built gigaferry-nas binary"); finish()
            }
            NASRoutes.shared.resolver = { _ in [] }      // nothing is looked up on the real network
            for _ in 0..<120 where !engine.ready { await sleep(0.25) }
            guard engine.ready, let rclone = engine.rclonePath, let rc = engine.client else { fails.append("engine not ready"); finish() }
            let fake = env["GIGAFERRY_SELFTEST_NAS_REMOTE"] ?? "fakedrive"
            for _ in 0..<80 where engine.remote(named: fake) == nil { await sleep(0.25) }   // remotes load just after "ready"
            guard engine.remote(named: fake)?.type == "alias",
                  let fcfg = try? await rc.call("config/get", ["name": fake]), let target = fcfg["remote"] as? String, target.hasPrefix("/") else {
                fails.append("\(fake) must be an alias to a local folder in the temporary rclone config"); finish()
            }

            // Fake cloud content (inside the alias's folder) and the NAS's folders
            let drive = URL(fileURLWithPath: target).resolvingSymlinksInPath()
            let base = AppPaths.supportDir.appendingPathComponent("nas-selftest", isDirectory: true).resolvingSymlinksInPath()
            try? fm.removeItem(at: base)
            cfgDir = base.appendingPathComponent("config", isDirectory: true)
            let tank = base.appendingPathComponent("roots/Tank", isDirectory: true)
            for d in [cfgDir!, tank, drive.appendingPathComponent("NASTest/Sub"), drive.appendingPathComponent("Loose"), drive.appendingPathComponent("Big")] {
                try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            }
            func blob(_ n: Int, _ seed: UInt8) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31) ^ seed }) }
            let files: [(String, Data)] = [("NASTest/clip1.mov", blob(1_200_000, 1)), ("NASTest/Sub/clip2.mov", blob(300_000, 2)),
                                           ("NASTest/.DS_Store", blob(10, 3)), ("Loose/one.txt", blob(4_000, 4)),
                                           ("Loose/two.txt", blob(5_000, 5)), ("Loose/three.txt", blob(6_000, 6)),
                                           ("Big/big.bin", blob(24_000_000, 7))]
            for (p, d) in files { try? d.write(to: drive.appendingPathComponent(p)) }

            // The NAS's own fake cloud: the same local folder as an alias in its config (only Drive can be imported)
            let nasConf = "[\(fake)]\ntype = alias\nremote = \(drive.path)\n"
            fm.createFile(atPath: cfgDir.appendingPathComponent("rclone.conf").path, contents: Data(nasConf.utf8), attributes: [.posixPermissions: 0o600])
            // A fake Google account on the Mac (fake token, never used online) to hand over
            let fakeTok = "{\"access_token\":\"selftest-access\",\"token_type\":\"Bearer\",\"refresh_token\":\"selftest-refresh-\(UUID().uuidString)\",\"expiry\":\"2030-01-01T00:00:00Z\"}"
            _ = try? await rc.call("config/create", ["name": "fakegoogle", "type": "drive",
                                                     "parameters": ["scope": "drive", "token": fakeTok, "config_refresh_token": "false"],
                                                     "opt": ["nonInteractive": true, "noObscure": true]])
            await engine.refreshRemotes()
            check(engine.remote(named: "fakegoogle")?.isDrive == true, "fake Google account on the Mac")

            // Start the real server
            let port = Int.random(in: 52100...56900)
            serverEnv = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIGAFERRY_") }
            serverEnv["PORT"] = "\(port)"
            serverEnv["GIGAFERRY_CONFIG"] = cfgDir.path
            serverEnv["GIGAFERRY_ROOTS"] = base.appendingPathComponent("roots").path
            serverEnv["GIGAFERRY_RCLONE"] = rclone
            serverEnv["RCLONE_CONFIG"] = cfgDir.appendingPathComponent("rclone.conf").path
            serverEnv["GIGAFERRY_HOST"] = "127.0.0.1"
            serverEnv["GIGAFERRY_HOSTNAME"] = "selftest-nas"
            serverBin = bin
            let logURL = base.appendingPathComponent("server.log")
            serverLog = logURL
            fm.createFile(atPath: logURL.path, contents: nil)
            let address = "127.0.0.1:\(port)"
            let baseURL = NASAddress.normalize("http://" + address)!
            guard let health = await startServer(baseURL) else {
                let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                fails.append("server not healthy: " + String(log.suffix(600))); finish()
            }
            out("NAS server \(health.version) rclone \(health.rclone) setupNeeded=\(health.setupNeeded)")

            // The NAS page's part: admin password, then a pairing code (cookie session + X-Gigaferry header)
            let admin = AdminSession(base: baseURL)
            if health.setupNeeded {
                check(await admin.post("setup", ["password": "selftest-pass-1234"]) != nil, "admin setup")
            } else {
                check(await admin.post("login", ["password": "selftest-pass-1234"]) != nil, "admin login")
            }
            guard let codeObj = await admin.post("pair/code", [:]), let code = codeObj["code"] as? String else {
                fails.append("no pairing code from the NAS"); finish()
            }

            // Pairing: address normalisation, code check, a wrong code refused
            check(NASAddress.normalize("192.168.1.20")?.absoluteString == "http://192.168.1.20:8686", "address default port")
            check(NASAddress.normalize(" http://nas.local:9000/api/ ")?.absoluteString == "http://nas.local:9000", "address trims /api")
            check(NASAddress.normalize("https://nas.example.com")?.absoluteString == "https://nas.example.com", "https keeps its port")
            check(NASAddress.normalize("ftp://x") == nil && NASAddress.normalize("") == nil, "bad addresses refused")
            check(NASAddress.normalizeCode("abcd-2345") == "ABCD2345" && NASAddress.normalizeCode("ABCD1234") == nil, "code normalisation")
            check(NASAddress.isLocal(URL(string: "http://192.168.1.20:8686")!) && !NASAddress.isLocal(URL(string: "http://8.8.8.8")!), "local address check")
            let link = NASLink.shared
            NASPairing.delete(); link.testReset()
            let wrong = code == "ABCDEFGH" ? "HGFEDCBA" : "ABCDEFGH"
            do { try await link.pair(address: address, code: wrong); check(false, "wrong code refused") }
            catch { check(!link.isPaired, "wrong code refused (\(NASSettingsCard.pairFailure(error)))") }
            do { try await link.pair(address: address, code: code) } catch { check(false, "pair: \(error.localizedDescription)") }
            check(link.isPaired, "paired")
            let pf = NASPairing.fileURL
            let perms = ((try? fm.attributesOfItem(atPath: pf.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            check(perms == 0o600, "pairing file is 0600 (\(String(perms, radix: 8)))")
            guard let token = link.pairing?.token, !token.isEmpty else { fails.append("no token"); finish() }
            check(token.hasPrefix("gfd_") || token.count >= 20, "device token shape")
            check(NASPairing.load()?.token == token, "pairing file reloads")
            do { _ = try await link.pair(address: address, code: code); check(false, "code works only once") } catch { check(true, "code works only once") }
            check(link.isPaired, "still paired after reuse attempt")

            // Token auth
            let authed = NASClient(base: baseURL, token: token)
            do { let st = try await authed.status(); check(!st.version.isEmpty, "token auth: status \(st.hostname)") } catch { check(false, "token auth: \(error)") }
            do { _ = try await NASClient(base: baseURL, token: "gfd_not-a-real-token").status(); check(false, "bad token refused") }
            catch { check((error as? NASError) == .unauthorized, "bad token refused") }
            do { _ = try await NASClient(base: baseURL, token: nil).jobs(); check(false, "no token refused") }
            catch { check((error as? NASError) == .unauthorized, "no token refused") }

            // Hand over the fake Google account (config/get on the Mac's engine → POST /api/remotes/import)
            do {
                let r = try await link.sendAccount(remote: "fakegoogle")
                check(r.name == "fakegoogle" && r.type == "drive", "remote import returns \(r.name) (\(r.type))")
                let rs = try await authed.remotes()
                check(rs.contains { $0.name == "fakegoogle" }, "NAS lists the imported account")
                check(link.nasRemote(forMac: "fakegoogle,team_drive=0AAA") != nil, "a Shared drive spec maps to the NAS account")
            } catch { check(false, "remote import: \(error.localizedDescription)") }
            do { _ = try await link.sendAccount(remote: fake); check(false, "non-Drive remote refused") }
            catch { check((error as? NASError)?.code == "bad_type", "non-Drive remote refused") }
            await link.reloadRemotes()
            check(link.nasRemote(forMac: fake) != nil, "Mac maps \(fake) to the NAS's remote")
            check(link.endpoint(spec: "g,team_drive=0AB", path: "x", nasRemote: "g").drive == "0AB"
                  && link.endpoint(spec: "g,shared_with_me=true", path: "", nasRemote: "g").sharedWithMe == true, "Shared drive / Shared with me endpoints")

            // NAS folders
            var rootPath = tank.deletingLastPathComponent().path
            do {
                let roots = try await link.roots()
                out("NAS roots: \(roots)")
                check(!roots.isEmpty, "NAS roots")
                if let r = roots.first { rootPath = r }
                let l = try await link.listLocal(rootPath)
                check(l.entries.contains { $0.name == "Tank" && $0.isDir }, "browse local lists Tank")
                try await link.mkdir(rootPath + "/Tank/Incoming")
                check(fm.fileExists(atPath: tank.appendingPathComponent("Incoming").path), "New Folder made Tank/Incoming")
                do { try await link.mkdir("/etc/gigaferry-selftest"); check(false, "mkdir outside roots refused") }
                catch { check(!fm.fileExists(atPath: "/etc/gigaferry-selftest"), "mkdir outside roots refused") }
                do { _ = try await link.listLocal(rootPath + "/../.."); check(false, "browse outside roots refused") } catch { check(true, "browse outside roots refused") }
            } catch { check(false, "browse local: \(error.localizedDescription)") }
            let incoming = rootPath + "/Tank/Incoming"

            // Download plan (pure): one job per parent folder, selected names as files
            let plan = NASLink.downloadPlan(items: ["A/Shoot", "A/x.mov", "A/y.mov", "B/z.mov", "A/x.mov"], into: "/nas/T")
            check(plan == [.init(src: "A", dst: "/nas/T", files: ["Shoot", "x.mov", "y.mov"]), .init(src: "B", dst: "/nas/T", files: ["z.mov"])], "download plan")
            check(NASLink.downloadPlan(items: ["top.mov", "/Folder/"], into: "/nas/T") == [.init(src: "", dst: "/nas/T", files: ["top.mov", "Folder"])], "download plan at the root")

            // Download jobs: a folder (with a junk file) + two loose files of one folder
            var made: [NASJob] = []
            do {
                made = try await link.download(spec: fake, items: [("NASTest", true), ("Loose/one.txt", false), ("Loose/two.txt", false)], into: incoming)
                check(made.count == 2, "two jobs created")
                check(made.allSatisfy { $0.kind == "download" }, "jobs are downloads")
                check(link.lastFolder == incoming, "last NAS folder remembered")
            } catch { check(false, "create jobs: \(error.localizedDescription)") }
            let ids = Set(made.map(\.id))
            var final: [NASJob] = []
            for _ in 0..<240 {
                await sleep(0.5)
                guard let js = try? await authed.jobs() else { continue }
                final = js.filter { ids.contains($0.id) }
                if final.count == ids.count, final.allSatisfy({ $0.state.isFinished }) { break }
            }
            out("NAS jobs: " + final.map { "\($0.id)=\($0.stateRaw) \($0.progress.bytes)B \($0.error?.message ?? "")" }.joined(separator: "; "))
            check(!final.isEmpty && final.allSatisfy { $0.state == .done }, "jobs finished")
            let inc = tank.appendingPathComponent("Incoming")
            func size(_ rel: String) -> Int { ((try? fm.attributesOfItem(atPath: inc.appendingPathComponent(rel).path))?[.size] as? NSNumber)?.intValue ?? -1 }
            check(size("NASTest/clip1.mov") == 1_200_000 && size("NASTest/Sub/clip2.mov") == 300_000, "folder arrived (NASTest/…)")
            check(size("one.txt") == 4_000 && size("two.txt") == 5_000, "loose files arrived")
            check(size("three.txt") == -1, "unselected file not downloaded")
            check(size("NASTest/.DS_Store") == -1, "junk filtered")
            // The poller picks the jobs up (fast while Transfers is visible)
            root.selectSection(.transfers)
            await sleep(0.3)
            link.refreshNow()
            for _ in 0..<40 where !ids.isSubset(of: Set(link.jobs.map(\.id))) { await sleep(0.25) }
            check(ids.isSubset(of: Set(link.jobs.map(\.id))), "poller sees the jobs")
            await sleep(0.6)
            if let section = NASSelfTest.find(NASQueueSection.self, in: root.view) {
                check(!section.isHidden && section.testRowCount == min(link.jobs.count, 40), "Transfers shows \(section.testRowCount) NAS rows")
            } else { check(false, "Transfers has a NAS section") }

            // Actions on a slow job (1 MB/s cap): pause → resume → cancel → retry → cancel → remove
            do {
                let slow = try await authed.createJob(kind: "download", src: link.endpoint(spec: fake, path: "Big", nasRemote: fake),
                                                      dst: .local(incoming + "/Big"), options: ["bwlimitMBps": 1])
                func state(_ want: Set<String>, _ secs: Double = 20) async -> String {
                    var s = ""
                    for _ in 0..<Int(secs * 4) {
                        if let j = try? await authed.jobs().first(where: { $0.id == slow.id }) { s = j.stateRaw; if want.contains(s) { break } }
                        await sleep(0.25)
                    }
                    return s
                }
                check(await state(["running"]) == "running", "slow job running")
                link.perform(.pause, slow.id)
                check(await state(["paused"]) == "paused", "pause")
                link.perform(.resume, slow.id)
                let r = await state(["running", "queued"])
                check(r == "running" || r == "queued", "resume (\(r))")
                link.perform(.cancel, slow.id)
                check(await state(["canceled"]) == "canceled", "cancel")
                link.perform(.retry, slow.id)
                let rr = await state(["running", "queued"])
                check(rr == "running" || rr == "queued", "retry (\(rr))")
                link.perform(.cancel, slow.id)
                check(await state(["canceled"]) == "canceled", "cancel again")
                link.remove(slow.id)
                var gone = false
                for _ in 0..<40 {
                    await sleep(0.25)
                    if let js = try? await authed.jobs(), !js.contains(where: { $0.id == slow.id }) { gone = true; break }
                }
                check(gone, "remove")
            } catch { check(false, "slow job: \(error.localizedDescription)") }

            // Download to NAS sheet: roots load, no account prompt (sent above), last folder preselected
            let sheetItems = [RemoteEntry(name: "NASTest", path: "NASTest", size: -1, isDir: true, modTime: nil),
                              RemoteEntry(name: "one.txt", path: "Loose/one.txt", size: 4_000, isDir: false, modTime: nil)]
            let sheet = NASDownloadSheet(engine: engine, spec: fake, items: sheetItems, completion: { _ in })
            root.presentAsSheet(sheet)
            for _ in 0..<40 where sheet.testRootCount == 0 || sheet.testSelectedPath == nil { await sleep(0.25) }
            await sleep(0.8)
            check(sheet.testRootCount >= 1, "sheet lists NAS roots")
            check(sheet.testTopNames == ["selftest-nas"], "single root shows as the NAS's name (\(sheet.testTopNames))")
            check(sheet.testPathLine == incoming + "/", "path line is the NAS path (\(sheet.testPathLine))")
            check(!sheet.testAccountPromptShown, "sheet: account already on the NAS")
            check(sheet.testSelectedPath == incoming, "sheet opens at the last folder (\(sheet.testSelectedPath ?? "-"))")
            if let dir = env["GIGAFERRY_SNAPSHOT_NAS"] { await snapshot(window: sheet.view.window, to: dir, name: "nas-sheet") }
            root.dismiss(sheet)
            await sleep(0.4)

            // Snapshots of the paired Settings card and the Transfers section (with a slow download running)
            if let dir = env["GIGAFERRY_SNAPSHOT_NAS"] {
                let slow = try? await authed.createJob(kind: "download", src: link.endpoint(spec: fake, path: "Big", nasRemote: fake),
                                                       dst: .local(incoming + "/Big2"), options: ["bwlimitMBps": 2])
                root.selectSection(.transfers)
                for _ in 0..<40 where link.runningJob == nil || (link.runningJob?.progress.bytes ?? 0) < 3_000_000 { await sleep(0.25) }
                await sleep(2.5)
                if let s = NASSelfTest.find(NASQueueSection.self, in: root.view) { await render(s, to: dir, name: "nas-transfers-section") }
                await snapshot(window: root.view.window, to: dir, name: "nas-transfers-window")
                root.selectSection(.settings)
                await sleep(1.2)
                if let c = NASSelfTest.find(NASSettingsCard.self, in: root.view) {
                    c.scrollToVisible(c.bounds)
                    await sleep(0.4)
                    await render(c, to: dir, name: "nas-settings-card")
                }
                if let slow { _ = try? await authed.jobAction(slow.id, "cancel"); await sleep(0.5); try? await authed.deleteJob(slow.id) }
            }

            // Browse → right-click → Download to NAS… → the sheet → Download here (end to end)
            do {
                try await link.mkdir(rootPath + "/Tank/ViaSheet")
                link.lastFolder = rootPath + "/Tank/ViaSheet"
                root.selectSection(.browse)
                await sleep(0.6)
                if let b = root.currentVC as? BrowseVC {
                    b.reveal(remote: fake, path: "Loose", select: nil)
                    for _ in 0..<60 where !(b.testLoaded && b.testLocation?.path == "Loose") { await sleep(0.25) }
                    b.testSelect(paths: ["Loose/three.txt"])
                    let titles = b.testMenuTitles
                    check(titles.contains(L("下载到 NAS…", "Download to NAS…")), "Browse menu has Download to NAS…")
                    check(b.testBackgroundMenuTitles.contains(L("把这个文件夹下载到 NAS…", "Download This Folder to NAS…")), "Browse background menu has Download This Folder to NAS…")
                    b.testDownloadToNAS()
                    var sh: NASDownloadSheet?
                    for _ in 0..<40 { sh = b.testNASSheet; if let s = sh, s.testSelectedPath != nil, s.testDownloadEnabled { break }; await sleep(0.25) }
                    check(sh?.testSelectedPath == rootPath + "/Tank/ViaSheet", "sheet preselects the last folder")
                    check(sh?.testDownloadEnabled == true, "Download here enabled")
                    sh?.testDownload()
                    var arrived = false
                    for _ in 0..<80 {
                        await sleep(0.5)
                        if fm.fileExists(atPath: tank.appendingPathComponent("ViaSheet/three.txt").path) { arrived = true; break }
                    }
                    check(arrived, "file sent through the sheet arrived")
                    check(b.testNASSheet == nil, "sheet closed")
                    check(b.testBanner.contains("selftest-nas"), "Browse confirms (\(b.testBanner))")
                } else { check(false, "Browse page") }
            } catch { check(false, "sheet flow: \(error.localizedDescription)") }

            // Speed monitor: relay detection (fake volume URLs; nothing under /Volumes is read) and reporting to the NAS
            await monitorChecks(link: link, authed: authed, fake: fake, drive: drive, base: base)
            // File manager: the NAS as a Browse location, this Mac ↔ NAS transfers (resumable), NAS ↔ cloud drags
            await filesChecks(link: link, fake: fake, drive: drive, base: base)
            // Backup plans the NAS gives this Mac: a fake iCloud Drive folder → NAS folder + cloud folder
            await plansChecks(link: link, admin: admin, fake: fake, drive: drive, base: base)

            // NAS goes away: the Transfers section says so quietly and backs off; it comes back by itself
            root.selectSection(.transfers)
            await sleep(0.5)
            let section = NASSelfTest.find(NASQueueSection.self, in: root.view)
            stopServer()
            link.refreshNow()
            for _ in 0..<40 { if case .unreachable = link.reach { break }; await sleep(0.25) }
            if case .unreachable = link.reach { check(true, "unreachable noticed") } else { check(false, "unreachable noticed (\(link.reach))") }
            await sleep(0.5)
            check(!(section?.testQuietText ?? "").isEmpty, "quiet line: \(section?.testQuietText ?? "-")")
            check(link.isPaired, "still paired while the NAS is away")
            if await startServer(baseURL) == nil { check(false, "server restart") }
            link.refreshNow()
            for _ in 0..<60 where link.reach != .ok { await sleep(0.25); if link.reach != .ok { link.refreshNow() } }
            check(link.reach == .ok, "back after the NAS returns")
            await sleep(0.5)
            check((section?.testQuietText ?? "x").isEmpty, "quiet line gone")

            // Token never in the app's logs
            let logs = ["events.log", "rcd.log"].compactMap { try? String(contentsOf: AppPaths.supportDir.appendingPathComponent($0), encoding: .utf8) }.joined()
                + engine.log.map(\.message).joined(separator: "\n")
            check(!logs.contains(token), "token not in the app's logs")
            check(!logs.contains("selftest-refresh") && !logs.contains("selftest-access"), "Google token not in the app's logs")
            let serverText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            check(!serverText.contains("selftest-refresh") && !serverText.contains(token), "tokens not in the NAS server's log")

            // Disconnect: forgets the token and removes this Mac from the NAS's Paired Macs
            root.selectSection(.settings)
            await sleep(0.8)
            check(link.pairing?.deviceID != nil, "claim returned the device id")
            link.disconnect()
            check(!fm.fileExists(atPath: pf.path) && !link.isPaired, "disconnect forgets the token")
            var revoked = false
            for _ in 0..<20 {
                await sleep(0.25)
                do { _ = try await authed.status() } catch { if (error as? NASError) == .unauthorized { revoked = true; break } }
            }
            check(revoked, "disconnect revoked the token on the NAS")

            // Removed on the NAS while paired: pair again, the NAS page removes this Mac → "pair again"
            if let c2 = await admin.post("pair/code", [:])?["code"] as? String {
                do { try await link.pair(address: address, code: c2) } catch { check(false, "re-pair: \(error.localizedDescription)") }
                if let id = link.pairing?.deviceID {
                    check(await admin.send("DELETE", "pair/devices/\(id)"), "NAS page removes the Mac")
                    link.refreshNow()
                    for _ in 0..<40 where link.reach != .unauthorized { await sleep(0.25) }
                    check(link.reach == .unauthorized, "Mac notices it was removed")
                    root.selectSection(.transfers)
                    await sleep(0.6)
                    let q = NASSelfTest.find(NASQueueSection.self, in: root.view)?.testQuietText ?? ""
                    check(q == L("NAS 不再接受这台 Mac，请在设置里重新配对", "The NAS no longer accepts this Mac — pair again in Settings"), "Transfers says pair again")
                    link.disconnect()
                }
            } else { check(false, "second pairing code") }
            root.selectSection(.settings)
            await sleep(0.6)
            if let c = NASSelfTest.find(NASSettingsCard.self, in: root.view) { check(!c.testIsPairedLayout, "Settings card back to the pairing form") }
            if let dir = env["GIGAFERRY_SNAPSHOT_NAS"], let c = NASSelfTest.find(NASSettingsCard.self, in: root.view) {
                c.testFill(address: "http://192.168.1.20:8686", code: "")
                await render(c, to: dir, name: "nas-settings-card-unpaired")
            }
            notes = ["jobs=\(final.count)", "files=4", "server=\(health.version)"]
            finish()
        }

        func filesChecks(link: NASLink, fake: String, drive: URL, base: URL) async {
            let roots = base.appendingPathComponent("roots", isDirectory: true)
            let tank = roots.appendingPathComponent("Tank", isDirectory: true)
            func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
            func sha(_ u: URL) -> String { (try? Data(contentsOf: u)).map(hex) ?? "missing" }
            func blob(_ n: Int, _ seed: UInt8) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: ($0 &* 131) >> 3) ^ seed }) }
            // Pure parts
            check(CRC32C.checksum(Data("123456789".utf8)) == 0xE3069283, "CRC-32C check value")
            check(CRC32C.checksum(Data()) == 0, "CRC-32C of nothing")
            check(NASPaths.absolute("Tank/A", roots: ["/nas"]) == "/nas/Tank/A" && NASPaths.absolute("", roots: ["/nas"]) == "/nas", "NAS path, one root")
            check(NASPaths.absolute("HDD/x", roots: ["/a/HDD", "/b/SSD"]) == "/a/HDD/x" && NASPaths.absolute("Nope/x", roots: ["/a/HDD", "/b/SSD"]) == nil,
                  "NAS path, several roots")
            check(NASPaths.relative("/a/SSD/y/z", roots: ["/a/HDD", "/a/SSD"]) == "SSD/y/z" && NASPaths.relative("/nas/q", roots: ["/nas"]) == "q", "NAS relative path")
            check(NASTransfers.partPath("/x/y/clip.mov") == "/x/y/.clip.mov.gfpart", "part file name")
            check(NASTransfers.keepBothName(base.appendingPathComponent("config").path).hasSuffix("config 2"), "keep-both name")

            // Browse: the NAS lists, makes folders, renames, moves, trashes through the engine (spec "@nas")
            let top = await engine.listPath(remote: NASPaths.spec, path: "")
            check(top?.contains { $0.name == "Tank" && $0.isDir } == true, "Browse lists the NAS (\(top?.map(\.name) ?? []))")
            check(await engine.makeFolder(remote: NASPaths.spec, path: "Tank/Files"), "New folder on the NAS")
            check(fm.fileExists(atPath: tank.appendingPathComponent("Files").path), "folder is on the NAS")
            try? Data("hello".utf8).write(to: tank.appendingPathComponent("Files/note.txt"))
            let note = RemoteEntry(name: "note.txt", path: "Tank/Files/note.txt", size: 5, isDir: false, modTime: nil)
            check(await engine.renameEntry(spec: NASPaths.spec, note, to: "note2.txt"), "rename on the NAS")
            check(fm.fileExists(atPath: tank.appendingPathComponent("Files/note2.txt").path), "renamed on disk")
            _ = await engine.makeFolder(remote: NASPaths.spec, path: "Tank/Files/Inner")
            let n2 = RemoteEntry(name: "note2.txt", path: "Tank/Files/note2.txt", size: 5, isDir: false, modTime: nil)
            check(await engine.moveEntries(fromSpec: NASPaths.spec, [n2], toSpec: NASPaths.spec, toDir: "Tank/Files/Inner") == 0, "move inside the NAS")
            check(fm.fileExists(atPath: tank.appendingPathComponent("Files/Inner/note2.txt").path), "moved on disk")
            let n3 = RemoteEntry(name: "note2.txt", path: "Tank/Files/Inner/note2.txt", size: 5, isDir: false, modTime: nil)
            check(await engine.deleteEntry(remote: NASPaths.spec, entry: n3), "delete on the NAS")
            let trash = roots.appendingPathComponent("_Gigaferry-trash")
            let trashed = (fm.enumerator(atPath: trash.path)?.allObjects as? [String] ?? []).contains { $0.hasSuffix("note2.txt") }
            check(!fm.fileExists(atPath: tank.appendingPathComponent("Files/Inner/note2.txt").path) && trashed, "deleted = moved to _Gigaferry-trash")

            // This Mac → NAS (chunked upload API): a folder with a 20 MB file (3 chunks), small files, junk skipped
            let t = NASTransfers.shared
            let src = base.appendingPathComponent("mac-src/Shoot", isDirectory: true)
            try? fm.createDirectory(at: src.appendingPathComponent("Day 1"), withIntermediateDirectories: true)
            let big = blob(20_000_000, 9), small = blob(3_000, 4)
            try? big.write(to: src.appendingPathComponent("Day 1/A001.mov"))
            try? small.write(to: src.appendingPathComponent("notes.txt"))
            try? Data([1]).write(to: src.appendingPathComponent(".DS_Store"))
            let filesDir = tank.appendingPathComponent("Files").path
            func waitState(_ id: String, _ want: Set<NASTransfers.State>, _ secs: Double = 40) async -> NASTransfers.State? {
                for _ in 0..<Int(secs * 4) {
                    if let it = t.testItems.first(where: { $0.id == id }), want.contains(it.state) { return it.state }
                    await sleep(0.25)
                }
                return t.testItems.first { $0.id == id }?.state
            }
            let pid = t.push([src], toDir: filesDir)
            let ps = await waitState(pid, [.done, .failed])
            check(ps == .done, "push finished (\(String(describing: ps)) \(t.testItems.first { $0.id == pid }?.error ?? ""))")
            check(sha(tank.appendingPathComponent("Files/Shoot/Day 1/A001.mov")) == hex(big), "pushed big file identical")
            check(sha(tank.appendingPathComponent("Files/Shoot/notes.txt")) == hex(small), "pushed small file identical")
            check(!fm.fileExists(atPath: tank.appendingPathComponent("Files/Shoot/.DS_Store").path), "junk not pushed")
            check(t.asJobs.contains { $0.id == pid && $0.state == .done }, "push is a Transfers row")
            check(t.liveLinks.isEmpty, "no live link once done")

            // Resume: stop after 1 of 4 chunks (as if the app quit), continue → only missing chunks are sent
            let big2 = blob(30_000_000, 11)
            let src2 = base.appendingPathComponent("mac-src/Resume.mov")
            try? big2.write(to: src2)
            t.testStopAfterChunks = 1
            let rid = t.push([src2], toDir: filesDir)
            for _ in 0..<80 { await sleep(0.25); if t.testItems.first(where: { $0.id == rid })?.files.first?.uploadID != nil, t.testStopAfterChunks == nil { break } }
            await sleep(0.5)
            let mid = t.testItems.first { $0.id == rid }
            check(mid?.state != .done && mid?.files.first?.uploadID != nil, "push stopped mid-file (\(String(describing: mid?.state)))")
            t.retry(rid)
            let rs = await waitState(rid, [.done, .failed])
            check(rs == .done, "resumed push finished")
            check(["继续", "Continued from"].contains { (t.note(rid) ?? "").contains($0) },      // how many chunks got there first depends on timing
                  "says it continued (\(t.note(rid) ?? "-"))")
            check(sha(tank.appendingPathComponent("Files/Resume.mov")) == hex(big2), "resumed file identical")
            let parts = (fm.enumerator(atPath: tank.path)?.allObjects as? [String] ?? []).filter { $0.contains(".gfpart") }
            check(parts.isEmpty, "no part files left on the NAS (\(parts))")

            // NAS → this Mac (Range): a folder and a file; then a resume from a half-written part file
            let dl = base.appendingPathComponent("mac-dl", isDirectory: true)
            try? fm.createDirectory(at: dl, withIntermediateDirectories: true)
            let gid = t.pull([(tank.appendingPathComponent("Files/Shoot").path, true, -1), (tank.appendingPathComponent("Files/Resume.mov").path, false, Int64(big2.count))], into: dl)
            let gs = await waitState(gid, [.done, .failed])
            check(gs == .done, "pull finished (\(t.testItems.first { $0.id == gid }?.error ?? ""))")
            check(sha(dl.appendingPathComponent("Shoot/Day 1/A001.mov")) == hex(big) && sha(dl.appendingPathComponent("Resume.mov")) == hex(big2), "pulled files identical")
            let dl2 = base.appendingPathComponent("mac-dl2", isDirectory: true)
            try? fm.createDirectory(at: dl2, withIntermediateDirectories: true)
            try? big2.prefix(12_345_678).write(to: URL(fileURLWithPath: NASTransfers.partPath(dl2.appendingPathComponent("Resume.mov").path)))
            let hid = t.pull([(tank.appendingPathComponent("Files/Resume.mov").path, false, Int64(big2.count))], into: dl2)
            let hs = await waitState(hid, [.done, .failed])
            check(hs == .done && sha(dl2.appendingPathComponent("Resume.mov")) == hex(big2), "pull resumed from a part file, identical")
            check(!fm.fileExists(atPath: NASTransfers.partPath(dl2.appendingPathComponent("Resume.mov").path)), "part file renamed into place")
            // Never overwrite: pulling again keeps both
            let kid = t.pull([(tank.appendingPathComponent("Files/Shoot/notes.txt").path, false, Int64(small.count))], into: dl2)
            _ = await waitState(kid, [.done, .failed])
            try? small.write(to: dl2.appendingPathComponent("x.txt"))
            let kid2 = t.pull([(tank.appendingPathComponent("Files/Shoot/notes.txt").path, false, Int64(small.count))], into: dl2)
            _ = await waitState(kid2, [.done, .failed])
            check(fm.fileExists(atPath: dl2.appendingPathComponent("notes 2.txt").path), "second pull kept both")

            // Move (⌥) Finder → NAS: originals to this Mac's Trash only after they arrived — use a throwaway file
            let mv = base.appendingPathComponent("mac-src/move-me.txt")
            try? small.write(to: mv)
            let mid2 = t.push([mv], toDir: filesDir, move: true)
            _ = await waitState(mid2, [.done, .failed])
            check(fm.fileExists(atPath: tank.appendingPathComponent("Files/move-me.txt").path) && !fm.fileExists(atPath: mv.path), "move: arrived, original gone (Trash)")

            // NAS → cloud drag: the NAS uploads it itself (a NAS job)
            do {
                let jobs = try await link.upload(paths: [tank.appendingPathComponent("Files/Shoot/notes.txt").path], toSpec: fake, folder: "FromNAS")
                check(jobs.count == 1 && jobs[0].kind == "upload", "NAS → cloud drag becomes one NAS upload job")
                var ok = false
                for _ in 0..<80 { await sleep(0.5); if sha(drive.appendingPathComponent("FromNAS/notes.txt")) == hex(small) { ok = true; break } }
                check(ok, "NAS uploaded the file to the cloud")
            } catch { check(false, "NAS → cloud: \(error.localizedDescription)") }
            // The same from the menu: select on the NAS → Back Up to Google Drive
            if let b = root.currentVC as? BrowseVC ?? { root.selectSection(.browse); return root.currentVC as? BrowseVC }() {
                b.reveal(remote: NASPaths.spec, path: NASPaths.relative(tank.appendingPathComponent("Files/Shoot").path), select: nil)
                for _ in 0..<60 where !(b.testLoaded && b.testLocation?.path.hasSuffix("Files/Shoot") == true) { await sleep(0.25) }
                b.testSelect(paths: [NASPaths.relative(tank.appendingPathComponent("Files/Shoot/notes.txt").path)])
                check(b.canBackUpSelectionToDrive && b.testMenuTitles.contains { $0.hasPrefix(L("备份到 Google Drive", "Back Up to Google Drive")) }, "NAS menu has Back Up to Google Drive (\(b.testMenuTitles.first ?? "-"))")
                b.testBackUpToDrive(fake, folder: "FromMenu")
                for _ in 0..<80 where !fm.fileExists(atPath: drive.appendingPathComponent("FromMenu/notes.txt").path) { await sleep(0.25) }
                check(fm.fileExists(atPath: drive.appendingPathComponent("FromMenu/notes.txt").path), "Back Up to Google Drive: the NAS uploads the selection")
            } else { check(false, "NAS menu has Back Up to Google Drive") }
            // cloud → NAS drag with move: the NAS copies, verifies, then trashes the source
            do {
                try? small.write(to: drive.appendingPathComponent("Loose/movable.txt"))
                let jobs = try await link.download(spec: fake, items: [("Loose/movable.txt", false)], into: filesDir, move: true)
                check(jobs.count == 1, "cloud → NAS move is one NAS job")
                var ok = false
                for _ in 0..<80 {
                    await sleep(0.5)
                    if fm.fileExists(atPath: tank.appendingPathComponent("Files/movable.txt").path) && !fm.fileExists(atPath: drive.appendingPathComponent("Loose/movable.txt").path) { ok = true; break }
                }
                check(ok, "cloud → NAS move: arrived on the NAS, source trashed")
            } catch { check(false, "cloud → NAS move: \(error.localizedDescription)") }
            check(BrowseVC.nasMoveConsequence(fromNAS: true, toNAS: false).contains("_Gigaferry-trash"), "move confirmation names the NAS trash")
            check(BrowseVC.nasMoveConsequence(fromNAS: false, toNAS: true).lowercased().contains(Loc.current == .zh ? "回收站" : "trash"), "move confirmation names Drive's trash")

            // NAS unreachable mid-push: waits (doesn't fail), continues once the NAS is back
            let src3 = base.appendingPathComponent("mac-src/Outage.mov")
            let big3 = blob(26_000_000, 13)
            try? big3.write(to: src3)
            t.testStopAfterChunks = 1
            let oid = t.push([src3], toDir: filesDir)
            for _ in 0..<80 { await sleep(0.25); if t.testStopAfterChunks == nil { break } }
            stopServer()
            t.retry(oid)
            let ws = await waitState(oid, [.waiting, .failed, .done], 20)
            check(ws == .waiting, "NAS away → waiting, not failed (\(String(describing: ws)))")
            check(t.asJobs.first { $0.id == oid }?.error?.message.isEmpty == false, "waiting row says why")
            _ = await startServer(NASLink.shared.pairing!.url!)
            let os = await waitState(oid, [.done, .failed], 90)
            check(os == .done && sha(tank.appendingPathComponent("Files/Outage.mov")) == hex(big3), "continued after the NAS came back, identical")
            if let dir = env["GIGAFERRY_SELFTEST_NAS_SNAP"] {
                root.selectSection(.browse)
                await sleep(0.8)
                if let b = root.currentVC as? BrowseVC { b.testGoNAS("Tank/Files"); await sleep(1.5) }
                await snapshot(window: root.view.window, to: dir, name: "browse-nas")
                root.selectSection(.transfers)
                await sleep(1.2)
                await snapshot(window: root.view.window, to: dir, name: "transfers-nas-files")
            }
        }

        func plansChecks(link: NASLink, admin: AdminSession, fake: String, drive: URL, base: URL) async {
            guard let me = link.pairing?.deviceID else { check(false, "plans: device id"); return }
            let runner = MacPlanRunner.shared
            func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
            func sha(_ u: URL) -> String { (try? Data(contentsOf: u)).map(hex) ?? "missing" }
            // Pure parts
            let G: Int64 = 1_000_000_000
            check(MacPlanRunner.batches([1 * G, 2 * G, 3 * G], free: 20 * G) == [[0], [1], [2]], "iCloud batches stay ≤ 2 GB")
            check(MacPlanRunner.batches([5 * G], free: 12 * G) == nil, "no batch when it would leave < 10 GB free")
            check(MacPlanRunner.batches([100, 200, 300], free: 50 * G) == [[0, 1, 2]], "small files share a batch")
            let cal = Calendar.current, day = cal.startOfDay(for: Date())
            let w = DevicePlan.Window(from: "22:00", to: "06:00")
            check(MacPlanRunner.insideWindow(w, day.addingTimeInterval(23 * 3600)) && !MacPlanRunner.insideWindow(w, day.addingTimeInterval(12 * 3600)), "time window wraps midnight")
            let t6 = DevicePlan.Trigger(kind: "schedule", every: "hours", hours: 6, at: nil, weekday: nil, window: nil)
            check(MacPlanRunner.nextDue(t6, after: day) == day.addingTimeInterval(6 * 3600) && MacPlanRunner.nextDue(t6, after: nil) == .distantPast, "every 6 hours; a missed run happens once")

            // A fake iCloud Drive (this test's folder only): one local file, one only in iCloud, one iCloud can't deliver
            let icloud = base.appendingPathComponent("icloud-fake", isDirectory: true)
            let proj = icloud.appendingPathComponent("Projects", isDirectory: true)
            try? fm.createDirectory(at: proj.appendingPathComponent("Edit"), withIntermediateDirectories: true)
            let a = Data((0..<3000).map { UInt8($0 % 251) }), b = Data((0..<2_000_000).map { UInt8(($0 * 7) % 253) }), c = Data((0..<40_000).map { UInt8(($0 * 3) % 239) })
            let aU = proj.appendingPathComponent("a.txt"), bU = proj.appendingPathComponent("Edit/b.mov"), cU = proj.appendingPathComponent("c.mov")
            try? a.write(to: aU); try? Data().write(to: bU); try? Data().write(to: cU); try? Data([1]).write(to: proj.appendingPathComponent(".DS_Store"))
            let fu = FakeUbiquity()
            fu.cloudOnly = [bU.path, cU.path]; fu.store = [bU.path: b, cU.path: c]; fu.unavailable = [cU.path]
            runner.ubiquity = fu
            runner.testICloudRoot = icloud
            let roots = base.appendingPathComponent("roots", isDirectory: true)
            let nasDest = roots.appendingPathComponent("Tank/iCloud Projects")
            guard let plan = await admin.post("plans", ["name": "iCloud Projects", "source": ["type": "mac", "deviceId": me, "kind": "icloud", "path": "Projects"],
                                                          "dests": [["endpoint": ["type": "local", "path": nasDest.path]], ["endpoint": ["type": "remote", "remote": fake, "path": "iCloudCopy"]]],
                                                          "trigger": ["kind": "continuous"]]),
                  let pid = plan["id"] as? String else { check(false, "plans: the NAS made the plan"); return }
            func health() async -> [[String: Any]] { ((await admin.get("plans/" + pid))?["dests"] as? [[String: Any]])?.compactMap { $0["health"] as? [String: Any] } ?? [] }
            func settled(_ want: Int, _ secs: Double = 60) async -> [[String: Any]] {
                var h: [[String: Any]] = []
                for _ in 0..<Int(secs * 2) {
                    await sleep(0.5)
                    h = await health()
                    if runner.runCount >= want, !runner.isBusy, h.count == 2, h.allSatisfy({ ($0["state"] as? String) != "running" && ($0["state"] as? String) != "never" }) { break }
                }
                return h
            }
            runner.refreshNow()
            var h = await settled(1)
            check(runner.plans.contains { $0.id == pid }, "plans: this Mac fetched its plan")
            check(sha(nasDest.appendingPathComponent("a.txt")) == hex(a) && sha(nasDest.appendingPathComponent("Edit/b.mov")) == hex(b), "plans: local + iCloud-only files are on the NAS, identical")
            check(!fm.fileExists(atPath: nasDest.appendingPathComponent(".DS_Store").path), "plans: junk not copied")
            check(sha(drive.appendingPathComponent("iCloudCopy/Edit/b.mov")) == hex(b) && sha(drive.appendingPathComponent("iCloudCopy/a.txt")) == hex(a), "plans: and in the cloud folder")
            check(fu.downloaded.filter { $0 == bU.path }.count == 1 && fu.evicted.contains(bU.path) && !fu.evicted.contains(aU.path), "plans: the iCloud-only file was fetched, then given back (the local one wasn't touched)")
            check(!fm.fileExists(atPath: nasDest.appendingPathComponent("c.mov").path), "plans: the unavailable file was skipped")
            let err = (h.first?["error"] as? [String: Any])?["message"] as? String ?? ""
            check(h.allSatisfy { ($0["state"] as? String) == "failed" } && err.contains("c.mov"), "plans: report names the skipped file (\(err))")
            // iCloud can deliver it now; "Run now" on the NAS: only the missing file moves, b isn't downloaded again
            fu.unavailable = []
            _ = await admin.post("plans/\(pid)/run", [:])
            h = await settled(2)
            check(sha(nasDest.appendingPathComponent("c.mov")) == hex(c) && sha(drive.appendingPathComponent("iCloudCopy/c.mov")) == hex(c), "plans: Run now copied the rest (\(runner.lastNeeded))")
            check(h.allSatisfy { ($0["state"] as? String) == "ok" }, "plans: both destinations OK (\(h.map { $0["state"] as? String ?? "-" }))")
            check(fu.downloaded.filter { $0 == bU.path }.count == 1, "plans: files already backed up aren't downloaded again")
            // Continuous: a change on the Mac → a run a moment later (debounce from GIGAFERRY_PLAN_DEBOUNCE_S)
            let a2 = Data((0..<5000).map { UInt8(($0 * 11) % 251) })
            try? a2.write(to: aU)
            for _ in 0..<60 { await sleep(0.5); if sha(nasDest.appendingPathComponent("a.txt")) == hex(a2) { break } }
            check(sha(nasDest.appendingPathComponent("a.txt")) == hex(a2), "plans: a change on the Mac was backed up by itself")
            let n = runner.runCount
            await sleep(max(4, runner.debounce * 2 + 2))
            check(runner.runCount == n, "plans: the backup's own downloads and evictions don't start another run")
            check(fm.fileExists(atPath: roots.appendingPathComponent("_Gigaferry-replaced").path), "plans: the previous version is kept on the NAS")
            _ = await admin.send("DELETE", "plans/" + pid)

            // Mirror: what is deleted on the Mac goes to _Gigaferry-trash, on the NAS and in the cloud
            let trashOK = MacPlanRunner.trashPath("Edit/b.mov", dest: "/Copy/", day: "2026-12-22", taken: [], time: "101112") == "_Gigaferry-trash/2026-12-22/Copy/Edit/b.mov"
                && MacPlanRunner.trashPath("b.mov", dest: "", day: "D", taken: ["_Gigaferry-trash/D/b.mov"], time: "101112") == "_Gigaferry-trash/D/b (101112).mov"
            check(trashOK && MacPlanRunner.mirrored("Edit/b.mov") && !MacPlanRunner.mirrored("_Gigaferry-trash/x/b.mov") && !MacPlanRunner.mirrored("Edit/.DS_Store"), "mirror: trash paths, and what a mirror leaves alone")
            let mNAS = roots.appendingPathComponent("Tank/Mirror"), mCloud = drive.appendingPathComponent("MirrorCopy")
            guard let mp = await admin.post("plans", ["name": "Mirror", "policy": "mirror", "trashDays": 30, "source": ["type": "mac", "deviceId": me, "kind": "icloud", "path": "Projects"],
                                                        "dests": [["endpoint": ["type": "local", "path": mNAS.path]], ["endpoint": ["type": "remote", "remote": fake, "path": "MirrorCopy"]]],
                                                        "trigger": ["kind": "manual"]]), let mid = mp["id"] as? String else { check(false, "mirror: the NAS made the plan"); return }
            func mirrorRun() async -> [[String: Any]] {
                let before = runner.runCount
                _ = await admin.post("plans/\(mid)/run", [:]); runner.refreshNow()
                var hs: [[String: Any]] = []
                for _ in 0..<80 {
                    await sleep(0.5)
                    hs = ((await admin.get("plans/" + mid))?["dests"] as? [[String: Any]])?.compactMap { $0["health"] as? [String: Any] } ?? []
                    if runner.runCount > before, !runner.isBusy, hs.count == 2, hs.allSatisfy({ !["running", "never"].contains($0["state"] as? String ?? "running") }) { break }
                }
                return hs
            }
            func states(_ h: [[String: Any]]) -> [String] { h.map { $0["state"] as? String ?? "-" } }
            var mh = await mirrorRun()
            check(states(mh) == ["ok", "ok"] && sha(mCloud.appendingPathComponent("c.mov")) == hex(c) && sha(mNAS.appendingPathComponent("c.mov")) == hex(c), "mirror: the first run copies everything (\(states(mh)))")
            // A folder that can't be opened isn't a deleted folder
            try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: proj.appendingPathComponent("Edit").path)
            mh = await mirrorRun()
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: proj.appendingPathComponent("Edit").path)
            let why = (mh.last?["error"] as? [String: Any])?["code"] as? String ?? ""
            check(states(mh) == ["failed", "failed"] && why == "source_unreadable" && sha(mCloud.appendingPathComponent("Edit/b.mov")) == hex(b) && sha(mNAS.appendingPathComponent("Edit/b.mov")) == hex(b), "mirror: an unreadable folder removes nothing and is reported (\(why))")
            try? fm.removeItem(at: cU)
            mh = await mirrorRun()
            let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd"
            let kept = drive.appendingPathComponent("_Gigaferry-trash/\(df.string(from: Date()))/MirrorCopy/c.mov")
            check(states(mh) == ["ok", "ok"] && !fm.fileExists(atPath: mCloud.appendingPathComponent("c.mov").path) && !fm.fileExists(atPath: mNAS.appendingPathComponent("c.mov").path), "mirror: a file deleted on the Mac is gone from both copies (\(states(mh)))")
            check(sha(kept) == hex(c), "mirror: and waits in the cloud's _Gigaferry-trash")
            check(sha(mCloud.appendingPathComponent("Edit/b.mov")) == hex(b) && sha(mCloud.appendingPathComponent("a.txt")) == hex(a2), "mirror: everything else is still there")
            _ = await admin.send("DELETE", "plans/" + mid)
            runner.testICloudRoot = nil; runner.ubiquity = SystemUbiquity()
        }

        func monitorChecks(link: NASLink, authed: NASClient, fake: String, drive: URL, base: URL) async {
            // Which volume is the NAS's: names and addresses, all fake
            let fakeIPs: [String: Set<String>] = ["studio-nas-1a2b.local": ["192.168.1.20"], "192.168.1.20": ["192.168.1.20"],
                                                  "nas.example.lan": ["192.168.1.20", "fe80::1"], "otherbox.local": ["192.168.1.50"]]
            let resolve: NASVolumeMatcher.Resolver = { fakeIPs[$0.lowercased()] ?? [] }
            check(NASVolumeMatcher.candidateHosts("Studio-NAS-1A2B._smb._tcp.local").contains("studio-nas-1a2b.local"), "Bonjour service name → .local name")
            check(NASVolumeMatcher.sameHost(remount: URL(string: "smb://user@Studio-NAS-1A2B._smb._tcp.local/HDD%20Tank")!, nasHost: "192.168.1.20", resolve: resolve),
                  "SMB share by Bonjour name matches the NAS's IP")
            check(NASVolumeMatcher.sameHost(remount: URL(string: "smb://192.168.1.20/Share")!, nasHost: "192.168.1.20", resolve: { _ in [] }), "same IP by name")
            check(NASVolumeMatcher.sameHost(remount: URL(string: "afp://nas.example.lan/x")!, nasHost: "Studio-NAS-1A2B.local", resolve: resolve), "different names, same address")
            check(!NASVolumeMatcher.sameHost(remount: URL(string: "smb://otherbox.local/x")!, nasHost: "192.168.1.20", resolve: resolve), "another server doesn't match")
            let volumes: [String: String] = ["/Volumes/HDD Tank": "smb://Studio-NAS-1A2B._smb._tcp.local/HDD%20Tank", "/Volumes/Other": "smb://otherbox.local/x"]
            let m = NASVolumeMatcher(lookup: { p in volumes.first { p == $0.key || p.hasPrefix($0.key + "/") }.flatMap { URL(string: $0.value) } }, resolve: resolve)
            m.setNAS(host: "192.168.1.20")
            check(m.classifyNow("/Volumes/HDD Tank/Footage") == (true, true), "NAS share path → on the NAS")
            check(m.classifyNow("/Volumes/Other/a") == (false, true), "other network drive → network, not the NAS")
            check(m.classifyNow("/Users/someone/Movies") == (false, false), "local disk → neither")
            check(m.classify("/Volumes/HDD Tank/New") == nil, "async lookup answers later")
            await sleep(0.3)
            check(m.classify("/Volumes/HDD Tank/New")?.nas == true, "async lookup cached")
            m.setNAS(host: "10.0.0.2")
            check(m.classifyNow("/Volumes/HDD Tank/Footage").nas == false, "a different NAS forgets earlier answers")
            // Running jobs → links
            let onNAS: (String) -> Bool = { $0.hasPrefix("/Volumes/HDD Tank") }
            let links = FlowLinks.local([
                .init(direction: .download, sourceFs: "gdrive:Footage", destFs: "/Volumes/HDD Tank/Footage", bps: 20e6),
                .init(direction: .download, sourceFs: "gdrive:Selects", destFs: "/Users/me/Selects", bps: 30e6),
                .init(direction: .upload, sourceFs: "/Volumes/SD", destFs: "gdrive:Backup", bps: 40e6),
                .init(direction: .upload, sourceFs: "/Volumes/A002", destFs: "gdrive:Backup", bps: 10e6),
                .init(direction: .upload, sourceFs: "/Volumes/HDD Tank/Archive", destFs: "gdrive:Archive", bps: 5e6),
                .init(direction: .local, sourceFs: "/Users/me/x", destFs: "/Volumes/HDD Tank/x", bps: 100e6),
                .init(direction: .local, sourceFs: "/Volumes/HDD Tank/y", destFs: "/Users/me/y", bps: 90e6),
                .init(direction: .remote, sourceFs: "gdrive:a", destFs: "gdrive2:b", bps: 7e6),
            ], onNAS: onNAS)
            let got = Dictionary(links.map { ($0.key, ($0.bps, $0.jobs)) }, uniquingKeysWith: { a, _ in a })
            check(got["google>nas via mac"]?.0 == 20e6 && got["google>mac"]?.0 == 30e6, "download relay vs download to the Mac")
            check(got["mac>google"]?.0 == 55e6 && got["mac>google"]?.1 == 3, "uploads add up (\(got["mac>google"].map { "\($0)" } ?? "-"))")
            check(got["nas>mac"]?.0 == 95e6 && got["mac>nas"]?.0 == 100e6, "upload from the share + local copies on the LAN")
            check(links.allSatisfy { ["mac>google", "mac>nas", "google>mac", "nas>mac", "google>nas via mac"].contains($0.key) }, "only links the NAS accepts")
            check(SpeedTestVC.nasFolderGuess(localDest: "/Volumes/HDD Tank/Footage", roots: ["/nas"]) == "/nas/HDD Tank/Footage", "NAS folder guess for a relay")

            // Topology v3: the NAS's `net` block decodes; links become routes through the router
            let sample = #"{"t":1,"nodes":[{"id":"google","kind":"google","label":"Google Drive"},{"id":"remote:baidu","kind":"remote","type":"baidu","label":"百度网盘"}],"links":[{"from":"remote:baidu","to":"nas","bps":2000000,"jobs":1,"dock":true}],"nas":{"dock":{"used":5,"cap":10}},"quota":[{"remote":"google","used":300,"cap":750}],"net":{"wan":{"whole":{"available":true,"downBps":30000000,"upBps":4000000},"gigaferry":{"downBps":2000000,"upBps":0},"capacity":{"router":{"downBps":125000000,"upBps":25000000}}},"router":{"available":true,"manufacturer":"ASUS","model":"RT-AX86U"},"nas":{"available":true,"scope":"host","total":{"rxBps":5000000,"txBps":1000000},"lanCapacityBps":625000000,"ifaces":[{"name":"eth0","kind":"ethernet","rxBps":5000000,"txBps":1000000,"linkMbps":5000,"default":true}]},"macs":[],"other":{"downBps":28000000,"upBps":4000000}}}"#
            if let live = try? JSONDecoder().decode(NASStatsLive.self, from: Data(sample.utf8)), let net = live.net {
                check(net.wholeAvailable && net.wholeDown == 30_000_000 && net.routerModel == "RT-AX86U" && net.nasLinkBps == 625_000_000 && net.other?.down == 28_000_000
                      && net.wanCapDown == 125_000_000 && net.nasIfaces.first?.isDefault == true, "v3: the NAS's net block decodes")
                check(live.links.first?.dock == true && live.dockCap == 10 && live.googleQuota?.used == 300 && live.nodes.contains { $0.type == "baidu" }, "v3: dock legs, quota and cloud types decode")
            } else { check(false, "v3: the NAS's net block decodes") }
            // One Google Drive, however many accounts: per-account speeds add up, the NAS's own total isn't drawn as well
            let twice = #"{"t":1,"nodes":[{"id":"google","kind":"google"},{"id":"remote:gdrive","kind":"remote","type":"drive"},{"id":"remote:gdrive2","kind":"remote","type":"drive"},{"id":"remote:baidu","kind":"remote","type":"baidu"}],"links":[{"from":"google","to":"nas","bps":70,"jobs":3},{"from":"remote:gdrive","to":"nas","bps":40,"jobs":1},{"from":"remote:gdrive2","to":"nas","bps":20,"jobs":1},{"from":"remote:baidu","to":"nas","bps":10,"jobs":1},{"from":"mac:x","to":"google","bps":5,"jobs":1}]}"#
            if let live = try? JSONDecoder().decode(NASStatsLive.self, from: Data(twice.utf8)) {
                let m = FlowMonitor.merged(live.links, nodes: live.nodes)
                check(m.map { "\($0.from)>\($0.to)=\(Int($0.bps))" }.sorted() == ["google>nas=60", "mac:x>google=5", "remote:baidu>nas=10"], "topology: accounts of one cloud are one cloud (\(m.map { "\($0.from)>\($0.to)=\(Int($0.bps))" }))")
            } else { check(false, "topology: accounts of one cloud are one cloud") }
            let nonsense = sample.replacingOccurrences(of: #""router":{"downBps":125000000,"upBps":25000000}"#, with: #""router":{"downBps":1000000,"upBps":500000,"plausible":false}"#)
            check(nonsense != sample && (try? JSONDecoder().decode(NASStatsLive.self, from: Data(nonsense.utf8)))?.net?.wanCapDown == nil, "topology: a line rate the NAS doesn't believe isn't shown")
            let nullOther = #"{"t":1,"nodes":[],"links":[],"net":{"wan":{"whole":{"available":false,"reason":"no router"}},"router":{"available":false},"other":null}}"#
            check((try? JSONDecoder().decode(NASStatsLive.self, from: Data(nullOther.utf8)))?.net.map { !$0.wholeAvailable && $0.other == nil } == true, "v3: no router → no other-devices numbers")
            var ts = FlowMonitor.State()
            ts.links = [FlowLink(from: "google", to: "nas", via: "mac", bps: 5e6, jobs: 1), FlowLink(from: "remote:baidu", to: "nas", bps: 3e6, jobs: 1, dock: true),
                        FlowLink(from: "nas", to: "google", bps: 3e6, jobs: 1, dock: true), FlowLink(from: "mac", to: "nas", bps: 9e6, jobs: 1)]
            ts.laneStates = ["mac>google": .wait(until: nil)]
            ts.home.other = (6e6, 1e6)
            let dc = FlowTopologyView.flows(ts, direct: true)
            check(dc.first { $0.key == "mac>nas" }?.route == ["mac", "nas"] && dc.first { $0.key == "relay:google" }?.route == ["google", "router", "mac", "nas"], "topology: a direct cable doesn't go through the router")
            check([(160, 160.0), (120, 120), (60, 60), (144, 144), (240, 120)].allSatisfy { FlowTopologyView.frameRate(display: $0.0, pace: .full) == $0.1 }
                  && FlowTopologyView.frameRate(display: 160, pace: .calm) == 80 && FlowTopologyView.frameRate(display: 60, pace: .calm) == 60 && FlowTopologyView.frameRate(display: 160, pace: .rest) == 32 && FlowTopologyView.frameRate(display: 60, pace: .stopped) == 0, "topology: frame rates are even fractions of the display's")
            if let fr = SandRenderer() {
                // How much sand is in a part of the picture
                func sand(_ g: CGImage?, _ x: ClosedRange<Int>, _ y: ClosedRange<Int> = 0...99) -> Int {
                    guard let g, let d = g.dataProvider?.data, let b = CFDataGetBytePtr(d) else { return -1 }
                    return y.reduce(0) { n, r in n + x.reduce(0) { $0 + (b[r * g.bytesPerRow + $1 * 4 + 3] > 40 ? 1 : 0) } }
                }
                var sc = SandScene(); sc.size = SIMD2(400, 100); sc.geometry = "t"
                var way = SandScene.Flow(key: "a"); way.path = (0...40).map { SIMD2(20 + Float($0) * 9, 50) }; way.mb = 120
                sc.flows = [way]; fr.show(sc)
                let early = fr.image(scale: 1, settle: 0.5), later = fr.image(scale: 1, settle: 5)
                check(sand(early, 50...120) > 40 && sand(early, 280...350) == 0 && sand(later, 280...350) > 200, "topology: a new flow pours out from its start (\(sand(early, 50...120)), \(sand(early, 280...350)) → \(sand(later, 280...350)))")
                sc.flows = []; fr.show(sc)
                let after = fr.image(scale: 1, settle: 1.2), dry = fr.image(scale: 1, settle: 12)
                check(sand(after, 50...120) < sand(later, 50...120) / 4 && sand(after, 250...330) > 150 && sand(dry, 0...399) == 0, "topology: a flow that ends runs dry from its start (\(sand(after, 50...120)), \(sand(after, 250...330)), \(sand(dry, 0...399)))")
                sc.flows = [way]; sc.filled = true; fr.show(sc)
                let calm = sand(fr.image(scale: 1, settle: 1), 185...215, 38...62)
                fr.point(SIMD2(200, 50)); let pushed = sand(fr.image(scale: 1, settle: 0.6), 185...215, 38...62)
                fr.point(nil); let back = sand(fr.image(scale: 1, settle: 2), 185...215, 38...62)
                check(calm > 100 && pushed < calm / 2 && back > calm / 2, "topology: the mouse pushes the sand aside and it comes back (\(calm) → \(pushed) → \(back))")
                // Arriving sand runs around the device; the device itself is an icon, no sand on it
                var one = SandScene(); one.size = SIMD2(300, 200); one.geometry = "n"; one.nodes = [SandScene.Node(key: "nas", center: SIMD2(200, 100), ring: 50)]
                var into = SandScene.Flow(key: "b"); into.path = (0...30).map { SIMD2(10 + Float($0) * 140 / 30, 100) }; into.to = "nas"; into.mb = 120
                one.flows = [into]; fr.show(one)
                let round = fr.image(scale: 1, settle: 7)
                check(sand(round, 170...230, 38...62) > 60 && sand(round, 240...262, 80...120) > 60 && sand(round, 175...225, 75...125) == 0, "topology: arriving sand circles the device and leaves its icon clear (\(sand(round, 170...230, 38...62)), \(sand(round, 240...262, 80...120)), \(sand(round, 175...225, 75...125)))")
                // Hours later a small change of speed must not make the rope jump: two frames in a row look alike
                func differ(_ p: CGImage?, _ q: CGImage?) -> Double {
                    guard let a = p?.dataProvider?.data, let b = q?.dataProvider?.data, let x = CFDataGetBytePtr(a), let y = CFDataGetBytePtr(b) else { return 9 }
                    var d = 0, all = 1
                    for i in stride(from: 3, to: min(CFDataGetLength(a), CFDataGetLength(b)), by: 4) { d += abs(Int(x[i]) - Int(y[i])); all += Int(x[i]) + Int(y[i]) }
                    return Double(d) / Double(all)
                }
                sc.flows = [way]; sc.filled = true; fr.show(sc); fr.testClock(3000)
                let f0 = fr.image(scale: 1, settle: 1, step: 0.004), f1 = fr.image(scale: 1, step: 0.004)
                way.mb = 150; sc.flows = [way]; fr.show(sc)
                let f2 = fr.image(scale: 1, step: 0.004), still = differ(f0, f1), change = differ(f1, f2)
                check(still > 0.001 && change < still * 1.6, "topology: a change of speed doesn't make the sand jump (\(String(format: "%.3f → %.3f", still, change)))")
            } else { notes.append("no-gpu") }
            let tf = FlowTopologyView.flows(ts)
            func route(_ k: String) -> [String] { tf.first { $0.key == k }?.route ?? [] }
            check(route("relay:google") == ["google", "router", "mac", "router", "nas"], "v3: the relay runs cloud → router → Mac → router → NAS")
            check(route("remote:baidu>nas") == ["remote:baidu", "router", "nas"] && route("nas>google") == ["nas", "router", "google"] && tf.contains { $0.dock },
                  "v3: a dock transfer is two flows through the router")
            check(route("mac>nas") == ["mac", "router", "nas"], "v3: Mac → NAS stays below the horizon (through the router)")
            check(tf.first { $0.key == "mac>google" }.map { if case .wait? = $0.status { return true }; return false } == true, "v3: a waiting lane is drawn")
            check(tf.contains { $0.key == "other>" && $0.isOther && $0.route == ["inet", "router", "other"] }, "v3: other devices come in through the router")

            // Reporting: what this Mac sends shows up in the NAS's live view as this device
            guard let me = link.pairing?.deviceID else { check(false, "device id for reporting"); return }
            NASStatsReporter.shared.testHold = true   // the 2 s timer's idle reports would replace these test links
            defer { NASStatsReporter.shared.testHold = false }
            do {
                try await NASStatsReporter.shared.testSend([FlowLink(from: "mac", to: "google", bps: 12_345_678, jobs: 1),
                                                            FlowLink(from: "google", to: "nas", via: "mac", bps: 2_000_000, jobs: 1)])
                var live = try await authed.statsLive()
                // The NAS samples once a second (and this Mac's node may already be there from its interface reports)
                for _ in 0..<16 where !live.links.contains(where: { $0.from == "mac:" + me && Int($0.bps) == 12_345_678 }) {
                    await sleep(0.25); live = try await authed.statsLive()
                }
                check(live.nodes.contains { $0.id == "mac:" + me }, "NAS lists this Mac in its live view (\(live.nodes.map(\.id)))")
                let mine = live.links.filter { $0.from == "mac:" + me || $0.via == "mac:" + me }
                check(mine.contains { $0.to == "google" && Int($0.bps) == 12_345_678 }, "reported upload reached the NAS")
                check(mine.contains { $0.via == "mac:" + me && $0.to == "nas" }, "reported relay reached the NAS")
            } catch { check(false, "stats report: \(error.localizedDescription)") }

            // End to end through the 2 s timer: a running upload on this Mac (stand-in samples; a local test copy is
            // over before a tick) → POST → the NAS's live view; then idle → one empty report → gone from the NAS
            let rep = NASStatsReporter.shared
            rep.testHold = false
            try? await rep.testSend([])
            let sentBefore = rep.sentCount
            rep.testSamples = [.init(direction: .upload, sourceFs: base.path, destFs: fake + ":ReportTest", bps: 3_000_000)]
            var seen = false
            for _ in 0..<40 {
                await sleep(0.25)
                if let live = try? await authed.statsLive(),
                   live.links.contains(where: { $0.from == "mac:" + me && $0.to == "google" && Int($0.bps) == 3_000_000 }) { seen = true; break }
            }
            check(seen && rep.sentCount > sentBefore, "running upload reported by the 2 s timer (sent \(rep.sentCount - sentBefore), \(rep.lastError ?? "no error"))")
            check(rep.lastSent.map(\.key) == ["mac>google"], "reporter's last links: \(rep.lastSent.map(\.key))")
            // Speed page: this Mac's link from local data, drawn on the topology
            root.selectSection(.speedtest)
            await sleep(2.2)
            check(FlowMonitor.shared.state.bps("mac>google") == 3_000_000, "speed page sees this Mac's upload")
            if let vc = root.currentVC as? SpeedTestVC {
                check(vc.testTopology.testActiveLanes.contains("mac>google") && vc.testTopology.testParticleLanes.contains("mac>google"), "topology draws the upload lane (\(vc.testTopology.testActiveLanes))")
                check(vc.testLinkKeys.contains("google>nas") && vc.testLinkKeys.contains("mac>nas"), "paths list the NAS's links when paired")
                if let dir = env["GIGAFERRY_SNAPSHOT_NAS"] { await snapshot(window: root.view.window, to: dir, name: "speed-paired") }
            } else { check(false, "speed page") }
            rep.testSamples = []
            var cleared = false
            for _ in 0..<40 {
                await sleep(0.25)
                if rep.lastSent.isEmpty, let live = try? await authed.statsLive(), !live.links.contains(where: { $0.from == "mac:" + me && $0.bps > 0 }) { cleared = true; break }
            }
            check(cleared, "going idle sends an empty report")
            let quietCount = rep.sentCount
            await sleep(4.5)
            let idleSent = rep.sentCount - quietCount
            check(idleSent >= 1 && idleSent <= 3 && rep.lastSent.isEmpty, "idle: only the interface totals, every few seconds (\(idleSent) in 4.5 s)")
            // This Mac's interfaces (no loopback / tunnels; the internet one first)
            let nic = NICSampler.shared.sample()
            check(!nic.contains { NICSampler.skipped($0.name) } && nic.allSatisfy { ["ethernet", "wifi", "other"].contains($0.kind) && $0.rx >= 0 && $0.tx >= 0 },
                  "interface totals: real interfaces only (\(nic.map { "\($0.name)/\($0.kind)" }.joined(separator: ", ")))")
            check(nic.first.map { $0.primary || !nic.contains(where: \.primary) } ?? true, "interface totals: the internet interface comes first")
            check(NICSampler.skipped("utun3") && NICSampler.skipped("awdl0") && NICSampler.skipped("lo0") && !NICSampler.skipped("en0"), "virtual interfaces are left out")
            rep.testSamples = nil

            // LAN speed test, both directions, small and short (test run), result stored on the NAS
            await LANSpeedTest.shared.run(seconds: 1, maxBytes: 64 << 20, uploadChunk: 4 << 20)
            check(LANSpeedTest.shared.phase == .done && LANSpeedTest.shared.downBps > 0 && LANSpeedTest.shared.upBps > 0,
                  "LAN test: ↓ \(Format.speed(LANSpeedTest.shared.downBps)) ↑ \(Format.speed(LANSpeedTest.shared.upBps)) \(LANSpeedTest.shared.error ?? "")")
            if let r = try? await authed.speedtestResults(), let mineRes = r["lan:mac:" + me] {
                check((mineRes.downBps ?? 0) > 0 && (mineRes.upBps ?? 0) > 0, "LAN result stored on the NAS as lan:mac:<id>")
            } else { check(false, "LAN result stored on the NAS") }
            await routeChecks(link: link, fake: fake)
        }

        /// Several addresses of one NAS (127.0.0.1 and localhost stand for two routes), and the tests the NAS runs itself
        func routeChecks(link: NASLink, fake: String) async {
            let m = NASRoutes.shared
            func r(_ a: String, _ medium: NASRoute.Medium, _ mbps: Double?, up: Bool = true, speed: Double? = nil) -> NASRoute {
                var x = NASRoute(address: a, medium: medium, linkMbps: mbps, state: up ? .ok : .failed("x"))
                if let speed { x.down = speed; x.up = speed; x.testedAt = Date() }
                return x
            }
            let ten = r("ten", .ethernet, 10_000), wifi = r("wifi", .wifi, 1200), vpn = r("vpn", .vpn, nil)
            check(NASRoute.best([wifi, ten, vpn], current: "wifi")?.address == "ten", "routes: a 10 Gbps cable beats Wi-Fi")
            check(NASRoute.best([wifi, r("ten", .ethernet, 10_000, up: false), vpn], current: "ten")?.address == "wifi", "routes: falls back when the cable is out")
            check(NASRoute.best([r("a", .ethernet, 1000, speed: 110e6), r("b", .ethernet, 1000, speed: 118e6)], current: "a")?.address == "a", "routes: near-equal routes don't swap")
            check(NASRoute.best([r("a", .ethernet, 10_000, speed: 20e6), r("b", .ethernet, 1000, speed: 110e6)], current: "a")?.address == "b", "routes: a measured slow cable loses")
            check(NASRoute.best([r("a", .wifi, 100, up: false)], current: "a") == nil, "routes: nothing answers, nothing changes")
            check(RouteProbe.sameNetwork("192.168.77.1", "192.168.77.2", mask: 0xFFFF_FF00) && !RouteProbe.sameNetwork("192.168.77.1", "192.168.1.2", mask: 0xFFFF_FF00), "routes: same network")
            check(RouteProbe.adapter(toward: "127.0.0.1")?.medium == .thisMac, "routes: adapter lookup")
            check(NICSampler.linkBits(baud: 1_000_000_000) { 5 } == 1_000_000_000 && NICSampler.linkBits(baud: UInt64(UInt32.max)) { 10_000_000_000 } == 10_000_000_000
                  && NICSampler.linkBits(baud: UInt64(UInt32.max)) { nil } == nil, "routes: 10 Gbps isn't read as 4.3")
            let vm = NASVolumeMatcher(lookup: { _ in URL(string: "smb://192.168.77.1/HDD%20Tank") }, resolve: { [$0] })
            vm.setNAS(host: "192.168.1.20")
            let before = vm.classifyNow("/Volumes/Tank/a").nas
            vm.setNAS(hosts: ["192.168.1.20", "192.168.77.1"])
            check(!before && vm.classifyNow("/Volumes/Tank/a").nas, "routes: a share mounted over another route is still the NAS")

            guard let first = link.pairing?.address, let port = link.pairing?.url?.port else { check(false, "routes: paired"); return }
            let second = "http://localhost:\(port)"
            await m.check()
            check(m.routes.count == 1 && m.active?.isUp == true && (m.active?.latencyMs ?? 0) > 0, "routes: the paired address answers (\(m.routes.map(\.title)))")
            do { try await m.add("localhost:\(port)") } catch { check(false, "routes: add \(error.localizedDescription)") }
            check(m.routes.map(\.address) == [first, second] && link.pairing?.address == first, "routes: second address added, the first stays in use")
            check(NASPairing.load()?.others == [second], "routes: saved in the pairing file")
            do { try await m.add("127.0.0.1:1"); check(false, "routes: an address without a NAS is refused") } catch { check(true, "routes: an address without a NAS is refused (\(error.localizedDescription))") }
            m.use(second)
            check(link.pairing?.address == second && !m.automatic && NASPairing.load()?.address == second && NASPairing.load()?.allAddresses.contains(first) == true, "routes: picking one switches and stays")
            for _ in 0..<30 where link.reach != .ok || link.lastSuccess == nil { await sleep(0.2) }
            check((try? await link.apiClient?.status()) != nil, "routes: the NAS answers on the picked route")
            // Found by the NAS's name; an address where nothing answers doesn't get in
            m.remove(first)
            check(link.pairing?.allAddresses == [second], "routes: removed")
            m.resolver = { _ in ["127.0.0.1", "192.0.2.77"] }
            await m.check()
            m.resolver = { _ in [] }
            check(Set(m.routes.map(\.address)) == [first, second], "routes: found the other address by itself (\(m.routes.map(\.host)))")
            // The route in use dies: automatic mode moves to one that answers
            let dead = NASRoute(address: "http://127.0.0.1:1", medium: .ethernet, linkMbps: 10_000)
            m.automatic = true
            link.use(dead)
            await m.check()
            for _ in 0..<20 where m.checking { await sleep(0.1) }
            check(link.pairing?.address != dead.address && link.reach == .ok, "routes: moved off a dead route (\(link.pairing?.address ?? "-"))")
            m.remove(dead.address)
            // Speed of a route that isn't in use
            let idle = link.pairing?.address == first ? second : first
            await LANSpeedTest.shared.run(over: idle, seconds: 1, maxBytes: 64 << 20, uploadChunk: 4 << 20)
            check((m.routes.first { $0.address == idle }?.down ?? 0) > 0 && link.pairing?.address != idle, "routes: tested another route without switching (\(LANSpeedTest.shared.error ?? "ok"))")
            await LANSpeedTest.shared.run(seconds: 1, maxBytes: 8 << 20, uploadChunk: 2 << 20)
            check((m.active?.up ?? 0) > 0, "routes: small downloads repeat until the time is up (↓ \(Format.speed(LANSpeedTest.shared.downBps)))")

            // NAS-side tests: its disk, and its cloud (the fake drive); a failing one says why
            let t = NASSpeedTests.shared
            let okDisk = await t.run(.disk, sizeMB: 32)
            check(okDisk && (t.results[.disk]?.writeBps ?? 0) > 0 && (t.results[.disk]?.readBps ?? 0) > 0, "NAS disk test (\(t.disk.error ?? "ok"))")
            let okCloud = await t.run(.google, remote: fake, sizeMB: 8)
            check(okCloud && (t.results[.google]?.upBps ?? 0) > 0 && (t.results[.google]?.downBps ?? 0) > 0, "NAS cloud test (\(t.google.error ?? "ok"))")
            let bad = await t.run(.google, remote: "no-such-remote", sizeMB: 1)
            check(!bad && !(t.google.error ?? "").isEmpty && !t.running, "NAS cloud test: a failure is told (\(t.google.error ?? "-"))")
            await t.run(.google, remote: fake, sizeMB: 8)
            check(SpeedVerdict.slowest([(.network, 900e6), (.disk, 260e6)]) == SpeedVerdict.Line(bps: 260e6, slowest: .disk) && SpeedVerdict.slowest([(.network, 900e6), (.disk, nil)]) == nil, "verdict: the slowest stretch decides")
            func dr(_ w: Double, _ rd: Double) -> NASSpeedResult { NASSpeedResult(key: "nas.disk", upBps: nil, downBps: nil, writeBps: w, readBps: rd, at: nil) }
            check(SpeedVerdict.honestRead(dr(260e6, 2_400e6)) == 260e6 && SpeedVerdict.honestRead(dr(260e6, 410e6)) == 410e6, "verdict: a read from the NAS's memory isn't believed")
            root.selectSection(.speedtest)
            await sleep(1.5)
            if let vc = root.currentVC as? SpeedTestVC {
                check(vc.testVerdictShown, "verdict shown once measured")
                let hv = vc.testTopology.testHover("nas")
                check(hv.shown && hv.took < 0.02, String(format: "topology: details show at once (%.1f ms)", hv.took * 1000))
                vc.testJump()
                await sleep(0.8)
                check(vc.testScrollY > 100, "header button jumps to the tests (\(Int(vc.testScrollY)))")
                check(vc.testRouteCard.testText.contains("localhost") && vc.testRouteCard.testText.contains("127.0.0.1"), "route card lists both")
                if let dir = env["GIGAFERRY_SNAPSHOT_NAS"] {
                    vc.testRouteCard.testShowHelp(true)
                    await render(vc.testRouteCard, to: dir, name: "nas-routes")
                    await render(vc.testTestsSection, to: dir, name: "nas-speed-tests")
                    vc.testRouteCard.testShowHelp(false)
                }
            } else { check(false, "speed page") }
        }

        func stopServer() {
            guard let p = server else { return }
            server = nil
            if p.isRunning { p.terminate() }
            for _ in 0..<40 where p.isRunning { usleep(100_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            // The server's own rclone engine, if it outlived the server (only processes using our temp config folder)
            guard let cfg = cfgDir?.path else { return }
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-axww", "-o", "pid=,command="]
            let pipe = Pipe(); ps.standardOutput = pipe; ps.standardError = Pipe()
            guard (try? ps.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") where line.contains(cfg) && line.contains("rclone") {
                if let pid = Int32(line.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") {
                    out("NAS stopping leftover engine \(pid) (ours)")
                    kill(pid, SIGTERM)
                }
            }
        }

        func render(_ v: NSView, to dir: String, name: String) async {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds), let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
                  let ctx = NSGraphicsContext(bitmapImageRep: out) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            v.effectiveAppearance.performAsCurrentDrawingAppearance {
                Theme.contentBackground.setFill()
                NSRect(origin: .zero, size: v.bounds.size).fill()
            }
            rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            let file = "\(dir)/\(name)-\(Loc.current.rawValue).png"
            try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            self.out("NAS_SNAPSHOT " + file)
        }

        func snapshot(window: NSWindow?, to dir: String, name: String) async {
            guard let w = window else { return }
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            w.orderFrontRegardless()
            await sleep(0.8)
            guard let img = captureOwnWindow(w) else { out("NAS_SNAPSHOT failed \(name)"); return }
            let file = "\(dir)/\(name)-\(Loc.current.rawValue).png"
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            out("NAS_SNAPSHOT " + file)
        }
    }

    static func find<T: NSView>(_ t: T.Type, in v: NSView) -> T? {
        if let x = v as? T { return x }
        for s in v.subviews { if let x = find(t, in: s) { return x } }
        return nil
    }

    /// The NAS web page's side (cookie session): only used to set the admin password and make a pairing code
    final class AdminSession {
        let base: URL
        let session: URLSession
        init(base: URL) {
            self.base = base
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpCookieAcceptPolicy = .always
            cfg.httpShouldSetCookies = true
            session = URLSession(configuration: cfg)
        }
        func send(_ method: String, _ path: String) async -> Bool {
            var req = URLRequest(url: base.appendingPathComponent("api/" + path))
            req.httpMethod = method
            req.setValue("1", forHTTPHeaderField: "X-Gigaferry")
            guard let (_, r) = try? await session.data(for: req), let http = r as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        }
        func get(_ path: String) async -> [String: Any]? {
            var req = URLRequest(url: base.appendingPathComponent("api/" + path))
            req.setValue("1", forHTTPHeaderField: "X-Gigaferry")
            guard let (d, r) = try? await session.data(for: req), let http = r as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
        func post(_ path: String, _ body: [String: Any]) async -> [String: Any]? {
            var req = URLRequest(url: base.appendingPathComponent("api/" + path))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "X-Gigaferry")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            guard let (d, r) = try? await session.data(for: req), let http = r as? HTTPURLResponse else { return nil }
            guard (200..<300).contains(http.statusCode) else {
                FileHandle.standardError.write(Data("NAS admin \(path) → HTTP \(http.statusCode) \(String(data: d, encoding: .utf8) ?? "")\n".utf8))
                return nil
            }
            return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any]) ?? [:]
        }
    }
}
