import AppKit
import Combine

@MainActor
final class SettingsVC: NSViewController, Refreshable {
    let engine: QueueEngine
    private var content: NSStackView!
    // v1.4: "3 waiting tasks use the previous settings · Apply to them"
    private let staleBar = NSStackView()
    private let staleLabel = makeLabel("", color: .secondaryLabelColor)
    private let bwError = makeLabel("", color: .systemRed, multiline: true)
    private var staleSub: AnyCancellable?
    private var ramBar: GradientProgressBar!
    private var ramLabel = makeLabel("", size: 12, weight: .medium, mono: true)
    private var ramNote = makeLabel("", size: 11, color: .secondaryLabelColor, multiline: true)
    private var previewLabel = makeLabel("", size: 11, color: .labelColor, multiline: true)

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let (scroll, stack) = makeVScroll()
        content = stack
        view = scroll
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        staleLabel.font = Typo.caption
        bwError.font = Typo.caption
        let apply = CFButton(L("全部改用当前设置", "Apply current settings"), style: .secondary, size: .small) { [weak self] in self?.engine.applyCurrentSettingsToPending() }
        staleBar.setViews([symbolView("slider.horizontal.3", color: .systemOrange, size: 11)!, staleLabel, apply], in: .leading)
        staleBar.spacing = 8; staleBar.alignment = .centerY
        rebuild()
        staleSub = engine.uiChange.sink { [weak self] in self?.updateStaleBar() }
    }
    private func updateStaleBar() {
        let n = engine.pendingJobsWithOlderSettings.count
        staleBar.isHidden = n == 0
        if n > 0 { staleLabel.stringValue = L("\(n) 个等待中的任务用的是之前的设置", "\(n) waiting task(s) use the previous settings") }
    }
    func refreshOnShow() { rebuild() }

    private func s() -> TransferSettings { engine.settings }
    private func edit(_ change: @escaping (inout TransferSettings) -> Void) {
        var st = engine.settings; change(&st); engine.settings = st
        engine.scheduleSave(); updateRAM(); updatePreview()
    }

    // Simple / Geek: the advanced cards live in one stack that's hidden in Simple mode (values keep working)
    private let advancedStack = NSStackView()
    private var geekHint: NSView?
    private var levelSeg: NSSegmentedControl?
    private let levelCaption = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private var modeGeneration = 0
    /// Self-test hooks
    var advancedVisible: Bool { !advancedStack.isHidden }
    var geekHintVisible: Bool { !(geekHint?.isHidden ?? true) }
    var languagePopUp: LanguagePopUp?
    func selectMode(_ m: SettingsMode, animated: Bool) {
        SettingsMode.set(m)
        levelSeg?.selectedSegment = m == .geek ? 1 : 0
        applyMode(m, animated: animated)
    }

    private func rebuild() {
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        advancedStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        add(pageHeader(L("上传设置", "Settings"),
                       subtitleText: L("改动自动保存。新任务直接使用；已在排队的任务保留原来的设置。",
                                       "Saved automatically. New tasks use these; waiting tasks keep theirs.")))
        add(staleBar)
        updateStaleBar()
        content.setCustomSpacing(24, after: content.arrangedSubviews.last!)
        add(levelCard())
        add(appearanceCard())
        add(headerCard())
        add(connectionCard())
        if NASLink.shared.isOffered { add(NASSettingsCard(engine: engine)) }
        add(behaviorCard())
        add(uploadNamingCard())
        add(cardBackupsCard())
        let hint = geekHintRow()
        geekHint = hint
        add(hint)

        // Geek only: every rclone tuning option
        advancedStack.orientation = .vertical
        advancedStack.alignment = .leading
        advancedStack.spacing = 16
        advancedStack.translatesAutoresizingMaskIntoConstraints = false
        for v in [sectionHeader(L("高级参数", "Advanced"), detail: L("一般不用改，选好预设即可", "Usually fine as set by the preset")),
                  ramCard(), concurrencyCard(), driveCard(), bandwidthCard(), reliabilityCard(), integrityCard(),
                  filterCard(), memoryCard(), previewCard()] {
            advancedStack.addArrangedSubview(v); pinWidth(v, to: advancedStack)
        }
        advancedStack.setCustomSpacing(12, after: advancedStack.arrangedSubviews[0])
        content.setCustomSpacing(28, after: hint)
        add(advancedStack)
        applyMode(SettingsMode.current(for: engine), animated: false)
        updateRAM(); updatePreview()
    }
    private func add(_ v: NSView) { content.addArrangedSubview(v); pinWidth(v, to: content) }

    /// Top of the page: interface language + Simple / Geek
    private func levelCard() -> NSView {
        let card = CardBox(title: nil)
        let globe = symbolView("globe", color: Theme.accent, size: 17)!
        globe.setAccessibilityElement(false)
        let pop = LanguagePopUp(controlSize: .large, fontSize: 14)
        pop.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        languagePopUp = pop
        let langTitle = makeLabel(L("界面语言", "Language")); langTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        let langText = vstack([langTitle, captionLabel(L("立即生效，不用重启。", "Takes effect immediately, no restart needed."), maxWidth: 420)], spacing: 3)
        langText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        langText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        add(to: card, hstack([globe, langText, flexibleSpacer(), pop], spacing: 12, alignment: .centerY))
        card.addDivider()

        let mode = SettingsMode.current(for: engine)
        let seg = NSSegmentedControl(labels: [L("简单", "Simple"), L("极客", "Geek")], trackingMode: .selectOne, target: nil, action: nil)
        seg.controlSize = .large
        seg.font = .systemFont(ofSize: 13, weight: .medium)
        seg.selectedSegment = mode == .geek ? 1 : 0
        seg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        seg.setContentHuggingPriority(.required, for: .horizontal)
        seg.setContentCompressionResistancePriority(.required, for: .horizontal)
        seg.setAccessibilityLabel(L("设置模式", "Settings level"))
        seg.onAction { [weak self] in self?.selectMode(seg.selectedSegment == 1 ? .geek : .simple, animated: true) }
        levelSeg = seg
        let icon = symbolView("slider.horizontal.3", color: Theme.accent, size: 16)!
        icon.setAccessibilityElement(false)
        let levelTitle = makeLabel(L("设置模式", "Settings level")); levelTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        levelCaption.font = Typo.caption
        levelCaption.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        let levelText = vstack([levelTitle, levelCaption], spacing: 3)
        levelText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        levelText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Same icon column width so both titles line up
        for v in [globe, icon] { v.widthAnchor.constraint(equalToConstant: 22).isActive = true }
        add(to: card, hstack([icon, levelText, flexibleSpacer(), seg], spacing: 12, alignment: .centerY))
        return card
    }

    /// Simple mode only: where the rest went, one click away
    private func geekHintRow() -> NSView {
        let text = captionLabel(L("并发数、分片大小、重试、过滤和等效 rclone 命令等调优参数在「极客」模式里。",
                                  "Parallel files, chunk size, retries, filters and the equivalent rclone command are in Geek mode."),
                                maxWidth: 520, color: .tertiaryLabelColor)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let btn = CFButton(L("显示全部参数", "Show all settings"), style: .plain, size: .small) { [weak self] in
            self?.selectMode(.geek, animated: true)
        }
        return hstack([text, flexibleSpacer(), btn], spacing: 12, alignment: .centerY)
    }

    private func applyMode(_ m: SettingsMode, animated: Bool) {
        let geek = m == .geek
        levelCaption.stringValue = geek
            ? L("显示全部 rclone 调优参数：并发、分片、带宽、重试、校验、过滤……", "Every rclone tuning option: parallelism, chunks, bandwidth, retries, checks, filters…")
            : L("只显示大多数人需要的选项，调优交给上面的预设。", "Just the choices most people need. Presets take care of the tuning.")
        modeGeneration += 1
        let gen = modeGeneration
        guard let hint = geekHint else { return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animated, !reduce, view.window != nil else {
            advancedStack.isHidden = !geek; advancedStack.alphaValue = 1
            hint.isHidden = geek; hint.alphaValue = 1
            return
        }
        let doc = (view as? NSScrollView)?.documentView ?? view
        if geek {
            advancedStack.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                hint.isHidden = true
                advancedStack.isHidden = false
                advancedStack.animator().alphaValue = 1
                doc.layoutSubtreeIfNeeded()
            }
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                advancedStack.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.modeGeneration == gen else { return }
                    hint.alphaValue = 0
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.24
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        ctx.allowsImplicitAnimation = true
                        self.advancedStack.isHidden = true
                        hint.isHidden = false
                        hint.animator().alphaValue = 1
                        doc.layoutSubtreeIfNeeded()
                    }
                    self.advancedStack.alphaValue = 1
                }
            })
        }
    }

    private func appearanceCard() -> NSView {
        let card = CardBox(title: L("外观", "Appearance"))
        var swatches: [ThemeSwatch] = []
        for t in AppTheme.allCases {
            let sw = ThemeSwatch(t)
            sw.selected = AppTheme.current == t
            sw.onPick = { picked in
                AppTheme.current = picked
                for x in swatches { x.selected = x.theme == picked }
            }
            swatches.append(sw)
        }
        card.addRow(hstack(swatches + [flexibleSpacer()], spacing: 14, alignment: .top))
        card.addRow(captionLabel(L("「深色玻璃」会让窗口半透明、透出桌面的模糊色彩，同时压暗背景保证文字清楚。侧边栏左下角的按钮也能随时切换。",
                                   "“Dark glass” makes the window translucent, showing a blurred hint of your desktop, darkened so text stays crisp. You can also switch from the button at the bottom of the sidebar."),
                                 maxWidth: 640))
        let tipsToggle = rowToggle(L("在传输页显示小技巧", "Show tips on the Transfers page"),
                                   L("一句话的使用技巧，可以点「下一条」翻看，或点 × 关掉。", "One-line tips; click Next to browse or × to hide."),
                                   get: { !Prefs.bool(forKey: "cf.tipsHidden") },
                                   set: { Prefs.set(!$0, forKey: "cf.tipsHidden"); NotificationCenter.default.post(name: .cfThemeChanged, object: nil) })
        card.addDivider()
        card.addRow(tipsToggle)
        return card
    }

    private func headerCard() -> NSView {
        let card = CardBox(title: nil)
        let pop = NSPopUpButton()
        pop.addItems(withTitles: Preset.all.map { $0.name })
        if let idx = Preset.all.firstIndex(where: { $0.id == engine.selectedPresetID }) { pop.selectItem(at: idx) }
        pop.widthAnchor.constraint(equalToConstant: 240).isActive = true
        pop.onAction { [weak self] in
            guard let self else { return }
            let p = Preset.all[pop.indexOfSelectedItem]; engine.applyPreset(p); rebuild()
        }
        add(to: card, captionedRow(title: L("参数预设", "Preset"),
                                   caption: L("按用途一键配好所有参数：照片卡（海量小文件）、单个大视频、通宵挂机多张卡……选好后下面的参数会跟着变。",
                                              "One click sets everything for the job: photo cards (many small files), one huge video, overnight multi-card… The options below follow it."),
                                   control: pop))
        if let remote = engine.defaultDestRemote, !remote.isEmpty {
            card.addDivider()
            let path = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            let place = makeLabel(engine.locationName(spec: remote) + ":" + (path.isEmpty ? "/" : path), size: 12, mono: true)
            place.lineBreakMode = .byTruncatingMiddle
            place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let title = makeLabel(L("备份到", "Backups go to")); title.font = Typo.rowTitle
            let caption = captionLabel(L("新的备份（插卡、拖进来的文件）默认传到这里；储存卡再按「储存卡备份」里的文件夹结构分开。",
                                         "New backups (cards and anything you drop in) go here; cards then follow the folder layout under Card backups."),
                                       maxWidth: 520)
            let textCol = vstack([title, place, caption], spacing: 3)
            textCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
            textCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let change = CFButton(L("更改…", "Change…"), style: .secondary, size: .small) { [weak self] in self?.chooseDestination() }
            change.setContentHuggingPriority(.required, for: .horizontal)
            change.setContentCompressionResistancePriority(.required, for: .horizontal)
            add(to: card, hstack([textCol, flexibleSpacer(), change], spacing: 20, alignment: .centerY))
        }
        return card
    }

    /// Pick the default backup folder on the current destination (the card import sheet's folder picker)
    private func chooseDestination() {
        guard let remote = engine.defaultDestRemote, !remote.isEmpty else { return }
        let current = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        DriveFolderPicker.present(from: self, engine: engine, remote: remote, initialPath: current) { [weak self] picked in
            guard let self, let picked else { return }
            let p = picked.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            guard p != current else { return }
            self.engine.defaultDestPath = p
            DriveFolderPicker.remember(p, remote: remote)
            self.engine.scheduleSave()
            self.engine.addLog(.info, L("以后的备份会传到：", "New backups will go to: ") + self.engine.locationName(spec: remote) + ":" + (p.isEmpty ? "/" : p))
            self.rebuild()
        }
    }

    private func connectionCard() -> NSView {
        let card = CardBox(title: L("Google Drive 连接", "Google Drive connection"))
        let drives = engine.remotes.filter { $0.isDrive }
        let status = captionLabel("", maxWidth: 640)
        status.isHidden = true

        if drives.isEmpty {
            add(to: card, captionedRow(title: L("还没有连接 Google Drive", "Google Drive isn't connected"),
                                       caption: L("在浏览器里登录一次就行，不需要终端。", "Sign in once in your browser — no Terminal needed."),
                                       control: CFButton(L("连接…", "Connect…"), style: .primary, size: .small) { [weak self] in
                                           (self?.view.window?.contentViewController as? RootSplitVC)?.connectDrive() }))
            return card
        }
        for (i, r) in drives.enumerated() {
            if i > 0 { card.addDivider() }
            let own = r.usesOwnClient
            let pill = Pill(own ? SharedKeyCopy.ownPill : SharedKeyCopy.pill,
                            tint: own ? .systemGreen : .systemOrange, symbol: own ? "checkmark" : "exclamationmark.triangle.fill")
            let switchBtn = CFButton(own ? L("重新授权…", "Re-authorize…") : L("用我自己的通道…", "Use my own key…"),
                                     style: own ? .secondary : .primary, size: .small) { [weak self] in
                (self?.view.window?.contentViewController as? RootSplitVC)?.openClientSetup(r.name)
            }
            let test = CFButton(L("测试", "Test"), style: .secondary, size: .small) { [weak self] in
                guard let self else { return }
                status.isHidden = false
                status.stringValue = L("测试「\(r.name)」中…", "Testing “\(r.name)”…"); status.textColor = .secondaryLabelColor
                Task {
                    let (ok, msg) = await self.engine.testRemote(r.name)
                    status.stringValue = (ok ? "✓ " : "✕ ") + r.name + " · " + msg
                    status.textColor = ok ? .systemGreen : .systemRed
                }
            }
            let caption = own ? L("用你自己 Google 账号名下的通道上传：只有你在用，不和别的软件一起被限速。",
                                  "Uploads use a key under your own Google account: only you use it, so it isn't throttled along with other apps.")
                              : SharedKeyCopy.note + L(" 换成自己的约 5 分钟，文件和文件夹都不变。", " Switching takes about 5 minutes; files and folders stay as they are.")
            let title = makeLabel(r.name); title.font = Typo.rowTitle
            var head: [NSView] = [title, pill]
            if let email = engine.accountEmail(for: r.name) {   // which Google account this connection uses
                head.append(makeLabel(email, size: 12, color: .secondaryLabelColor))
            }
            let textCol = vstack([hstack(head, spacing: 8), captionLabel(caption, maxWidth: 500)], spacing: 4)
            textCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
            textCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            add(to: card, hstack([textCol, flexibleSpacer(), test, switchBtn], spacing: 8, alignment: .centerY))
        }
        add(to: card, status)
        return card
    }

    private func behaviorCard() -> NSView {
        let card = CardBox(title: L("自动化与行为", "Automation & behavior"), systemImage: "gearshape.2")
        add(to: card, rowToggle(L("自动识别外接设备并提示备份", "Auto-detect external drives and offer backup"),
            L("插入储存卡/SSD 时自动检测并在「传输队列」里提示一键备份。关闭后仍可在列表里手动备份。",
              "When a card/SSD is plugged in, detect it and offer one-click backup on the Transfers screen. When off, you can still back up manually from the list."),
            get: { self.engine.autoDetectVolumes }, set: { self.engine.autoDetectVolumes = $0 }))
        card.addDivider()
        add(to: card, rowToggle(L("上传完成后自动核对", "Auto-check after each upload"),
            L("传完立即核对一遍网盘里的文件清单和大小（几秒到几分钟，不重新读卡）。rclone 上传时已对每个文件做过 MD5 校验，再加上这一步确认没有漏传，就会显示「已校验·可放心格式化」。想要最严格的逐个哈希比对，可在任务卡片上点盾牌图标做「完整校验」。",
              "Right after an upload, check the cloud file list and sizes (seconds to minutes, no re-reading the card). rclone already MD5-checks every file while uploading; this confirms nothing is missing, then shows “Verified · safe to format”. For the strictest per-file hash check, click the shield icon on a task for a full verify."),
            get: { self.engine.autoVerify }, set: { self.engine.autoVerify = $0 }))
        card.addDivider()
        add(to: card, rowToggle(L("出错后自动重试", "Auto-retry after errors"),
            L("遇到临时问题时，在 2 分钟、10 分钟、30 分钟后各重试一次，之后每 30 分钟一次（次数见「可靠性 → 自动重试次数」）。断网时会等网络恢复后立刻继续。已传完的文件不会重传。（每日上限、网盘满、授权失效、卡被拔出这类问题不会盲目重试）",
              "On temporary problems, retry after 2, 10 and 30 minutes, then every 30 minutes (how many times: Reliability → Automatic retries). When offline, it continues as soon as the connection is back. Finished files aren't re-sent. (Daily cap, full storage, sign-in problems and unplugged cards are not blindly retried.)"),
            get: { self.engine.autoRetryEnabled }, set: { self.engine.autoRetryEnabled = $0 }))
        card.addDivider()
        add(to: card, rowToggle(L("传输期间阻止 Mac 睡眠", "Keep Mac awake during transfers"),
            L("传输、等待自动重试、传完后核对期间都阻止系统空闲睡眠，整夜挂机不会被中断；屏幕可以照常熄灭。等每日上限的 24 小时里不阻止睡眠，Mac 醒来后队列会自动接着传。（笔记本合盖仍会睡眠，需要开盖或接电源+外接显示器）",
              "Prevent idle system sleep while transferring, while waiting to retry and while checking finished uploads, so overnight runs aren't interrupted; the display can still turn off. During a 24-hour daily-cap wait the Mac may sleep; the queue picks up when it wakes. (On a laptop, closing the lid still sleeps — keep it open, or use power + an external display.)"),
            get: { self.engine.keepAwakeEnabled }, set: { self.engine.keepAwakeEnabled = $0 }))
        card.addDivider()
        add(to: card, rowToggle(L("完成 / 失败发送系统通知", "Show system notifications on finish/failure"),
            L("整个队列传完时发一条汇总通知（传了多少、哪些卡可以格式化、哪些需要处理）；授权失效、网盘满、达到每日上限时也会提醒。点通知会回到 Gigaferry。",
              "One summary notification when the whole queue finishes (how much moved, which cards are safe to format, what needs attention), plus alerts for expired sign-in, full storage and the daily cap. Clicking it brings Gigaferry forward."),
            get: { self.engine.notificationsEnabled }, set: { self.engine.notificationsEnabled = $0 }))
        card.addDivider()
        let loginStatus = makeLabel("", size: 11, color: .systemRed, multiline: true)
        add(to: card, rowToggle(L("开机自动启动", "Launch at login"),
            L("Mac 重启后自动打开 Gigaferry（在菜单栏待命），没传完的队列会自动续传。",
              "Open Gigaferry automatically after the Mac restarts (waits in the menu bar); unfinished transfers resume automatically."),
            get: { self.engine.launchAtLogin },
            set: { on in
                if let err = self.engine.setLaunchAtLogin(on) {
                    loginStatus.stringValue = L("设置失败：", "Couldn't change: ") + err
                        + L("（请确认 Gigaferry 在「应用程序」文件夹里）", " (make sure Gigaferry is in the Applications folder)")
                } else { loginStatus.stringValue = "" }
            }))
        add(to: card, loginStatus)
        card.addDivider()
        add(to: card, rowToggle(L("每周自动检查更新", "Check for updates automatically (once a week)"),
            L("最多每周向 GitHub 发一次匿名请求，只有出了新版本才会提示；Gigaferry 不会自己下载或安装任何东西。也可以随时在菜单里点「检查更新…」。",
              "At most one anonymous request to GitHub a week; you only hear about it when a newer version exists. Gigaferry never downloads or installs anything by itself. You can also use Check for Updates… in the menu any time."),
            get: { UpdateChecker.automaticChecks }, set: { UpdateChecker.automaticChecks = $0 }))
        return card
    }

    private func ramCard() -> NSView {
        let card = CardBox(title: L("预估内存占用", "Estimated memory use"), systemImage: "memorychip")
        ramBar = GradientProgressBar()
        ramBar.barHeight = 6
        ramBar.translatesAutoresizingMaskIntoConstraints = false
        ramBar.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let row = hstack([ramBar, ramLabel, flexibleSpacer()])
        card.addRow(row); pinWidth(row, to: card.stack)
        card.addRow(ramNote); pinWidth(ramNote, to: card.stack)
        return card
    }

    private func concurrencyCard() -> NSView {
        let card = CardBox(title: L("并发（提速的核心）", "Parallelism (the key to speed)"), systemImage: "square.stack.3d.up")
        add(to: card, rowStepper(L("并发文件数 --transfers", "Parallel files --transfers"),
            L("同时上传的文件数量。小文件多时调大能明显提速；Google Drive 一般 8–12 最稳，超过 12 建议换成你自己的 Google 通道，否则易触发 403 限速反而更慢。",
              "How many files upload at once. Higher helps with many small files; 8–12 is safest for Google Drive. Above 12, use your own Google key or you'll hit 403 rate limits and go slower."),
            min: 1, max: 32, get: { self.s().transfers }, set: { v in self.edit { $0.transfers = v } }))
        card.addDivider()
        add(to: card, rowStepper(L("并发校验数 --checkers", "Parallel checkers --checkers"),
            L("同时比对本地与网盘已有文件的数量，加快跳过已备份的文件。通常略高于并发文件数。",
              "How many files are compared against the cloud at once, to skip already-backed-up files. Usually a bit above transfers."),
            min: 1, max: 64, get: { self.s().checkers }, set: { v in self.edit { $0.checkers = v } }))
        card.addDivider()
        add(to: card, rowTextField(L("上传顺序 --order-by", "Upload order --order-by"),
            L("控制先传哪些文件，如 size,mixed（大小混合）。留空为默认顺序。",
              "Controls which files go first, e.g. size,mixed. Leave blank for default order."),
            placeholder: "size,mixed", width: 160, get: { self.s().orderBy }, set: { v in self.edit { $0.orderBy = v } }))
        return card
    }

    private func driveCard() -> NSView {
        let card = CardBox(title: L("Google Drive 专项", "Google Drive specifics"), systemImage: "externaldrive.badge.icloud")
        let chunkOpts = TransferSettings.chunkSizeOptions
        add(to: card, rowPopup(L("上传分片 --drive-chunk-size", "Upload chunk --drive-chunk-size"),
            L("每个分片大小（必须是 2 的幂）。越大吞吐略高但越吃内存。RAW/照片 64Mi 足够；单个大视频用 128–256Mi。",
              "Chunk size per upload (must be a power of 2). Larger = a bit more throughput but more RAM. 64Mi is fine for photos; use 128–256Mi for a single big video."),
            items: chunkOpts.map { "\($0)Mi" }, width: 110,
            get: { chunkOpts.firstIndex(of: self.s().driveChunkSizeMiB) ?? 3 },
            set: { i in self.edit { $0.driveChunkSizeMiB = chunkOpts[i] } }))
        card.addDivider()
        let cutOpts = TransferSettings.uploadCutoffOptions
        add(to: card, rowPopup(L("单请求阈值 --drive-upload-cutoff", "Single-request cutoff --drive-upload-cutoff"),
            L("小于此大小的文件一次性上传（更少 API 往返、更快）；大于则分片。常见 RAW 用 64Mi 合适。",
              "Files below this upload in one request (fewer API round-trips); larger ones are chunked. 64Mi suits typical RAW files."),
            items: cutOpts.map { "\($0)Mi" }, width: 110,
            get: { cutOpts.firstIndex(of: self.s().driveUploadCutoffMiB) ?? 0 },
            set: { i in self.edit { $0.driveUploadCutoffMiB = cutOpts[i] } }))
        card.addDivider()
        add(to: card, rowStepper(L("请求最小间隔 --drive-pacer-min-sleep", "Min request interval --drive-pacer-min-sleep"),
            L("两次 API 请求之间最少等待（毫秒）。默认 10。太小易触发限速；遇到很多 403 可调大到 100。",
              "Minimum wait between API requests (ms). Default 10. Too low invites rate limits; raise toward 100 if you see many 403s."),
            min: 1, max: 1000, suffix: "ms", get: { self.s().pacerMinSleepMs }, set: { v in self.edit { $0.pacerMinSleepMs = v } }))
        card.addDivider()
        add(to: card, rowToggle(L("每日上限保护 --drive-stop-on-upload-limit", "Daily-cap guard --drive-stop-on-upload-limit"),
            L("达到 Google 每账号每天约 750GB 的上传上限时安全停止，队列会等次日自动续传。强烈建议开启。",
              "Stops safely when Google's ~750GB/account/day upload limit is hit; the queue resumes next day. Strongly recommended."),
            get: { self.s().stopOnUploadLimit }, set: { v in self.edit { $0.stopOnUploadLimit = v } }))
        card.addDivider()
        add(to: card, rowToggle(L("跨账号服务器端复制 --drive-server-side-across-configs", "Server-side across accounts --drive-server-side-across-configs"),
            L("两个 Google Drive 之间直接在云端复制，不经过本机。仅网盘互传时用，一般关闭。",
              "Copies directly in the cloud between two Google Drives, not via your Mac. Only for cloud-to-cloud; usually off."),
            get: { self.s().serverSideAcrossConfigs }, set: { v in self.edit { $0.serverSideAcrossConfigs = v } }))
        return card
    }

    private func bandwidthCard() -> NSView {
        let card = CardBox(title: L("带宽与每日上限", "Bandwidth & daily cap"), systemImage: "speedometer")
        add(to: card, rowDoubleField(L("每秒请求上限 --tpslimit", "Requests/sec --tpslimit"),
            L("所有任务加起来每秒最多发多少个 API 请求。10 = rclone 对 Google Drive 的默认节奏（每个连接约 10 次/秒），不另加限制；调低会让请求更慢更稳。0 = 不另加限制。Gigaferry 下次启动时生效。",
              "Max API requests per second, across all tasks. 10 = rclone's usual Google Drive pacing (about 10 per second per connection), no extra limit; lower it to slow requests down. 0 = no extra limit. Takes effect the next time Gigaferry starts."),
            get: { self.s().tpsLimit }, set: { v in self.edit { $0.tpsLimit = v } }))
        card.addDivider()
        add(to: card, rowTextField(L("限速 --bwlimit", "Bandwidth limit --bwlimit"),
            L("立即对正在进行的传输生效。M = MiB/s（1Gbps ≈ 119M，别写成 1000）。支持时间表：白天限速、夜间全速，如 08:00,20M 23:00,off。留空 = 不限速。传输页「速度」菜单里的临时上限会和它取较小值。",
              "Applies right away, including to the transfer in progress. M = MiB/s (1Gbps ≈ 119M — don't write 1000). Timetables work too: 08:00,20M 23:00,off limits daytime only. Blank = unlimited. The Speed menu on Transfers can cap it further."),
            placeholder: L("如 20M 或 08:00,20M 23:00,off", "e.g. 20M or 08:00,20M 23:00,off"), width: 260, get: { self.s().bwLimit }, set: { [weak self] v in
                guard let self else { return }
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if BandwidthSchedule.parse(t) == nil {
                    self.bwError.stringValue = L("看不懂「\(t)」。写一个速度（如 20M），或时间表（如 08:00,20M 23:00,off）。没有保存。",
                                                 "Couldn't read “\(t)”. Use a rate (e.g. 20M) or a timetable (e.g. 08:00,20M 23:00,off). Not saved.")
                    self.bwError.isHidden = false
                    NSSound.beep()
                    return
                }
                self.bwError.isHidden = true
                self.edit { $0.bwLimit = t }
                self.engine.applyBandwidthIfNeeded(force: true)
            }))
        bwError.isHidden = true
        add(to: card, bwError)
        card.addDivider()
        add(to: card, rowTextField(L("本次最多传输 --max-transfer", "Max this run --max-transfer"),
            L("本任务累计传输达到此量就停。配合每日上限用，如 740G（贴近 750GB/天）。留空 = 不限。",
              "Stops this task after transferring this much. Pair with the daily cap, e.g. 740G. Blank = no limit."),
            placeholder: L("如 740G", "e.g. 740G"), width: 120, get: { self.s().maxTransfer }, set: { v in self.edit { $0.maxTransfer = v } }))
        card.addDivider()
        let modes = CutoffMode.allCases
        add(to: card, rowPopup(L("达上限处理方式 --cutoff-mode", "On cutoff --cutoff-mode"),
            L("达到上面「本次最多传输」时怎么处理：谨慎 = 传完当前文件再停（推荐）；硬性 = 立即切断；柔性 = 不再开新文件。",
              "What happens at the max-transfer limit: Cautious = finish the current file then stop (recommended); Hard = cut off immediately; Soft = start no new files."),
            items: modes.map { $0.label }, width: 150,
            get: { modes.firstIndex(of: self.s().cutoffMode) ?? 0 },
            set: { i in self.edit { $0.cutoffMode = modes[i] } }))
        return card
    }

    private func reliabilityCard() -> NSView {
        let card = CardBox(title: L("可靠性（整夜挂机）", "Reliability (overnight)"), systemImage: "moon.zzz")
        add(to: card, rowStepper(L("自动重试次数", "Automatic retries"),
            L("任务遇到临时错误后，Gigaferry 自己重试几次（2、10、30 分钟后，之后每 30 分钟）。整夜挂机建议 5–10。0 = 不自动重试。",
              "How many times Gigaferry retries a task after a temporary error (after 2, 10, 30 minutes, then every 30 minutes). 5–10 for overnight runs. 0 = no automatic retries."),
            min: 0, max: 20, get: { min(self.s().retries, 20) }, set: { v in self.edit { $0.retries = v } }))
        card.addDivider()
        add(to: card, rowStepper(L("低层重试 --low-level-retries", "Low-level retries --low-level-retries"),
            L("单个文件遇到网络小错误的重试次数。建议 20–30。", "Retries for small per-file network errors. 20–30 recommended."),
            min: 1, max: 100, get: { self.s().lowLevelRetries }, set: { v in self.edit { $0.lowLevelRetries = v } }))
        card.addDivider()
        let sizes = [1024, 4096, 16384, 0]
        add(to: card, rowPopup(L("大文件断点续传", "Big files continue where they stopped"),
            L("这么大的文件由 Gigaferry 自己传（Google Drive 上传和下载）：断网、关机、拔卡、App 退出后都从断点继续，不用从头传；传完按 MD5 核对。更小的文件照常由 rclone 并行传。",
              "Files this big are moved by Gigaferry itself (Google Drive uploads and downloads): after a network drop, a restart, an unplugged card or a quit they continue from where they stopped instead of starting over, and are checked by MD5 at the end. Smaller files keep going through rclone in parallel."),
            items: [L("1 GB 及以上（推荐）", "1 GB and larger (recommended)"), L("4 GB 及以上", "4 GB and larger"), L("16 GB 及以上", "16 GB and larger"), L("关闭（全部交给 rclone）", "Off (everything through rclone)")],
            width: 230,
            get: { sizes.firstIndex(of: Prefs.object(forKey: "cf.bigFileMB") as? Int ?? 1024) ?? 0 },
            set: { i in Prefs.set(sizes[i], forKey: "cf.bigFileMB") }))
        return card
    }

    private func integrityCard() -> NSView {
        let card = CardBox(title: L("完整性与行为", "Integrity & behavior"), systemImage: "checkmark.shield")
        func t(_ title: String, _ cap: String, _ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void, divider: Bool = true) {
            add(to: card, rowToggle(title, cap, get: get, set: set)); if divider { card.addDivider() }
        }
        t(L("先扫描再传 --check-first", "Scan first --check-first"),
          L("先扫描全部文件再开始上传，进度条和剩余时间更准。海量小文件建议开启。",
            "Scan everything before starting, so progress and ETA are accurate. Recommended for many small files."),
          { self.s().checkFirst }, { v in self.edit { $0.checkFirst = v } })
        t(L("哈希校验 --checksum", "Checksum --checksum"),
          L("用 MD5 逐一校验，最严格但会完整读取文件。大视频不建议开（很慢）。",
            "Verify every file by MD5 — strictest, but reads each file fully. Not recommended for big videos (slow)."),
          { self.s().checksum }, { v in self.edit { $0.checksum = v } })
        t(L("跳过已存在 --ignore-existing", "Skip existing --ignore-existing"),
          L("网盘已有同名文件就直接跳过（不比对内容）。断点续传时能加快，但坏文件不会被修复。",
            "Skip files that already exist in the cloud (no content check). Speeds up resume, but a corrupt file won't be fixed."),
          { self.s().ignoreExisting }, { v in self.edit { $0.ignoreExisting = v } })
        t(L("只更新更旧的 --update", "Only newer --update"),
          L("只在网盘文件更旧时才覆盖，避免用旧文件覆盖新文件。", "Only overwrite when the cloud copy is older, so newer files aren't clobbered."),
          { self.s().updateOlder }, { v in self.edit { $0.updateOlder = v } })
        t(L("识别改名/移动 --track-renames", "Track renames --track-renames"),
          L("文件改名或移动位置时不重复上传，直接在云端改。会占用一些内存。",
            "When files are renamed/moved, rename them in the cloud instead of re-uploading. Uses some memory."),
          { self.s().trackRenames }, { v in self.edit { $0.trackRenames = v } })
        t(L("不替换网盘里已有的文件 --immutable", "Never replace cloud files --immutable"),
          L("网盘里已有的文件绝不会被替换：遇到同名但内容不同的文件时报错，而不是覆盖它。（储存卡本身永远只读，Gigaferry 从不改动卡里的文件。）",
            "Files already in the cloud are never replaced: if a same-named file differs, report an error instead of overwriting it. (Cards are always read-only — Gigaferry never changes files on them.)"),
          { self.s().immutable }, { v in self.edit { $0.immutable = v } })
        t(L("仅按大小比对 --size-only", "Size-only compare --size-only"),
          L("只用文件大小判断是否已备份（最快），但不校验内容。追求速度可开。",
            "Decide 'already backed up' by size only (fastest), without checking content. Turn on for pure speed."),
          { self.s().sizeOnly }, { v in self.edit { $0.sizeOnly = v } }, divider: false)
        return card
    }

    private func filterCard() -> NSView {
        let card = CardBox(title: L("过滤（跳过不需要的文件）", "Filters (skip unwanted files)"), systemImage: "line.3.horizontal.decrease.circle")
        add(to: card, rowToggle(L("忽略系统垃圾文件", "Ignore system junk"),
            L("自动跳过 .DS_Store、._ 隐藏文件、缩略图等 macOS/系统垃圾，避免污染备份。",
              "Automatically skip .DS_Store, ._ hidden files, thumbnails and other macOS/system junk so they don't pollute the backup."),
            get: { self.s().excludeSystemJunk }, set: { v in self.edit { $0.excludeSystemJunk = v } }))
        card.addDivider()
        add(to: card, rowTextField(L("只传更早的文件 --min-age", "Only older files --min-age"),
            L("只上传修改时间早于此的文件，避免抓到正在写入的文件。如 1m（1 分钟）。留空 = 不限。",
              "Only upload files older than this, so files still being written aren't grabbed. e.g. 1m. Blank = no limit."),
            placeholder: L("如 1m", "e.g. 1m"), width: 120, get: { self.s().minAge }, set: { v in self.edit { $0.minAge = v } }))
        return card
    }

    private func memoryCard() -> NSView {
        let card = CardBox(title: L("内存与多线程", "Memory & multi-thread"), systemImage: "cpu")
        let bufOpts = [0, 8, 16, 32, 64]
        add(to: card, rowPopup(L("读取缓冲 --buffer-size", "Read buffer --buffer-size"),
            L("每个传输在内存里的读取缓冲。越大略快越吃内存（会计入内存预估）。",
              "In-memory read buffer per transfer. Larger = slightly faster but more RAM (counts toward the estimate above)."),
            items: bufOpts.map { "\($0)Mi" }, width: 110,
            get: { bufOpts.firstIndex(of: self.s().bufferSizeMiB) ?? 2 },
            set: { i in self.edit { $0.bufferSizeMiB = bufOpts[i] } }))
        card.addDivider()
        add(to: card, rowStepper(L("单文件多线程 --multi-thread-streams", "Single-file streams --multi-thread-streams"),
            L("注意：Google Drive「上传」不支持单文件多线程，此项仅对下载或部分网盘（S3/B2 等）有效。大视频上传靠调大分片，而非此项。",
              "Note: Google Drive uploads do NOT support single-file multi-threading; this only helps downloads or some backends (S3/B2). For big-video uploads, raise the chunk size instead."),
            min: 0, max: 16, get: { self.s().multiThreadStreams }, set: { v in self.edit { $0.multiThreadStreams = v } }))
        return card
    }

    private func previewCard() -> NSView {
        let card = CardBox(title: L("等效 rclone 命令（透明 · 可学习）", "Equivalent rclone command (transparent & learnable)"), systemImage: "terminal")
        previewLabel.font = Typo.osd(11, .regular)
        previewLabel.textColor = Theme.accent
        previewLabel.isSelectable = true
        let box = themedBox(fill: Theme.terminalBG, stroke: Theme.hairline, radius: Theme.Radius.small)
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(previewLabel)
        NSLayoutConstraint.activate([
            previewLabel.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            previewLabel.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            previewLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
        ])
        card.addRow(box); pinWidth(box, to: card.stack)
        let copyBtn = NSButton(title: L("复制", "Copy"), target: nil, action: nil)
        copyBtn.bezelStyle = .rounded; copyBtn.controlSize = .small
        copyBtn.onAction { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(engine.previewCommand(engine.settings), forType: .string)
        }
        let note = makeLabel(L("这是当前设置对应的命令行，方便你核对或自己在终端运行。", "The command line for your current settings — handy to verify or run in Terminal yourself."), size: 11, color: .secondaryLabelColor)
        let row = hstack([note, flexibleSpacer(), copyBtn])
        card.addRow(row); pinWidth(row, to: card.stack)
        return card
    }

    private func add(to card: CardBox, _ v: NSView) { card.addRow(v); pinWidth(v, to: card.stack) }

    private func updateRAM() {
        guard ramBar != nil else { return }
        let est = engine.settings.estimatedRAMBytes
        let total = engine.totalRAMBytes
        let frac = total > 0 ? Double(est) / Double(total) : 0
        let over = frac > 0.30
        ramBar.progress = Swift.min(frac, 1)
        ramLabel.stringValue = L("约 ", "~") + Format.memory(est) + L(" / 共 ", " / ") + Format.memory(total) + "（\(Int(frac * 100))%）"
        ramNote.stringValue = over
            ? L("⚠️ 占用偏高（>30%）。并发数 × (分片 + 缓冲) 会成倍吃内存，建议调小分片或并发。",
                "⚠️ High (>30%). transfers × (chunk + buffer) multiplies memory — reduce chunk size or transfers.")
            : L("内存占用健康。公式：并发数 × (分片大小 + 缓冲) + 约 300MB 基础。",
                "Memory looks healthy. Formula: transfers × (chunk + buffer) + ~300MB base.")
        ramNote.textColor = over ? .systemOrange : .secondaryLabelColor
    }

    private func updatePreview() {
        previewLabel.stringValue = engine.previewCommand(engine.settings)
    }
}


