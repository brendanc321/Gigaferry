import AppKit
import Combine

/// Transfers → "On the NAS": the paired NAS's queue. Hidden while no NAS is paired.
/// Rows are reused by job id and rebuilt only when their look changes (state, error, verify…); progress, speed and
/// ETA are written into the existing row (see TransfersVC.rebuildQueue for why: rebuilding rows froze the app once).
@MainActor
final class NASQueueSection: NSStackView {
    private let link = NASLink.shared
    private let header = NSStackView()
    private let detail = makeLabel("", color: .secondaryLabelColor)
    private let quietLine = NSStackView()
    private let quietIcon = NSImageView()
    private let quietText = makeLabel("", color: .secondaryLabelColor)
    private let rowsBox = NSStackView()
    private let emptyLine = makeLabel("", color: .tertiaryLabelColor, multiline: true)
    private var clearButton: CFButton!
    private var settingsButton: CFButton!
    private var rows: [String: NASJobRow] = [:]
    private var rowSigs: [String: String] = [:]
    private var subs = Set<AnyCancellable>()
    private var showAllDone = false
    private static let activeCap = 30, doneCap = 10
    /// Opens Settings (the "removed on the NAS" line)
    var openSettings: (() -> Void)?
    /// How many tasks the NAS is working on; `onActivity` when that number changes
    private(set) var activeCount = 0
    var onActivity: (() -> Void)?

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        translatesAutoresizingMaskIntoConstraints = false

        detail.font = Typo.number(13)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clearButton = CFButton(L("清除已完成", "Clear finished"), style: .plain, size: .small) { [weak self] in self?.link.clearFinished() }
        clearButton.toolTip = L("从 NAS 队列里移除已完成和已取消的任务（NAS 的历史记录里仍保留）", "Remove done and canceled tasks from the NAS queue (they stay in the NAS's History)")
        let open = CFButton(L("打开 NAS", "Open NAS"), style: .plain, size: .small, symbol: "safari") { [weak self] in self?.link.openInBrowser() }
        open.toolTip = L("在浏览器里打开 NAS 网页", "Open the NAS page in your browser")
        let title = sectionTitle(L("NAS 上", "On the NAS"))
        let glyph = symbolView("server.rack", color: Theme.accent, size: 13)!
        header.setViews([glyph, title, detail, flexibleSpacer(), clearButton, open], in: .leading)
        header.orientation = .horizontal; header.spacing = 8; header.alignment = .centerY

        quietIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        quietText.font = Typo.caption
        quietText.lineBreakMode = .byTruncatingTail
        quietText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        settingsButton = CFButton(L("设置…", "Settings…"), style: .plain, size: .small) { [weak self] in self?.openSettings?() }
        quietLine.setViews([quietIcon, quietText, flexibleSpacer(), settingsButton], in: .leading)
        quietLine.orientation = .horizontal; quietLine.spacing = 6; quietLine.alignment = .centerY
        quietLine.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)

        rowsBox.orientation = .vertical; rowsBox.alignment = .leading; rowsBox.spacing = 10
        rowsBox.translatesAutoresizingMaskIntoConstraints = false
        emptyLine.font = Typo.caption
        emptyLine.stringValue = L("NAS 上现在没有任务。在「浏览网盘」里选中文件或文件夹，右键 →「下载到 NAS…」。",
                                  "Nothing on the NAS right now. In Browse, select files or folders, right-click → Download to NAS…")

        for v in [header, quietLine, rowsBox, emptyLine] { addArrangedSubview(v); v.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
        setCustomSpacing(8, after: header)

        link.fastProbe = { [weak self] in
            guard let self, let w = self.window, w.isVisible, w.occlusionState.contains(.visible) else { return false }
            return !self.isHiddenOrHasHiddenAncestor
        }
        link.changes.sink { [weak self] in self?.refresh() }.store(in: &subs)
        NASTransfers.shared.changes.sink { [weak self] in self?.refresh() }.store(in: &subs)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refresh(); link.visibilityChanged() }
    }

    private func setActive(_ n: Int) {
        guard n != activeCount else { return }
        activeCount = n
        onActivity?()
    }

    func refresh() {
        isHidden = !link.isPaired
        guard link.isPaired else { setActive(0); return }
        // This Mac ↔ NAS transfers (driven by this Mac) first; the NAS's own rows for this Mac's uploads are those same
        // transfers seen from the NAS, so they're left out
        let me = link.pairing?.deviceName
        let jobs = NASTransfers.shared.asJobs
            + link.jobs.filter { !($0.kind == "push" && $0.src?.remote == me && me != nil) }
        let active = jobs.filter { !$0.state.isFinished }
        let done = jobs.filter { $0.state.isFinished }
        setActive(active.count)
        var parts = [link.hostname]
        if !active.isEmpty { parts.append(L("\(active.count) 个进行中/排队", "\(active.count) active")) }
        if !done.isEmpty { parts.append(L("\(done.count) 个已结束", "\(done.count) finished")) }
        detail.stringValue = parts.joined(separator: " · ")
        clearButton.isHidden = !done.contains { $0.state == .done || $0.state == .canceled }

        switch link.reach {
        case .unreachable(let m):
            quietLine.isHidden = false
            quietIcon.image = NSImage(systemSymbolName: "wifi.slash", accessibilityDescription: nil)
            quietIcon.contentTintColor = .systemOrange
            if let last = link.lastSuccess {
                let t = Format.clockDay(last)
                quietText.stringValue = L("NAS 连不上，正在自动重试（上次连上：\(t)）", "NAS not reachable — retrying (last seen \(t))")
            } else {
                quietText.stringValue = L("NAS 连不上，正在自动重试", "NAS not reachable — retrying")
            }
            quietText.toolTip = m
            settingsButton.isHidden = true
        case .unauthorized:
            quietLine.isHidden = false
            quietIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            quietIcon.contentTintColor = .systemRed
            quietText.stringValue = L("NAS 不再接受这台 Mac，请在设置里重新配对", "The NAS no longer accepts this Mac — pair again in Settings")
            quietText.toolTip = nil
            settingsButton.isHidden = false
        default:
            quietLine.isHidden = true
        }
        emptyLine.isHidden = !jobs.isEmpty || link.reach != .ok

        // Rows: every active job (capped), then the most recent finished ones
        let shownActive = Array(active.prefix(Self.activeCap))
        let shownDone = showAllDone ? done : Array(done.suffix(Self.doneCap))
        var wanted: [NSView] = []
        var keep = Set<String>()
        func row(_ j: NASJob) -> NASJobRow {
            keep.insert(j.id)
            let sig = NASJobRow.signature(j)
            if let r = rows[j.id], rowSigs[j.id] == sig { r.updateLive(j); return r }
            let r = NASJobRow(job: j, link: link)
            rows[j.id] = r; rowSigs[j.id] = sig
            return r
        }
        for j in shownActive { wanted.append(row(j)) }
        if done.count > shownDone.count {
            wanted.append(moreRow(L("另有 \(done.count - shownDone.count) 个已结束的任务", "\(done.count - shownDone.count) more finished"),
                                  button: L("显示全部", "Show all")) { [weak self] in self?.showAllDone = true; self?.refresh() })
        }
        for j in shownDone { wanted.append(row(j)) }
        for id in rows.keys where !keep.contains(id) { rows[id] = nil; rowSigs[id] = nil }

        let current = rowsBox.arrangedSubviews
        if current.count == wanted.count && zip(current, wanted).allSatisfy({ $0 === $1 }) { return }
        let wantedSet = Set(wanted.map { ObjectIdentifier($0) })
        for v in current where !wantedSet.contains(ObjectIdentifier(v)) { v.removeFromSuperview() }
        for (i, v) in wanted.enumerated() {
            if i < rowsBox.arrangedSubviews.count, rowsBox.arrangedSubviews[i] === v { continue }
            if v.superview === rowsBox {
                rowsBox.removeArrangedSubview(v)
                rowsBox.insertArrangedSubview(v, at: i)
            } else {
                rowsBox.insertArrangedSubview(v, at: i)
                v.leadingAnchor.constraint(equalTo: rowsBox.leadingAnchor).isActive = true
                v.trailingAnchor.constraint(equalTo: rowsBox.trailingAnchor).isActive = true
            }
        }
    }

    private func moreRow(_ text: String, button: String, action: @escaping () -> Void) -> NSView {
        let l = makeLabel(text, color: .secondaryLabelColor); l.font = Typo.caption
        let r = hstack([l, flexibleSpacer(), CFButton(button, style: .plain, size: .small, action: action)], spacing: 8, alignment: .centerY)
        r.edgeInsets = NSEdgeInsets(top: 2, left: 18, bottom: 2, right: 8)
        return r
    }

    // Self-test hooks
    var testRowCount: Int { rows.count }
    var testQuietText: String { quietLine.isHidden ? "" : quietText.stringValue }
}

