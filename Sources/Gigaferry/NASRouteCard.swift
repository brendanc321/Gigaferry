import AppKit
import Combine

/// "How this Mac reaches the NAS": every route with its adapter, delay and measured speed, which one is in use, and
/// how to wire a faster one. Rebuilt only when something it shows changes.
@MainActor
final class NASRouteCard: CardBox {
    private let manager = NASRoutes.shared
    private let link = NASLink.shared
    private let lan = LANSpeedTest.shared
    private var subs = Set<AnyCancellable>()
    private var signature = ""
    private var showHelp = false
    private var note = "", noteColor = NSColor.secondaryLabelColor
    private let modeSeg = NSSegmentedControl(labels: [L("自动选最快", "Fastest, automatically"), L("手动", "Manual")], trackingMode: .selectOne, target: nil, action: nil)

    init() {
        super.init(title: nil)
        modeSeg.controlSize = .small
        modeSeg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        modeSeg.setContentHuggingPriority(.required, for: .horizontal)
        modeSeg.setAccessibilityLabel(L("选择线路的方式", "How the route is chosen"))
        modeSeg.toolTip = L("自动：插上或拔掉网线、换 Wi-Fi 时，自动改走最快的一条。手动：一直用你选的那条。",
                            "Automatic: when a cable goes in or out or the Wi-Fi changes, Gigaferry moves to the fastest route. Manual: it stays on the one you pick.")
        modeSeg.onAction { [weak self] in guard let self else { return }; self.manager.automatic = self.modeSeg.selectedSegment == 0 }
        rebuild()
        manager.changes.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
        link.changes.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
        lan.changes.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The unit switch on the speed page
    func refreshUnits() { rebuild() }

    private func currentSignature() -> String {
        let r = manager.routes.map { "\($0.address)|\($0.title)|\($0.adapterName ?? "")|\($0.latencyMs.map(Self.delay) ?? "")|\($0.state)|\($0.down ?? 0)|\($0.up ?? 0)" }
        return ([link.pairing?.address ?? "-", "\(manager.automatic)", "\(manager.checking)", "\(showHelp)", note, "\(lan.phase)", lan.address ?? ""] + r).joined(separator: "\n")
    }
    private func rebuildIfNeeded() { if currentSignature() != signature { rebuild() } }

    private static func delay(_ ms: Double) -> String { ms < 10 ? String(format: "%.1f ms", ms) : String(format: "%.0f ms", ms) }

    private func rebuild() {
        signature = currentSignature()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let title = makeLabel(L("这台 Mac 怎么连 NAS", "How this Mac reaches the NAS")); title.font = .systemFont(ofSize: 14, weight: .semibold)
        guard link.isPaired else {
            addRow(title)
            addRow(captionLabel(L("配对 NAS 之后，这里会列出所有能走的线路（网线直连、家里的网络、VPN），自动用最快的一条。",
                                  "Once a NAS is paired, every route to it shows up here (direct cable, home network, VPN) and the fastest one is used."), maxWidth: nil))
            addHelp()
            return
        }
        modeSeg.selectedSegment = manager.automatic ? 0 : 1
        let checking = makeLabel(manager.checking ? L("正在检查…", "Checking…") : "", color: .tertiaryLabelColor); checking.font = Typo.caption
        let again = CFButton(L("重新检测", "Check again"), style: .plain, size: .small, symbol: "arrow.clockwise") { [weak self] in self?.note = ""; self?.manager.refresh() }
        again.isEnabled = !manager.checking
        addRow(hstack([title, checking, flexibleSpacer(), again, modeSeg], spacing: 10))
        if manager.routes.isEmpty {
            addRow(captionLabel(L("正在找 NAS 的地址…", "Looking for the NAS's addresses…"), maxWidth: nil, color: .tertiaryLabelColor))
        }
        for (i, r) in manager.routes.enumerated() {
            if i > 0 { addDivider() }
            addRow(row(r))
        }
        if !note.isEmpty { addRow(captionLabel(note, maxWidth: nil, color: noteColor)) }
        addHelp()
    }

    /// The last column is as wide as its widest content in this language, so the columns before it line up in every row
    private lazy var endWidth: CGFloat = {
        let use = CFButton(L("改用这条", "Use this"), style: .plain, size: .small).fittingSize.width + 26 + 4
        return ceil(max(use, Pill(L("正在用", "In use"), symbol: "checkmark").intrinsicContentSize.width))
    }()

    private func row(_ r: NASRoute) -> NSView {
        let active = r.address == link.pairing?.address
        let tint: NSColor = !r.isUp ? .tertiaryLabelColor : active ? Theme.accent : .secondaryLabelColor
        let name = makeLabel(r.title); name.font = Typo.rowTitle
        if !r.isUp { name.textColor = .secondaryLabelColor }
        var sub = [r.host]
        if let a = r.adapterName, a != r.title { sub.append(a) }
        if case .failed = r.state { sub.append(L("现在连不上", "Not reachable now")) } else if let ms = r.latencyMs { sub.append(L("延迟 ", "delay ") + Self.delay(ms)) }
        let detail = makeLabel(sub.joined(separator: "  ·  "), color: .secondaryLabelColor); detail.font = Typo.number(11.5)
        if case .failed(let why) = r.state { detail.toolTip = why }
        for l in [name, detail] { l.lineBreakMode = .byTruncatingTail; l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let col = vstack([name, detail], spacing: 2)
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var trailing: [NSView] = []
        let testing = lan.running && lan.address == r.address
        let speed = makeLabel(""); speed.font = Typo.number(12.5, .semibold)
        if testing { speed.stringValue = L("测速中…", "Testing…"); speed.textColor = Theme.accent }
        else if lan.phase == .failed, lan.address == r.address, let why = lan.error {
            speed.stringValue = "✕ " + why; speed.toolTip = why
            speed.textColor = .systemRed; speed.font = Typo.caption; speed.lineBreakMode = .byTruncatingTail
        }
        else if let d = r.down, let u = r.up {
            speed.stringValue = "↓ " + FlowFormat.short(d, bits: FlowFormat.bits) + "   ↑ " + FlowFormat.short(u, bits: FlowFormat.bits)
            speed.toolTip = L("实测，", "Measured ") + Format.relative(r.testedAt)
        } else { speed.stringValue = L("还没测速", "Not tested yet"); speed.textColor = .tertiaryLabelColor; speed.font = Typo.caption }
        speed.alignment = .right
        speed.widthAnchor.constraint(equalToConstant: 200).isActive = true      // columns line up from row to row
        trailing.append(speed)
        let test = CFButton(L("测速", "Test"), style: .secondary, size: .small) { Task { await LANSpeedTest.shared.run(over: r.address) } }
        test.isEnabled = r.isUp && !lan.running && !link.isDemo
        trailing.append(test)
        var last: [NSView] = [flexibleSpacer()]
        if active { last.append(Pill(L("正在用", "In use"), tint: r.isUp ? .systemGreen : .systemOrange, symbol: r.isUp ? "checkmark" : "exclamationmark")) }
        else {
            let use = CFButton(L("改用这条", "Use this"), style: .plain, size: .small) { [weak self] in self?.manager.use(r.address) }
            use.isEnabled = r.isUp
            last.append(use)
            let drop = CFButton("", style: .icon, size: .small, symbol: "xmark") { [weak self] in self?.manager.remove(r.address) }
            drop.toolTip = L("从列表里去掉这个地址", "Remove this address from the list")
            drop.setAccessibilityLabel(drop.toolTip)
            last.append(drop)
        }
        let end = hstack(last, spacing: 2, alignment: .centerY)
        end.widthAnchor.constraint(equalToConstant: endWidth).isActive = true
        trailing.append(end)
        return hstack([iconTile(r.symbol, tint: tint, size: 30), col, flexibleSpacer()] + trailing, spacing: 10, alignment: .centerY)
    }

    // MARK: How to wire it

    private func addHelp() {
        addDivider()
        let more = CFButton(showHelp ? L("收起接法说明", "Hide the wiring guide") : L("怎么接最快？", "What's the fastest way to connect?"), style: .plain, size: .small,
                            symbol: showHelp ? "chevron.up" : "chevron.down") { [weak self] in
            guard let self else { return }
            self.showHelp.toggle(); self.rebuild()
        }
        let another = link.isPaired ? CFButton(L("添加地址…", "Add an address…"), style: .plain, size: .small, symbol: "plus") { [weak self] in self?.askAddress() } : nil
        addRow(flushRow(left: more, right: another))
        guard showHelp else { return }
        func way(_ symbol: String, _ t: String, _ body: String, _ button: CFButton? = nil) -> NSView {
            let h = makeLabel(t); h.font = Typo.rowTitle
            let col = vstack([h, captionLabel(body, maxWidth: 640)], spacing: 3)
            col.setContentHuggingPriority(.defaultLow, for: .horizontal)
            col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return hstack([iconTile(symbol, tint: .secondaryLabelColor, size: 28), col, flexibleSpacer()] + (button.map { [$0] } ?? []), spacing: 10, alignment: .top)
        }
        let settings = CFButton(L("打开网络设置", "Open Network settings"), style: .secondary, size: .small) {
            if let u = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") { NSWorkspace.shared.open(u) }
        }
        addRow(way("cable.connector", L("网线直连：最快", "Direct cable: fastest"),
                   L("Mac 和 NAS 都有 10G 网口（或 10G 转接器）时，用一根 Cat 6A 网线把两台直接插在一起，实际大约能到 1000 MB/s，再往上就看硬盘。两边各设一个固定 IP，前三段相同、最后一段不同，例如 NAS 用 192.168.77.1、Mac 用 192.168.77.2，子网掩码 255.255.255.0，Mac 的「路由器」一栏留空。上网照常走原来的 Wi-Fi 或网线。",
                     "When both the Mac and the NAS have a 10 Gbps port (or adapter), join them with one Cat 6A cable: about 1000 MB/s in practice, after that the disks decide. Give each a fixed IP with the same first three numbers and a different last one, e.g. NAS 192.168.77.1 and Mac 192.168.77.2, subnet mask 255.255.255.0, and leave Router empty on the Mac. The internet keeps using your usual Wi-Fi or cable."),
                   settings))
        addRow(way("network", L("都接到路由器或交换机：最省事", "Both on the router or a switch: easiest"),
                   L("不用设置。速度由最慢的那个口决定：千兆口约 110 MB/s，2.5G 口约 280 MB/s。Wi-Fi 一般更慢，也不稳定。",
                     "Nothing to set up. The slowest port decides: about 110 MB/s at 1 Gbps, about 280 MB/s at 2.5 Gbps. Wi-Fi is usually slower and less steady.")))
        addRow(way("lock.shield", L("人在外面：用 Tailscale 这类组网", "Away from home: a VPN such as Tailscale"),
                   L("在 NAS 和 Mac 上都登录 Tailscale，再把 NAS 的 Tailscale 地址（100. 开头）加到这里。速度看两边的宽带。不要在路由器上把 NAS 的端口直接开放到公网。",
                     "Sign in to Tailscale on both the NAS and the Mac, then add the NAS's Tailscale address (it starts with 100.) here. Speed depends on both internet lines. Don't open the NAS's port to the internet on your router.")))
    }

    private func askAddress() {
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = L("添加 NAS 的另一个地址", "Add another address of the NAS")
        a.informativeText = L("例如网线直连的 IP，或者 Tailscale 的地址。Gigaferry 会先确认那里是同一台 NAS。", "For example the IP of a direct cable, or a Tailscale address. Gigaferry first checks that the same NAS answers there.")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        let port = link.pairing?.url?.port ?? NASAddress.defaultPort
        f.placeholderString = "192.168.77.1:\(port)"
        f.font = Typo.number(13)
        a.accessoryView = f
        a.addButton(withTitle: L("添加", "Add"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                guard r == .alertFirstButtonReturn, let self else { return }
                self.add(f.stringValue, port: port)
            }
        }
    }

    /// "192.168.77.1" gets the port already in use (the pairing form's default may differ on this NAS)
    private func add(_ raw: String, port: Int) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://"), !s.contains(":"), !s.contains("/"), !s.isEmpty { s += ":\(port)" }
        note = L("正在确认…", "Checking…"); noteColor = .secondaryLabelColor
        rebuildIfNeeded()
        Task { @MainActor in
            do { try await manager.add(s); note = "" } catch { note = error.localizedDescription; noteColor = .systemRed }
            rebuildIfNeeded()
        }
    }

    // Self-test hooks
    func testShowHelp(_ on: Bool) { showHelp = on; rebuild() }
    var testText: String {
        func texts(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
        return texts(self).joined(separator: "\n")
    }
}