// MARK: - Where uploads go & naming (files and folders that aren't camera cards; same-named files in the cloud)

extension SettingsVC {
    fileprivate func uploadNamingCard() -> NSView {
        let card = CardBox(title: L("上传到哪里 · 怎么命名", "Where uploads go & naming"), systemImage: "folder.badge.gearshape")
        card.identifier = NSUserInterfaceItemIdentifier("upload-naming-card")
        let base = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let baseShown = base.isEmpty ? L("网盘根目录", "the top of your Drive") : base
        let picked = L("成片", "Finals")

        func popup(_ items: [String], selected: Int, width: CGFloat) -> NSPopUpButton {
            let p = NSPopUpButton()
            p.addItems(withTitles: items)
            p.selectItem(at: max(0, selected))
            p.translatesAutoresizingMaskIntoConstraints = false
            p.widthAnchor.constraint(equalToConstant: width).isActive = true
            return p
        }
        let chosenPop = popup([L("直接放进那个文件夹", "Right into that folder"),
                               L("放进当天日期的子文件夹", "Into a dated subfolder")],
                              selected: ChosenFolderLayout.allCases.firstIndex(of: UploadNaming.chosenLayout) ?? 0, width: 290)
        let quickPop = popup([L("直接放进备份文件夹", "Right into the backup folder"),
                              L("每天一个日期文件夹", "A folder for each day"),
                              L("外接硬盘按「盘名_日期」分开", "A “DriveName_date” folder per drive")],
                             selected: QuickBackupLayout.allCases.firstIndex(of: UploadNaming.quickLayout) ?? 2, width: 290)
        let samePop = popup([L("把旧的挪开保存", "Move the old one aside"),
                             L("两个都留（旧的改名）", "Keep both (rename the old one)"),
                             L("直接覆盖", "Replace it"),
                             L("不传（保留网盘里的）", "Skip (keep the cloud copy)")],
                            selected: ConflictMode.allCases.firstIndex(of: UploadNaming.conflict) ?? 0, width: 290)
        let keepSwitch = CFSwitch()
        keepSwitch.isOn = UploadNaming.keepDrivePath

        // Live preview: where a file called clip.mp4 ends up
        func line() -> NSTextField {
            let f = makeLabel("", size: 12, color: .labelColor, mono: true)
            f.lineBreakMode = .byTruncatingMiddle
            f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return f
        }
        func tag(_ t: String) -> NSTextField {
            let f = makeLabel(t, size: 11.5, color: .secondaryLabelColor)
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 150).isActive = true
            return f
        }
        let pChosen = line(), pDrive = line(), pMac = line(), pSame = line()
        let geekNote = makeLabel("", size: 11.5, color: Theme.warning, multiline: true)
        var keepRowRef: NSView?
        func update() {
            let day = UploadNaming.dateFolder()
            let b = base.isEmpty ? "" : base + "/"
            pChosen.stringValue = picked + "/" + (UploadNaming.chosenLayout == .daily ? day + "/" : "") + "clip.mp4"
            switch UploadNaming.quickLayout {
            case .direct:
                pDrive.stringValue = b + "clip.mp4"; pMac.stringValue = b + "clip.mp4"
            case .daily:
                pDrive.stringValue = b + day + "/clip.mp4"; pMac.stringValue = b + day + "/clip.mp4"
            case .driveDate:
                pDrive.stringValue = b + "SSD_" + day + "/" + (UploadNaming.keepDrivePath ? "Project/Final/" : "") + "clip.mp4"
                pMac.stringValue = b + "clip.mp4"
            }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
            switch UploadNaming.conflict {
            case .moveAside: pSame.stringValue = L("旧的 → ", "old one → ") + QueueEngine.replacedFolder + "/" + f.string(from: Date()) + "/" + picked + "/clip.mp4"
            case .renameOld: pSame.stringValue = L("旧的 → ", "old one → ") + picked + "/clip" + UploadNaming.oldSuffix() + ".mp4"
            case .overwrite: pSame.stringValue = L("新的替换旧的，旧的不保留", "the new one replaces the old one, which isn't kept")
            case .skip: pSame.stringValue = L("保留网盘里的，这个不传（上传后的核对会把它列为不一致）", "the cloud copy stays, this one isn't sent (the check after uploading lists it as different)")
            }
            keepSwitch.isEnabled = UploadNaming.quickLayout == .driveDate
            keepRowRef?.alphaValue = keepSwitch.isEnabled ? 1 : 0.45
            // Geek switches in the preset are rclone flags that win over this choice
            let st = engine.settings
            if st.immutable {
                geekNote.stringValue = L("极客设置里开着 --immutable：网盘里同名但内容不同的文件会报错，不会被替换，上面的选择不起作用。",
                                         "Geek setting --immutable is on: a different same-named file in the cloud stops with an error instead of being replaced, so the choice above has no effect.")
            } else if st.ignoreExisting && UploadNaming.conflict != .skip {
                geekNote.stringValue = L("极客设置里开着 --ignore-existing：网盘里已有同名文件就不传，等于选了「不传（保留网盘里的）」。",
                                         "Geek setting --ignore-existing is on: files already in the cloud aren't sent, as if “Skip (keep the cloud copy)” were chosen.")
            } else { geekNote.stringValue = "" }
            geekNote.isHidden = geekNote.stringValue.isEmpty
            updatePreview()   // the equivalent rclone command shows the same-name flags
        }
        chosenPop.onAction { UploadNaming.chosenLayout = ChosenFolderLayout.allCases[max(0, chosenPop.indexOfSelectedItem)]; update() }
        quickPop.onAction { UploadNaming.quickLayout = QuickBackupLayout.allCases[max(0, quickPop.indexOfSelectedItem)]; update() }
        samePop.onAction { UploadNaming.conflict = ConflictMode.allCases[max(0, samePop.indexOfSelectedItem)]; update() }
        keepSwitch.onAction { UploadNaming.keepDrivePath = keepSwitch.isOn; update() }
        // The date format lives under Card backups; keep the preview in step with it
        let obs = NotificationCenter.default.addObserver(forName: .cfNamingChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { update() }
        }
        objc_setAssociatedObject(card, &uploadNamingObserverKey, ObserverBox(obs), .OBJC_ASSOCIATION_RETAIN)

