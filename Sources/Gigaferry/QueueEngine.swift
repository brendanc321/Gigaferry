import Foundation
import Combine
import AppKit
import UserNotifications
import ServiceManagement

struct PersistState: Codable {
    var settings: TransferSettings
    var jobs: [TransferJob]
    var selectedPresetID: String
    var defaultDestRemote: String?
    var defaultDestPath: String
    // v1.1（可选字段，兼容旧版）
    var dailyCapUntil: Date? = nil
    var dailyUploads: [String: Int64]? = nil
    // v1.4
    var globalPaused: Bool? = nil
    var pausedUntil: Date? = nil
    var speedLimitMBps: Double? = nil
    var storageFullSince: Date? = nil
    // v1.4: rolling-24 h cap meter per remote, per-remote cap pauses, last run summary (QueueLive.swift)
    var live: LivePersist? = nil
}

struct LogEntry: Identifiable {
    enum Level: String { case info, warn, error, success
        var color: NSColor {
            switch self { case .info: return .secondaryLabelColor; case .warn: return .systemOrange
            case .error: return .systemRed; case .success: return .systemGreen }
        }
        var tag: String {
            switch self {
            case .info: return L("信息", "INFO")
            case .warn: return L("警告", "WARN")
            case .error: return L("错误", "ERROR")
            case .success: return L("成功", "OK")
            }
        }
    }
    let id = UUID()
    let time: Date
    let level: Level
    let message: String
}

enum AppInfo {
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.3.1"
    }
}

