import AppKit
import Combine

/// Settings → "Gigaferry NAS": pair this Mac with the NAS server, see whether it's reachable, hand over Google accounts.
/// The card rebuilds itself only when what it shows changes (pairing, reachability, account lists); the address and
/// code fields are kept across rebuilds so typing is never lost.
@MainActor
final class NASSettingsCard: CardBox {
    private let engine: QueueEngine
    private let link = NASLink.shared
    private var subs = Set<AnyCancellable>()
    private var signature = ""

    private let addressField = NSTextField()
    private let codeField = NSTextField()
    private let formStatus = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private let actionStatus = makeLabel("", color: .secondaryLabelColor, multiline: true)
    private var connectButton: CFButton!
    private var connecting = false
    /// A remote being sent right now (its row shows a spinner-like label)
    private var sending: String?

    init(engine: QueueEngine) {
        self.engine = engine
        super.init(title: nil)
        addressField.placeholderString = "http://192.168.1.20:8686"
        addressField.stringValue = link.lastAddress.isEmpty ? "" : link.lastAddress
        addressField.font = Typo.number(13)
        addressField.setAccessibilityLabel(L("NAS 地址", "NAS address"))
        addressField.widthAnchor.constraint(equalToConstant: 250).isActive = true
        codeField.placeholderString = "ABCD2345"
        codeField.font = Typo.metric(15)
        codeField.alignment = .center
        codeField.setAccessibilityLabel(L("配对码", "Pairing code"))
        codeField.widthAnchor.constraint(equalToConstant: 150).isActive = true
        for l in [formStatus, actionStatus] { l.font = Typo.caption }
        connectButton = CFButton(L("连接", "Connect"), style: .primary, size: .small, symbol: "link") { [weak self] in self?.connect() }
        codeField.onAction { [weak self] in self?.connect() }   // Return in the code field
        rebuild()
        link.changes.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
        NASRoutes.shared.changes.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
        engine.uiChange.sink { [weak self] in self?.rebuildIfNeeded() }.store(in: &subs)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func currentSignature() -> String {
        guard link.isPaired else { return "unpaired" }
        let reach: String
        switch link.reach {
        case .ok: reach = "ok"
        case .unknown: reach = "?"
        case .unauthorized: reach = "401"
        case .unreachable(let m): reach = "x" + m
        }
        let accounts = engine.googleAccounts.map { $0.name + "=" + (engine.accountEmail(for: $0.name) ?? "") }.joined(separator: ",")
        let onNAS = link.remotes.map { $0.name + "=" + ($0.account ?? "") }.joined(separator: ",")
        return "paired|\(link.hostname)|\(link.status?.version ?? link.pairing?.version ?? "")|\(reach)|\(accounts)|\(onNAS)|\(link.remotesLoaded)|\(sending ?? "")|\(link.pairing?.address ?? "")|\(NASRoutes.shared.active?.title ?? "")|\(NASRoutes.shared.routes.count)|"
            + MacPlanRunner.shared.summaryLines.joined(separator: "|")
    }

    private func rebuildIfNeeded() {
        guard currentSignature() != signature else { return }
        rebuild()
    }

    private func rebuild() {
        signature = currentSignature()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let title = makeLabel("Gigaferry NAS")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        addRow(hstack([title, flexibleSpacer(), statePill()], spacing: 8))
        if link.isPaired { buildPaired() } else { buildUnpaired() }
    }

    private func statePill() -> Pill {
        guard link.isPaired else { return Pill(L("未配对", "Not paired"), tint: .secondaryLabelColor) }
        switch link.reach {
        case .ok: return Pill(L("已连接", "Connected"), tint: .systemGreen, symbol: "checkmark")
        case .unknown: return Pill(L("连接中…", "Connecting…"), tint: .secondaryLabelColor)
        case .unreachable: return Pill(L("连不上", "Not reachable"), tint: .systemOrange, symbol: "wifi.slash")
        case .unauthorized: return Pill(L("需要重新配对", "Pair again"), tint: .systemRed, symbol: "exclamationmark")
        }
    }

    // MARK: Not paired

    private func buildUnpaired() {
        addRow(captionLabel(L("Gigaferry NAS 装在你的 NAS 上（Docker），直接在 Google Drive 和 NAS 之间搬文件，不经过这台 Mac。配对一次，就能在「浏览网盘」里右键「下载到 NAS…」，并在传输页看到 NAS 的队列。",
                              "Gigaferry NAS runs on your NAS (in Docker) and moves files between Google Drive and the NAS directly — they don't pass through this Mac. Pair once to use “Download to NAS…” in Browse and to see the NAS queue on the Transfers page."),
                            maxWidth: 640))
        addDivider()
        addRow(captionedRow(title: L("NAS 地址", "NAS address"),
                            caption: L("NAS 的 IP 地址加端口 8686，和在浏览器里打开 NAS 页面用的地址一样。", "The NAS's IP address and port 8686 — the same address you open the NAS page with in a browser."),
                            control: addressField))
        addDivider()
        addRow(captionedRow(title: L("配对码", "Pairing code"),
                            caption: L("打开 NAS 网页 → 设置 → 配对 Mac，把显示的 8 位配对码输入这里。配对码 10 分钟内有效，只能用一次。",
                                       "Open the NAS page → Settings → Pair a Mac, and type the 8-character code shown there. It works once, within 10 minutes."),
                            control: codeField))
        let open = CFButton(L("打开 NAS 网页", "Open NAS page"), style: .plain, size: .small, symbol: "safari") { [weak self] in
            guard let self else { return }
            guard let u = NASAddress.normalize(self.addressField.stringValue) else { self.setForm(NASError.badAddress.localizedDescription, .systemRed); return }
            NSWorkspace.shared.open(u)
        }
        formStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectButton.isEnabled = !connecting
        addRow(hstack([formStatus, flexibleSpacer(), open, connectButton], spacing: 8, alignment: .centerY))
    }

    private func setForm(_ text: String, _ color: NSColor = .secondaryLabelColor) {
        formStatus.stringValue = text
        formStatus.textColor = color
    }

    private func connect() {
        guard !connecting, !link.isPaired else { return }
        let address = addressField.stringValue, code = codeField.stringValue
        guard NASAddress.normalize(address) != nil else { setForm(NASError.badAddress.localizedDescription, .systemRed); window?.makeFirstResponder(addressField); return }
        guard NASAddress.normalizeCode(code) != nil else { setForm(NASError.badCode.localizedDescription, .systemRed); window?.makeFirstResponder(codeField); return }
        connecting = true
        connectButton.isEnabled = false
        setForm(L("正在连接 NAS…", "Connecting to the NAS…"))
        Task { @MainActor in
            defer { self.connecting = false; self.connectButton.isEnabled = true }
            do {
                try await self.link.pair(address: address, code: code) { [weak self] in
                    self?.setForm(L("macOS 正在问 Gigaferry 能不能访问本地网络。点「允许」，这里会自动继续。",
                                    "macOS is asking whether Gigaferry may use the local network. Click Allow — this continues by itself."), .systemOrange)
                }
                self.codeField.stringValue = ""
                self.setForm("")
                self.rebuild()
                self.setAction(L("已配对。下一步：把 Google 账号发送到 NAS，NAS 才能替你从 Google Drive 下载。",
                                 "Paired. Next: send a Google account to the NAS so it can download from Google Drive for you."), Theme.accent)
            } catch {
                self.setForm(Self.pairFailure(error), .systemRed)
            }
        }
    }

    /// Plain-language reason a pairing didn't work
    static func pairFailure(_ error: Error) -> String {
        guard let e = error as? NASError else { return error.localizedDescription }
        switch e {
        case .unauthorized, .server(code: _, message: _, status: 401), .server(code: _, message: _, status: 403), .server(code: _, message: _, status: 404):
            return L("配对码不对或已过期。在 NAS 网页上重新生成一个，再试一次。", "That code is wrong or has expired. Make a new one on the NAS page and try again.")
        case .server(code: _, message: let m, status: 429):
            return m.isEmpty ? L("试错太多次，请等 5 分钟再试。", "Too many tries. Wait 5 minutes and try again.") : m
        default:
            return e.localizedDescription
        }
    }

    // MARK: Paired

    private func buildPaired() {
        let icon = iconTile("server.rack", tint: link.isReachable ? Theme.accent : .secondaryLabelColor, size: 34)
        let name = makeLabel(link.hostname); name.font = Typo.rowTitle
        var line1: [String] = []
        if let a = link.pairing?.address { line1.append(a) }
        if let v = link.status?.version ?? link.pairing?.version, !v.isEmpty { line1.append("NAS " + v) }
        let detail = makeLabel(line1.joined(separator: "  ·  "), color: .secondaryLabelColor)
        detail.font = Typo.number(11.5)
        var views: [NSView] = [name, detail]
        if let p = link.pairing {
            let since = Format.relative(p.pairedAt)
            let mine = makeLabel(L("这台 Mac 以「\(p.deviceName)」配对 · \(since)", "Paired as “\(p.deviceName)” · \(since)"), color: .tertiaryLabelColor)
            mine.font = Typo.caption
            views.append(mine)
        }
        for v in views.compactMap({ $0 as? NSTextField }) {
            v.lineBreakMode = .byTruncatingTail
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let col = vstack(views, spacing: 2)
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let open = CFButton(L("在浏览器中打开", "Open in browser"), style: .secondary, size: .small, symbol: "safari") { [weak self] in self?.link.openInBrowser() }
        let disconnect = CFButton(L("断开…", "Disconnect…"), style: .secondary, size: .small) { [weak self] in self?.confirmDisconnect() }
        addRow(hstack([icon, col, flexibleSpacer(), open, disconnect], spacing: 10, alignment: .centerY))

        switch link.reach {
        case .unauthorized:
            let again = CFButton(L("重新配对", "Pair again"), style: .primary, size: .small) { [weak self] in
                guard let self else { return }
                self.addressField.stringValue = self.link.pairing?.address ?? self.addressField.stringValue
                self.link.disconnect()
            }
            addRow(hstack([captionLabel(NASError.unauthorized.localizedDescription, maxWidth: 520, color: .systemRed), flexibleSpacer(), again],
                          spacing: 8, alignment: .centerY))
        case .unreachable(let m):
            addRow(captionLabel(L("现在连不上：\(m) Gigaferry 会自动重试。", "Not reachable right now: \(m) Gigaferry keeps trying."), maxWidth: 640, color: .systemOrange))
        default: break
        }

        if let r = NASRoutes.shared.active {
            let n = NASRoutes.shared.routes.filter(\.isUp).count
            let go = CFButton(L("线路和测速…", "Routes and speed tests…"), style: .plain, size: .small) { [weak self] in
                (self?.window?.contentViewController as? RootSplitVC)?.selectSection(.speedtest)
            }
            let l = makeLabel(L("现在走：", "Connected over: ") + r.title + (n > 1 ? L("（共 \(n) 条线路可用）", " (\(n) routes available)") : ""), color: .secondaryLabelColor)
            l.font = Typo.caption
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addRow(hstack([symbolView(r.symbol, color: .secondaryLabelColor, size: 12)!, l, flexibleSpacer(), go], spacing: 8, alignment: .centerY))
        }
        addDivider()
        let t = makeLabel(L("NAS 上的 Google 账号", "Google accounts on the NAS")); t.font = Typo.rowTitle
        addRow(vstack([t, captionLabel(L("NAS 要用自己的 Google 登录才能替你下载。「发送到 NAS」会把这台 Mac 上这个账号的登录复制一份给 NAS（通过你的局域网，只存在 NAS 上）。这台 Mac 照常保持登录；不想让 NAS 用了，在 NAS 网页的「账号」里移除即可。",
                                                 "The NAS needs its own Google sign-in to download for you. “Send to NAS” copies this Mac's sign-in for that account to the NAS (over your network; stored only on the NAS). This Mac stays signed in. To stop the NAS using it, remove the account on the NAS page (Accounts)."),
                                               maxWidth: 640)], spacing: 3))
        let accounts = engine.googleAccounts
        if accounts.isEmpty {
            addRow(captionLabel(L("这台 Mac 还没有连接 Google Drive。可以先在这里连接，或者直接在 NAS 网页的「账号」里登录。",
                                  "This Mac isn't connected to Google Drive yet. Connect it here first, or sign in on the NAS page (Accounts)."), maxWidth: 640))
        }
        for r in accounts { addRow(accountRow(r)) }
        // Backup plans the NAS gave this Mac (iCloud Drive / Mac folders), MacPlans.swift
        let plans = MacPlanRunner.shared.summaryLines
        if !plans.isEmpty {
            addRow(captionLabel(L("这台 Mac 替 NAS 跑的备份计划（在 NAS 网页的「备份计划」里修改）：", "Backup plans this Mac runs for the NAS (change them on the NAS page, Backup plans):")
                                + "\n" + plans.map { "· " + $0 }.joined(separator: "\n"), maxWidth: 640))
        }
        actionStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actionStatus.isHidden = actionStatus.stringValue.isEmpty
        addRow(actionStatus)
    }

    private func accountRow(_ r: Remote) -> NSView {
        let display = engine.displayName(forRemote: r.name)
        let name = makeLabel(display); name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var sub: [String] = []
        if let e = engine.accountEmail(for: r.name), e != display { sub.append(e) }
        if r.name != display { sub.append(r.name) }
        let subLabel = makeLabel(sub.joined(separator: " · "), color: .tertiaryLabelColor); subLabel.font = Typo.caption
        subLabel.isHidden = sub.isEmpty
        let col = vstack([name, subLabel], spacing: 2)
        col.setContentHuggingPriority(.defaultLow, for: .horizontal)
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var trailing: [NSView] = []
        let onNAS = link.nasRemote(forMac: r.name) != nil
        if sending == r.name {
            let l = makeLabel(L("正在发送…", "Sending…"), color: .secondaryLabelColor); l.font = Typo.caption
            trailing.append(l)
        } else if onNAS {
            trailing.append(Pill(L("已在 NAS 上", "On the NAS"), tint: .systemGreen, symbol: "checkmark"))
            let again = CFButton(L("再次发送…", "Send again…"), style: .plain, size: .small) { [weak self] in self?.send(r.name) }
            again.toolTip = L("NAS 上的登录过期时用：把这台 Mac 上最新的登录再发一次。", "If the NAS's sign-in expired: sends this Mac's current sign-in again.")
            trailing.append(again)
        } else {
            let b = CFButton(L("发送到 NAS…", "Send to NAS…"), style: .secondary, size: .small, symbol: "arrow.up.forward.app") { [weak self] in self?.send(r.name) }
            b.isEnabled = link.isReachable
            trailing.append(b)
        }
        return hstack([iconTile("person.crop.circle", tint: .secondaryLabelColor, size: 28), col, flexibleSpacer()] + trailing, spacing: 10, alignment: .centerY)
    }

    private func setAction(_ text: String, _ color: NSColor = .secondaryLabelColor) {
        actionStatus.stringValue = text
        actionStatus.textColor = color
        actionStatus.isHidden = text.isEmpty
    }

    private func send(_ remote: String) {
        guard let w = window else { return }
        NASAccountUI.confirmSend(engine: engine, remote: remote, window: w) { [weak self] ok in
            guard let self, ok else { return }
            self.sending = remote
            self.rebuild()
            Task { @MainActor in
                do {
                    _ = try await self.link.sendAccount(remote: remote)
                    self.sending = nil
                    self.rebuild()
                    self.setAction(L("✓ 已发送「\(self.engine.displayName(forRemote: remote))」。现在可以在「浏览网盘」里右键「下载到 NAS…」。",
                                     "✓ Sent “\(self.engine.displayName(forRemote: remote))”. You can now right-click in Browse → Download to NAS…"), .systemGreen)
                } catch {
                    self.sending = nil
                    self.rebuild()
                    self.setAction(L("发送失败：", "Couldn't send: ") + error.localizedDescription, .systemRed)
                }
            }
        }
    }

    private func confirmDisconnect() {
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = L("断开和「\(link.hostname)」的配对？", "Disconnect from “\(link.hostname)”?")
        a.informativeText = L("这台 Mac 会忘掉配对凭据，并从 NAS 的「已配对的 Mac」里移除自己（NAS 连得上时）；传输页不再显示 NAS 队列。NAS 上的任务会继续运行，已发送的 Google 账号也会留在 NAS 上（在 NAS 网页的「账号」里移除）。",
                              "This Mac forgets its pairing token and removes itself from the NAS's Paired Macs (when the NAS can be reached); the Transfers page stops showing the NAS queue. Tasks on the NAS keep running, and Google accounts you sent stay there (remove them on the NAS page under Accounts).")
        a.addButton(withTitle: L("取消", "Cancel"))
        a.addButton(withTitle: L("断开", "Disconnect"))
        a.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                guard r == .alertSecondButtonReturn, let self else { return }
                self.addressField.stringValue = self.link.pairing?.address ?? ""
                self.link.disconnect()
                self.setAction("")
            }
        }
    }

