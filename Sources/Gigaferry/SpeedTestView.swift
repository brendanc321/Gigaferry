import AppKit
import Combine

/// "Speed & network": where Gigaferry's traffic flows right now (topology card: Google Drive ↔ this Mac ↔ NAS),
/// how this Mac reaches the NAS (NASRouteCard), how fast each path is against what it can do, and the speed tests that
/// measure that capacity — this Mac ↔ NAS, NAS ↔ Google Drive, the NAS's disks (both run by the NAS itself), and
/// Google Drive ↔ this Mac (rclone, with tuning recommendations) — with a plain verdict on what holds things up.
/// Views: Overview (topology, big numbers, every path with a sparkline) and Compact (small topology + active paths).
@MainActor
final class SpeedTestVC: NSViewController, Refreshable {
    let engine: QueueEngine
    private let tester = SpeedTester()
    private let monitor = FlowMonitor.shared
    private let lan = LANSpeedTest.shared
    private var content: NSStackView!
    private var cancellables = Set<AnyCancellable>()

    // Header
    private let presetSeg = NSSegmentedControl(labels: [L("概览", "Overview"), L("紧凑", "Compact")], trackingMode: .selectOne, target: nil, action: nil)
    private let unitSeg = NSSegmentedControl(labels: ["MB/s", "Mbps"], trackingMode: .selectOne, target: nil, action: nil)
    private var compact: Bool { presetSeg.selectedSegment == 1 }

    // Live
    private let relayBox = NSStackView()
    private var relaySig = ""
    private let sourceLabel = makeLabel("", color: .secondaryLabelColor)
    private var pairButton: CFButton!
    private let topology = FlowTopologyView()
    private let colorSeg = NSSegmentedControl(labels: [L("按方向", "By direction"), L("按负载", "By load")], trackingMode: .selectOne, target: nil, action: nil)
    private let viewSeg = NSSegmentedControl(labels: [L("只看 Gigaferry", "Gigaferry only"), L("全部流量", "All traffic")], trackingMode: .selectOne, target: nil, action: nil)
    private let metricsBox = NSStackView()
    private let downValue = makeLabel("—"), downDetail = makeLabel("", color: .secondaryLabelColor)
    private let upValue = makeLabel("—"), upDetail = makeLabel("", color: .secondaryLabelColor)
    private let lanValue = makeLabel("—"), lanDetail = makeLabel("", color: .secondaryLabelColor)
    private let todayValue = makeLabel("—"), todayDetail = makeLabel("", color: .secondaryLabelColor)
    private let linksCard = CardBox(title: nil)
    private var linkRows: [String: FlowLinkRow] = [:]
    private var linkOrder: [String] = []
    private let linksEmpty = makeLabel("", color: .tertiaryLabelColor)

    // Speed tests
    private var testsSection: NSStackView!
    private let compactTestsHint = NSStackView()
    private let targetPopup = NSPopUpButton()
    private let downloadCheck = NSButton(checkboxWithTitle: L("同时测下载", "Also test download"), target: nil, action: nil)
    private let runButton = CFButton(L("开始测速", "Start test"), style: .secondary, size: .small, symbol: "play.fill")
    private let statusLabel = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private var showingBusyNote = false
    private let googleNumbers = makeLabel("", color: .secondaryLabelColor)
    private let lanButton = CFButton(L("开始测速", "Start test"), style: .secondary, size: .small, symbol: "play.fill")
    private let lanStatus = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private let lanNumbers = makeLabel("", color: .secondaryLabelColor)
    private let lanRoute = makeLabel("", color: .secondaryLabelColor)
    private let resultBox = NSStackView()
    private let routeCard = NASRouteCard()
    private let nasTests = NASSpeedTests.shared
    private let nasGoogle = NASTestRows(), nasDisk = NASTestRows()
    private let nasRemotePopup = NSPopUpButton(), nasRootPopup = NSPopUpButton()
    private let allButton = CFButton(L("全部测一遍", "Run all tests"), style: .primary, symbol: "play.fill")      // the page's one main button
    private var allRunning = false
    private lazy var jumpButton = CFButton(L("测速", "Speed tests"), style: .plain, size: .small, symbol: "gauge.with.needle") { [weak self] in self?.showTests() }
    private let verdictCard = CardBox(title: nil)
    private var verdictSig = ""

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { let (s, c) = makeVScroll(maxWidth: 980); content = c; view = s }