        add(to: card, captionedRow(title: L("拖进选好的文件夹", "Into a folder you picked"),
            caption: L("在「浏览网盘」里拖进某个文件夹、用「上传到这里」，或在「新建任务」里选好文件夹。拖进来的文件夹会保留成一个同名文件夹。",
                       "Dropping onto a folder in Browse, Upload here, or a folder chosen in New Transfer. A dropped folder stays one folder with the same name."),
            control: chosenPop))
        card.addDivider()
        add(to: card, captionedRow(title: L("快速备份", "Quick backups"),
            caption: L("拖到「传输队列」页、Dock 图标，或用访达右键的「服务」菜单：放进默认备份文件夹「\(baseShown)」。",
                       "Dropped on the Transfers page, the Dock icon or Finder's Services menu: they go to your default backup folder “\(baseShown)”."),
            control: quickPop))
        let keepRow = captionedRow(title: L("保留硬盘里的文件夹路径", "Keep the drive's folders"),
            caption: L("只对「盘名_日期」有效。开着：盘里 Project/Final/clip.mp4 会放进 盘名_日期/Project/Final/。关掉：直接放进 盘名_日期/。这台 Mac 上的文件总是直接放进去。",
                       "Only for “DriveName_date”. On: Project/Final/clip.mp4 on the drive goes to DriveName_date/Project/Final/. Off: straight into DriveName_date/. Files from this Mac always go straight in."),
            control: keepSwitch)
        keepRowRef = keepRow
        add(to: card, keepRow)
        card.addDivider()
        add(to: card, captionedRow(title: L("网盘里已有同名文件时", "Same name already in the cloud"),
            caption: L("内容完全一样的文件总是直接跳过，不会重传。储存卡备份始终把旧的挪到「\(QueueEngine.replacedFolder)」，卡里的素材一个不丢。",
                       "Identical files are always skipped, never sent twice. Card backups always move the old one to “\(QueueEngine.replacedFolder)”, so nothing from a card is lost."),
            control: samePop))

