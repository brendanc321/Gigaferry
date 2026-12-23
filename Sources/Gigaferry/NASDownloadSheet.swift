import AppKit

/// Browse → right-click → "Download to NAS…": pick a folder on the NAS (its top folders first, loaded level by level,
/// New Folder), then "Download here" sends the jobs. When the NAS isn't signed in to this Google account yet, the sheet
/// offers to send it first. The last folder used is remembered.
@MainActor
final class NASDownloadSheet: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {

    static func present(from parent: NSViewController, engine: QueueEngine, spec: String, items: [RemoteEntry],
                        completion: @escaping (Result<[NASJob], Error>?) -> Void) {
        parent.presentAsSheet(NASDownloadSheet(engine: engine, spec: spec, items: items, completion: completion))
    }

    final class Node {
        let name: String
        let path: String          // absolute path on the NAS ("" for the invisible top)
        var children: [Node]? = nil
        var loading = false
        weak var parent: Node?
        init(name: String, path: String, parent: Node?) { self.name = name; self.path = path; self.parent = parent }
    }

    private let engine: QueueEngine
    private let link = NASLink.shared
    private let spec: String
    private let items: [RemoteEntry]
    private var completion: ((Result<[NASJob], Error>?) -> Void)?
    private let top = Node(name: "", path: "", parent: nil)
    private let outline = NSOutlineView()
    private let pathLabel = makeLabel("", size: 12, color: .secondaryLabelColor, mono: true)
    private let statusLabel = makeLabel("", size: 11.5, color: .tertiaryLabelColor, multiline: true)
    private let accountBox = NSStackView()
    private let accountText = makeLabel("", color: .labelColor, multiline: true)
    private var sendButton: CFButton!
    private var downloadButton: CFButton!
    private var newFolderButton: CFButton!
    private var recentRow: NSStackView!
    private var hasAccount = false
    private var singleRoot = false
    private var working = false

    init(engine: QueueEngine, spec: String, items: [RemoteEntry], completion: @escaping (Result<[NASJob], Error>?) -> Void) {
        self.engine = engine; self.spec = spec; self.items = items; self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    /// Files on this Mac → a NAS folder (Finder Services "Copy to NAS with Gigaferry…" / "Back up to NAS and Google
    /// Drive"): the same folder picker; this Mac sends the files over the local network, resumable.
    private var localURLs: [URL]?
    private var alsoGoogle = false
    private var moveLocal = false
    static func presentCopy(from parent: NSViewController, engine: QueueEngine, urls: [URL], move: Bool = false, alsoGoogle: Bool = false,
                            completion: @escaping (Bool) -> Void) {
        let vc = NASDownloadSheet(engine: engine, spec: "", items: [], completion: { r in
            if case .success? = r { completion(true) } else { completion(false) }
        })
        vc.localURLs = urls; vc.alsoGoogle = alsoGoogle; vc.moveLocal = move
        parent.presentAsSheet(vc)
    }
    private var isLocal: Bool { localURLs != nil }
    required init?(coder: NSCoder) { fatalError() }

    private var selectedNode: Node? { outline.item(atRow: outline.selectedRow) as? Node }
    private var selectedPath: String? { selectedNode.flatMap { $0.path.isEmpty ? nil : $0.path } }

    /// "“Footage”" / "3 items" from "My Drive · you@gmail.com"
    private var whatText: String {
        if let urls = localURLs {
            let mac = L("这台 Mac", "this Mac")
            if urls.count == 1 { return L("「\(urls[0].lastPathComponent)」，来自 \(mac)", "“\(urls[0].lastPathComponent)” from \(mac)") }
            return L("\(urls.count) 项，来自 \(mac)", "\(urls.count) items from \(mac)")
        }
        let place = engine.locationName(spec: spec)
        if items.count == 1 { return L("「\(items[0].name)」，来自 \(place)", "“\(items[0].name)” from \(place)") }
        return L("\(items.count) 项，来自 \(place)", "\(items.count) items from \(place)")
    }

    override func loadView() {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 500))
        let title = makeLabel(!isLocal ? L("下载到 NAS", "Download to NAS")
                              : alsoGoogle ? L("备份到 NAS 和 Google Drive", "Back up to NAS and Google Drive")
                              : moveLocal ? L("移动到 NAS", "Move to NAS") : L("复制到 NAS", "Copy to NAS"), size: 15, weight: .semibold)
        let nasPill = Pill(link.hostname, tint: Theme.accent, symbol: "server.rack")
        nasPill.toolTip = link.pairing?.address
        let header = hstack([title, flexibleSpacer(), nasPill], spacing: 8)
        let subtitle = makeLabel(whatText, size: 12, color: .secondaryLabelColor)
        subtitle.lineBreakMode = .byTruncatingMiddle
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let googleDest = engine.defaultDestRemote.map { engine.locationName(spec: $0) + " › " + engine.defaultDestPath } ?? "Google Drive"
        let note = captionLabel(!isLocal ? L("文件直接从 Google Drive 下载到 NAS，不经过这台 Mac；关掉这台 Mac 也会继续。",
                                             "Files go straight from Google Drive to the NAS, not through this Mac — it keeps going even if this Mac sleeps.")
                                : alsoGoogle ? L("这台 Mac 通过局域网把文件复制到 NAS，同时上传一份到 \(googleDest)。中断了会从断点继续。",
                                                 "This Mac copies the files to the NAS over your local network and also uploads them to \(googleDest). If anything interrupts it, it continues where it stopped.")
                                : moveLocal ? L("这台 Mac 通过局域网把文件复制到 NAS；全部到达后，原文件移到这台 Mac 的废纸篓。",
                                                "This Mac copies the files to the NAS over your local network; once everything has arrived, the originals go to this Mac's Trash.")
                                : L("这台 Mac 通过局域网把文件复制到 NAS，原文件不动。中断了会从断点继续。",
                                    "This Mac copies the files to the NAS over your local network; the originals stay. If anything interrupts it, it continues where it stopped."),
                                maxWidth: 500, color: .tertiaryLabelColor)