    override func viewDidLoad() {
        super.viewDidLoad()
        presetSeg.selectedSegment = Prefs.string(forKey: "cf.speedView") == "compact" ? 1 : 0
        unitSeg.selectedSegment = FlowFormat.bits ? 1 : 0
        for seg in [presetSeg, unitSeg] {
            seg.controlSize = .regular
            seg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
            seg.setContentHuggingPriority(.required, for: .horizontal)
        }
        presetSeg.setAccessibilityLabel(L("视图", "View"))
        unitSeg.setAccessibilityLabel(L("速度单位", "Speed unit"))
        presetSeg.onAction { [weak self] in
            guard let self else { return }
            Prefs.set(self.compact ? "compact" : "overview", forKey: "cf.speedView")
            self.applyPreset(animated: true)
        }
        unitSeg.onAction { [weak self] in
            guard let self else { return }
            FlowFormat.bits = self.unitSeg.selectedSegment == 1
            self.refreshLive()
            self.refreshLAN()
            self.refreshNASTests()
            self.routeCard.refreshUnits()
        }
        add(pageHeader(L("速度与网络", "Speed & network"),
                       subtitleText: L("Gigaferry 的流量现在走哪条路、有多快。", "Where Gigaferry's traffic flows right now, and how fast."),
                       actions: [jumpButton, presetSeg, unitSeg]))
        content.setCustomSpacing(24, after: content.arrangedSubviews.last!)

        relayBox.orientation = .vertical; relayBox.alignment = .leading; relayBox.spacing = 10
        add(relayBox)
        add(topologyCard())
        add(metricsRow())
        buildLinksCard()
        if NASLink.shared.isOffered { add(routeCard) }

        compactTestsHint.setViews([captionLabel(L("测速在「概览」视图里。", "Speed tests are in the Overview."), maxWidth: nil, color: .tertiaryLabelColor),
                                   CFButton(L("显示测速", "Show speed tests"), style: .plain, size: .small) { [weak self] in
                                       self?.presetSeg.selectedSegment = 0
                                       Prefs.set("overview", forKey: "cf.speedView")
                                       self?.applyPreset(animated: true)
                                   }], in: .leading)
        compactTestsHint.orientation = .horizontal; compactTestsHint.spacing = 8
        add(compactTestsHint)

        allButton.toolTip = L("按顺序测四段，大约 1 分半。测速要独占线路，正在传输时测不准。", "Tests all four in turn, about a minute and a half. A test needs the line to itself: while something is transferring, the numbers are off.")
        allButton.onAction { [weak self] in self?.runAll() }
        func pair(_ a: NSView, _ b: NSView) -> NSView {
            let r = hstack([a, b], spacing: 16, alignment: .top)
            r.distribution = .fillEqually
            a.widthAnchor.constraint(equalTo: b.widthAnchor).isActive = true
            a.heightAnchor.constraint(equalTo: b.heightAnchor).isActive = true
            return r
        }
        if NASLink.shared.isOffered {
            testsSection = vstack([sectionHeader(L("测速", "Speed tests"), detail: L("一段一段测，看是哪一段慢", "one stretch at a time, to see which one is slow"), trailing: [allButton]),
                                   pair(lanTestCard(), nasGoogleCard()), pair(nasDiskCard(), googleTestCard()), verdictCard], spacing: 12)
            testsSection.setCustomSpacing(16, after: testsSection.arrangedSubviews[1])
            testsSection.setCustomSpacing(16, after: testsSection.arrangedSubviews[2])
        } else {      // no NAS: this Mac ↔ Google Drive is the only stretch there is
            testsSection = vstack([sectionHeader(L("测速", "Speed tests")), googleTestCard()], spacing: 12)
        }
        for v in testsSection.arrangedSubviews { v.widthAnchor.constraint(equalTo: testsSection.widthAnchor).isActive = true }
        add(testsSection)

        resultBox.orientation = .vertical; resultBox.alignment = .leading; resultBox.spacing = 16
        add(resultBox)
        add(linksCard)

        tester.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in self?.refreshResults() }.store(in: &cancellables)
        engine.uiChange.sink { [weak self] in self?.syncTargets() }.store(in: &cancellables)
        monitor.changes.sink { [weak self] in self?.refreshLive() }.store(in: &cancellables)
        lan.changes.sink { [weak self] in self?.refreshLAN() }.store(in: &cancellables)
        NASLink.shared.changes.sink { [weak self] in self?.refreshLAN(); self?.refreshNASTests() }.store(in: &cancellables)
        NASRoutes.shared.changes.sink { [weak self] in self?.refreshLAN() }.store(in: &cancellables)
        nasTests.changes.sink { [weak self] in self?.refreshNASTests() }.store(in: &cancellables)
        applyPreset(animated: false)
        syncTargets()
        refreshResults()
        refreshLAN()
        refreshNASTests()
        refreshLive()
    }

    func refreshOnShow() { syncTargets(); refreshLAN(); refreshNASTests(); if view.window != nil { monitor.setVisible(true, engine: engine) } }
    override func viewDidAppear() {
        super.viewDidAppear()
        monitor.setVisible(true, engine: engine)
        NASRoutes.shared.refresh()
        Task { await nasTests.reload() }
    }
    override func viewDidDisappear() { super.viewDidDisappear(); monitor.setVisible(false, engine: engine) }
    private func add(_ v: NSView) { content.addArrangedSubview(v); pinWidth(v, to: content) }

    private func applyPreset(animated: Bool) {
        let compact = self.compact
        let change = {
            self.topology.compact = compact
            self.metricsBox.isHidden = compact
            self.testsSection.isHidden = compact
            self.routeCard.isHidden = compact
            self.resultBox.isHidden = compact
            self.compactTestsHint.isHidden = !compact
            for r in self.linkRows.values { r.compact = compact }
            self.refreshLive()
        }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                change()
                (self.view as? NSScrollView)?.documentView?.layoutSubtreeIfNeeded()
            }, completionHandler: nil)
        } else { change() }
    }

    // MARK: Live: topology, numbers, paths

    private func topologyCard() -> NSView {
        let card = CardBox(title: nil)
        let title = makeLabel(L("实时网络", "Live network")); title.font = .systemFont(ofSize: 14, weight: .semibold)
        sourceLabel.font = Typo.caption
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pairButton = CFButton(L("配对 NAS…", "Pair a NAS…"), style: .plain, size: .small, symbol: "server.rack") { [weak self] in
            (self?.view.window?.contentViewController as? RootSplitVC)?.selectSection(.settings)
        }
        colorSeg.selectedSegment = FlowFormat.byLoad ? 1 : 0
        colorSeg.controlSize = .small
        colorSeg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        colorSeg.setAccessibilityLabel(L("颜色", "Colours"))
        colorSeg.toolTip = L("按方向：青色下载、蓝紫上传。按负载：从蓝到红表示占线路能力的多少。",
                             "By direction: teal down, periwinkle up. By load: blue to red by how much of the line is in use.")
        colorSeg.onAction { [weak self] in
            guard let self else { return }
            FlowFormat.byLoad = self.colorSeg.selectedSegment == 1
            self.refreshLive()
        }
        viewSeg.selectedSegment = FlowFormat.allTraffic ? 1 : 0
        viewSeg.controlSize = .small
        viewSeg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        viewSeg.setAccessibilityLabel(L("显示哪些流量", "Which traffic"))
        viewSeg.toolTip = L("全部流量：灰色的沙是全家其他的流量（公网读路由器，NAS / Mac 读网卡）。只看 Gigaferry：只算 Gigaferry 自己的传输。",
                            "All traffic: grey sand is the home's other traffic (the internet from the router, the NAS / Mac from their adapters). Gigaferry only: just Gigaferry's own transfers.")
        viewSeg.onAction { [weak self] in
            guard let self else { return }
            FlowFormat.allTraffic = self.viewSeg.selectedSegment == 1
            self.refreshLive()
        }
        let head = hstack([title, sourceLabel, flexibleSpacer(), pairButton, viewSeg, colorSeg], spacing: 8)
        card.addRow(head)
        card.addRow(topology)
        let note = captionLabel(L("每一股沙是一路传输：越快，沙越密、跑得越快。青色是下载，蓝紫是上传，琥珀是绕道经过 Mac 或在等额度，红色是出错，灰色是其他流量。沙落在哪台设备上，数据就去了哪里。鼠标放上去可以看详情。",
                                  "Each stream of sand is a transfer: the faster it is, the denser and quicker the sand. Teal is download, periwinkle upload, amber a detour through this Mac or waiting for quota, red an error, grey other traffic. The device the sand settles on is where the data goes. Point at anything for details."),
                                maxWidth: 760, color: .tertiaryLabelColor)
        card.addRow(note)
        return card
    }

    private func metricsRow() -> NSView {
        for v in [downValue, upValue, lanValue, todayValue] { v.font = Typo.metric(20); v.lineBreakMode = .byTruncatingTail }
        for d in [downDetail, upDetail, lanDetail, todayDetail] { d.font = Typo.caption; d.lineBreakMode = .byTruncatingTail }
        let nas = NASLink.shared.isOffered
        let tiles = [metricBlock(title: L("正在下载", "Downloading now"), value: downValue, detail: downDetail),
                     metricBlock(title: L("正在上传", "Uploading now"), value: upValue, detail: upDetail)]
            + (nas ? [metricBlock(title: L("局域网", "Local network"), value: lanValue, detail: lanDetail)] : [])
            + [metricBlock(title: L("今天", "Today"), value: todayValue, detail: todayDetail)]
        downValue.toolTip = nas ? L("从 Google Drive 下来的（到这台 Mac 和 NAS）", "Coming down from Google Drive (to this Mac and the NAS)") : nil
        upValue.toolTip = nas ? L("传到 Google Drive 的（从这台 Mac 和 NAS）", "Going up to Google Drive (from this Mac and the NAS)") : nil
        lanValue.toolTip = L("NAS 和 Mac 之间（包括经过这台 Mac 转到 NAS 的）", "Between the NAS and Macs (including what this Mac relays to the NAS)")
        var row: [NSView] = []
        for (i, t) in tiles.enumerated() {
            if i > 0 {
                let sep = HairlineView(); sep.removeConstraints(sep.constraints)
                sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
                row.append(sep)
            }
            row.append(t)
        }
        let r = hstack(row, spacing: 16, alignment: .top)
        for t in tiles.dropFirst() { t.widthAnchor.constraint(equalTo: tiles[0].widthAnchor).isActive = true }
        for v in row where v is HairlineView { v.heightAnchor.constraint(equalTo: r.heightAnchor).isActive = true }
        let box = themedBox(fill: Theme.card, radius: 12, border: 0)
        box.chamfer = 10
        r.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(r)
        NSLayoutConstraint.activate([
            r.topAnchor.constraint(equalTo: box.topAnchor, constant: 14), r.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14),
            r.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 18), r.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -18),
        ])
        metricsBox.orientation = .vertical
        metricsBox.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: metricsBox.widthAnchor).isActive = true
        return metricsBox
    }

    private func buildLinksCard() {
        linksCard.stack.spacing = 6
        let title = makeLabel(L("路径", "Paths")); title.font = .systemFont(ofSize: 14, weight: .semibold)
        linksCard.addRow(hstack([title, flexibleSpacer()]))
        linksEmpty.font = Typo.caption
        linksEmpty.stringValue = L("现在没有传输。开始一个任务，这里会显示每条路径的实时速度。", "Nothing moving right now. Start a transfer and every path's live speed shows here.")
        linksCard.addRow(linksEmpty)
    }

    /// Paths shown: the usual ones for this setup, plus anything active or active in the last 5 minutes
    private func shownKeys(_ s: FlowMonitor.State) -> [String] {
        var keys = ["google>mac", "mac>google"]
        if s.nasPaired { keys = ["google>nas", "nas>google", "google>mac", "mac>google", "mac>nas", "nas>mac"] }
        let recent = monitor.history.filter { $0.value.suffix(compact ? 60 : 300).contains { $0 > 0 } }.keys
        for k in s.links.map(\.key) + recent.sorted() where !keys.contains(k) { keys.append(k) }
        if compact { keys = keys.filter { k in s.bps(k) > 0 || (monitor.history[k]?.suffix(60).contains { $0 > 0 } ?? false) } }
        return keys
    }

    private func linkFor(_ key: String, _ s: FlowMonitor.State) -> FlowLink {
        if let l = s.links.first(where: { $0.key == key }) { return l }
        let parts = key.components(separatedBy: " via ")
        let ends = parts[0].components(separatedBy: ">")
        return FlowLink(from: ends.first ?? "", to: ends.last ?? "", via: parts.count > 1 ? parts[1] : nil, bps: 0, jobs: 0)
    }

    /// Capacity of a path from the last speed tests (NAS results, this Mac's Google test), nil when never measured
    private func capacity(_ key: String) -> Double? {
        let caps = monitor.capacity.filter { $0.value.isFresh }
        let lanRes = FlowMonitor.State.lanKey(deviceID: NASLink.shared.pairing?.deviceID).flatMap { caps[$0] }
        switch key {
        case "google>nas": return caps["google>nas"].flatMap { $0.downBps ?? $0.upBps }
        case "nas>google": return caps["nas>google"].flatMap { $0.upBps ?? $0.downBps } ?? caps["google>nas"]?.upBps
        // The route in use first: the NAS keeps one number per Mac, which may be from another route
        case "mac>nas": return NASRoutes.shared.active?.up ?? lanRes?.upBps
        case "nas>mac": return NASRoutes.shared.active?.down ?? lanRes?.downBps
        case "google>mac": return tester.result.flatMap { $0.downloadMBps > 0 ? $0.downloadMBps * 1_000_000 : nil }
        case "mac>google": return tester.result.flatMap { $0.uploadMBps > 0 ? $0.uploadMBps * 1_000_000 : nil }
        default: return nil
        }
    }

    private func refreshLive() {
        guard isViewLoaded else { return }
        let s = monitor.state
        let bits = FlowFormat.bits
        if !s.nasPaired, !NASLink.shared.isOffered {
            sourceLabel.stringValue = ""
        } else if !s.nasPaired {
            sourceLabel.stringValue = L("· 只有这台 Mac（配对 NAS 后还能看到 NAS 和其他 Mac）", "· This Mac only (pair a NAS to see it and other Macs too)")
        } else if s.liveFromNAS {
            sourceLabel.stringValue = L("· 这台 Mac + NAS「\(s.nasName)」", "· This Mac + NAS “\(s.nasName)”")
        } else if !s.nasReachable {
            sourceLabel.stringValue = L("· NAS 连不上，只显示这台 Mac", "· NAS not reachable — showing this Mac only")
        } else {
            sourceLabel.stringValue = L("· 这台 Mac + NAS 的任务（这个 NAS 版本还没有实时统计）", "· This Mac + the NAS's tasks (this NAS version has no live stats yet)")
        }
        pairButton.isHidden = s.nasPaired || !NASLink.shared.isOffered
        var caps: [String: Double] = [:]
        for k in FlowTopologyView.laneKeys { if let c = capacity(k) { caps[k] = c } }
        if let d = monitor.capacity["nas.disk"], d.isFresh, let w = d.writeBps ?? d.readBps { caps["disk"] = w }
        topology.update(FlowTopologyView.Input(state: s, bits: bits, byLoad: FlowFormat.byLoad, allTraffic: FlowFormat.allTraffic, todayUploaded: engine.todayUploaded,
                                               capacity: caps, direct: directCable))

        // Big numbers
        let down = s.links.filter { $0.from == "google" }.reduce(0) { $0 + $1.bps }
        let up = s.links.filter { $0.to == "google" }.reduce(0) { $0 + $1.bps }
        let lanBps = s.links.filter { ($0.from == "nas" || $0.to == "nas") && $0.from != "google" && $0.to != "google" || $0.via != nil }.reduce(0) { $0 + $1.bps }
        func set(_ v: NSTextField, _ d: NSTextField, _ bps: Double, idle: String) {
            v.stringValue = bps > 0 ? FlowFormat.rate(bps, bits: bits) : "—"
            v.textColor = bps > 0 ? Theme.accent : .tertiaryLabelColor
            d.stringValue = bps > 0 ? "≈ " + FlowFormat.other(bps, bits: bits) : idle
        }
        set(downValue, downDetail, down, idle: L("空闲", "Idle"))
        set(upValue, upDetail, up, idle: L("空闲", "Idle"))
        set(lanValue, lanDetail, lanBps, idle: s.nasPaired ? L("空闲", "Idle") : L("没有配对 NAS", "No NAS paired"))
        if let td = s.todayDown, let tu = s.todayUp {
            todayValue.stringValue = "↓ " + Format.bytes(td)
            todayDetail.stringValue = "↑ " + Format.bytes(tu) + L(" · NAS 统计", " · from the NAS")
        } else {
            todayValue.stringValue = "↑ " + Format.bytes(engine.todayUploaded)
            todayDetail.stringValue = L("这台 Mac 24 小时内上传", "Uploaded by this Mac · 24 h")
        }
        todayValue.textColor = .labelColor

        // Paths: rows reused by key, rebuilt only when the set of paths changes
        let keys = shownKeys(s)
        if keys != linkOrder {
            linkOrder = keys
            for v in linksCard.stack.arrangedSubviews.dropFirst() where v !== linksEmpty { v.removeFromSuperview() }
            var rows: [String: FlowLinkRow] = [:]
            for (i, k) in keys.enumerated() {
                let r = linkRows[k] ?? FlowLinkRow(key: k)
                r.compact = compact
                rows[k] = r
                if i > 0 { linksCard.addDivider() }
                linksCard.addRow(r)
            }
            linkRows = rows
        }
        linksEmpty.isHidden = !(compact && keys.isEmpty)
        for k in keys {
            let l = linkFor(k, s)
            linkRows[k]?.show(name: FlowFormat.linkName(l, state: s), link: l, history: monitor.history[k] ?? [], capacity: capacity(k), bits: bits)
        }
        refreshRelay(s)
    }

    /// The route in use is a cable straight to the NAS
    private var directCable: FlowTopologyView.Direct? {
        guard let r = NASRoutes.shared.active, r.isUp, r.direct, r.medium == .ethernet else { return nil }
        return FlowTopologyView.Direct(title: r.title, mbps: r.linkMbps, adapter: r.adapter)
    }

    // MARK: Relay hint ("this goes through your Mac")

    private func refreshRelay(_ s: FlowMonitor.State) {
        let link = NASLink.shared
        let matcher = NASStatsReporter.shared.matcher
        // This Mac's running jobs that relay to / from the NAS's share (paired), or to any network drive (not paired)
        var relays: [TransferJob] = []
        var network: [TransferJob] = []
        for j in engine.jobs where j.status == .running {
            let local = j.direction == .download ? j.destFs : j.direction == .upload ? j.sourceFs : ""
            guard local.hasPrefix("/"), let c = matcher.classify(local) else { continue }
            if c.nas && link.isPaired { relays.append(j) } else if c.network { network.append(j) }
        }
        let demoRelay = monitor.isDemo && !s.relay.isEmpty
        let sig = (relays.map(\.id.uuidString) + network.map(\.id.uuidString)).joined(separator: ",") + "|\(link.isPaired)|\(demoRelay)"
        guard sig != relaySig else { return }
        relaySig = sig
        relayBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for j in relays.prefix(2) {
            let b = BannerView(kind: .warning,
                               title: L("这个下载经过了你的 Mac", "This goes through your Mac"),
                               message: L("「\(j.sourceLabel)」正从 Google Drive 经这台 Mac 写进 NAS 的共享文件夹。让 NAS 自己下载更快，这台 Mac 也可以睡眠。",
                                          "“\(j.sourceLabel)” is going from Google Drive through this Mac into the NAS's shared folder. Let the NAS download it itself — faster, and this Mac can sleep."),
                               actionTitle: L("改由 NAS 下载…", "Send to the NAS instead…")) { [weak self] in self?.sendToNAS(j) }
            relayBox.addArrangedSubview(b); pinWidth(b, to: relayBox)
        }
        if demoRelay && relays.isEmpty {
            let name = "Selects"
            let b = BannerView(kind: .warning, title: L("这个下载经过了你的 Mac", "This goes through your Mac"),
                               message: L("「\(name)」正从 Google Drive 经这台 Mac 写进 NAS 的共享文件夹。让 NAS 自己下载更快，这台 Mac 也可以睡眠。",
                                          "“\(name)” is going from Google Drive through this Mac into the NAS's shared folder. Let the NAS download it itself — faster, and this Mac can sleep."),
                               actionTitle: L("改由 NAS 下载…", "Send to the NAS instead…")) {}
            relayBox.addArrangedSubview(b); pinWidth(b, to: relayBox)
        }
        if !link.isPaired, link.isOffered, let j = network.first {
            let b = BannerView(kind: .info,
                               title: L("这个传输经过了你的 Mac 和网络硬盘", "This goes through your Mac to a network drive"),
                               message: L("「\(j.sourceLabel)」在这台 Mac 和网络硬盘之间转了一手。装上 Gigaferry NAS，NAS 就能直接和 Google Drive 传，不用经过 Mac。",
                                          "“\(j.sourceLabel)” is being relayed by this Mac to or from a network drive. With Gigaferry NAS the NAS talks to Google Drive directly, without your Mac."),
                               actionTitle: L("配对 NAS…", "Pair a NAS…")) { [weak self] in
                (self?.view.window?.contentViewController as? RootSplitVC)?.selectSection(.settings)
            }
            relayBox.addArrangedSubview(b); pinWidth(b, to: relayBox)
        }
        relayBox.isHidden = relayBox.arrangedSubviews.isEmpty
    }

    /// One click: the NAS downloads the same source itself (folder picker preselects the matching NAS folder);
    /// when the NAS took it, the copy through this Mac is paused (finished files stay; nothing is deleted).
    private func sendToNAS(_ j: TransferJob) {
        guard j.direction == .download, let spec = RemoteSpec.of(fs: j.sourceFs) else { return }
        let path = String(j.sourceFs.dropFirst(spec.count + 1))
        let name = (path as NSString).lastPathComponent
        let item = RemoteEntry(name: name.isEmpty ? j.sourceLabel : name, path: path, size: -1, isDir: j.isSingleFile != true, modTime: nil)
        if let guess = Self.nasFolderGuess(localDest: j.destFs, roots: NASLink.shared.status?.roots ?? []) {
            NASLink.shared.lastFolder = guess
        }
        let id = j.id
        NASDownloadSheet.present(from: self, engine: engine, spec: spec, items: [item]) { [weak self] result in
            guard let self, case .success(let jobs)? = result, !jobs.isEmpty else { return }
            self.engine.pause(id)
            self.engine.addLog(.info, L("已改由 NAS 下载「\(j.sourceLabel)」，这台 Mac 上的那份已暂停", "The NAS now downloads “\(j.sourceLabel)”; the copy through this Mac is paused"))
            self.relaySig = ""
            self.refreshLive()
        }
    }

    /// "/Volumes/HDD Tank/Footage/Day 1" with NAS roots ["/nas"] → "/nas/HDD Tank/Footage" (the share's folder on the
    /// NAS is usually the volume's name); the sheet opens as deep as that exists. Pure; covered by the self-test.
    static func nasFolderGuess(localDest: String, roots: [String]) -> String? {
        let parts = localDest.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "Volumes", let root = roots.first else { return nil }
        // The destination folder of a download job is the folder that receives the item: keep it whole
        let rest = parts.dropFirst(1)
        return (root.hasSuffix("/") ? String(root.dropLast()) : root) + "/" + rest.joined(separator: "/")
    }

    // MARK: Speed tests

    private func googleTestCard() -> NSView {
        let card = CardBox(title: nil)
        let t = makeLabel(L("Google Drive ↔ 这台 Mac", "Google Drive ↔ this Mac")); t.font = .systemFont(ofSize: 14, weight: .semibold)
        card.addRow(hstack([iconTile("icloud", size: 28), t, flexibleSpacer(), runButton], spacing: 10))
        targetPopup.controlSize = .small
        targetPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        downloadCheck.state = .on
        runButton.onAction { [weak self] in self?.run() }
        downloadCheck.controlSize = .small
        card.addRow(captionLabel(L("用你当前的上传设置实测到 Google Drive 的稳定速度：传约 1–1.5 GB、约 30–50 秒，跳过开头加速期；结束后彻底删除，不进回收站，不碰你的资料。",
                                   "Your sustained speed to Google Drive with your current upload settings: ~1–1.5 GB over ~30–50 s, skipping the ramp-up, then deleted for good (not left in Trash). Your files are never touched."),
                                 maxWidth: nil))
        card.addRow(hstack([targetPopup, downloadCheck, flexibleSpacer()], spacing: 10))
        statusLabel.font = Typo.caption
        googleNumbers.font = Typo.number(13, .semibold)
        card.addRow(googleNumbers)
        card.addRow(statusLabel)
        return card
    }

    private func lanTestCard() -> NSView {
        let card = CardBox(title: nil)
        let t = makeLabel(L("这台 Mac ↔ NAS", "This Mac ↔ NAS")); t.font = .systemFont(ofSize: 14, weight: .semibold)
        card.addRow(hstack([iconTile("server.rack", size: 28), t, flexibleSpacer(), lanButton], spacing: 10))
        lanButton.onAction { Task { await LANSpeedTest.shared.run() } }
        card.addRow(captionLabel(L("测现在用的这条线路，两个方向各约 5 秒。只传随机数据，什么都不保存，也不算进 Google 的每日上限。",
                                   "Tests the route in use, about 5 seconds each way. Random data only — nothing is saved, and it doesn't count toward Google's daily limit."),
                                 maxWidth: nil))
        lanRoute.font = Typo.caption
        card.addRow(lanRoute)
        lanNumbers.font = Typo.number(13, .semibold)
        lanStatus.font = Typo.caption
        card.addRow(lanNumbers)
        card.addRow(lanStatus)
        return card
    }

    private func refreshLAN() {
        guard isViewLoaded, NASLink.shared.isOffered else { return }
        let link = NASLink.shared
        let bits = FlowFormat.bits
        lanButton.isEnabled = link.isPaired && link.reach != .unauthorized && !lan.running && !nasTests.running && !allRunning && !link.isDemo
        let route = NASRoutes.shared.active
        lanRoute.stringValue = route.map { L("线路：", "Route: ") + $0.title + " · " + $0.host } ?? ""
        lanRoute.isHidden = lanRoute.stringValue.isEmpty
        // Another route may have been tested last: this card is about the one in use
        let here = lan.address == nil || lan.address == link.pairing?.address
        lanButton.setTitle(lan.running ? L("测速中…", "Testing…") : L("开始测速", "Start test"))
        if !here, !lan.running {
            if let d = route?.down, let u = route?.up {
                lanNumbers.stringValue = L("下载 ", "↓ ") + FlowFormat.rate(d, bits: bits) + L("   上传 ", "   ↑ ") + FlowFormat.rate(u, bits: bits)
                lanNumbers.textColor = Theme.accent
            } else { lanNumbers.stringValue = "" }
            lanStatus.stringValue = route?.testedAt.map { L("上次测速：", "Last tested ") + Format.relative($0) } ?? ""
            lanStatus.textColor = .secondaryLabelColor
            lanNumbers.isHidden = lanNumbers.stringValue.isEmpty
            lanStatus.isHidden = lanStatus.stringValue.isEmpty
            refreshVerdict()
            return
        }
        if lan.phase == .done, lan.downBps > 0 || lan.upBps > 0 {
            lanNumbers.stringValue = L("下载 ", "↓ ") + FlowFormat.rate(lan.downBps, bits: bits) + L("   上传 ", "   ↑ ") + FlowFormat.rate(lan.upBps, bits: bits)
            lanNumbers.textColor = Theme.accent
            lanNumbers.toolTip = "↓ " + FlowFormat.other(lan.downBps, bits: bits) + "  ↑ " + FlowFormat.other(lan.upBps, bits: bits)
        } else {
            lanNumbers.stringValue = ""
        }
        lanNumbers.isHidden = lanNumbers.stringValue.isEmpty
        switch lan.phase {
        case .download: lanStatus.stringValue = L("正在测从 NAS 下载…", "Testing download from the NAS…")
        case .upload: lanStatus.stringValue = L("正在测上传到 NAS…", "Testing upload to the NAS…")
        case .failed: lanStatus.stringValue = "✕ " + (lan.error ?? "")
        case .done: lanStatus.stringValue = lan.at.map { L("上次测速：", "Last tested ") + Format.relative($0) } ?? ""
        case .idle: lanStatus.stringValue = ""
        }
        if !link.isPaired { lanStatus.stringValue = L("先在「设置 → Gigaferry NAS」里配对 NAS。", "Pair a NAS first in Settings → Gigaferry NAS.") }
        lanStatus.textColor = lan.phase == .failed ? .systemRed : .secondaryLabelColor
        lanStatus.isHidden = lanStatus.stringValue.isEmpty
        refreshVerdict()
    }

    /// Page header → the routes and tests further down
    private func showTests() {
        if compact { presetSeg.selectedSegment = 0; Prefs.set("overview", forKey: "cf.speedView"); applyPreset(animated: false) }
        guard let scroll = view as? NSScrollView, let doc = scroll.documentView else { return }
        doc.layoutSubtreeIfNeeded()
        let y = max(0, min(doc.convert(routeCard.bounds, from: routeCard).minY - 24, doc.bounds.height - scroll.contentView.bounds.height))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            scroll.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
        } completionHandler: { MainActor.assumeIsolated { scroll.reflectScrolledClipView(scroll.contentView) } }
    }
    var testScrollY: CGFloat { (view as? NSScrollView)?.contentView.bounds.minY ?? 0 }
    func testJump() { showTests() }

    // MARK: Tests the NAS runs itself

    private func nasGoogleCard() -> NSView {
        let card = CardBox(title: nil)
        let t = makeLabel(L("NAS ↔ Google Drive", "NAS ↔ Google Drive")); t.font = .systemFont(ofSize: 14, weight: .semibold)
        nasGoogle.button.onAction { [weak self] in self?.runNASGoogle() }
        card.addRow(hstack([iconTile("icloud.and.arrow.up", size: 28), t, flexibleSpacer(), nasGoogle.button], spacing: 10))
        card.addRow(captionLabel(L("NAS 自己上传、下载一个 512 MB 的随机文件，不经过这台 Mac；测完彻底删除，不进回收站，也不碰你的资料。",
                                   "The NAS itself uploads and downloads a 512 MB random file, without this Mac in between, then deletes it for good (not left in Trash). Your files are never touched."), maxWidth: nil))
        nasRemotePopup.controlSize = .small
        nasRemotePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nasRemotePopup.setAccessibilityLabel(L("Google 账号", "Google account"))
        card.addRow(hstack([nasRemotePopup, flexibleSpacer()], spacing: 8))
        nasGoogle.add(to: card)
        nasGoogle.action = { [weak self] in (self?.view.window?.contentViewController as? RootSplitVC)?.selectSection(.settings) }
        return card
    }

    private func nasDiskCard() -> NSView {
        let card = CardBox(title: nil)
        let t = makeLabel(L("NAS 的硬盘", "The NAS's disks")); t.font = .systemFont(ofSize: 14, weight: .semibold)
        nasDisk.button.onAction { [weak self] in self?.runNASDisk() }
        card.addRow(hstack([iconTile("internaldrive", size: 28), t, flexibleSpacer(), nasDisk.button], spacing: 10))
        card.addRow(captionLabel(L("在 NAS 的文件夹里写一个 1 GB 的临时文件再读回来，测完删掉。网线再快，也快不过硬盘。",
                                   "Writes a 1 GB temporary file in a NAS folder, reads it back and deletes it. However fast the cable is, the disks set the limit."), maxWidth: nil))
        nasRootPopup.controlSize = .small
        nasRootPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nasRootPopup.setAccessibilityLabel(L("NAS 文件夹", "NAS folder"))
        card.addRow(hstack([nasRootPopup, flexibleSpacer()], spacing: 8))
        nasDisk.add(to: card)
        return card
    }

    private func setItems(_ p: NSPopUpButton, _ items: [(title: String, value: String)]) {
        guard p.itemArray.map({ $0.representedObject as? String ?? "" }) != items.map(\.value) || p.itemTitles != items.map(\.title) else { return }
        let was = p.selectedItem?.representedObject as? String
        p.removeAllItems()
        for i in items {
            let m = NSMenuItem(title: i.title, action: nil, keyEquivalent: ""); m.representedObject = i.value
            p.menu?.addItem(m)
        }
        if let k = items.firstIndex(where: { $0.value == was }) { p.selectItem(at: k) }
    }

    private func refreshNASTests() {
        guard isViewLoaded, NASLink.shared.isOffered else { return }      // its cards aren't built without a NAS
        let link = NASLink.shared
        let drives = link.remotes.filter { $0.type == "drive" || isTestDataDir }
        setItems(nasRemotePopup, drives.map { r in (r.account.flatMap { $0.isEmpty ? nil : $0 } ?? r.name, r.name) })
        setItems(nasRootPopup, (link.status?.roots ?? []).map { ($0, $0) })
        nasRemotePopup.superview?.isHidden = !link.isPaired || drives.count < 2
        nasRootPopup.superview?.isHidden = !link.isPaired || (link.status?.roots.count ?? 0) < 2
        let free = link.isReachable && !nasTests.running && !lan.running && !allRunning && !link.isDemo
        let g = nasTests.results[.google], d = nasTests.results[.disk]
        let bits = FlowFormat.bits
        nasGoogle.show(nasTests.google, enabled: free && !drives.isEmpty,
                       numbers: g.flatMap { r in r.downBps.flatMap { dn in r.upBps.map { L("下载 ", "↓ ") + FlowFormat.rate(dn, bits: bits) + L("   上传 ", "   ↑ ") + FlowFormat.rate($0, bits: bits) } } }, at: g?.at,
                       missing: !link.isPaired ? L("先在「设置 → Gigaferry NAS」里配对 NAS。", "Pair a NAS first in Settings → Gigaferry NAS.")
                           : link.remotesLoaded && drives.isEmpty ? L("NAS 上还没有 Google 账号，先从这台 Mac 发送一个过去。", "The NAS has no Google account yet. Send one over from this Mac first.") : nil,
                       actionTitle: link.isPaired ? L("去发送…", "Send one…") : L("去配对…", "Pair…"))
        nasDisk.show(nasTests.disk, enabled: free,
                     numbers: d.flatMap { r in r.readBps.flatMap { rd in r.writeBps.map { L("写 ", "write ") + FlowFormat.rate($0, bits: bits) + L("   读 ", "   read ") + FlowFormat.rate(rd, bits: bits) } } }, at: d?.at,
                     note: d.map(SpeedVerdict.readIsCached) == true ? L("读的数字多半来自 NAS 的内存缓存，不代表硬盘；下面的估算按写入速度算。", "The read number most likely comes from the NAS's memory, not its disks; the estimates below use the write speed.") : nil,
                     missing: !link.isPaired ? L("先在「设置 → Gigaferry NAS」里配对 NAS。", "Pair a NAS first in Settings → Gigaferry NAS.") : nil, actionTitle: nil)
        allButton.isEnabled = free && engine.activeJob == nil && !tester.running
        allButton.setTitle(allRunning ? L("正在测…", "Testing…") : L("全部测一遍", "Run all tests"))
        refreshVerdict()
    }

    private func runNASGoogle() {
        guard let r = nasRemotePopup.selectedItem?.representedObject as? String else { return }
        Task { await nasTests.run(.google, remote: r) }
    }
    private func runNASDisk() {
        let root = nasRootPopup.selectedItem?.representedObject as? String
        Task { await nasTests.run(.disk, root: root) }
    }

    /// One after the other: they share the same lines, so two at once would measure each other
    private func runAll() {
        guard !allRunning else { return }
        allRunning = true
        refreshNASTests(); refreshLAN()
        Task { @MainActor in
            await lan.run()
            await nasTests.run(.disk, root: nasRootPopup.selectedItem?.representedObject as? String)
            if let r = nasRemotePopup.selectedItem?.representedObject as? String { await nasTests.run(.google, remote: r) }
            if let r = engine.remotes[safe: targetPopup.indexOfSelectedItem], engine.activeJob == nil {
                await engine.runSpeedTest(tester, remoteName: r.name, includeDownload: downloadCheck.state == .on)
            }
            allRunning = false
            refreshNASTests(); refreshLAN()
        }
    }

    // MARK: Verdict

    /// The three things a NAS is used for, each limited by its slowest stretch. Only from measured numbers.
    private func refreshVerdict() {
        let route = NASRoutes.shared.active
        let sameRoute = lan.phase == .done && (lan.address == nil || lan.address == NASLink.shared.pairing?.address)
        let netUp = route?.up ?? (sameRoute ? lan.upBps : nil), netDown = route?.down ?? (sameRoute ? lan.downBps : nil)
        let disk = nasTests.results[.disk], cloud = nasTests.results[.google]
        let diskRead = disk.flatMap(SpeedVerdict.honestRead)
        let rows: [(String, String, SpeedVerdict.Line?, Bool)] = [
            ("sdcard", L("素材从这台 Mac 进 NAS", "Footage from this Mac to the NAS"), SpeedVerdict.slowest([(.network, netUp), (.disk, disk?.writeBps)]), false),
            ("icloud.and.arrow.up", L("NAS 备份到 Google Drive", "NAS backup to Google Drive"), SpeedVerdict.slowest([(.internet, cloud?.upBps), (.disk, diskRead)]), true),
            ("film", L("直接打开 NAS 上的素材剪辑", "Editing footage straight from the NAS"), SpeedVerdict.slowest([(.network, netDown), (.disk, diskRead)]), false),
        ]
        let bits = FlowFormat.bits
        let sig = rows.map { "\($0.2.map { "\(Int($0.bps / 1e5))\($0.slowest)" } ?? "-")" }.joined(separator: "|") + "|\(bits)|\(NASLink.shared.isPaired)"
        guard sig != verdictSig else { return }
        verdictSig = sig
        verdictCard.stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        verdictCard.isHidden = !NASLink.shared.isPaired || rows.allSatisfy { $0.2 == nil }
        guard !verdictCard.isHidden else { return }
        let title = makeLabel(L("实际会有多快", "What to expect")); title.font = .systemFont(ofSize: 14, weight: .semibold)
        verdictCard.addRow(title)
        for (i, r) in rows.enumerated() {
            if i > 0 { verdictCard.addDivider() }
            let value = makeLabel(r.2.map { "≈ " + FlowFormat.short($0.bps, bits: bits) } ?? "—", color: r.2 == nil ? .tertiaryLabelColor : Theme.accent)
            value.font = Typo.number(15, .semibold)
            var text = L("还差几段没测，测完就能算出来。", "Some stretches haven't been tested yet.")
            if let l = r.2 {
                text = L("最慢的一段：\(SpeedVerdict.name(l.slowest))。", "Held back by \(SpeedVerdict.name(l.slowest)). ")
                    + (i == 2 ? L("大约够 \(max(1, Int(l.bps / 25e6))) 路 200 Mbps 的素材同时播放。", "Enough for about \(max(1, Int(l.bps / 25e6))) streams of 200 Mbps footage at once.") : SpeedVerdict.perTB(l.bps, toGoogle: r.3))
            }
            let icon = iconTile(r.0, tint: .secondaryLabelColor, size: 28)
            let row = captionedRow(title: r.1, caption: text, control: value)
            verdictCard.addRow(hstack([icon, row], spacing: 10, alignment: .centerY))
        }
        verdictCard.addRow(captionLabel(L("按测到的数字估算，没算储存卡和读卡器本身的速度，也没算很多小文件的额外时间。", "Estimated from the measured numbers; the card and reader's own speed and the extra time for many small files aren't included."),
                                        maxWidth: nil, color: .tertiaryLabelColor))
    }

    private func syncTargets() {
        let current = targetPopup.titleOfSelectedItem
        targetPopup.removeAllItems()
        targetPopup.addItems(withTitles: engine.remotes.map { "\($0.name) · \($0.typeLabel)" })
        if let current, targetPopup.itemTitles.contains(current) { targetPopup.selectItem(withTitle: current) }
        else if let d = engine.defaultDestRemote.map(RemoteSpec.base), let i = engine.remotes.firstIndex(where: { $0.name == d }) { targetPopup.selectItem(at: i) }
        runButton.isEnabled = !engine.remotes.isEmpty && engine.ready && !tester.running && engine.activeJob == nil
        runButton.toolTip = engine.activeJob != nil ? L("正在传输。先暂停队列再测速（测速要独占网络才准）。", "A transfer is running. Pause the queue to test (the test needs the line to itself).") : nil
        if engine.activeJob != nil && !tester.running {
            statusLabel.stringValue = L("正在传输，先暂停队列再测速。", "A transfer is running — pause the queue to test.")
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.isHidden = false
            showingBusyNote = true
        } else if !tester.running && tester.error == nil && showingBusyNote {
            statusLabel.stringValue = ""; statusLabel.isHidden = true
            showingBusyNote = false
        }
    }

    private func run() {
        guard let r = engine.remotes[safe: targetPopup.indexOfSelectedItem] else { return }
        Task { await engine.runSpeedTest(tester, remoteName: r.name, includeDownload: downloadCheck.state == .on) }
    }

    private func refreshResults() {
        showingBusyNote = false
        statusLabel.stringValue = tester.running ? tester.phaseText : (tester.error.map { "✕ " + $0 } ?? "")
        statusLabel.textColor = tester.error != nil && !tester.running ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = statusLabel.stringValue.isEmpty
        runButton.isEnabled = !tester.running && !engine.remotes.isEmpty && engine.activeJob == nil
        runButton.setTitle(tester.running ? L("测速中…", "Testing…") : L("开始测速", "Start test"))

        resultBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard tester.phase == .done, let res = tester.result else {
            googleNumbers.isHidden = true
            return
        }
        googleNumbers.isHidden = false
        googleNumbers.textColor = Theme.accent
        googleNumbers.stringValue = L("上传 ", "↑ ") + String(format: "%.1f MB/s", res.uploadMBps)
            + (downloadCheck.state == .on ? L("   下载 ", "   ↓ ") + String(format: "%.1f MB/s", res.downloadMBps) : "")

        let header = sectionHeader(L("实测结果", "Results"), detail: Format.relative(res.ranAt))
        resultBox.addArrangedSubview(header); pinWidth(header, to: resultBox)
        let card = CardBox(title: nil)
        func mv(_ t: String, _ v: String, _ d: String, accent: Bool = false) -> NSStackView {
            let val = makeLabel(v, color: accent ? Theme.accent : .labelColor, mono: true)
            let det = makeLabel(d, color: .secondaryLabelColor); det.font = Typo.caption
            return metricBlock(title: t, value: val, detail: det)
        }
        var blocks = [mv(L("上传", "Upload"), String(format: "%.1f MB/s", res.uploadMBps), String(format: "≈ %.0f Mbps", res.uploadMBps * 8), accent: true)]
        if downloadCheck.state == .on { blocks.append(mv(L("下载", "Download"), String(format: "%.1f MB/s", res.downloadMBps), String(format: "≈ %.0f Mbps", res.downloadMBps * 8))) }
        let gbPerHour = res.uploadMBps * 3600 / 1000
        blocks.append(mv(L("一小时大约能传", "Per hour, roughly"), String(format: "%.0f GB", gbPerHour), L("按上传速度估算", "at the upload speed")))
        let row = hstack(blocks, spacing: 40, alignment: .top)
        card.addRow(hstack([row, flexibleSpacer()]))
        resultBox.addArrangedSubview(card); pinWidth(card, to: resultBox)

        let apply = CFButton(L("应用推荐设置", "Apply recommended"), style: .primary, symbol: "wand.and.stars") { [weak self] in
            if let s = self?.tester.recommendedSettings { self?.engine.applyRecommended(s) }
        }
        let recHeader = sectionHeader(L("推荐参数", "Recommended settings"), detail: L("只是建议，可到「上传设置」微调", "suggestions — fine-tune in Settings"), trailing: [apply])
        resultBox.addArrangedSubview(recHeader); pinWidth(recHeader, to: resultBox)
        resultBox.setCustomSpacing(12, after: recHeader)
        let rec = CardBox(title: nil)
        for (i, r) in tester.recommendations.enumerated() {
            if i > 0 { rec.addDivider() }
            let value = makeLabel(r.value, color: Theme.accent, mono: true); value.font = Typo.number(14, .semibold)
            rec.addRow(captionedRow(title: r.title, caption: r.reason, control: value))
        }
        resultBox.addArrangedSubview(rec); pinWidth(rec, to: resultBox)
    }

    // Self-test hooks
    var testRouteCard: NASRouteCard { routeCard }
    var testTestsSection: NSView { testsSection }
    var testVerdictShown: Bool { !verdictCard.isHidden }
    var testTopology: FlowTopologyView { topology }
    var testLinkKeys: [String] { linkOrder }
    var testRelayBanners: Int { relayBox.arrangedSubviews.count }
    func testSetCompact(_ on: Bool) { presetSeg.selectedSegment = on ? 1 : 0; applyPreset(animated: false) }
}

