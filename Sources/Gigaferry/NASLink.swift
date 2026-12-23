import AppKit
import Combine

/// The Mac's side of Gigaferry NAS: pairing, the NAS queue (polled), and the actions the UI sends.
///
/// Polling: every 2 s while the Transfers page is on screen (`fastProbe`), every 15 s otherwise (sidebar badge);
/// when the NAS can't be reached it backs off up to a minute. UI subscribes to `changes`, which fires at most every
/// 0.25 s and only when something visible changed (same rule as QueueEngine.uiChange: rows are updated in place).
@MainActor
final class NASLink {
    static let shared = NASLink()

    enum Reach: Equatable {
        case unknown, ok, unreachable(String), unauthorized
    }

    weak var engine: QueueEngine?
    private(set) var pairing: NASPairing?
    private(set) var reach: Reach = .unknown
    private(set) var status: NASStatus?
    private(set) var jobs: [NASJob] = []
    private(set) var remotes: [NASRemote] = []
    private(set) var remotesLoaded = false
    private(set) var lastSuccess: Date?
    /// The Transfers page sets this; true while the NAS section is visible (fast polling)
    var fastProbe: (() -> Bool)?
    /// Demo data for snapshots (GIGAFERRY_NAS_DEMO, test data dirs only): no network at all
    private(set) var demo = false

    var isPaired: Bool { pairing != nil }
    /// The NAS server can't be downloaded by everyone yet. Until it can, invitations to pair one (Settings, menus, the
    /// speed page) show only to people who have paired before, or after `defaults write com.cloudferry.app cf.nas.offer -bool YES`.
    static let serverIsPublic = false
    static let offerKey = "cf.nas.offer"
    private static let pairedAtLaunch = NASPairing.load() != nil      // the menus are built before start()
    var isOffered: Bool {
        isPaired || Self.pairedAtLaunch || Self.serverIsPublic || Prefs.bool(forKey: Self.offerKey)
            || isTestDataDir && ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_NAS"] != nil
    }
    var isDemo: Bool { demo }
    var hostname: String {
        if let h = status?.hostname, !h.isEmpty { return h }
        if let h = pairing?.hostname, !h.isEmpty { return h }
        return pairing?.url?.host ?? "NAS"
    }
    var activeJobs: [NASJob] { jobs.filter { $0.state.isActive } }
    var runningJob: NASJob? { jobs.first { $0.state == .running } }
    var isReachable: Bool { reach == .ok }

    private var client: NASClient?
    private var timer: Timer?
    private var inFlight = false
    private var failures = 0
    private var lastPoll = Date.distantPast
    private var lastStatusAt = Date.distantPast
    private var lastRemotesAt = Date.distantPast
    private var started = false

    // Coalesced change notifications
    private let subject = PassthroughSubject<Void, Never>()
    private var pending = false
    private var lastFire: TimeInterval = 0
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    private init() {}

    // MARK: Lifecycle

    /// Load the pairing and start polling (AppDelegate, once the engine is up)
    func start(engine: QueueEngine) {
        self.engine = engine
        guard !started else { return }
        started = true
        if isTestDataDir, let scene = ProcessInfo.processInfo.environment["GIGAFERRY_NAS_DEMO"], scene != "solo" { loadDemo(); NASRoutes.shared.start(); return }
        pairing = NASPairing.load()
        makeClient()
        NASRoutes.shared.start()
        if isPaired { Prefs.set(true, forKey: Self.offerKey); emit(); schedule(after: 0.3); NASRoutes.shared.refresh() }
    }

    // MARK: Routes (several addresses of the same NAS, NASRoutes.swift)