        // Preview well
        let well = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
        let rows: [NSView] = [
            hstack([osdLabel(L("预览", "PREVIEW"), color: Theme.accent), flexibleSpacer()], spacing: 6),
            hstack([tag(L("拖进「\(picked)」", "Dropped into “\(picked)”")), pChosen], spacing: 8),
            hstack([tag(L("快速备份 · 外接硬盘", "Quick · external drive")), pDrive], spacing: 8),
            hstack([tag(L("快速备份 · 这台 Mac", "Quick · this Mac")), pMac], spacing: 8),
            hstack([tag(L("同名文件", "Same name")), pSame], spacing: 8),
            geekNote,
            captionLabel(L("日期的写法在下面「储存卡备份 → 日期格式」里改。", "Change how dates are written under Card backups → Date format, below."), maxWidth: nil),
        ]
        let pv = vstack(rows, spacing: 5)
        pv.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(pv)
        NSLayoutConstraint.activate([
            pv.topAnchor.constraint(equalTo: well.topAnchor, constant: 10),
            pv.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -10),
            pv.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 12),
            pv.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -12),
            geekNote.widthAnchor.constraint(lessThanOrEqualTo: pv.widthAnchor),
        ])
        for r in rows { r.widthAnchor.constraint(lessThanOrEqualTo: pv.widthAnchor).isActive = true }
        add(to: card, well)
        update()
        return card
    }
}