/// One path: name · sparkline · speed now · against its capacity · jobs
@MainActor
final class FlowLinkRow: NSView {
    let key: String
    private let dot = NSView()
    private let name = makeLabel("")
    private let spark = SparklineView()
    private let now = makeLabel("—")
    private let cap = makeLabel("", color: .tertiaryLabelColor)
    private let jobs = makeLabel("", color: .tertiaryLabelColor)
    var compact = false { didSet { cap.isHidden = compact; jobs.isHidden = compact } }

    init(key: String) {
        self.key = key
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        name.font = .systemFont(ofSize: 12.5, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(255), for: .horizontal)   // before the spacer gives way
        now.font = Typo.number(13, .semibold); now.alignment = .right
        cap.font = Typo.number(11); cap.alignment = .right
        jobs.font = Typo.caption; jobs.alignment = .right
        spark.points = 90
        let row = hstack([dot, name, flexibleSpacer(), spark, now, cap, jobs], spacing: 10, alignment: .centerY)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            spark.widthAnchor.constraint(equalToConstant: 120), spark.heightAnchor.constraint(equalToConstant: 22),
            now.widthAnchor.constraint(equalToConstant: 88),
            cap.widthAnchor.constraint(equalToConstant: 112),
            jobs.widthAnchor.constraint(equalToConstant: 52),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(name n: String, link: FlowLink, history: [Double], capacity: Double?, bits: Bool) {
        name.stringValue = n
        let relay = link.via != nil
        let tint = relay ? Theme.warning : Theme.accent
        spark.tint = tint
        spark.values = history
        let active = link.bps > 0
        now.stringValue = active ? FlowFormat.rate(link.bps, bits: bits) : "—"
        now.textColor = active ? tint : .tertiaryLabelColor
        now.toolTip = active ? FlowFormat.other(link.bps, bits: bits) : nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.dot.layer?.backgroundColor = (active ? tint : NSColor.tertiaryLabelColor).cgColor
        }
        if let c = capacity, c > 0 {
            cap.stringValue = active ? L("容量的 \(Int(min(999, link.bps / c * 100)))%", "\(Int(min(999, link.bps / c * 100)))% of capacity")
                                     : L("容量 ", "capacity ") + FlowFormat.rate(c, bits: bits)
            cap.toolTip = L("容量 = 最近一次测速：", "Capacity = latest speed test: ") + FlowFormat.rate(c, bits: bits)
        } else {
            cap.stringValue = active ? L("未测速", "not tested") : ""
            cap.toolTip = L("测一次速，这里就会显示这条路径用了多少容量。", "Run a speed test to see how much of this path's capacity is in use.")
        }
        jobs.stringValue = link.jobs == 1 ? L("1 个任务", "1 task") : link.jobs > 1 ? L("\(link.jobs) 个任务", "\(link.jobs) tasks") : ""
    }
}