    /// Talk to the NAS through this address from now on. Transfers already running finish on their own connection.
    func use(_ route: NASRoute) {
        guard var p = pairing, p.address != route.address, !demo else { return }
        p.others = p.allAddresses.filter { $0 != route.address }
        p.address = route.address
        savePairing(p)
        if route.isUp { reach = .ok; failures = 0 }
        makeClient()
        Prefs.set(route.address, forKey: "cf.nas.lastAddress")
        engine?.addLog(.info, L("NAS 改走：", "NAS route: ") + route.title + " · " + route.host)
        emit()
        schedule(after: 0.05)
    }
    func addAddresses(_ a: [String]) {
        guard var p = pairing else { return }
        p.others = (p.others ?? []) + a.filter { !p.allAddresses.contains($0) }
        savePairing(p)
    }
    func removeAddress(_ a: String) {
        guard var p = pairing, a != p.address else { return }
        p.others = p.others?.filter { $0 != a }
        savePairing(p)
    }
    private func savePairing(_ p: NASPairing) {
        pairing = p
        Prefs.set(true, forKey: Self.offerKey)      // unpairing later leaves the way back in Settings
        do { try p.save() } catch { engine?.addLog(.warn, L("NAS 的连接信息没有存下来：", "Couldn't save the NAS connection: ") + error.localizedDescription) }
    }

    private func makeClient() {
        if let p = pairing, let u = p.url { client = NASClient(base: u, token: p.token) } else { client = nil }
    }

    // MARK: Change notifications