private var uploadNamingObserverKey: UInt8 = 0

// MARK: - Card backups (shoot naming template, insert behaviour, eject, remembered names)

extension SettingsVC {
    fileprivate func cardBackupsCard() -> NSView {
        let card = CardBox(title: L("储存卡备份", "Card backups"), systemImage: "sdcard")

        add(to: card, rowToggle(L("插入储存卡时询问这次拍摄的名称", "Ask for shoot name when a card is inserted"),
            L("插入相机储存卡时弹出「备份储存卡」窗口：拍摄日期、项目、子场次和机位，按回车开始。关闭后仍会在「传输队列」顶部提示。",
              "When a camera card is inserted, open the import sheet for the shoot date, project, sub-shoot and camera — press Return to start. When off, the Transfers screen still shows a prompt."),
            get: { IngestPrefs.askOnInsert }, set: { IngestPrefs.askOnInsert = $0 }))
        card.addDivider()

        // Folder layout: preset popup + editable pattern + token buttons + live preview
        let preview = makeLabel("", size: 12, color: .labelColor, mono: true)
        preview.lineBreakMode = .byTruncatingHead
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let preview2 = makeLabel("", size: 11.5, color: .secondaryLabelColor, mono: true)
        preview2.lineBreakMode = .byTruncatingHead
        preview2.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let warn = makeLabel("", size: 11.5, color: Theme.warning)
        let field = NSTextField(string: IngestPrefs.pattern)
        field.font = Theme.mono(12.5)
        field.placeholderString = NamingTemplate.defaultPattern
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 330).isActive = true
        field.cell?.sendsActionOnEndEditing = true
        let popup = NSPopUpButton()
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.widthAnchor.constraint(equalToConstant: 330).isActive = true
        let datePopup = NSPopUpButton()
        let sampleDate = QueueEngine.dayDate("2026-11-25") ?? Date()
        for ds in DateStyle.allCases { datePopup.addItem(withTitle: ds.string(sampleDate)) }
        datePopup.selectItem(at: DateStyle.allCases.firstIndex(of: IngestPrefs.dateStyle) ?? 1)
        datePopup.translatesAutoresizingMaskIntoConstraints = false
        datePopup.widthAnchor.constraint(equalToConstant: 140).isActive = true
        datePopup.font = Typo.number(13)

