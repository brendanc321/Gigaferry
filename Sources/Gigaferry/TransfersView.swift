import AppKit
import Combine

@MainActor
final class TransfersVC: NSViewController, Refreshable {
    let engine: QueueEngine
    private var content: NSStackView!
    private let subtitle = makeLabel("")
    private let pauseButton = CFButton("", style: .secondary, symbol: "pause.fill")
    private let bannerBox = NSStackView()
    private let promptBox = NSStackView()
    private let destPopup = NSPopUpButton()
    private let destFolder = CFButton("", style: .secondary, size: .small, symbol: "folder")
    private let volumesBox = NSStackView()
    private let queueBox = QueueStackView()
    private var queueSection: NSStackView!
    private let queueDetail = makeLabel("", color: .secondaryLabelColor)
    private lazy var speedControl = SpeedLimitControl(engine: engine)   // v1.4: Speed: Full ▾
    private let staleBar = NSStackView()                                 // v1.4: "3 queued tasks use the previous settings"
    private let staleLabel = makeLabel("", color: .secondaryLabelColor)
    private var cancellables = Set<AnyCancellable>()
    private var lastRemotesKey = ""

    // 实时监控面板（v1.3）
    private let telemetry = LiveTelemetryCard()
    private let nasSection = NASQueueSection()

    // v1.4 live state: "All done" summary / "Last run", Retry failed, forecast
    private let summaryBox = NSStackView()
    private var summarySig = ""
    private var celebratedRunEnd: Date? = nil
    private var lastRunExpanded = false
    private var retryFailedButton: CFButton!
    private var forecast: QueueForecast? = nil
    private var forecastAt = Date.distantPast

    // 小技巧
    private var tipsCard: TipsCard!

    // 拖放区
    private var dropView: DropView!
    private var dropHeight: NSLayoutConstraint!

    // 增量刷新签名 + 行复用
    private var jobRows: [UUID: JobRowView] = [:]
    private var rowSigs: [UUID: String] = [:]
    private var lastQueueSig = "", lastBannerSig = "", lastVolumeSig = ""
    /// 队列很长时只画前面一部分（几百张卡片同时排版会把主线程卡死）；点「显示全部」再展开
    private var showAllActive = false, showAllDone = false
    private static let activeCap = 30, doneCap = 10

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let (scroll, stack) = makeVScroll(maxWidth: 980)
        content = stack
        view = scroll
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHeader()
        for b in [bannerBox, promptBox, volumesBox] {
            b.orientation = .vertical; b.alignment = .leading; b.spacing = 10
        }
        add(bannerBox)
        add(promptBox)
        summaryBox.orientation = .vertical; summaryBox.alignment = .leading; summaryBox.spacing = 10
        add(summaryBox)
        add(telemetry)

        queueBox.orientation = .vertical; queueBox.alignment = .leading; queueBox.spacing = 10
        queueBox.onReorder = { [weak self] id, before in self?.engine.move(id, before: before) }
        let clear = CFButton(L("清除已完成", "Clear finished"), style: .plain, size: .small) { [weak self] in self?.clearFinishedTapped() }
        clear.toolTip = L("从队列里移除已完成/已取消的任务（「历史记录」里仍保留）（⌘⌫）", "Remove done/canceled tasks from the queue (they stay in History) (⌘⌫)")
        retryFailedButton = CFButton("", style: .plain, size: .small, symbol: "arrow.clockwise") { [weak self] in self?.engine.retryFailed() }
        retryFailedButton.toolTip = L("把所有失败的任务重新排队（⇧⌘R）", "Re-queue every failed task (⇧⌘R)")
        queueDetail.font = Typo.number(13)
        let qHeader = hstack([sectionTitle(L("队列", "Queue")), queueDetail, flexibleSpacer(), retryFailedButton, clear], spacing: 8, alignment: .centerY)
        staleLabel.font = Typo.caption
        let applyBtn = CFButton(L("全部改用当前设置", "Apply current settings"), style: .secondary, size: .small) { [weak self] in self?.engine.applyCurrentSettingsToPending() }
        staleBar.setViews([symbolView("slider.horizontal.3", color: .systemOrange, size: 11)!, staleLabel, applyBtn], in: .leading)
        staleBar.spacing = 6; staleBar.alignment = .centerY; staleBar.isHidden = true
        queueSection = vstack([qHeader, staleBar, queueBox], spacing: 12)
        qHeader.widthAnchor.constraint(equalTo: queueSection.widthAnchor).isActive = true
        queueBox.widthAnchor.constraint(equalTo: queueSection.widthAnchor).isActive = true
        add(queueSection)

        // Gigaferry NAS: the paired NAS's queue (hidden while no NAS is paired; see NASQueueView.swift)
        nasSection.openSettings = { [weak self] in (self?.view.window?.contentViewController as? RootSplitVC)?.selectSection(.settings) }
        add(nasSection)
        nasSection.onActivity = { [weak self] in self?.refresh() }