/// Button, progress, numbers and status of a test the NAS runs itself
@MainActor
final class NASTestRows {
    let button = CFButton(L("开始测速", "Start test"), style: .secondary, size: .small, symbol: "play.fill")
    private let bar = GradientProgressBar()
    private let numbers = makeLabel("")
    private let status = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private let link = CFButton("", style: .plain, size: .small)
    private var linkRow: NSView!
    var action: (() -> Void)?

    func add(to card: CardBox) {
        bar.barHeight = 5
        numbers.font = Typo.number(13, .semibold); numbers.textColor = Theme.accent
        status.font = Typo.caption
        link.onAction { [weak self] in self?.action?() }
        linkRow = flushRow(left: link)
        for v in [bar, numbers, status, linkRow!] as [NSView] { card.addRow(v) }
    }

    func show(_ s: NASSpeedTests.Run, enabled: Bool, numbers n: String?, at: Date?, note: String? = nil, missing: String?, actionTitle: String?) {
        button.isEnabled = enabled
        button.setTitle(s.running ? L("测速中…", "Testing…") : L("开始测速", "Start test"))
        bar.isHidden = !s.running
        bar.progress = s.fraction
        numbers.stringValue = s.running ? "" : n ?? ""
        numbers.isHidden = numbers.stringValue.isEmpty
        var text = "", color = NSColor.secondaryLabelColor
        if let m = missing { text = m }
        else if s.running {
            switch s.phase {
            case "upload": text = L("NAS 正在上传…", "The NAS is uploading…")
            case "download": text = L("NAS 正在下载…", "The NAS is downloading…")
            case "write": text = L("正在写入…", "Writing…")
            case "read": text = L("正在读回…", "Reading back…")
            case "cleanup": text = L("正在删除测试文件…", "Deleting the test file…")
            default: text = L("正在准备…", "Getting ready…")
            }
            if s.bps > 0 { text += "  " + FlowFormat.rate(s.bps) }
        } else if let e = s.error { text = "✕ " + e; color = .systemRed }
        else if let at { text = L("上次测速：", "Last tested ") + Format.relative(at) + (note.map { "\n" + $0 } ?? "") }
        status.stringValue = text; status.textColor = color
        status.isHidden = text.isEmpty
        link.setTitle(actionTitle ?? "")
        linkRow.isHidden = missing == nil || actionTitle == nil || action == nil
    }
}