        func syncPopup() {
            popup.removeAllItems()
            for p in NamingTemplate.presets { popup.addItem(withTitle: p.title) }
            popup.addItem(withTitle: L("自定义", "Custom"))
            let pat = IngestPrefs.pattern
            popup.selectItem(at: NamingTemplate.presets.firstIndex { $0.pattern == pat } ?? NamingTemplate.presets.count)
        }
        func updatePreview(_ pattern: String) {
            let tpl = NamingTemplate(pattern: pattern.isEmpty ? NamingTemplate.defaultPattern : pattern, dateStyle: IngestPrefs.dateStyle)
            let root = engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            func line(_ n: ShootNaming) -> String {
                let r = tpl.render(n)
                return QueueEngine.join(root, r.isEmpty ? NamingTemplate(pattern: NamingTemplate.classicPattern, dateStyle: .dash).render(n) : r) + "/"
            }
            preview.stringValue = line(ShootNaming(date: sampleDate, project: "Brand Film", shoot: "Interview", camera: "Cam A", card: "A002"))
                + "PRIVATE/M4ROOT/CLIP/C0001.MP4"
            preview2.stringValue = L("没有子场次：", "No sub-shoot: ") + line(ShootNaming(date: sampleDate, project: "Brand Film", shoot: "", camera: "Cam B", card: "A003"))
            let unknown = tpl.unknownTokens
            warn.stringValue = unknown.isEmpty ? "" : L("不认识的标记：", "Unknown token: ") + unknown.map { "{\($0)}" }.joined(separator: " ")
                + L("（会原样出现在文件夹名里）", " (kept literally in the folder name)")
            warn.isHidden = unknown.isEmpty
        }
        func commit(_ pattern: String) {
            let p = pattern.trimmingCharacters(in: .whitespaces)
            IngestPrefs.pattern = p.isEmpty ? NamingTemplate.defaultPattern : p
            if p.isEmpty { field.stringValue = IngestPrefs.pattern }
            syncPopup()
            updatePreview(IngestPrefs.pattern)
        }
        popup.onAction {
            let i = popup.indexOfSelectedItem
            guard i < NamingTemplate.presets.count else { field.window?.makeFirstResponder(field); return }
            let p = NamingTemplate.presets[i]
            field.stringValue = p.pattern
            if let ds = p.dateStyle {
                IngestPrefs.dateStyle = ds
                datePopup.selectItem(at: DateStyle.allCases.firstIndex(of: ds) ?? 1)
            }
            commit(p.pattern)
        }
        field.onAction { commit(field.stringValue) }
        let obs = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { _ in
            MainActor.assumeIsolated { updatePreview(field.stringValue) }
        }
        objc_setAssociatedObject(field, &cardSettingsObserverKey, ObserverBox(obs), .OBJC_ASSOCIATION_RETAIN)
        datePopup.onAction {
            IngestPrefs.dateStyle = DateStyle.allCases[max(0, datePopup.indexOfSelectedItem)]
            updatePreview(field.stringValue)
        }