    private func emit() {
        guard !pending else { return }
        pending = true
        let wait = max(0, 0.25 - (ProcessInfo.processInfo.systemUptime - lastFire))
        let t = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending = false
                self.lastFire = ProcessInfo.processInfo.systemUptime
                self.subject.send()
            }
        }
        RunLoop.main.add(t, forMode: .default)
    }

    // MARK: Polling

    private var fast: Bool { fastProbe?() ?? false }

    private func interval() -> TimeInterval {
        if reach == .unauthorized { return 120 }
        let base: TimeInterval = fast ? 2 : 15
        guard failures > 0 else { return base }
        return min(60, max(base, 2 * pow(2, Double(min(failures, 6)))))
    }

    private func schedule(after: TimeInterval) {
        timer?.invalidate()
        guard isPaired, !demo else { timer = nil; return }
        let t = Timer(timeInterval: after, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// The NAS section just came on screen: refresh now instead of waiting up to 15 s
    func visibilityChanged() {
        guard isPaired, !demo else { return }
        if fast, Date().timeIntervalSince(lastPoll) > 1.5 { schedule(after: 0.05) }
    }

    func refreshNow() { guard isPaired, !demo else { return }; schedule(after: 0) }

    private func poll() {
        guard let client, !inFlight else { schedule(after: interval()); return }
        inFlight = true
        lastPoll = Date()
        let wantStatus = status == nil || Date().timeIntervalSince(lastStatusAt) > 60
        let wantRemotes = !remotesLoaded || Date().timeIntervalSince(lastRemotesAt) > 120
        Task { @MainActor in
            defer { self.inFlight = false; self.schedule(after: self.interval()) }
            do {
                let list = try await client.jobs()
                guard client === self.client else { return }     // disconnected / re-paired meanwhile
                var changed = false
                if wantStatus, let st = try? await client.status() {
                    self.lastStatusAt = Date()
                    if st != self.status { self.status = st; changed = true; self.rememberServer(st) }
                }
                if wantRemotes, let rs = try? await client.remotes() {
                    self.lastRemotesAt = Date()
                    if rs != self.remotes || !self.remotesLoaded { self.remotes = rs; self.remotesLoaded = true; changed = true }
                }
                if list != self.jobs { self.jobs = list; changed = true }
                if self.reach != .ok { self.reach = .ok; changed = true }
                self.failures = 0
                self.lastSuccess = Date()
                if changed { self.emit() }
            } catch let e as NASError {
                guard client === self.client else { return }
                self.noteFailure(e)
            } catch {
                guard client === self.client else { return }
                self.noteFailure(.unreachable(error.localizedDescription))
            }
        }
    }

    private func noteFailure(_ e: NASError) {
        let new: Reach
        switch e {
        case .unauthorized: new = .unauthorized
        case .unreachable(let m): new = .unreachable(m); failures += 1
        default: new = .unreachable(e.localizedDescription); failures += 1
        }
        if new != reach {
            if case .unauthorized = new { engine?.addLog(.warn, L("NAS 不再接受这台 Mac 的配对，请在设置里重新配对。", "The NAS no longer accepts this Mac's pairing. Pair again in Settings.")) }
            reach = new
            emit()
        }
        if new != .unauthorized { NASRoutes.shared.currentRouteFailed() }
    }

    /// Keep the NAS's name / version in the pairing file so Settings can show them while it's offline
    private func rememberServer(_ st: NASStatus) {
        guard var p = pairing, p.hostname != st.hostname || p.version != st.version else { return }
        p.hostname = st.hostname.isEmpty ? p.hostname : st.hostname
        p.version = st.version.isEmpty ? p.version : st.version
        pairing = p
        try? p.save()
    }

    // MARK: Pairing

    /// `POST /api/pair/claim` with the code shown on the NAS page → device token, saved (0600) in the data folder.
    /// The very first request makes macOS ask whether Gigaferry may use the local network, and fails while the question
    /// is open: `waiting` is called once then, and the request is repeated until the answer is there (`patience` s).
    func pair(address raw: String, code rawCode: String, patience: TimeInterval = 45, waiting: (() -> Void)? = nil) async throws {
        guard let base = NASAddress.normalize(raw) else { throw NASError.badAddress }
        guard let code = NASAddress.normalizeCode(rawCode) else { throw NASError.badCode }
        let name = await Task.detached { NASAddress.deviceName() }.value
        let c = NASClient(base: base, token: nil, timeout: 15)
        let start = Date()
        var told = false
        var claim: NASClaim?
        while claim == nil {
            do { claim = try await c.claim(code: code, deviceName: name) } catch NASError.localNetworkBlocked where Date().timeIntervalSince(start) < patience {
                if !told { told = true; waiting?() }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        guard let claim else { throw NASError.badResponse(0) }
        guard !claim.token.isEmpty else { throw NASError.badResponse(200) }
        let p = NASPairing(address: base.absoluteString, token: claim.token, deviceName: name,
                           hostname: claim.hostname, version: claim.version, deviceID: claim.deviceID, pairedAt: Date())
        try p.save()
        pairing = p
        jobs = []; remotes = []; remotesLoaded = false; status = nil
        reach = .ok; failures = 0
        makeClient()
        engine?.addLog(.success, L("已和 NAS 配对：", "Paired with NAS: ") + (claim.hostname ?? base.host ?? base.absoluteString))
        Prefs.set(base.absoluteString, forKey: "cf.nas.lastAddress")
        emit()
        schedule(after: 0.1)
        NASRoutes.shared.reset()
        NASRoutes.shared.refresh()       // the NAS may have a faster address than the one typed in
    }

    /// Forget the token on this Mac, and (best effort, when the NAS answers) remove this Mac from the NAS's
    /// Paired Macs with its own token. If the NAS can't be reached it keeps listing the Mac until removed there.
    func disconnect() {
        let name = hostname
        if let c = client, let id = pairing?.deviceID, !demo {
            Task { @MainActor [weak self] in
                do { try await c.send("DELETE", "pair/devices/\(NASClient.encode(id))") }
                catch {
                    let why = error.localizedDescription
                    self?.engine?.addLog(.info, L("NAS 那边没有移除这台 Mac（\(why)），可以在 NAS 网页的「设置 → 已配对的 Mac」里移除。",
                                                  "The NAS didn't remove this Mac (\(why)); you can remove it on the NAS page under Settings → Paired Macs."))
                }
            }
        }
        timer?.invalidate(); timer = nil
        NASPairing.delete()
        pairing = nil; client = nil
        jobs = []; remotes = []; remotesLoaded = false; status = nil
        reach = .unknown; failures = 0
        NASRoutes.shared.reset()
        engine?.addLog(.info, L("已断开 NAS：", "Disconnected from NAS: ") + name)
        emit()
    }

    var lastAddress: String { Prefs.string(forKey: "cf.nas.lastAddress") ?? "" }

    // MARK: Accounts (hand over the Google connection)

    /// The NAS remote that stands for a Mac location: same remote name, else the same Google account (email)
    func nasRemote(forMac spec: String) -> NASRemote? {
        let base = RemoteSpec.base(spec)
        if let r = remotes.first(where: { $0.name == base }) { return r }
        if let email = engine?.accountEmail(for: base)?.lowercased(), !email.isEmpty {
            return remotes.first { $0.account?.lowercased() == email }
        }
        return nil
    }

    /// Fresh account list (the download sheet checks before sending a job)
    @discardableResult
    func reloadRemotes() async -> Bool {
        guard let client else { return false }
        guard let rs = try? await client.remotes() else { return false }
        lastRemotesAt = Date()
        if rs != remotes || !remotesLoaded { remotes = rs; remotesLoaded = true; emit() }
        return true
    }

    /// Keys of a Drive section the NAS needs (DESIGN.md `/api/remotes/import`); nothing else leaves the Mac
    static let importKeys = ["type", "scope", "token", "client_id", "client_secret", "team_drive", "root_folder_id"]

    /// Copy this Mac's sign-in for `remote` (an rclone remote name) to the NAS: read the section from the Mac's own
    /// rclone engine (`config/get`) and `POST /api/remotes/import`. Token values are never logged.
    func sendAccount(remote spec: String) async throws -> NASRemote {
        guard let client else { throw NASError.notPaired }
        let name = RemoteSpec.base(spec)
        guard let rc = engine?.client, let cfg = try? await rc.call("config/get", ["name": name]),
              let type = cfg["type"] as? String else {
            throw NASError.server(code: "not_found", message: L("在这台 Mac 上找不到「\(name)」。", "Couldn't find “\(name)” on this Mac."), status: 0)
        }
        guard type == "drive" else {
            throw NASError.server(code: "bad_type", message: L("只能把 Google Drive 账号发送到 NAS。", "Only Google Drive accounts can be sent to the NAS."), status: 0)
        }
        var out: [String: Any] = [:]
        for k in Self.importKeys { if let v = cfg[k] as? String, !v.isEmpty { out[k] = v } }
        out["type"] = type
        let r = try await client.importRemote(name: name, config: out, account: engine?.accountEmail(for: name))
        engine?.addLog(.success, L("已把「\(engine?.displayName(forRemote: name) ?? name)」的登录发送到 NAS", "Sent the sign-in for “\(engine?.displayName(forRemote: name) ?? name)” to the NAS"))
        lastRemotesAt = .distantPast
        await reloadRemotes()
        if !remotes.contains(where: { $0.name == r.name }) { remotes.append(r); remotesLoaded = true; emit() }
        return r
    }

    // MARK: NAS folders

    func listLocal(_ path: String) async throws -> NASListing {
        guard let client else { throw NASError.notPaired }
        return try await client.browseLocal(path)
    }
    func mkdir(_ path: String) async throws {
        guard let client else { throw NASError.notPaired }
        try await client.mkdir(path)
    }
    /// The NAS's top folders (absolute paths): from /api/status, else the root listing
    func roots() async throws -> [String] {
        guard let client else { throw NASError.notPaired }
        if let st = try? await client.status() {
            status = st; lastStatusAt = Date()
            if !st.roots.isEmpty { return st.roots }
        }
        // Empty path: one root → that root's own listing (path = the root); several → one entry per root
        let l = try await client.browseLocal("")
        if l.path.hasPrefix("/") { return [l.path] }
        return l.entries.filter(\.isDir).compactMap { e in
            if let p = e.path, p.hasPrefix("/") { return p }
            return e.name.hasPrefix("/") ? e.name : nil
        }
    }

    static let lastFolderKey = "cf.nas.lastFolder"
    var lastFolder: String? {
        get { Prefs.string(forKey: Self.lastFolderKey) }
        set { Prefs.set(newValue, forKey: Self.lastFolderKey) }
    }

    // MARK: Jobs

    /// The cloud side of a job for a Mac location spec ("gdrive", "gdrive,team_drive=X", "gdrive,shared_with_me=true")
    func endpoint(spec: String, path: String, nasRemote: String) -> NASEndpoint {
        var e = NASEndpoint.remote(nasRemote, path: path)
        if let id = RemoteSpec.teamDrive(spec) { e.drive = id }
        if RemoteSpec.param("shared_with_me", in: spec) == "true" { e.sharedWithMe = true }
        return e
    }

    /// "Download to NAS…": selected cloud items (all inside `spec`) → one NAS folder. The NAS copies named items
    /// (files or whole folders) from the folder they're in, each under its own name, so one job per parent folder
    /// (normally one job for the whole selection) — like a Finder copy (gigaferry-nas docs/API-NOTES.md).
    func download(spec: String, items: [(path: String, isDir: Bool)], into folder: String, move: Bool = false) async throws -> [NASJob] {
        guard let client else { throw NASError.notPaired }
        guard let nas = nasRemote(forMac: spec) else {
            throw NASError.server(code: "remote_missing", message: L("NAS 还没有这个 Google 账号。", "The NAS doesn't have this Google account yet."), status: 0)
        }
        var made: [NASJob] = []
        for p in Self.downloadPlan(items: items.map(\.path), into: folder) {
            var opts: [String: Any] = ["files": p.files]
            if move { opts["move"] = true }
            let j = try await client.createJob(kind: "download", src: endpoint(spec: spec, path: p.src, nasRemote: nas.name),
                                               dst: .local(p.dst), options: opts)
            made.append(j)
        }
        lastFolder = folder
        engine?.addLog(.info, L("已发送 \(made.count) 个下载任务到 NAS → ", "Sent \(made.count) download task(s) to the NAS → ") + folder)
        refreshNow()
        return made
    }

    /// NAS items (absolute paths) → a cloud folder: the NAS uploads them itself (one job per parent folder).
    /// `move`: the NAS checks the copy, then moves the originals to its _Gigaferry-trash.
    func upload(paths: [String], toSpec spec: String, folder: String, move: Bool = false) async throws -> [NASJob] {
        guard let client else { throw NASError.notPaired }
        guard let nas = nasRemote(forMac: spec) else {
            throw NASError.server(code: "remote_missing", message: L("NAS 还没有这个 Google 账号。先在「设置 → Gigaferry NAS」里把账号发送到 NAS。",
                                                                   "The NAS doesn't have this Google account yet. Send it to the NAS first in Settings → Gigaferry NAS."), status: 0)
        }
        var made: [NASJob] = []
        for p in Self.downloadPlan(items: paths, into: folder) {
            var opts: [String: Any] = ["files": p.files]
            if move { opts["move"] = true }
            let src = p.src.hasPrefix("/") ? p.src : "/" + p.src
            made.append(try await client.createJob(kind: "upload", src: .local(src), dst: endpoint(spec: spec, path: folder, nasRemote: nas.name), options: opts))
        }
        engine?.addLog(.info, L("已发送 \(made.count) 个上传任务到 NAS → ", "Sent \(made.count) upload task(s) to the NAS → ") + spec + ":" + folder)
        refreshNow()
        return made
    }

    struct PlannedJob: Equatable { var src: String; var dst: String; var files: [String] }

    /// Pure: how a selection turns into NAS jobs — one per parent folder, the selected names as `files`
    /// (covered by the self-test)
    static func downloadPlan(items: [String], into folder: String) -> [PlannedJob] {
        var groups: [String: [String]] = [:]
        var order: [String] = []
        for p in items {
            let trimmed = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty else { continue }
            let par = (trimmed as NSString).deletingLastPathComponent
            let name = (trimmed as NSString).lastPathComponent
            if groups[par] == nil { order.append(par) }
            if !(groups[par]?.contains(name) ?? false) { groups[par, default: []].append(name) }
        }
        return order.map { PlannedJob(src: $0, dst: folder, files: groups[$0] ?? []) }
    }

    enum JobAction: String { case pause, resume, cancel, retry }

    func perform(_ action: JobAction, _ id: String) {
        guard let client else { return }
        Task { @MainActor in
            do {
                let j = try await Self.retryingBadState { try await client.jobAction(id, action.rawValue) }
                if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i] = j; self.emit() }
            } catch {
                self.engine?.addLog(.warn, L("NAS 任务操作失败：", "NAS task action failed: ") + error.localizedDescription)
            }
            self.refreshNow()
        }
    }

    func remove(_ id: String) {
        guard let client else { return }
        Task { @MainActor in
            do {
                try await Self.retryingBadState { try await client.deleteJob(id) }
                self.jobs.removeAll { $0.id == id }; self.emit()
            } catch {
                self.engine?.addLog(.warn, L("NAS 任务操作失败：", "NAS task action failed: ") + error.localizedDescription)
            }
            self.refreshNow()
        }
    }

    /// A job that was just canceled / paused can say "canceled" while its transfer is still winding down; the NAS
    /// then answers 409 bad_state for a moment. Try again a few times before giving up.
    static func retryingBadState<T>(_ op: () async throws -> T) async throws -> T {
        var tries = 0
        while true {
            do { return try await op() } catch let e as NASError where e.code == "bad_state" && tries < 4 {
                tries += 1
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }
    }

    func clearFinished() {
        guard let client else { return }
        Task { @MainActor in
            try? await client.clearJobs()
            self.jobs.removeAll { $0.state == .done || $0.state == .canceled }; self.emit()
            self.refreshNow()
        }
    }

    /// The NAS web page in the default browser
    func openInBrowser() {
        guard let u = pairing?.url else { return }
        NSWorkspace.shared.open(u)
    }

    // MARK: Test / snapshot hooks

    /// Snapshot data: a paired NAS with a few jobs in every state. Nothing is saved, nothing is fetched.
    private func loadDemo() {
        demo = true
        pairing = NASPairing(address: "http://192.168.77.1:8686", token: "demo", deviceName: "Studio Mac",
                             hostname: "studio-nas", version: "0.1.0", deviceID: "demo", pairedAt: Date().addingTimeInterval(-86400 * 3))
        status = NASStatus(version: "0.1.0", rclone: "v1.74.3", hostname: "studio-nas", roots: ["/nas/HDD Tank", "/nas/SSD Cache"])
        reach = .ok
        lastSuccess = Date()
        let names = (engine?.googleAccounts ?? []).map(\.name)
        remotes = names.prefix(1).map { NASRemote(name: $0, type: "drive", account: engine?.accountEmail(for: $0)) }
        remotesLoaded = true
        jobs = Self.demoJobs()
        emit()
    }

    static func demoJobs() -> [NASJob] {
        let now = Date()
        let iso = ISO8601DateFormatter()
        func t(_ s: Double) -> String { iso.string(from: now.addingTimeInterval(s)) }
        let raw: [[String: Any]] = [
            ["id": "j_demo00001", "kind": "download", "title": "2026.11.25 Brand Film → HDD Tank/Footage", "state": "running",
             "src": ["type": "remote", "remote": "gdrive", "path": "Gigaferry-Backup/2026.11.25 Brand Film"],
             "dst": ["type": "local", "path": "/nas/HDD Tank/Footage/2026.11.25 Brand Film"],
             "createdAt": t(-900), "startedAt": t(-840), "origin": "mac", "deviceName": "Studio Mac", "attempts": 1,
             "progress": ["bytes": 184_300_000_000, "totalBytes": 412_600_000_000, "files": 512, "totalFiles": 1288,
                          "speed": 112_400_000, "eta": 2031, "errors": 0, "checks": 0, "listing": false,
                          "transferring": [["name": "Cam A/C0042.MP4", "bytes": 3_100_000_000, "size": 8_400_000_000, "speed": 56_000_000]]]],
            ["id": "j_demo00002", "kind": "download", "title": "Interview_Final.mov → HDD Tank/Masters", "state": "queued",
             "src": ["type": "remote", "remote": "gdrive", "path": "Exports"], "dst": ["type": "local", "path": "/nas/HDD Tank/Masters"],
             "options": ["files": ["Interview_Final.mov"]], "createdAt": t(-600), "origin": "mac", "attempts": 0,
             "progress": ["bytes": 0, "totalBytes": 0, "listing": false]],
            ["id": "j_demo00003", "kind": "download", "title": "Selects → SSD Cache/Selects", "state": "waiting",
             "src": ["type": "remote", "remote": "gdrive", "path": "Selects"], "dst": ["type": "local", "path": "/nas/SSD Cache/Selects"],
             "createdAt": t(-3000), "startedAt": t(-2900), "retryAt": t(480), "origin": "web", "attempts": 2,
             "error": ["code": "network", "message": "Lost the connection to Google Drive.", "hint": "Gigaferry retries by itself."],
             "progress": ["bytes": 2_100_000_000, "totalBytes": 9_800_000_000, "files": 40, "totalFiles": 212]],
            ["id": "j_demo00004", "kind": "download", "title": "2026.11.20 Wedding → HDD Tank/Footage", "state": "done",
             "src": ["type": "remote", "remote": "gdrive", "path": "Gigaferry-Backup/2026.11.20 Wedding"],
             "dst": ["type": "local", "path": "/nas/HDD Tank/Footage/2026.11.20 Wedding"],
             "createdAt": t(-90000), "startedAt": t(-89000), "finishedAt": t(-84600), "origin": "mac", "attempts": 1,
             "verify": ["state": "ok", "missing": 0, "differ": 0],
             "progress": ["bytes": 486_200_000_000, "totalBytes": 486_200_000_000, "files": 2114, "totalFiles": 2114]],
            ["id": "j_demo00005", "kind": "download", "title": "Archive 2024 → HDD Tank/Archive", "state": "failed",
             "src": ["type": "remote", "remote": "gdrive", "path": "Archive 2024"], "dst": ["type": "local", "path": "/nas/HDD Tank/Archive"],
             "createdAt": t(-7200), "startedAt": t(-7100), "finishedAt": t(-6000), "origin": "mac", "attempts": 3,
             "error": ["code": "disk_full", "message": "The NAS folder is full.", "hint": "Free up space on HDD Tank, then retry."],
             "progress": ["bytes": 1_200_000_000_000, "totalBytes": 1_900_000_000_000, "files": 8000, "totalFiles": 12000]],
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: raw) else { return [] }
        return (try? JSONDecoder().decode([NASJob].self, from: d)) ?? []
    }

    /// Self-test: forget everything in memory (the pairing file is handled by the caller)
    func testReset() {
        timer?.invalidate(); timer = nil
        pairing = NASPairing.load(); makeClient()
        jobs = []; remotes = []; remotesLoaded = false; status = nil; reach = .unknown; failures = 0
    }
    var testClient: NASClient? { client }
    /// The paired NAS's API (nil when not paired)
    var apiClient: NASClient? { client }
}