        // The NAS doesn't have this account yet → send it first (inline, with the same confirmation as Settings)
        let warn = symbolView("person.crop.circle.badge.exclamationmark", color: .systemOrange, size: 15)!
        accountText.font = Typo.caption
        accountText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sendButton = CFButton(L("先把账号发送到 NAS…", "Send account to NAS first…"), style: .primary, size: .small) { [weak self] in self?.sendAccount() }
        accountBox.setViews([warn, accountText, flexibleSpacer(), sendButton], in: .leading)
        accountBox.orientation = .horizontal; accountBox.spacing = 10; accountBox.alignment = .centerY
        accountBox.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        accountBox.wantsLayer = true
        accountBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.09).cgColor
        accountBox.layer?.cornerRadius = 8
        accountBox.isHidden = true

        // Last folder used, as a chip
        var recentViews: [NSView] = [osdLabel(L("上次", "LAST"))]
        if let last = link.lastFolder, !last.isEmpty {
            let b = CFButton(Self.shortPath(last), style: .secondary, size: .small, symbol: "clock.arrow.circlepath") { [weak self] in self?.reveal(last) }
            b.toolTip = last
            recentViews.append(b)
        }
        recentRow = hstack(recentViews, spacing: 6)
        recentRow.isHidden = recentViews.count == 1

        let col = NSTableColumn(identifier: .init("name"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.rowHeight = 26
        outline.style = .plain
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.focusRingType = .none
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let well = themedBox(fill: Theme.controlFill, radius: Theme.Radius.small, border: 0)
        well.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -4),
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -2),
        ])
        pathLabel.lineBreakMode = .byTruncatingMiddle   // long paths keep both their start (/nas/…) and the folder name
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        newFolderButton = CFButton(L("新建文件夹", "New Folder"), style: .secondary, symbol: "folder.badge.plus") { [weak self] in self?.newFolder() }
        let cancel = CFButton(L("取消", "Cancel"), style: .secondary) { [weak self] in self?.finish(nil) }
        cancel.keyEquivalent = "\u{1b}"
        downloadButton = CFButton(isLocal ? (moveLocal ? L("移到这里", "Move here") : L("复制到这里", "Copy here")) : L("下载到这里", "Download here"),
                                  style: .primary, symbol: isLocal ? "arrow.up" : "arrow.down") { [weak self] in self?.download() }
        downloadButton.keyEquivalent = "\r"
        let footer = hstack([newFolderButton, flexibleSpacer(), cancel, downloadButton], spacing: 8)

        let stack = vstack([vstack([header, subtitle], spacing: 4), note, accountBox, recentRow, well,
                            vstack([pathLabel, statusLabel], spacing: 2), footer], spacing: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: v.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            accountBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            well.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recentRow.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            pathLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            well.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
        view = v
        outline.reloadData()
        updateState()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(outline)
        Task { @MainActor in
            await self.checkAccount()
            await self.loadRoots()
        }
    }

    // MARK: Account

    private func checkAccount() async {
        if isLocal { hasAccount = true; accountBox.isHidden = true; updateState(); return }
        _ = await link.reloadRemotes()
        hasAccount = link.nasRemote(forMac: spec) != nil
        let who = engine.displayName(forRemote: spec)
        accountText.stringValue = L("NAS 还没有登录「\(who)」，需要先把这个 Google 账号发送到 NAS，NAS 才能替你下载。",
                                    "The NAS isn't signed in to “\(who)” yet. Send this Google account to the NAS first so it can download for you.")
        accountBox.isHidden = hasAccount || !link.remotesLoaded
        updateState()
    }

    private func sendAccount() {
        guard let w = view.window, !working else { return }
        NASAccountUI.confirmSend(engine: engine, remote: RemoteSpec.base(spec), window: w) { [weak self] ok in
            guard let self, ok else { return }
            self.working = true
            self.sendButton.isEnabled = false
            self.setStatus(L("正在发送账号…", "Sending the account…"))
            Task { @MainActor in
                defer { self.working = false; self.sendButton.isEnabled = true; self.updateState() }
                do {
                    _ = try await self.link.sendAccount(remote: self.spec)
                    self.hasAccount = self.link.nasRemote(forMac: self.spec) != nil
                    self.setStatus(L("✓ 账号已发送到 NAS", "✓ Account sent to the NAS"), .systemGreen)
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                        ctx.allowsImplicitAnimation = true
                        self.accountBox.isHidden = self.hasAccount
                        self.view.layoutSubtreeIfNeeded()
                    }, completionHandler: nil)
                } catch {
                    self.setStatus(L("发送失败：", "Couldn't send: ") + error.localizedDescription, .systemRed)
                }
            }
        }
    }

    // MARK: Folders

    private func loadRoots() async {
        setStatus(L("正在读取 NAS 文件夹…", "Loading NAS folders…"))
        do {
            let roots = try await link.roots()
            // One root (the usual /nas): the top of the tree is the NAS itself, by its name. Several: each by its folder name.
            singleRoot = roots.count == 1
            top.children = roots.map { Node(name: singleRoot ? link.hostname : Self.displayName(root: $0), path: $0, parent: top) }
            outline.reloadData()
            setStatus(roots.isEmpty ? L("NAS 没有可用的文件夹（检查 Docker 里挂载的 /nas 文件夹）。", "The NAS has no folders to use (check the /nas folders mounted in Docker).") : "")
            if let last = link.lastFolder, roots.contains(where: { last == $0 || last.hasPrefix($0 + "/") }) {
                reveal(last)
            } else if let first = top.children?.first {
                if roots.count == 1 { outline.expandItem(first) }
                select(first)
            }
        } catch {
            setStatus(L("读取失败：", "Couldn't load: ") + error.localizedDescription, .systemRed)
        }
        updateState()
    }

    static func displayName(root: String) -> String {
        let n = (root as NSString).lastPathComponent
        return n.isEmpty || n == "/" ? root : n
    }

    private func load(_ node: Node, fresh: Bool = false) async {
        guard node !== top, node.children == nil || fresh, !node.loading else { return }
        node.loading = true
        outline.reloadItem(node)
        do {
            let l = try await link.listLocal(node.path)
            node.children = l.entries.filter(\.isDir)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { Node(name: $0.name, path: ($0.path?.hasPrefix("/") == true ? $0.path! : Self.join(node.path, $0.name)), parent: node) }
            if statusLabel.textColor == .systemRed { setStatus("") }
        } catch {
            node.children = []
            setStatus(L("读取失败：", "Couldn't load: ") + error.localizedDescription, .systemRed)
        }
        node.loading = false
        outline.reloadItem(node, reloadChildren: true)
    }

    static func join(_ a: String, _ b: String) -> String { a.hasSuffix("/") ? a + b : a + "/" + b }

    /// "/nas/HDD Tank/Footage/Day 1" → "…/Footage/Day 1" (the chip; the full path is its tooltip)
    static func shortPath(_ p: String) -> String {
        let parts = p.split(separator: "/").map(String.init)
        return parts.count <= 2 ? p : "…/" + parts.suffix(2).joined(separator: "/")
    }

    /// Expand down to an absolute NAS path and select it
    func reveal(_ path: String) {
        Task { @MainActor in
            guard let root = top.children?.first(where: { path == $0.path || path.hasPrefix($0.path + "/") }) else { return }
            var node = root
            let rest = path.dropFirst(root.path.count).split(separator: "/").map(String.init)
            for p in rest {
                await load(node)
                outline.expandItem(node)
                guard let next = node.children?.first(where: { $0.name == p }) else { break }
                node = next
            }
            select(node)
        }
    }

    private func select(_ n: Node) {
        var chain: [Node] = []
        var a = n.parent
        while let x = a, x !== top { chain.insert(x, at: 0); a = x.parent }
        for x in chain { outline.expandItem(x) }
        let row = outline.row(forItem: n)
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); outline.scrollRowToVisible(row) }
        updateState()
    }

    private func updateState() {
        let p = selectedPath
        pathLabel.stringValue = p.map { $0.hasSuffix("/") ? $0 : $0 + "/" } ?? ""   // the path as the NAS sees it
        pathLabel.toolTip = pathLabel.stringValue
        downloadButton?.isEnabled = p != nil && hasAccount && !working
        newFolderButton?.isEnabled = p != nil && !working
        downloadButton?.toolTip = hasAccount ? nil : L("先把账号发送到 NAS", "Send the account to the NAS first")
    }

    private func setStatus(_ t: String, _ c: NSColor = .tertiaryLabelColor) {
        statusLabel.stringValue = t
        statusLabel.textColor = c
    }

    @objc private func doubleClicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? Node else { return }
        if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
    }

    private func newFolder() {
        guard let parent = selectedNode, !parent.path.isEmpty, let w = view.window else { return }
        let a = NSAlert()
        a.messageText = L("新建文件夹", "New Folder")
        a.informativeText = L("新建在：", "Inside: ") + link.hostname + ":" + parent.path
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        tf.placeholderString = L("文件夹名称", "Folder name")
        a.accessoryView = tf
        a.addButton(withTitle: L("新建", "Create"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = tf
        a.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .alertFirstButtonReturn, let self else { return }
                let name = NamingTemplate.sanitize(tf.stringValue)
                guard !name.isEmpty, name != ".", name != ".." else { return }
                let path = Self.join(parent.path, name)
                Task { @MainActor in
                    do {
                        try await self.link.mkdir(path)
                        await self.load(parent, fresh: true)
                        self.outline.expandItem(parent)
                        self.reveal(path)
                    } catch {
                        self.setStatus(L("新建失败：", "Couldn't create the folder: ") + error.localizedDescription, .systemRed)
                    }
                }
            }
        }
    }

    private func download() {
        guard let folder = selectedPath, hasAccount, !working else { return }
        if let urls = localURLs {
            NASTransfers.shared.push(urls, toDir: folder, move: moveLocal)
            if alsoGoogle, let remote = engine.defaultDestRemote, !remote.isEmpty {
                engine.addUploadJobs(sources: urls, destRemote: remote, destPath: engine.defaultDestPath)
            }
            link.lastFolder = folder
            finish(.success([]))
            return
        }
        working = true
        updateState()
        setStatus(L("正在发送到 NAS…", "Sending to the NAS…"))
        Task { @MainActor in
            do {
                let jobs = try await self.link.download(spec: self.spec, items: self.items.map { ($0.path, $0.isDir) }, into: folder)
                self.working = false
                self.finish(.success(jobs))
            } catch {
                self.working = false
                self.updateState()
                self.setStatus(L("发送失败：", "Couldn't send: ") + error.localizedDescription, .systemRed)
            }
        }
    }

    private func finish(_ r: Result<[NASJob], Error>?) {
        let c = completion
        completion = nil
        if presentingViewController != nil { dismiss(nil) } else { view.window?.close() }
        c?(r)
    }

    // MARK: Self-test hooks

    var testRootCount: Int { top.children?.count ?? 0 }
    var testTopNames: [String] { top.children?.map(\.name) ?? [] }
    var testPathLine: String { pathLabel.stringValue }
    var testSelectedPath: String? { selectedPath }
    var testAccountPromptShown: Bool { !accountBox.isHidden }
    var testDownloadEnabled: Bool { downloadButton?.isEnabled ?? false }
    func testReveal(_ p: String) { reveal(p) }
    func testDownload() { download() }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Node) ?? top).children?.count ?? 0
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let n = (item as? Node) ?? top
        return n.children?[index] ?? top
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let n = item as? Node else { return false }
        return n.children == nil || !(n.children?.isEmpty ?? true)
    }
    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let n = notification.userInfo?["NSObject"] as? Node, n.children == nil else { return }
        Task { @MainActor in await load(n) }
    }
    func outlineViewSelectionDidChange(_ notification: Notification) { updateState() }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { AccentRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("nasFolderCell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let iv = NSImageView()
            iv.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            iv.translatesAutoresizingMaskIntoConstraints = false
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = .systemFont(ofSize: 13)
            tf.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(iv); c.addSubview(tf)
            c.imageView = iv; c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        let isRoot = n.parent === top
        cell.imageView?.image = NSImage(systemSymbolName: isRoot ? (singleRoot ? "server.rack" : "externaldrive.fill") : "folder.fill", accessibilityDescription: nil)
        cell.imageView?.contentTintColor = isRoot ? .secondaryLabelColor : Theme.accent
        cell.textField?.stringValue = n.name + (n.loading ? "  …" : "")
        cell.toolTip = n.path
        return cell
    }
}