/// One NAS job: direction glyph, title, route, state pill; progress / result; pause · resume · cancel · retry · remove.
@MainActor
final class NASJobRow: ThemedBox {
    let jobID: String
    private let link: NASLink
    private var bar: GradientProgressBar?
    private var pct: NSTextField?
    private var stat: NSTextField?
    private var file: NSTextField?

    /// What the row's layout depends on; live numbers are left out (updateLive writes those)
    static func signature(_ j: NASJob) -> String {
        let indeterminate = j.state == .verifying || j.progress.listing || j.progress.totalBytes <= 0
        return [j.id, j.stateRaw, j.title, j.error?.code ?? "", j.error?.message ?? "", j.error?.hint ?? "", j.verify?.state ?? "",
                "\(j.verify?.missing ?? 0)/\(j.verify?.differ ?? 0)", "\(j.attempts)", j.retryAt ?? "", "\(indeterminate)",
                j.finishedAt ?? "", j.origin ?? "", j.deviceName ?? "",
                j.state.isFinished ? "\(j.progress.bytes)/\(j.progress.files)" : ""].joined(separator: "|")
    }

    init(job j: NASJob, link: NASLink) {
        self.jobID = j.id
        self.link = link
        super.init(frame: .zero)
        fillColor = Theme.card
        glassCapable = true
        strokeColor = nil
        chamfer = 10
        boxRadius = Theme.Radius.card
        translatesAutoresizingMaskIntoConstraints = false

        let running = j.state == .running || j.state == .verifying
        let icon = iconTile(Self.kindSymbol(j.kind), tint: running ? Theme.accent : .secondaryLabelColor)
        let title = makeLabel(Self.titleText(j))
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle; title.maximumNumberOfLines = 1
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let route = makeLabel(Self.routeText(j), color: .secondaryLabelColor)
        route.font = Typo.caption
        route.lineBreakMode = .byTruncatingMiddle; route.maximumNumberOfLines = 1
        route.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        route.toolTip = Self.routeText(j)
        let titleCol = vstack([title, route], spacing: 3)
        titleCol.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var rows: [NSView] = [hstack([icon, titleCol, flexibleSpacer(), Self.pill(j)], spacing: 12, alignment: .centerY)]

        func caption(_ t: String, _ c: NSColor = .secondaryLabelColor, lines: Int = 1) -> NSTextField {
            let l = makeLabel(t, color: c, multiline: lines > 1)
            l.font = Typo.caption
            l.maximumNumberOfLines = lines
            l.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return l
        }
        var info: NSView
        switch j.state {
        case .running, .verifying:
            let b = GradientProgressBar()
            b.barHeight = 6
            bar = b
            rows.append(b)
            if j.state == .verifying || j.progress.listing || j.progress.totalBytes <= 0 {
                DispatchQueue.main.async { b.setIndeterminate(true) }
                let text = j.state == .verifying ? L("正在核对复制好的文件…", "Checking the copied files…")
                    : L("正在读取 Google Drive 上的文件列表…（NAS 上已有的会跳过）", "Listing files on Google Drive… (files already on the NAS are skipped)")
                let s = caption(text)
                stat = nil
                info = s
            } else {
                b.progress = j.progress.fraction
                let p = makeLabel("", color: Theme.accent); p.font = Typo.number(13, .semibold)
                let s = makeLabel("", color: .secondaryLabelColor); s.font = Typo.number(12)
                s.lineBreakMode = .byTruncatingTail; s.maximumNumberOfLines = 1
                s.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let f = caption("", .tertiaryLabelColor); f.lineBreakMode = .byTruncatingMiddle
                pct = p; stat = s; file = f
                info = vstack([hstack([p, s], spacing: 10), f], spacing: 4)
            }
        case .queued:
            info = caption(L("在 NAS 队列里等待", "Waiting in the NAS queue"))
        case .paused:
            info = caption(L("已暂停 · 继续时已下载的文件会自动跳过", "Paused · files already downloaded are skipped when you resume"))
        case .waiting where j.id.hasPrefix("local_"):
            info = caption(j.error?.message ?? L("等 NAS 回来", "Waiting for the NAS"), .systemOrange, lines: 2)
        case .waiting:
            var v: [NSView] = []
            let when = j.retryDate.map { Format.clockDay($0) } ?? "—"
            if j.error?.code == "daily_limit" {
                v.append(caption(L("已达 Google 每日上限，约 \(when) 自动继续", "Google's daily limit reached — resumes ≈ \(when)"), .systemOrange))
            } else {
                v.append(caption(L("临时出错，约 \(when) 自动重试（第 \(max(1, j.attempts)) 次）。已下载的文件不会重下。",
                                   "Temporary problem — retrying ≈ \(when) (attempt \(max(1, j.attempts))). Files already downloaded aren't fetched again."), .systemOrange, lines: 2))
            }
            if let e = j.error, let m = Self.errorText(e)?.message, !m.isEmpty { v.append(caption(m, .tertiaryLabelColor, lines: 2)) }
            info = vstack(v, spacing: 4)
        case .done:
            var parts: [String] = []
            if j.progress.files == 0 && j.progress.bytes == 0 {
                parts.append(L("没有需要下载的新文件（NAS 上已经都有了）", "Nothing new to download (already on the NAS)"))
            } else {
                parts.append(Self.doneVerb(j.kind) + " " + Format.bytes(j.progress.bytes))
                if j.progress.files == 1 { parts.append(L("1 个文件", "1 file")) }
                else if j.progress.files > 1 { parts.append(L("\(j.progress.files) 个文件", "\(j.progress.files) files")) }
                if let d = j.duration, d >= 1 { parts.append(L("用时 ", "took ") + Format.duration(d)) }
            }
            if let f = j.finished { parts.append(Format.clockDay(f)) }   // a clock time: rows aren't rebuilt as time passes
            var v: [NSView] = [caption(parts.joined(separator: "  ·  "))]
            if j.id.hasPrefix("local_"), let n = NASTransfers.shared.note(j.id) { v.append(caption(n, Theme.accent)) }
            if let ver = j.verify {
                switch ver.state {
                case "ok": v.append(caption(L("✓ 已核对：文件全部一致", "✓ Checked: all files match"), .systemGreen))
                case "differences": v.append(caption(L("核对发现 \(ver.missing) 个缺失、\(ver.differ) 个不一致，可以点重试补齐", "Check found \(ver.missing) missing and \(ver.differ) different — retry to fill them in"), .systemOrange))
                default: break
                }
            }
            info = vstack(v, spacing: 4)
        case .failed:
            let e = j.id.hasPrefix("local_") ? j.error.map { (message: $0.message, hint: Optional<String>.none) } : j.error.flatMap(Self.errorText)
            var v: [NSView] = [caption(e?.message.isEmpty == false ? e!.message : L("失败", "Failed"), .systemRed, lines: 2)]
            if let h = e?.hint, !h.isEmpty { v.append(caption(h, .secondaryLabelColor, lines: 2)) }
            if let d = j.error?.detail, !d.isEmpty { v.last?.toolTip = d }
            info = vstack(v, spacing: 4)
        case .canceled:
            info = caption(L("已取消", "Canceled"))
        case .unknown:
            info = caption(j.stateRaw)
        }
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rows.append(hstack([info, flexibleSpacer(), hstack(controls(j), spacing: 2)], spacing: 12, alignment: .centerY))

        let col = vstack(rows, spacing: 12)
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
        for r in col.arrangedSubviews {
            r.leadingAnchor.constraint(equalTo: col.leadingAnchor).isActive = true
            r.trailingAnchor.constraint(equalTo: col.trailingAnchor).isActive = true
        }
        updateLive(j)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Progress, speed, ETA and the file in flight, written in place
    func updateLive(_ j: NASJob) {
        guard let stat, j.state == .running else { return }
        let p = j.progress
        bar?.progress = p.fraction
        pct?.stringValue = "\(Int(p.fraction * 100))%"
        var s = ["\(Format.bytes(p.bytes)) / \(Format.bytes(p.totalBytes))", Format.speed(p.speed), Format.eta(p.eta.map { Int($0) })]
        if p.totalFiles > 0 { s.append(L("\(p.files)/\(p.totalFiles) 个文件", "\(p.files)/\(p.totalFiles) files")) }
        if p.errors > 0 { s.append(L("\(p.errors) 个错误（会自动重试）", "\(p.errors) errors (auto-retrying)")) }
        stat.stringValue = s.joined(separator: "  ·  ")
        if let first = p.transferring.first {
            let rest = p.transferring.count - 1
            file?.stringValue = L("正在下载 ", "Now ") + first.name + (rest > 0 ? L("  及另外 \(rest) 个", "  +\(rest) more") : "")
        } else {
            file?.stringValue = ""
        }
    }

    /// The server writes "3 items → HDD Tank/Footage" in English; names are shown as they are
    static func titleText(_ j: NASJob) -> String {
        guard !j.title.isEmpty else { return j.src?.path ?? j.id }
        if let n = j.files?.count, n > 1, let r = j.title.range(of: " items → "), j.title.hasPrefix("\(n) items → ") {
            let dest = String(j.title[r.upperBound...])
            return L("\(n) 项 → \(dest)", "\(n) items → \(dest)")
        }
        return j.title
    }

    /// The server's error sentences are fixed English per code (docs/API-NOTES.md): shown in the app's language
    static func errorText(_ e: NASJobError) -> (message: String, hint: String?)? {
        switch e.code {
        case "auth_expired":
            return (L("Google 登录已过期。", "Google sign-in expired."),
                    L("在「设置 → Gigaferry NAS」里把这个账号再发送一次（或在 NAS 网页的「账号」里重新连接），然后重试。", "Send this account to the NAS again (Settings → Gigaferry NAS) or reconnect it on the NAS page (Accounts), then retry."))
        case "quota_exceeded":
            return (L("Google Drive 空间已满。", "Google Drive is full."),
                    L("腾出 Google Drive 空间（清空回收站常常就够了），然后重试。", "Free up space in Google Drive (emptying its Trash often helps), then retry."))
        case "daily_limit":
            return (L("已达 Google 每日上传上限（约每天 750 GB）。", "Google's daily upload limit (about 750 GB a day) was reached."),
                    L("上限重置后，上传到这个账号的任务会自动继续。", "Uploads to this account continue automatically when the limit resets."))
        case "not_found":
            return (L("源文件夹或文件已经不存在。", "The source folder or file no longer exists."),
                    L("可能被移动、改名或删除了。请重新选择。", "It may have been moved, renamed or deleted. Choose it again."))
        case "disk_full":
            return (L("NAS 空间不足。", "The NAS is out of space."),
                    L("腾出 NAS 文件夹的空间后重试，已复制好的文件不会再复制。", "Free up space on the NAS folder, then retry. Finished files won't be copied again."))
        case "permission":
            return (L("Gigaferry 没有权限写入这个 NAS 文件夹。", "Gigaferry can't write to this NAS folder."),
                    L("检查文件夹权限，或者把 Docker 的 PUID/PGID 设成文件夹所有者的 ID。", "Check the folder's permissions, or set PUID/PGID to the folder owner's ids."))
        case "network":
            return (L("网络连接中断了。", "The network connection was interrupted."),
                    L("Gigaferry 会自动重试。如果一直这样，检查 NAS 的网络连接。", "Gigaferry retries automatically. Check the NAS's internet connection if this keeps happening."))
        case "rclone_crashed":
            return (L("传输引擎意外停止了。", "The transfer engine stopped unexpectedly."),
                    L("它已经自动重启，传输会自动重试。", "It restarted by itself; the transfer is retried automatically."))
        case "unknown":
            return (L("传输失败。", "The transfer failed."), L("再试一次。详细原因在 NAS 的日志里。", "Try again. The log has the details."))
        default:
            return e.message.isEmpty ? nil : (e.message, e.hint)
        }
    }

    static func kindSymbol(_ kind: String) -> String {
        switch kind {
        case "upload": return "arrow.up"
        case "copy": return "arrow.left.arrow.right"
        case "push": return "arrow.up.to.line"
        case "pull": return "arrow.down.to.line"
        default: return "arrow.down"
        }
    }
    static func doneVerb(_ kind: String) -> String {
        switch kind {
        case "upload": return L("已上传", "Uploaded")
        case "copy": return L("已复制", "Copied")
        case "push": return L("已传到 NAS", "Sent to the NAS")
        case "pull": return L("已存到这台 Mac", "Saved to this Mac")
        default: return L("已下载", "Downloaded")
        }
    }

    /// "you@gmail.com: Footage/Day 1  →  /nas/HDD Tank/Footage  ·  from Studio Mac"
    static func routeText(_ j: NASJob) -> String {
        if j.id.hasPrefix("local_") {
            let mac = L("这台 Mac", "This Mac")
            return j.kind == "push" ? mac + ": " + (j.src?.path ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~") + "  →  " + (j.dst?.path ?? "")
                                    : (j.src?.path ?? "") + "  →  " + mac + ": " + (j.dst?.path ?? "")
        }
        func side(_ e: NASEndpoint?, files: [String]?) -> String {
            guard let e else { return "?" }
            guard e.type == "remote" else { return e.path }
            let base = e.remote ?? ""
            var name = NASLink.shared.engine.flatMap { $0.remote(named: base) != nil ? $0.displayName(forRemote: base) : nil } ?? base
            if e.sharedWithMe == true { name += " (" + L("与我共享", "Shared with me") + ")" }
            else if e.drive != nil { name += " (" + L("共享云端硬盘", "Shared drive") + ")" }
            var p = e.path
            if let f = files, f.count == 1 { p = p.isEmpty ? f[0] : p + "/" + f[0] }
            return name + ": " + (p.isEmpty ? "/" : p)
        }
        var s = side(j.src, files: j.files) + "  →  " + side(j.dst, files: nil)
        switch j.origin {
        case "mac": if let d = j.deviceName, !d.isEmpty { s += L("  ·  来自 \(d)", "  ·  from \(d)") }
        case "web": s += L("  ·  来自 NAS 网页", "  ·  from the NAS page")
        case "schedule": s += L("  ·  定时任务", "  ·  scheduled")
        default: break
        }
        return s
    }

    static func pill(_ j: NASJob) -> Pill {
        switch j.state {
        case .running: return Pill(["upload", "push"].contains(j.kind) ? L("上传中", "Uploading") : L("下载中", "Downloading"), tint: Theme.accent, symbol: kindSymbol(j.kind))
        case .verifying: return Pill(L("核对中", "Checking"), tint: Theme.accent, symbol: "checkmark.shield")
        case .queued: return Pill(L("排队中", "Queued"), tint: .secondaryLabelColor)
        case .paused: return Pill(L("已暂停", "Paused"), tint: .secondaryLabelColor, symbol: "pause.fill")
        case .waiting: return Pill(L("等待重试", "Waiting"), tint: .systemOrange, symbol: "clock")
        case .done: return Pill(L("已完成", "Done"), tint: .systemGreen, symbol: "checkmark")
        case .failed: return Pill(L("失败", "Failed"), tint: .systemRed, symbol: "exclamationmark")
        case .canceled: return Pill(L("已取消", "Canceled"), tint: .secondaryLabelColor)
        case .unknown: return Pill(j.stateRaw, tint: .secondaryLabelColor)
        }
    }

    private func controls(_ j: NASJob) -> [NSView] {
        let id = j.id, link = self.link
        func btn(_ symbol: String, _ tip: String, _ action: @escaping () -> Void) -> NSView {
            let b = CFButton("", style: .icon, symbol: symbol, action: action)
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            return b
        }
        if id.hasPrefix("local_") {   // this Mac ↔ NAS, driven by this Mac
            let t = NASTransfers.shared
            switch j.state {
            case .queued, .running, .waiting, .paused, .verifying: return [btn("xmark", L("取消", "Cancel")) { t.cancel(id) }]
            case .failed, .canceled: return [btn("arrow.clockwise", L("重试", "Retry")) { t.retry(id) }, btn("trash", L("从队列移除", "Remove from queue")) { t.remove(id) }]
            case .done, .unknown: return [btn("trash", L("从队列移除", "Remove from queue")) { t.remove(id) }]
            }
        }
        let pause = btn("pause.fill", L("暂停", "Pause")) { link.perform(.pause, id) }
        let resume = btn("play.fill", L("继续", "Resume")) { link.perform(.resume, id) }
        let cancel = btn("xmark", L("取消", "Cancel")) { link.perform(.cancel, id) }
        let retry = btn("arrow.clockwise", L("重试", "Retry")) { link.perform(.retry, id) }
        let remove = btn("trash", L("从队列移除", "Remove from queue")) { link.remove(id) }
        switch j.state {
        case .queued, .running, .verifying: return [pause, cancel]
        case .paused: return [resume, cancel]
        case .waiting: return [btn("bolt.fill", L("立即重试", "Retry now")) { link.perform(.retry, id) }, cancel]
        case .failed: return [retry, remove]
        case .done: return j.verify?.state == "differences" ? [retry, remove] : [remove]
        case .canceled: return [retry, remove]
        case .unknown: return []
        }
    }
}