        // Token buttons insert at the cursor
        var tokenButtons: [NSView] = []
        for (tok, title) in [("{date}", L("日期", "date")), ("{project}", L("项目", "project")), ("{shoot}", L("子场次", "shoot")),
                             ("{camera}", L("机位", "camera")), ("{card}", L("卡名", "card")), ("[ ]", L("可选", "optional")), ("/", L("子文件夹", "subfolder"))] {
            let b = CFButton(tok == "[ ]" || tok == "/" ? tok + " " + title : tok, style: .secondary, size: .small) {
                let insert = tok == "[ ]" ? "[]" : tok
                if let ed = field.currentEditor() as? NSTextView {
                    ed.insertText(insert, replacementRange: ed.selectedRange())
                } else {
                    field.stringValue += insert
                }
                commit(field.stringValue)
            }
            b.toolTip = title
            tokenButtons.append(b)
        }
        syncPopup()
        updatePreview(IngestPrefs.pattern)

        add(to: card, captionedRow(title: L("文件夹结构", "Folder layout"),
            caption: L("[ ] 里的部分没填时整段省略，/ 表示子文件夹。卡里的 PRIVATE/M4ROOT/CLIP 结构原样放在机位文件夹下。",
                       "Anything in [ ] disappears when it's empty; / makes a subfolder. The card's PRIVATE/M4ROOT/CLIP structure is kept under the camera folder."),
            control: vstack([popup, field], spacing: 6, alignment: .trailing)))
        let chips = hstack(tokenButtons, spacing: 6)
        let previewWell = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
        let pv = vstack([hstack([osdLabel(L("预览", "PREVIEW"), color: Theme.accent), flexibleSpacer()], spacing: 6), preview, preview2, warn], spacing: 4)
        pv.translatesAutoresizingMaskIntoConstraints = false
        previewWell.addSubview(pv)
        NSLayoutConstraint.activate([
            pv.topAnchor.constraint(equalTo: previewWell.topAnchor, constant: 10),
            pv.bottomAnchor.constraint(equalTo: previewWell.bottomAnchor, constant: -10),
            pv.leadingAnchor.constraint(equalTo: previewWell.leadingAnchor, constant: 12),
            pv.trailingAnchor.constraint(equalTo: previewWell.trailingAnchor, constant: -12),
            preview.widthAnchor.constraint(lessThanOrEqualTo: pv.widthAnchor),
            preview2.widthAnchor.constraint(lessThanOrEqualTo: pv.widthAnchor),
        ])
        add(to: card, chips)
        add(to: card, previewWell)
        card.addDivider()
        add(to: card, captionedRow(title: L("日期格式", "Date format"),
            caption: L("文件夹名里日期的写法。", "How the date is written in folder names."), control: datePopup))
        card.addDivider()
        add(to: card, rowToggle(L("校验通过后自动推出储存卡", "Eject automatically once verified"),
            L("整张卡备份并校验通过后自动推出，可以直接拔卡。只备份了一部分的卡不会自动推出。",
              "After a whole-card backup passes its check, eject the card so you can pull it right away. Partly backed-up cards are never ejected automatically."),
            get: { IngestPrefs.autoEject }, set: { IngestPrefs.autoEject = $0 }))