@MainActor
final class QueueEngine: ObservableObject {
    // MARK: 界面刷新节拍
    /// 一次进度轮询会改十几个 @Published 属性，每改一个就发一次 objectWillChange；以前每个页面都直接订阅它，
    /// 队列一长（几百个任务）主线程就被重复重建界面占满 → 卡死。界面统一订阅 uiChange：
    /// 合并成最多每 0.25 秒一次，并且总在数据改完之后才通知。只在默认 RunLoop 模式下触发，
    /// 所以菜单/弹出框打开时不会在底下重建界面（和以前 receive(on: RunLoop.main) 的行为一致）。
    private let uiSubject = PassthroughSubject<Void, Never>()
    private var uiHook: AnyCancellable?
    private var uiPending = false
    private var uiLastFire: TimeInterval = 0
    var uiChange: AnyPublisher<Void, Never> {
        if uiHook == nil { uiHook = objectWillChange.sink { [weak self] _ in self?.scheduleUIChange() } }
        return uiSubject.eraseToAnyPublisher()
    }
    private func scheduleUIChange() {
        guard !uiPending else { return }
        uiPending = true
        let wait = max(0, 0.25 - (ProcessInfo.processInfo.systemUptime - uiLastFire))
        let t = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.uiPending = false
                self.uiLastFire = ProcessInfo.processInfo.systemUptime
                self.uiSubject.send()
            }
        }
        RunLoop.main.add(t, forMode: .default)
    }

    // 引擎状态
    @Published var status: String = L("未启动", "Not started")
    @Published var ready: Bool = false
    @Published var rclonePath: String? = nil
    @Published var rcloneVersion: String = ""
    @Published var lastError: String? = nil
    /// 网盘授权失效（令牌过期 / 共享 key 被停用）时的提示，传输页会显示横幅
    @Published var authProblem: String? = nil

    // 日志
    @Published var log: [LogEntry] = []
    @Published var debugLogging: Bool = false

    // App 行为偏好（存 UserDefaults，可在设置里开关）
    @Published var autoDetectVolumes: Bool = QueueEngine.pref("cf.autoDetect", true) {
        didSet { Prefs.set(autoDetectVolumes, forKey: "cf.autoDetect"); if !autoDetectVolumes { newlyMounted = nil } }
    }
    @Published var keepAwakeEnabled: Bool = QueueEngine.pref("cf.keepAwake", true) {
        didSet { Prefs.set(keepAwakeEnabled, forKey: "cf.keepAwake"); updateKeepAwake() }
    }
    @Published var notificationsEnabled: Bool = QueueEngine.pref("cf.notify", true) {
        didSet { Prefs.set(notificationsEnabled, forKey: "cf.notify") }
    }
    /// 储存卡备份到「卡名_日期」文件夹（防止不同卡里的同名照片 IMG_0001 互相覆盖）
    @Published var datedCardFolders: Bool = QueueEngine.pref("cf.datedCardFolders", true) {
        didSet { Prefs.set(datedCardFolders, forKey: "cf.datedCardFolders") }
    }
    /// 上传完成后自动核对一遍（只比对文件清单和大小，很快）
    @Published var autoVerify: Bool = QueueEngine.pref("cf.autoVerify", true) {
        didSet { Prefs.set(autoVerify, forKey: "cf.autoVerify") }
    }
    /// 网络等临时错误自动重试（2 分钟、10 分钟、30 分钟后各一次）
    @Published var autoRetryEnabled: Bool = QueueEngine.pref("cf.autoRetry", true) {
        didSet { Prefs.set(autoRetryEnabled, forKey: "cf.autoRetry") }
    }
    private static func pref(_ key: String, _ def: Bool) -> Bool {
        (Prefs.object(forKey: key) as? Bool) ?? def
    }

    private(set) var configPath: String? = nil
    var logFileURL: URL { AppPaths.supportDir.appendingPathComponent("rcd.log") }

    // 数据
    @Published var jobs: [TransferJob] = []
    @Published var history: [TransferJob] = []
    @Published var remotes: [Remote] = []
    @Published var quotas: [String: RemoteQuota] = [:]

    // 配置（应用于新任务）
    @Published var settings: TransferSettings = Preset.default.settings
    @Published var selectedPresetID: String = Preset.default.id
    @Published var globalPaused: Bool = false

    // 遥测（会话累计 + 速度历史，供 sparkline）
    @Published var speedHistory: [Double] = []
    @Published var sessionBytes: Int64 = 0
    @Published var peakSpeed: Double = 0
    /// 实时文件遥测（当前任务）：正在传的文件、刚传完的文件、本轮已运行秒数
    @Published var liveFiles: [LiveFile] = []
    @Published var recentDone: [DoneFile] = []
    @Published var liveElapsed: Double = 0
    private var pollCount = 0
    // v1.4 live state (QueueLive.swift): bytes written per remote in hourly buckets (rolling-24 h daily-cap meter),
    // daily-cap pauses per remote, the last run's summary, and what the user has already seen.
    @Published var capUsage: [String: [String: Int64]] = [:]
    @Published var capPausedUntil: [String: Date] = [:]
    @Published var lastRun: RunSummary? = nil
    @Published var lastRunDismissed = false
    @Published var failuresSeenAt: Date? = nil
    @Published var summarySeenAt: Date? = nil
    var live = LiveTracker()
    private func recordSample(_ speed: Double) {
        speedHistory.append(speed)
        if speedHistory.count > 300 { speedHistory.removeFirst(speedHistory.count - 300) }
        if speed > peakSpeed { peakSpeed = speed }
        noteSpeedSample()   // run-scoped avg / peak (QueueLive.swift)
    }

    // 默认目的地（新任务预填）
    @Published var defaultDestRemote: String? = nil
    /// New installs only: an existing state.json always carries its own value (including a folder named before the rename), which is kept.
    @Published var defaultDestPath: String = "Gigaferry-Backup"

    // Daily-cap pause: now per remote (capPausedUntil); `dailyCapUntil` is a computed view in QueueLive.swift.

    // v1.4 job safety (see JobSafety.swift / Bandwidth.swift)
    let runtime = JobRuntime()
    /// "Pause for 1 hour" / "Pause until 23:00": the queue resumes by itself at this time.
    @Published var pausedUntil: Date? = nil
    /// Speed menu cap in decimal MB/s (nil = full speed / Settings timetable).
    @Published var speedLimitMBps: Double? = nil
    /// Cloud storage full: account-level stop (like the daily cap) until the user resumes.
    @Published var storageFullSince: Date? = nil

    private var daemon: RcloneDaemon?
    var client: RCClient? { daemon?.client }
    var engineAlive: Bool { daemon?.isRunning ?? false }   // v1.4: checks wait for a restarted engine instead of failing
    private var runLoopTask: Task<Void, Never>?
    private var sleepAssertion: NSObjectProtocol?
    private var saveThrottle: Task<Void, Never>?
    private var historySaveThrottle: Task<Void, Never>?
    var runStartedAt: [UUID: Date] = [:]
    private var restarting = false
    private var nextRestartAttempt: Date? = nil
    private var stateLoaded = false
    private var eventsHandle: FileHandle?

    var totalRAMBytes: Int64 { Int64(ProcessInfo.processInfo.physicalMemory) }

    // MARK: - 计算属性

    var activeJob: TransferJob? { jobs.first { $0.status == .running } }
    var queuedCount: Int { jobs.filter { $0.status == .queued }.count }
    var pendingBytes: Int64 { jobs.filter { !$0.status.isTerminal }.reduce(0) { $0 + max($1.totalBytes - $1.bytes, 0) } }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    static func dayKey(_ d: Date) -> String { dayFormatter.string(from: d) }

    // MARK: - 启动

    /// 读取上次保存的队列/设置（可被重复调用，只执行一次）
    func loadIfNeeded() {
        guard !stateLoaded else { return }
        stateLoaded = true
        load()
        loadHistory()
    }

    func bootstrap() async {
        openEventsLog()
        loadIfNeeded()
        addLog(.info, "Gigaferry \(AppInfo.version) " + L("启动，正在查找 rclone…", "starting, locating rclone…"))
        status = L("正在查找 rclone…", "Locating rclone…")
        guard let path = RcloneLocator.find() else {
            status = L("未找到 rclone", "rclone not found")
            lastError = RcloneError.notFound.localizedDescription
            addLog(.error, L("未找到 rclone 可执行文件", "rclone executable not found"))
            return
        }
        rclonePath = path
        addLog(.info, L("使用 rclone：", "Using rclone: ") + path)
        let cfg = RcloneLocator.configFilePath(rclonePath: path)
        configPath = cfg
        addLog(.info, L("配置文件：", "Config file: ") + cfg)
        let orphans = RcloneDaemon.killOrphans(configPath: cfg)
        if orphans > 0 {
            addLog(.warn, L("已清理 \(orphans) 个上次遗留的后台进程（防止和新任务重复上传）",
                            "Cleaned up \(orphans) leftover engine process(es) from a previous run (prevents duplicate uploads)"))
        }
        status = L("正在启动后台服务…", "Starting engine…")
        let d = RcloneDaemon(rclonePath: path, configPath: cfg)
        d.extraArgs = daemonExtraArgs()
        do {
            try await d.start()
            self.daemon = d
            self.ready = true
            self.status = L("就绪", "Ready")
            self.lastError = nil
            addLog(.success, L("后台服务已就绪", "Engine ready") + " (127.0.0.1:\(d.port))")
            if let v = try? await d.client?.call("core/version"), let ver = v["version"] as? String {
                rcloneVersion = ver.replacingOccurrences(of: "v", with: "")
            }
            setupNotifications()
            await refreshRemotes()
            if ProcessInfo.processInfo.environment["GIGAFERRY_DEMO"] != nil {
                injectDemoData()   // 只用于界面截图：假数据，不启动传输循环
            } else {
                startRunLoop()
            }
            startVolumeWatch()
            if ProcessInfo.processInfo.environment["GIGAFERRY_DEMO"] == nil {
                startNetworkMonitor()
                applyBandwidthIfNeeded(force: true)
                resumePendingVerifies()   // checks interrupted by a quit / crash, or waiting for a card
            }
            if let r = ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_LIVE"] {
                await runLiveSelfTest(remote: r)   // exits the process
            }
            if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST"] != nil {
                await runSelfTest()
            }
        } catch {
            self.status = L("启动失败", "Start failed")
            self.lastError = error.localizedDescription
            addLog(.error, L("后台服务启动失败：", "Engine failed to start: ") + error.localizedDescription)
        }
    }

    /// 用两个假的 drive 配置项（假令牌）测试：新凭据换进原网盘 / 测试不通过时自动还原 / 临时项被清理 / 有备份。
    private func runSwapSelfTest(err: (String) -> Void) async {
        guard let client else { err("SWAP_FAIL no client\n"); return }
        func tok(_ s: String) -> String { "{\"access_token\":\"\(s)\",\"token_type\":\"Bearer\",\"refresh_token\":\"\(s)R\",\"expiry\":\"2026-01-01T00:00:00Z\"}" }
        let name = "swaptest", temp = "swaptest" + Self.pendingSuffix
        // 原网盘：公用通道（无 client_id）
        runRcloneConfig(["config", "create", name, "drive", "scope=drive", "token=\(tok("OLD"))", "config_refresh_token=false", "--non-interactive"])
        // 临时项：模拟浏览器授权完成（由另一个进程写入，检验后台服务能读到）
        runRcloneConfig(["config", "create", temp, "drive", "scope=drive", "client_id=123456789-selftest.apps.googleusercontent.com",
                         "client_secret=GOCSPX-selftest-secret", "token=\(tok("NEW"))", "config_refresh_token=false", "--non-interactive"])
        await refreshRemotes()
        let hidden = !remotes.contains { $0.name == temp }
        // 1) 测试不通过 → 必须还原
        let r1 = await swapRemoteCredentials(from: temp, into: name, verify: { _ in (false, "fake fail") })
        let afterFail = (try? await client.call("config/get", ["name": name])) ?? [:]
        let restored = !r1 && (afterFail["token"] as? String) == tok("OLD") && ((afterFail["client_id"] as? String) ?? "").isEmpty
        // 2) 测试通过 → 换成新凭据，临时项删除
        runRcloneConfig(["config", "create", temp, "drive", "scope=drive", "client_id=123456789-selftest.apps.googleusercontent.com",
                         "client_secret=GOCSPX-selftest-secret", "token=\(tok("NEW"))", "config_refresh_token=false", "--non-interactive"])
        let r2 = await swapRemoteCredentials(from: temp, into: name, verify: { _ in (true, "fake ok") })
        let after = (try? await client.call("config/get", ["name": name])) ?? [:]
        let tempGone = ((try? await client.call("config/get", ["name": temp])) ?? [:])["type"] == nil
        await refreshRemotes()
        let own = remote(named: name)?.usesOwnClient == true
        let swapped = r2 && (after["token"] as? String) == tok("NEW") && (after["client_secret"] as? String) == "GOCSPX-selftest-secret"
        let backups = (try? FileManager.default.contentsOfDirectory(atPath: AppPaths.supportDir.appendingPathComponent("rclone-config-backups").path))?.count ?? 0
        // 3) 正在传输时拒绝切换
        let fakeJob = TransferJob(sourceFs: "/tmp/x", sourceLabel: "__selftest_busy__", destFs: "\(name):x", destLabel: "x", direction: .upload, presetName: "test", settings: settings)
        jobs.append(fakeJob)
        if let i = jobs.firstIndex(where: { $0.id == fakeJob.id }) { jobs[i].status = .running }
        let blocked = activeJob(using: name) != nil
        jobs.removeAll { $0.id == fakeJob.id }
        runRcloneConfig(["config", "delete", name])
        let line = "restoredOnFail=\(restored) swapped=\(swapped) tempRemoved=\(tempGone) tempHidden=\(hidden) badge=\(own) backups=\(backups) busyBlocked=\(blocked)"
        err((restored && swapped && tempGone && hidden && own && backups > 0 && blocked ? "SWAP_OK " : "SWAP_FAIL ") + line + "\n")
    }

    /// 界面截图用的演示数据（GIGAFERRY_DEMO=1）。不会写入磁盘，也不会启动任何传输。
    private func injectDemoData() {
        stateLoaded = false   // 阻止 save() 落盘
        let now = Date()
        func job(_ src: String, _ label: String, _ dst: String, _ st: JobStatus, total: Int64, done: Int64,
                 files: Int, filesDone: Int, speed: Double = 0, ago: Double = 0, vol: String? = nil, verified: Bool = false,
                 err: String? = nil, note: String? = nil) -> TransferJob {
            var j = TransferJob(sourceFs: src, sourceLabel: label, destFs: dst, destLabel: dst,
                                direction: .upload, presetName: "balanced", settings: settings)
            j.status = st; j.totalBytes = total; j.bytes = done; j.totalTransfers = files; j.transfersDone = filesDone
            j.speed = speed; j.etaSeconds = speed > 0 ? Int(Double(total - done) / speed) : nil
            j.volumeName = vol; j.verified = verified; j.error = err; j.verifyNote = note
            j.startedAt = now.addingTimeInterval(-ago - 3600); j.finishedAt = st.isFinal ? now.addingTimeInterval(-ago) : nil
            j.activeSeconds = st.isFinal ? 3400 : nil
            return j
        }
        let r = defaultDestRemote ?? "gdrive"
        jobs = [
            job("/Volumes/EOS_DIGITAL", "EOS_DIGITAL", "\(r):Gigaferry-Backup/EOS_DIGITAL_2026-11-22", .running,
                total: 238_400_000_000, done: 97_300_000_000, files: 4128, filesDone: 1702, speed: 104_000_000, vol: "EOS_DIGITAL"),
            job("/Volumes/A002", "A002", "\(r):Gigaferry-Backup/A002_2026-11-22", .queued, total: 0, done: 0, files: 0, filesDone: 0, vol: "A002"),
            job("/Users/demo/Movies/Interview_Final.mov", "Interview_Final.mov", "\(r):Gigaferry-Backup", .paused,
                total: 412_000_000_000, done: 61_000_000_000, files: 1, filesDone: 0),
            job("/Volumes/SD_CARD", "SD_CARD", "\(r):Gigaferry-Backup/SD_CARD_2026-11-21", .completed,
                total: 61_200_000_000, done: 61_200_000_000, files: 1312, filesDone: 1312, ago: 5400, vol: "SD_CARD", verified: true,
                note: "✓ 1312 " + L("个文件全部一致", "files match") + " · " + L("快速核对", "quick check")),
        ]
        var h: [TransferJob] = []
        let names = ["SD_CARD", "EOS_DIGITAL", "A001", "Untitled", "DJI_MINI", "EOS_DIGITAL", "A003"]
        for (i, n) in names.enumerated() {
            let t: Int64 = Int64(20 + i * 37) * 1_000_000_000
            let failed = i == 3
            let files = 300 + i * 211
            let dst = "\(r):Gigaferry-Backup/\(n)_2026-11-\(21 - i)"
            let ago: Double = Double(i) * 86_400 + 5400
            let e: String? = failed ? L("储存卡被拔出", "Card was unplugged") : nil
            h.append(job("/Volumes/\(n)", n, dst, failed ? .failed : .completed,
                         total: t, done: failed ? t / 3 : t, files: files, filesDone: failed ? 120 : files,
                         ago: ago, vol: n, verified: !failed, err: e))
        }
        history = h
        quotas[r] = RemoteQuota(total: 5_000_000_000_000, used: 2_140_000_000_000, free: 2_860_000_000_000, trashed: 0)
        var sp: [Double] = []
        for i in 0..<180 {
            let wave: Double = 25_000_000 * sin(Double(i) / 7)
            let jitter: Double = Double((i * 7919) % 13) * 1_000_000
            sp.append(85_000_000 + wave + jitter)
        }
        speedHistory = sp
        liveFiles = [
            LiveFile(name: "DCIM/100CANON/IMG_4821.CR3", size: 48_200_000, bytes: 31_100_000, percent: 64, speed: 21_400_000, speedAvg: 19_800_000, eta: 1),
            LiveFile(name: "DCIM/100CANON/IMG_4822.CR3", size: 47_900_000, bytes: 9_300_000, percent: 19, speed: 18_900_000, speedAvg: 18_100_000, eta: 2),
            LiveFile(name: "PRIVATE/M4ROOT/CLIP/C0042.MP4", size: 18_640_000_000, bytes: 7_210_000_000, percent: 38, speed: 38_600_000, speedAvg: 36_900_000, eta: 296),
            LiveFile(name: "PRIVATE/M4ROOT/CLIP/C0043.MP4", size: 9_120_000_000, bytes: 410_000_000, percent: 4, speed: 25_100_000, speedAvg: 24_000_000, eta: 347),
        ]
        var done: [DoneFile] = []
        for i in 0..<12 {
            let size: Int64 = Int64(45_000_000 + i * 1_300_000)
            let err: String = i == 7 ? "googleapi: Error 403: Rate Limit Exceeded" : ""
            let at: Date = now.addingTimeInterval(-Double(i) * 3.5)
            let secs: Double = 2.1 + Double(i % 3) * 0.4
            done.append(DoneFile(name: "DCIM/100CANON/IMG_48\(20 - i).CR3", size: size, error: err, completedAt: at, seconds: secs))
        }
        recentDone = done
        liveElapsed = 2_741
        sessionBytes = 97_300_000_000
        addCapUsage(remote: r, bytes: 312_000_000_000, at: now.addingTimeInterval(-3 * 3600))
        applyDemoVariant()
        if ProcessInfo.processInfo.environment["GIGAFERRY_DEMO_JOBS"] != nil { injectJobsDemo() }   // v1.4 states for snapshots
    }

    // MARK: - 日志

    private static let fileTimeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    /// 应用事件同时写入 events.log（超过 20MB 自动轮换，保留上一份）——事后能查“昨晚为什么失败”
    private func openEventsLog() {
        let fm = FileManager.default
        let url = AppPaths.eventsLog
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > 20_000_000 {
            let old = url.deletingLastPathComponent().appendingPathComponent("events.1.log")
            try? fm.removeItem(at: old); try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        eventsHandle = try? FileHandle(forWritingTo: url)
        eventsHandle?.seekToEndOfFile()
        eventsHandle?.write(Data("\n===== Gigaferry \(AppInfo.version) · \(Self.fileTimeFmt.string(from: Date())) =====\n".utf8))
    }

    func addLog(_ level: LogEntry.Level, _ message: String) {
        let now = Date()
        log.append(LogEntry(time: now, level: level, message: message))
        if log.count > 3000 { log.removeFirst(log.count - 3000) }
        if let h = eventsHandle {
            h.write(Data("\(Self.fileTimeFmt.string(from: now)) [\(level.rawValue.uppercased())] \(message)\n".utf8))
        }
    }
    func clearLog() { log.removeAll() }

    func setDebugLogging(_ on: Bool) {
        debugLogging = on
        Task { [weak self] in
            _ = try? await self?.daemon?.client?.call("options/set", ["main": ["LogLevel": on ? "DEBUG" : "INFO"]])
            self?.addLog(.info, L("rclone 日志级别切换为 ", "rclone log level set to ") + (on ? "DEBUG" : "INFO"))
        }
    }

    /// 语言切换后刷新动态状态串
    func relocalizeStatus() {
        if ready, lastError == nil { status = L("就绪", "Ready") }
    }

    // MARK: - 自检（只用临时假文件：本地→本地，绝不碰储存卡或网盘）

    private func runSelfTest() async {
        func err(_ s: String) { FileHandle.standardError.write(Data(s.utf8)) }
        func finishTest(_ code: Int32) -> Never { shutdown(); exit(code) }
        // v1.4 two-run persistence test (paused queue / speed cap / pending check survive a relaunch)
        if let m = ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_JOBS"], m.hasPrefix("persist") || m == "legacy" { await runJobsPersistTest(m, err: err); finishTest(0) }
        let fm = FileManager.default
        let base = AppPaths.supportDir.appendingPathComponent("selftest")
        let src = base.appendingPathComponent("card")
        let soloDir = base.appendingPathComponent("solo")
        let dst = base.appendingPathComponent("dst")
        try? fm.removeItem(at: base)
        try? fm.createDirectory(at: src.appendingPathComponent("DCIM"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: src.appendingPathComponent(".Spotlight-V100"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: soloDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let chunk = Data(count: 100_000)
        for i in 0..<12 {
            fm.createFile(atPath: src.appendingPathComponent("DCIM/IMG_\(i).CR3").path, contents: chunk)
        }
        // 储存卡根目录常见的系统垃圾：必须被过滤，也不能让校验误报
        for junk in [".DS_Store", "._IMG_0.CR3", ".Spotlight-V100/store.db", "DCIM/.DS_Store"] {
            fm.createFile(atPath: src.appendingPathComponent(junk).path, contents: Data("junk".utf8))
        }
        fm.createFile(atPath: soloDir.appendingPathComponent("clip.mov").path, contents: Data(count: 300_000))

        let folderDst = dst.appendingPathComponent("card")
        addJob(sourceFs: src.path, sourceLabel: "__selftest__", destFs: folderDst.path, destLabel: "dst", direction: .local)
        let folderID = jobs.last?.id
        addJob(sourceFs: soloDir.appendingPathComponent("clip.mov").path, sourceLabel: "__selftest_file__",
               destFs: dst.appendingPathComponent("single").path, destLabel: "dst", direction: .local)
        let fileID = jobs.last?.id

        var done = false
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let st = [folderID, fileID].map { id in jobs.first(where: { $0.id == id })?.status }
            if st.contains(where: { $0 == .failed || $0 == .waitingRetry }) {
                let e = jobs.filter { $0.id == folderID || $0.id == fileID }.compactMap { $0.error }.joined(separator: " | ")
                err("SELFTEST_FAIL transfer error=\(e)\n"); finishTest(1)
            }
            if st.allSatisfy({ $0 == .completed }) { done = true; break }
        }
        guard done else { err("SELFTEST_TIMEOUT transfer\n"); finishTest(2) }

        let copied = (fm.enumerator(atPath: folderDst.path)?.allObjects as? [String] ?? []).filter {
            var d: ObjCBool = false
            return fm.fileExists(atPath: folderDst.appendingPathComponent($0).path, isDirectory: &d) && !d.boolValue
        }
        let junkLeaked = copied.filter { $0.contains(".DS_Store") || $0.contains(".Spotlight") || ($0 as NSString).lastPathComponent.hasPrefix("._") }
        let soloOK = fm.fileExists(atPath: dst.appendingPathComponent("single/clip.mov").path)
        guard copied.count == 12, junkLeaked.isEmpty, soloOK else {
            err("SELFTEST_FAIL files=\(copied.count) junk=\(junkLeaked) solo=\(soloOK)\n"); finishTest(1)
        }

        // 校验（完整哈希）：两个任务都必须通过（自动校验可能已在跑，等它结束）
        for id in [folderID, fileID].compactMap({ $0 }) {
            for _ in 0..<60 where verifyingJobs.contains(id) { try? await Task.sleep(nanoseconds: 250_000_000) }
            verify(id, full: true)
            for _ in 0..<120 where verifyingJobs.contains(id) { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
        let verified = [folderID, fileID].map { id in jobs.first(where: { $0.id == id })?.verified ?? false }
        guard verified.allSatisfy({ $0 }) else {
            let notes = jobs.compactMap { $0.verifyNote }.joined(separator: " | ")
            err("SELFTEST_FAIL verify=\(verified) notes=\(notes)\n"); finishTest(1)
        }
        let hist = history.filter { $0.id == folderID || $0.id == fileID }.count
        let total = jobs.filter { $0.id == folderID || $0.id == fileID }.reduce(Int64(0)) { $0 + $1.bytes }
        err("SELFTEST_OK bytes=\(total) files=\(copied.count) junkFiltered=4 singleFile=ok verified=2 history=\(hist)\n")
        try? fm.removeItem(at: base)

        let env = ProcessInfo.processInfo.environment
        // 可选：「换成自己的通道」凭据替换测试——只在指向临时配置文件时运行（绝不碰用户真实的 rclone.conf），不联网
        if env["GIGAFERRY_SELFTEST_SWAP"] != nil, let cfg = env["RCLONE_CONFIG"], cfg == configPath,
           !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            await runSwapSelfTest(err: err)
        }

        // Optional: onboarding / Google connection tests (diagnosis mapping, fake rclone sign-ins, Downloads watcher).
        // No network, no OAuth; the sign-in tests only run against a temporary RCLONE_CONFIG.
        await runOnboardingSelfTests(env: env, err: err)

        // 可选：浏览页后台测试（移动 / 重命名 / 在线读取 / 取到本机）——只对临时配置里的 alias 假网盘
        if let r = env["GIGAFERRY_SELFTEST_BROWSE"], let cfg = env["RCLONE_CONFIG"], cfg == configPath,
           !cfg.hasPrefix(NSHomeDirectory() + "/.config"), remote(named: r)?.type == "alias" {
            await runBrowseSelfTest(remote: r, err: err)
        }

        // 可选：假储存卡（磁盘映像）+ 假网盘（本地 alias 远端）测试「卡名_日期」命名、增量复用、自动核对
        if let cards = env["GIGAFERRY_SELFTEST_CARDS"], let remote = env["GIGAFERRY_SELFTEST_REMOTE"] {
            let urls = cards.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
            let before = Set(jobs.map { $0.id })
            addUploadJobs(sources: urls, destRemote: remote, destPath: "Gigaferry-Backup")
            if let first = urls.first { addUploadJobs(sources: [first], destRemote: remote, destPath: "Gigaferry-Backup") }
            let cardJobs = jobs.filter { !before.contains($0.id) }.map { $0.id }
            for _ in 0..<160 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let js = jobs.filter { cardJobs.contains($0.id) }
                if js.allSatisfy({ $0.status == .completed || $0.status == .failed }) && verifyingJobs.isEmpty
                    && js.allSatisfy({ $0.verified || $0.status == .failed }) { break }
            }
            for j in jobs where cardJobs.contains(j.id) {
                err("CARD job=\(j.sourceLabel) dest=\(j.destFs) status=\(j.status.rawValue) files=\(j.transfersDone) verified=\(j.verified) note=\(j.verifyNote ?? "-") err=\(j.error ?? "-")\n")
            }
            for v in externalVolumes { err("CARD volume=\(v.name) uuid=\(v.uuid ?? "-") last=\(lastBackup(of: v)?.destFs ?? "none")\n") }
        }
        // v1.4 job-safety tests (fake local data only): races, verify, bandwidth, error classes, settings, cards
        if env["GIGAFERRY_SELFTEST_JOBS"] != nil { await runJobsSelfTest(err: err) }

        // Optional: card ingest (naming templates, Card 2 collisions, partial selections, a real local→local backup
        // through the import sheet) — only against a temp rclone config with local fake remotes
        if env["GIGAFERRY_SELFTEST_INGEST"] != nil, let cfg = env["RCLONE_CONFIG"], cfg == configPath,
           !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            await runIngestSelfTest(err: err)
        }
        finishTest(0)
    }

    func shutdown() {
        runLoopTask?.cancel()
        if let a = sleepAssertion { ProcessInfo.processInfo.endActivity(a); sleepAssertion = nil }
        for j in jobs where j.status == .running { accumulateActiveTime(j.id) }
        if let p = connectProcess, p.isRunning { p.terminate() }   // a waiting sign-in would keep port 53682
        daemon?.stop()
        save(immediate: true)
        saveHistory()
        NSApp?.dockTile.badgeLabel = nil
    }

    // MARK: - 网盘

    func refreshRemotes() async {
        guard let client else { return }
        do {
            let dump = try await client.call("config/dump")
            var list: [Remote] = []
            for (name, val) in dump {
                // 切换通道时的临时授权项（xxx__cfnew）不显示
                if name.hasSuffix(Self.pendingSuffix) { continue }
                if let d = val as? [String: Any], let type = d["type"] as? String {
                    list.append(Remote(name: name, type: type, clientID: d["client_id"] as? String))
                }
            }
            self.remotes = list.sorted { $0.name < $1.name }
            // The default may be a Shared drive ("gdrive,team_drive=…"): it stays as long as its account exists
            if defaultDestRemote == nil || !remotes.contains(where: { $0.name == RemoteSpec.base(defaultDestRemote ?? "") }) {
                defaultDestRemote = remotes.first(where: { $0.isDrive })?.name ?? remotes.first?.name
            }
            addLog(.info, L("发现 \(list.count) 个网盘：", "Found \(list.count) remote(s): ") + list.map { $0.name }.joined(separator: ", "))
        } catch {
            self.lastError = L("读取网盘列表失败：", "Failed to read remotes: ") + error.localizedDescription
            addLog(.error, L("读取网盘列表失败：", "Failed to read remotes: ") + error.localizedDescription)
        }
    }

    func refreshQuota(for remote: Remote) async {
        guard let client else { return }
        if let about = try? await client.call("operations/about", ["fs": remote.fsPrefix], timeout: 60) {
            quotas[remote.name] = RemoteQuota(
                total: i64(about["total"]), used: i64(about["used"]),
                free: i64(about["free"]), trashed: i64(about["trashed"]))
        }
    }

    /// Accepts a plain name or a spec with connection parameters ("gdrive,team_drive=…" → the gdrive remote)
    func remote(named name: String) -> Remote? { let b = RemoteSpec.base(name); return remotes.first { $0.name == b } }
    func remoteName(of fs: String) -> String? {
        guard !fs.hasPrefix("/"), let c = fs.firstIndex(of: ":") else { return nil }
        // 去掉连接参数：gdrive,shared_with_me=true: → gdrive
        return String(fs[..<c].split(separator: ",", maxSplits: 1).first ?? "")
    }
    func isDriveFs(_ fs: String) -> Bool { remoteName(of: fs).flatMap { remote(named: $0) }?.isDrive ?? false }

    // MARK: - 添加任务

    /// 从拖入的 URL 创建上传任务（仅保存路径，不拷贝、不遍历，故不卡）
    /// `intoChosenFolder`: the person picked this exact cloud folder (Browse drop / Upload here, New Transfer), so
    /// files land right in it and folders get one same-named subfolder, wherever they come from. Only quick backups
    /// into the default backup folder (Transfers page, Dock, Services) use the "DriveName_date" layout for items on
    /// an external drive.
    func addUploadJobs(sources: [URL], destRemote: String, destPath: String, intoChosenFolder: Bool = false,
                       settings override: TransferSettings? = nil, presetName: String? = nil) {
        let base = destPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var added = 0
        var renamed: [String] = []
        for url in sources {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                addLog(.warn, L("跳过不存在的路径：", "Skipped missing path: ") + url.path)
                continue
            }
            let single = !isDir.boolValue
            let vol = SourceVolume.of(url)
            let onCard = (vol?.isExternal ?? false)
            // Settings → Where uploads go & naming
            let place = uploadPlacement(of: url, single: single, volume: vol, destRemote: destRemote, base: base,
                                        intoChosenFolder: intoChosenFolder)
            if let f = place.driveFolder { renamed.append(f) }
            let destDir = Self.join(base, place.rel)
            var job = TransferJob(
                sourceFs: url.path, sourceLabel: place.label,
                destFs: "\(destRemote):" + destDir, destLabel: destLabel(spec: destRemote, path: destDir),
                direction: .upload, presetName: presetName ?? selectedPresetName, settings: override ?? settings)
            job.isSingleFile = single
            if onCard, let v = vol { bindCard(&job, volume: v) }
            job.presetID = selectedPresetID
            jobs.append(job)
            added += 1
        }
        if added > 0 {
            addLog(.info, L("已加入 \(added) 个上传任务到队列", "Queued \(added) upload task(s)"))
            coalesceQueuedFileJobs()
            if !renamed.isEmpty {
                addLog(.info, L("储存卡备份到：", "Card backup folder: ") + Array(Set(renamed)).sorted().joined(separator: ", ")
                       + L("（按卡名+日期命名，防止不同卡的同名照片互相覆盖）", " (named by card + date so same-named photos from different cards never overwrite each other)"))
            }
        }
        scheduleSave()
    }

    func addJob(sourceFs: String, sourceLabel: String, destFs: String, destLabel: String,
                direction: TransferDirection, isSingleFile: Bool? = nil,
                settings override: TransferSettings? = nil, presetName: String? = nil) {
        var job = TransferJob(sourceFs: sourceFs, sourceLabel: sourceLabel,
                              destFs: destFs, destLabel: destLabel,
                              direction: direction, presetName: presetName ?? selectedPresetName, settings: override ?? settings)
        job.isSingleFile = isSingleFile
        job.presetID = selectedPresetID
        // v1.4: a source on a card / SSD (New Task sheet) is tied to that card like a drag & drop backup
        if job.sourceIsLocal, direction == .upload || direction == .local,
           let v = SourceVolume.of(URL(fileURLWithPath: sourceFs)) { bindCard(&job, volume: v) }
        jobs.append(job)
        addLog(.info, L("已加入任务：", "Queued: ") + "\(sourceLabel) → \(destFs)")
        if isSingleFile == true { coalesceQueuedFileJobsSoon() }
        scheduleSave()
    }

    // MARK: 合并单文件任务

    private var coalesceTask: Task<Void, Never>?
    /// 浏览页一次下载多个文件时会连续调用 addJob：等这一批加完再合并一次
    private func coalesceQueuedFileJobsSoon() {
        coalesceTask?.cancel()
        coalesceTask = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.coalesceQueuedFileJobs()
        }
    }

    /// 任务里要传的「文件夹 + 文件名清单」：单文件任务 = (父文件夹, [文件名])；已合并的任务 = (来源文件夹, 清单)
    private static func fileSet(of j: TransferJob) -> (String, [String])? {
        if let names = j.includeFiles { return (j.sourceFs, names) }
        guard j.isSingleFile == true else { return nil }
        let (dir, name) = splitParent(j.sourceFs)
        return name.isEmpty ? nil : (dir, [name])
    }

    /// 文件夹在界面上显示的名字（本地路径取最后一级；网盘路径取最后一级，根目录显示网盘名）
    static func displayDirName(_ fs: String) -> String {
        if fs.hasPrefix("/") { return (fs as NSString).lastPathComponent }
        guard let c = fs.firstIndex(of: ":") else { return fs }
        let path = fs[fs.index(after: c)...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.isEmpty { return String(fs[..<c].split(separator: ",").first ?? Substring(fs[..<c])) }
        return (path as NSString).lastPathComponent
    }

    static func mergedLabel(dir: String, count: Int) -> String {
        L("\(displayDirName(dir)) 里的 \(count) 个文件", "\(count) files in \(displayDirName(dir))")
    }

    /// 把排队中的、来自同一个文件夹、去同一个目的地的单文件任务合并成一个任务。
    /// 以前拖入一整个文件夹里挑出的几百个文件 = 几百个任务，只能一个一个串行传，而且队列界面会卡死；
    /// 合并后 rclone 按设置里的并行数同时传，网盘上的结果完全一样（同样的文件进同样的文件夹）。
    /// 只动「排队中」的任务：正在传、已暂停、已完成、失败的都不碰。
    @discardableResult
    func coalesceQueuedFileJobs() -> Int {
        var out: [TransferJob] = []
        var hostIndex: [String: Int] = [:]
        var hostNames: [Int: Set<String>] = [:]
        var merged = 0
        for j in jobs {
            guard j.status == .queued, j.jobid == nil,
                  j.direction == .upload || j.direction == .download,
                  j.direction == .upload ? j.sourceIsLocal : (!j.sourceIsLocal && j.destIsLocal),
                  let (dir, names) = Self.fileSet(of: j) else { out.append(j); continue }
            let key = [j.direction.rawValue, dir, j.destFs, j.volumeUUID ?? "", j.presetName].joined(separator: "\u{1}")
            guard let hi = hostIndex[key] else {
                hostIndex[key] = out.count
                hostNames[out.count] = Set(names)
                out.append(j)
                continue
            }
            var host = out[hi]
            if host.includeFiles == nil {
                // 第一次合并：把这个单文件任务改成「文件夹 + 清单」任务（保留它的 id 和排队位置）
                host.includeFiles = Self.fileSet(of: host)?.1 ?? []
                host.sourceFs = dir
                host.isSingleFile = false
            }
            var seen = hostNames[hi] ?? []
            for n in names where !seen.contains(n) { host.includeFiles?.append(n); seen.insert(n) }
            hostNames[hi] = seen
            out[hi] = host
            merged += 1
        }
        guard merged > 0 else { return 0 }
        let hosts = hostIndex.values.filter { out[$0].includeFiles != nil }
        for i in hosts {
            out[i].sourceLabel = Self.mergedLabel(dir: out[i].sourceFs, count: out[i].includeFiles?.count ?? 0)
        }
        jobs = out
        addLog(.info, L("已把同一文件夹里的 \(merged) 个单文件任务并入 \(hosts.count) 个任务：这些文件会一起并行传，不用一个一个排队",
                        "Folded \(merged) single-file task(s) from the same folder into \(hosts.count) task(s), so those files upload in parallel instead of one at a time"))
        scheduleSave()
        return merged
    }

    /// 写出「只传这些文件」清单（rclone --files-from-raw；每行一个相对于来源文件夹的文件名）
    func writeFileList(for job: TransferJob, names: [String]) -> URL? {
        let dir = AppPaths.supportDir.appendingPathComponent("filelists", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(job.id.uuidString + ".txt")
        let text = names.joined(separator: "\n") + "\n"
        do { try text.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
    }

    /// 系统垃圾文件名（合并任务用文件清单，rclone 不允许清单和排除规则同时用，所以在这里先剔掉）
    static func isJunkName(_ n: String) -> Bool { JunkFiles.isJunkPath(n) }

    /// 从历史记录再传一次（同样的来源和目的地；已传过的文件会被自动跳过）
    func rerun(_ old: TransferJob) {
        var j = TransferJob(sourceFs: old.sourceFs, sourceLabel: old.sourceLabel, destFs: old.destFs,
                            destLabel: old.destLabel, direction: old.direction,
                            presetName: selectedPresetName, settings: settings)
        j.isSingleFile = old.isSingleFile; j.volumeName = old.volumeName; j.volumeUUID = old.volumeUUID
        j.includeFiles = old.includeFiles
        j.volumeTotal = old.volumeTotal; j.volumeRoot = old.volumeRoot ?? Self.cardRoot(of: old); j.volumeLastSeen = old.volumeLastSeen
        j.presetID = selectedPresetID
        j.shootDate = old.shootDate; j.project = old.project; j.shoot = old.shoot; j.camera = old.camera
        j.cardFolder = old.cardFolder; j.wholeCard = old.wholeCard
        jobs.append(j)
        addLog(.info, L("已重新加入队列：", "Re-queued: ") + old.sourceLabel)
        scheduleSave()
    }

    var selectedPresetName: String { Preset.all.first { $0.id == selectedPresetID }?.name ?? L("自定义", "Custom") }

    struct UploadPlacement: Equatable {
        var rel: String              // folder under the destination ("" = right into it)
        var label: String            // task name
        var driveFolder: String?     // the "DriveName_date" folder, when one was used
    }

    /// Where one dropped file or folder goes, relative to the destination folder `base`
    /// (Settings → Where uploads go & naming). Files land in the folder itself; a folder gets one same-named subfolder.
    func uploadPlacement(of url: URL, single: Bool, volume vol: SourceVolume?, destRemote: String, base: String,
                         intoChosenFolder: Bool, now: Date = Date()) -> UploadPlacement {
        let leaf = single ? "" : url.lastPathComponent
        let label = url.lastPathComponent
        if intoChosenFolder {
            let day = UploadNaming.chosenLayout == .daily ? UploadNaming.dateFolder(now) : ""
            return UploadPlacement(rel: Self.join(day, leaf), label: label, driveFolder: nil)
        }
        switch UploadNaming.quickLayout {
        case .direct:
            return UploadPlacement(rel: leaf, label: label, driveFolder: nil)
        case .daily:
            return UploadPlacement(rel: Self.join(UploadNaming.dateFolder(now), leaf), label: label, driveFolder: nil)
        case .driveDate:
            // An external drive gets its own "DriveName_date" folder, so same-named files from different drives never
            // overwrite each other (the same drive again that day = the same folder: incremental). Files on this Mac go straight in.
            guard let v = vol, v.isExternal else { return UploadPlacement(rel: leaf, label: label, driveFolder: nil) }
            let folder = cardFolderName(volume: v, remote: destRemote, base: base, now: now)
            let relInVol = Self.relativePath(of: url, under: v.rootURL)
            if relInVol.isEmpty { return UploadPlacement(rel: folder, label: v.name, driveFolder: folder) }   // the whole drive
            let inside = UploadNaming.keepDrivePath ? (single ? (relInVol as NSString).deletingLastPathComponent : relInVol) : leaf
            return UploadPlacement(rel: Self.join(folder, inside), label: label, driveFolder: folder)
        }
    }

    // 外接硬盘「盘名_日期」文件夹命名（日期写法跟储存卡备份的「日期格式」一致）
    private func cardFolderName(volume v: SourceVolume, remote: String, base: String, now: Date = Date()) -> String {
        let stem = Self.sanitize(v.name) + "_" + UploadNaming.dateFolder(now)
        let all = jobs + history
        var n = 1
        while n < 100 {
            let candidate = n == 1 ? stem : "\(stem)_\(n)"
            let prefix = "\(remote):" + Self.join(base, candidate)
            let users = all.filter { $0.direction == .upload && ($0.destFs == prefix || $0.destFs.hasPrefix(prefix + "/")) }
            if users.isEmpty { return candidate }
            // 同一张卡（UUID 相同）→ 复用同一个文件夹（增量备份，已传的会自动跳过）
            if let uuid = v.uuid, users.allSatisfy({ $0.volumeUUID == uuid }) { return candidate }
            n += 1
        }
        return stem + "_" + UUID().uuidString.prefix(4)
    }
    static func sanitize(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Card" : t
    }
    static func join(_ parts: String...) -> String {
        parts.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }.filter { !$0.isEmpty }.joined(separator: "/")
    }
    static func relativePath(of url: URL, under root: URL) -> String {
        let p = url.standardizedFileURL.path, r = root.standardizedFileURL.path
        if p == r { return "" }
        let rr = r.hasSuffix("/") ? r : r + "/"
        return p.hasPrefix(rr) ? String(p.dropFirst(rr.count)) : url.lastPathComponent
    }
    /// "/a/b/c.mov" → ("/a/b", "c.mov")；"gdrive:x/y.mov" → ("gdrive:x", "y.mov")；"gdrive:y.mov" → ("gdrive:", "y.mov")
    static func splitParent(_ fs: String) -> (String, String) {
        if fs.hasPrefix("/") {
            let u = URL(fileURLWithPath: fs)
            return (u.deletingLastPathComponent().path, u.lastPathComponent)
        }
        guard let c = fs.firstIndex(of: ":") else { return (fs, "") }
        let head = String(fs[...c])
        let path = String(fs[fs.index(after: c)...])
        guard let slash = path.lastIndex(of: "/") else { return (head, path) }
        return (head + String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    /// 这张卡（按 UUID，没有则按卷名）最近一次成功的整卡上传（只备份了一部分的不算，见 lastPartialBackup）
    func lastBackup(of vol: VolumeInfo) -> TransferJob? {
        let all = (history + jobs).filter { $0.direction == .upload && $0.status == .completed && $0.isWholeCardBackup }
        let matches = all.filter { j in
            if let u = vol.uuid, let ju = j.volumeUUID { return u == ju }
            return j.volumeName == vol.name && j.volumeUUID == nil
        }
        return matches.max { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
    }

    // MARK: - 任务控制

    func pauseAll() {
        globalPaused = true
        pausedUntil = nil
        if let job = activeJob {
            pause(job.id)
            if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i].pausedByGlobal = true }
        }
        scheduleSave()
    }
    /// Resume the queue. Tasks the user paused one by one stay paused.
    func resumeAll() {
        globalPaused = false
        pausedUntil = nil
        for i in jobs.indices where jobs[i].status == .paused && jobs[i].pausedByGlobal == true {
            jobs[i].status = .queued; jobs[i].pausedByGlobal = nil
        }
        scheduleSave()
    }
    /// 单个任务暂停（正在传的大文件下次会从头传这一个文件；已传完的文件会跳过）
    func pause(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let s = jobs[i].status
        guard s == .running || s == .queued || s == .waitingRetry || s == .waitingDailyCap || s == .waitingForCard else { return }
        if s == .running { stopRcloneJob(jobs[i]); accumulateActiveTime(id); noteJobFinished(&jobs[i], success: false) }
        jobs[i].status = .paused
        jobs[i].pausedByGlobal = nil
        jobs[i].jobid = nil
        jobs[i].resumeAfter = nil
        addLog(.info, L("已暂停：", "Paused: ") + jobs[i].sourceLabel)
        updateKeepAwake(); scheduleSave()
    }
    func resume(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status == .paused else { return }
        jobs[i].status = .queued
        jobs[i].pausedByGlobal = nil
        if globalPaused && !jobs.contains(where: { $0.status == .paused }) { globalPaused = false; pausedUntil = nil }
        scheduleSave()
    }
    func retry(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status != .running else { return }
        jobs[i].status = .queued; jobs[i].error = nil; jobs[i].resumeAfter = nil; jobs[i].autoRetries = nil
        jobs[i].errorKind = nil; jobs[i].failedFiles = nil; jobs[i].jobid = nil
        scheduleSave()
    }
    func cancel(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[i].status == .running { stopRcloneJob(jobs[i]); accumulateActiveTime(id); noteJobFinished(&jobs[i], success: false) }
        jobs[i].status = .canceled
        jobs[i].jobid = nil
        jobs[i].finishedAt = Date()
        discardBigState(jobs[i])
        recordHistory(jobs[i])
        updateKeepAwake(); scheduleSave()
    }
    func remove(_ id: UUID) {
        if let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status == .running {
            stopRcloneJob(jobs[i]); accumulateActiveTime(id); noteJobFinished(&jobs[i], success: false)
        }
        if let j = jobs.first(where: { $0.id == id }), !j.status.isFinal { discardBigState(j) }
        jobs.removeAll { $0.id == id }
        updateKeepAwake(); scheduleSave()
    }
    func clearFinished() {
        jobs.removeAll { $0.status.isTerminal }
        scheduleSave()
    }
    func moveToTop(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs.remove(at: i)
        let firstPending = jobs.firstIndex { !$0.status.isFinal && $0.status != .running } ?? jobs.count
        jobs.insert(job, at: firstPending)
        scheduleSave()
    }
    func moveToBottom(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs.remove(at: i)
        jobs.append(job)
        scheduleSave()
    }
    /// 上移 / 下移一位（只在未完成的任务之间调整顺序）
    func move(_ id: UUID, by delta: Int) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        var j = i + delta
        while j >= 0 && j < jobs.count && (jobs[j].status.isFinal || jobs[j].status == .running) { j += delta }
        guard j >= 0, j < jobs.count, j != i else { return }
        let job = jobs.remove(at: i)
        jobs.insert(job, at: j)
        scheduleSave()
    }
    /// 拖拽排序：把任务移动到另一个任务的位置
    func move(_ id: UUID, before target: UUID?) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs.remove(at: i)
        if let target, let t = jobs.firstIndex(where: { $0.id == target }) { jobs.insert(job, at: t) }
        else { jobs.append(job) }
        scheduleSave()
    }

    /// Stop the task's rclone run (pause / cancel / remove / card pulled). Remembered so a quick resume waits for it.
    func stopRcloneJob(_ job: TransferJob) {
        if job.bigFile == true { stopBigJob(job.id); return }
        guard let jid = job.jobid else { return }
        stopRclone(jobid: jid, for: job.id)
    }

    func accumulateActiveTime(_ id: UUID) {
        guard let start = runStartedAt.removeValue(forKey: id),
              let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].activeSeconds = (jobs[i].activeSeconds ?? 0) + Date().timeIntervalSince(start)
    }

    // MARK: - 运行循环

    private func startRunLoop() {
        runLoopTask?.cancel()
        runLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func tick() async {
        guard ready else { return }
        liveTick()   // queue state, done summary, chart decay, keep-awake (QueueLive.swift)
        // 后台服务意外退出 → 自动重启并把正在传的任务放回队列（整夜挂机不会卡死）
        if let d = daemon, !d.isRunning, !restarting {
            if let t = nextRestartAttempt, Date() < t { return }
            await restartEngine()
            return
        }
        checkTimedResumes()
        applyBandwidthIfNeeded()
        rescanWaitingCards()
        bigTick()   // big files waiting for the network: probe (BigFileRunner.swift)
        if globalPaused { return }
        if let a = activeJob {
            if a.bigFile != true { await pollActiveJob() }   // a big file reports its own progress
            return
        }
        // Cloud storage full: account-level stop until the user frees space and resumes
        if storageFullSince != nil { return }
        // A speed test measures the line: don't start transfers under it
        if runtime.speedTestRunning { return }
        // Daily-cap pauses are per remote: jobs going to other remotes (or downloads) keep running
        if let next = jobs.first(where: { $0.status == .queued && !capBlocks($0) }) {
            await startJob(next.id)
        }
    }

    private func restartEngine() async {
        guard let rclonePath, let configPath else { return }
        restarting = true
        defer { restarting = false }
        addLog(.error, L("后台服务意外退出，正在自动重启…", "Engine exited unexpectedly; restarting…"))
        for i in jobs.indices where jobs[i].status == .running && jobs[i].bigFile != true {   // big files don't run in rclone
            accumulateActiveTime(jobs[i].id)
            noteJobFinished(&jobs[i], success: false)   // live speed / ETA idle; the run keeps this attempt's time
            jobs[i].status = .queued; jobs[i].jobid = nil
        }
        daemon?.stop()
        runtime.stoppingRclone.removeAll()
        runtime.lastAppliedRate = nil   // the new process starts unlimited: push the limit again
        let d = RcloneDaemon(rclonePath: rclonePath, configPath: configPath)
        d.extraArgs = daemonExtraArgs()
        do {
            try await d.start()
            daemon = d
            nextRestartAttempt = nil
            status = L("就绪", "Ready"); lastError = nil
            addLog(.success, L("后台服务已重启，队列继续", "Engine restarted; queue continues"))
            resumePendingVerifies()   // v1.4: a check interrupted by the crash runs again
        } catch {
            nextRestartAttempt = Date().addingTimeInterval(30)
            status = L("重启失败，30 秒后再试", "Restart failed; retrying in 30s")
            lastError = error.localizedDescription
            addLog(.error, L("后台服务重启失败：", "Engine restart failed: ") + error.localizedDescription)
        }
        updateKeepAwake()
    }

    /// Start a queued task. Everything awaited here can race with the user (pause / cancel / remove / Pause all),
    /// so the task is re-read after every await and only committed if it's still the same queued task.
    private func startJob(_ id: UUID) async {
        guard let client, stillStartable(id) else { return }
        // Resumed right after a pause: let the previous rclone run wind down first (never two runs on the same files)
        if let old = runtime.stoppingRclone[id] {
            await waitForRcloneStop(old)
            runtime.stoppingRclone[id] = nil
            guard stillStartable(id) else { return }
        }
        runtime.userStopped.remove(id)
        runtime.failedNames[id] = nil
        guard let i0 = jobs.firstIndex(where: { $0.id == id }) else { return }
        var job = jobs[i0]

        // Card tasks: find *that* card (volume UUID) and use its current mount path; never upload a different card
        switch resolveCardSource(job) {
        case .missing(let other):
            setWaitingForCard(&job, otherCardAtPath: other)
            commit(job); scheduleSave()
            return
        case .found(let path, let root):
            applyCardPath(&job, path: path, root: root)
        case .notCard:
            break
        }

        // 本地来源是否还在
        if job.sourceIsLocal {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: job.sourceFs, isDirectory: &isDir) else {
                job.status = .failed
                job.finishedAt = Date()
                job.errorKind = .sourceMissing
                job.error = L("找不到来源：", "Source not found: ") + job.sourceFs
                commit(job); recordHistory(job)
                addLog(.error, "✗ " + (job.error ?? ""))
                scheduleSave()
                return
            }
            job.isSingleFile = !isDir.boolValue
            commit(job)
        } else if job.isSingleFile == nil {
            let isFile = await remoteIsFile(job.sourceFs)
            guard stillStartable(id), let k = jobs.firstIndex(where: { $0.id == id }) else { return }
            jobs[k].isSingleFile = isFile
            job = jobs[k]
        }

        // Big files (≥ 1 GiB by default) go through the resumable engine as their own tasks (BigFileRunner.swift)
        if await prepareBigFiles(id) { return }
        guard stillStartable(id), let kb = jobs.firstIndex(where: { $0.id == id }) else { return }
        job = jobs[kb]

        // 每次开始前清零该任务的统计组，避免暂停/重试后进度累加错乱
        _ = try? await client.call("core/stats-reset", ["group": job.group])
        guard stillStartable(id), let k1 = jobs.firstIndex(where: { $0.id == id }) else { return }
        job = jobs[k1]

        let endpoint: String
        var config = buildConfig(job.settings)
        applyConflictRule(&config, for: job)   // same name in the cloud: move aside / rename old / replace / skip (cards: always move aside)
        var body: [String: Any] = ["_async": true, "_group": job.group, "_config": config]
        if job.isSingleFile == true {
            // 单个文件：用 copyfile 放进目标文件夹（sync/copy 不接受文件作为来源）
            let (srcParent, name) = Self.splitParent(job.sourceFs)
            endpoint = "operations/copyfile"
            body["srcFs"] = fsWithBackendParams(srcParent, settings: job.settings)
            body["srcRemote"] = name
            body["dstFs"] = fsWithBackendParams(job.destFs, settings: job.settings)
            body["dstRemote"] = name
        } else if let all = job.includeFiles {
            // 同一个文件夹里的多个文件：只传清单里的文件，rclone 按并行数同时传
            var names = job.settings.excludeSystemJunk ? all.filter { !Self.isJunkName($0) } : all
            if job.sourceIsLocal {
                let present = names.filter { FileManager.default.fileExists(atPath: (job.sourceFs as NSString).appendingPathComponent($0)) }
                if present.count < names.count {
                    addLog(.warn, L("「\(job.sourceLabel)」里有 \(names.count - present.count) 个文件已经找不到，跳过", "\(names.count - present.count) file(s) in “\(job.sourceLabel)” no longer exist; skipping them"))
                }
                names = present
            }
            guard !names.isEmpty, let list = writeFileList(for: job, names: names) else {
                job.status = .failed
                job.finishedAt = Date()
                job.errorKind = .sourceMissing
                job.error = L("找不到要传的文件（储存卡/硬盘可能已拔出，或文件已被移走）。", "None of the files could be found (card/drive unplugged, or files moved).")
                commit(job); recordHistory(job)
                addLog(.error, "✗ " + (job.error ?? ""))
                scheduleSave()
                return
            }
            endpoint = "sync/copy"
            body["srcFs"] = fsWithBackendParams(job.sourceFs, settings: job.settings)
            body["dstFs"] = fsWithBackendParams(job.destFs, settings: job.settings)
            body["createEmptySrcDirs"] = false
            // 注意：rclone 不允许 FilesFromRaw 和其他过滤规则同时用（已实测），垃圾文件已在上面剔掉
            body["_filter"] = ["FilesFromRaw": [list.path]]
        } else {
            endpoint = "sync/copy"
            body["srcFs"] = fsWithBackendParams(job.sourceFs, settings: job.settings)
            body["dstFs"] = fsWithBackendParams(job.destFs, settings: job.settings)
            body["createEmptySrcDirs"] = true
            var f = buildFilter(job.settings) ?? [:]
            if let ms = bigFilterMaxSize(job) { f["MaxSize"] = ms }   // big files have their own tasks
            if !f.isEmpty { body["_filter"] = f }
        }
        let resp: [String: Any]
        do {
            resp = try await client.call(endpoint, body)
        } catch {
            guard stillStartable(id), let k = jobs.firstIndex(where: { $0.id == id }) else { return }
            var j = jobs[k]
            finish(&j, success: false, error: error.localizedDescription)
            commit(j)
            return
        }
        let jid = (resp["jobid"] as? NSNumber)?.intValue
        if let hook = runtime.testHookAfterStartCall { await hook(id) }
        // Paused / canceled / removed / Pause all while rclone was starting: stop the run we just created
        guard stillStartable(id), let k = jobs.firstIndex(where: { $0.id == id }) else {
            if let jid { stopRclone(jobid: jid, for: id) }
            addLog(.info, L("任务在启动时被暂停或移除，已停止对应的传输", "Task was paused or removed while starting; stopped its transfer"))
            return
        }
        var cur = jobs[k]
        cur.jobid = jid
        cur.status = .running
        cur.error = nil
        cur.errorKind = nil
        cur.failedFiles = nil
        cur.bytes = 0; cur.totalBytes = 0; cur.speed = 0; cur.etaSeconds = nil
        cur.transfersDone = 0; cur.totalTransfers = 0; cur.checks = 0; cur.errorsCount = 0
        cur.transferringNames = []
        if cur.startedAt == nil { cur.startedAt = Date() }
        jobs[k] = cur
        liveFiles = []; recentDone = []; liveElapsed = 0
        runStartedAt[id] = Date()
        noteJobStarted(cur)   // run bookkeeping (QueueLive.swift)
        updateKeepAwake()
        addLog(.info, "▶ " + L("开始传输：", "Started: ") + "\(cur.sourceLabel) → \(cur.destFs)")
    }

    /// 远端路径是不是单个文件（operations/stat；不确定时返回 nil 按文件夹处理）
    private func remoteIsFile(_ fs: String) async -> Bool? {
        guard let client, let c = fs.firstIndex(of: ":") else { return nil }
        let path = String(fs[fs.index(after: c)...])
        if path.isEmpty { return false }
        guard let r = try? await client.call("operations/stat", ["fs": String(fs[...c]), "remote": path], timeout: 60) else { return nil }
        if let item = r["item"] as? [String: Any] { return !(item["IsDir"] as? Bool ?? true) }
        return nil
    }

    /// Poll the running task. All network calls happen first; then, if the task is still the same running run,
    /// only the poll-owned fields are updated (a pause / cancel / remove during the awaits is never overwritten).
    private func pollActiveJob() async {
        guard let job0 = activeJob, let client else { return }
        let id = job0.id, group = job0.group, jid = job0.jobid
        let stats = try? await client.call("core/stats", ["group": group])
        if let hook = runtime.testHookAfterPollStats { await hook(id) }
        // 每 3 秒取一次「刚传完的文件」（rclone 只保留最近约 100 条）
        pollCount += 1
        var transferred: [[String: Any]]? = nil
        if pollCount % 3 == 1 {
            transferred = (try? await client.call("core/transferred", ["group": group]))?["transferred"] as? [[String: Any]]
        }
        var finished: (ok: Bool, err: String)? = nil
        var lost = false
        if let jid {
            do {
                let st = try await client.call("job/status", ["jobid": jid])
                if st["finished"] as? Bool ?? false {
                    finished = (st["success"] as? Bool ?? false, (st["error"] as? String) ?? "")
                    // Last look at the per-file results, so every failed file is known
                    if transferred == nil {
                        transferred = (try? await client.call("core/transferred", ["group": group]))?["transferred"] as? [[String: Any]]
                    }
                }
            } catch {
                lost = error.localizedDescription.lowercased().contains("job not found")
            }
        }
        // 状态可能在等待网络请求期间被用户改了（暂停/取消/移除），以最新状态为准
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status == .running, jobs[i].jobid == jid else { return }
        var job = jobs[i]
        if let stats {
            let newBytes = i64(stats["bytes"])
            if newBytes > job.bytes { noteTransferred(job, newBytes - job.bytes) }   // run total + rolling-24 h cap meter
            job.bytes = newBytes
            job.totalBytes = i64(stats["totalBytes"])
            job.speed = dbl(stats["speed"])
            if let e = stats["eta"] as? NSNumber { job.etaSeconds = e.intValue } else { job.etaSeconds = nil }
            job.transfersDone = Int(i64(stats["transfers"]))
            job.totalTransfers = Int(i64(stats["totalTransfers"]))
            job.checks = Int(i64(stats["checks"]))
            job.errorsCount = Int(i64(stats["errors"]))
            if let arr = stats["transferring"] as? [[String: Any]] {
                job.transferringNames = Array(arr.compactMap { $0["name"] as? String }.prefix(6))
                liveFiles = arr.map { f in
                    LiveFile(name: f["name"] as? String ?? "", size: i64(f["size"]), bytes: i64(f["bytes"]),
                             percent: Int(i64(f["percentage"])), speed: dbl(f["speed"]), speedAvg: dbl(f["speedAvg"]),
                             eta: (f["eta"] as? NSNumber)?.intValue)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            } else {
                liveFiles = []
            }
            liveElapsed = dbl(stats["elapsedTime"])
            recordSample(job.speed)
        }
        if let arr = transferred {
            recentDone = arr.filter { !($0["checked"] as? Bool ?? false) }.suffix(50).reversed().map { f in
                let start = Format.parseModTime(f["started_at"] as? String)
                let end = Format.parseModTime(f["completed_at"] as? String)
                let secs: Double? = (start != nil && end != nil) ? max(0, end!.timeIntervalSince(start!)) : nil
                return DoneFile(name: f["name"] as? String ?? "", size: i64(f["size"]),
                                error: f["error"] as? String ?? "", completedAt: end, seconds: secs)
            }
            // Remember which files failed (for "3 files failed: C0042.MP4…" and [Retry just these])
            var names = runtime.failedNames[id] ?? []
            for f in arr {
                guard let e = f["error"] as? String, !e.isEmpty, let n = f["name"] as? String, !n.isEmpty, !names.contains(n) else { continue }
                names.append(n)
            }
            if !names.isEmpty { runtime.failedNames[id] = names }
        }
        if jid == nil {
            job.status = .queued
        } else if lost {
            // 后台服务重启过、找不到这个任务 → 放回队列重新开始（已传完的文件会跳过）
            accumulateActiveTime(id)
            job.activeSeconds = jobs[i].activeSeconds
            noteJobFinished(&job, success: false)
            job.status = .queued; job.jobid = nil
            addLog(.warn, L("任务在后台丢失，已放回队列：", "Task lost by the engine; re-queued: ") + job.sourceLabel)
        } else if let f = finished {
            accumulateActiveTime(id)
            job.activeSeconds = jobs[i].activeSeconds
            finish(&job, success: f.ok, error: f.err)
        }
        commit(job)
    }

    func finish(_ job: inout TransferJob, success: Bool, error: String, kind kindOverride: JobErrorKind? = nil) {
        job.finishedAt = Date()
        liveFiles = []
        let failedNames = runtime.failedNames.removeValue(forKey: job.id) ?? []
        noteJobFinished(&job, success: success)   // live speed / ETA go idle now (QueueLive.swift)
        if success {
            job.status = .completed
            job.error = nil
            job.errorKind = nil
            job.failedFiles = nil
            job.autoRetries = nil
            sessionBytes += job.doneBytes
            var extra = "\(Format.bytes(job.doneBytes)) · \(job.transfersDone) " + L("个文件", "files")
            if let s = job.averageSpeed { extra += " · " + L("平均 ", "avg ") + Format.speed(s) }
            addLog(.success, "✔ " + job.direction.doneVerb + L("：", ": ") + "\(job.sourceLabel) (\(extra))")
            recordHistory(job)   // no per-job notification: one summary when the whole queue is done
            if autoVerify && job.direction == .upload && job.bigFile != true {   // big files were checked by MD5
                let id = job.id
                DispatchQueue.main.async { [weak self] in self?.verify(id, full: false, automatic: true) }
            }
            updateKeepAwake()
            scheduleSave()
            return
        }
        // The user stopped it (pause / cancel / remove): rclone's "context canceled" is not an error
        if runtime.userStopped.contains(job.id), error.lowercased().contains("context canceled") {
            job.finishedAt = nil
            if job.status == .running { job.status = .paused }
            job.jobid = nil
            updateKeepAwake(); scheduleSave()
            return
        }
        // The card was pulled mid-upload: wait for *that* card instead of failing (finished files won't be re-sent)
        if job.isCardJob, case .missing(let other) = resolveCardSource(job) {
            job.finishedAt = nil
            setWaitingForCard(&job, otherCardAtPath: other)
            updateKeepAwake(); scheduleSave()
            return
        }
        let kind = kindOverride ?? Self.classifyJobError(error, direction: job.direction, destIsLocal: job.destIsLocal, networkUp: runtime.networkUp,
                                         sourceIsLocal: job.sourceIsLocal)
        job.error = error
        job.errorKind = kind
        job.failedFiles = failedNames.isEmpty ? nil : Array(failedNames.prefix(500))
        job.jobid = nil
        switch kind {
        case .dailyCap:
            job.status = .waitingDailyCap
            let resume = Date().addingTimeInterval(24 * 3600)
            job.resumeAfter = resume
            setCap(for: job, until: resume)   // pauses uploads into this remote (rolling 24 h; no-op for downloads)
            job.error = L("已达 Google 每日上传上限（约 750GB/天）或本任务设定的传输上限", "Hit Google's daily upload limit (~750GB/day) or this task's max-transfer limit") + "\n" + error
            addLog(.warn, L("已达每日上限，队列暂停，约 24 小时后自动续传", "Daily limit hit; queue paused, auto-resumes in ~24h"))
            notify(L("已达每日上传上限", "Daily upload limit reached"), "\(job.sourceLabel): " + L("队列将在约 24 小时后自动续传", "queue auto-resumes in ~24h"))
        case .storageFull where !job.destIsLocal:
            // Account-level stop (like the daily cap): keep every task queued, pause the queue until the user resumes
            job.status = .queued
            job.finishedAt = nil
            if storageFullSince == nil {
                storageFullSince = Date()
                addLog(.error, L("网盘空间已满，队列已暂停（任务都还在队列里）：", "Cloud storage is full — queue paused (tasks stay queued): ") + job.sourceLabel)
                notify(L("网盘空间已满", "Google Drive is full"), L("队列已暂停。腾出空间后在 Gigaferry 里点「继续」。", "Queue paused. Free up space, then click Resume in Gigaferry."))
            }
        case .auth, .driveSetup:
            job.status = .failed
            // Plain-words diagnosis from the onboarding work (keeps the remote's own key in mind) when it recognises the error
            let diag = Self.diagnoseGoogleError(error, ownKey: remoteName(of: job.destFs).flatMap { remote(named: $0) }?.usesOwnClient)
            authProblem = diag.map { L("Google Drive：", "Google Drive: ") + $0.title } ?? (kind == .auth
                ? L("Google Drive 授权失效，需要重新连接", "Google Drive authorization failed — reconnect needed")
                : L("Google Drive 连接还没设置好（Drive API 未开启或未授权 Drive 权限）", "Google Drive isn't set up for this connection (Drive API off or Drive access not granted)"))
            addLog(.error, (kind == .auth ? L("授权失效：", "Authorization failed: ") : L("网盘连接设置有问题：", "Drive setup problem: ")) + error)
            notify(L("网盘连接需要处理", "Cloud connection needs attention"), L("请在 Gigaferry 里修复连接", "Fix the connection in Gigaferry"))
            recordHistory(job)
        case .permission, .cardRead, .sharedReadOnly, .destMissing, .sourceMissing, .storageFull, .nameClash:
            // Retrying won't help until the user does something: fail at once with a plain explanation + one fix
            job.status = .failed
            let info = TransferJob.info(for: kind, job: job)
            addLog(.error, "✗ " + info.headline + " · " + job.sourceLabel + " — " + error)
            // Per-task failures are reported once in the end-of-queue summary (QueueLive); storage alerts stay immediate
            if kind == .storageFull { notify(info.headline, job.sourceLabel) }
            recordHistory(job)
        case .offline:
            // Waits for the connection (NWPathMonitor resumes it); a timer is the fallback. Doesn't use up retries.
            job.status = .waitingRetry
            job.resumeAfter = Date().addingTimeInterval(1800)
            addLog(.warn, L("网络断开，等网络恢复后自动继续：", "Offline — will continue when the connection is back: ") + job.sourceLabel)
        case .other:
            let n = job.autoRetries ?? 0
            let maxN = Self.maxAutoRetries(job)
            if autoRetryEnabled && n < maxN {
                let delay = Self.retryDelay(n)
                job.autoRetries = n + 1
                job.status = .waitingRetry
                job.resumeAfter = Date().addingTimeInterval(delay)
                addLog(.warn, L("传输出错，将在 \(Int(delay / 60)) 分钟后自动重试（第 \(n + 1)/\(maxN) 次）：",
                                "Transfer error; auto-retry in \(Int(delay / 60)) min (\(n + 1)/\(maxN)): ") + "\(job.sourceLabel): \(error)")
            } else {
                job.status = .failed
                addLog(.error, "✗ " + L("失败：", "Failed: ") + "\(job.sourceLabel): \(error)")
                recordHistory(job)   // reported in the end-of-queue summary (no per-task notification)
            }
        }
        updateKeepAwake()
        scheduleSave()
    }

    /// App auto-retry delays: 2, 10, 30 minutes, then every 30 minutes (count: Settings → Automatic retries).
    nonisolated static let retryDelays: [TimeInterval] = [120, 600, 1800]

    private func checkTimedResumes() {
        let now = Date()
        pruneCaps(now: now)
        if let until = pausedUntil, now >= until {
            addLog(.info, L("暂停时间到，队列继续", "Pause time is up — queue resumes"))
            resumeAll()
        }
        var changed = false
        for i in jobs.indices where jobs[i].status == .waitingDailyCap || jobs[i].status == .waitingRetry {
            if let t = jobs[i].resumeAfter, now >= t {
                jobs[i].status = .queued; jobs[i].resumeAfter = nil; changed = true
            }
        }
        if changed { scheduleSave() }
    }

    /// 手动立即续传（不等 24 小时 / 不等自动重试）
    func resumeDailyCapNow(_ id: UUID) {
        if let j = jobs.first(where: { $0.id == id }) { clearCap(for: j) } else { dailyCapUntil = nil }
        retry(id)
    }

    // MARK: - 历史记录（持久化，清除队列也不会丢）

    private func loadHistory() {
        guard let data = try? Data(contentsOf: AppPaths.historyFile) else { return }
        let dec = JSONDecoder()
        if let h = try? dec.decode([TransferJob].self, from: data) {
            history = h
            // v1.4: v1.3 never cleared `verified` after a failed check; make those failures explicit
            var migrated = 0
            for i in history.indices where history[i].migrateLegacyVerify() { migrated += 1 }
            if migrated > 0 { scheduleHistorySave() }
        }
    }
    func recordHistory(_ job: TransferJob) {
        if job.sourceLabel.hasPrefix("__selftest") && ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST"] == nil { return }
        if let i = history.firstIndex(where: { $0.id == job.id }) { history[i] = job }
        else { history.insert(job, at: 0) }
        if history.count > 5000 { history.removeLast(history.count - 5000) }
        scheduleHistorySave()
    }
    func removeHistory(_ ids: Set<UUID>) { history.removeAll { ids.contains($0.id) }; scheduleHistorySave() }
    func clearHistory() { history.removeAll(); scheduleHistorySave() }
    func scheduleHistorySave() {
        historySaveThrottle?.cancel()
        historySaveThrottle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.saveHistory()
        }
    }
    func saveHistory() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(history) { try? data.write(to: AppPaths.historyFile, options: .atomic) }
    }

    // MARK: - 外接设备识别

    @Published var externalVolumes: [VolumeInfo] = []
    @Published var newlyMounted: VolumeInfo? = nil

    /// Test runs (GIGAFERRY_DATA_DIR) never react to the Mac's real drives being mounted or unmounted:
    /// only their own CFTEST_ volumes are looked at, so a card the owner inserts is never read by a test copy.
    nonisolated static func testRunIgnoresVolume(_ url: URL?) -> Bool {
        guard isTestDataDir else { return false }
        guard let url else { return true }
        return !url.lastPathComponent.hasPrefix("CFTEST_")
    }

    private func startVolumeWatch() {
        IngestPrefs.migrateLegacyIfNeeded()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                if Self.testRunIgnoresVolume(url) { return }
                // Classification (camera card / disk image / Time Machine…) runs in the background. Once it's known:
                // a card that tasks (or checks) were waiting for came back → resume them (v1.4 jobs) instead of
                // offering it as a new card; otherwise offer it / open the import sheet (v1.4 ingest).
                self.scanVolumes { [weak self] in
                    guard let self else { return }
                    if let url, self.resumeJobsWaiting(forVolumeAt: url) { return }
                    self.volumeDidMount(url)
                }
            }
        }
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                if Self.testRunIgnoresVolume(url) { return }
                self.handleVolumeUnmounted(url)   // v1.4: running card task → waits for the card
                self.scanVolumes { [weak self] in
                    guard let self, let n = self.newlyMounted else { return }
                    if !self.externalVolumes.contains(where: { $0.identity == n.identity }) { self.newlyMounted = nil }
                }
            }
        }
        scanVolumes { [weak self] in self?.offerFakeInsertIfRequested() }
    }

    private var volumeScanGen = 0
    private var volumeScanWaiters: [() -> Void] = []
    var volumeKindCache: [String: (VolumeKind, CardFormat?)] = [:]   // path|uuid → classification

    /// Reads volume metadata and top-level folder names only (never the files on a card). Disk images (including
    /// Gigaferry's own DMG), network shares and Time Machine disks are left out. `then` runs once the list is published.
    func scanVolumes(then: (() -> Void)? = nil) {
        volumeScanGen += 1
        let gen = volumeScanGen
        if let then { volumeScanWaiters.append(then) }
        let cache = volumeKindCache
        let own = (try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeURLKey]))?.volume
        Task { [weak self] in
            let (result, finalCache) = await Task.detached(priority: .userInitiated) { () -> ([VolumeInfo], [String: (VolumeKind, CardFormat?)]) in
                var newCache = cache
                var out: [VolumeInfo] = []
                for var v in QueueEngine.mountedVolumeCandidates() {
                    let key = v.url.path + "|" + (v.uuid ?? "")
                    let cls = FakeCards.isFakeDrive(v.url) ? (VolumeKind.drive, nil)
                        : newCache[key] ?? VolumeClassifier.classify(v.url, ownBundleVolume: own, fake: FakeCards.isFake(v.url))
                    newCache[key] = cls
                    v.kind = cls.0; v.format = cls.1
                    if v.kind == .cameraCard || v.kind == .drive { out.append(v) }
                }
                let sorted = out.sorted { a, b in
                    a.isCameraCard != b.isCameraCard ? a.isCameraCard : a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return (sorted, newCache)
            }.value
            guard let self, gen == self.volumeScanGen else { return }
            self.volumeKindCache = finalCache
            if self.externalVolumes != result { self.externalVolumes = result }
            let waiters = self.volumeScanWaiters
            self.volumeScanWaiters = []
            waiters.forEach { $0() }
        }
    }

    func dismissNewlyMounted() { newlyMounted = nil }

    /// Back up one external drive: opens the card import sheet (shoot name, camera, what to copy)
    func backupVolume(_ vol: VolumeInfo) {
        CardImportPanel.open(engine: self, cards: [CardSource(vol)])
        if newlyMounted?.identity == vol.identity { newlyMounted = nil }
    }

    /// Back up every camera card (not other drives, not muted cards): one import sheet with all of them
    func backupAllExternal() {
        let cards = offerableCards
        guard !cards.isEmpty else { return }
        CardImportPanel.open(engine: self, cards: cards.map { CardSource($0) })
        newlyMounted = nil
    }

    // MARK: - 保持唤醒 / 通知 / 开机启动

    /// Holds a power assertion while the queue has work that needs the Mac awake (transferring, checking,
    /// waiting to retry, queued). Not held through a 24 h daily-cap wait. Changes are logged to events.log.
    func updateKeepAwake() {
        let reason = keepAwakeReason()
        if let reason, sleepAssertion == nil {
            // 原生电源断言：传输期间阻止系统/显示器空闲睡眠（比 caffeinate 更干净）
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Gigaferry is transferring files")
            live.keepAwakeReason = reason
            addLog(.info, L("保持唤醒（", "Keeping the Mac awake (") + reason + L("）", ")"))
        } else if reason == nil, let a = sleepAssertion {
            ProcessInfo.processInfo.endActivity(a)
            sleepAssertion = nil
            live.keepAwakeReason = nil
            addLog(.info, dailyCapUntil != nil
                   ? L("等待每日上限期间允许 Mac 睡眠，醒来后队列自动继续", "Mac may sleep during the daily-cap wait; the queue resumes when it wakes")
                   : L("不再阻止 Mac 睡眠", "Mac may sleep again"))
        } else if let reason, reason != live.keepAwakeReason {
            live.keepAwakeReason = reason
        }
    }

    private var useSystemNotifications = false
    private func setupNotifications() {
        // 只有作为正式 .app 运行时才能用系统通知中心（点通知可回到 App）；否则退回 osascript
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil,
              !Self.suppressSystemNotifications else { return }
        let c = UNUserNotificationCenter.current()
        c.delegate = NotificationRouter.shared
        c.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async { self?.useSystemNotifications = granted }
        }
    }

    func notify(_ title: String, _ text: String) {
        guard notificationsEnabled else { return }
        live.notifyCount += 1
        live.lastNotification = (title, text)
        // Test runs (self-tests, GIGAFERRY_DATA_DIR) only log what would have been shown
        guard !Self.suppressSystemNotifications else { addLog(.info, "[notification] \(title) — \(text)"); return }
        if useSystemNotifications {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = text
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(text))\" with title \"\(esc(title))\""]
        try? p.run()
    }
    private func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    /// 开机自动启动（重启后队列会自动续传）。返回错误说明，成功返回 nil
    func setLaunchAtLogin(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            addLog(.info, on ? L("已开启开机自动启动", "Launch at login enabled") : L("已关闭开机自动启动", "Launch at login disabled"))
            objectWillChange.send()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - 构造 rclone 参数

    func buildConfig(_ s: TransferSettings) -> [String: Any] {
        var c: [String: Any] = [:]
        c["Transfers"] = s.transfers
        c["Checkers"] = s.checkers
        c["MaxBacklog"] = s.maxBacklog
        if !s.orderBy.isEmpty { c["OrderBy"] = s.orderBy }
        // TPSLimit / BwLimit are process-wide in rclone and ignored per job: they're set on the rcd command line
        // (daemonExtraArgs) and live with core/bwlimit (Bandwidth.swift).
        if !s.maxTransfer.isEmpty {
            c["MaxTransfer"] = s.maxTransfer
            c["CutoffMode"] = s.cutoffMode.rawValue
        }
        // "Retries" is a CLI-only loop (the rc API runs each copy once); Gigaferry's own automatic retries replace it.
        c["LowLevelRetries"] = s.lowLevelRetries
        c["CheckFirst"] = s.checkFirst
        if s.checksum { c["CheckSum"] = true }
        if s.ignoreExisting { c["IgnoreExisting"] = true }
        if s.updateOlder { c["UpdateOlder"] = true }
        if s.immutable { c["Immutable"] = true }
        if s.trackRenames { c["TrackRenames"] = true }
        if s.sizeOnly { c["SizeOnly"] = true }
        c["BufferSize"] = "\(s.bufferSizeMiB)Mi"
        if s.multiThreadStreams != 4 { c["MultiThreadStreams"] = s.multiThreadStreams }
        return c
    }

    /// 系统垃圾文件规则。注意：不能写成 "**/.DS_Store"——那样匹配不到储存卡根目录的垃圾文件（已实测）
    static let junkRules = [".DS_Store", "._*", ".Spotlight-V100/**", ".Trashes/**", ".fseventsd/**",
                            ".TemporaryItems/**", ".DocumentRevisions-V100/**", ".apdisk",
                            "Thumbs.db", "desktop.ini", "$RECYCLE.BIN/**", "System Volume Information/**",
                            JunkFiles.timeMachineOptOut]

    func excludeRules(_ s: TransferSettings) -> [String] {
        var excludes: [String] = []
        if s.excludeSystemJunk { excludes += Self.junkRules }
        excludes += s.customExcludes.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return excludes
    }

    func buildFilter(_ s: TransferSettings) -> [String: Any]? {
        let excludes = excludeRules(s)
        var f: [String: Any] = [:]
        if !excludes.isEmpty { f["ExcludeRule"] = excludes }
        if !s.minAge.isEmpty { f["MinAge"] = s.minAge }
        return f.isEmpty ? nil : f
    }

    /// 若 Fs 是 Google Drive 远端，则用连接字符串注入后端参数（chunk_size 等）。
    /// `name` may already carry parameters (a Shared drive: "gdrive,team_drive=0AAA"); the lookup uses the base remote
    /// and the parameters are appended → "gdrive,team_drive=0AAA,chunk_size=…:path".
    func fsWithBackendParams(_ base: String, settings s: TransferSettings) -> String {
        guard let colon = base.firstIndex(of: ":"), !base.hasPrefix("/") else { return base }  // 本地路径
        let name = String(base[..<colon])
        guard let remote = remote(named: name), remote.isDrive else { return base }
        var params: [String] = []
        params.append("chunk_size=\(s.driveChunkSizeMiB)Mi")
        params.append("upload_cutoff=\(s.driveUploadCutoffMiB)Mi")
        params.append("pacer_min_sleep=\(s.pacerMinSleepMs)ms")
        params.append("pacer_burst=\(s.pacerBurst)")
        if s.stopOnUploadLimit { params.append("stop_on_upload_limit=true") }
        if s.serverSideAcrossConfigs { params.append("server_side_across_configs=true") }
        let rest = String(base[base.index(after: colon)...])
        return "\(name),\(params.joined(separator: ",")):\(rest)"
    }

    /// 生成“等效 rclone 命令”预览（透明 + 教学）
    func previewCommand(_ s: TransferSettings, src: String = L("<来源>", "<source>"), dst: String = L("<网盘目的地>", "<cloud destination>")) -> String {
        var args = ["rclone", "copy", "\"\(src)\"", "\"\(dst)\""]
        args += ["--transfers", "\(s.transfers)", "--checkers", "\(s.checkers)"]
        args += ["--drive-chunk-size", "\(s.driveChunkSizeMiB)Mi"]
        if s.driveUploadCutoffMiB != 8 { args += ["--drive-upload-cutoff", "\(s.driveUploadCutoffMiB)Mi"] }
        args += ["--tpslimit", trimNum(s.tpsLimit)]
        if s.tpsLimitBurst != 20 { args += ["--tpslimit-burst", "\(s.tpsLimitBurst)"] }
        if !s.bwLimit.isEmpty { args += ["--bwlimit", "\"\(s.bwLimit)\""] }
        if !s.maxTransfer.isEmpty { args += ["--max-transfer", s.maxTransfer, "--cutoff-mode", s.cutoffMode.rawValue.lowercased()] }
        if s.stopOnUploadLimit { args += ["--drive-stop-on-upload-limit"] }
        if s.checkFirst { args += ["--check-first"] }
        if s.checksum { args += ["--checksum"] }
        if s.ignoreExisting { args += ["--ignore-existing"] }
        if s.trackRenames { args += ["--track-renames"] }
        if s.immutable { args += ["--immutable"] }
        switch UploadNaming.conflict {   // Settings → Same name already in the cloud (uploads)
        case .moveAside:
            let remoteWord = L("网盘", "remote"), timeWord = L("时间", "time")
            args += ["--backup-dir", "\"<" + remoteWord + ">:" + Self.replacedFolder + "/<" + timeWord + ">/…\""]
        case .renameOld: args += ["--suffix", "\"\(UploadNaming.oldSuffix())\"", "--suffix-keep-extension"]
        case .skip: if !s.ignoreExisting { args += ["--ignore-existing"] }
        case .overwrite: break
        }
        if !s.orderBy.isEmpty { args += ["--order-by", "\"\(s.orderBy)\""] }
        args += ["--low-level-retries", "\(s.lowLevelRetries)"]
        args += ["--buffer-size", "\(s.bufferSizeMiB)Mi"]
        if s.excludeSystemJunk { args += ["--exclude", "\".DS_Store\"", "--exclude", "\"._*\"", "--exclude", "\".Spotlight-V100/**\"", "…"] }
        if !s.minAge.isEmpty { args += ["--min-age", s.minAge] }
        args += ["-P"]
        return args.joined(separator: " ")
    }
    private func trimNum(_ d: Double) -> String {
        d == d.rounded() ? String(Int(d)) : String(d)
    }

    // MARK: - 持久化

    func commit(_ job: TransferJob) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[i] = job
    }

    func applyPreset(_ preset: Preset) {
        settings = preset.settings
        selectedPresetID = preset.id
        scheduleSave()
    }

    // MARK: - 测速

    func runSpeedTest(_ tester: SpeedTester, remoteName: String, includeDownload: Bool) async {
        guard let client else {
            tester.error = L("引擎未就绪，无法测速", "Engine not ready"); tester.phase = .failed; return
        }
        if activeJob != nil {
            tester.error = L("正在传输。先暂停队列再测速。", "A transfer is running. Pause the queue to test."); tester.phase = .failed; return
        }
        let base = settings
        let isDrive = remote(named: remoteName)?.isDrive ?? false
        runtime.speedTestRunning = true
        applyBandwidthIfNeeded(force: true)
        defer { runtime.speedTestRunning = false; applyBandwidthIfNeeded(force: true) }
        await tester.run(client: client, remoteName: remoteName, isDrive: isDrive,
                         baseSettings: base, baseConfig: buildConfig(base), ramBytes: totalRAMBytes,
                         includeDownload: includeDownload,
                         fsFor: { [weak self] fs in self?.fsWithBackendParams(fs, settings: base) ?? fs })
    }

    func applyRecommended(_ s: TransferSettings) {
        var s = s
        s.bwLimit = settings.bwLimit   // the recommendation never wipes the user's speed limit / timetable
        settings = s
        scheduleSave()
        addLog(.success, L("已应用测速推荐参数", "Applied recommended settings"))
    }

    // MARK: - App 内连接网盘（无需终端）

    @Published var connecting = false
    @Published var connectLog = ""
    /// 连接/切换通道的进度说明（给界面显示）
    @Published var connectPhase = ""
    /// The Google sign-in link rclone printed ("go to the following link: …") — the UI offers Open / Copy.
    @Published var connectAuthURL: URL? = nil
    /// When the current sign-in started (elapsed timer, "Stuck?" panel after 60 s).
    @Published var connectStartedAt: Date? = nil
    /// 最近一次连接失败的原因（给界面显示）
    var lastConnectFailure: String? = nil
    /// The same failure as a structured diagnosis (title, fix, fix button), when we recognise it.
    var lastConnectDiagnosis: GoogleDiagnosis? = nil
    /// A brand-new remote that signed in but failed its test (API off, Drive box unticked…): kept so "Test again" works.
    var lastConnectUnverifiedRemote: String? = nil
    /// 最近一次连接成功后的测试结果（容量等）
    var lastConnectDetail: String? = nil
    /// Signed-in Google account per Drive remote (cached in prefs; see fetchAccountEmail).
    @Published var accountEmails: [String: String] = (Prefs.dictionary(forKey: "cf.accountEmails") as? [String: String]) ?? [:]
    var accountLookupsDone: Set<String> = []
    private(set) var connectProcess: Process?
    private var connectGeneration = 0
    /// The sheet that started the running sign-in. Several sheets can be open at once (onboarding, the own-key
    /// wizard, Sign in again), so only the owner may cancel it.
    private weak var connectOwner: AnyObject?
    /// Sign-in gives up after this long (kills the waiting rclone so port 53682 is freed).
    var connectTimeout: TimeInterval = 600
    /// Self-test hooks: a fake rclone for `config create` and a fake connection test (no network, no OAuth).
    var connectRcloneOverride: String? = nil
    var connectVerifyOverride: ((String) async -> (Bool, String))? = nil
    nonisolated static let pendingSuffix = "__cfnew"

    /// 某个网盘是否正被正在运行的任务使用
    func activeJob(using remoteName: String) -> TransferJob? {
        jobs.first { j in
            j.status == .running && [j.sourceFs, j.destFs].contains { self.remoteName(of: $0) == remoteName }
        }
    }

    /// 在 App 内驱动 rclone 完成 Google Drive OAuth：浏览器会自动弹出让用户授权。
    /// 安全做法：若同名网盘已存在，先授权到一个临时名字（xxx__cfnew），测试通过后才把新凭据换进原网盘；
    /// 授权失败 / 取消 / 测试不通过 → 原来的连接一点不动。原网盘名字不变，所以队列、历史、默认目的地都不受影响。
    /// A new remote is only reported as connected after it passes a test; if the test fails the remote is kept
    /// (its token is valid) and `lastConnectUnverifiedRemote` / `lastConnectDiagnosis` say what to fix.
    /// `allowSharedKey`: only when the user explicitly chose to move an own-key remote to rclone's shared key.
    /// `owner`: the sheet asking (only it can cancel this sign-in; see cancelConnect(owner:)).
    func connectDrive(name: String, clientID: String, clientSecret: String, useOwnClientID: Bool,
                      allowSharedKey: Bool = false, owner: AnyObject? = nil, completion: @escaping (Bool) -> Void) {
        guard let realRclone = rclonePath, let configPath else { completion(false); return }
        guard !connecting else {
            refuseConnect(L("另一个 Google 登录还在进行。先完成或取消它，再试一次。",
                            "Another Google sign-in is still running. Finish or cancel it, then try again."), completion: completion)
            return
        }
        connectOwner = owner
        lastConnectFailure = nil
        lastConnectDetail = nil
        lastConnectDiagnosis = nil
        lastConnectUnverifiedRemote = nil
        let existing = remotes.first(where: { $0.name == name })
        let exists = existing != nil
        if exists, let busy = activeJob(using: name) {
            lastConnectFailure = L("「\(name)」正在传输（\(busy.sourceLabel)）。请等它传完，或先暂停，再切换。",
                                   "“\(name)” is transferring (\(busy.sourceLabel)). Wait for it to finish or pause it, then switch.")
            addLog(.warn, lastConnectFailure!)
            completion(false); return
        }
        if let existing, existing.usesOwnClient, !useOwnClientID, !allowSharedKey {
            lastConnectFailure = L("「\(name)」用的是你自己的通道，Gigaferry 不会悄悄把它换回 rclone 公用通道。",
                                   "“\(name)” uses your own key; Gigaferry won't quietly move it back to rclone's shared key.")
            addLog(.warn, lastConnectFailure!)
            completion(false); return
        }
        let target = exists ? name + Self.pendingSuffix : name
        connecting = true
        connectLog = ""
        connectAuthURL = nil
        connectStartedAt = Date()
        connectGeneration += 1
        connectPhase = L("正在打开浏览器…", "Opening your browser…")

        // A sign-in left over from a crash would still hold port 53682
        let leftovers = RcloneDaemon.killOrphans(configPath: configPath)
        if leftovers > 0 { addLog(.warn, L("已关闭 \(leftovers) 个遗留的登录进程", "Stopped \(leftovers) leftover sign-in process(es)")) }
        // 清掉上次没完成的临时项（只删本地配置，不动云端数据）
        if exists { runRcloneConfig(["config", "delete", target]) }

        addLog(.info, L("开始连接 Google Drive（", "Connecting Google Drive (") + (useOwnClientID ? L("你自己的通道", "your own key") : L("rclone 公用通道", "rclone shared key")) + L("），浏览器将自动打开进行授权…", "); a browser will open for authorization…"))
        var args = ["config", "create", target, "drive", "scope=drive", "--config", configPath]
        if useOwnClientID {
            args.append("client_id=\(clientID)")
            args.append("client_secret=\(clientSecret)")
        }
        launchConnect(rclone: connectRcloneOverride ?? realRclone, args: args, name: name, target: target, exists: exists,
                      ownKey: useOwnClientID, allowSharedKey: allowSharedKey, attempt: 0, completion: completion)
    }

    private func launchConnect(rclone: String, args: [String], name: String, target: String, exists: Bool, ownKey: Bool,
                               allowSharedKey: Bool, attempt: Int, completion: @escaping (Bool) -> Void) {
        let gen = connectGeneration
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rclone)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                self.connectLog += s
                if self.connectAuthURL == nil, let u = Self.parseAuthURL(self.connectLog) {
                    self.connectAuthURL = u
                    self.connectPhase = L("请在浏览器里登录 Google，最后点「继续 / 允许」…", "Sign in to Google in your browser, then click Continue / Allow…")
                }
                for line in s.split(separator: "\n") {
                    let t = line.trimmingCharacters(in: .whitespaces)
                    // 不把密钥/令牌写进日志
                    if t.isEmpty || t.contains("client_secret") || t.contains("access_token") || t.contains("GOCSPX-") { continue }
                    self.addLog(.info, "rclone: " + t)
                }
            }
        }
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                pipe.fileHandleForReading.readabilityHandler = nil
                if self.connectProcess === proc { self.connectProcess = nil }
                let exitedOK = proc.terminationStatus == 0
                Task { @MainActor in
                    await self.finishConnect(exitedOK: exitedOK, rclone: rclone, args: args, name: name, target: target, exists: exists,
                                             ownKey: ownKey, allowSharedKey: allowSharedKey, attempt: attempt, completion: completion)
                }
            }
        }
        do {
            try p.run()
            connectProcess = p
        } catch {
            connecting = false
            connectOwner = nil
            connectPhase = ""
            connectStartedAt = nil
            lastConnectFailure = L("无法启动 rclone：", "Failed to launch rclone: ") + error.localizedDescription
            addLog(.error, lastConnectFailure!)
            completion(false)
            return
        }
        // Hard timeout: an abandoned sign-in must not hold port 53682 forever
        DispatchQueue.main.asyncAfter(deadline: .now() + connectTimeout) { [weak self, weak p] in
            guard let self, let p, p.isRunning, self.connectGeneration == gen, self.connectProcess === p else { return }
            self.lastConnectDiagnosis = Self.make(.timeout)
            self.lastConnectFailure = self.lastConnectDiagnosis?.message
            self.addLog(.warn, L("登录超时，已停止等待", "Sign-in timed out; stopped waiting"))
            Self.stopProcess(p)
        }
    }

    private func finishConnect(exitedOK: Bool, rclone: String, args: [String], name: String, target: String, exists: Bool,
                               ownKey: Bool, allowSharedKey: Bool, attempt: Int, completion: @escaping (Bool) -> Void) async {
        var ok = false
        var created = false
        let targetCfg = try? await client?.call("config/get", ["name": target])
        if exitedOK, targetCfg?["token"] != nil { created = true }
        // Port 53682 held by an old sign-in of ours: stop it and try once more
        if !created, attempt == 0, lastConnectFailure == nil, connectLog.lowercased().contains("address already in use") {
            let n = RcloneDaemon.killOrphans(configPath: configPath)
            addLog(.warn, L("端口 53682 被占用，已关闭 \(n) 个遗留的登录进程，正在重试…", "Port 53682 busy; stopped \(n) leftover sign-in(s), retrying…"))
            try? await Task.sleep(nanoseconds: 800_000_000)
            connectLog = ""
            launchConnect(rclone: rclone, args: args, name: name, target: target, exists: exists, ownKey: ownKey,
                          allowSharedKey: allowSharedKey, attempt: 1, completion: completion)
            return
        }
        if created {
            connectPhase = L("授权完成，正在测试连接…", "Authorized — testing the connection…")
            connectAuthURL = nil
            if exists {
                ok = await swapRemoteCredentials(from: target, into: name, verify: connectVerifyOverride, allowSharedKey: allowSharedKey)
            } else {
                let (tOK, msg): (Bool, String)
                if let v = connectVerifyOverride { (tOK, msg) = await v(target) } else { (tOK, msg) = await testRemote(target) }
                if tOK {
                    ok = true
                    lastConnectDetail = msg
                } else {
                    // Honest result: signed in, but Drive isn't usable yet. Keep the remote (its token is valid).
                    lastConnectUnverifiedRemote = target
                    lastConnectDiagnosis = Self.diagnoseGoogleError(msg, ownKey: ownKey)
                    lastConnectFailure = L("已经登录，但测试没通过。", "Signed in, but the connection test failed.") + "\n"
                        + (lastConnectDiagnosis?.message ?? msg)
                }
            }
        } else {
            if exists {
                runRcloneConfig(["config", "delete", target])
            } else if targetCfg?["type"] != nil, targetCfg?["token"] == nil {
                // rclone may leave a half-made remote without a token: remove it (it didn't exist before)
                runRcloneConfig(["config", "delete", target])
            }
            if lastConnectFailure == nil {
                if let d = Self.diagnoseGoogleError(connectLog, ownKey: ownKey) {
                    lastConnectDiagnosis = d
                    lastConnectFailure = d.message
                } else {
                    lastConnectFailure = L("浏览器里的授权没有完成（被取消、关掉了页面，或 Google 拒绝了）。",
                                           "Authorization in the browser didn't complete (canceled, page closed, or Google refused).")
                }
            }
        }
        await refreshRemotes()
        connecting = false
        connectOwner = nil
        connectPhase = ""
        connectAuthURL = nil
        connectStartedAt = nil
        if ok {
            defaultDestRemote = name
            authProblem = nil
            lastConnectDiagnosis = nil
            scheduleSave()
            // The new sign-in may be a different Google account: forget the cached email and look it up again
            forgetAccountEmail(name)
            refreshAccountEmails()
            addLog(.success, L("已连接网盘：", "Connected: ") + name + (ownKey ? L("（你自己的通道）", " (your own key)") : ""))
        } else {
            addLog(.error, L("连接未完成：", "Connection did not complete: ") + (lastConnectFailure ?? "")
                        + (exists ? L(" 原来的连接没有改动。", " The existing connection was left unchanged.") : ""))
        }
        completion(ok)
    }

    /// Answers a second caller while a sign-in is running, without touching the running sign-in's state:
    /// the refusal is visible only inside this synchronous completion, then the previous values come back.
    private func refuseConnect(_ message: String, completion: (Bool) -> Void) {
        addLog(.warn, message)
        let saved = (lastConnectFailure, lastConnectDiagnosis, lastConnectUnverifiedRemote, lastConnectDetail)
        lastConnectFailure = message
        lastConnectDiagnosis = nil
        lastConnectUnverifiedRemote = nil
        lastConnectDetail = nil
        completion(false)
        (lastConnectFailure, lastConnectDiagnosis, lastConnectUnverifiedRemote, lastConnectDetail) = saved
    }

    /// The sign-in link rclone prints: "go to the following link: http://127.0.0.1:53682/auth?state=…"
    nonisolated static func parseAuthURL(_ text: String) -> URL? {
        guard let re = try? NSRegularExpression(pattern: "https?://(?:127\\.0\\.0\\.1|localhost):[0-9]+/auth\\?state=[A-Za-z0-9_\\-]+"),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range, in: text) else { return nil }
        return URL(string: String(text[r]))
    }

    /// SIGTERM, then SIGKILL if it is still alive 2 s later (only for a process we started)
    private static func stopProcess(_ p: Process) {
        guard p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak p] in
            if let p, p.isRunning, p.processIdentifier == pid { kill(pid, SIGKILL) }
        }
    }

    /// Stops the sign-in that is waiting for the browser.
    /// `owner`: when given, only the sheet that started the sign-in can stop it (another sheet's Cancel is ignored).
    /// `diagnosis`: what the user saw in the browser (picked from "Google shows an error page?"), reported as the failure.
    /// Does nothing once rclone has finished and the connection is being tested (that step takes a few seconds).
    func cancelConnect(owner: AnyObject? = nil, diagnosis: GoogleDiagnosis? = nil) {
        guard connecting, let p = connectProcess, p.isRunning else { return }
        if let owner, connectOwner !== owner { return }
        lastConnectDiagnosis = diagnosis
        lastConnectFailure = diagnosis?.message ?? L("已取消。", "Canceled.")
        Self.stopProcess(p)
        addLog(.warn, diagnosis.map { L("已停止等待登录：", "Stopped waiting for sign-in: ") + $0.title } ?? L("已取消连接", "Connection canceled"))
    }

    /// True while the sign-in started by `owner` is still waiting for the browser (its Cancel can stop it)
    func isWaitingForBrowser(owner: AnyObject? = nil) -> Bool {
        guard connecting, let p = connectProcess, p.isRunning else { return false }
        return owner == nil || connectOwner === owner
    }

    /// 同步运行一个 rclone config 子命令（只改本地配置文件）
    @discardableResult
    func runRcloneConfig(_ args: [String]) -> Bool {
        guard let rclonePath, let configPath else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rclonePath)
        p.arguments = args + ["--config", configPath]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { return false }
        return p.terminationStatus == 0
    }

    /// 修改前先备份 rclone 配置文件（只留最近 10 份，权限 600）
    @discardableResult
    func backupRcloneConfig() -> URL? {
        guard let configPath else { return nil }
        let fm = FileManager.default
        let dir = AppPaths.supportDir.appendingPathComponent("rclone-config-backups", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let dst = dir.appendingPathComponent("rclone-\(f.string(from: Date())).conf")
        try? fm.removeItem(at: dst)
        guard (try? fm.copyItem(at: URL(fileURLWithPath: configPath), to: dst)) != nil else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        let all = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("rclone-") }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in all.dropFirst(10) { try? fm.removeItem(at: old) }
        return dst
    }

    /// 把临时网盘（刚授权好的）的 client_id / secret / 令牌换进正式网盘。
    /// 正式网盘的名字和其他设置（共享盘、根目录等）都不变。换完要测试通过；不通过就自动还原成原来的凭据。
    /// Refuses to move an own-key remote onto the shared key (empty client_id) unless `allowSharedKey`.
    /// `verify` 只在自检里替换（自检不连真实网盘）。
    func swapRemoteCredentials(from temp: String, into name: String,
                               verify: ((String) async -> (Bool, String))? = nil, allowSharedKey: Bool = false) async -> Bool {
        guard let client else { return false }
        guard let newCfg = try? await client.call("config/get", ["name": temp]),
              let oldCfg = try? await client.call("config/get", ["name": name]),
              newCfg["token"] != nil else {
            lastConnectFailure = L("读不到刚授权好的配置。", "Couldn't read the newly authorized config.")
            return false
        }
        let oldID = ((oldCfg["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let newID = ((newCfg["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        if !oldID.isEmpty, newID.isEmpty, !allowSharedKey {
            _ = try? await client.call("config/delete", ["name": temp])
            lastConnectFailure = L("「\(name)」用的是你自己的通道，Gigaferry 不会悄悄把它换回 rclone 公用通道。原来的连接没有改动。",
                                   "“\(name)” uses your own key; Gigaferry won't quietly move it back to rclone's shared key. The existing connection is unchanged.")
            return false
        }
        backupRcloneConfig()
        let keys = ["client_id", "client_secret", "token"]
        func params(_ cfg: [String: Any]) -> [String: Any] {
            var p: [String: Any] = ["config_refresh_token": "false"]
            for k in keys { p[k] = (cfg[k] as? String) ?? "" }
            return p
        }
        func apply(_ cfg: [String: Any]) async -> Bool {
            _ = try? await client.call("fscache/clear")
            _ = try? await client.call("config/update", ["name": name, "parameters": params(cfg),
                                                          "opt": ["nonInteractive": true, "noObscure": true]])
            _ = try? await client.call("fscache/clear")
            guard let now = try? await client.call("config/get", ["name": name]) else { return false }
            return keys.allSatisfy { ((now[$0] as? String) ?? "") == ((cfg[$0] as? String) ?? "") }
        }
        guard await apply(newCfg) else {
            _ = await apply(oldCfg)
            lastConnectFailure = L("写入新凭据失败，已还原。", "Failed to write the new credentials; restored.")
            return false
        }
        let (ok, msg): (Bool, String)
        if let verify { (ok, msg) = await verify(name) } else { (ok, msg) = await testRemote(name) }
        if !ok {
            _ = await apply(oldCfg)
            _ = try? await client.call("config/delete", ["name": temp])
            lastConnectDiagnosis = Self.diagnoseGoogleError(msg, ownKey: !newID.isEmpty)
            lastConnectFailure = L("新登录测试没通过，已还原成原来的连接。", "The new sign-in failed its test; restored the previous connection.")
                + "\n" + (lastConnectDiagnosis?.message ?? msg)
            return false
        }
        _ = try? await client.call("config/delete", ["name": temp])
        addLog(.success, L("已更新「\(name)」的登录凭据 · ", "Updated sign-in for “\(name)” · ") + msg)
        lastConnectDetail = msg
        return true
    }

    // MARK: - 浏览网盘（文件管理器）

    /// 列目录；失败返回 nil（区分“空文件夹”和“读取失败”）
    func listPath(remote: String, path: String) async -> [RemoteEntry]? {
        if remote == NASPaths.spec {   // the paired Gigaferry NAS (NASFiles.swift)
            let r = await NASPaths.list(path)
            if r.entries == nil { lastListError = r.error }
            return r.entries
        }
        guard let client else { return nil }
        let resp: [String: Any]
        do {
            resp = try await client.call("operations/list",
                ["fs": "\(remote):", "remote": path, "opt": [:]], timeout: 180)
        } catch {
            lastListError = error.localizedDescription
            return nil
        }
        guard let arr = resp["list"] as? [[String: Any]] else { return [] }
        let entries = arr.map { e in
            RemoteEntry(name: e["Name"] as? String ?? "",
                        path: e["Path"] as? String ?? "",
                        size: (e["Size"] as? NSNumber)?.int64Value ?? 0,
                        isDir: e["IsDir"] as? Bool ?? false,
                        modTime: Format.parseModTime(e["ModTime"] as? String),
                        fileID: e["ID"] as? String,
                        mimeType: e["MimeType"] as? String)
        }
        return entries.sorted {
            if $0.isDir != $1.isDir { return $0.isDir && !$1.isDir }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var lastListError: String? = nil

    /// 递归计算某个网盘路径的总大小（用于"计算大小/简介"）
    func sizePath(remote: String, path: String) async -> (bytes: Int64, count: Int)? {
        guard let client else { return nil }
        let fs = path.isEmpty ? "\(remote):" : "\(remote):\(path)"
        guard let resp = try? await client.call("operations/size", ["fs": fs], timeout: 1800) else { return nil }
        let bytes = (resp["bytes"] as? NSNumber)?.int64Value ?? 0
        let count = (resp["count"] as? NSNumber)?.intValue ?? 0
        return (bytes, count)
    }

    /// Google Drive 网页链接（只读取文件 ID，不会创建分享链接）
    func driveWebURL(remote: String, path: String, isDir: Bool) async -> URL? {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty {
            if let id = RemoteSpec.teamDrive(remote) { return URL(string: "https://drive.google.com/drive/folders/\(id)") }
            return URL(string: "https://drive.google.com/drive/my-drive")
        }
        guard let client,
              let r = try? await client.call("operations/stat", ["fs": "\(remote):", "remote": clean], timeout: 60),
              let item = r["item"] as? [String: Any], let id = item["ID"] as? String, !id.isEmpty else { return nil }
        let dir = item["IsDir"] as? Bool ?? isDir
        return URL(string: dir ? "https://drive.google.com/drive/folders/\(id)" : "https://drive.google.com/file/d/\(id)/view")
    }

    /// 打开一个任务的网盘目的地（Google Drive 网页）
    func openInDriveWeb(fs: String) {
        guard let name = remoteName(of: fs), remote(named: name)?.isDrive == true,
              let c = fs.firstIndex(of: ":") else { return }
        let path = String(fs[fs.index(after: c)...])
        let spec = RemoteSpec.of(fs: fs) ?? name   // a Shared drive's paths only exist inside that drive
        Task { [weak self] in
            if let url = await self?.driveWebURL(remote: spec, path: path, isDir: true) {
                NSWorkspace.shared.open(url)
            } else {
                self?.addLog(.warn, L("在网盘里找不到这个位置（可能还没开始传或已被删除）：", "Couldn't find this location in the cloud (not started yet, or deleted): ") + fs)
            }
        }
    }

    /// 测试某个网盘连接是否可用（返回是否成功 + 说明）
    func testRemote(_ name: String) async -> (Bool, String) {
        guard let client else { return (false, L("引擎未就绪", "Engine not ready")) }
        do {
            let about = try await client.call("operations/about", ["fs": "\(name):"], timeout: 60)
            authProblem = nil
            let total = (about["total"] as? NSNumber)?.int64Value
            let used = (about["used"] as? NSNumber)?.int64Value
            if let total, let used {
                return (true, L("连接正常 · 已用 ", "OK · used ") + Format.bytes(used) + L(" / 共 ", " / ") + Format.bytes(total))
            }
            return (true, L("连接正常", "OK"))
        } catch {
            // 有些后端不支持 about，退回列根目录
            if (try? await client.call("operations/list", ["fs": "\(name):", "remote": "", "opt": ["recurse": false]], timeout: 60)) != nil {
                authProblem = nil
                return (true, L("连接正常（该网盘不支持容量查询）", "OK (this remote doesn't report quota)"))
            }
            let raw = error.localizedDescription
            if let d = Self.diagnoseGoogleError(raw, ownKey: remote(named: name)?.usesOwnClient) {
                return (false, d.message + "\n" + raw)
            }
            return (false, L("连接失败：", "Connection failed: ") + raw)
        }
    }

    func makeFolder(remote: String, path: String) async -> Bool {
        if remote == NASPaths.spec {
            guard let abs = NASPaths.absolute(path), (try? await NASLink.shared.mkdir(abs)) != nil else { return false }
            addLog(.info, L("已在 NAS 上新建文件夹：", "Created a folder on the NAS: ") + abs)
            return true
        }
        guard let client else { return false }
        let ok = (try? await client.call("operations/mkdir", ["fs": "\(remote):", "remote": path])) != nil
        if ok { addLog(.info, L("已新建文件夹：", "Created folder: ") + "\(remote):\(path)") }
        return ok
    }

    @discardableResult
    func deleteEntry(remote: String, entry: RemoteEntry) async -> Bool {
        if remote == NASPaths.spec {   // never a hard delete: into the NAS's _Gigaferry-trash
            guard let abs = NASPaths.absolute(entry.path), let c = NASLink.shared.apiClient else { return false }
            do { _ = try await c.localDelete([abs]); addLog(.warn, L("已移到 NAS 的回收站：", "Moved to the NAS's trash: ") + abs); return true }
            catch { addLog(.error, L("删除失败：", "Delete failed: ") + abs + " — " + error.localizedDescription); return false }
        }
        guard let client else { return false }
        let endpoint = entry.isDir ? "operations/purge" : "operations/deletefile"
        do {
            _ = try await client.call(endpoint, ["fs": "\(remote):", "remote": entry.path], timeout: 600)
            addLog(.warn, L("已删除：", "Deleted: ") + "\(remote):\(entry.path)")
            return true
        } catch {
            addLog(.error, L("删除失败：", "Delete failed: ") + "\(remote):\(entry.path) — \(error.localizedDescription)")
            return false
        }
    }

    /// 删除一个网盘配置（只删本地配置项，不删除云端任何数据）
    func deleteRemote(_ name: String) {
        guard let rclonePath, let configPath else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rclonePath)
        p.arguments = ["config", "delete", name, "--config", configPath]
        try? p.run(); p.waitUntilExit()
        if let d = defaultDestRemote, RemoteSpec.base(d) == name { defaultDestRemote = nil }
        forgetAccountEmail(name)
        forgetAccountExtras(name)
        addLog(.info, L("已删除网盘配置：", "Removed remote: ") + name)
        Task { await refreshRemotes() }
    }

    // MARK: - 校验（rclone check，只读）

    @Published var verifyingJobs: Set<UUID> = []

    /// full = 逐个哈希比对（会把来源完整读一遍，较慢）；否则只核对文件清单和大小（很快）。
    /// 注：rclone 上传时本来就会对每个文件做 MD5 校验，所以「快速核对」主要确认没有漏传。
    func verify(_ id: UUID, full: Bool = true, automatic: Bool = false) {
        // Serial queue through the engine (operations/check): progress, cancel, keep-awake, resumes after relaunch
        enqueueVerify(id, full: full, automatic: automatic)
    }

    /// 从 rclone check 输出里提取“N 个一致 / N 个缺失 / N 处差异”
    nonisolated static func summarizeCheck(_ out: String) -> String {
        var parts: [String] = []
        for raw in out.split(separator: "\n") {
            let line = String(raw)
            if let r = line.range(of: #"(\d+) matching files"#, options: .regularExpression) {
                let n = line[r].split(separator: " ").first.map(String.init) ?? "?"
                parts.append(L("\(n) 个文件一致", "\(n) files match"))
            } else if let r = line.range(of: #"(\d+) files missing"#, options: .regularExpression) {
                let n = line[r].split(separator: " ").first.map(String.init) ?? "?"
                parts.append(L("\(n) 个文件缺失", "\(n) missing"))
            } else if let r = line.range(of: #"(\d+) differences found"#, options: .regularExpression) {
                let n = line[r].split(separator: " ").first.map(String.init) ?? "?"
                if n != "0" { parts.append(L("\(n) 处差异", "\(n) differences")) }
            } else if let r = line.range(of: #"(\d+) hashes could not be checked"#, options: .regularExpression) {
                let n = line[r].split(separator: " ").first.map(String.init) ?? "?"
                parts.append(L("\(n) 个无法比对哈希", "\(n) hashes not checked"))
            }
        }
        if parts.isEmpty {
            let tail = out.split(separator: "\n").suffix(2).joined(separator: " ")
            return tail.isEmpty ? L("无输出", "no output") : String(tail.prefix(200))
        }
        return parts.joined(separator: "，")
    }

    func scheduleSave() {
        saveThrottle?.cancel()
        saveThrottle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.save()
        }
    }

    func save(immediate: Bool = false) {
        guard stateLoaded else { return }   // 还没读到旧数据前绝不覆盖
        // 重启后可续传：不持久化易变的瞬时统计的“运行中”状态本身
        let persistJobs = jobs.map { j -> TransferJob in
            var c = j
            if c.status == .running { c.status = .queued; c.jobid = nil }
            // v1.4: older builds (1.3 and earlier) can't read "waitingForCard" (they'd set the whole queue aside): store it as paused + flag
            if c.status == .waitingForCard { c.status = .paused; c.savedWaitingForCard = true }
            return c
        }
        let st = PersistState(settings: settings, jobs: persistJobs, selectedPresetID: selectedPresetID,
                              defaultDestRemote: defaultDestRemote, defaultDestPath: defaultDestPath,
                              dailyCapUntil: dailyCapUntil, dailyUploads: [Self.dayKey(Date()): todayUploaded],
                              globalPaused: globalPaused ? true : nil, pausedUntil: pausedUntil,
                              speedLimitMBps: speedLimitMBps, storageFullSince: storageFullSince,
                              live: livePersist())
        if let data = try? JSONEncoder().encode(st) {
            try? data.write(to: AppPaths.stateFile, options: .atomic)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: AppPaths.stateFile) else { return }
        guard let st = try? JSONDecoder().decode(PersistState.self, from: data) else {
            // 读不懂就备份一份，避免被新数据覆盖后彻底丢失
            let bak = AppPaths.supportDir.appendingPathComponent("state.unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? data.write(to: bak)
            addLog(.warn, L("上次的队列文件无法读取，已备份为 ", "Previous queue file was unreadable; backed up as ") + bak.lastPathComponent)
            return
        }
        settings = st.settings
        selectedPresetID = st.selectedPresetID
        defaultDestRemote = st.defaultDestRemote
        defaultDestPath = st.defaultDestPath
        restoreLive(from: st)   // migrates the v1.3 global cap pause + per-day counter
        globalPaused = st.globalPaused ?? false
        pausedUntil = globalPaused ? st.pausedUntil : nil
        speedLimitMBps = st.speedLimitMBps
        storageFullSince = st.storageFullSince
        // 恢复：把“运行中”重置为排队以便自动续传；用户手动暂停的保持暂停
        jobs = st.jobs.map { j in
            var c = j
            if c.status == .running { c.status = .queued; c.jobid = nil }
            if c.savedWaitingForCard == true { c.status = c.status == .paused ? .waitingForCard : c.status; c.savedWaitingForCard = nil }
            c.migrateLegacyVerify()   // v1.4: a failed check recorded by v1.3 must not read as "verified"
            // v1.4: failures saved by v1.3 have no errorKind: classify their message, so the row names the real cause
            // ("Source not found" when the card was out) and a card task can resume when its card comes back
            if c.status == .failed, c.errorKind == nil, let e = c.error, !e.isEmpty {
                // Records from v1.3 are in Chinese or English only; the path check doesn't depend on the language at all
                // (the message is always "<Source not found in some language>" + the source path)
                let missing = e.hasPrefix("找不到来源") || e.hasPrefix("Source not found") || (c.sourceIsLocal && !c.sourceFs.isEmpty && e.hasSuffix(c.sourceFs))
                c.errorKind = missing ? .sourceMissing
                    : Self.classifyJobError(e, direction: c.direction, destIsLocal: c.destIsLocal, networkUp: true, sourceIsLocal: c.sourceIsLocal)
            }
            return c
        }
        // 旧版本留下的几百个单文件任务：合并成按文件夹的任务（并行传，队列也不会卡）
        coalesceQueuedFileJobs()
    }

    // MARK: - 数字解析

    private func i64(_ v: Any?) -> Int64 { (v as? NSNumber)?.int64Value ?? 0 }
    private func dbl(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
}

/// 点击系统通知 → 打开主窗口；App 在前台时也显示横幅
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .cfShowMainWindow, object: nil)
        }
        completionHandler()
    }
}

extension Notification.Name {
    static let cfShowMainWindow = Notification.Name("cfShowMainWindow")
}