        add(dropCard())
        add(volumesBox)
        tipsCard = TipsCard(tips: tips())
        tipsCard.onClose = { [weak self] in
            Prefs.set(true, forKey: "cf.tipsHidden"); self?.tipsCard.isHidden = true
        }
        tipsCard.isHidden = Prefs.bool(forKey: "cf.tipsHidden")
        add(tipsCard)
        content.setCustomSpacing(24, after: content.arrangedSubviews[0])
        NotificationCenter.default.addObserver(forName: .cfThemeChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tipsCard.isHidden = Prefs.bool(forKey: "cf.tipsHidden")
                self.tipsCard.setTips(self.tips())
            }
        }

        engine.uiChange.sink { [weak self] in self?.refresh() }.store(in: &cancellables)
        // Looking at the queue quiets the Dock / menu-bar "!" and "✓" badges
        for n in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markSeenIfVisible() }
            }
        }
        refresh()
    }

    /// The user can see this page (window key, app active) → failures / completion count as seen.
    private func markSeenIfVisible() {
        guard isViewLoaded, let w = view.window, w.isKeyWindow, NSApp.isActive, w.occlusionState.contains(.visible) else { return }
        if engine.hasUnseenFailures || engine.hasUnseenCompletion { engine.markAttentionSeen() }
    }

    /// Clear finished; when failed tasks exist, offer to clear them too (they stay in History).
    func clearFinishedTapped() {
        let failed = engine.failedJobs.count
        guard failed > 0 else { engine.clearFinished(); return }
        let a = NSAlert()
        a.messageText = (failed == 1 ? L("也清除 1 个失败的任务吗？", "Also clear the failed task?") : L("也清除 \(failed) 个失败的任务吗？", "Also clear the \(failed) failed tasks?"))
        a.informativeText = L("清除后它们仍会留在「历史记录」里。想稍后重试的话，选「保留失败的」。",
                              "They stay in History either way. Keep them if you want to retry later.")
        // The safe choice is the default (Return): keep failed tasks so they can still be retried
        a.addButton(withTitle: L("保留失败的", "Keep failed"))
        a.addButton(withTitle: L("全部清除", "Clear all"))
        a.addButton(withTitle: L("取消", "Cancel"))
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard let self else { return }
            if r == .alertFirstButtonReturn { engine.clearFinished() }
            else if r == .alertSecondButtonReturn { engine.clearFinishedAndFailed() }
        }
        if let w = view.window { a.beginSheetModal(for: w, completionHandler: handle) } else { handle(a.runModal()) }
    }

    /// "Show in Gigaferry": open Browse at the run's destination (Browse observes cfRevealInBrowse).
    private func revealRun(_ s: RunSummary) {
        if let local = s.revealLocal { JobRowView.reveal(local); return }
        guard let r = s.revealRemote else { return }
        (view.window?.contentViewController as? RootSplitVC)?.selectSection(.browse)
        let path = s.revealPath
        DispatchQueue.main.async { [weak engine] in engine?.postRevealInBrowse(remote: r, path: path) }
    }

    func refreshOnShow() { syncDestFields(); refresh(); tipsCard?.setTips(tips()); nasSection.refresh(); NASLink.shared.visibilityChanged() }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nil)
    }

    private func tips() -> [String] {
        var t = [
            L("插入储存卡会问这次拍摄叫什么（日期、项目、机位），文件夹就按你的习惯排好；也可以把卡拖到 Dock 上的 Gigaferry 图标。", "Plug in a card and Gigaferry asks for the shoot — date, project, camera — so folders match how you organise footage. Or drop the card onto the Dock icon."),
            L("看到「已校验 · 可放心格式化」之后，再去相机里格式化储存卡。", "Only format a card after it shows “Verified · safe to format”."),
            L("按 ⌘K 打开命令面板，所有功能都能搜到。", "Press ⌘K for the command palette — every action is searchable."),
            L("同一张卡再备份一次会进同一个文件夹，只补传新拍的片段；两张卡都从 C0001 开始也不会互相覆盖。", "Backing up the same card again reuses its folder and only adds new clips; two cards that both start at C0001 never overwrite each other."),
            L("Google 每天约 750 GB 上传上限。超过会自动暂停，第二天自动续传，不用守着。", "Google allows ~750 GB of uploads a day. Gigaferry pauses at the cap and resumes the next day by itself."),
            L("拖动队列里的卡片可以调整先后顺序；右键卡片可以在 Google Drive 网页里打开。", "Drag queue cards to reorder; right-click one to open it in Google Drive."),
            L("「历史记录」可以导出 CSV，方便整理项目素材清单。", "Export History as CSV to keep a footage log for each project."),
            L("整夜挂机时，App 会自动阻止 Mac 睡眠；断网会在 2、10、30 分钟后自动重试。", "Overnight, the app keeps the Mac awake and retries network drops after 2, 10 and 30 minutes."),
            L("在「浏览网盘」里，可以直接从访达拖文件进去上传。", "In Browse, drag files in from Finder to upload them right there."),
            L("侧边栏左下角可以切换外观：深色、浅色、深色玻璃。", "Switch the look — dark, light or dark glass — from the bottom of the sidebar."),
        ]
        if engine.remotes.contains(where: { $0.isDrive && !$0.usesOwnClient }) {
            t.insert(L("换成你自己的 Google 通道：只有你在用，不会被和别的软件一起限速（我的网盘 → 用我自己的通道）。",
                       "Switch to your own Google key: only you use it, so it isn't throttled along with other apps (Remotes → Use my own key)."), at: 0)
        }
        return t
    }

    /// 今天还能传多少（Google 每日约 750 GB；滚动 24 小时）
    private var remainingToday: Int64 { engine.capRemaining(engine.primaryCapRemote) }

    /// 设备超过今天剩余额度时的提示
    private func capHint(_ vol: VolumeInfo) -> NSTextField? {
        guard vol.used > remainingToday else { return nil }
        let days = Int((Double(vol.used - remainingToday) / Double(QueueEngine.dailyCapBytes)).rounded(.up)) + 1
        let l = makeLabel(L("超过今天剩余额度（约 ", "More than today's remaining quota (~") + Format.bytes(remainingToday)
                          + L("），会自动分 \(days) 天传完", "); will finish over \(days) days automatically"), color: .systemOrange)
        l.font = Typo.caption
        l.toolTip = L("Google Drive 每个账号每天约 750 GB 上传上限。到上限后队列自动暂停，第二天自动续传。",
                      "Google Drive allows ~750 GB of uploads per account per day. The queue pauses at the cap and resumes the next day.")
        return l
    }
    private func add(_ v: NSView) { content.addArrangedSubview(v); pinWidth(v, to: content) }

    private func buildHeader() {
        pauseButton.onAction { [weak self] in
            guard let self else { return }
            if engine.globalPaused { engine.resumeAll() } else { engine.pauseAll() }
        }
        let newBtn = CFButton(L("新建任务", "New task"), style: .primary, symbol: "plus") { [weak self] in self?.openNewSheet() }
        newBtn.toolTip = L("上传、下载、网盘互传（⌘N）", "Upload, download, or cloud-to-cloud (⌘N)")
        speedControl.openSettings = { [weak self] in (self?.view.window?.contentViewController as? RootSplitVC)?.selectSection(.settings) }
        add(pageHeader(L("传输队列", "Transfers"), subtitle: subtitle, actions: [speedControl, pauseButton, newBtn]))
    }

    // MARK: 拖放区（含「备份到」位置）

    private func dropCard() -> NSView {
        let drop = DropView(frame: .zero)
        drop.translatesAutoresizingMaskIntoConstraints = false
        dropHeight = drop.heightAnchor.constraint(equalToConstant: 150)
        dropHeight.isActive = true
        drop.onDrop = { [weak self] urls in self?.handleDrop(urls) }
        dropView = drop

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "square.and.arrow.down.on.square", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 20, weight: .medium)
        icon.contentTintColor = Theme.accent
        let t1 = makeLabel(L("把储存卡、SSD、文件夹或文件拖到这里", "Drop a card, SSD, folder or file here"))
        t1.font = .systemFont(ofSize: 15, weight: .semibold)
        let pick = CFButton(L("选择…", "Choose…"), style: .plain, size: .small) { [weak self] in self?.pickAndAdd() }
        let titleRow = hstack([icon, t1, pick], spacing: 10)

        destPopup.controlSize = .small
        destPopup.font = .systemFont(ofSize: 12)
        destPopup.widthAnchor.constraint(equalToConstant: 210).isActive = true
        destPopup.onAction { [weak self] in
            guard let self else { return }
            // Any account's My Drive or one of its Shared drives ("gdrive2,team_drive=…")
            engine.defaultDestRemote = destPopup.selectedSpec
            engine.scheduleSave()
        }
        // Destination folder: chosen in the cloud folder picker (no typing paths)
        destFolder.lineBreakMode = .byTruncatingMiddle
        destFolder.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        destFolder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        destFolder.toolTip = L("选择网盘里的文件夹", "Choose a folder in the cloud")
        destFolder.onAction { [weak self] in
            guard let self, let remote = engine.defaultDestRemote, !remote.isEmpty else { _ = self?.requireRemote(); return }
            DriveFolderPicker.present(from: self, engine: engine, remote: remote, initialPath: engine.defaultDestPath) { [weak self] path in
                guard let self, let path else { return }
                engine.defaultDestPath = path
                engine.scheduleSave()
                syncDestFields()
            }
        }
        let to = makeLabel(L("备份到", "Back up to"), color: .secondaryLabelColor); to.font = Typo.caption
        let slash = makeLabel("/", color: .tertiaryLabelColor)
        let info = CFButton("", style: .icon, symbol: "info.circle")
        info.toolTip = L("储存卡会打开「备份储存卡」窗口：填拍摄日期、项目和机位，文件夹按「设置 → 储存卡备份」里的结构命名（如 2026.11.25 Brand Film/Cam A），保留卡里的 PRIVATE/M4ROOT/CLIP 结构；不同卡的同名片段不会互相覆盖，同一张卡再备份只补传新文件。普通文件夹则建同名子文件夹。只记录路径，不会拷贝到本机。",
                         "A card opens the import sheet: enter the shoot date, project and camera, and folders follow the layout in Settings → Card backups (e.g. 2026.11.25 Brand Film/Cam A), keeping the card's PRIVATE/M4ROOT/CLIP structure. Same-named clips from different cards never overwrite each other, and the same card again only adds new files. Regular folders get a same-named subfolder. Only paths are recorded; nothing is copied to your Mac.")
        let destRow = hstack([to, destPopup, slash, destFolder, info], spacing: 6)
        let note = makeLabel(L("只记录路径，不拷贝到本机 · 可一次拖入多张卡排队 · 也可以拖到 Dock 图标上", "Paths only, nothing copied to your Mac · drop several cards to queue them · or drop onto the Dock icon"),
                             color: .tertiaryLabelColor)
        note.font = Typo.caption
        let col = vstack([titleRow, destRow, note], spacing: 10, alignment: .centerX)
        col.translatesAutoresizingMaskIntoConstraints = false
        drop.addSubview(col)
        NSLayoutConstraint.activate([
            col.centerXAnchor.constraint(equalTo: drop.centerXAnchor),
            col.centerYAnchor.constraint(equalTo: drop.centerYAnchor),
            col.widthAnchor.constraint(lessThanOrEqualTo: drop.widthAnchor, constant: -40),
        ])
        syncDestFields()
        return drop
    }

    // MARK: Refresh

    private func refresh() {
        // 不在屏幕上时不刷新（切回来时 refreshOnShow 会补一次）
        guard isViewLoaded, view.window != nil else { return }
        let state = engine.queueState
        if Date().timeIntervalSince(forecastAt) >= 1 { forecast = engine.queueForecast(); forecastAt = Date() }
        // The NAS at work while this Mac isn't: its tasks come first, last week's "All done" steps back
        let nasBusy = nasSection.activeCount > 0 && { switch state { case .idle, .done, .doneWithIssues: return true; default: return false } }()
        subtitle.stringValue = nasBusy ? L("NAS 上有 \(nasSection.activeCount) 个任务在传", "\(nasSection.activeCount) task(s) under way on the NAS") : subtitleText(state)
        placeNAS(first: nasBusy)
        markSeenIfVisible()
        rebuildSummary(state, quiet: nasBusy)
        pauseButton.setTitle(engine.globalPaused ? L("全部继续", "Resume all") : L("全部暂停", "Pause all"))
        pauseButton.setSymbol(engine.globalPaused ? "play.fill" : "pause.fill")
        pauseButton.isHidden = engine.jobs.allSatisfy { $0.status.isFinal }
        updateMetrics()

        let key = engine.remotes.map { $0.name }.joined(separator: ",") + "|" + (engine.defaultDestRemote ?? "") + "|" + engine.accountsSignature
        if key != lastRemotesKey { lastRemotesKey = key; syncDestFields() }

        // 只在签名变化时重建（避免每秒重建整个界面 → 丝滑）
        let bsig = "\(engine.cappedRemotes)|\(engine.dailyCapUntil?.timeIntervalSince1970 ?? 0)|\(engine.remotes.isEmpty)|\(engine.authProblem ?? "")|\(engine.ready)|\(engine.storageFullSince != nil)"
        if bsig != lastBannerSig { lastBannerSig = bsig; rebuildBanners() }

        let vsig = engine.externalVolumes.map { "\($0.id)\($0.uuid ?? "")\(engine.isVolumeBusy($0))\(engine.isNeverOffered($0))\(engine.isVerified($0))" }.joined(separator: ",")
            + "|" + (engine.newlyMounted?.id ?? "") + "|\(engine.verifyingJobs.count)"
            + "|\(engine.history.count)|\(engine.jobs.filter { $0.status == .completed }.count)"
        if vsig != lastVolumeSig { lastVolumeSig = vsig; renderVolumes() }

        // 签名里必须包含“是否已知总大小”和“是否在校验”，否则进度条/校验中状态永远出不来（旧版 bug）
        var qsig = "\(engine.globalPaused)|\(showAllActive)|\(showAllDone)|"
        qsig.reserveCapacity(engine.jobs.count * 48)
        for j in engine.jobs { qsig += rowSig(j); qsig += "|" }
        if qsig != lastQueueSig {
            lastQueueSig = qsig; rebuildQueue()
        }
        for job in engine.jobs where job.status == .running { jobRows[job.id]?.updateLiveStats(job) }
        // v1.4: waiting tasks that still carry settings from before the last change
        let stale = engine.pendingJobsWithOlderSettings.count
        staleBar.isHidden = stale == 0
        if stale > 0 { staleLabel.stringValue = L("\(stale) 个等待中的任务用的是之前的设置", "\(stale) waiting task(s) use the previous settings") }
        for job in engine.jobs where job.status == .queued { jobRows[job.id]?.setStartEstimate(forecast?.starts[job.id]) }
        let failed = engine.failedJobs.count
        // The "All done" card has its own Retry button next to the issues; don't show two
        var cardHasRetry = false
        if case .doneWithIssues = state { cardHasRetry = true }
        retryFailedButton.isHidden = failed == 0 || cardHasRetry
        if failed > 0 { retryFailedButton.setTitle(retryFailedTitle(failed)) }
    }

    /// One line under the page title, from the queue state (+ forecast while running).
    private func subtitleText(_ state: QueueState) -> String {
        let more = engine.jobs.filter { $0.status == .queued }.count
        switch state {
        case .running:
            guard let job = engine.activeJob else { return L("正在收尾…", "Finishing up…") }
            var t = L("正在传输 ", "Transferring ") + job.sourceLabel
            if more > 0 { t += L(" · 另有 \(more) 个排队", " · \(more) more queued") }
            if let f = forecast, more > 0 || f.capPauses > 0 { t += " · " + QueueEngine.forecastPhrase(f) }
            return t
        case .verifying:
            let n = engine.verifyingJobs.count
            return (n == 1 ? L("正在与网盘核对 1 个任务…", "Checking 1 task against the cloud…") : L("正在与网盘核对 \(n) 个任务…", "Checking \(n) tasks against the cloud…"))
        case .waiting(.retry(let d)):
            return L("等待自动重试（", "Waiting to retry (") + Format.relative(d) + L("）", ")")
        case .waiting(.dailyCap(let d)):
            return L("已到 Google 每日上限 · ", "Google daily cap reached · ") + (d.map { L("约 ", "resumes ≈ ") + Format.clockDay($0) + L(" 自动续传", "") } ?? L("稍后自动续传", "resumes automatically"))
        case .waiting(.card(let name)):
            return L("插入储存卡「\(name)」后继续", "Insert card “\(name)” to continue")
        case .paused:
            if engine.globalPaused, let until = engine.pausedUntil {
                return L("已暂停，", "Paused · resumes at ") + Format.clockDay(until) + L(" 自动继续", "")
            }
            if engine.storageFullSince != nil { return L("网盘空间已满，队列已暂停", "Google Drive is full — queue paused") }
            return engine.globalPaused ? L("已全部暂停", "All paused") : L("有任务已暂停 · 点「继续」接着传", "Some tasks are paused · resume them to continue")
        case .done(let s), .doneWithIssues(let s):
            return s.headline + " · " + L("完成于 ", "finished ") + Format.clockDay(s.finishedAt)
        case .idle:
            let failed = engine.failedJobs.count
            if failed > 0 {
                return (failed == 1 ? L("空闲 · 1 个任务失败，可在下面重试", "Idle · 1 failed task below") : L("空闲 · \(failed) 个任务失败，可在下面重试", "Idle · \(failed) failed tasks below"))
            }
            return L("空闲 · 拖入储存卡即可开始备份", "Idle · drop a card to start a backup")
        }
    }

    /// "All done" card while the latest summary is fresh; afterwards a collapsible "Last run" row (only when idle).
    /// The NAS's section above this Mac's summary and queue, or in its usual place below them
    private func placeNAS(first: Bool) {
        let views = content.arrangedSubviews
        guard let at = views.firstIndex(of: nasSection), let summary = views.firstIndex(of: summaryBox), let queue = views.firstIndex(of: queueSection), (at < summary) != first else { return }
        content.removeArrangedSubview(nasSection)
        content.insertArrangedSubview(nasSection, at: first ? summary : queue)      // the queue moved up by one when it left
    }

    private func rebuildSummary(_ state: QueueState, quiet: Bool) {
        let s = engine.lastRun
        let mode: String
        switch state {
        case .done, .doneWithIssues: mode = quiet ? "last" : "card"
        case .idle: mode = s == nil ? "none" : "last"
        case .running, .verifying, .waiting, .paused: mode = "none"
        }
        let failed = engine.failedJobs.count
        let checking = s?.jobIDs.contains { engine.verifyingJobs.contains($0) } ?? false
        let sig = "\(mode)|\(s?.finishedAt.timeIntervalSince1970 ?? 0)|\(s?.verified ?? 0)|\(s?.issues.count ?? 0)|\(failed)|\(lastRunExpanded)|\(checking)|\(engine.capUsed24h(engine.primaryCapRemote) / 1_000_000_000)"
        guard sig != summarySig else { return }
        summarySig = sig
        summaryBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let s, mode == "card" {
            let card = RunSummaryCard(summary: s, engine: engine) { [weak self] in self?.revealRun(s) }
            summaryBox.addArrangedSubview(card); pinWidth(card, to: summaryBox)
            if celebratedRunEnd != s.finishedAt {
                celebratedRunEnd = s.finishedAt
                // Only celebrate a run that just ended (not a summary restored at launch)
                if Date().timeIntervalSince(s.finishedAt) < 120 { DispatchQueue.main.async { card.celebrate() } }
            }
        } else if let s, mode == "last" {
            let v = LastRunView(summary: s, engine: engine, expanded: lastRunExpanded) { [weak self] in
                self?.lastRunExpanded.toggle(); self?.refresh()
            }
            summaryBox.addArrangedSubview(v); pinWidth(v, to: summaryBox)
        }
        summaryBox.isHidden = summaryBox.arrangedSubviews.isEmpty
    }

    /// 一行卡片的外观取决于这些字段；字段不变就复用原来的卡片（不重建、不重新排版）
    private func rowSig(_ j: TransferJob) -> String {
        "\(j.id.uuidString)\(j.status.rawValue)\(j.verified)\(j.hasSizeInfo)\(engine.verifyingJobs.contains(j.id))\(j.autoRetries ?? 0)\(j.verifyNote ?? "")\(j.sourceLabel)\(j.includeFiles?.count ?? -1)\(j.error?.count ?? 0)"
            + "\(j.verifyState?.rawValue ?? "")\(j.errorKind?.rawValue ?? "")\(j.failedFiles?.count ?? 0)\(engine.isVerifyRunning(j.id))\(verifyBucket(j))\(j.destFs)"
            + (j.status == .queued ? engine.presetTag(for: j) + "\(engine.hasOlderSettings(j))\(j.presetPinned ?? false)" : "")
            + "\(j.verifyPending ?? false)\(j.resume?.notes.count ?? 0)\(j.bigFile ?? false)"
    }

    /// Verify progress in 10 % steps (the row is rebuilt at most ~10 times per check)
    private func verifyBucket(_ j: TransferJob) -> Int {
        guard let p = engine.verifyProgress(j.id), p.total > 0 else { return -1 }
        return p.done * 10 / p.total
    }

    private func updateMetrics() {
        // Live monitor only while the queue has work; when it's done the summary card takes its place
        let show: Bool
        switch engine.queueState {
        case .running, .waiting, .paused: show = true
        case .verifying: show = engine.runInProgress
        case .idle, .done, .doneWithIssues: show = false
        }
        telemetry.isHidden = !show
        if show { telemetry.update(engine) }
    }

    private func rebuildBanners() {
        bannerBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let msg = engine.authProblem {
            addBanner(BannerView(kind: .danger, title: msg,
                                 message: L("Google 的登录过期或被撤销时会这样。「修复」会用原来的通道重新登录一次；还在用 rclone 公用通道的话，也可以顺便换成你自己的通道。",
                                            "This happens when Google's sign-in expires or is revoked. Fix signs in again with the same key; if you're on rclone's shared key, you can also switch to your own there."),
                                 actionTitle: L("修复", "Fix")) { [weak self] in
                (self?.view.window?.contentViewController as? RootSplitVC)?.reconnectBestWay()
            })
        }
        if let cap = engine.dailyCapUntil {
            let which = engine.cappedRemotes.joined(separator: ", ")
            addBanner(BannerView(kind: .warning,
                                 title: L("已达每日上传上限（Google 约 \(Format.bytes(QueueEngine.dailyCapBytes))/24 小时）", "Daily upload limit reached (Google ~\(Format.bytes(QueueEngine.dailyCapBytes)) per 24 h)")
                                    + (which.isEmpty ? "" : " · " + which),
                                 message: L("上传到这个网盘的任务已暂停，将在 ", "Uploads to this remote are paused and resume ") + Format.relative(cap)
                                    + L("（约 \(Format.clockDay(cap))）自动续传。等待期间 Mac 可以睡眠，醒来后队列自动继续。也可以在任务上点 ⚡︎ 立即续传。",
                                        " (≈ \(Format.clockDay(cap))). Your Mac may sleep; the queue resumes when it wakes. Click ⚡︎ on a task to resume now.")))
        }
        if engine.storageFullSince != nil {
            addBanner(twoActionBanner(kind: .danger, title: L("网盘空间已满，队列已暂停", "Google Drive is full — queue paused"),
                                      message: L("任务都还在队列里，不会丢。腾出空间（清空网盘回收站常常就够了）后点「继续」。",
                                                 "Your tasks are still queued. Free up space (emptying Drive's Trash often does it), then click Resume."),
                                      primary: (L("继续", "Resume"), { [weak self] in self?.engine.resumeAfterStorageFull() }),
                                      secondary: (L("打开网盘回收站", "Open Drive Trash"), {
                                          if let u = URL(string: "https://drive.google.com/drive/trash") { NSWorkspace.shared.open(u) }
                                      })))
        }
        if engine.ready && engine.remotes.isEmpty {
            addBanner(BannerView(kind: .info,
                                 title: L("还没有连接网盘", "No remote connected"),
                                 message: L("先连接 Google Drive 或其他云盘，才能开始备份。", "Connect Google Drive or another cloud to start backing up."),
                                 actionTitle: L("去连接", "Connect")) { [weak self] in
                (self?.view.window?.contentViewController as? RootSplitVC)?.connectDrive()
            })
        }
        bannerBox.isHidden = bannerBox.arrangedSubviews.isEmpty
    }

    /// 增量更新队列：按任务 id 复用卡片，只重建外观有变化的那几张；
    /// 队列很长时只显示进行中/排队的前 \(activeCap) 个 + 最近结束的 \(doneCap) 个，其余折叠成一行「显示全部」。
    private func rebuildQueue() {
        let empty = engine.jobs.isEmpty
        queueSection.isHidden = empty
        dropHeight.constant = empty ? 168 : 118
        let active = engine.jobs.filter { !$0.status.isFinal }
        let done = engine.jobs.filter { $0.status.isFinal }
        queueDetail.stringValue = [!active.isEmpty ? L("\(active.count) 个进行中/排队", "\(active.count) active") : nil,
                                   !done.isEmpty ? L("\(done.count) 个已结束", "\(done.count) finished") : nil].compactMap { $0 }.joined(separator: " · ")

        let shownActive = showAllActive ? active : Array(active.prefix(Self.activeCap))
        queueBox.tailBefore = active.count > shownActive.count ? active[shownActive.count].id : nil
        let shownDone = showAllDone ? done : Array(done.suffix(Self.doneCap))
        // 排队序号（「排在第 N 个」）单独算一次，避免每张卡片各自遍历整个队列
        var queuePos: [UUID: Int] = [:]
        var n = 0
        for j in engine.jobs where j.status == .queued { n += 1; queuePos[j.id] = n }

        var wanted: [NSView] = []
        var keep = Set<UUID>()
        func row(for job: TransferJob) -> JobRowView {
            keep.insert(job.id)
            let sig = rowSig(job)
            if let r = jobRows[job.id], rowSigs[job.id] == sig {
                r.setQueuePosition(queuePos[job.id])
                return r
            }
            let r = JobRowView(job: job, engine: engine, queuePosition: queuePos[job.id])
            jobRows[job.id] = r; rowSigs[job.id] = sig
            return r
        }
        for j in shownActive { wanted.append(row(for: j)) }
        if active.count > shownActive.count {
            wanted.append(moreRow(L("还有 \(active.count - shownActive.count) 个任务在排队", "\(active.count - shownActive.count) more queued"),
                                  button: L("显示全部", "Show all")) { [weak self] in self?.showAllActive = true; self?.refresh() })
        } else if showAllActive && active.count > Self.activeCap {
            wanted.append(moreRow(nil, button: L("收起", "Show less")) { [weak self] in self?.showAllActive = false; self?.refresh() })
        }
        if done.count > shownDone.count {
            wanted.append(moreRow(L("另有 \(done.count - shownDone.count) 个已结束的任务", "\(done.count - shownDone.count) more finished"),
                                  button: L("显示全部", "Show all")) { [weak self] in self?.showAllDone = true; self?.refresh() })
        } else if showAllDone && done.count > Self.doneCap {
            wanted.append(moreRow(nil, button: L("收起", "Show less")) { [weak self] in self?.showAllDone = false; self?.refresh() })
        }
        for j in shownDone { wanted.append(row(for: j)) }

        // 丢掉已经不显示的卡片
        for id in jobRows.keys where !keep.contains(id) { jobRows[id] = nil; rowSigs[id] = nil }
        // 顺序和内容都没变就什么都不做；否则只替换需要变的子视图
        let current = queueBox.arrangedSubviews
        if current.count == wanted.count && zip(current, wanted).allSatisfy({ $0 === $1 }) { return }
        let wantedSet = Set(wanted.map { ObjectIdentifier($0) })
        for v in current where !wantedSet.contains(ObjectIdentifier(v)) { v.removeFromSuperview() }
        for (i, v) in wanted.enumerated() {
            if i < queueBox.arrangedSubviews.count, queueBox.arrangedSubviews[i] === v { continue }
            if v.superview === queueBox {
                queueBox.removeArrangedSubview(v)
                queueBox.insertArrangedSubview(v, at: i)
            } else {
                queueBox.insertArrangedSubview(v, at: i)
                pinWidth(v, to: queueBox)
            }
        }
    }

    /// 折叠行：「还有 N 个 · 显示全部」
    private func moreRow(_ text: String?, button: String, action: @escaping () -> Void) -> NSView {
        let b = CFButton(button, style: .plain, size: .small, action: action)
        var items: [NSView] = []
        if let text {
            let l = makeLabel(text, color: .secondaryLabelColor); l.font = Typo.caption
            items.append(l)
        }
        items += [flexibleSpacer(), b]
        let r = hstack(items, spacing: 8, alignment: .centerY)
        r.edgeInsets = NSEdgeInsets(top: 2, left: 18, bottom: 2, right: 8)
        return r
    }

    private func addBanner(_ b: NSView) { bannerBox.addArrangedSubview(b); pinWidth(b, to: bannerBox) }

    @discardableResult
    private func requireRemote() -> Bool {
        if let r = engine.defaultDestRemote, !r.isEmpty { return true }
        let a = NSAlert()
        a.messageText = L("请先选择网盘", "Choose a remote first")
        a.informativeText = L("请到「我的网盘」添加或选择一个网盘，作为备份目的地。", "Add or select a remote under Remotes as the backup destination.")
        a.runModal()
        return false
    }

    private func lastBackupPill(_ vol: VolumeInfo) -> Pill {
        guard let last = engine.lastBackup(of: vol) else {
            if let part = engine.lastPartialBackup(of: vol) {
                let p = Pill(L("只备份了一部分", "Partly backed up"), tint: .systemOrange, symbol: "circle.lefthalf.filled")
                p.toolTip = L("\(Format.relative(part.finishedAt))只备份了卡里选中的内容，不要格式化这张卡。",
                              "Only the chosen clips were backed up \(Format.relative(part.finishedAt)) — don't format this card.")
                return p
            }
            return Pill(L("还没备份过", "Never backed up"), tint: .secondaryLabelColor)
        }
        var s = L("上次备份 ", "Backed up ") + Format.relative(last.finishedAt ?? last.createdAt)
        if last.latestCheckPassed { s += L(" · 已校验", " · verified") }
        let p = Pill(s, tint: .systemGreen, symbol: last.latestCheckPassed ? "checkmark" : nil)
        if let f = last.cardFolder ?? Optional(last.destFs) { p.toolTip = f }
        return p
    }

    private func volumeSymbol(_ vol: VolumeInfo) -> String { vol.isCameraCard || vol.isRemovable ? "sdcard" : "externaldrive" }

    private func kindPill(_ vol: VolumeInfo) -> Pill {
        if vol.isCameraCard { return Pill(vol.format?.label ?? L("储存卡", "Camera card"), tint: Theme.accent, symbol: "camera") }
        return Pill(L("硬盘", "Drive"), tint: .secondaryLabelColor)
    }

    /// Eject a card: off the main thread; asks first when its backup hasn't been verified
    private func eject(_ vol: VolumeInfo) {
        if !engine.isVerified(vol) {
            let a = NSAlert()
            a.messageText = L("「\(vol.name)」的备份还没校验，确定推出吗？", "“\(vol.name)” hasn't been verified. Eject anyway?")
            a.informativeText = engine.lastBackup(of: vol) == nil
                ? L("这张卡还没有完整备份过。", "This card hasn't been fully backed up yet.")
                : L("推出不会删除任何东西，只是校验还没做完。", "Ejecting doesn't delete anything; the check just hasn't run yet.")
            a.addButton(withTitle: L("推出", "Eject"))
            a.addButton(withTitle: L("取消", "Cancel"))
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        engine.ejectVolume(vol) { err in
            guard let err else { return }
            let a = NSAlert()
            a.messageText = L("没能推出「\(vol.name)」", "Couldn't eject “\(vol.name)”")
            a.informativeText = err
            a.runModal()
        }
    }

    private func volumeMenu(_ vol: VolumeInfo) -> NSMenu {
        let m = NSMenu()
        func item(_ t: String, _ sym: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let it = NSMenuItem(title: t, action: #selector(MenuAction.fire), keyEquivalent: "")
            let a = MenuAction(action); it.target = a; it.representedObject = a
            it.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            it.isEnabled = enabled
            m.addItem(it)
        }
        item(L("备份…", "Back up…"), "arrow.up.circle") { [weak self] in self?.engine.backupVolume(vol) }
        item(L("推出", "Eject"), "eject", enabled: !engine.isVolumeBusy(vol)) { [weak self] in self?.eject(vol) }
        m.addItem(.separator())
        if engine.isNeverOffered(vol) {
            item(L("插入时再提示备份", "Offer to back up when inserted"), "bell") { [weak self] in self?.engine.setNeverOffer(vol, false) }
        } else {
            item(L("以后不再提示这个设备", "Never offer for this drive"), "bell.slash") { [weak self] in self?.engine.setNeverOffer(vol, true) }
        }
        return m
    }

    private func renderVolumes() {
        promptBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        volumesBox.arrangedSubviews.forEach { $0.removeFromSuperview() }

        // 新插入设备的提示（放在页面顶部，醒目）
        if let vol = engine.newlyMounted {
            let card = CardBox(title: nil)
            card.strokeColor = Theme.accent.withAlphaComponent(0.5)
            let title = makeLabel(L("插入了储存卡：", "Card inserted: ") + vol.name); title.font = .systemFont(ofSize: 14, weight: .semibold)
            let sub = makeLabel(L("已用 ", "Used ") + Format.bytes(vol.used) + L(" / 共 ", " of ") + Format.bytes(vol.total), color: .secondaryLabelColor)
            sub.font = Typo.caption
            let backup = CFButton(L("备份…", "Back up…"), style: .primary, symbol: "arrow.up.circle.fill") { [weak self] in
                self?.engine.backupVolume(vol)
            }
            backup.toolTip = L("填写拍摄日期、项目和机位，然后开始", "Name the shoot and camera, then start")
            let never = CFButton(L("不再提示", "Never for this card"), style: .plain, size: .small) { [weak self] in self?.engine.setNeverOffer(vol, true) }
            let ignore = CFButton(L("忽略", "Dismiss"), style: .plain) { [weak self] in self?.engine.dismissNewlyMounted() }
            var info: [NSView] = [hstack([title, kindPill(vol)], spacing: 8), hstack([sub, lastBackupPill(vol)], spacing: 8)]
            if let h = capHint(vol) { info.append(h) }
            let row = hstack([iconTile(volumeSymbol(vol)), vstack(info, spacing: 4),
                              flexibleSpacer(), never, ignore, backup], spacing: 12)
            card.addRow(row)
            promptBox.addArrangedSubview(card); pinWidth(card, to: promptBox)
        }
        promptBox.isHidden = promptBox.arrangedSubviews.isEmpty

        // 外接设备清单（手动选择备份）
        guard !engine.externalVolumes.isEmpty else { volumesBox.isHidden = true; return }
        volumesBox.isHidden = false
        var trailing: [NSView] = []
        // Only camera cards (not muted ones) go into "Back up all"; other drives are backed up one by one
        let cardCount = engine.offerableCards.count
        if cardCount > 1 {
            let all = CFButton(L("全部 \(cardCount) 张卡…", "Back up all \(cardCount) cards…"), style: .plain, size: .small) { [weak self] in
                self?.engine.backupAllExternal()
            }
            all.toolTip = L("把插着的相机储存卡放进同一个窗口：一起起名、分别选机位", "Put every camera card in one sheet: name the shoot once, pick each camera")
            trailing.append(all)
        }
        let header = sectionHeader(L("储存卡与外接设备", "Cards & drives"), detail: "\(engine.externalVolumes.count)", trailing: trailing)
        volumesBox.addArrangedSubview(header); pinWidth(header, to: volumesBox)
        volumesBox.setCustomSpacing(12, after: header)
        let card = CardBox(title: nil)
        for (i, vol) in engine.externalVolumes.enumerated() {
            if i > 0 { card.addDivider() }
            let name = makeLabel(vol.name); name.font = Typo.rowTitle
            name.lineBreakMode = .byTruncatingMiddle
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let size = makeLabel(Format.bytes(vol.used) + L(" / ", " of ") + Format.bytes(vol.total), color: .secondaryLabelColor)
            size.font = Typo.number(11.5)
            let btn = CFButton(L("备份…", "Back up…"), style: .secondary, size: .small) { [weak self] in
                self?.engine.backupVolume(vol)
            }
            let busy = engine.isVolumeBusy(vol)
            let ej = CFButton("", style: .icon, symbol: "eject") { [weak self] in self?.eject(vol) }
            ej.isEnabled = !busy
            ej.toolTip = busy ? L("还有任务在用这张卡，传完再推出", "A task still needs this card — eject after it finishes") : L("推出", "Eject")
            var titleRow: [NSView] = [name, kindPill(vol)]
            if engine.isNeverOffered(vol) {
                let muted = Pill(L("不提示", "Muted"), tint: .tertiaryLabelColor, symbol: "bell.slash")
                muted.toolTip = L("插入时不会提示备份（右键可恢复）", "Won't offer a backup when inserted (right-click to undo)")
                titleRow.append(muted)
            }
            var info: [NSView] = [hstack(titleRow, spacing: 6), size]
            if let h = capHint(vol) { info.append(h) }
            let col = vstack(info, spacing: 2)
            col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let r = hstack([iconTile(volumeSymbol(vol), tint: vol.isCameraCard ? Theme.accent : .secondaryLabelColor, size: 30), col,
                            flexibleSpacer(), lastBackupPill(vol), btn, ej], spacing: 12)
            r.menu = volumeMenu(vol)
            card.addRow(r)
        }
        volumesBox.addArrangedSubview(card); pinWidth(card, to: volumesBox)
    }

    private func syncDestFields() {
        fillLocationPopup(destPopup, engine: engine, selected: engine.defaultDestRemote, noneTitle: L("（未选择网盘）", "(no remote)"))
        destPopup.toolTip = engine.defaultDestRemote.map { engine.locationName(spec: $0) }
        let p = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        destFolder.setTitle(p.isEmpty ? L("根目录", "Root") : p)
    }

    // MARK: Actions

    private func handleDrop(_ urls: [URL]) {
        // Cards (or clips picked from a card) open the import sheet; everything else uploads as before
        let (cards, items) = engine.cardSources(for: urls.filter { $0.isFileURL })
        if !cards.isEmpty { CardImportPanel.open(engine: engine, cards: cards) }
        guard !items.isEmpty else { return }
        guard let remote = engine.defaultDestRemote, !remote.isEmpty else {
            let a = NSAlert()
            a.messageText = L("请先选择网盘", "Choose a remote first")
            a.informativeText = L("拖入的内容需要一个上传目的地。请到「我的网盘」添加或选择一个网盘。",
                                  "Dropped items need an upload destination. Add or select one under Remotes.")
            a.runModal()
            return
        }
        engine.addUploadJobs(sources: items, destRemote: remote, destPath: engine.defaultDestPath)
    }

    private func pickAndAdd() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("加入队列", "Add to queue")
        if panel.runModal() == .OK { handleDrop(panel.urls) }
    }

    private func openNewSheet() {
        let sheet = NewTransferSheetVC(engine: engine)
        presentAsSheet(sheet)
    }
    func presentNewSheet() { openNewSheet() }
}