        // Drives that are never offered + remembered names
        let never = IngestPrefs.neverOffer
        let neverText = never.isEmpty ? L("没有", "None") : never.values.sorted().joined(separator: ", ")
        let resetNever = CFButton(L("重置", "Reset"), style: .secondary, size: .small) { [weak self] in
            IngestPrefs.neverOffer = [:]
            self?.engine.addLog(.info, L("已恢复对所有设备的备份提示", "Will offer backups for every drive again"))
            self?.rebuild()
        }
        resetNever.isEnabled = !never.isEmpty
        card.addDivider()
        add(to: card, captionedRow(title: L("不再提示的设备", "Drives never offered"),
            caption: never.isEmpty ? L("在设备右键菜单里选「以后不再提示」。", "Choose “Never offer for this drive” from a drive's right-click menu.") : neverText,
            control: resetNever))
        card.addDivider()
        let forget = CFButton(L("清除", "Forget"), style: .secondary, size: .small) { [weak self] in
            IngestPrefs.forgetAll()
            self?.engine.addLog(.info, L("已清除记住的项目、机位和储存卡命名", "Forgot remembered projects, cameras and card names"))
            self?.rebuild()
        }
        add(to: card, captionedRow(title: L("记住的名称", "Remembered names"),
            caption: L("最近用过的项目、子场次、机位，以及每张卡、每台相机上次的命名（重新插入同一张卡会自动填好）。共 \(IngestPrefs.cardMemory.count) 张卡、\(IngestPrefs.cameraNames.count) 个机位。",
                       "Recent projects, sub-shoots and cameras, plus each card's and camera body's last naming (re-inserting a card fills it in). \(IngestPrefs.cardMemory.count) cards, \(IngestPrefs.cameraNames.count) cameras."),
            control: forget))
        return card
    }
}

private var cardSettingsObserverKey: UInt8 = 0
private final class ObserverBox: NSObject {
    let token: NSObjectProtocol
    init(_ t: NSObjectProtocol) { token = t }
    deinit { NotificationCenter.default.removeObserver(token) }
}
