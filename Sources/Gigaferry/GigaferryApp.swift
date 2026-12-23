import AppKit
import Combine

enum AppSection: String, CaseIterable {
    case transfers, history, remotes, browse, organize, speedtest, settings, log, help
    var title: String {
        switch self {
        case .transfers: return L("传输队列", "Transfers")
        case .history: return L("历史记录", "History")
        case .remotes: return L("我的网盘", "Remotes")
        case .browse: return L("浏览网盘", "Browse")
        case .organize: return L("整理网盘", "Organize")
        case .speedtest: return L("速度与网络", "Speed & network")
        case .settings: return L("上传设置", "Settings")
        case .log: return L("运行日志", "Logs")
        case .help: return L("帮助 / 关于", "Help / About")
        }
    }
    var icon: String {
        switch self {
        case .transfers: return "arrow.up.arrow.down.circle"
        case .history: return "clock.arrow.circlepath"
        case .remotes: return "cloud"
        case .browse: return "folder"
        case .organize: return "wand.and.stars"
        case .speedtest: return "speedometer"
        case .settings: return "slider.horizontal.3"
        case .log: return "terminal"
        case .help: return "questionmark.circle"
        }
    }
    // 侧边栏分组
    static let groups: [(String, [AppSection])] = [
        (L("备份", "BACKUP"), [.transfers, .history, .remotes, .browse, .organize]),
        (L("调优", "TUNING"), [.speedtest, .settings]),
        (L("系统", "SYSTEM"), [.log, .help]),
    ]
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    let engine = QueueEngine()
    var windowController: MainWindowController!
    private var statusItem: NSStatusItem?
    private var statusHeaderItem: NSMenuItem?
    private var pauseItem: NSMenuItem?
    private var cancellables = Set<AnyCancellable>()

    private var rootSplit: RootSplitVC? { windowController?.window?.contentViewController as? RootSplitVC }