// MARK: - 队列容器：支持拖拽排序

final class QueueStackView: NSStackView {
    static let jobType = NSPasteboard.PasteboardType("com.gigaferry.job")
    var onReorder: ((UUID, UUID?) -> Void)?
    private let indicator: NSView = {
        let v = NSView(); v.wantsLayer = true; v.isHidden = true
        return v
    }()
    private var dropBefore: UUID?? = nil

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([Self.jobType])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 只有「未结束」的卡片参与排序（已结束的显示在下面，拖到它们前面没有意义）
    private var rows: [JobRowView] { arrangedSubviews.compactMap { $0 as? JobRowView }.filter { !$0.isFinalRow } }
    /// 队列被折叠时，拖到最后一张可见卡片下面 = 插到第一个没显示出来的任务前面（而不是整个队列的最后）
    var tailBefore: UUID?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.string(forType: Self.jobType) != nil else { return [] }
        let p = convert(sender.draggingLocation, from: nil)
        // 找到鼠标所在位置之后的第一行 → 插入到它前面
        var before: UUID? = tailBefore
        var lineY: CGFloat = rows.last.map { isFlipped ? $0.frame.maxY + 5 : $0.frame.minY - 5 } ?? 0
        for r in rows {
            let mid = r.frame.midY
            let isAbove = isFlipped ? p.y < mid : p.y > mid
            if isAbove { before = r.jobID; lineY = isFlipped ? r.frame.minY - 5 : r.frame.maxY + 5; break }
        }
        dropBefore = .some(before)
        if indicator.superview == nil { addSubview(indicator) }
        indicator.layer?.backgroundColor = Theme.accent.cgColor
        indicator.layer?.cornerRadius = 1.5
        indicator.frame = CGRect(x: 0, y: lineY - 1.5, width: bounds.width, height: 3)
        indicator.isHidden = false
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { indicator.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { indicator.isHidden = true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        indicator.isHidden = true
        guard let s = sender.draggingPasteboard.string(forType: Self.jobType), let id = UUID(uuidString: s),
              let before = dropBefore else { return false }
        if before == id { return false }
        onReorder?(id, before)
        return true
    }
}

// MARK: - Job row

@MainActor
final class JobRowView: ThemedBox, NSDraggingSource {
    private let engine: QueueEngine
    let jobID: UUID
    private let job: TransferJob
    private var liveBar: GradientProgressBar?
    private var liveStat: NSTextField?
    private var liveFile: NSTextField?
    private var mouseDownPoint: NSPoint?