    // MARK: Self-test hooks

    var testIsPairedLayout: Bool { signature != "unpaired" }
    func testFill(address: String, code: String) { addressField.stringValue = address; codeField.stringValue = code }
    var testFormStatus: String { formStatus.stringValue }
}

/// "Send this Google account to the NAS": the confirmation (shared by Settings and the Download to NAS sheet)
@MainActor
enum NASAccountUI {
    static func confirmSend(engine: QueueEngine, remote: String, window: NSWindow, completion: @escaping (Bool) -> Void) {
        let link = NASLink.shared
        let who = engine.displayName(forRemote: remote)
        let a = NSAlert()
        a.messageText = L("把「\(who)」的 Google 登录发送到 NAS？", "Send the Google sign-in for “\(who)” to the NAS?")
        var text = L("这会把这台 Mac 上这个账号的 Google 登录复制一份给「\(link.hostname)」，NAS 之后就能自己从 Google Drive 下载，不用这台 Mac 开着。登录只保存在 NAS 上（它的配置文件夹里），能访问这个账号的整个 Google Drive。这台 Mac 照常保持登录。\n\n想停用时，在 NAS 网页的「账号」里移除它。",
                     "This copies the Google sign-in for this account from this Mac to “\(link.hostname)”, so the NAS can download from Google Drive by itself — this Mac doesn't need to stay on. The sign-in is stored only on the NAS (in its config folder) and can access this account's whole Google Drive. This Mac stays signed in.\n\nTo stop it, remove the account on the NAS page (Accounts).")
        if let u = link.pairing?.url, u.scheme == "http", !NASAddress.isLocal(u) {
            text += L("\n\n⚠︎ 这个地址不在你的局域网里，而且没有加密（http）。只在你信任这条网络时发送。",
                      "\n\n⚠︎ This address isn't on your local network and the connection isn't encrypted (http). Only send it if you trust the network in between.")
            a.alertStyle = .warning
        }
        a.informativeText = text
        a.addButton(withTitle: L("发送到 NAS", "Send to NAS"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.beginSheetModal(for: window) { r in
            MainActor.assumeIsolated { completion(r == .alertFirstButtonReturn) }
        }
    }
}