    // 菜单栏面板打开期间每秒刷新（菜单追踪时普通 RunLoop 不跑，要用 .common 模式）
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        engine.markAttentionSeen(failures: false)   // the panel shows the summary → the ✓ badge has been seen
        statusPanel.update(engine, structural: true)
        menu.items.first?.view = statusPanel
        menuTimer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusPanel.update(self.engine, structural: false)
                self.updateStatusItem()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        menuTimer = t
    }
    func menuDidClose(_ menu: NSMenu) { guard menu === statusItem?.menu else { return }; menuTimer?.invalidate(); menuTimer = nil }
    private var pendingOpenURLs: [URL] = []
    private var didLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A newer copy opened while an older one runs (see main.swift): switch over, or step aside untouched.
        if AppMover.pendingTakeover != nil, !AppMover.resolveTakeover() { SingleInstance.wakeRunningCopy(); exit(0) }
        if Bundle.main.url(forResource: "Gigaferry", withExtension: "icns") == nil {
            NSApp.applicationIconImage = makeLogoImage(size: 512)
        }
        engine.loadIfNeeded()
        // v1.5: Finder → right-click → Services → "Upload with Gigaferry" (NSServices in Info.plist → uploadWithGigaferry)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // Onboarding's "Choose…" for the backup folder uses the card-ingest Drive folder picker
        let eng = engine
        OnboardingVC.chooseFolderHook = { vc, remote, current, done in
            DriveFolderPicker.present(from: vc, engine: eng, remote: remote, initialPath: current, completion: done)
        }
        setupMainMenu()
        setupStatusItem()
        windowController = MainWindowController(engine: engine)
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.setupMainMenu()
                self?.rebuildStatusMenu()
                self?.engine.relocalizeStatus()
            }
        }
        NotificationCenter.default.addObserver(forName: .cfShowMainWindow, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.showMainWindow()
                CardImportPanel.shared?.show(focus: true)   // a card sheet waiting for a name comes first
            }
        }
        // "Set Up Google Drive" from anywhere (Remotes, Help, Browse, banners, the card import sheet's Connect button)
        NotificationCenter.default.addObserver(forName: .cfShowOnboarding, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.showOnboarding(note.userInfo) }
        }
        // 用户又打开了一次 Gigaferry（被单实例锁拦下）：把这边的窗口叫出来
        DistributedNotificationCenter.default().addObserver(forName: SingleInstance.showNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showMainWindow() }
        }
        didLaunch = true
        Task {
            await engine.bootstrap()
            NASLink.shared.start(engine: engine)   // Gigaferry NAS: pairing + queue polling (no-op until paired)
            NASStatsReporter.shared.start(engine: engine)   // this Mac's link speeds → the NAS's dashboard (only when paired)
            NASTransfers.shared.loadAndResume()             // this Mac ↔ NAS file transfers left running last time
            MacPlanRunner.shared.start(engine: engine)      // backup plans the NAS gives this Mac (iCloud Drive, Mac folders)
            if !pendingOpenURLs.isEmpty { let u = pendingOpenURLs; pendingOpenURLs = []; handleOpened(u) }
            showFirstRunOnboardingIfNeeded()
        }
        AppTheme.apply()   // 外观：跟随系统 / 浅色 / 深色 / 深色玻璃（调试可用 GIGAFERRY_THEME 指定）
        // First launch: choose a language, then the tour (also once after an update); not connected → Set Up Google Drive
        rootSplit?.onFirstRunFinished = { [weak self] in self?.showFirstRunOnboardingIfNeeded() }
        rootSplit?.startFirstRunIfNeeded()
        NotificationCenter.default.addObserver(forName: .cfShowTour, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuShowTour() }
        }
        // Self-test / snapshots of the language picker and the tour (WelcomeTourSelfTest.swift)
        if let r = rootSplit { WelcomeTourSelfTest.runIfRequested(engine: engine, root: r) }
        if let snap = ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT"] { runSnapshots(to: snap) }
        if isTestDataDir, let lab = ProcessInfo.processInfo.environment["GIGAFERRY_TOPO_LAB"], let r = rootSplit { FlowTopologyLab.run(dir: lab, root: r, window: windowController.window, engine: engine) }
        // Self-test: window-button / sidebar geometry (see WindowChrome.swift)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_CHROME"] != nil, let w = windowController.window, let r = rootSplit {
            ChromeSelfTest.run(window: w, root: r, engine: engine)
        }
        // Self-tests: update feed / version logic (UpdateChecker.swift), move-to-Applications decisions (AppMover.swift)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_UPDATE"] != nil { UpdateSelfTest.run(engine: engine) }
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_MOVER"] != nil { AppMoverSelfTest.run(engine: engine) }
        // Self-test: several Google accounts + Shared drives (Accounts.swift; no network)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_ACCOUNTS"] != nil { AccountsSelfTest.run(engine: engine) }
        // Self-test: translation lookups, language persistence, Settings Simple / Geek (I18nSelfTest.swift)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_I18N"] != nil { I18nSelfTest.run(engine: engine) }
        // Self-test: Gigaferry NAS pairing, account hand-over, NAS folders, download jobs (NASSelfTest.swift; a real NAS server binary)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_NAS"] != nil, let r = rootSplit { NASSelfTest.run(engine: engine, root: r) }
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_RESUME"] != nil { BigSelfTest.run(engine: engine) }
        // Self-test: where uploads land + same-name rules (UploadNaming.swift)
        if ProcessInfo.processInfo.environment["GIGAFERRY_SELFTEST_NAMING"] != nil { UploadNamingSelfTest.run(engine: engine) }
        // Running from the disk image / a translocated copy: offer once to move into Applications (never in test runs)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                AppMover.finishMoveIfNeeded(engine: self.engine)
                AppMover.offerIfNeeded(over: self.windowController.window)
                // Already in Applications: point Launch at Login here, offer to trash a leftover CloudFerry.app
                AppMover.migrateFromOldNameIfNeeded(engine: self.engine, over: self.windowController.window)
            }
        }
        // Opt-in weekly update check (off by default; only shows something when a newer version exists)
        UpdateChecker.shared.startAutomaticChecks()
    }

    // 关窗后后台常驻（传输不中断），可从菜单栏 / Dock 重新打开
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard windowController != nil else { return false }   // still asking about a takeover
        if !flag { windowController.showWindow(nil); NSApp.activate(ignoringOtherApps: true) }
        return true
    }
    func applicationWillTerminate(_ notification: Notification) { engine.shutdown() }

    /// 正在传输时退出要确认：退出会中断，正在传的大文件下次会从头传
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let job = engine.activeJob else { return .terminateNow }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("正在传输，确定退出吗？", "A transfer is running. Quit anyway?")
        a.informativeText = L("「\(job.sourceLabel)」正在传输（\(Int(job.progress * 100))%）。退出会中断传输：已传完的文件不受影响，下次打开会自动续传，但正在传的那个大文件要从头传。\n\n只想关窗口的话，点左上角红色按钮即可，传输会在后台继续。",
                              "“\(job.sourceLabel)” is transferring (\(Int(job.progress * 100))%). Quitting interrupts it: finished files are safe and the queue resumes next launch, but the file in flight restarts from zero.\n\nTo just close the window, use the red button — transfers keep running in the background.")
        a.addButton(withTitle: L("继续传输", "Keep transferring"))
        a.addButton(withTitle: L("退出", "Quit"))
        return a.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    /// Services menu entry (see NSServices in build_app.sh): the selected Finder items go the same way as
    /// "Open With → Gigaferry" — cards open the card sheet, everything else asks where to back it up.
    @objc func uploadWithGigaferry(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else {
            error.pointee = L("没有可以上传的文件", "No files to upload") as NSString
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        application(NSApp, open: urls)
    }
    /// Services → "Copy to NAS with Gigaferry…" / "Back up to NAS and Google Drive": pick a NAS folder, then this Mac
    /// sends the items over the local network (resumable; NASFiles.swift), the second one also uploads to Google Drive.
    @objc func copyToNASWithGigaferry(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        servicesToNAS(pboard, alsoGoogle: false, error: error)
    }
    @objc func backupToNASAndGoogleWithGigaferry(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        servicesToNAS(pboard, alsoGoogle: true, error: error)
    }
    private func servicesToNAS(_ pboard: NSPasteboard, alsoGoogle: Bool, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { error.pointee = L("没有可以复制的文件", "No files to copy") as NSString; return }
        NSApp.activate(ignoringOtherApps: true)
        showMainWindow()
        guard NASLink.shared.isPaired else {
            let a = NSAlert()
            a.messageText = L("还没有配对 NAS", "No NAS paired yet")
            a.informativeText = L("先在「设置 → Gigaferry NAS」里配对你的 NAS，之后就能从访达右键直接复制到 NAS。",
                                  "Pair your NAS first in Settings → Gigaferry NAS; then you can copy to it straight from Finder's right-click menu.")
            a.addButton(withTitle: L("打开设置", "Open Settings")); a.addButton(withTitle: L("取消", "Cancel"))
            if a.runModal() == .alertFirstButtonReturn { rootSplit?.selectSection(.settings) }
            return
        }
        rootSplit?.selectSection(.transfers)
        guard let parent = rootSplit else { return }
        NASDownloadSheet.presentCopy(from: parent, engine: engine, urls: urls, alsoGoogle: alsoGoogle) { _ in }
    }
    /// The selector versions before the rename registered, in case macOS still has that Services entry cached.
    @objc(uploadWithCloudFerry:userData:error:)
    func uploadWithEarlierSelector(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        uploadWithGigaferry(pboard, userData: userData, error: error)
    }

    /// 把文件夹/储存卡拖到 Dock 图标上，或在访达里「打开方式 → Gigaferry」= 备份到默认网盘
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return }
        if !didLaunch || !engine.ready { pendingOpenURLs += files; return }
        handleOpened(files)
    }

    /// First launch without any Google Drive connection → onboarding (unless the user chose "Set up later").
    private func showFirstRunOnboardingIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard engine.ready, !engine.remotes.contains(where: { $0.isDrive }),
              !Prefs.bool(forKey: "cf.onboarding.dismissed"),
              // e.g. a client_secret JSON opened from Finder already opened the own-key wizard (and will sign in)
              !engine.connecting, rootSplit?.presentedViewControllers?.isEmpty ?? true,
              // Any self-test or snapshot run (other features' suites included) never gets the first-run sheet
              FirstRun.allowedInThisRun, env["GIGAFERRY_DEMO"] == nil else { return }
        showOnboarding(nil)
    }

    /// userInfo of .cfShowOnboarding: "urls": [URL], "remote": String, "step": "welcome" | "choose"
    private func showOnboarding(_ info: [AnyHashable: Any]?) {
        showMainWindow()
        let urls = info?["urls"] as? [URL] ?? []
        let remote = info?["remote"] as? String
        let step: OnboardingVC.Step = (info?["step"] as? String) == "choose" ? .choose : .welcome
        rootSplit?.showOnboarding(step: step, remote: remote, urls: urls)
    }

    /// 打开的文件里如果有 Google 下载的 client_secret_….json：交给「换成你自己的通道」向导自动导入并开始连接
    /// （也避免把这个含密钥的文件误当成要上传的文件）。其余文件照常询问是否备份。
    private func handleOpened(_ urls: [URL]) {
        var rest: [URL] = []
        for u in urls {
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if u.pathExtension.lowercased() == "json", size > 0, size < 64_000,
               let d = try? Data(contentsOf: u), case .success(let creds) = GoogleClientCredentials.parse(jsonData: d) {
                showMainWindow()
                engine.addLog(.info, L("已从文件导入 Google 凭据：", "Imported Google credentials from: ") + u.lastPathComponent)
                rootSplit?.openClientSetup(nil, credentials: creds, sourceName: u.lastPathComponent, autoConnect: true)
            } else {
                rest.append(u)
            }
        }
        if !rest.isEmpty { confirmUpload(rest) }
    }

    private func confirmUpload(_ all: [URL]) {
        showMainWindow()
        rootSplit?.selectSection(.transfers)
        // Cards (and items on a camera card) go through the card import sheet: shoot name, camera, what to copy
        let (cards, urls) = engine.cardSources(for: all)
        if !cards.isEmpty { CardImportPanel.open(engine: engine, cards: cards) }
        guard !urls.isEmpty else { return }
        guard let remote = engine.defaultDestRemote, !remote.isEmpty else {
            // No destination yet: set up Google Drive; onboarding queues these items when it finishes
            showOnboarding(["urls": urls]); return
        }
        let a = NSAlert()
        a.messageText = L("备份 \(urls.count) 个项目到网盘？", "Back up \(urls.count) item(s)?")
        a.informativeText = urls.prefix(6).map { "• " + $0.lastPathComponent }.joined(separator: "\n")
            + (urls.count > 6 ? "\n…" : "") + "\n\n→ \(engine.locationName(spec: remote)):\(engine.defaultDestPath)"
        a.addButton(withTitle: L("加入队列", "Add to queue"))
        a.addButton(withTitle: L("取消", "Cancel"))
        if a.runModal() == .alertFirstButtonReturn {
            engine.addUploadJobs(sources: urls, destRemote: remote, destPath: engine.defaultDestPath)
        }
    }

    /// 调试用：把每个页面渲染成 PNG（GIGAFERRY_SNAPSHOT=<目录>），用于自动检查界面，不需要屏幕录制权限
    private func runSnapshots(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let sections = (ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_SECTIONS"] ?? "")
            .split(separator: ",").compactMap { AppSection(rawValue: String($0)) }
        let onboardingSnap = ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_ONBOARDING"] != nil
        let list = sections.isEmpty ? (onboardingSnap ? [] : AppSection.allCases) : sections
        Task { @MainActor in
            if let hs = ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_SIZE"] {
                let parts = hs.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { windowController.window?.setContentSize(NSSize(width: parts[0], height: parts[1])) }
            }
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            @MainActor func render(_ v: NSView, _ name: String) {
                v.layoutSubtreeIfNeeded()
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
                   let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
                   let ctx = NSGraphicsContext(bitmapImageRep: out) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    v.effectiveAppearance.performAsCurrentDrawingAppearance {
                        NSColor.windowBackgroundColor.setFill()
                        NSRect(origin: .zero, size: v.bounds.size).fill()
                    }
                    rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver,
                             fraction: 1, respectFlipped: true, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                    try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
                }
            }
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_MENUBAR"] != nil {
                // 菜单栏下拉面板（放在菜单同款毛玻璃底上渲染）
                statusPanel.update(engine, structural: true)
                let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: statusPanel.frame.size))
                bg.material = .menu; bg.blendingMode = .withinWindow; bg.state = .active
                statusPanel.frame.origin = .zero
                bg.addSubview(statusPanel)
                let w = NSWindow(contentRect: bg.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                w.contentView = bg
                w.orderBack(nil)
                try? await Task.sleep(nanoseconds: 600_000_000)
                render(bg, "menubar-panel")
            }
            if onboardingSnap { await snapshotOnboardingFlows(engine: engine, dir: dir) }
            await CardImportPanel.runSnapshots(engine: engine, dir: dir, render: render)
            // Update panel (all states) and the move-to-Applications prompt; sample data, nothing is fetched or moved
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_UPDATE"] != nil { await UpdateSelfTest.snapshots(to: dir) }
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_MOVER"] != nil { await AppMoverSelfTest.snapshot(to: dir) }
            // About panel and the app menu's items that carry the app's name (checks the visible name)
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_ABOUT"] != nil {
                let before = Set(NSApp.windows.map { ObjectIdentifier($0) })
                showAbout()
                try? await Task.sleep(nanoseconds: 900_000_000)
                if let about = NSApp.windows.first(where: { !before.contains(ObjectIdentifier($0)) && $0.isVisible }),
                   let img = captureOwnWindow(about) {
                    try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: "\(dir)/about-\(Loc.current.rawValue).png"))
                    about.orderOut(nil)
                }
                let names = (NSApp.mainMenu?.items.first?.submenu?.items ?? []).map(\.title).filter { !$0.isEmpty }
                FileHandle.standardError.write(Data(("ABOUT_MENU " + names.joined(separator: " | ") + "\n").utf8))
            }
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_WIZARD"] != nil {
                let vc = ClientSetupVC(engine: engine)
                let w = NSWindow(contentViewController: vc)
                w.setContentSize(NSSize(width: 700, height: 1180))
                w.orderBack(nil)
                try? await Task.sleep(nanoseconds: 800_000_000)
                if let v = w.contentView { render(v, "clientsetup") }
                w.close()
            }
            for s in list {
                rootSplit?.selectSection(s)
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                // 调试：GIGAFERRY_SNAPSHOT_SCROLL=0…1 把页面滚到某个位置再拍（1 = 最底部）
                if let f = ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_SCROLL"].flatMap(Double.init),
                   let sv = rootSplit?.currentVC?.view as? NSScrollView, let doc = sv.documentView {
                    doc.layoutSubtreeIfNeeded()
                    let maxY = max(0, doc.bounds.height - sv.contentView.bounds.height)
                    sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? maxY * f : maxY * (1 - f)))
                    sv.reflectScrolledClipView(sv.contentView)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                guard let v = windowController.window?.contentView else { continue }
                v.layoutSubtreeIfNeeded()
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds),
                   let out = v.bitmapImageRepForCachingDisplay(in: v.bounds),
                   let ctx = NSGraphicsContext(bitmapImageRep: out) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    // 先铺窗口背景色（离屏渲染不会画窗口背景），再叠上内容
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    v.effectiveAppearance.performAsCurrentDrawingAppearance {
                        NSColor.windowBackgroundColor.setFill()
                        NSRect(origin: .zero, size: v.bounds.size).fill()
                    }
                    rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver,
                             fraction: 1, respectFlipped: true, hints: nil)
                    NSGraphicsContext.restoreGraphicsState()
                    try? out.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: "\(dir)/\(s.rawValue).png"))
                }
            }
            if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_WINDOW"] != nil, let w = windowController.window {
                if let sec = ProcessInfo.processInfo.environment["GIGAFERRY_SECTION"].flatMap({ AppSection(rawValue: $0) }) {
                    rootSplit?.selectSection(sec)
                }
                // GIGAFERRY_SNAPSHOT_COLLAPSED=1: capture with the sidebar hidden (window buttons over the page)
                let collapsed = ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_COLLAPSED"] != nil
                if collapsed { rootSplit?.setSidebarCollapsed(true, animated: false) }
                w.orderFrontRegardless()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if let img = captureOwnWindow(w) {
                    let rep = NSBitmapImageRep(cgImage: img)
                    let suffix = collapsed ? "-collapsed" : ""
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/window-\(AppTheme.current.rawValue)\(suffix).png"))
                    FileHandle.standardError.write(Data("WINDOW_CAPTURED \(img.width)x\(img.height)\n".utf8))
                } else {
                    FileHandle.standardError.write(Data("WINDOW_CAPTURE_FAILED\n".utf8))
                }
            }
            FileHandle.standardError.write(Data("SNAPSHOT_DONE\n".utf8))
            engine.shutdown()
            exit(0)
        }
    }

    // MARK: 菜单栏常驻图标（v1.3：单色模板图标 + 实时状态面板）

    private let statusPanel = StatusPanelView()
    private var menuTimer: Timer?

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = menuBarGlyph(.idle)
        item.button?.imagePosition = .imageLeading
        item.button?.font = Typo.number(11.5, .medium)
        item.button?.toolTip = "Gigaferry"
        statusItem = item
        rebuildStatusMenu()
        engine.uiChange.sink { [weak self] in self?.updateStatusItem() }.store(in: &cancellables)
    }

    private func menuItem(_ title: String, _ symbol: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        it.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return it
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()
        menu.delegate = self
        let panelItem = NSMenuItem()
        panelItem.view = statusPanel
        menu.addItem(panelItem)
        menu.addItem(.separator())
        pauseItem = menuItem(L("全部暂停", "Pause all"), "pause.fill", #selector(togglePause))
        menu.addItem(pauseItem!)
        menu.addItem(SpeedLimitMenu.statusMenuItem(engine: engine) { [weak self] in self?.statusSettings() })   // v1.4: Speed ▸
        menu.addItem(menuItem(L("新建任务…", "New transfer…"), "plus", #selector(statusNewTransfer)))
        menu.addItem(.separator())
        menu.addItem(menuItem(L("打开 Gigaferry", "Open Gigaferry"), "macwindow", #selector(showMainWindow)))
        menu.addItem(menuItem(L("历史记录", "History"), "clock.arrow.circlepath", #selector(statusHistory)))
        menu.addItem(menuItem(L("设置…", "Settings…"), "gearshape", #selector(statusSettings), key: ","))
        menu.addItem(menuItem(L("检查更新…", "Check for Updates…"), "arrow.down.circle", #selector(menuCheckUpdates)))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 Gigaferry", "Quit Gigaferry"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quit)
        statusItem?.menu = menu
        statusPanel.update(engine, structural: true)
        updateStatusItem()
    }

    @objc private func togglePause() { engine.globalPaused ? engine.resumeAll() : engine.pauseAll() }
    @objc private func showMainWindow() { windowController.showWindow(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc private func statusNewTransfer() { showMainWindow(); rootSplit?.newTransfer() }
    @objc private func statusHistory() { showMainWindow(); rootSplit?.selectSection(.history) }
    @objc private func statusSettings() { showMainWindow(); rootSplit?.selectSection(.settings) }

    private var lastBadge: String? = "__"
    private var lastGlyph: MenuBarState? = nil
    /// Menu-bar title/icon and Dock badge, all from the one queue state (v1.4).
    private func updateStatusItem() {
        var badge: String? = nil
        var glyph: MenuBarState = .idle
        var title = ""
        let queued = engine.jobs.filter { $0.status == .queued }.count
        switch engine.queueState {
        case .running:
            glyph = .active
            if let job = engine.activeJob {
                title = " " + Format.speed(job.speed)
                badge = job.hasSizeInfo ? "\(Int(job.progress * 100))%" : "…"
            } else if queued > 0 {
                title = " \(queued)"; badge = "\(queued)"
            }
        case .verifying:
            glyph = .active; title = L(" 核对中", " Checking"); badge = "…"
        case .waiting(.retry):
            glyph = .idle; title = " ↻"
        case .waiting(.dailyCap), .waiting(.card), .paused:
            glyph = .paused
        case .done, .doneWithIssues, .idle:
            // "!" for an unseen failure or a run that needs attention (incl. check differences), "✓" for a clean one
            if let mark = engine.attentionBadge {
                title = " " + mark; badge = mark
                if mark == "!" { glyph = .failed }
            }
        }
        let button = statusItem?.button
        if glyph != lastGlyph { lastGlyph = glyph; button?.image = menuBarGlyph(glyph) }
        if button?.title != title { button?.title = title }
        // Dock 图标角标：传输进度 / 排队数 / 完成 ✓ / 有失败 !
        if badge != lastBadge { lastBadge = badge; NSApp.dockTile.badgeLabel = badge }
        pauseItem?.title = engine.globalPaused ? L("全部继续", "Resume all") : L("全部暂停", "Pause all")
        pauseItem?.image = NSImage(systemSymbolName: engine.globalPaused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
    }

    // MARK: 主菜单 + 快捷键

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App 菜单
        let appItem = NSMenuItem(); mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 Gigaferry", "About Gigaferry"), action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: L("设置 Google Drive…", "Set Up Google Drive…"), action: #selector(menuSetUpDrive), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: L("检查更新…", "Check for Updates…"), action: #selector(menuCheckUpdates), keyEquivalent: "").target = self
        if AppMover.canOfferMove {   // running from the disk image / a translocated copy
            appMenu.addItem(withTitle: L("移到「应用程序」文件夹…", "Move to Applications Folder…"), action: #selector(menuMoveToApplications), keyEquivalent: "").target = self
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("设置…", "Preferences…"), action: #selector(showPreferences), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 Gigaferry", "Hide Gigaferry"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: L("退出 Gigaferry", "Quit Gigaferry"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // 文件
        let fileItem = NSMenuItem(); mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: L("文件", "File"))
        fileMenu.addItem(withTitle: L("新建任务…", "New Transfer…"), action: #selector(menuNewTransfer), keyEquivalent: "n").target = self
        fileMenu.addItem(withTitle: L("连接 Google Drive…", "Connect Google Drive…"), action: #selector(menuConnect), keyEquivalent: "").target = self
        fileMenu.addItem(.separator())
        if NASLink.shared.isOffered {
            fileMenu.addItem(withTitle: L("下载到 NAS…", "Download to NAS…"), action: #selector(menuSendToNAS), keyEquivalent: "").target = self
            nasToDriveMenu.menu = NSMenu(); nasToDriveMenu.menu.delegate = nasToDriveMenu      // a menu has one place only
            nasToDriveMenu.browse = { [weak self] in self?.browse }
            fileMenu.addItem(withTitle: L("备份到 Google Drive", "Back Up to Google Drive"), action: nil, keyEquivalent: "").submenu = nasToDriveMenu.menu
            fileMenu.addItem(.separator())
        }
        fileMenu.addItem(withTitle: L("刷新", "Refresh"), action: #selector(menuRefresh), keyEquivalent: "r").target = self
        fileMenu.addItem(withTitle: L("在当前处搜索", "Find"), action: #selector(menuFind), keyEquivalent: "f").target = self
        fileItem.submenu = fileMenu

        // 编辑
        let editItem = NSMenuItem(); mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: L("编辑", "Edit"))
        editMenu.addItem(withTitle: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // 视图
        let viewItem = NSMenuItem(); mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: L("视图", "View"))
        let palette = viewMenu.addItem(withTitle: L("命令面板…", "Command Palette…"), action: #selector(menuPalette), keyEquivalent: "k")
        palette.target = self
        viewMenu.addItem(.separator())
        for (i, s) in AppSection.allCases.enumerated() {
            let it = viewMenu.addItem(withTitle: s.title, action: #selector(menuSelectSection(_:)), keyEquivalent: "\(i + 1)")
            it.tag = i; it.target = self
        }
        viewMenu.addItem(.separator())
        let toggle = viewMenu.addItem(withTitle: L("显示/隐藏侧边栏", "Toggle Sidebar"), action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        toggle.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu

        // Queue (v1.4)
        let queueItem = NSMenuItem(); mainMenu.addItem(queueItem)
        let queueMenu = NSMenu(title: L("队列", "Queue"))
        let pauseAll = queueMenu.addItem(withTitle: L("全部暂停", "Pause All"), action: #selector(togglePause), keyEquivalent: "p")
        pauseAll.keyEquivalentModifierMask = [.command, .option]; pauseAll.target = self
        let retry = queueMenu.addItem(withTitle: L("重试失败的任务", "Retry Failed Tasks"), action: #selector(menuRetryFailed), keyEquivalent: "r")
        retry.keyEquivalentModifierMask = [.command, .shift]; retry.target = self
        let clear = queueMenu.addItem(withTitle: L("清除已完成", "Clear Finished"), action: #selector(menuClearFinished),
                                      keyEquivalent: String(Character(UnicodeScalar(NSBackspaceCharacter)!)))
        clear.keyEquivalentModifierMask = [.command]; clear.target = self
        queueItem.submenu = queueMenu

        // 窗口
        let windowItem = NSMenuItem(); mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: L("窗口", "Window"))
        windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("缩放", "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: L("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        // Help
        let helpItem = NSMenuItem(); mainMenu.addItem(helpItem)
        let helpMenu = NSMenu(title: L("帮助", "Help"))
        let tour = helpMenu.addItem(withTitle: L("查看教程…", "Show Tutorial…"), action: #selector(menuShowTour), keyEquivalent: "")
        tour.target = self; tour.identifier = NSUserInterfaceItemIdentifier("cf.showTutorial")
        helpMenu.addItem(withTitle: L("Gigaferry 帮助", "Gigaferry Help"), action: #selector(menuShowHelp), keyEquivalent: "?").target = self
        helpMenu.addItem(.separator())
        helpMenu.addItem(withTitle: L("报告问题…", "Report a Problem…"), action: #selector(menuReportProblem), keyEquivalent: "").target = self
        helpItem.submenu = helpMenu
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func showAbout() {
        let credits = NSAttributedString(
            string: L("Mac 上的高速 Google Drive 客户端，基于开源 rclone。\n储存卡和文件夹直接多线程备份到网盘。",
                      "The fast Google Drive client for Mac, built on the open-source rclone.\nBack up cards and folders straight to Drive."),
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Gigaferry",
            .applicationVersion: AppInfo.version,
            .version: engine.rcloneVersion.isEmpty ? "" : "rclone \(engine.rcloneVersion)",
            .credits: credits,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func menuCheckUpdates() { UpdateChecker.shared.checkNow() }
    @objc private func menuMoveToApplications() { AppMover.offerIfNeeded(over: windowController.window, force: true) }
    @objc private func showPreferences() { rootSplit?.selectSection(.settings) }
    @objc private func menuRetryFailed() { engine.retryFailed() }
    @objc private func menuClearFinished() {
        if engine.failedJobs.isEmpty { engine.clearFinished(); return }
        // Failed tasks too? Ask on the Transfers page (the tasks stay in History either way)
        showMainWindow()
        rootSplit?.selectSection(.transfers)
        (rootSplit?.currentVC as? TransfersVC)?.clearFinishedTapped()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePause):
            // The status menu keeps its own sentence-case title (set in updateStatusItem)
            if item !== pauseItem { item.title = engine.globalPaused ? L("全部继续", "Resume All") : L("全部暂停", "Pause All") }
            // Nothing to pause on an empty queue (a stray ⌥⌘P would silently hold the next card)
            return engine.globalPaused || engine.jobs.contains { !$0.status.isFinal }
        case #selector(menuSendToNAS):
            return browse?.canSendSelectionToNAS ?? false
        case #selector(menuRetryFailed):
            return !engine.failedJobs.isEmpty
        case #selector(menuClearFinished):
            // ⌘⌫ belongs to text fields and to Browse (delete) when they're in front
            if NSApp.keyWindow?.firstResponder is NSText { return false }
            if NSApp.keyWindow === windowController?.window, rootSplit?.currentSection == .browse { return false }
            return engine.jobs.contains { $0.status.isFinal }
        case #selector(menuSetUpDrive), #selector(menuConnect):
            // "Set Up Google Drive…" / "Connect Google Drive…" wait while a sign-in is running (only one at a time)
            return !engine.connecting
        default:
            return true
        }
    }
    @objc private func menuNewTransfer() { rootSplit?.newTransfer() }
    @objc private func menuSendToNAS() { browse?.sendSelectionToNAS() }
    private let nasToDriveMenu = NASToDriveMenu()
    private var browse: BrowseVC? { rootSplit?.currentVC as? BrowseVC }
    @objc private func menuConnect() { rootSplit?.connectDrive() }
    @objc private func menuSetUpDrive() { showOnboarding(nil) }
    @objc private func menuShowTour() { showMainWindow(); rootSplit?.showTour() }
    @objc private func menuShowHelp() { showMainWindow(); rootSplit?.selectSection(.help) }
    @objc private func menuReportProblem() { NSWorkspace.shared.open(HelpLinks.issues) }

    @objc private func menuRefresh() { rootSplit?.refreshCurrent() }
    @objc private func menuFind() { rootSplit?.focusSearch() }
    @objc private func menuPalette() { rootSplit?.showPalette() }
    @objc private func menuSelectSection(_ sender: NSMenuItem) {
        let all = AppSection.allCases
        if sender.tag >= 0, sender.tag < all.count { rootSplit?.selectSection(all[sender.tag]) }
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    init(engine: QueueEngine) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Gigaferry"
        window.titleVisibility = .hidden          // 标题文字不画出来（否则会和侧边栏重叠）
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        WindowChrome.install(on: window)          // macOS 26+: empty toolbar → window buttons sit inside the floating sidebar
        // Full-size content view: content size == frame size. Set via contentMinSize — with a toolbar, AppKit's
        // minSize conversion adds the toolbar height and the minimum would grow to 960×660.
        window.contentMinSize = WindowChrome.minimumContentSize
        window.isMovableByWindowBackground = false
        window.contentViewController = RootSplitVC(engine: engine)
        super.init(window: window)
        window.delegate = self
        // 记忆窗口大小/位置；首次启动才居中
        // Autosave key from before the rename, kept so the window opens where it was
        if !isTestDataDir { window.setFrameAutosaveName("CloudFerryMain") }   // tests must not move the real window
        if window.frame.origin == .zero { window.center() }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Full screen: let the (empty) chrome toolbar hide with the menu bar instead of leaving an empty band.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        guard window.toolbar != nil else { return proposedOptions }
        return proposedOptions.union([.autoHideToolbar, .autoHideMenuBar, .fullScreen])
    }
    func windowDidEnterFullScreen(_ notification: Notification) { (window?.contentViewController as? RootSplitVC)?.chromeDidChange() }
    func windowDidExitFullScreen(_ notification: Notification) { (window?.contentViewController as? RootSplitVC)?.chromeDidChange() }

    /// Edit → Undo (Browse moves, text fields), titled in the app's own language
    private let undo = CFUndoManager()
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }
}

@MainActor
final class RootSplitVC: NSSplitViewController {
    let engine: QueueEngine
    private var contentVCs: [AppSection: NSViewController] = [:]
    private let container = ContainerVC()
    private var sidebar: SidebarVC!
    private(set) var currentSection: AppSection = .transfers

    var currentVC: NSViewController? { contentVCs[currentSection] }

    init(engine: QueueEngine) {
        self.engine = engine
        super.init(nibName: nil, bundle: nil)
        if WindowChrome.usesFloatingSidebar {
            let sv = ChromeSplitView()
            sv.isVertical = true
            sv.dividerStyle = .thin
            splitView = sv
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// macOS 26+: one backdrop behind both panes, so the floating sidebar panel sits on a seamless background.
    private var sharedBackdrop: BackdropView?

    override func viewDidLoad() {
        super.viewDidLoad()
        sidebar = SidebarVC(engine: engine) { [weak self] section in self?.selectSection(section) }
        // Minimum window size, enforced by the layout itself: constraint-driven window resizes ignore contentMinSize.
        // Pages used to fill their column at priority 750 (above the window's "stay put" 500) and shrank the window
        // below 960 pt (Help: 880, or 649 with the sidebar hidden); makeVScroll now fills at 255, and this keeps
        // any future page constraint from doing the same.
        let minimum = WindowChrome.minimumContentSize
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum.width),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: minimum.height),
        ])

        let sidebarItem: NSSplitViewItem
        if WindowChrome.usesFloatingSidebar {
            // A plain item: a sidebar-behaviour item gets wrapped in a system glass column on macOS 26+,
            // which would put glass behind our own glass panel (darker strip + divider line around it).
            sidebarItem = NSSplitViewItem(viewController: sidebar)
            // The page, not the sidebar, takes extra width — also when a page caps its column narrower than the pane
            // (Help, Settings…): the column fill (255) must not widen the sidebar to its maximum.
            sidebarItem.holdingPriority = WindowChrome.sidebarHoldingPriority
            sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
            let bg = BackdropView()
            bg.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bg, positioned: .below, relativeTo: nil)
            NSLayoutConstraint.activate([
                bg.topAnchor.constraint(equalTo: view.topAnchor), bg.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                bg.leadingAnchor.constraint(equalTo: view.leadingAnchor), bg.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
            sharedBackdrop = bg
        } else {
            sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        }
        sidebarItem.minimumThickness = 208
        sidebarItem.maximumThickness = 248
        sidebarItem.canCollapse = true
        addSplitViewItem(sidebarItem)

        let contentItem = NSSplitViewItem(viewController: container)
        addSplitViewItem(contentItem)

        let restored = Prefs.string(forKey: "cf.section").flatMap { AppSection(rawValue: $0) }
        let envSection = ProcessInfo.processInfo.environment["GIGAFERRY_SECTION"].flatMap { AppSection(rawValue: $0) }
        selectSection(envSection ?? restored ?? .transfers)

        NotificationCenter.default.addObserver(forName: .cfLanguageChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sidebar.relocalize()
                self.contentVCs.removeAll()
                self.selectSection(self.currentSection)
            }
        }
        // Open Browse at a location (History / Transfers / notifications post this; see FolderSizes.swift)
        NotificationCenter.default.addObserver(forName: .cfRevealInBrowse, object: nil, queue: .main) { [weak self] n in
            let remote = n.userInfo?["remote"] as? String, path = n.userInfo?["path"] as? String ?? ""
            let select = n.userInfo?["select"] as? String
            MainActor.assumeIsolated {
                guard let self, let remote else { return }
                // From a notification or the menu bar the app may be in the background
                if !isTestDataDir { NSApp.activate(ignoringOtherApps: true) }
                self.view.window?.makeKeyAndOrderFront(nil)
                self.selectSection(.browse)
                (self.currentVC as? BrowseVC)?.reveal(remote: remote, path: path, select: select)
            }
        }
    }

    // MARK: Sidebar collapse + chrome geometry

    var isSidebarCollapsed: Bool { splitViewItems.first?.isCollapsed ?? false }
    var sidebarView: NSView { sidebar.view }
    /// Floating panel and brand block frames in window coordinates (self-test).
    func sidebarGeometry() -> (panel: NSRect, brand: NSRect) { sidebar.geometryInWindow() }

    func setSidebarCollapsed(_ collapsed: Bool, animated: Bool) {
        guard let item = splitViewItems.first, item.isCollapsed != collapsed else { return }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.allowsImplicitAnimation = true
                item.animator().isCollapsed = collapsed
                container.updatePageTopClearance(animated: true, sidebarCollapsed: collapsed)
            }
        } else {
            item.isCollapsed = collapsed
            container.updatePageTopClearance(animated: false, sidebarCollapsed: collapsed)
        }
    }

    /// ⌃⌘S / View → Toggle Sidebar. The macOS 26+ sidebar is a plain split item, so handle it here.
    override func toggleSidebar(_ sender: Any?) {
        guard WindowChrome.usesFloatingSidebar else { super.toggleSidebar(sender); return }
        setSidebarCollapsed(!isSidebarCollapsed, animated: true)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)) { return true }
        return super.validateUserInterfaceItem(item)
    }
    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        container.updatePageTopClearance(animated: false)
    }
    /// Window buttons moved (full screen, toolbar change…): re-place the brand and page clearance.
    func chromeDidChange() {
        sidebar.view.needsLayout = true
        container.view.needsLayout = true
    }

    func selectSection(_ section: AppSection) {
        currentSection = section
        Prefs.set(section.rawValue, forKey: "cf.section")
        let vc = contentVCs[section] ?? make(section)
        contentVCs[section] = vc
        container.setContent(vc)
        sidebar.setSelected(section)
    }

    // 菜单/快捷键入口
    func newTransfer() { selectSection(.transfers); (currentVC as? TransfersVC)?.presentNewSheet() }
    /// "Connect Google Drive…": the onboarding flow (no Drive yet → Welcome; otherwise → Choose for the default Drive)
    func connectDrive() {
        let drive = engine.remote(named: engine.defaultDestRemote ?? "").flatMap { $0.isDrive ? $0 : nil } ?? engine.remotes.first(where: { $0.isDrive })
        showOnboarding(step: drive == nil ? .welcome : .choose, remote: drive?.name)
    }

    /// The topmost sheet (so new sheets stack on whatever is showing instead of failing). Sheets that already
    /// closed are skipped: one that dismissed itself can stay listed in presentedViewControllers, and presenting
    /// on a closed sheet crashes.
    private var topPresenter: NSViewController {
        var vc: NSViewController = self
        while let next = vc.presentedViewControllers?.last(where: { $0.isViewLoaded && $0.view.window != nil }) { vc = next }
        return vc
    }

    func showOnboarding(step: OnboardingVC.Step = .welcome, remote: String? = nil, urls: [URL] = []) {
        let top = topPresenter
        // Already open (maybe under the own-key wizard): hand it the new items instead of opening a second copy
        var vc: NSViewController? = top
        while let v = vc {
            if let onb = v as? OnboardingVC { onb.addPendingURLs(urls); return }
            vc = v.presentingViewController
        }
        // A sign-in is running in another sheet (wizard / Sign in again), which is showing: let it finish
        if engine.connecting { NSSound.beep(); return }
        top.presentAsSheet(OnboardingVC(engine: engine, remote: remote, urls: urls, start: step))
    }

    // MARK: First run: language → tour → Google Drive

    /// Called when the first-run sheets are done without opening Set Up Google Drive themselves (the app then
    /// shows it if nothing is connected yet and the user didn't choose "Set up later" before)
    var onFirstRunFinished: (() -> Void)?

    /// At launch, when no language was chosen yet or the tour wasn't seen in this version: the language page
    /// first — always, also for people updating who already chose one (it opens on their current language and
    /// Continue keeps it) — then the tour. `force` ignores the self-test / snapshot rule (self-tests).
    /// Returns true when it showed something.
    @discardableResult
    func startFirstRunIfNeeded(force: Bool = false) -> Bool {
        guard force || FirstRun.allowedInThisRun else { return false }
        guard FirstRun.needsLanguage || FirstRun.needsTour else { return false }
        presentTour(includeLanguage: true, firstRun: true)
        return true
    }

    /// Help menu / Help page / ⌘K
    func showTour() { presentTour(includeLanguage: false, firstRun: false) }

    /// The tour sheet that's showing, if any
    var tourSheet: WelcomeTourVC? {
        var vc: NSViewController? = topPresenter
        while let v = vc { if let t = v as? WelcomeTourVC, t.outcome == nil { return t }; vc = v.presentingViewController }
        return nil
    }

    private func presentTour(includeLanguage: Bool, firstRun: Bool) {
        if tourSheet != nil { return }   // already open
        let vc = WelcomeTourVC(engine: engine, includeLanguage: includeLanguage)
        vc.onFinish = { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .connect:
                // Straight to "Quick start / your own Google key" (the tour already said hello); after the sheet closes
                DispatchQueue.main.async { MainActor.assumeIsolated { self.showOnboarding(step: .choose) } }
            case .done, .skipped:
                if firstRun { DispatchQueue.main.async { MainActor.assumeIsolated { self.onFirstRunFinished?() } } }
            }
        }
        topPresenter.presentAsSheet(vc)
    }

    /// "Use your own Google key" wizard (also opened with a client_secret JSON from Finder / the Dock).
    /// An own-key remote with no new credentials just needs to sign in again with the key it has.
    func openClientSetup(_ remote: String? = nil, credentials: GoogleClientCredentials? = nil,
                         sourceName: String? = nil, autoConnect: Bool = false) {
        if credentials == nil, let r = remote, let rem = engine.remote(named: r), rem.usesOwnClient {
            reauthorize(r); return
        }
        topPresenter.presentAsSheet(ClientSetupVC(engine: engine, preselect: remote, prefill: credentials,
                                                  prefillSource: sourceName, autoConnect: autoConnect))
    }

    /// Sign in to Google again, keeping the remote's key
    func reauthorize(_ remote: String) {
        topPresenter.presentAsSheet(ReauthorizeVC(engine: engine, remote: remote))
    }

    /// Sign-in expired: sign in again with the same key (the sheet also offers "Use my own key…" for shared remotes)
    func reconnectBestWay() {
        let target = engine.remote(named: engine.defaultDestRemote ?? "").flatMap { $0.isDrive ? $0 : nil } ?? engine.remotes.first(where: { $0.isDrive })
        if let t = target { reauthorize(t.name) } else { showOnboarding() }
    }
    func refreshCurrent() { (currentVC as? Refreshable)?.refreshOnShow() }
    func focusSearch() { selectSection(.browse); (currentVC as? BrowseVC)?.focusSearch() }
    func showPalette() { CommandPalette.present(in: self, engine: engine) }

    private func make(_ section: AppSection) -> NSViewController {
        switch section {
        case .transfers: return TransfersVC(engine: engine)
        case .history: return HistoryVC(engine: engine)
        case .remotes: return RemotesVC(engine: engine)
        case .browse: return BrowseVC(engine: engine)
        case .organize: return OrganizerVC(engine: engine)
        case .speedtest: return SpeedTestVC(engine: engine)
        case .settings: return SettingsVC(engine: engine)
        case .log: return LogVC(engine: engine)
        case .help: return HelpVC(engine: engine)
        }
    }
}

@MainActor
protocol Refreshable: AnyObject { func refreshOnShow() }

@MainActor
final class ContainerVC: NSViewController {
    private var current: NSViewController?
    /// Page top pin; its constant keeps non-scrolling pages clear of the window buttons when the sidebar is hidden.
    private var topPin: NSLayoutConstraint?
    // macOS 26+: transparent — the split controller draws one shared backdrop behind both panes.
    override func loadView() { view = WindowChrome.usesFloatingSidebar ? NSView() : BackdropView() }

    func setContent(_ vc: NSViewController) {
        if current === vc { (vc as? Refreshable)?.refreshOnShow(); return }
        current?.view.removeFromSuperview()
        current?.removeFromParent()
        addChild(vc)
        vc.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(vc.view)
        let top = vc.view.topAnchor.constraint(equalTo: view.topAnchor, constant: pageTopClearance(for: vc))
        NSLayoutConstraint.activate([
            top,
            vc.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            vc.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            vc.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        topPin = top
        current = vc
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { fadeIn(vc.view) }
        (vc as? Refreshable)?.refreshOnShow()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        trimToolbarSafeArea()
        updatePageTopClearance(animated: false)
    }

    /// The chrome toolbar is empty: give the pages the safe area of a plain titlebar so they keep their
    /// position (scroll views inset their content by the safe area). Full screen (toolbar hidden) → unchanged.
    private func trimToolbarSafeArea() {
        guard let w = view.window, w.toolbar != nil else { return }
        let inherited = view.safeAreaInsets.top - view.additionalSafeAreaInsets.top
        let extra = min(inherited, WindowChrome.plainTitlebarHeight(for: w)) - inherited
        if abs(view.additionalSafeAreaInsets.top - extra) > 0.5 {
            var insets = view.additionalSafeAreaInsets
            insets.top = extra
            view.additionalSafeAreaInsets = insets
        }
    }

    private func pageTopClearance(for vc: NSViewController, sidebarCollapsed: Bool? = nil) -> CGFloat {
        let collapsed = sidebarCollapsed ?? (parent as? NSSplitViewController)?.splitViewItems.first?.isCollapsed ?? false
        let bottom = WindowChrome.titlebarControlsFrame(in: view).map { WindowChrome.verticalOffsets(of: $0, in: view).bottom }
        return WindowChrome.pageTopClearance(sidebarCollapsed: collapsed, pageIsScrollView: vc.view is NSScrollView,
                                             safeAreaTop: view.safeAreaInsets.top, controlsBottom: bottom)
    }

    func updatePageTopClearance(animated: Bool, sidebarCollapsed: Bool? = nil) {
        guard let vc = current, let pin = topPin else { return }
        let want = pageTopClearance(for: vc, sidebarCollapsed: sidebarCollapsed)
        guard abs(pin.constant - want) > 0.5 else { return }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.allowsImplicitAnimation = true
                pin.animator().constant = want
            }
        } else {
            pin.constant = want
        }
    }
}

@MainActor
final class SidebarVC: NSViewController {
    let engine: QueueEngine
    let onSelect: (AppSection) -> Void
    private var items: [AppSection: SidebarItem] = [:]
    private var groupLabels: [(NSTextField, Int)] = []
    private let statusDot = NSView()
    private let statusLabel = makeLabel("", size: 11.5, weight: .medium, color: .secondaryLabelColor)
    private let pathLabel = makeLabel("", size: 10.5, color: .tertiaryLabelColor, mono: true)
    private let themeButton = CFButton("", style: .icon, symbol: AppTheme.current.symbol)
    private var cancellables = Set<AnyCancellable>()

    init(engine: QueueEngine, onSelect: @escaping (AppSection) -> Void) {
        self.engine = engine
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    // 侧边栏用系统「侧边栏材质」：深色下是磨砂半透明，透出一点桌面颜色（和访达一致）
    /// 侧边栏内容实际放在这里（macOS 26+ 是一块悬浮的 Liquid Glass 面板）
    private var panel: NSView!
    /// The visible panel (the glass view on macOS 26+, the material view before).
    private var panelFrameView: NSView!
    /// Floating-panel insets from the window edges (top, leading, bottom); macOS 26+ only.
    private var panelInsetConstraints: [NSLayoutConstraint] = []
    private var brand: NSView!
    private var brandTop: NSLayoutConstraint!

    override func loadView() {
        if WindowChrome.usesFloatingSidebar, #available(macOS 26.0, *) {
            // Transparent root: the split controller draws one backdrop behind the sidebar and the page.
            let root = NSView()
            // 悬浮玻璃面板：离窗口边缘 8pt，圆角 18。红黄绿按钮由系统放在工具栏高度的位置，正好落在面板里、四周留白均匀
            let glass = NSGlassEffectView()
            glass.cornerRadius = 18
            glass.style = .regular
            glass.tintColor = NSColor(srgbRed: 0.03, green: 0.05, blue: 0.06, alpha: 0.18)
            glass.translatesAutoresizingMaskIntoConstraints = false
            let inner = NSView()
            glass.contentView = inner
            inner.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(glass)
            let inset = WindowChrome.panelInset
            panelInsetConstraints = [
                glass.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
                glass.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
                glass.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
            ]
            NSLayoutConstraint.activate(panelInsetConstraints + [
                glass.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
                inner.topAnchor.constraint(equalTo: glass.topAnchor), inner.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                inner.leadingAnchor.constraint(equalTo: glass.leadingAnchor), inner.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            ])
            panel = inner
            panelFrameView = glass
            view = root
        } else {
            let root = BackdropView()
            let v = NSVisualEffectView()
            v.material = .sidebar
            v.blendingMode = .behindWindow
            v.state = .followsWindowActiveState
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: root.topAnchor), v.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
            panel = v
            panelFrameView = v
            view = root
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateChromeGeometry()
    }

    /// Places the floating panel and the brand block from the real window-button geometry
    /// (no hard-coded titlebar height). Runs on every layout pass; only touches constraints that changed.
    func updateChromeGeometry() {
        guard brandTop != nil, view.window != nil else { return }
        let controls = WindowChrome.titlebarControlsFrame(in: view)
        var inset: CGFloat = 0
        if !panelInsetConstraints.isEmpty {
            let left = controls.map { $0.minX - view.bounds.minX }
            let top = controls.map { WindowChrome.verticalOffsets(of: $0, in: view).top }
            inset = WindowChrome.panelInset(controlsLeft: left, controlsTop: top)
            for (i, c) in panelInsetConstraints.enumerated() {
                let want = i == 2 ? -inset : inset
                if abs(c.constant - want) > 0.25 { c.constant = want }
            }
        }
        let bottomInPanel = controls.map { WindowChrome.verticalOffsets(of: $0, in: view).bottom - inset }
        let want = WindowChrome.brandTop(controlsBottomInPanel: bottomInPanel)
        if abs(brandTop.constant - want) > 0.25 { brandTop.constant = want }
    }

    /// Panel and brand frames in window coordinates.
    func geometryInWindow() -> (panel: NSRect, brand: NSRect) {
        view.layoutSubtreeIfNeeded()
        return (panelFrameView.convert(panelFrameView.bounds, to: nil), brand.convert(brand.bounds, to: nil))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // 品牌区：按红黄绿按钮的实际位置放在它们下方（见 updateChromeGeometry），不再写死偏移
        let logo = NSImageView(image: makeLogoImage(size: 30))
        logo.wantsLayer = true; logo.layer?.cornerRadius = 7; logo.layer?.masksToBounds = true
        logo.widthAnchor.constraint(equalToConstant: 30).isActive = true
        logo.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let name = makeLabel("Gigaferry", size: 15, weight: .bold)
        let tag = makeLabel(L("储存卡 → 云端", "Cards → cloud"), size: 11, color: .tertiaryLabelColor)
        let brand = hstack([logo, vstack([name, tag], spacing: 0)], spacing: 10)
        self.brand = brand

        var navChildren: [NSView] = []
        for (gi, group) in AppSection.groups.enumerated() {
            let header = NSTextField(labelWithString: "")
            header.attributedStringValue = sidebarGroupTitle(gi, group.0)
            groupLabels.append((header, gi))
            let headerWrap = NSView(); headerWrap.translatesAutoresizingMaskIntoConstraints = false
            header.translatesAutoresizingMaskIntoConstraints = false
            headerWrap.addSubview(header)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 10),
                header.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor, constant: -4),
                headerWrap.heightAnchor.constraint(equalToConstant: gi == 0 ? 22 : 34),
            ])
            navChildren.append(headerWrap)
            for section in group.1 {
                let it = SidebarItem(symbol: section.icon, title: section.title)
                it.onClick = { [weak self] in self?.onSelect(section) }
                items[section] = it
                navChildren.append(it)
            }
        }
        let nav = vstack(navChildren, spacing: 2)
        nav.translatesAutoresizingMaskIntoConstraints = false
        for v in navChildren { v.widthAnchor.constraint(equalTo: nav.widthAnchor).isActive = true }

        // 底部：引擎状态 + 外观切换
        statusDot.wantsLayer = true; statusDot.layer?.cornerRadius = 3.5
        statusDot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        statusDot.heightAnchor.constraint(equalToConstant: 7).isActive = true
        pathLabel.lineBreakMode = .byTruncatingMiddle; pathLabel.maximumNumberOfLines = 1
        themeButton.onAction { [weak self] in self?.showThemeMenu() }
        let statusCol = vstack([hstack([statusDot, statusLabel], spacing: 6), pathLabel], spacing: 1)
        let footer = hstack([statusCol, flexibleSpacer(), themeButton], spacing: 6)
        footer.translatesAutoresizingMaskIntoConstraints = false
        brand.translatesAutoresizingMaskIntoConstraints = false

        panel.addSubview(brand)
        panel.addSubview(nav)
        panel.addSubview(footer)
        brandTop = brand.topAnchor.constraint(equalTo: panel.topAnchor, constant: WindowChrome.fallbackBrandTop)
        NSLayoutConstraint.activate([
            brandTop,
            brand.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 20),
            nav.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 18),
            nav.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 10),
            nav.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            footer.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -14),
        ])

        engine.uiChange.sink { [weak self] in self?.updateStatus() }.store(in: &cancellables)
        NASLink.shared.changes.sink { [weak self] in self?.updateStatus() }.store(in: &cancellables)
        NotificationCenter.default.addObserver(forName: .cfThemeChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateThemeButton() }
        }
        updateThemeButton()
        updateStatus()
    }

    func setSelected(_ section: AppSection) {
        for (s, b) in items { b.isSelectedRow = (s == section) }
    }

    func relocalize() {
        for (s, b) in items { b.setTitle(s.title) }
        for (h, gi) in groupLabels { h.attributedStringValue = sidebarGroupTitle(gi, AppSection.groups[gi].0) }
        updateThemeButton()
        updateStatus()
    }

    private func updateThemeButton() {
        themeButton.setSymbol(AppTheme.current.symbol)
        themeButton.toolTip = L("外观：", "Appearance: ") + AppTheme.current.title + L("（点击切换）", " (click to change)")
    }

    private func showThemeMenu() {
        let m = NSMenu()
        for t in AppTheme.allCases {
            let it = NSMenuItem(title: t.title, action: #selector(MenuAction.fire), keyEquivalent: "")
            let a = MenuAction { AppTheme.current = t }
            it.target = a; it.representedObject = a
            it.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
            it.state = AppTheme.current == t ? .on : .off
            m.addItem(it)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: themeButton.bounds.height + 4), in: themeButton)
    }

    private func updateStatus() {
        statusLabel.stringValue = engine.status
        pathLabel.attributedStringValue = osdString(engine.rcloneVersion.isEmpty ? "" : "rclone " + engine.rcloneVersion, color: .secondaryLabelColor, size: 9.5)
        pathLabel.toolTip = engine.rclonePath
        let color: NSColor = engine.ready ? .systemGreen : (engine.lastError != nil ? .systemRed : .systemOrange)
        statusDot.layer?.backgroundColor = color.cgColor
        // 侧边栏角标：正在传输显示百分比；否则显示排队数；完成 ✓ / 有失败 !（看过队列后消失）
        let pending = engine.jobs.filter { !$0.status.isFinal }.count
        let badge: String?
        switch engine.queueState {
        case .running:
            if let a = engine.activeJob, a.hasSizeInfo { badge = "\(Int(a.progress * 100))%" } else { badge = pending > 0 ? "\(pending)" : nil }
        case .verifying, .waiting, .paused:
            badge = pending > 0 ? "\(pending)" : nil
        case .done, .doneWithIssues, .idle:
            badge = engine.attentionBadge ?? (pending > 0 ? "\(pending)" : nil)
        }
        // Nothing local to show: the paired NAS's activity (running download's percentage, else its active count)
        let nas = NASLink.shared
        var nasBadge: String? = nil
        var tip: String? = nil
        if nas.isPaired, !nas.activeJobs.isEmpty {
            if let r = nas.runningJob, r.progress.totalBytes > 0, !r.progress.listing { nasBadge = "\(Int(r.progress.fraction * 100))%" }
            else { nasBadge = "\(nas.activeJobs.count)" }
            tip = L("NAS 上：\(nas.activeJobs.count) 个进行中/排队", "On the NAS: \(nas.activeJobs.count) active")
        }
        items[.transfers]?.setBadge(badge ?? nasBadge)
        items[.transfers]?.toolTip = tip
    }
}


/// 给自己的窗口拍照（窗口服务器合成后的样子，含毛玻璃/Liquid Glass）。
/// 只拍本 App 自己的窗口，不需要屏幕录制权限。CGWindowListCreateImage 在新 SDK 里被标为不可用，所以动态查找。
@MainActor func captureOwnWindow(_ w: NSWindow) -> CGImage? {
    typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    guard let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "CGWindowListCreateImage") else { return nil }
    let fn = unsafeBitCast(sym, to: Fn.self)
    // includingWindow = 1<<3；boundsIgnoreFraming = 1<<0 | bestResolution = 1<<3
    if ProcessInfo.processInfo.environment["GIGAFERRY_SNAPSHOT_WINDOW"] == "below", let screen = w.screen ?? NSScreen.main {
        // 窗口 + 它下面的桌面壁纸（没有屏幕录制权限时，别的 App 的窗口会被系统自动排除）
        let f = w.frame
        let cg = CGRect(x: f.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        return fn(cg, (1 << 2) | (1 << 3), UInt32(w.windowNumber), 1 << 3)?.takeRetainedValue()
    }
    return fn(.null, 1 << 3, UInt32(w.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue()
}


/// 侧边栏分组标题：「01  备份」——编号用等宽青色，像取景器屏显的通道号
@MainActor func sidebarGroupTitle(_ index: Int, _ title: String) -> NSAttributedString {
    let out = NSMutableAttributedString(attributedString: osdString(String(format: "%02d", index + 1), color: Theme.accent.withAlphaComponent(0.8), size: 10))
    out.append(NSAttributedString(string: "  " + title, attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.tertiaryLabelColor]))
    return out
}

/// File → Back Up to Google Drive ▸ one line per account, for what is selected on the NAS in Browse
@MainActor
final class NASToDriveMenu: NSObject, NSMenuDelegate {
    var menu = NSMenu()
    var browse: () -> BrowseVC? = { nil }
    override init() { super.init(); menu.delegate = self }
    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        if let b = browse(), b.canBackUpSelectionToDrive {
            for it in b.driveTargetsMenu().items { m.addItem(it.copy() as! NSMenuItem) }
        } else {
            m.addItem(withTitle: L("先在「浏览网盘」里选中 NAS 上的文件", "Select files on the NAS in Browse first"), action: nil, keyEquivalent: "").isEnabled = false
        }
    }
}