    private var livePct: NSTextField?
    private var posLabel: NSTextField?
    private var queuePosition: Int?

    private var startEstimate: Date?
    func setQueuePosition(_ pos: Int?) {
        guard pos != queuePosition, let pos else { return }
        queuePosition = pos
        posLabel?.stringValue = Self.posString(pos, start: startEstimate)
    }
    /// Forecast start time for a queued row (rounded to the minute so the label doesn't flicker).
    func setStartEstimate(_ d: Date?) {
        let rounded = d.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded() * 60) }
        guard rounded != startEstimate else { return }
        startEstimate = rounded
        posLabel?.stringValue = Self.posString(queuePosition ?? 1, start: rounded)
    }
    static func posString(_ pos: Int, start: Date? = nil) -> String {
        guard let start, start.timeIntervalSinceNow > 60 else {
            return L("排在第 \(pos) 个 · 拖动卡片可调整顺序", "#\(pos) in line · drag to reorder")
        }
        let t = Format.clockDay(start)
        return L("排在第 \(pos) 个 · 预计 \(t) 开始 · 拖动卡片可调整顺序", "#\(pos) in line · starts ≈ \(t) · drag to reorder")
    }

    func updateLiveStats(_ job: TransferJob) {
        liveBar?.progress = job.progress
        livePct?.stringValue = "\(Int(job.progress * 100))%"
        liveStat?.stringValue = Self.statString(job)
        liveFile?.stringValue = Self.fileString(job)
    }
    static func statString(_ job: TransferJob) -> String {
        var s = ["\(Format.bytes(job.bytes)) / \(Format.bytes(job.totalBytes))", Format.speed(job.speed), Format.eta(job.etaSeconds)]
        if job.totalTransfers > 0 { s.append(L("\(job.transfersDone)/\(job.totalTransfers) 个文件", "\(job.transfersDone)/\(job.totalTransfers) files")) }
        if job.errorsCount > 0 { s.append(L("\(job.errorsCount) 个错误（会自动重试）", "\(job.errorsCount) errors (auto-retrying)")) }
        return s.joined(separator: "  ·  ")
    }
    static func fileString(_ job: TransferJob) -> String {
        guard let first = job.transferringNames.first else { return "" }
        let rest = job.transferringNames.count - 1
        let more = rest > 0 ? L("  及另外 \(rest) 个", "  +\(rest) more") : ""
        return L("正在传 ", "Now ") + first + more
    }

    init(job: TransferJob, engine: QueueEngine, queuePosition: Int? = nil) {
        self.engine = engine
        self.jobID = job.id
        self.job = job
        self.queuePosition = queuePosition
        super.init(frame: .zero)
        fillColor = Theme.card
        glassCapable = true
        strokeColor = nil
        chamfer = 10
        boxRadius = Theme.Radius.card
        translatesAutoresizingMaskIntoConstraints = false

        let symbol = job.includeFiles != nil ? "square.stack.3d.up" : job.isSingleFile == true ? "film" : (job.volumeName != nil ? "sdcard" : job.direction.symbol)
        let icon = iconTile(symbol, tint: job.status == .running ? Theme.accent : .secondaryLabelColor)

        let src = makeLabel(job.sourceLabel)
        src.font = .systemFont(ofSize: 14, weight: .semibold)
        src.lineBreakMode = .byTruncatingMiddle; src.maximumNumberOfLines = 1
        src.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let dst = makeLabel("→ " + job.destFs, color: .secondaryLabelColor)
        dst.font = Typo.caption
        dst.lineBreakMode = .byTruncatingMiddle; dst.maximumNumberOfLines = 1
        dst.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var titleViews: [NSView] = [src]
        if !job.shootLine.isEmpty {
            let shot = makeLabel(job.shootLine, color: Theme.accent)
            shot.font = Typo.caption
            shot.lineBreakMode = .byTruncatingTail; shot.maximumNumberOfLines = 1
            shot.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleViews.append(shot)
        }
        titleViews.append(dst)
        let titleCol = vstack(titleViews, spacing: 3)
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let topRow = hstack([icon, titleCol, flexibleSpacer(), statusPill(job, engine)], spacing: 12, alignment: .centerY)
        var rows: [NSView] = [topRow]

        // 第二部分：进度 / 结果说明（左）+ 操作按钮（右）
        var info: NSView? = nil
        func caption(_ t: String, _ c: NSColor = .secondaryLabelColor, lines: Int = 1) -> NSTextField {
            let l = makeLabel(t, color: c, multiline: lines > 1)
            l.font = Typo.caption
            l.maximumNumberOfLines = lines
            l.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return l
        }
        switch job.status {
        case .running:
            let bar = GradientProgressBar()
            bar.barHeight = 6
            if job.hasSizeInfo {
                bar.progress = job.progress
                liveBar = bar
                rows.append(bar)
                let pct = makeLabel("\(Int(job.progress * 100))%", color: Theme.accent)
                pct.font = Typo.number(13, .semibold)
                livePct = pct
                let stat = makeLabel(Self.statString(job), color: .secondaryLabelColor)
                stat.font = Typo.number(12)
                stat.lineBreakMode = .byTruncatingTail; stat.maximumNumberOfLines = 1
                stat.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                liveStat = stat
                let file = caption(Self.fileString(job), .tertiaryLabelColor)
                file.lineBreakMode = .byTruncatingMiddle
                liveFile = file
                var lines: [NSView] = [hstack([pct, stat], spacing: 10), file]
                // Big files: how the last interruption went ("Resumed at 312.4 GB — nothing already uploaded was sent again")
                if job.bigFile == true, let n = job.resume?.notes.last { lines.append(caption("↻ " + n, Theme.accent)) }
                info = vstack(lines, spacing: 4)
            } else {
                rows.append(bar)
                DispatchQueue.main.async { bar.setIndeterminate(true) }
                info = caption(L("正在比对网盘里已有的文件…（已备份过的会自动跳过）", "Comparing with files already in the cloud… (already-backed-up files are skipped)"))
            }
        case .completed:
            var parts: [String] = []
            if job.transfersDone == 0 && job.doneBytes == 0 {
                parts = [L("没有需要传的新文件（网盘里已经都有了）", "Nothing new to transfer (already in the cloud)")]
            } else {
                parts.append(job.direction.doneVerb + " " + Format.bytes(job.doneBytes))
                if job.transfersDone > 0 { parts.append(L("\(job.transfersDone) 个文件", "\(job.transfersDone) files")) }
                if let secs = job.activeSeconds, secs >= 1 { parts.append(L("用时 ", "took ") + Format.duration(secs)) }
                if let avg = job.averageSpeed { parts.append(L("平均 ", "avg ") + Format.speed(avg)) }
            }
            var v: [NSView] = [caption(parts.joined(separator: "  ·  "))]
            if let r = job.resume, r.interruptions > 0 {
                v.append(caption(L("↻ 中断 \(r.interruptions) 次，每次都从断点继续：省下重传 \(Format.bytes(r.bytesSaved))，重传 \(Format.bytes(r.resent))",
                                   "↻ Interrupted \(r.interruptions)×, continued from where it stopped each time: \(Format.bytes(r.bytesSaved)) not sent again, \(Format.bytes(r.resent)) re-sent"), Theme.accent, lines: 2))
            }
            v += Self.verifyCaptions(job, engine)
            info = vstack(v, spacing: 4)
        case .failed:
            if let p = job.problemInfo { info = Self.problemView(job, engine, p) }
        case .waitingDailyCap:
            info = caption(L("已达每日上限，将于 ", "Daily cap hit; resumes ") + Format.relative(job.resumeAfter) + L(" 自动续传", ""), .systemOrange)
        case .waitingRetry where job.errorKind == .offline && job.bigFile == true:
            info = caption(job.error?.components(separatedBy: "\n").first ?? L("等网络恢复后从断点继续", "Continues from where it stopped when the network is back"), .systemOrange, lines: 2)
        case .waitingRetry where job.errorKind == .offline:
            if let p = job.problemInfo { info = Self.problemView(job, engine, p) }
        case .waitingRetry:
            let n = job.autoRetries ?? 1, maxN = QueueEngine.maxAutoRetries(job)
            var v: [NSView] = [caption(L("临时出错（多为网络波动），将于 ", "Temporary error (usually network); auto-retry ") + Format.relative(job.resumeAfter)
                                       + L(" 自动重试（第 \(n)/\(maxN) 次）。已传完的文件不会重传。", " (\(n)/\(maxN)). Finished files won't be re-sent."), .systemOrange, lines: 2)]
            if let err = job.error { v.append(caption(String(err.prefix(300)), .tertiaryLabelColor, lines: 2)) }
            info = vstack(v, spacing: 4)
        case .paused where job.bigFile == true:
            info = caption(job.error ?? (job.bytes > 0 ? L("已暂停 · 继续时从 \(Format.bytes(job.bytes)) 处接着传", "Paused · continues from \(Format.bytes(job.bytes)) when you resume")
                                                       : L("已暂停", "Paused")), job.error == nil ? .secondaryLabelColor : .systemOrange, lines: 2)
        case .paused:
            info = caption(L("已暂停 · 继续时已传完的文件会自动跳过", "Paused · finished files are skipped when you resume"))
        case .queued:
            let l = caption(Self.posString(queuePosition ?? 1))
            posLabel = l
            if let p = job.problemInfo { info = Self.problemView(job, engine, p) }
            else { info = hstack([l, Self.presetTagPill(job, engine)], spacing: 8, alignment: .centerY) }
        case .waitingForCard:
            info = Self.waitingForCardView(job)
        case .canceled:
            info = caption(L("已取消", "Canceled"))
        }
        let infoView = info ?? NSView()
        infoView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        infoView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let ctl = hstack(controls(job, engine), spacing: 2)
        let bottomRow = hstack([infoView, flexibleSpacer(), ctl], spacing: 12, alignment: .centerY)
        rows.append(bottomRow)

        let col = vstack(rows, spacing: 12)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
        ])
        for r in col.arrangedSubviews {
            r.leadingAnchor.constraint(equalTo: col.leadingAnchor).isActive = true
            r.trailingAnchor.constraint(equalTo: col.trailingAnchor).isActive = true
        }
        toolTip = canDrag ? L("拖动可调整顺序；右键查看更多操作", "Drag to reorder; right-click for more") : L("右键查看更多操作", "Right-click for more")
    }
    required init?(coder: NSCoder) { fatalError() }

    private var canDrag: Bool { !job.status.isFinal && job.status != .running }
    var isFinalRow: Bool { job.status.isFinal }

    private func statusPill(_ job: TransferJob, _ engine: QueueEngine) -> NSView {
        switch job.status {
        case .running: return Pill(job.status.label, tint: Theme.accent, symbol: "arrow.up")
        case .completed:
            return Self.completedPill(job, engine)   // v1.4 merge: jobs' pill, with ingest's partial-backup state inside
        case .waitingForCard: return Self.waitingForCardPill(job)
        case .failed: return Pill(job.status.label, tint: .systemRed, symbol: "exclamationmark")
        case .waitingRetry where job.errorKind == .offline:
            return Pill(L("等待网络", "Offline"), tint: .systemOrange, symbol: "wifi.slash")
        case .waitingDailyCap, .waitingRetry: return Pill(job.status.label, tint: .systemOrange, symbol: "clock")
        case .paused: return Pill(job.status.label, tint: .secondaryLabelColor, symbol: "pause.fill")
        case .queued, .canceled: return Pill(job.status.label, tint: .secondaryLabelColor)
        }
    }

    private func controls(_ job: TransferJob, _ engine: QueueEngine) -> [NSView] {
        func btn(_ symbol: String, _ tip: String, _ action: @escaping () -> Void) -> NSButton {
            let b = CFButton("", style: .icon, symbol: symbol, action: action)
            b.toolTip = tip
            return b
        }
        let id = job.id
        var v: [NSView] = []
        switch job.status {
        case .queued:
            v = [btn("pause.fill", L("暂停这个任务", "Pause this task")) { engine.pause(id) },
                 btn("arrow.up.to.line", L("移到最前（下一个传）", "Move to top (next up)")) { engine.moveToTop(id) },
                 btn("xmark", L("取消", "Cancel")) { engine.cancel(id) }]
        case .running:
            v = [btn("pause.fill", job.bigFile == true ? L("暂停（继续时从断点接着传）", "Pause (continues from here when you resume)")
                                                       : L("暂停（正在传的那个大文件下次从头传）", "Pause (the file in flight restarts next time)")) { engine.pause(id) },
                 btn("stop.fill", L("停止并取消", "Stop & cancel")) { engine.cancel(id) }]
        case .paused:
            v = [btn("play.fill", L("继续", "Resume")) { engine.resume(id) },
                 btn("trash", L("移除", "Remove")) { engine.remove(id) }]
        case .failed:
            // When the problem's one fix button is itself a retry (Retry / Retry these), don't add a second one
            let fix = job.problemInfo?.action
            if fix != .retry && fix != .retryFailedFiles { v.append(btn("arrow.clockwise", L("重试", "Retry")) { engine.retry(id) }) }
            v.append(btn("trash", L("移除", "Remove")) { engine.remove(id) })
        case .waitingDailyCap:
            v = [btn("bolt.fill", L("立即续传", "Resume now")) { engine.resumeDailyCapNow(id) },
                 btn("trash", L("移除", "Remove")) { engine.remove(id) }]
        case .waitingRetry:
            v = [btn("arrow.clockwise", L("立即重试", "Retry now")) { engine.retry(id) },
                 btn("pause.fill", L("暂停", "Pause")) { engine.pause(id) }]
        case .waitingForCard:
            v = [btn("pause.fill", L("暂停", "Pause")) { engine.pause(id) },
                 btn("xmark", L("取消", "Cancel")) { engine.cancel(id) }]
        case .completed:
            if engine.verifyingJobs.contains(id) || job.verifyPending == true {
                v.append(btn("xmark.circle", L("取消校验", "Cancel check")) { engine.cancelVerify(id) })
            } else if !job.latestCheckPassed {
                v.append(btn("checkmark.shield", L("校验（完整哈希比对，确认无缺漏后可格式化卡）", "Verify (full hash compare — confirm before formatting)")) { engine.verify(id, full: true) })
            }
            if job.destIsLocal {
                v.append(btn("folder", L("在访达中显示", "Show in Finder")) { JobRowView.reveal(job.destFs) })
            } else if engine.isDriveFs(job.destFs) {
                v.append(btn("safari", L("在 Google Drive 网页中打开", "Open in Google Drive")) { engine.openInDriveWeb(fs: job.destFs) })
            }
            v.append(btn("trash", L("从队列移除（历史记录里仍保留）", "Remove from queue (kept in History)")) { engine.remove(id) })
        case .canceled:
            v = [btn("arrow.clockwise", L("重新加入队列", "Re-queue")) { engine.retry(id) },
                 btn("trash", L("移除", "Remove")) { engine.remove(id) }]
        }
        let more = btn("ellipsis.circle", L("更多操作", "More")) { }
        more.onAction { [weak self, weak more] in
            guard let self, let more else { return }
            let m = self.buildMenu()
            m.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 4), in: more)
        }
        v.append(more)
        return v
    }

    // MARK: 右键菜单

    override func menu(for event: NSEvent) -> NSMenu? { buildMenu() }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        let id = job.id, e = engine, j = job
        func add(_ title: String, _ symbol: String? = nil, _ action: @escaping () -> Void) {
            let it = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
            let a = MenuAction(action); it.target = a; it.representedObject = a
            if let symbol { it.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            m.addItem(it)
        }
        let pending = !j.status.isFinal && j.status != .running
        switch j.status {
        case .running, .queued, .waitingRetry, .waitingDailyCap, .waitingForCard: add(L("暂停", "Pause"), "pause") { e.pause(id) }
        case .paused: add(L("继续", "Resume"), "play") { e.resume(id) }
        case .completed, .failed, .canceled: break
        }
        if pending {
            add(L("移到最前", "Move to top"), "arrow.up.to.line") { e.moveToTop(id) }
            add(L("上移", "Move up"), "arrow.up") { e.move(id, by: -1) }
            add(L("下移", "Move down"), "arrow.down") { e.move(id, by: 1) }
            add(L("移到最后", "Move to bottom"), "arrow.down.to.line") { e.moveToBottom(id) }
            m.addItem(JobRowView.presetMenuItem(j, e))
        }
        if let n = j.failedFiles?.count, n > 0, j.status == .failed {
            add(L("只重试出错的 \(n) 个文件", "Retry just the \(n) failed file(s)"), "arrow.clockwise.circle") { e.retryFailedFiles(id) }
        }
        if j.status == .failed || j.status == .waitingRetry || j.status == .canceled {
            add(L("立即重试", "Retry now"), "arrow.clockwise") { e.retry(id) }
        }
        if j.status == .completed {
            m.addItem(.separator())
            if e.verifyingJobs.contains(id) || j.verifyPending == true { add(L("取消校验", "Cancel check"), "xmark.circle") { e.cancelVerify(id) } }
            if e.verifyWouldQueue(id, full: false) { add(L("快速核对（文件清单 + 大小）", "Quick check (file list + sizes)"), "checklist") { e.verify(id, full: false) } }
            if e.verifyWouldQueue(id, full: true) { add(L("完整校验（逐个哈希，较慢）", "Full verify (hash every file, slower)"), "checkmark.shield") { e.verify(id, full: true) } }
            add(L("再传一次（只补传新文件）", "Run again (only new files)"), "arrow.triangle.2.circlepath") { e.rerun(j) }
        }
        m.addItem(.separator())
        if e.isDriveFs(j.destFs) {
            add(L("在 Google Drive 网页中打开目的地", "Open destination in Google Drive"), "safari") { e.openInDriveWeb(fs: j.destFs) }
        }
        if e.isDriveFs(j.sourceFs) {
            add(L("在 Google Drive 网页中打开来源", "Open source in Google Drive"), "safari") { e.openInDriveWeb(fs: j.sourceFs) }
        }
        if j.sourceIsLocal { add(L("在访达中显示来源", "Show source in Finder"), "folder") { JobRowView.reveal(j.sourceFs) } }
        if j.destIsLocal { add(L("在访达中显示目的地", "Show destination in Finder"), "folder") { JobRowView.reveal(j.destFs) } }
        add(L("拷贝目的地路径", "Copy destination path"), "doc.on.doc") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(j.destFs, forType: .string)
        }
        m.addItem(.separator())
        if j.status == .running || pending { add(L("取消任务", "Cancel task"), "xmark") { e.cancel(id) } }
        add(L("从队列移除", "Remove from queue"), "trash") { e.remove(id) }
        return m
    }

    static func reveal(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()]) }
    }

    // MARK: 拖拽排序（源）

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = canDrag ? convert(event.locationInWindow, from: nil) : nil
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard hypot(p.x - start.x, p.y - start.y) > 6 else { return }
        mouseDownPoint = nil
        let item = NSPasteboardItem()
        item.setString(jobID.uuidString, forType: QueueStackView.jobType)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep); image.addRepresentation(rep)
        }
        dragItem.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }
    override func mouseUp(with event: NSEvent) { mouseDownPoint = nil }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { alphaValue = 0.45 }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { alphaValue = 1 }
}

/// 菜单项闭包桥接
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}
