import AppKit
import AVKit
import Combine
import UniformTypeIdentifiers

// 浏览网盘（v1.3）：像访达一样的网盘文件管理器
//   左：我的网盘 / 与我共享 / 打开过的分享链接
//   上：后退前进、可点击路径、图标/列表、搜索、新建、上传、共享
//   中：缩略图网格或列表；拖进文件夹 = 移动；从访达拖进来 = 上传；拖到访达 = 下载
//   空格 = 快速预览（图片 / 视频在线播放）

extension NSPasteboard.PasteboardType {
    static let cfRemoteItem = NSPasteboard.PasteboardType("com.gigaferry.remote-item")
}

/// App 内拖拽携带的网盘项目
struct DragItem: Codable { let spec: String; let path: String; let name: String; let isDir: Bool; let size: Int64 }

@MainActor enum FileIcons {
    static func icon(for e: RemoteEntry) -> NSImage {
        if e.isDir { return NSWorkspace.shared.icon(for: .folder) }
        if let t = UTType(filenameExtension: e.ext) { return NSWorkspace.shared.icon(for: t) }
        return NSWorkspace.shared.icon(for: .data)
    }
    static func kind(_ e: RemoteEntry) -> String {
        if e.isDir { return L("文件夹", "Folder") }
        if let t = UTType(filenameExtension: e.ext), let d = t.localizedDescription { return d }
        return e.ext.isEmpty ? L("文件", "File") : e.ext.uppercased()
    }
}

/// 拖到访达时用的「文件承诺」，同时带上 App 内移动需要的数据
final class RemotePromiseProvider: NSFilePromiseProvider {
    var payload: Data?
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.cfRemoteItem]
    }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .cfRemoteItem { return payload }
        return super.pasteboardPropertyList(forType: type)
    }
}

// MARK: - 网格里的一个文件

final class FileTileView: NSView {
    let imageView = NSImageView()
    let nameLabel = NSTextField(wrappingLabelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    let durationLabel = NSTextField(labelWithString: "")
    private let durationBG = NSView()
    private let sharedIcon = NSImageView()
    private let destBadge = NSImageView()
    private let sizeSpinner = NSProgressIndicator()
    private var sizing = false
    var isSelected = false { didSet { needsDisplay = true; restyle() } }
    var isDropTarget = false { didSet { needsDisplay = true } }
    var hasThumbnail = false { didSet { needsLayout = true; needsDisplay = true } }
    private var thumbRect: NSRect = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        nameLabel.alignment = .center
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.cell?.truncatesLastVisibleLine = true
        detailLabel.alignment = .center
        detailLabel.font = Typo.number(10.5)
        detailLabel.textColor = .tertiaryLabelColor
        durationLabel.font = Typo.osd(10, .semibold)
        durationLabel.textColor = .white
        durationBG.wantsLayer = true
        durationBG.layer?.backgroundColor = NSColor(white: 0, alpha: 0.62).cgColor
        durationBG.layer?.cornerRadius = 3
        sharedIcon.image = NSImage(systemSymbolName: "person.2.fill", accessibilityDescription: nil)
        sharedIcon.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        sharedIcon.contentTintColor = .secondaryLabelColor
        destBadge.image = NSImage(systemSymbolName: "tray.and.arrow.up.fill", accessibilityDescription: L("备份目的地", "Backup destination"))
        destBadge.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        destBadge.contentTintColor = Theme.onAccent
        destBadge.imageScaling = .scaleNone
        destBadge.wantsLayer = true
        destBadge.layer?.cornerRadius = 9
        destBadge.layer?.borderWidth = 1.5
        destBadge.toolTip = L("备份目的地：新的备份会传到这里", "Backup destination: new backups go here")
        destBadge.isHidden = true
        sizeSpinner.style = .spinning; sizeSpinner.controlSize = .mini; sizeSpinner.isDisplayedWhenStopped = false
        for v in [imageView, nameLabel, detailLabel, durationBG, durationLabel, sharedIcon, destBadge, sizeSpinner] as [NSView] { addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func setDuration(_ ms: Int?) {
        if let ms, ms > 0 { durationLabel.stringValue = Format.timecode(Double(ms) / 1000).replacingOccurrences(of: "^00:", with: "", options: .regularExpression) }
        else { durationLabel.stringValue = "" }
        durationLabel.isHidden = durationLabel.stringValue.isEmpty; durationBG.isHidden = durationLabel.isHidden
        needsLayout = true
    }
    func setShared(_ on: Bool) { sharedIcon.isHidden = !on }
    func setDestination(_ on: Bool) { destBadge.isHidden = !on; needsLayout = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsLayout = true }
    /// Size line under the name. sizing: a folder walk will update it (mini spinner; static "…" with Reduce Motion)
    func setSize(_ text: String, sizing s: Bool, dim: Bool, reduceMotion: Bool) {
        sizing = s && !reduceMotion
        detailLabel.stringValue = (s && reduceMotion) ? (text.isEmpty ? "…" : text + " …") : text
        detailLabel.textColor = dim ? .quaternaryLabelColor : .tertiaryLabelColor
        if sizing { sizeSpinner.startAnimation(nil) } else { sizeSpinner.stopAnimation(nil) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let side = w - 16
        thumbRect = NSRect(x: 8, y: bounds.height - side - 6, width: side, height: side)
        imageView.frame = hasThumbnail ? thumbRect.insetBy(dx: 2, dy: 2) : thumbRect.insetBy(dx: side * 0.12, dy: side * 0.12)
        // 名字 1–2 行，大小紧跟在名字下面
        let fit = nameLabel.attributedStringValue.boundingRect(with: NSSize(width: w - 8, height: 40), options: [.usesLineFragmentOrigin]).height
        let nameH = min(32, max(16, ceil(fit)))
        nameLabel.frame = NSRect(x: 4, y: thumbRect.minY - nameH - 5, width: w - 8, height: nameH)
        detailLabel.frame = NSRect(x: 4, y: nameLabel.frame.minY - 15, width: w - 8, height: 14)
        if let img = imageView.image, hasThumbnail {
            // 时长角标贴在缩略图实际画面的右下角
            let s = img.size, box = imageView.frame
            let k = min(box.width / max(s.width, 1), box.height / max(s.height, 1))
            let pic = NSRect(x: box.midX - s.width * k / 2, y: box.midY - s.height * k / 2, width: s.width * k, height: s.height * k)
            let ls = durationLabel.intrinsicContentSize
            durationBG.frame = NSRect(x: pic.maxX - ls.width - 10, y: pic.minY + 4, width: ls.width + 6, height: ls.height + 1)
            durationLabel.frame = durationBG.frame.offsetBy(dx: 3, dy: 0).insetBy(dx: 0, dy: 0)
        } else {
            let ls = durationLabel.intrinsicContentSize
            durationBG.frame = NSRect(x: thumbRect.maxX - ls.width - 10, y: thumbRect.minY + 6, width: ls.width + 6, height: ls.height + 1)
            durationLabel.frame = durationBG.frame.offsetBy(dx: 3, dy: 0)
        }
        sharedIcon.frame = NSRect(x: thumbRect.maxX - 16, y: thumbRect.maxY - 16, width: 14, height: 14)
        if !destBadge.isHidden {
            // Finder-style badge on the folder's lower-right corner (the folder art fills ~75 % of the icon box)
            let box = imageView.frame, d: CGFloat = 18
            destBadge.frame = NSRect(x: box.maxX - box.width * 0.07 - d * 0.75, y: box.minY + box.height * 0.13 - d * 0.2, width: d, height: d)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                destBadge.layer?.backgroundColor = Theme.accent.cgColor
                destBadge.layer?.borderColor = NSColor.windowBackgroundColor.cgColor
            }
        }
        if sizing {
            let tw = detailLabel.stringValue.isEmpty ? 0 : ceil(detailLabel.attributedStringValue.size().width)
            let x = tw == 0 ? bounds.midX - 5 : bounds.midX - tw / 2 - 14
            sizeSpinner.frame = NSRect(x: x, y: detailLabel.frame.midY - 5, width: 10, height: 10)
        }
    }

    private func restyle() {
        nameLabel.textColor = isSelected ? .white : .labelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected || isDropTarget {
            // 选中：缩略图后面一块柔和底色 + 名字一条青绿底（切角，和 Logo 同一语言）
            NSColor.labelColor.withAlphaComponent(isDropTarget ? 0.16 : 0.09).setFill()
            chamferPath(thumbRect.insetBy(dx: -4, dy: -4), cut: 7).fill()
        }
        if isSelected {
            let text = nameLabel.attributedStringValue
            let size = text.boundingRect(with: NSSize(width: nameLabel.frame.width - 8, height: 40), options: [.usesLineFragmentOrigin]).size
            let r = NSRect(x: bounds.midX - min(size.width, nameLabel.frame.width - 4) / 2 - 6, y: nameLabel.frame.maxY - size.height - 2,
                           width: min(size.width, nameLabel.frame.width - 4) + 12, height: size.height + 3)
            Theme.accent.withAlphaComponent(0.9).setFill()
            chamferPath(r, cut: 4).fill()
        }
    }
}

final class FileTileItem: NSCollectionViewItem {
    var path = ""
    var tile: FileTileView { view as! FileTileView }
    override func loadView() { view = FileTileView() }
    override var isSelected: Bool { didSet { tile.isSelected = isSelected } }
    override var highlightState: NSCollectionViewItem.HighlightState {
        didSet { tile.isDropTarget = highlightState == .asDropTarget }
    }
}

/// 切角矩形（Logo 的八边形语言）
func chamferPath(_ r: NSRect, cut c0: CGFloat) -> NSBezierPath {
    let c = min(c0, r.width / 3, r.height / 3)
    let p = NSBezierPath()
    p.move(to: NSPoint(x: r.minX + c, y: r.minY))
    p.line(to: NSPoint(x: r.maxX - c, y: r.minY)); p.line(to: NSPoint(x: r.maxX, y: r.minY + c))
    p.line(to: NSPoint(x: r.maxX, y: r.maxY - c)); p.line(to: NSPoint(x: r.maxX - c, y: r.maxY))
    p.line(to: NSPoint(x: r.minX + c, y: r.maxY)); p.line(to: NSPoint(x: r.minX, y: r.maxY - c))
    p.line(to: NSPoint(x: r.minX, y: r.minY + c)); p.close()
    return p
}

// MARK: - 可接收拖放的网格 / 列表（键盘快捷键）

final class BrowseCollectionView: NSCollectionView {
    var onKey: ((NSEvent) -> Bool)?
    var onBackgroundMenu: (() -> NSMenu?)?
    /// Setting selectionIndexPaths in code doesn't call the delegate: tell the page so the status bar stays right
    var onProgrammaticSelect: (() -> Void)?
    var onDragExit: (() -> Void)?
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil)
        if let ip = indexPathForItem(at: p) {
            if !selectionIndexPaths.contains(ip) { selectionIndexPaths = [ip]; onProgrammaticSelect?() }
            return menu
        }
        if !selectionIndexPaths.isEmpty { selectionIndexPaths = []; onProgrammaticSelect?() }
        return onBackgroundMenu?() ?? menu
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { super.draggingExited(sender); onDragExit?() }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        if NSCollectionView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) { super.draggingEnded(sender) }
        onDragExit?()
    }
}

final class BrowseListTable: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    var onDragExit: (() -> Void)?
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    override func draggingExited(_ sender: NSDraggingInfo?) { super.draggingExited(sender); onDragExit?() }
    /// NSTableView doesn't implement draggingEnded: (only NSCollectionView does). Calling super raised an
    /// "unrecognized selector" exception at the end of every drop, which left AppKit's drag tracking broken:
    /// the list view accepted one drop, then refused every drag until relaunch. Only forward when it exists.
    override func draggingEnded(_ sender: NSDraggingInfo) {
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) { super.draggingEnded(sender) }
        onDragExit?()
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        if r >= 0, !selectedRowIndexes.contains(r) { selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false) }
        return menu
    }
}

final class BrowseNameCell: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    private let badge = NSImageView()
    private var labelTrailing: NSLayoutConstraint!
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: 13)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.image = NSImage(systemSymbolName: "tray.and.arrow.up.fill", accessibilityDescription: L("备份目的地", "Backup destination"))
        badge.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        badge.contentTintColor = Theme.accent
        badge.toolTip = L("备份目的地：新的备份会传到这里", "Backup destination: new backups go here")
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.isHidden = true
        addSubview(icon); addSubview(label); addSubview(badge)
        imageView = icon; textField = label
        labelTrailing = label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            labelTrailing,
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 5),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    /// Teal marker on the folder new backups go to
    func setDestination(_ on: Bool) { badge.isHidden = !on; labelTrailing.constant = on ? -22 : -4 }
}

// MARK: - 左侧栏

final class BrowseSourceRow: NSView {
    var onClick: (() -> Void)?
    var onMenu: (() -> NSMenu?)?
    /// Drops onto this row (move / upload into that location) + spring-loading
    let drop = DropTargetHelper()
    var selected = false {
        didSet { needsDisplay = true; title.textColor = selected ? .labelColor : .secondaryLabelColor; icon.contentTintColor = selected ? Theme.accent : .secondaryLabelColor }
    }
    private var hovering = false { didSet { needsDisplay = true } }
    private var dropping = false { didSet { needsDisplay = true } }
    private let icon = NSImageView()
    private let title = makeLabel("", size: 12.5, weight: .medium, color: .secondaryLabelColor)
    private let detail = NSTextField(labelWithString: "")

    init(symbol: String, text: String, detail d: String? = nil, tip: String? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor
        title.stringValue = text
        // Middle: keeps the end ("EOS_DIG…· 11-20"), which is what tells two same-named backups apart
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = Typo.number(10.5)
        detail.textColor = .tertiaryLabelColor
        detail.stringValue = d ?? ""
        detail.isHidden = (d ?? "").isEmpty
        detail.alignment = .right
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        let h = hstack([icon, title, flexibleSpacer(), detail], spacing: 8)
        h.setCustomSpacing(4, after: title)
        h.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        addSubview(h)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            h.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            h.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            h.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        toolTip = tip ?? text
        registerForDraggedTypes(DropTargetHelper.types)
        drop.onHighlight = { [weak self] on in self?.dropping = on }
    }
    required init?(coder: NSCoder) { fatalError() }
    func setDetail(_ s: String) {
        guard detail.stringValue != s else { return }
        detail.stringValue = s; detail.isHidden = s.isEmpty
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) { onClick?() }
    override func menu(for event: NSEvent) -> NSMenu? { onMenu?() }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 2, dy: 1)
        if dropping {
            Theme.accent.withAlphaComponent(0.22).setFill()
            chamferPath(r, cut: 6).fill()
            return
        }
        guard selected || hovering else { return }
        NSColor.labelColor.withAlphaComponent(selected ? 0.10 : 0.05).setFill()
        chamferPath(r, cut: 6).fill()
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { drop.entered(s) }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { drop.updated(s) }
    override func draggingExited(_ s: NSDraggingInfo?) { drop.exited() }
    override func draggingEnded(_ s: NSDraggingInfo) { drop.exited() }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool { drop.performDrop(s) }
}

// MARK: - 浏览页

@MainActor
final class BrowseVC: NSViewController, Refreshable, NSCollectionViewDataSource, NSCollectionViewDelegate,
                      NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate, NSMenuDelegate {
    let engine: QueueEngine
    static let autoSizeKey = "cf.browseAutoSize"
    static let mediaOnlyKey = "cf.browseMediaOnly"     // More (…) → Show only photos & videos

    /// A spot in the Back / Forward history, with what was selected there and how far it was scrolled
    struct Place {
        var root: BrowseRoot
        var path: String
        var selection: [String] = []
        var scrollY: CGFloat? = nil
    }
    enum PageState: Equatable { case loading, loaded, failed(String), noRemote }
    struct SourceItem { let root: BrowseRoot; let path: String?; let row: BrowseSourceRow }
    struct RecentDest { let spec: String; let path: String; let label: String; let when: Date?; let fs: String }
    struct SizeShown { var text: String; var sizing = false; var dim = false; var unknown = false; var tip: String? = nil }
    private enum SizeAction { case none, recalc, retry, calculate, calculateNow }

    // 位置 + 历史
    private var root: BrowseRoot?
    private var path = ""
    private var back: [Place] = []
    private var forward: [Place] = []
    /// Selection / scroll to restore once the entries of `key` are on screen (Back, Forward, Up, reveal)
    private var pendingRestore: (key: String, selection: [String], scrollY: CGFloat?)?
    /// reveal(): if the location turns out to be a file, open its folder with the file selected; if it's gone,
    /// the nearest folder above it (`missing`: the name that was asked for, for the message)
    private var revealFallback: (key: String, root: BrowseRoot, path: String, missing: String?)?

    /// reveal() asked for before the engine / that cloud was ready: done on the next engine tick
    private var pendingReveal: (remote: String, path: String, select: String?)?

    // 数据
    private var allEntries: [RemoteEntry] = [] { didSet { dupPaths = Self.duplicateDirs(allEntries) } }
    /// Folders in the open folder that share their name with a sibling (Drive allows it): no size of their own
    private var dupPaths: Set<String> = []
    /// "spec:stableID" of folders a finished walk covered but gave no number (don't ask again for 10 min)
    private var noRecordAfterWalk: [String: Date] = [:]
    /// Refresh (⌘R / menu): walk this folder's sizes again once the new listing is in
    private var forceSizesOnListing = false
    private var lastTransferring = false
    private var recentRows: [(row: BrowseSourceRow, when: Date?)] = []
    private var lastAgeRefresh = Date.distantPast
    private var entriesKey = ""                     // the folder allEntries belongs to (cacheKey)
    private var shownKey = ""                       // the folder the grid / list currently shows
    private var entries: [RemoteEntry] = []
    private var mediaHidden = 0                     // files "Show only photos & videos" hides in this folder
    private var meta: [String: DriveFileMeta] = [:]
    private var cache: [String: [RemoteEntry]] = [:]
    private var metaCache: [String: [String: DriveFileMeta]] = [:]
    private var knownIDs: [String: String] = [:]    // "spec:path" → Drive folder ID (learned from listings)
    private var loadToken = 0
    private var pageState: PageState = .loading
    private var loadingSince: Date?
    private var sortKey = Prefs.string(forKey: "cf.browseSort") ?? "name"
    private var sortAsc = true
    private var engineSub: AnyCancellable?
    private var nasSub: AnyCancellable?
    private var sidebarSignature = ""
    private var recentCache: (stamp: String, list: [RecentDest]) = ("", [])
    private var applyingSelection = false
    private var shownGrid = true
    private let itemSpring = SpringLoader()
    private var springPath: String?
    private weak var infoSheet: InfoSheetVC?

    // 界面
    private let sourceStack = NSStackView()
    private var sourceRows: [SourceItem] = []
    private let backBtn = CFButton("", style: .icon, symbol: "chevron.left")
    private let fwdBtn = CFButton("", style: .icon, symbol: "chevron.right")
    private let breadcrumb = NSStackView()
    private let viewSeg = NSSegmentedControl()
    private let searchField = NSSearchField()
    private let spinner = NSProgressIndicator()
    private let shareBtn = CFButton("", style: .icon, symbol: "person.crop.circle.badge.plus")
    private let contentBox = NSView()
    private let collection = BrowseCollectionView()
    private let gridScroll = NSScrollView()
    private let table = BrowseListTable()
    private let listScroll = NSScrollView()
    private let emptyView = NSStackView()
    private let emptyIcon = NSImageView()
    private let emptySpinner = NSProgressIndicator()
    private let emptyTitle = makeLabel("", size: 14, weight: .semibold, color: .secondaryLabelColor)
    private let emptySub = makeLabel("", size: 12, color: .tertiaryLabelColor)
    private let emptyButtons = NSStackView()
    private let statusLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private let sizeLabel = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private let sizeSpinner = NSProgressIndicator()
    private let sizeAction = CFButton("", style: .plain, size: .small)
    private var sizeBox: NSStackView!
    private var sizeActionKind: SizeAction = .none
    private let infoBanner = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private let sizeSlider = NSSlider(value: 132, minValue: 92, maxValue: 236, target: nil, action: nil)
    private var gridMode: Bool { viewSeg.selectedSegment == 0 }
    private var tileWidth: CGFloat { CGFloat(sizeSlider.doubleValue) }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var rootSplit: RootSplitVC? { view.window?.contentViewController as? RootSplitVC }

    init(engine: QueueEngine) { self.engine = engine; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let side = buildSidebar()
        let main = buildMain()
        let divider = HairlineView()
        for v in [side, divider, main] { v.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(v) }
        divider.removeConstraints(divider.constraints)
        NSLayoutConstraint.activate([
            side.leadingAnchor.constraint(equalTo: view.leadingAnchor), side.topAnchor.constraint(equalTo: view.topAnchor),
            side.bottomAnchor.constraint(equalTo: view.bottomAnchor), side.widthAnchor.constraint(equalToConstant: 196),
            divider.leadingAnchor.constraint(equalTo: side.trailingAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: view.topAnchor), divider.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            main.leadingAnchor.constraint(equalTo: divider.trailingAnchor), main.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            main.topAnchor.constraint(equalTo: view.topAnchor), main.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        FolderSizer.shared.engine = engine
        FolderSizer.shared.onEvent = { [weak self] ev in self?.sizerEvent(ev) }
        engineSub = engine.uiChange.sink { [weak self] in self?.engineTick() }
        nasSub = NASLink.shared.changes.sink { [weak self] in
            guard let self else { return }
            if self.currentSidebarSignature() != self.sidebarSignature { self.rebuildSources() }
        }
        // Organize / batch rename changed something: drop exactly those listings and folder sizes (v1.5)
        NotificationCenter.default.addObserver(forName: .cfCloudChanged, object: nil, queue: .main) { [weak self] n in
            let spec = n.userInfo?["spec"] as? String
            let dirs = n.userInfo?["dirs"] as? [String] ?? [], subtrees = n.userInfo?["subtrees"] as? [String] ?? []
            MainActor.assumeIsolated {
                guard let self, let spec else { return }
                self.didMutate(spec: spec, dirs: dirs, subtrees: subtrees, own: false)
            }
        }
        rebuildSources()
        // 调试：GIGAFERRY_BROWSE_PATH 指定初始打开的文件夹（截图检查用）
        pendingStartPath = ProcessInfo.processInfo.environment["GIGAFERRY_BROWSE_PATH"] ?? ""
        if let first = firstRoot() { go(first, path: pendingStartPath, record: false); pendingStartPath = "" } else { showNoRemote() }
        startTestHooks()
    }

    func refreshOnShow() {
        engine.refreshAllSharedDrives()   // each account at most every 5 minutes; the sidebar updates when they arrive
        engine.refreshAccountEmails()     // account headers show the signed-in email (looked up once per session)
        if currentSidebarSignature() != sidebarSignature { rebuildSources() } else { refreshRecentAges() }
        if root == nil {
            if let first = firstRoot() { go(first, path: pendingStartPath, record: false); pendingStartPath = "" } else { showNoRemote() }
        } else { reload() }
    }
    private var pendingStartPath = ""

    override func viewDidAppear() {
        super.viewDidAppear()
        // 不要一进来就把光标放在搜索框里（键盘操作留给文件区）
        view.window?.makeFirstResponder(shownGrid ? collection : table)
    }
    func focusSearch() { view.window?.makeFirstResponder(searchField) }

    private func firstRoot() -> BrowseRoot? { sourceRows.first { $0.path == nil }?.root }

    // MARK: 侧栏

    private func buildSidebar() -> NSView {
        let box = NSView()
        sourceStack.orientation = .vertical; sourceStack.alignment = .leading; sourceStack.spacing = 2
        sourceStack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(sourceStack)
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = doc
        let openLink = CFButton(L("打开分享链接…", "Open shared link…"), style: .secondary, size: .small, symbol: "link") { [weak self] in self?.promptOpenLink() }
        openLink.toolTip = L("粘贴朋友发来的 Google Drive 链接，直接在这里浏览、预览、下载（有编辑权限还能上传）",
                             "Paste a Google Drive link from a friend to browse, preview and download it here (upload too, if you can edit)")
        for v in [scroll, openLink] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(v) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: box.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: openLink.topAnchor, constant: -10),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            sourceStack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 18),
            sourceStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 10),
            sourceStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -10),
            sourceStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
            openLink.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            openLink.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -16),
        ])
        return box
    }

    private func sectionLabel(_ t: String) -> NSView {
        let l = NSTextField(labelWithString: "")
        l.attributedStringValue = osdString(t, color: .tertiaryLabelColor, size: 9.5)
        let wrap = NSView(); wrap.translatesAutoresizingMaskIntoConstraints = false
        l.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(l)
        NSLayoutConstraint.activate([
            wrap.heightAnchor.constraint(equalToConstant: 26),
            l.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 10), l.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -5),
        ])
        return wrap
    }

    /// The last 8 distinct places backups went to (completed uploads in History, newest first)
    private func recentBackups() -> [RecentDest] {
        let h = engine.history
        let newest = h.reduce(Date.distantPast) { max($0, $1.finishedAt ?? .distantPast) }
        let stamp = "\(h.count)|\(newest.timeIntervalSince1970)|" + engine.remotes.map(\.name).joined(separator: ",")
        if stamp == recentCache.stamp { return recentCache.list }
        var seen = Set<String>(), out: [RecentDest] = []
        for j in h.sorted(by: { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) })
        where j.direction == .upload && j.status == .completed {
            guard let (spec, p) = BrowseFormat.splitFs(j.destFs), engine.remote(named: FolderSizeStore.baseRemote(spec)) != nil else { continue }
            let key = spec + ":" + p
            guard seen.insert(key).inserted else { continue }
            let last = p.isEmpty ? spec : BrowseFormat.shortDestName((p as NSString).lastPathComponent)
            var label = last
            if let v = j.volumeName, !v.isEmpty, !last.localizedCaseInsensitiveContains(v) { label = "\(v) · \(last)" }
            out.append(RecentDest(spec: spec, path: p, label: label, when: j.finishedAt, fs: key))
            if out.count == 8 { break }
        }
        // Same card name twice (EOS_DIGITAL on two days): tell them apart by the folder's date ("· 11-20")
        let counts = Dictionary(out.map { ($0.label, 1) }, uniquingKeysWith: +)
        out = out.map { d in
            guard counts[d.label, default: 0] > 1 else { return d }
            let tag = BrowseFormat.destDateTag((d.path as NSString).lastPathComponent)
                ?? d.when.map { Format.dateShort($0) } ?? (d.path as NSString).lastPathComponent
            return RecentDest(spec: d.spec, path: d.path, label: d.label + " · " + tag, when: d.when, fs: d.fs)
        }
        recentCache = (stamp, out)
        return out
    }

    /// What the sidebar is built from (the ages of Recent backups update in place, see refreshRecentAges)
    private func currentSidebarSignature() -> String {
        engine.remotes.map(\.name).joined(separator: ",") + "|" + engine.accountsSignature + "|" + BrowseRoot.savedLinks.compactMap(\.folderID).joined(separator: ",")
            + "|" + recentBackups().map { $0.fs + "=" + $0.label }.joined(separator: ",") + "|" + Loc.current.rawValue
            + "|" + (NASLink.shared.isPaired ? "nas:" + NASLink.shared.hostname : "")
    }

    private func refreshRecentAges() {
        lastAgeRefresh = Date()
        for r in recentRows { r.row.setDetail(BrowseFormat.compactAge(r.when)) }
    }

    private func rebuildSources() {
        sidebarSignature = currentSidebarSignature()
        sourceStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        sourceRows = []
        recentRows = []
        lastAgeRefresh = Date()
        func add(_ r: BrowseRoot, path p: String? = nil, symbol: String? = nil, text: String? = nil,
                 detail: String? = nil, tip: String? = nil, removable: Bool = false) {
            let row = BrowseSourceRow(symbol: symbol ?? r.symbol, text: text ?? r.title, detail: detail, tip: tip)
            let dir = p ?? ""
            row.onClick = { [weak self] in self?.go(r, path: dir) }
            row.drop.validate = { [weak self] info in self?.dropOperation(info, root: r, dir: dir) ?? [] }
            row.drop.perform = { [weak self] info in self?.handleDrop(info, root: r, dir: dir) ?? false }
            row.drop.spring = { [weak self] in self?.go(r, path: dir) }
            if removable {
                row.onMenu = { [weak self] in
                    let m = NSMenu()
                    let it = NSMenuItem(title: L("从列表移除", "Remove from list"), action: #selector(BrowseVC.removeLinkMenu(_:)), keyEquivalent: "")
                    it.representedObject = r.folderID; it.target = self; m.addItem(it); return m
                }
            }
            sourceStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: sourceStack.widthAnchor).isActive = true
            sourceRows.append(SourceItem(root: r, path: p, row: row))
        }
        // One block per Google account (My Drive, its Shared drives, Shared with me), then other clouds
        if !engine.remotes.isEmpty {
            let sections = AccountSidebar.build(remotes: engine.remotes, isGoogle: { [engine] in engine.isGoogleAccount($0) },
                                                emails: engine.accountEmails, nicknames: engine.remoteNicknames,
                                                sharedDrives: engine.allSharedDrives)
            for sec in sections {
                if let remote = sec.remote {
                    let header = AccountHeaderView(title: sec.title, tip: sec.tip)
                    header.onMenu = { [weak self] in self?.accountMenu(remote) }
                    sourceStack.addArrangedSubview(header)
                    header.widthAnchor.constraint(equalTo: sourceStack.widthAnchor).isActive = true
                } else if !sec.title.isEmpty {
                    sourceStack.addArrangedSubview(sectionLabel(sec.title))
                }
                for row in sec.rows {
                    if row.kind == .addAccount {
                        let b = CFButton(row.title, style: .plain, size: .small, symbol: row.symbol) { [weak self] in self?.addGoogleAccount() }
                        b.toolTip = L("再连接一个 Google 账号，比如公司的 Google Workspace。原来的账号和备份都不变。",
                                      "Connect another Google account, for example your company's Google Workspace. Your current account and backups stay as they are.")
                        let wrap = NSView(); wrap.translatesAutoresizingMaskIntoConstraints = false
                        wrap.addSubview(b)
                        NSLayoutConstraint.activate([
                            wrap.heightAnchor.constraint(equalToConstant: 34),
                            b.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 4),
                            b.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                        ])
                        sourceStack.addArrangedSubview(wrap)
                        wrap.widthAnchor.constraint(equalTo: sourceStack.widthAnchor).isActive = true
                    } else if let r = row.root {
                        add(r, symbol: row.symbol, tip: row.kind == .sharedDrive ? row.title + "\n" + L("共享云端硬盘 · ", "Shared drive · ") + sec.title : nil)
                    }
                }
            }
        }
        if NASLink.shared.isPaired {   // the paired Gigaferry NAS, through its own API
            sourceStack.addArrangedSubview(sectionLabel("NAS"))
            add(BrowseRoot(kind: .nas, remote: NASPaths.spec, title: NASLink.shared.hostname), symbol: "server.rack",
                tip: (NASLink.shared.pairing?.address ?? "") + "\n" + L("拖到这里 = 复制到 NAS（按住 ⌥ = 移动）", "Drop here = copy to the NAS (hold ⌥ = move)"))
        }
        let links = BrowseRoot.savedLinks
        if !links.isEmpty {
            sourceStack.addArrangedSubview(sectionLabel(L("链接", "Links")))
            for l in links { add(l, removable: true) }
        }
        let recents = recentBackups()
        if !recents.isEmpty {
            sourceStack.addArrangedSubview(sectionLabel(L("最近备份", "Recent backups")))
            for d in recents {
                guard let r = rootFor(spec: d.spec) else { continue }
                let when = d.when.map { "\n" + L("备份于 ", "Backed up ") + Format.dateShort($0) } ?? ""
                add(r, path: d.path, symbol: "clock.arrow.circlepath", text: d.label, detail: BrowseFormat.compactAge(d.when), tip: d.fs + when)
                if let row = sourceRows.last?.row { recentRows.append((row, d.when)) }
            }
        }
        highlightSource()
    }

    private func highlightSource() {
        let spec = root?.spec
        let exact = sourceRows.firstIndex { $0.path != nil && $0.root.spec == spec && $0.path == path }
        for (i, s) in sourceRows.enumerated() {
            s.row.selected = exact.map { $0 == i } ?? (s.path == nil && s.root.spec == spec)
        }
    }

    /// The Browse location for an rclone spec: "gdrive", "gdrive,shared_with_me=true", "gdrive,root_folder_id=…"
    private func rootFor(spec: String) -> BrowseRoot? {
        if let s = sourceRows.first(where: { $0.path == nil && $0.root.spec == spec }) { return s.root }
        if spec == NASPaths.spec { return NASLink.shared.isPaired ? BrowseRoot(kind: .nas, remote: NASPaths.spec, title: NASLink.shared.hostname) : nil }
        let base = FolderSizeStore.baseRemote(spec)
        guard let rem = engine.remote(named: base) else { return nil }
        if spec == base { return BrowseRoot(kind: .remote, remote: base, title: rem.isDrive ? L("我的云端硬盘", "My Drive") : base) }
        if spec == base + ",shared_with_me=true" { return BrowseRoot(kind: .sharedWithMe, remote: base, title: L("与我共享", "Shared with me")) }
        if let id = RemoteSpec.teamDrive(spec) {
            return BrowseRoot(kind: .sharedDrive, remote: base, driveID: id,
                              title: engine.sharedDriveName(remote: base, id: id) ?? L("共享云端硬盘", "Shared drive"))
        }
        if let r = spec.range(of: ",root_folder_id=") {
            let id = String(spec[r.upperBound...].prefix { $0 != "," })
            return BrowseRoot.savedLinks.first { $0.folderID == id } ?? BrowseRoot(kind: .link, remote: base, folderID: id, title: L("链接", "Link"))
        }
        return nil
    }

    /// Right-click / ⋯ on an account header
    private func accountMenu(_ remote: String) -> NSMenu {
        let m = NSMenu()
        func item(_ t: String, _ sym: String, _ act: @escaping () -> Void) {
            let a = MenuAction(act)
            let it = NSMenuItem(title: t, action: #selector(MenuAction.fire), keyEquivalent: "")
            it.target = a; it.representedObject = a
            it.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            m.addItem(it)
        }
        item(L("重命名显示名称…", "Rename display name…"), "pencil") { [weak self] in
            guard let self else { return }
            promptAccountNickname(engine: self.engine, remote: remote, window: self.view.window)
        }
        if engine.remote(named: remote)?.isDrive == true {
            item(L("刷新共享云端硬盘", "Refresh shared drives"), "arrow.clockwise") { [weak self] in
                guard let self else { return }
                self.setInfo(L("正在读取共享云端硬盘…", "Reading Shared drives…"))
                Task { [weak self] in
                    guard let self else { return }
                    let ok = await self.engine.refreshSharedDrives(remote: remote, force: true)
                    let n = self.engine.sharedDrives(for: remote).count
                    if ok { self.setInfo(L("「\(self.engine.displayName(forRemote: remote))」有 \(n) 个共享云端硬盘",
                                           "“\(self.engine.displayName(forRemote: remote))” has \(n) Shared drive(s)")) }
                    else { self.setWarning(L("读取共享云端硬盘失败（详见运行日志）", "Couldn't read Shared drives (see Logs)")) }
                }
            }
        }
        m.addItem(.separator())
        item(L("账号设置…", "Account settings…"), "gearshape") { [weak self] in self?.rootSplit?.selectSection(.remotes) }
        return m
    }

    /// "+ Add Google account": the Add-a-cloud sheet with a free connection name (gdrive2, gdrive3…)
    private func addGoogleAccount() { presentAsSheet(AddRemoteVC(engine: engine)) }

    @objc private func removeLinkMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        BrowseRoot.savedLinks.removeAll { $0.folderID == id }
        let wasOpen = root?.folderID == id
        if wasOpen { root = nil }
        rebuildSources()
        if wasOpen, let first = firstRoot() { go(first, path: "", record: false) }
    }

    // MARK: 主区域

    private func buildMain() -> NSView {
        let box = NSView()

        // 工具栏
        backBtn.toolTip = L("后退（⌘[）", "Back (⌘[)"); backBtn.onAction { [weak self] in self?.goBack() }
        fwdBtn.toolTip = L("前进（⌘]）", "Forward (⌘])"); fwdBtn.onAction { [weak self] in self?.goForward() }
        breadcrumb.orientation = .horizontal; breadcrumb.spacing = 2
        breadcrumb.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        viewSeg.segmentCount = 2
        viewSeg.setImage(NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: L("图标", "Icons")), forSegment: 0)
        viewSeg.setImage(NSImage(systemSymbolName: "list.bullet", accessibilityDescription: L("列表", "List")), forSegment: 1)
        viewSeg.setToolTip(L("图标视图（缩略图）", "Icon view (thumbnails)"), forSegment: 0)
        viewSeg.setToolTip(L("列表视图", "List view"), forSegment: 1)
        viewSeg.trackingMode = .selectOne
        viewSeg.selectedSegment = Prefs.integer(forKey: "cf.browseView") == 1 ? 1 : 0
        // 截图 / 自检：GIGAFERRY_BROWSE_VIEW=list|grid（只在测试数据目录下生效，不写入偏好）
        if isTestDataDir, let v = ProcessInfo.processInfo.environment["GIGAFERRY_BROWSE_VIEW"] { viewSeg.selectedSegment = v == "list" ? 1 : 0 }
        viewSeg.target = self; viewSeg.action = #selector(viewModeChanged)
        viewSeg.controlSize = .regular
        viewSeg.selectedSegmentBezelColor = Theme.accent.withAlphaComponent(0.85)
        searchField.placeholderString = L("在当前文件夹中搜索", "Search this folder")
        searchField.target = self; searchField.action = #selector(searchChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        let newFolder = CFButton("", style: .icon, symbol: "folder.badge.plus") { [weak self] in self?.newFolder() }
        newFolder.toolTip = L("新建文件夹（⇧⌘N）", "New folder (⇧⌘N)")
        let upload = CFButton("", style: .icon, symbol: "arrow.up.doc") { [weak self] in self?.uploadHere() }
        upload.toolTip = L("上传到这里（也可以直接把文件拖进来）", "Upload here (or just drag files in)")
        shareBtn.toolTip = L("共享（获取链接 / 邀请朋友）", "Share (get link / invite people)")
        shareBtn.onAction { [weak self] in self?.shareSelected() }
        let more = CFButton("", style: .icon, symbol: "ellipsis.circle") { [weak self] in self?.showMoreMenu() }
        more.toolTip = L("排序、文件夹大小和更多", "Sort, folder sizes & more")
        moreButton = more
        let bar = hstack([backBtn, fwdBtn, breadcrumb, flexibleSpacer(), spinner, viewSeg, searchField, newFolder, upload, shareBtn, more], spacing: 6)
        bar.setCustomSpacing(12, after: fwdBtn); bar.setCustomSpacing(12, after: viewSeg)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)

        // 网格
        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 6; layout.minimumLineSpacing = 10
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 20, right: 14)
        collection.collectionViewLayout = layout
        collection.dataSource = self; collection.delegate = self
        collection.isSelectable = true; collection.allowsMultipleSelection = true
        collection.backgroundColors = [.clear]
        collection.register(FileTileItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("tile"))
        collection.registerForDraggedTypes([.fileURL, .cfRemoteItem])
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        collection.onKey = { [weak self] in self?.handleKey($0) ?? false }
        collection.onBackgroundMenu = { [weak self] in self?.backgroundMenu() }
        collection.onProgrammaticSelect = { [weak self] in self?.updateStatus() }
        collection.onDragExit = { [weak self] in self?.cancelItemSpring() }
        collection.menu = itemMenu()
        let click = NSClickGestureRecognizer(target: self, action: #selector(gridDoubleClick(_:)))
        click.numberOfClicksRequired = 2; click.delaysPrimaryMouseButtonEvents = false
        collection.addGestureRecognizer(click)
        gridScroll.documentView = collection
        gridScroll.drawsBackground = false; gridScroll.hasVerticalScroller = true; gridScroll.autohidesScrollers = true

        // 列表
        table.dataSource = self; table.delegate = self
        table.style = .inset
        table.rowHeight = 28
        table.allowsMultipleSelection = true
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.registerForDraggedTypes([.fileURL, .cfRemoteItem])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        table.doubleAction = #selector(listDoubleClick); table.target = self
        table.onKey = { [weak self] in self?.handleKey($0) ?? false }
        table.onDragExit = { [weak self] in self?.cancelItemSpring() }
        table.menu = itemMenu()
        for (id, title, w) in [("name", L("名称", "Name"), 360.0), ("size", L("大小", "Size"), 100.0), ("kind", L("种类", "Kind"), 150.0), ("date", L("修改日期", "Date Modified"), 150.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = CGFloat(w); c.minWidth = id == "name" ? 160 : 60
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            if id == "size" { c.headerCell.alignment = .right }
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        applyCleanHeader(table)
        listScroll.documentView = table
        listScroll.drawsBackground = false; listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true

        // 空状态 / 读取中 / 失败
        emptyIcon.symbolConfiguration = .init(pointSize: 30, weight: .light); emptyIcon.contentTintColor = .tertiaryLabelColor
        emptySpinner.style = .spinning; emptySpinner.controlSize = .regular; emptySpinner.isDisplayedWhenStopped = false
        emptyTitle.alignment = .center; emptyTitle.lineBreakMode = .byTruncatingMiddle
        emptySub.alignment = .center; emptySub.maximumNumberOfLines = 4
        emptySub.lineBreakMode = .byWordWrapping; emptySub.cell?.wraps = true; emptySub.preferredMaxLayoutWidth = 340
        emptyButtons.orientation = .horizontal; emptyButtons.spacing = 8
        for v in [emptyIcon, emptySpinner, emptyTitle, emptySub, emptyButtons] as [NSView] { emptyView.addArrangedSubview(v) }
        emptyView.orientation = .vertical; emptyView.alignment = .centerX; emptyView.spacing = 8
        emptyView.setCustomSpacing(14, after: emptySub)

        for v in [gridScroll, listScroll, emptyView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false; contentBox.addSubview(v)
        }
        NSLayoutConstraint.activate([
            gridScroll.topAnchor.constraint(equalTo: contentBox.topAnchor), gridScroll.bottomAnchor.constraint(equalTo: contentBox.bottomAnchor),
            gridScroll.leadingAnchor.constraint(equalTo: contentBox.leadingAnchor), gridScroll.trailingAnchor.constraint(equalTo: contentBox.trailingAnchor),
            listScroll.topAnchor.constraint(equalTo: contentBox.topAnchor), listScroll.bottomAnchor.constraint(equalTo: contentBox.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: contentBox.leadingAnchor), listScroll.trailingAnchor.constraint(equalTo: contentBox.trailingAnchor),
            emptyView.centerXAnchor.constraint(equalTo: contentBox.centerXAnchor), emptyView.centerYAnchor.constraint(equalTo: contentBox.centerYAnchor, constant: -20),
            emptyView.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])

        // 状态栏：项目数 · 文件夹大小 · 提示 · 缩略图大小
        sizeSlider.target = self; sizeSlider.action = #selector(sizeChanged)
        sizeSlider.controlSize = .small
        sizeSlider.doubleValue = Prefs.double(forKey: "cf.browseTile").clamped(92, 236, default: 132)
        sizeSlider.translatesAutoresizingMaskIntoConstraints = false
        sizeSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        sizeSlider.toolTip = L("缩略图大小", "Thumbnail size")
        infoBanner.font = Typo.caption; infoBanner.lineBreakMode = .byTruncatingTail
        infoBanner.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.font = Typo.number(11.5)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(600), for: .horizontal)
        sizeLabel.font = Typo.number(11.5)
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(500), for: .horizontal)
        sizeSpinner.style = .spinning; sizeSpinner.controlSize = .mini; sizeSpinner.isDisplayedWhenStopped = false
        sizeAction.onAction { [weak self] in self?.sizeActionTapped() }
        sizeBox = hstack([sizeSpinner, sizeLabel, sizeAction], spacing: 5)
        sizeBox.isHidden = true
        let small = NSImageView(image: NSImage(systemSymbolName: "photo", accessibilityDescription: nil) ?? NSImage())
        small.symbolConfiguration = .init(pointSize: 9, weight: .regular); small.contentTintColor = .tertiaryLabelColor
        let big = NSImageView(image: NSImage(systemSymbolName: "photo", accessibilityDescription: nil) ?? NSImage())
        big.symbolConfiguration = .init(pointSize: 13, weight: .regular); big.contentTintColor = .tertiaryLabelColor
        sliderBox = hstack([small, sizeSlider, big], spacing: 6)
        let status = hstack([statusLabel, sizeBox, infoBanner, flexibleSpacer(), sliderBox], spacing: 14)
        status.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)

        let topLine = HairlineView(), bottomLine = HairlineView()
        for v in [bar, topLine, contentBox, bottomLine, status] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: box.topAnchor, constant: 10), bar.heightAnchor.constraint(equalToConstant: 40),
            bar.leadingAnchor.constraint(equalTo: box.leadingAnchor), bar.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            topLine.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            topLine.leadingAnchor.constraint(equalTo: box.leadingAnchor), topLine.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            contentBox.topAnchor.constraint(equalTo: topLine.bottomAnchor),
            contentBox.leadingAnchor.constraint(equalTo: box.leadingAnchor), contentBox.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            bottomLine.topAnchor.constraint(equalTo: contentBox.bottomAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: box.leadingAnchor), bottomLine.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            status.topAnchor.constraint(equalTo: bottomLine.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 30),
            status.leadingAnchor.constraint(equalTo: box.leadingAnchor), status.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        shownGrid = gridMode
        gridScroll.isHidden = !shownGrid
        listScroll.isHidden = shownGrid
        sliderBox.isHidden = !shownGrid
        return box
    }
    private var moreButton: NSView?
    private var sliderBox: NSView!

    override func viewDidLayout() {
        super.viewDidLayout()
        updateTileSize()
        fitListColumns()
    }

    /// Keep Kind and Date Modified fully visible: the Name column takes whatever width is left.
    /// (sizeLastColumnToFit measures the exact slack, including the inset style's padding; the slack goes to Name.)
    private var fittingColumns = false
    private func fitListColumns() {
        guard !fittingColumns, !listScroll.isHidden, listScroll.contentView.bounds.width > 100,
              let name = table.tableColumns.first, !name.isHidden,
              let last = table.tableColumns.last(where: { !$0.isHidden }), name !== last else { return }
        fittingColumns = true; defer { fittingColumns = false }
        let keep = last.width
        table.sizeLastColumnToFit()
        let slack = last.width - keep
        guard abs(slack) >= 1 else { last.width = keep; return }
        last.width = keep
        name.width = max(name.minWidth, name.width + slack)
    }

    private func updateTileSize() {
        guard let layout = collection.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let w = tileWidth
        let size = NSSize(width: w, height: w - 16 + 62)
        if layout.itemSize != size { layout.itemSize = size; layout.invalidateLayout() }
    }

    @objc private func sizeChanged() {
        Prefs.set(sizeSlider.doubleValue, forKey: "cf.browseTile")
        updateTileSize()
        loadVisibleThumbs()
    }

    @objc private func viewModeChanged() {
        Prefs.set(viewSeg.selectedSegment, forKey: "cf.browseView")
        applyViewMode()
    }

    /// Switch grid ↔ list, keeping the same items selected
    private func applyViewMode() {
        let ids = Set(selected().map(stableID))
        shownGrid = gridMode
        gridScroll.isHidden = !shownGrid
        listScroll.isHidden = shownGrid
        sliderBox?.isHidden = !shownGrid
        reloadViews()
        fitListColumns()
        let rows = entries.indices.filter { matches(entries[$0], ids) }
        applySelection(rows)
        if let f = rows.first { scrollTo(f) }
        updateStatus()
        if view.window?.firstResponder === collection || view.window?.firstResponder === table {
            view.window?.makeFirstResponder(shownGrid ? collection : table)
        }
    }

    // MARK: 导航

    private func currentPlace() -> Place? {
        guard let r = root else { return nil }
        return Place(root: r, path: path, selection: selected().map(stableID), scrollY: scrollY())
    }

    /// Open a location. restore: put back selection + scroll (Back / Forward); select: items to select once listed.
    private func go(_ r: BrowseRoot, path p: String, record: Bool = true, restore: Place? = nil, select: [String] = []) {
        if record, let cur = currentPlace(), !(cur.root.spec == r.spec && cur.path == p) {
            back.append(cur); forward.removeAll()
            if back.count > 200 { back.removeFirst(back.count - 200) }
        }
        root = r; path = p
        searchField.stringValue = ""
        FolderSizer.shared.focus(spec: r.spec, path: p)
        pendingRestore = (cacheKey, restore?.selection ?? select, restore?.scrollY)
        highlightSource()
        rebuildBreadcrumb()
        updateNavButtons()
        updateInfoBanner()
        reload()
    }
    private func goBack() {
        guard let pl = back.popLast() else { return }
        if let cur = currentPlace() { forward.append(cur) }
        go(pl.root, path: pl.path, record: false, restore: pl)
    }
    private func goForward() {
        guard let pl = forward.popLast() else { return }
        if let cur = currentPlace() { back.append(cur) }
        go(pl.root, path: pl.path, record: false, restore: pl)
    }
    /// Up one level, with the folder we came from selected (like Finder)
    private func goUp() {
        guard let r = root, !path.isEmpty else { return }
        go(r, path: FolderWalkMath.parent(path), select: [path])
    }
    private func enter(_ e: RemoteEntry) {
        guard let r = root, e.isDir else { return }
        if let id = e.fileID, !id.isEmpty { knownIDs[r.spec + ":" + e.path] = id }
        go(r, path: e.path)
    }
    private func updateNavButtons() { backBtn.isEnabled = !back.isEmpty; fwdBtn.isEnabled = !forward.isEmpty }

    /// Show a location from elsewhere in the app (History, Transfers, notifications). `remote` is a remote name, an
    /// rclone spec, or a whole "remote:path"; `select` is an item name or path to select there.
    func reveal(remote: String, path p0: String, select: String? = nil) {
        var spec = remote, p = p0
        if let (s, rest) = BrowseFormat.splitFs(remote) { spec = s; if p.isEmpty { p = rest } }
        p = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let r = rootFor(spec: spec) else {
            if !engine.ready || engine.remotes.isEmpty {
                // Asked for before the engine listed its clouds (app just launched): do it on the next engine tick
                pendingReveal = (remote, p0, select)
                return
            }
            setWarning(L("找不到这个网盘：", "This cloud isn't connected: ") + spec)
            return
        }
        pendingReveal = nil
        var sel: [String] = []
        if let s = select?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !s.isEmpty {
            sel = [s.contains("/") || p.isEmpty ? s : p + "/" + s]
        }
        go(r, path: p, select: sel)
        if !p.isEmpty { revealFallback = (cacheKey, r, p, nil) }
    }

    /// reveal() landed on something that can't be listed as a folder. A file: open its folder with it selected.
    /// Gone (moved / deleted backup folder): open the nearest folder above that exists, and say so. Anything else
    /// (network, permissions) returns false so the normal "Couldn't load" state shows with Retry.
    private func revealFallbackTo(_ r: BrowseRoot, _ p: String, missing: String?) async -> Bool {
        guard let client = engine.client else { return false }
        var gone = false
        do {
            let st = try await client.call("operations/stat", ["fs": r.spec + ":", "remote": p], timeout: 60)
            if let item = st["item"] as? [String: Any] {
                if (item["IsDir"] as? Bool) == true { return false }
                go(r, path: FolderWalkMath.parent(p), record: false, select: [p])
                return true
            }
            gone = true
        } catch {
            gone = error.localizedDescription.localizedCaseInsensitiveContains("not found")
        }
        guard gone else { return false }
        let name = missing ?? (p as NSString).lastPathComponent
        let up = FolderWalkMath.parent(p)
        go(r, path: up, record: false)
        if !up.isEmpty { revealFallback = (cacheKey, r, up, name) }   // that one may be gone too: keep climbing
        setWarning(L("「\(name)」已经不在了（可能被移动或删除），这里是它原来所在的位置",
                     "“\(name)” isn't there any more (moved or deleted) — showing where it used to be"))
        return true
    }

    /// A reveal that arrived before the engine was ready
    private func applyPendingReveal() {
        guard let pr = pendingReveal, engine.ready, !engine.remotes.isEmpty else { return }
        pendingReveal = nil
        reveal(remote: pr.remote, path: pr.path, select: pr.select)
    }

    private func rebuildBreadcrumb() {
        breadcrumb.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let r = root else { return }
        var crumbs: [(String, String)] = [(r.title, "")]
        var acc = ""
        for part in path.split(separator: "/") { acc = acc.isEmpty ? String(part) : acc + "/" + part; crumbs.append((String(part), acc)) }
        // 太深时只显示开头和最后两级
        if crumbs.count > 4 { crumbs = [crumbs[0], ("…", crumbs[crumbs.count - 3].1)] + crumbs.suffix(2) }
        for (i, c) in crumbs.enumerated() {
            if i > 0 {
                let chev = NSImageView(image: NSImage(systemSymbolName: "chevron.compact.right", accessibilityDescription: nil) ?? NSImage())
                chev.contentTintColor = .tertiaryLabelColor
                breadcrumb.addArrangedSubview(chev)
            }
            let last = i == crumbs.count - 1
            let target = c.1
            let b = CFButton(c.0, style: last ? .secondary : .plain, size: .small) { [weak self] in self?.crumbClicked(target) }
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if c.0 == "…" { b.toolTip = target }
            // 面包屑可以接收拖放：拖到上一级 = 移动到那里；悬停片刻自动打开
            let wrap = CrumbDropView(b)
            wrap.drop.validate = { [weak self] info in
                guard let self, let r = self.root else { return [] }
                return self.dropOperation(info, root: r, dir: target)
            }
            wrap.drop.perform = { [weak self] info in
                guard let self, let r = self.root else { return false }
                return self.handleDrop(info, root: r, dir: target)
            }
            if !last { wrap.drop.spring = { [weak self] in self?.crumbClicked(target) } }
            breadcrumb.addArrangedSubview(wrap)
        }
    }

    private func crumbClicked(_ target: String) {
        guard let r = root, target != path else { return }
        // Going up: select the folder on the way back down (like Finder's ⌘↑)
        var sel: [String] = []
        if FolderWalkMath.isAncestorOrSelf(target, of: path) {
            let rest = target.isEmpty ? path : String(path.dropFirst(target.count + 1))
            if let first = rest.split(separator: "/").first { sel = [target.isEmpty ? String(first) : target + "/" + first] }
        }
        go(r, path: target, select: sel)
    }

    // MARK: 读取

    private var cacheKey: String { (root?.spec ?? "") + ":" + path }

    /// Show the current folder: instantly from the listing cache if we have it, otherwise an honest "Loading…";
    /// then refresh from the cloud in the background.
    private func reload() {
        guard let r = root else { showNoRemote(); return }
        let key = cacheKey, p = path
        if entriesKey != key {
            entriesKey = key
            if let c = cache[key] { allEntries = c; meta = metaCache[key] ?? [:]; pageState = .loaded }
            else { allEntries = []; meta = [:]; pageState = .loading }
            applyFilterSort()
            updateSizeStatus()
        }
        spinner.startAnimation(nil)
        loadToken += 1
        let token = loadToken
        if pageState == .loading {
            loadingSince = Date()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_200_000_000)
                guard let self, token == self.loadToken, self.pageState == .loading else { return }
                self.updateEmptyState()
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let list = await self.engine.listPath(remote: r.spec, path: p)
            guard token == self.loadToken else { return }
            self.spinner.stopAnimation(nil)
            guard let list else {
                let msg = String((self.engine.lastListError ?? "").prefix(240))
                if let fb = self.revealFallback, fb.key == key {
                    // reveal() pointed at a file, or at something that's gone: find out which
                    self.revealFallback = nil
                    if await self.revealFallbackTo(fb.root, fb.path, missing: fb.missing) { return }
                    guard token == self.loadToken else { return }
                }
                if self.pageState == .loaded {
                    self.setWarning(L("刷新失败，显示的是之前的内容：", "Couldn't refresh — showing what was here before: ") + msg)
                } else {
                    self.pageState = .failed(msg)
                    self.updateEmptyState()
                    self.updateStatus()
                }
                return
            }
            if self.revealFallback?.key == key { self.revealFallback = nil }
            self.cache[key] = list
            self.allEntries = list
            self.pageState = .loaded
            self.applyFilterSort()
            self.afterListing(r, p, list)
            self.onTestListed?(key)
            // Google Drive：一次取回这个文件夹的缩略图、视频时长、共享状态
            let m = await self.engine.driveFolderMeta(r, path: p)
            guard token == self.loadToken else { return }
            self.meta = m
            self.metaCache[key] = m
            if !m.isEmpty { self.refreshVisibleCells() }
        }
    }

    private func retryLoad() { entriesKey = ""; reload() }

    private func showNoRemote() {
        root = nil; entries = []; allEntries = []; entriesKey = ""
        pageState = .noRemote
        rebuildBreadcrumb()
        reloadViews()
        updateSizeStatus()
    }

    private func updateInfoBanner() {
        guard let r = root else { infoBanner.stringValue = ""; return }
        infoBanner.textColor = .secondaryLabelColor
        switch r.kind {
        case .sharedWithMe:
            infoBanner.stringValue = L("别人共享给你的文件 · 有「可编辑」权限的文件夹可以直接拖文件进去上传（占用你自己的空间）",
                                       "Files others shared with you · drop files into folders you can edit (uses your own storage)")
        case .link:
            infoBanner.stringValue = L("通过链接打开 · 有编辑权限才能上传", "Opened from a link · upload needs edit access")
        case .sharedDrive:
            infoBanner.stringValue = L("共享云端硬盘 · 里面的文件属于整个团队，成员都能看到；删除的东西进这个共享盘的回收站",
                                       "Shared drive · files here belong to the team and every member can see them; deleted items go to this drive's trash")
        case .remote:
            infoBanner.stringValue = ""
        case .nas:
            infoBanner.stringValue = L("NAS · 和 Google Drive 之间拖动由 NAS 直接传；和访达之间拖动走局域网。按住 ⌥ 拖动 = 移动。删除的东西进 NAS 的 _Gigaferry-trash。",
                                       "NAS · drags to and from Google Drive are done by the NAS itself; to and from Finder over your network. Hold ⌥ to move. Deleted items go to the NAS's _Gigaferry-trash.")
        }
    }

    // MARK: 文件夹大小

    private var autoSizeOn: Bool { Prefs.object(forKey: Self.autoSizeKey) as? Bool ?? true }
    /// Shared-with-me and opened links belong to other people (and can be huge): sizes there only on request
    private func autoSizeAllowed(_ r: BrowseRoot) -> Bool { autoSizeOn && (r.kind == .remote || r.kind == .sharedDrive) }
    private func isDrive(_ r: BrowseRoot) -> Bool { engine.remote(named: r.remote)?.isDrive ?? false }

    /// Drive folder ID of spec:path when we know it (stable across moves / renames → better cache key). Learned from
    /// listings this session, else from earlier walks (so Recent backups / reveal after a relaunch find their number).
    private func folderID(_ r: BrowseRoot, _ p: String) -> String? {
        if p.isEmpty { return r.kind == .link ? r.folderID : r.kind == .sharedDrive ? r.driveID : nil }
        return knownIDs[r.spec + ":" + p] ?? FolderSizeStore.shared.idForPath(spec: r.spec, path: p)
    }

    private func sizeRecord(_ e: RemoteEntry) -> FolderSizeRecord? {
        guard let r = root else { return nil }
        return FolderSizeStore.shared.lookup(spec: r.spec, path: e.path, id: e.fileID)
    }

    static func duplicateDirs(_ list: [RemoteEntry]) -> Set<String> {
        var seen = Set<String>(), dup = Set<String>()
        for e in list where e.isDir { if !seen.insert(e.path).inserted { dup.insert(e.path) } }
        return dup
    }

    /// Folders that get no size of their own (shown as "—" with the reason; never walked automatically)
    private func uncountableReason(_ e: RemoteEntry) -> String? {
        guard e.isDir else { return nil }
        if e.isDriveShortcut {
            return L("快捷方式：大小算在原文件夹那边，这里不重复计算", "Shortcut — its size counts where the original lives, not here")
        }
        if dupPaths.contains(e.path) {
            return L("这里有同名的文件夹，没法分开计算大小", "Another folder here has the same name, so their sizes can't be told apart")
        }
        return nil
    }

    /// After a folder is listed: fill in what's missing with as little listing as possible.
    private func afterListing(_ r: BrowseRoot, _ p: String, _ list: [RemoteEntry]) {
        for e in list where e.isDir { if let id = e.fileID, !id.isEmpty { knownIDs[r.spec + ":" + e.path] = id } }
        let force = forceSizesOnListing
        forceSizesOnListing = false
        planSizes(r, p, list, force: force)
        updateSizeStatus()
    }

    /// Decide what to walk for the open folder.
    ///   · Its own total is derived from its files + its subfolders' sizes whenever all are known (no walk).
    ///   · A subfolder needs a walk when it has no size, an outdated one, or an old one (FolderSizeStore.ttl).
    ///   · At the top of a cloud, in very big folders, or when only a few subfolders need it: walk just those, one
    ///     by one (numbers appear folder by folder, nothing else is listed again). Otherwise one walk of the open
    ///     folder (a single sweep for many small folders).
    ///   · Very big subfolders (≥ 50,000 items) keep their number and are refreshed when opened, or with ↻.
    private func planSizes(_ r: BrowseRoot, _ p: String, _ list: [RemoteEntry], force: Bool = false) {
        deriveTotal(r, p, list)
        guard autoSizeAllowed(r) else { return }
        for t in planTargets(r, p, list, force: force) { requestWalk(r, t.path, id: t.id, manual: false) }
    }

    /// The walks planSizes asks for (separate so the self-test can check the decisions)
    private func planTargets(_ r: BrowseRoot, _ p: String, _ list: [RemoteEntry], force: Bool = false) -> [(path: String, id: String?)] {
        let store = FolderSizeStore.shared, sizer = FolderSizer.shared, now = Date()
        noRecordAfterWalk = noRecordAfterWalk.filter { now.timeIntervalSince($0.value) < 600 }
        let dups = Self.duplicateDirs(list)
        let dirs = list.filter { $0.isDir && !$0.isDriveShortcut && !dups.contains($0.path) }
        guard !dirs.isEmpty else { return [] }
        // A walk of this folder (or of one above it) is on its way: it covers every subfolder
        if sizer.covering(spec: r.spec, path: p) != nil { return [] }
        var needy: [RemoteEntry] = [], known = 0
        for c in dirs {
            let rec = store.lookup(spec: r.spec, path: c.path, id: c.fileID)
            known += rec?.weight ?? 0
            if sizer.pending.contains(where: { $0.target.spec == r.spec && $0.target.path == c.path }) { continue }
            guard let rec else {
                if sizer.recentlyFailed(.init(spec: r.spec, path: c.path)) || noRecordAfterWalk[r.spec + ":" + stableID(c)] != nil { continue }
                needy.append(c); continue
            }
            if rec.weight >= FolderSizeStore.bigWeight { continue }
            if force || !FolderSizeStore.isFresh(rec, now: now) { needy.append(c) }
        }
        guard !needy.isEmpty else { return [] }
        let parent = store.lookup(spec: r.spec, path: p, id: folderID(r, p))
        let big = p.isEmpty || max(parent?.weight ?? 0, known) >= FolderSizeStore.bigWeight
        if big || (needy.count <= 3 && dirs.count >= needy.count * 2) { return needy.map { ($0.path, $0.fileID) } }
        return sizer.recentlyFailed(.init(spec: r.spec, path: p)) ? [] : [(p, nil)]
    }

    /// The open folder's total = its own files + each subfolder's size, once every subfolder has one. At the top
    /// of a Drive this is how the total is made (the whole Drive is never listed in one go).
    private func deriveTotal(_ r: BrowseRoot, _ p: String, _ list: [RemoteEntry]) {
        let store = FolderSizeStore.shared
        var agg = FolderWalkMath.filesOnly(list)
        var oldest = Date(), outdated = false
        let dups = Self.duplicateDirs(list)
        for c in list where c.isDir && !c.isDriveShortcut {
            guard !dups.contains(c.path), let rec = store.lookup(spec: r.spec, path: c.path, id: c.fileID) else { return }
            agg.add(rec.agg)
            oldest = min(oldest, rec.computedAt)
            outdated = outdated || rec.isOutdated
        }
        let id = folderID(r, p)
        if let cur = store.lookup(spec: r.spec, path: p, id: id), cur.agg == agg, cur.isOutdated == outdated,
           cur.computedAt >= oldest.addingTimeInterval(-60) { return }
        store.storeSingle(spec: r.spec, path: p, id: id, agg, at: oldest, outdated: outdated)
    }

    private func requestWalk(_ r: BrowseRoot, _ p: String, id: String? = nil, manual: Bool) {
        if let id, !id.isEmpty, !p.isEmpty { knownIDs[r.spec + ":" + p] = id }
        FolderSizer.shared.request(.init(spec: r.spec, path: p), rootID: id ?? folderID(r, p),
                                   skipShortcuts: isDrive(r) && !crossesShortcut(r, p), manual: manual)
    }

    /// The path goes through a Drive shortcut: walks there must follow shortcuts, or the path doesn't exist
    private func crossesShortcut(_ r: BrowseRoot, _ p: String) -> Bool {
        var acc = ""
        for part in p.split(separator: "/") {
            acc = acc.isEmpty ? String(part) : acc + "/" + part
            if knownIDs[r.spec + ":" + acc]?.contains("\t") == true { return true }
        }
        return false
    }

    /// What the size column / tile shows for an entry
    private func sizeShown(_ e: RemoteEntry) -> SizeShown {
        if !e.isDir {
            if e.size < 0 {
                return SizeShown(text: "—", tip: L("Google 文档 / 表格 / 幻灯片没有固定大小，也不占用存储空间",
                                                    "Google Docs, Sheets and Slides have no fixed size and don't use storage"))
            }
            return SizeShown(text: Format.bytes(e.size))
        }
        guard let r = root else { return SizeShown(text: "—", unknown: true) }
        let sizer = FolderSizer.shared
        let rec = sizeRecord(e)
        let walk = sizer.covering(spec: r.spec, path: e.path)
        let refreshing = walk.map { w in rec.map { $0.computedAt < w.requestedAt || $0.isOutdated } ?? true } ?? false
        let waiting = refreshing && (walk.map(sizer.isPausedForTransfer) ?? false)
        if let rec {
            let files = FolderWalkMath.grouped(rec.files)
            var tip = L("\(files) 个文件 · \(FolderWalkMath.age(rec.computedAt))计算", "\(files) files · computed \(FolderWalkMath.age(rec.computedAt))")
            if rec.sizeless > 0 {
                tip += "\n" + L("另有 \(rec.sizeless) 个 Google 文档（不占空间，未计入）", "Plus \(rec.sizeless) Google Docs (no storage, not counted)")
            }
            if rec.isOutdated { tip += "\n" + L("之后里面有变化，这个数字可能已经不准", "Something inside changed since, so this may be out of date") }
            if waiting { tip += "\n" + L("传输结束后更新", "Updates when the transfer finishes") }
            else if refreshing { tip += "\n" + L("正在更新…", "Updating…") }
            else if rec.isOutdated { tip += "\n" + L("打开它就会更新，或右键 →「计算大小」", "Open it to update, or right-click → Calculate Size") }
            let text = rec.bytes == 0 && rec.sizeless > 0 ? "—" : (rec.isOutdated ? "≈ " : "") + Format.bytes(rec.bytes)
            return SizeShown(text: text, sizing: refreshing && !waiting, dim: (refreshing && !waiting) || rec.isOutdated, tip: tip)
        }
        if let reason = uncountableReason(e) { return SizeShown(text: "—", unknown: true, tip: reason) }
        if refreshing {
            if waiting { return SizeShown(text: "—", unknown: true, tip: L("传输结束后再计算", "Worked out when the transfer finishes")) }
            return SizeShown(text: "", sizing: true, tip: L("正在计算…", "Calculating…"))
        }
        if sizer.failures[.init(spec: r.spec, path: e.path)] != nil || sizer.failures[.init(spec: r.spec, path: path)] != nil {
            return SizeShown(text: "—", unknown: true, tip: L("计算失败，可以在底部状态栏重试", "Couldn't calculate — retry from the status bar"))
        }
        return SizeShown(text: "—", unknown: true, tip: L("还没计算 · 右键 →「计算大小」", "Not calculated yet · right-click → Calculate Size"))
    }

    private func sizerEvent(_ ev: FolderSizer.Event) {
        switch ev {
        case .changed:
            refreshVisibleSizes()
            updateSizeStatus()
        case let .finished(t, manual, rec, err, totalsOnly):
            if let r = root, t.spec == r.spec, pageState == .loaded, entriesKey == cacheKey,
               FolderWalkMath.isAncestorOrSelf(t.path, of: path) || FolderWalkMath.isAncestorOrSelf(path, of: t.path) {
                if err == nil && !totalsOnly {
                    // Covered by this walk but still no number: don't ask again on every listing
                    for c in allEntries where c.isDir && uncountableReason(c) == nil && FolderWalkMath.isAncestorOrSelf(t.path, of: c.path)
                        && sizeRecord(c) == nil { noRecordAfterWalk[r.spec + ":" + stableID(c)] = Date() }
                }
                planSizes(r, path, allEntries)     // derive the total; a too-big folder continues subfolder by subfolder
                if sortKey == "size" { applyFilterSort() } else { refreshVisibleSizes() }
                updateStatus()
            }
            updateSizeStatus()
            if let sheet = infoSheet, sheet.spec == t.spec, sheet.entry.path == t.path { sheet.showResult(rec, error: err) }
            if manual {
                let name = t.path.isEmpty ? (rootFor(spec: t.spec)?.title ?? t.spec) : (t.path as NSString).lastPathComponent
                if let rec {
                    setInfo(L("「\(name)」= ", "“\(name)” = ") + Format.bytes(rec.bytes)
                            + L("（\(FolderWalkMath.grouped(rec.files)) 个文件）", " (\(FolderWalkMath.grouped(rec.files)) files)"))
                } else if let err {
                    setWarning(L("计算「\(name)」失败：", "Couldn't size “\(name)”: ") + err)
                }
            }
            onTestSizerFinished?(t, rec, err)
        }
    }

    /// Bottom bar: this folder's total + its age, or what's being worked on right now
    private func updateSizeStatus() {
        guard let r = root, pageState == .loaded, r.kind != .nas else { sizeBox.isHidden = true; sizeSpinner.stopAnimation(nil); return }
        let sizer = FolderSizer.shared, store = FolderSizeStore.shared
        let rec = store.lookup(spec: r.spec, path: path, id: folderID(r, path))
        let failed = sizer.failures[.init(spec: r.spec, path: path)]
        let countable = allEntries.filter { $0.isDir && uncountableReason($0) == nil }
        // Being worked on: a walk of this folder (or one above it), or walks of its subfolders one by one
        let whole = sizer.covering(spec: r.spec, path: path).flatMap { w in
            (rec.map { $0.computedAt < w.requestedAt || $0.isOutdated } ?? true) ? w : nil
        }
        let childWalks = sizer.pending.filter { $0.target.spec == r.spec && !$0.target.path.isEmpty && FolderWalkMath.parent($0.target.path) == path }
        let active = (whole.map { [$0] } ?? []) + childWalks
        let waiting = !active.isEmpty && active.allSatisfy(sizer.isPausedForTransfer)
        let total = rec.map { $0.bytes == 0 && $0.sizeless > 0 ? "—" : Format.bytes($0.bytes) }
        let age = rec.map { FolderWalkMath.age($0.computedAt) } ?? ""
        let approx = (rec?.isOutdated ?? false) ? "≈ " : ""
        var text = "", tip: String? = nil, spin = false, action = SizeAction.none
        if !active.isEmpty && waiting {
            if let total {
                text = L("合计 \(approx)\(total)（\(age)）· 传输结束后更新", "Total \(approx)\(total) (\(age)) · updates after the transfer")
            } else {
                text = L("传输结束后再计算文件夹大小", "Folder sizes are worked out after the transfer")
            }
            tip = L("自动计算会等传输结束，免得和上传抢 Google Drive 的请求额度", "Automatic sizing waits so it doesn't compete with the upload for Google Drive's request budget")
            action = .calculateNow
        } else if !active.isEmpty {
            spin = true
            if let w = whole {
                let n = FolderWalkMath.grouped(w.listed)
                if let total {
                    text = L("合计 \(approx)\(total)（\(age)）· 正在更新 · 已扫描 \(n) 项", "Total \(approx)\(total) (\(age)) · updating · \(n) items scanned")
                } else {
                    text = L("正在计算 \(countable.count) 个文件夹的大小 · 已扫描 \(n) 项", "Sizing \(countable.count) folders · \(n) items scanned")
                }
            } else {
                let busy = Set(childWalks.map(\.target.path))
                let done = countable.filter { !busy.contains($0.path) && sizeRecord($0) != nil }.count
                let m = countable.count
                if let total {
                    text = L("合计 \(approx)\(total) · 正在计算文件夹大小（\(done) / \(m)）", "Total \(approx)\(total) · sizing \(done) of \(m) folders")
                } else {
                    text = L("正在计算文件夹大小（\(done) / \(m)）", "Sizing \(done) of \(m) folders")
                }
            }
            if sizer.transferring { text += L(" · 传输中，已放慢", " · slowed for the transfer") }
            text += "…"
            tip = L("只读取文件列表，不下载任何内容", "Reads the file list only — nothing is downloaded")
        } else if let rec, let total {
            if rec.isOutdated {
                text = L("合计约 \(total) · 之后有变化（\(age)）", "Total ≈ \(total) · changed since (\(age))")
            } else {
                text = L("合计 \(total) · \(FolderWalkMath.grouped(rec.files)) 个文件 · \(age)",
                         "Total \(total) · \(FolderWalkMath.grouped(rec.files)) files · \(age)")
            }
            tip = FolderWalkMath.grouped(Int(clamping: rec.bytes)) + L(" 字节", " bytes")
                + (rec.sizeless > 0 ? "\n" + L("另有 \(rec.sizeless) 个 Google 文档（不占空间）", "Plus \(rec.sizeless) Google Docs (no storage)") : "")
            action = .recalc
        } else if let failed {
            text = L("文件夹大小没算出来", "Couldn't calculate folder sizes"); tip = failed; action = .retry
        } else if !countable.isEmpty {
            text = autoSizeAllowed(r) ? "" : (r.kind == .remote ? L("自动计算大小已关闭", "Automatic sizes are off")
                                                                 : L("共享位置不自动计算大小", "Sizes aren't automatic here"))
            action = .calculate
        }
        sizeBox.isHidden = text.isEmpty && action == .none
        sizeLabel.stringValue = text
        sizeLabel.isHidden = text.isEmpty
        sizeLabel.toolTip = tip
        if spin && !reduceMotion { sizeSpinner.startAnimation(nil) } else { sizeSpinner.stopAnimation(nil) }
        if action != sizeActionKind {
            sizeActionKind = action
            switch action {
            case .none: break
            case .recalc:
                sizeAction.setTitle(""); sizeAction.setSymbol("arrow.clockwise")
                sizeAction.toolTip = L("重新计算这里的文件夹大小", "Recalculate folder sizes here")
            case .retry:
                sizeAction.setSymbol(nil); sizeAction.setTitle(L("重试", "Retry")); sizeAction.toolTip = nil
            case .calculate:
                sizeAction.setSymbol("sum"); sizeAction.setTitle(L("计算大小", "Calculate sizes"))
                sizeAction.toolTip = L("把这里每个文件夹的大小都算出来（只读取列表）", "Work out the size of every folder here (reads the list only)")
            case .calculateNow:
                sizeAction.setSymbol(nil); sizeAction.setTitle(L("现在计算", "Calculate now"))
                sizeAction.toolTip = L("不等传输结束，现在就算（会稍微占用一点上传的请求额度）",
                                       "Don't wait for the transfer (uses a little of the upload's request budget)")
            }
        }
        sizeAction.isHidden = action == .none
    }

    private func sizeActionTapped() {
        guard let r = root else { return }
        if sizeActionKind == .calculateNow {
            // Run the waiting work now, as if asked for by hand
            let sizer = FolderSizer.shared
            for w in sizer.pending where !w.manual && w.target.spec == r.spec
                && (FolderWalkMath.isAncestorOrSelf(w.target.path, of: path) || FolderWalkMath.parent(w.target.path) == path) {
                sizer.request(w.target, rootID: w.rootID, skipShortcuts: w.skipShortcuts, manual: true)
            }
            return
        }
        requestWalk(r, path, manual: true)
    }

    /// Update only the size cells on screen (no reload, so selection / scroll / hover stay put)
    private func refreshVisibleSizes() {
        guard !entries.isEmpty else { return }
        if shownGrid {
            for ip in collection.indexPathsForVisibleItems() where ip.item < entries.count && entries[ip.item].isDir {
                if let item = collection.item(at: ip) as? FileTileItem { applySize(item.tile, entries[ip.item]) }
            }
        } else {
            let col = table.column(withIdentifier: NSUserInterfaceItemIdentifier("size"))
            let rows = table.rows(in: table.visibleRect)
            guard col >= 0, rows.length > 0 else { return }
            table.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<(rows.location + rows.length)), columnIndexes: IndexSet(integer: col))
        }
    }

    /// Re-configure everything on screen (thumbnails / durations / badges arrived) without touching selection
    private func refreshVisibleCells() {
        if shownGrid {
            for ip in collection.indexPathsForVisibleItems() where ip.item < entries.count {
                if let item = collection.item(at: ip) as? FileTileItem { configure(item, entries[ip.item]) }
            }
        } else {
            let rows = table.rows(in: table.visibleRect)
            guard rows.length > 0 else { return }
            table.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<(rows.location + rows.length)),
                             columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        }
    }

    // MARK: 变化之后：只作废真正变了的缓存

    /// Something changed under spec: `dirs` gained / lost items, `subtrees` were moved, renamed or deleted.
    /// Marks exactly the folder sizes that are now wrong as outdated (moved / deleted ones are dropped), drops the
    /// affected listings (never everything) and refreshes the view. A walk already running is left to finish: the
    /// store sees the change happened after it started and keeps its numbers marked outdated, so the next plan
    /// walks just what changed.
    private func didMutate(spec: String, dirs: [String], subtrees: [String] = [], own: Bool = true) {
        FolderSizeStore.shared.invalidate(spec: spec, dirs: dirs, subtrees: subtrees)
        // Browse's own changes (not Organize's, which it applies itself) make Organize's scans of them stale
        if own { OrganizerStore.shared.noteBrowseChange(spec: spec, dirs: dirs, subtrees: subtrees) }
        func under(_ p: String) -> Bool { subtrees.contains { !$0.isEmpty && (p == $0 || p.hasPrefix($0 + "/")) } }
        let prefix = spec + ":"
        for k in Array(cache.keys) where k.hasPrefix(prefix) {
            let p = String(k.dropFirst(prefix.count))
            if dirs.contains(p) || under(p) { cache[k] = nil; metaCache[k] = nil }
        }
        for k in Array(knownIDs.keys) where k.hasPrefix(prefix) && under(String(k.dropFirst(prefix.count))) { knownIDs[k] = nil }
        noRecordAfterWalk = [:]
        if spec == root?.spec { reload() }
    }

    /// Uploads (and cloud-to-cloud copies) that finished since last time: their destination folders and everything
    /// above them are now outdated. Observed through engine.uiChange; QueueEngine needs no hooks for this.
    private func absorbFinishedUploads() {
        let store = FolderSizeStore.shared
        let mark = store.uploadWatermark ?? .distantPast
        var newest = mark
        var touched: [(spec: String, path: String)] = []
        for j in engine.jobs + engine.history where (j.direction == .upload || j.direction == .remote) && j.status.isFinal {
            guard let done = j.finishedAt, done > mark, let (spec, p) = BrowseFormat.splitFs(j.destFs) else { continue }
            // `before: done`: a walk that started after the upload finished already counts it
            store.invalidate(spec: spec, dirs: [p], before: done)
            touched.append((spec, p))
            newest = max(newest, done)
        }
        guard newest > mark else { return }
        store.setUploadWatermark(newest)
        noRecordAfterWalk = [:]
        var reloadCurrent = false
        for t in touched {
            let prefix = t.spec + ":"
            for k in Array(cache.keys) where k.hasPrefix(prefix) {
                let kp = String(k.dropFirst(prefix.count))
                if kp == t.path || kp == FolderWalkMath.parent(t.path) || kp.hasPrefix(t.path + "/") { cache[k] = nil; metaCache[k] = nil }
            }
            if t.spec == root?.spec && (FolderWalkMath.isAncestorOrSelf(path, of: t.path) || FolderWalkMath.isAncestorOrSelf(t.path, of: path)) {
                reloadCurrent = true
            }
        }
        if reloadCurrent { reload() } else { refreshVisibleSizes(); updateSizeStatus() }
    }

    private func engineTick() {
        FolderSizer.shared.pump()   // a transfer starting / ending pauses / resumes automatic walks
        absorbFinishedUploads()
        if currentSidebarSignature() != sidebarSignature {
            if view.window != nil { engine.refreshAllSharedDrives(); engine.refreshAccountEmails() }   // a newly connected account (throttled)
            rebuildSources()
            // The engine came up after this page did: open the first cloud now instead of saying "not connected"
            if root == nil, let first = firstRoot() { go(first, path: pendingStartPath, record: false); pendingStartPath = "" }
        } else if Date().timeIntervalSince(lastAgeRefresh) > 30 {
            refreshRecentAges()
        }
        applyPendingReveal()
        let busy = FolderSizer.shared.transferring
        if busy != lastTransferring {
            lastTransferring = busy
            refreshVisibleSizes()   // spinners ↔ "after the transfer"
        }
        updateSizeStatus()
    }

    // MARK: 排序 / 显示

    private func applyFilterSort() {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        var list = q.isEmpty ? allEntries : allEntries.filter { $0.name.lowercased().contains(q) }
        mediaHidden = 0
        if Prefs.bool(forKey: Self.mediaOnlyKey) {
            let shown = list.filter { $0.isDir || $0.isImage || $0.isVideo }
            mediaHidden = list.count - shown.count
            list = shown
        }
        var folderBytes: [String: Int64] = [:]
        if sortKey == "size" { for e in list where e.isDir { folderBytes[e.path] = sizeRecord(e)?.bytes ?? -1 } }
        let key = sortKey
        func less(_ a: RemoteEntry, _ b: RemoteEntry) -> Bool {
            let byName = a.name.localizedStandardCompare(b.name) == .orderedAscending
            switch key {
            case "size":
                let sa = a.isDir ? folderBytes[a.path] ?? -1 : a.size, sb = b.isDir ? folderBytes[b.path] ?? -1 : b.size
                return sa == sb ? byName : sa < sb
            case "date":
                let da = a.modTime ?? .distantPast, db = b.modTime ?? .distantPast
                return da == db ? byName : da < db
            case "kind": return a.ext == b.ext ? byName : a.ext < b.ext
            default: return byName
            }
        }
        let asc = sortAsc
        list.sort { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return asc ? less(a, b) : less(b, a)
        }
        setEntries(list)
    }

    private func stableID(_ e: RemoteEntry) -> String { e.fileID ?? e.path }
    private func matches(_ e: RemoteEntry, _ ids: Set<String>) -> Bool {
        ids.contains(e.path) || (e.fileID.map { ids.contains($0) } ?? false)
    }

    /// Every change of what's listed goes through here: the selection follows the items (stable ID), not the row
    /// numbers, so streaming sizes re-sorting the list never moves the selection to another file.
    private func setEntries(_ list: [RemoteEntry]) {
        let key = cacheKey
        var ids = Set(selected().map(stableID))
        var restoreY: CGFloat? = nil
        var revealSelection = false
        if let pr = pendingRestore, pr.key == key, pageState == .loaded {
            ids = Set(pr.selection); restoreY = pr.scrollY
            revealSelection = pr.scrollY == nil && !pr.selection.isEmpty
            pendingRestore = nil
        }
        let folderChanged = key != shownKey
        shownKey = key
        if folderChanged && restoreY == nil && !revealSelection { ids = [] }
        entries = list
        reloadViews()
        let rows = entries.indices.filter { matches(entries[$0], ids) }
        applySelection(rows)
        if let y = restoreY { setScrollY(y) }
        else if revealSelection, let f = rows.first { scrollTo(f) }
        else if folderChanged { scrollToTop() }
        updateStatus()
    }

    private func reloadViews() {
        if shownGrid { collection.reloadData() } else { table.reloadData() }
        updateEmptyState()
        updateStatus()
    }

    private func applySelection(_ rows: [Int]) {
        applyingSelection = true
        if shownGrid { collection.selectionIndexPaths = Set(rows.map { IndexPath(item: $0, section: 0) }) }
        else { table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false) }
        applyingSelection = false
    }

    private var activeScroll: NSScrollView { shownGrid ? gridScroll : listScroll }
    private func scrollY() -> CGFloat { activeScroll.contentView.bounds.origin.y }
    private func setScrollY(_ y: CGFloat) {
        let sv = activeScroll
        sv.layoutSubtreeIfNeeded()
        guard let doc = sv.documentView else { return }
        let top = -sv.contentView.contentInsets.top
        let maxY = max(top, doc.frame.height - sv.contentView.bounds.height)
        sv.contentView.scroll(to: NSPoint(x: 0, y: min(max(top, y), maxY)))
        sv.reflectScrolledClipView(sv.contentView)
    }
    private func scrollTo(_ row: Int) {
        guard row < entries.count else { return }
        if shownGrid {
            gridScroll.layoutSubtreeIfNeeded()
            collection.scrollToItems(at: [IndexPath(item: row, section: 0)], scrollPosition: .nearestHorizontalEdge)
        } else { table.scrollRowToVisible(row) }
    }
    private func scrollToTop() {
        if shownGrid { collection.scroll(.zero) } else if !entries.isEmpty { table.scrollRowToVisible(0) }
    }

    private var searching: Bool { !searchField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty }
    private var folderName: String { path.isEmpty ? (root?.title ?? "") : (path as NSString).lastPathComponent }

    /// Loading, empty, failed and not-connected states (with what to do next)
    private func updateEmptyState() {
        emptyButtons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var icon = "tray", title = "", sub = "", busy = false
        switch pageState {
        case .noRemote:
            icon = "icloud.slash"
            title = L("还没有连接网盘", "No cloud connected yet")
            sub = L("连接 Google Drive 之后，就能在这里像访达一样浏览、预览和整理网盘里的文件，或者在左下角打开一个分享链接。",
                    "Connect Google Drive to browse, preview and organise your files here, just like in Finder, or open a shared link (bottom left).")
            emptyButtons.addArrangedSubview(CFButton(L("设置 Google Drive…", "Set Up Google Drive…"), style: .primary, size: .small, symbol: "arrow.right") {
                NotificationCenter.default.post(name: .cfShowOnboarding, object: nil)
            })
        case .loading:
            busy = true
            title = L("正在读取「\(folderName)」…", "Loading “\(folderName)”…")
            if let s = loadingSince, Date().timeIntervalSince(s) > 3 {
                sub = L("这个文件夹东西很多，还在读取…", "Large folder, still loading…")
            }
        case .failed(let msg):
            icon = "exclamationmark.triangle"
            title = L("读取失败", "Couldn't load this folder")
            sub = (msg.isEmpty ? "" : msg + "\n") + L("可能没有权限，或者网络有问题。", "You may not have access, or the network is down.")
            emptyButtons.addArrangedSubview(CFButton(L("重试", "Retry"), style: .secondary, size: .small, symbol: "arrow.clockwise") { [weak self] in
                self?.retryLoad()
            })
            if engine.authProblem != nil {
                emptyButtons.addArrangedSubview(CFButton(L("重新连接", "Reconnect"), style: .primary, size: .small) { [weak self] in
                    self?.rootSplit?.reconnectBestWay()
                })
            }
        case .loaded:
            if !entries.isEmpty {
                emptyView.isHidden = true
                emptySpinner.stopAnimation(nil)
                return
            }
            if mediaHidden > 0 {
                // Not empty: "Show only photos & videos" hides everything here
                icon = searching ? "magnifyingglass" : "photo.on.rectangle"
                title = searching ? L("没有匹配的照片或视频", "No matching photos or videos") : L("这里没有照片或视频", "No photos or videos here")
                sub = (mediaHidden == 1 ? L("另有 1 个其它文件被隐藏了（现在只显示照片和视频）。", "1 other file is hidden (showing photos & videos only).") : L("另有 \(mediaHidden) 个其它文件被隐藏了（现在只显示照片和视频）。", "\(mediaHidden) other files are hidden (showing photos & videos only)."))
                emptyButtons.addArrangedSubview(CFButton(L("显示全部文件", "Show All Files"), style: .secondary, size: .small, symbol: "eye") { [weak self] in
                    self?.menuToggleMediaOnly()
                })
            } else if searching {
                icon = "magnifyingglass"
                title = L("没有匹配的文件", "No matches")
                sub = L("搜索只查当前文件夹。", "Search looks in this folder only.")
            } else {
                title = L("这个文件夹是空的", "This folder is empty")
                sub = root?.kind == .sharedWithMe && path.isEmpty ? ""
                    : L("把文件或文件夹从访达拖进来就能上传到这里", "Drag files or folders here from Finder to upload them")
            }
        }
        let spin = busy && !reduceMotion
        emptyIcon.image = NSImage(systemSymbolName: busy ? "hourglass" : icon, accessibilityDescription: nil)
        emptyIcon.isHidden = spin
        if spin { emptySpinner.startAnimation(nil) } else { emptySpinner.stopAnimation(nil) }
        emptyTitle.stringValue = title
        emptySub.stringValue = sub
        emptySub.isHidden = sub.isEmpty
        emptyButtons.isHidden = emptyButtons.arrangedSubviews.isEmpty
        emptyView.isHidden = false
    }

    private func updateStatus() {
        let sel = selected()
        guard pageState == .loaded else { statusLabel.stringValue = ""; shareBtn.isEnabled = false; return }
        let dirs = entries.filter(\.isDir).count, files = entries.count - dirs
        var s = L("\(entries.count) 项（\(dirs) 个文件夹，\(files) 个文件）", "\(entries.count) items (\(dirs) folders, \(files) files)")
        if mediaHidden > 0 {
            // "Show only photos & videos" is on: say so (short, so it survives the status bar truncating)
            s = L("\(entries.count) 项 · \(mediaHidden) 个文件已隐藏（只显示照片和视频）", "\(entries.count) items · \(mediaHidden) hidden (photos & videos only)")
        }
        if !sel.isEmpty {
            var bytes: Int64 = 0, unknown = false
            for e in sel {
                if e.isDir { if let rec = sizeRecord(e) { bytes += rec.bytes } else { unknown = true } }
                else if e.size > 0 { bytes += e.size }
            }
            let b = bytes > 0 ? " · " + (unknown ? "≥ " : "") + Format.bytes(bytes) : ""
            s = L("已选 \(sel.count) 项", "\(sel.count) selected") + b + "  /  " + s
        }
        statusLabel.stringValue = s
        statusLabel.toolTip = s
        statusLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(sel.isEmpty ? 450 : 600), for: .horizontal)
        shareBtn.isEnabled = (root.map(isDrive) ?? false) && sel.count <= 1
    }

    private func isBackupDest(_ e: RemoteEntry) -> Bool {
        guard e.isDir, let r = root, r.kind == .remote || r.kind == .sharedDrive, engine.defaultDestRemote == r.spec else { return false }
        return e.path == engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    // MARK: 网格数据源

    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let item = cv.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("tile"), for: ip) as! FileTileItem
        guard ip.item < entries.count else { return item }
        configure(item, entries[ip.item])
        return item
    }

    private func configure(_ item: FileTileItem, _ e: RemoteEntry) {
        item.path = e.path
        let t = item.tile
        t.nameLabel.stringValue = e.name
        t.nameLabel.toolTip = e.name
        let m = e.fileID.flatMap { meta[$0] }
        applySize(t, e)
        t.setDuration(e.isVideo ? m?.durationMs : nil)
        t.setShared((m?.shared ?? false) && root?.kind == .remote)
        t.setDestination(isBackupDest(e))
        if let img = ThumbnailStore.shared.cached(thumbKey(e)) {
            t.imageView.image = img; t.hasThumbnail = true
        } else {
            t.imageView.image = FileIcons.icon(for: e); t.hasThumbnail = false
            loadThumb(for: e, item: item)
        }
        t.needsLayout = true
    }

    private func applySize(_ t: FileTileView, _ e: RemoteEntry) {
        let s = sizeShown(e)
        // Tiles stay quiet for folders nobody sized yet (the list view shows "—")
        t.setSize(s.unknown ? "" : s.text, sizing: s.sizing, dim: s.dim, reduceMotion: reduceMotion)
        t.detailLabel.toolTip = s.tip
    }

    private func thumbPx() -> Int { tileWidth > 160 ? 640 : 400 }
    private func thumbKey(_ e: RemoteEntry) -> String { "\(root?.spec ?? ""):\(e.path)@\(thumbPx())" }

    private func canThumb(_ e: RemoteEntry) -> Bool {
        if e.isDir { return false }
        if root?.kind == .nas { return e.isImage && e.size > 0 && e.size <= 25_000_000 }
        if let fid = e.fileID, meta[fid]?.thumbnailLink != nil { return true }
        return e.isImage || e.isVideo || e.ext == "pdf"
    }

    private func loadThumb(for e: RemoteEntry, item: FileTileItem?) {
        guard canThumb(e), let r = root else { return }
        let key = thumbKey(e), px = thumbPx()
        let link = e.fileID.flatMap { meta[$0]?.thumbnailLink }
        Task { [weak self] in
            guard let self else { return }
            let img = await ThumbnailStore.shared.load(key) { [weak self] in
                guard let self else { return nil }
                if r.kind == .nas {   // small images straight from the NAS, scaled down here
                    guard let abs = NASPaths.absolute(e.path), let c = NASLink.shared.apiClient,
                          let d = try? await c.fileData(abs), let src = NSImage(data: d) else { return nil }
                    return NASThumb.scaled(src, px: CGFloat(px))
                }
                if let fid = e.fileID, let link {
                    return await self.engine.driveThumbnail(remote: r.remote, fileID: fid, link: link, px: px)
                }
                if let lp = await self.engine.localPath(remote: r.remote, path: e.path) {
                    return await ThumbnailStore.quickLook(path: lp, px: CGFloat(px) / 2)
                }
                return nil
            }
            guard let img else { return }
            if let item, item.path == e.path {
                item.tile.imageView.image = img; item.tile.hasThumbnail = true; item.tile.needsLayout = true
            } else if !self.shownGrid, let row = self.entries.firstIndex(where: { $0.path == e.path }) {
                self.table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
            }
        }
    }

    private func loadVisibleThumbs() {
        for ip in collection.indexPathsForVisibleItems() where ip.item < entries.count {
            if let item = collection.item(at: ip) as? FileTileItem, !item.tile.hasThumbnail { loadThumb(for: entries[ip.item], item: item) }
        }
    }

    func collectionView(_ cv: NSCollectionView, didSelectItemsAt ips: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ cv: NSCollectionView, didDeselectItemsAt ips: Set<IndexPath>) { updateStatus() }

    private func selectionChanged() {
        updateStatus()
        if !applyingSelection { PreviewController.shared.follow(selectedFirst()) }
    }

    // 拖出：每个项目一个「文件承诺」（拖到访达 = 下载），同时带 App 内移动用的数据
    func collectionView(_ cv: NSCollectionView, canDragItemsAt ips: Set<IndexPath>, with event: NSEvent) -> Bool { true }
    func collectionView(_ cv: NSCollectionView, pasteboardWriterForItemAt ip: IndexPath) -> NSPasteboardWriting? {
        ip.item < entries.count ? promise(for: entries[ip.item]) : nil
    }

    func collectionView(_ cv: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath ip: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard let r = root else { return [] }
        let idx = ip.pointee.item
        if op.pointee == .on, idx < entries.count, entries[idx].isDir {
            let o = dropOperation(info, root: r, dir: entries[idx].path)
            if !o.isEmpty { armItemSpring(entries[idx]); return o }
        }
        cancelItemSpring()
        // 其他位置 = 放到当前文件夹
        op.pointee = .before
        return dropOperation(info, root: r, dir: path)
    }

    func collectionView(_ cv: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath ip: IndexPath,
                        dropOperation op: NSCollectionView.DropOperation) -> Bool {
        cancelItemSpring()
        guard let r = root else { return false }
        let target = (op == .on && ip.item < entries.count && entries[ip.item].isDir) ? entries[ip.item].path : path
        return handleDrop(info, root: r, dir: target)
    }

    // MARK: 列表数据源

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tv: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard row < entries.count, let id = column?.identifier.rawValue else { return nil }
        let e = entries[row]
        if id == "name" {
            let cell = (tv.makeView(withIdentifier: NSUserInterfaceItemIdentifier("nameCell"), owner: self) as? BrowseNameCell) ?? {
                let c = BrowseNameCell(); c.identifier = NSUserInterfaceItemIdentifier("nameCell"); return c
            }()
            cell.label.stringValue = e.name
            cell.setDestination(isBackupDest(e))
            if let img = ThumbnailStore.shared.cached(thumbKey(e)) { cell.icon.image = img }
            else { cell.icon.image = FileIcons.icon(for: e); loadThumb(for: e, item: nil) }
            return cell
        }
        if id == "size" {
            let cell = (tv.makeView(withIdentifier: NSUserInterfaceItemIdentifier("sizeCell"), owner: self) as? BrowseSizeCell) ?? {
                let c = BrowseSizeCell(); c.identifier = NSUserInterfaceItemIdentifier("sizeCell"); return c
            }()
            let s = sizeShown(e)
            cell.set(s.text, sizing: s.sizing, dim: s.dim || s.unknown, reduceMotion: reduceMotion)
            cell.toolTip = s.tip
            return cell
        }
        let cell = (tv.makeView(withIdentifier: NSUserInterfaceItemIdentifier(id), owner: self) as? BrowseTextCell) ?? {
            let c = BrowseTextCell(); c.identifier = NSUserInterfaceItemIdentifier(id); return c
        }()
        let l = cell.label
        l.textColor = .secondaryLabelColor
        switch id {
        case "kind":
            var k = FileIcons.kind(e)
            if e.isVideo, let ms = e.fileID.flatMap({ meta[$0]?.durationMs }) { k += " · " + Format.timecode(Double(ms) / 1000) }
            l.stringValue = k; l.font = .systemFont(ofSize: 12); l.alignment = .left
        default: l.stringValue = Format.dateShort(e.modTime); l.font = Typo.number(12); l.alignment = .left
        }
        return cell
    }

    func tableViewSelectionDidChange(_ n: Notification) { selectionChanged() }

    func tableView(_ tv: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard let d = tv.sortDescriptors.first, let k = d.key else { return }
        sortKey = k; sortAsc = d.ascending
        Prefs.set(k, forKey: "cf.browseSort")
        applyFilterSort()
    }

    func tableView(_ tv: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        row < entries.count ? promise(for: entries[row]) : nil
    }

    func tableView(_ tv: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard let r = root else { return [] }
        if op == .on, row < entries.count, entries[row].isDir {
            let o = dropOperation(info, root: r, dir: entries[row].path)
            if !o.isEmpty { armItemSpring(entries[row]); return o }
        }
        cancelItemSpring()
        tv.setDropRow(-1, dropOperation: .on)
        return dropOperation(info, root: r, dir: path)
    }

    func tableView(_ tv: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        cancelItemSpring()
        guard let r = root else { return false }
        let target = (row >= 0 && row < entries.count && entries[row].isDir) ? entries[row].path : path
        return handleDrop(info, root: r, dir: target)
    }

    // MARK: 拖放

    private func promise(for e: RemoteEntry) -> NSPasteboardWriting {
        let type = e.isDir ? UTType.folder.identifier : (UTType(filenameExtension: e.ext) ?? .data).identifier
        let p = RemotePromiseProvider(fileType: type, delegate: self)
        let item = DragItem(spec: root?.spec ?? "", path: e.path, name: e.name, isDir: e.isDir, size: e.size)
        p.userInfo = item.path
        p.payload = try? JSONEncoder().encode(item)
        promisedItems[e.path] = (item, e)
        return p
    }
    private var promisedItems: [String: (DragItem, RemoteEntry)] = [:]

    private func dragItems(_ info: NSDraggingInfo) -> [DragItem] {
        (info.draggingPasteboard.pasteboardItems ?? []).compactMap { pi in
            pi.data(forType: .cfRemoteItem).flatMap { try? JSONDecoder().decode(DragItem.self, from: $0) }
        }
    }
    private func hasFileURLs(_ info: NSDraggingInfo) -> Bool {
        info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// What dropping here would do: .move (items from the same drive), .copy (upload from Finder, or items from another
    /// account / drive — those ask first, copying by default) or nothing
    private func dropOperation(_ info: NSDraggingInfo, root r: BrowseRoot, dir: String) -> NSDragOperation {
        if r.kind == .sharedWithMe && dir.isEmpty { return [] }     // "Shared with me" itself isn't a folder
        let items = dragItems(info)
        // The NAS ↔ anything else: copy, or move with ⌥ (FILES.md); NAS roots themselves take drops only with one root
        let optionHeld = NSEvent.modifierFlags.contains(.option)
        if r.kind == .nas && dir.isEmpty && NASPaths.roots.count > 1 { return [] }
        if r.kind == .nas, items.isEmpty { return hasFileURLs(info) ? (optionHeld ? .move : .copy) : [] }
        if let from = items.first?.spec, (from == NASPaths.spec) != (r.kind == .nas) {
            if r.kind == .link || r.kind == .sharedWithMe && dir.isEmpty { return [] }
            if r.kind != .nas && engine.remote(named: r.remote)?.isDrive != true && !(isTestDataDir && engine.remote(named: r.remote)?.type == "alias") { return [] }
            return optionHeld ? .move : .copy
        }
        if items.isEmpty { return hasFileURLs(info) ? .copy : [] }
        if items.allSatisfy({ $0.spec == r.spec && FolderWalkMath.parent($0.path) == dir }) { return [] }   // already there
        if items.contains(where: { $0.spec == r.spec && $0.isDir && FolderWalkMath.isAncestorOrSelf($0.path, of: dir) }) { return [] }
        if let from = items.first?.spec, CrossDrop.crosses(from: from, to: r.spec) { return .copy }
        return .move
    }

    private func handleDrop(_ info: NSDraggingInfo, root r: BrowseRoot, dir: String) -> Bool {
        guard !dropOperation(info, root: r, dir: dir).isEmpty else { return false }
        let items = dragItems(info)
        let where_ = dir.isEmpty ? r.title : (dir as NSString).lastPathComponent
        let move = NSEvent.modifierFlags.contains(.option)
        // The NAS and something else: routed per FILES.md (after the drag has finished, so sheets aren't run inside it)
        if let fromSpec = items.first?.spec, (fromSpec == NASPaths.spec) != (r.kind == .nas) {
            let same = items.filter { $0.spec == fromSpec }
            DispatchQueue.main.async { [weak self] in self?.nasCrossDrop(same, fromSpec: fromSpec, to: r, dir: dir, where_: where_, move: move) }
            return true
        }
        if r.kind == .nas, items.isEmpty {
            let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            guard !urls.isEmpty, let abs = NASPaths.absolute(dir) else { return false }
            DispatchQueue.main.async { [weak self] in self?.finderToNAS(urls, dir: abs, where_: where_, move: move) }
            return true
        }
        if let fromSpec = items.first?.spec {
            let same = items.filter { $0.spec == fromSpec }
            if CrossDrop.crosses(from: fromSpec, to: r.spec) {
                // Another account / between My Drive and a Shared drive: everything goes through this Mac → ask first
                // (after the drag has finished, so the sheet isn't run inside the drag session)
                DispatchQueue.main.async { [weak self] in self?.confirmCrossDrop(same, fromSpec: fromSpec, to: r, dir: dir, where_: where_) }
                return true
            }
            // App 内拖动 = 移动（同一个账号 / 同一个网盘里：服务器端移动，几乎瞬间完成）
            moveDropped(same, fromSpec: fromSpec, to: r, dir: dir, where_: where_)
            return true
        }
        // 从访达拖进来 = 上传到这个文件夹
        let urls = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        let rest = r.kind == .remote || r.kind == .sharedDrive ? engine.sendCardsToSheet(urls, remote: r.spec, root: dir) : urls   // cards: name the shoot first
        guard !rest.isEmpty else { return true }
        engine.addUploadJobs(sources: rest, destRemote: r.spec, destPath: dir, intoChosenFolder: true)
        let day = UploadNaming.chosenLayout == .daily ? " / " + UploadNaming.dateFolder() : ""   // Settings → Where uploads go
        setInfo(L("已加入 \(rest.count) 个上传任务 → ", "Queued \(rest.count) upload(s) → ") + where_ + day)
        return true
    }

    /// Drag-and-drop moves and Move to…: same-named items already in the destination ask first (they used to be
    /// replaced without a word), then performMove.
    private func moveDropped(_ items: [DragItem], fromSpec: String, to r: BrowseRoot, dir: String, where_: String) {
        let moving = items.map { RemoteEntry(name: $0.name, path: $0.path, size: $0.size, isDir: $0.isDir, modTime: nil) }
        guard !moving.isEmpty else { return }
        setInfo(L("正在移动 \(moving.count) 项到「\(where_)」…", "Moving \(moving.count) item(s) to “\(where_)”…"))
        spinner.startAnimation(nil)
        Task { [weak self] in
            guard let self else { return }
            var go = moving, names: [String: String] = [:]
            if let existing = await self.engine.listPath(remote: r.spec, path: dir) {
                let clash = MovePlan.collisions(moving, fromSpec: fromSpec, toSpec: r.spec, toDir: dir, existing: existing)
                if !clash.isEmpty {
                    self.spinner.stopAnimation(nil)
                    let newNames = MovePlan.keepBothNames(clash, moving: moving, existing: existing)
                    let example = clash.first.flatMap { newNames[$0.path] } ?? ""
                    switch await self.askMoveConflict(clash, total: moving.count, where_: where_, drive: self.isDrive(r), example: example) {
                    case nil:
                        self.setInfo(L("已取消移动", "Move canceled")); self.movesFinished += 1; return
                    case .keepBoth?: names = newNames
                    case .replace?: break
                    case .skip?:
                        let skip = Set(clash.map(\.path)); go = moving.filter { !skip.contains($0.path) }
                    }
                }
            }
            guard !go.isEmpty else { self.spinner.stopAnimation(nil); self.setInfo(L("没有移动任何项目", "Nothing was moved")); self.movesFinished += 1; return }
            self.performMove(go, fromSpec: fromSpec, toSpec: r.spec, toDir: dir, names: names, where_: where_)
        }
    }

    /// Keep Both / Replace / Skip (only when some items don't clash) / Cancel
    private func askMoveConflict(_ clash: [RemoteEntry], total: Int, where_: String, drive: Bool, example: String) async -> MoveConflictChoice? {
        let n = clash.count
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = n == 1 ? L("「\(where_)」里已经有「\(clash[0].name)」", "“\(where_)” already has “\(clash[0].name)”")
                               : L("「\(where_)」里已经有 \(n) 个同名项", "“\(where_)” already has \(n) items with these names")
        var body = ""
        if n > 1 {
            body = clash.prefix(5).map { "· " + $0.name + ($0.isDir ? "/" : "") }.joined(separator: "\n")
                + (n > 5 ? "\n" + L("…还有 \(n - 5) 项", "…and \(n - 5) more") : "") + "\n\n"
        }
        body += L("两个都留：移过去的那个改名，例如「\(example)」。", "Keep Both: the one you're moving gets a new name, like “\(example)”.")
        body += "\n" + (drive ? L("替换：原来那个移到 Google Drive 回收站，30 天内能恢复。", "Replace: the one already there goes to the Google Drive Trash (recoverable for 30 days).")
                              : L("替换：原来那个会被覆盖。", "Replace: the one already there is overwritten."))
        if clash.contains(where: \.isDir) {
            body += "\n" + L("同名文件夹选「替换」会合并成一个，里面同名的文件被替换。", "For folders, Replace merges the two; files with the same name inside are replaced.")
        }
        a.informativeText = body
        a.addButton(withTitle: L("两个都留", "Keep Both"))
        a.addButton(withTitle: L("替换", "Replace"))
        let canSkip = n < total
        if canSkip { a.addButton(withTitle: n == 1 ? L("跳过这一项", "Skip This One") : L("跳过这些", "Skip These")) }
        a.addButton(withTitle: L("取消", "Cancel"))
        a.buttons.last?.keyEquivalent = "\u{1b}"
        if let c = testMoveChoice { a.layout(); testOnConflictAlert?(a); return c }
        let resp: NSApplication.ModalResponse
        if let w = view.window {
            resp = await withCheckedContinuation { c in a.beginSheetModal(for: w) { c.resume(returning: $0) } }
        } else { resp = a.runModal() }
        switch resp {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .replace
        case .alertThirdButtonReturn where canSkip: return .skip
        default: return nil
        }
    }

    /// The move itself. Inside one cloud it's undoable: ⌘Z / Edit → Undo Move puts the items back under their old
    /// names. The undo is registered before the move starts, so an undo's own move becomes the redo.
    private func performMove(_ go: [RemoteEntry], fromSpec: String, toSpec: String, toDir: String, names: [String: String], where_: String) {
        let n = go.count
        let um = view.window?.undoManager
        let undoing = um?.isUndoing == true
        setInfo(undoing ? L("正在撤销移动…", "Undoing the move…") : L("正在移动 \(n) 项到「\(where_)」…", "Moving \(n) item(s) to “\(where_)”…"))
        spinner.startAnimation(nil)
        let parents = Set(go.map { FolderWalkMath.parent($0.path) })
        var undoable = false
        if fromSpec == toSpec, parents.count == 1, let back = parents.first, let um {
            let moved = go.map { e -> RemoteEntry in
                let nm = names[e.path] ?? e.name
                return RemoteEntry(name: nm, path: QueueEngine.join(toDir, nm), size: e.size, isDir: e.isDir, modTime: nil)
            }
            var restore: [String: String] = [:]
            for e in go { if let nm = names[e.path] { restore[QueueEngine.join(toDir, nm)] = e.name } }
            let backName = back.isEmpty ? (root?.title ?? "") : (back as NSString).lastPathComponent
            um.registerUndo(withTarget: self) { vc in
                MainActor.assumeIsolated { vc.performMove(moved, fromSpec: toSpec, toSpec: fromSpec, toDir: back, names: restore, where_: backName) }
            }
            um.setActionName(L("移动", "Move"))
            undoable = true
        }
        Task { [weak self] in
            guard let self else { return }
            let failed = await self.engine.moveEntries(fromSpec: fromSpec, go, toSpec: toSpec, toDir: toDir, names: names)
            self.spinner.stopAnimation(nil)
            self.didMutate(spec: fromSpec, dirs: Array(parents), subtrees: go.map(\.path))
            self.didMutate(spec: toSpec, dirs: [toDir])
            if failed == 0 {
                self.setInfo(undoing ? L("已撤销：\(n) 项回到「\(where_)」", "Undone: \(n) item(s) back in “\(where_)”")
                    : L("已移动 \(n) 项到「\(where_)」", "Moved \(n) item(s) to “\(where_)”") + (undoable ? L("（⌘Z 撤销）", " (⌘Z to undo)") : ""))
            } else {
                // Partly done: putting things back by name could go wrong, so this move can't be undone
                if undoable { um?.removeAllActions(withTarget: self) }
                self.setWarning(L("\(failed) 项移动失败（详见运行日志）", "\(failed) move(s) failed (see Logs)"))
            }
            self.movesFinished += 1
        }
    }

    /// Right-click → Move to…: a folder tree of this cloud, opened at the current folder
    private func moveSelectedTo() {
        guard let r = root, canMoveTo else { return }
        let sel = selected(); guard !sel.isEmpty else { return }
        let here = path
        let sharedRoot = r.kind == .sharedWithMe
        var o = DriveFolderPicker.Options()
        o.title = sel.count == 1 ? L("移动「\(sel[0].name)」到…", "Move “\(sel[0].name)” to…") : L("移动 \(sel.count) 项到…", "Move \(sel.count) items to…")
        if sel.count > 1 {
            let sep = [.zh, .zhHant, .ja].contains(Loc.current) ? "、" : ", "
            o.subtitle = sel.prefix(4).map(\.name).joined(separator: sep) + (sel.count > 4 ? " …" : "")
        }
        o.chooseTitle = L("移到这里", "Move Here")
        o.recentsKey = "cf.recentMoves."
        o.currentPath = here
        o.refusal = { MovePlan.refusal(moving: sel, dest: $0, sharedWithMeRoot: sharedRoot) }
        o.rootTitle = r.kind == .link ? r.title : nil
        o.cached = { [weak self] p in self?.cache[r.spec + ":" + p] }
        DriveFolderPicker.present(from: self, engine: engine, remote: r.spec, initialPath: here, options: o) { [weak self] dest in
            guard let self, let dest else { return }
            let items = sel.map { DragItem(spec: r.spec, path: $0.path, name: $0.name, isDir: $0.isDir, size: $0.size) }
            self.moveDropped(items, fromSpec: r.spec, to: r, dir: dest, where_: dest.isEmpty ? r.title : (dest as NSString).lastPathComponent)
        }
    }
    /// "Shared with me" itself is a list, not a folder: nothing in it can be moved
    private var canMoveTo: Bool { root.map { !($0.kind == .sharedWithMe && path.isEmpty) } ?? false }
    private var movesFinished = 0
    var testMoveChoice: MoveConflictChoice?
    var testOnConflictAlert: ((NSAlert) -> Void)?

    /// Items dragged to another account, or between My Drive and a Shared drive: say where from / to, how much, and that
    /// it all goes through this Mac. Copy (default) goes to the transfer queue; Move sends the originals to the Trash.
    private func confirmCrossDrop(_ items: [DragItem], fromSpec: String, to r: BrowseRoot, dir: String, where_: String) {
        guard !items.isEmpty else { return }
        let sum = CrossDrop.totalSize(items) { FolderSizeStore.shared.lookup(spec: $0.spec, path: $0.path, id: nil)?.bytes }
        let size = sum.complete ? Format.bytes(sum.bytes)
            : sum.bytes > 0 ? L("至少 ", "at least ") + Format.bytes(sum.bytes) : L("大小未知", "size not known yet")
        let fromName = engine.locationName(spec: fromSpec), toName = engine.locationName(spec: r.spec)
        let n = items.count
        let a = NSAlert()
        a.messageText = L("复制到另一个网盘？", "Copy to another drive?")
        a.informativeText = L("从：\(fromName)\n到：\(toName) › \(where_)\n\(n) 项 · \(size)",
                              "From: \(fromName)\nTo: \(toName) › \(where_)\n\(n) item(s) · \(size)")
            + "\n\n" + L("这是两个不同的账号或网盘，Google 不能直接在它们之间搬文件：所有数据会先下载到这台 Mac，再上传过去，会占用网速，大文件夹要一段时间。Google 文档、表格、幻灯片会变成 Office 文件。",
                         "These are different accounts or drives, so Google can't move files between them directly: everything is downloaded to this Mac and uploaded again, which uses your bandwidth and takes a while for big folders. Google Docs, Sheets and Slides arrive as Office files.")
            + "\n\n" + L("「复制」会加入传输队列，可以看到进度；原文件不动。", "Copy goes to the transfer queue, where you can watch its progress; the originals stay where they are.")
        a.addButton(withTitle: L("复制", "Copy"))
        let isDrive = engine.remote(named: fromSpec)?.isDrive == true
        let owner = RemoteSpec.teamDrive(fromSpec).flatMap { engine.sharedDriveName(remote: fromSpec, id: $0) }
            ?? engine.displayName(forRemote: fromSpec)
        a.addButton(withTitle: isDrive ? L("移动（原文件放进「\(owner)」的回收站）", "Move (originals go to the Trash of “\(owner)”)")
                                       : L("移动（删除「\(owner)」里的原文件）", "Move (removes the originals from “\(owner)”)"))
        a.addButton(withTitle: L("取消", "Cancel"))
        a.buttons.last?.keyEquivalent = "\u{1b}"
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self else { return }
            switch resp {
            case .alertFirstButtonReturn: self.copyDropped(items, to: r, dir: dir, where_: where_)
            case .alertSecondButtonReturn: self.moveDropped(items, fromSpec: fromSpec, to: r, dir: dir, where_: where_)
            default: break
            }
        }
        if let w = view.window { a.beginSheetModal(for: w) { resp in MainActor.assumeIsolated { apply(resp) } } }
        else { apply(a.runModal()) }
    }

    // MARK: The NAS ↔ Google Drive ↔ this Mac (gigaferry-nas docs/FILES.md)

    /// What a move does to the originals, in words, for the confirmation
    static func nasMoveConsequence(fromNAS: Bool, toNAS: Bool) -> String {
        if fromNAS { return L("全部传完并核对无误后，NAS 上的原文件移到 NAS 的 _Gigaferry-trash（保留一段时间，可以找回）。",
                              "Once everything has arrived and checks out, the originals on the NAS go to the NAS's _Gigaferry-trash (kept for a while, so you can get them back).") }
        if toNAS { return L("全部传完并核对无误后，Google Drive 里的原文件移到 Google Drive 的回收站（30 天内可以恢复）。",
                            "Once everything has arrived and checks out, the originals in Google Drive go to Google Drive's trash (restorable for 30 days).") }
        return ""
    }

    private func confirmMove(_ title: String, _ body: String, button: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.addButton(withTitle: button)
        a.addButton(withTitle: L("取消", "Cancel"))
        a.buttons.last?.keyEquivalent = "\u{1b}"
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Drive → NAS (the NAS downloads it, this Mac can sleep) or NAS → Drive (the NAS uploads it)
    private func nasCrossDrop(_ items: [DragItem], fromSpec: String, to r: BrowseRoot, dir: String, where_: String, move: Bool) {
        guard !items.isEmpty else { return }
        let toNAS = r.kind == .nas
        let fromName = toNAS ? engine.locationName(spec: fromSpec) : NASLink.shared.hostname
        let toName = toNAS ? NASLink.shared.hostname : engine.locationName(spec: r.spec)
        let what = items.count == 1 ? "“" + items[0].name + "”" : L("\(items.count) 项", "\(items.count) items")
        if move {
            guard confirmMove(L("把\(what)移动到 \(toName)？", "Move \(what) to \(toName)?"),
                              L("从：\(fromName)\n到：\(toName) › \(where_)\n\n", "From: \(fromName)\nTo: \(toName) › \(where_)\n\n")
                                + L("由 NAS 直接传输，这台 Mac 可以睡眠。", "The NAS moves the data itself; this Mac can sleep. ")
                                + Self.nasMoveConsequence(fromNAS: !toNAS, toNAS: toNAS),
                              button: L("移动", "Move")) else { return }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let jobs: [NASJob]
                if toNAS {
                    guard let folder = NASPaths.absolute(dir) else { return }
                    jobs = try await NASLink.shared.download(spec: fromSpec, items: items.map { ($0.path, $0.isDir) }, into: folder, move: move)
                } else {
                    jobs = try await NASLink.shared.upload(paths: items.compactMap { NASPaths.absolute($0.path) }, toSpec: r.spec, folder: dir, move: move)
                }
                let n = jobs.count
                self.setInfo(move ? L("NAS 已接手 \(n) 个移动任务 → \(where_)（由 NAS 直接传，进度在传输页）",
                                      "The NAS took \(n) move task(s) → \(where_) (done by the NAS itself; progress on the Transfers page)")
                                  : L("NAS 已接手 \(n) 个复制任务 → \(where_)（由 NAS 直接传，进度在传输页）",
                                      "The NAS took \(n) copy task(s) → \(where_) (done by the NAS itself; progress on the Transfers page)"))
            } catch {
                self.setWarning(error.localizedDescription)
            }
        }
    }

    /// Finder → NAS: this Mac sends the files over the local network (resumable, NASFiles.swift)
    private func finderToNAS(_ urls: [URL], dir: String, where_: String, move: Bool) {
        let what = urls.count == 1 ? "“" + urls[0].lastPathComponent + "”" : L("\(urls.count) 项", "\(urls.count) items")
        if move {
            guard confirmMove(L("把\(what)移动到 NAS？", "Move \(what) to the NAS?"),
                              L("到：\(NASLink.shared.hostname) › \(where_)\n\n全部传到 NAS 以后，这台 Mac 上的原文件移到废纸篓（可以从废纸篓放回）。",
                                "To: \(NASLink.shared.hostname) › \(where_)\n\nOnce everything is on the NAS, the originals on this Mac go to the Trash (you can put them back from there)."),
                              button: L("移动", "Move")) else { return }
        }
        NASTransfers.shared.push(urls, toDir: dir, move: move)
        setInfo(move ? L("正在把\(what)移动到 NAS › \(where_)（进度在传输页）", "Moving \(what) to the NAS › \(where_) (progress on the Transfers page)")
                     : L("正在把\(what)复制到 NAS › \(where_)（进度在传输页）", "Copying \(what) to the NAS › \(where_) (progress on the Transfers page)"))
    }

    /// Copies through the transfer queue: progress, pause, retries, the 750 GB/day guard, no time limit
    private func copyDropped(_ items: [DragItem], to r: BrowseRoot, dir: String, where_: String) {
        let jobs = CrossDrop.copyJobs(items, toSpec: r.spec, toDir: dir)
        for j in jobs {
            engine.addJob(sourceFs: j.sourceFs, sourceLabel: j.label, destFs: j.destFs,
                          destLabel: engine.destLabel(spec: r.spec, path: j.destPath), direction: .remote, isSingleFile: j.isSingleFile)
        }
        setInfo(L("已加入 \(jobs.count) 个复制任务 → ", "Queued \(jobs.count) copy task(s) → ") + where_)
    }

    /// Spring-loading on folders inside the grid / list: hold a drag over a folder to open it
    private func armItemSpring(_ e: RemoteEntry) {
        guard springPath != e.path else { return }
        itemSpring.cancel()
        springPath = e.path
        itemSpring.arm { [weak self] in self?.springPath = nil; self?.enter(e) }
    }
    private func cancelItemSpring() { itemSpring.cancel(); springPath = nil }

    private func setInfo(_ s: String) { infoBanner.stringValue = s; infoBanner.textColor = Theme.accent; infoBanner.toolTip = s }
    private func setWarning(_ s: String) { infoBanner.stringValue = s; infoBanner.textColor = .systemOrange; infoBanner.toolTip = s }

    // NSFilePromiseProviderDelegate：在主线程处理（operationQueue 返回 main）
    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    nonisolated func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let path = p.userInfo as? String ?? "file"
        return (path as NSString).lastPathComponent
    }

    nonisolated func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let path = p.userInfo as? String ?? ""
        MainActor.assumeIsolated {
            guard let (item, e) = promisedItems[path], let r = root else { completionHandler(nil); return }
            let dir = url.deletingLastPathComponent()
            if item.spec == NASPaths.spec {   // NAS → Finder: Range download, resumable, on the Transfers page
                if let abs = NASPaths.absolute(e.path) { NASTransfers.shared.pull([(abs, e.isDir, e.size)], into: dir) }
                setInfo(L("「\(e.name)」正在从 NAS 下载 → ", "“\(e.name)” is coming down from the NAS → ") + dir.lastPathComponent)
                completionHandler(nil)
                return
            }
            if e.isDir || e.size > 300_000_000 {
                // 大文件 / 文件夹：交给下载队列（有进度、可暂停、断网会重试）
                let dest = e.isDir ? dir.appendingPathComponent(e.name).path : dir.path
                engine.addJob(sourceFs: "\(item.spec):\(e.path)", sourceLabel: e.name, destFs: dest, destLabel: dir.lastPathComponent,
                              direction: .download, isSingleFile: !e.isDir)
                setInfo(L("「\(e.name)」已加入下载队列 → ", "“\(e.name)” queued for download → ") + dir.lastPathComponent)
                completionHandler(nil)
            } else {
                setInfo(L("正在下载「\(e.name)」…", "Downloading “\(e.name)”…"))
                Task { [weak self] in
                    let ok = await self?.engine.fetchToLocal(spec: r.spec, e, into: dir) ?? false
                    self?.setInfo(ok ? L("已下载「\(e.name)」", "Downloaded “\(e.name)”") : L("下载失败「\(e.name)」", "Download failed “\(e.name)”"))
                    completionHandler(ok ? nil : NSError(domain: "Gigaferry", code: 1))
                }
            }
        }
    }

    // MARK: 选择 / 打开 / 预览

    private func selected() -> [RemoteEntry] {
        if shownGrid { return collection.selectionIndexPaths.map(\.item).sorted().compactMap { $0 < entries.count ? entries[$0] : nil } }
        return table.selectedRowIndexes.compactMap { $0 < entries.count ? entries[$0] : nil }
    }
    private func selectedFirst() -> RemoteEntry? { selected().first }

    @objc private func gridDoubleClick(_ g: NSClickGestureRecognizer) {
        let p = g.location(in: collection)
        guard let ip = collection.indexPathForItem(at: p), ip.item < entries.count else { return }
        openItem(entries[ip.item])
    }
    @objc private func listDoubleClick() {
        let r = table.clickedRow
        guard r >= 0, r < entries.count else { return }
        openItem(entries[r])
    }
    private func openItem(_ e: RemoteEntry) {
        if e.isDir { enter(e) } else if root?.kind == .nas { openNASFile(e) } else { preview(e) }
    }

    /// A NAS file opens in its app after a quick download to the cache (big files: ask where to save instead)
    private func openNASFile(_ e: RemoteEntry) {
        guard let abs = NASPaths.absolute(e.path), let c = NASLink.shared.apiClient else { return }
        guard e.size <= 2_000_000_000 else { downloadSelected(); return }
        setInfo(L("正在打开「\(e.name)」…", "Opening “\(e.name)”…"))
        Task { [weak self] in
            do {
                let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Gigaferry/nas-open", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                guard let req = c.fileRequest(abs) else { return }
                let (tmp, resp) = try await c.session.download(for: req)
                try NASClient.check((resp as? HTTPURLResponse)?.statusCode ?? 0, Data())
                let dest = dir.appendingPathComponent(e.name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                NSWorkspace.shared.open(dest)
                self?.setInfo("")
            } catch { self?.setWarning(L("打不开：", "Couldn't open: ") + error.localizedDescription) }
        }
    }

    func testOpenPreview(_ e: RemoteEntry) { preview(e) }
    /// Self-test: open the paired NAS at a path
    func testGoNAS(_ p: String) {
        if currentSidebarSignature() != sidebarSignature { rebuildSources() }
        go(BrowseRoot(kind: .nas, remote: NASPaths.spec, title: NASLink.shared.hostname), path: p)
    }
    private func preview(_ e: RemoteEntry?) {
        guard let r = root else { return }
        let files = entries.filter { !$0.isDir }
        guard let e = e ?? files.first, let idx = files.firstIndex(where: { $0.path == e.path }) else { return }
        PreviewController.shared.show(engine: engine, root: r, items: files, index: idx, meta: meta)
    }

    private func handleKey(_ ev: NSEvent) -> Bool {
        let cmd = ev.modifierFlags.contains(.command), shift = ev.modifierFlags.contains(.shift)
        switch ev.keyCode {
        case 49: // 空格：快速预览
            if root?.kind == .nas { if let e = selectedFirst(), !e.isDir { openNASFile(e) }; return true }
            if PreviewController.shared.isVisible { PreviewController.shared.close() } else { preview(selectedFirst()) }
            return true
        case 36, 76: // 回车：打开
            if let e = selectedFirst() { openItem(e) }; return true
        case 51 where cmd, 117: // ⌘⌫ / Delete
            deleteSelected(); return true
        case 126 where cmd: goUp(); return true // ⌘↑
        case 125 where cmd: if let e = selectedFirst() { openItem(e) }; return true // ⌘↓
        case 33 where cmd: goBack(); return true // ⌘[
        case 30 where cmd: goForward(); return true // ⌘]
        case 34 where cmd: if root?.kind != .nas { getInfo() }; return true // ⌘I
        case 45 where cmd && shift: newFolder(); return true // ⇧⌘N
        default: return false
        }
    }

    // MARK: 菜单

    private func itemMenu() -> NSMenu {
        let m = NSMenu(); m.delegate = self
        return m
    }
    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        let sel = selected()
        guard !sel.isEmpty else { for it in backgroundMenu().items { m.addItem(it.copy() as! NSMenuItem) }; return }
        let drive = root.map(isDrive) ?? false
        @discardableResult
        func add(_ t: String, _ s: String, _ sel: Selector, key: String = "") -> NSMenuItem {
            let it = NSMenuItem(title: t, action: sel, keyEquivalent: key); it.target = self
            it.image = NSImage(systemSymbolName: s, accessibilityDescription: nil); m.addItem(it)
            return it
        }
        if sel.count == 1, let e = sel.first {
            add(e.isDir ? L("打开", "Open") : L("快速预览", "Quick Look"), e.isDir ? "folder" : "eye", #selector(menuOpen))
        }
        add(L("下载到…", "Download to…"), "arrow.down.circle", #selector(menuDownload))
        if root?.kind == .nas {   // the NAS: to Google Drive, download, rename, move, trash — the rest is Google Drive's
            let to = driveTargets
            if to.count == 1 { add(L("备份到 Google Drive…", "Back Up to Google Drive…"), "icloud.and.arrow.up", #selector(menuNASToDrive(_:))).representedObject = to[0] }
            else if !to.isEmpty {
                let it = add(L("备份到 Google Drive", "Back Up to Google Drive"), "icloud.and.arrow.up", #selector(menuNASToDrive(_:)))
                it.action = nil; it.submenu = driveTargetsMenu()
            }
            m.addItem(.separator())
            if sel.count == 1 { add(L("重命名…", "Rename…"), "pencil", #selector(menuRename)) }
            if canMoveTo { add(L("移动到…", "Move to…"), "arrowshape.turn.up.right", #selector(menuMoveTo)) }
            add(L("拷贝路径", "Copy path"), "doc.on.doc", #selector(menuCopyPath))
            m.addItem(.separator())
            add(L("移到 NAS 的回收站", "Move to the NAS's Trash"), "trash", #selector(menuDelete))
            return
        }
        if canDownloadToNAS { add(L("下载到 NAS…", "Download to NAS…"), "server.rack", #selector(menuDownloadToNAS)) }
        if drive && sel.count == 1 {
            add(L("共享…", "Share…"), "person.crop.circle.badge.plus", #selector(menuShare))
            add(L("拷贝链接", "Copy link"), "link", #selector(menuCopyLink))
            add(L("在 Google Drive 网页中打开", "Open in Google Drive"), "safari", #selector(menuOpenWeb))
        }
        m.addItem(.separator())
        if sel.count == 1 { add(L("重命名…", "Rename…"), "pencil", #selector(menuRename)) }
        if sel.count > 1 { add(L("重命名 \(sel.count) 项…", "Rename \(sel.count) Items…"), "pencil", #selector(menuBatchRename)) }
        if canMoveTo { add(L("移动到…", "Move to…"), "arrowshape.turn.up.right", #selector(menuMoveTo)) }
        if sel.count == 1, let e = sel.first, e.isDir, canOrganize {
            add(L("整理这个文件夹…", "Organize This Folder…"), "wand.and.stars", #selector(menuOrganizeSelected))
        }
        if sel.contains(where: \.isDir) { add(L("计算大小", "Calculate size"), "sum", #selector(menuCalcSize)) }
        if sel.count == 1, let e = sel.first, e.isDir, root?.kind == .remote {
            add(L("设为备份目的地", "Use as backup destination"), "tray.and.arrow.up", #selector(menuUseAsDest)).state = isBackupDest(e) ? .on : .off
        }
        if sel.count == 1 { add(L("简介", "Get Info"), "info.circle", #selector(menuInfo), key: "i") }
        add(L("拷贝路径", "Copy path"), "doc.on.doc", #selector(menuCopyPath))
        m.addItem(.separator())
        add(drive ? L("移到 Google Drive 回收站", "Move to Drive Trash") : L("删除", "Delete"), "trash", #selector(menuDelete))
    }

    private func backgroundMenu() -> NSMenu {
        let m = NSMenu()
        @discardableResult
        func add(_ t: String, _ s: String, _ sel: Selector) -> NSMenuItem {
            let it = NSMenuItem(title: t, action: sel, keyEquivalent: ""); it.target = self
            it.image = NSImage(systemSymbolName: s, accessibilityDescription: nil); m.addItem(it)
            return it
        }
        add(L("新建文件夹", "New folder"), "folder.badge.plus", #selector(menuNewFolder))
        add(L("上传到这里…", "Upload here…"), "arrow.up.doc", #selector(menuUpload))
        if root?.kind == .nas {
            add(L("刷新", "Refresh"), "arrow.clockwise", #selector(menuRefresh))
            return m
        }
        if let r = root, isDrive(r) {
            add(L("共享这个文件夹…", "Share this folder…"), "person.crop.circle.badge.plus", #selector(menuShareFolder))
        }
        if let r = root, r.kind == .remote || r.kind == .sharedDrive {
            let here = engine.defaultDestRemote == r.spec && engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) == path
            add(L("把这里设为备份目的地", "Use this folder as backup destination"), "tray.and.arrow.up", #selector(menuUseHereAsDest)).state = here ? .on : .off
        }
        add(L("计算这里的文件夹大小", "Calculate folder sizes here"), "sum", #selector(menuCalcHere))
        if canDownloadToNAS && !path.isEmpty {
            add(L("把这个文件夹下载到 NAS…", "Download This Folder to NAS…"), "server.rack", #selector(menuDownloadFolderToNAS))
        }
        add(L("刷新", "Refresh"), "arrow.clockwise", #selector(menuRefresh))
        return m
    }

    private func showMoreMenu() {
        let m = NSMenu()
        for (k, t) in [("name", L("按名称", "By name")), ("date", L("按修改日期", "By date")), ("size", L("按大小", "By size")), ("kind", L("按种类", "By kind"))] {
            let it = NSMenuItem(title: t, action: #selector(menuSort(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = k; it.state = sortKey == k ? .on : .off; m.addItem(it)
        }
        let asc = NSMenuItem(title: sortAsc ? L("升序", "Ascending") : L("降序", "Descending"), action: #selector(menuToggleAsc), keyEquivalent: "")
        asc.target = self; m.addItem(asc)
        m.addItem(.separator())
        let auto = NSMenuItem(title: L("自动计算文件夹大小", "Calculate folder sizes automatically"), action: #selector(menuToggleAutoSize), keyEquivalent: "")
        auto.target = self; auto.state = autoSizeOn ? .on : .off
        auto.toolTip = L("打开文件夹时，在后台算出里面每个文件夹的大小（只读取文件列表；有传输时等传输结束再算）",
                         "When you open a folder, work out every folder's size in the background (reads the file list only; waits while a transfer runs)")
        m.addItem(auto)
        let mediaOnly = NSMenuItem(title: L("只显示照片和视频", "Show only photos & videos"), action: #selector(menuToggleMediaOnly), keyEquivalent: "")
        mediaOnly.target = self; mediaOnly.state = Prefs.bool(forKey: Self.mediaOnlyKey) ? .on : .off
        mediaOnly.toolTip = L("隐藏其它文件（文件夹仍然显示），方便挑片和看图", "Hide other files (folders stay) — handy for picking shots")
        m.addItem(mediaOnly)
        m.addItem(.separator())
        if canOrganize {
            let org = NSMenuItem(title: L("整理这个文件夹…", "Organize This Folder…"), action: #selector(menuOrganizeHere), keyEquivalent: "")
            org.target = self; org.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: nil)
            org.toolTip = L("在「整理网盘」里查找这个文件夹的重复文件、大文件、空文件夹等", "Find duplicates, big files, empty folders… in this folder on the Organize page")
            m.addItem(org)
            m.addItem(.separator())
        }
        for it in backgroundMenu().items { m.addItem(it.copy() as! NSMenuItem) }
        if let b = moreButton { m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b) }
    }

    @objc private func menuSort(_ s: NSMenuItem) { sortKey = s.representedObject as? String ?? "name"; Prefs.set(sortKey, forKey: "cf.browseSort"); applyFilterSort() }
    @objc private func menuToggleAsc() { sortAsc.toggle(); applyFilterSort() }
    @objc private func menuToggleAutoSize() {
        let on = !autoSizeOn
        Prefs.set(on, forKey: Self.autoSizeKey)
        if on { if let r = root, pageState == .loaded { afterListing(r, path, allEntries) } }
        else { FolderSizer.shared.cancel { !$0.manual } }
        refreshVisibleSizes()
        updateSizeStatus()
        setInfo(on ? L("已开启：打开文件夹时自动计算大小", "On: folder sizes are worked out automatically")
                   : L("已关闭自动计算；需要时右键 →「计算大小」", "Off: right-click → Calculate Size when you need one"))
    }
    @objc private func menuToggleMediaOnly() {
        let on = !Prefs.bool(forKey: Self.mediaOnlyKey)
        Prefs.set(on, forKey: Self.mediaOnlyKey)
        applyFilterSort()
        setInfo(on ? L("只显示照片和视频（在「…」菜单里可以改回）", "Showing only photos & videos (change it back in the … menu)")
                   : L("显示全部文件", "Showing all files"))
    }
    @objc private func menuOpen() { if let e = selectedFirst() { openItem(e) } }
    @objc private func menuDownload() { downloadSelected() }
    @objc private func menuDownloadToNAS() { downloadSelectedToNAS() }
    @objc private func menuNASToDrive(_ sender: NSMenuItem) { if let r = sender.representedObject as? String { backUpSelectionToDrive(r) } }
    /// One line per Google account, for "Back Up to Google Drive ▸"
    func driveTargetsMenu() -> NSMenu {
        let m = NSMenu()
        for r in driveTargets {
            let it = m.addItem(withTitle: engine.displayName(forRemote: r) + "…", action: #selector(menuNASToDrive(_:)), keyEquivalent: "")
            it.target = self; it.representedObject = r
        }
        return m
    }
    /// For the File menu: what can be done with the selection
    var canSendSelectionToNAS: Bool { isViewLoaded && canDownloadToNAS && !selected().isEmpty }
    var canBackUpSelectionToDrive: Bool { isViewLoaded && root?.kind == .nas && !selected().isEmpty && !driveTargets.isEmpty }
    func sendSelectionToNAS() { if canSendSelectionToNAS { downloadSelectedToNAS() } }
    @objc private func menuDownloadFolderToNAS() {
        let name = (path as NSString).lastPathComponent
        downloadSelectedToNAS([RemoteEntry(name: name, path: path, size: -1, isDir: true, modTime: nil)])
    }
    @objc private func menuShare() { shareSelected() }
    @objc private func menuShareFolder() { shareCurrentFolder() }
    @objc private func menuCopyLink() { copyLink() }
    @objc private func menuOpenWeb() { openWeb() }
    @objc private func menuRename() { renameSelected() }
    @objc private func menuMoveTo() { moveSelectedTo() }
    // v1.5: batch rename + Organize hooks
    @objc private func menuBatchRename() {
        guard let r = root else { return }
        let sel = selected(); guard sel.count > 1 else { return }
        BatchRenameVC.present(from: self, engine: engine, spec: r.spec, entries: sel, siblings: allEntries.map(\.name))
    }
    @objc private func menuOrganizeSelected() { if let e = selectedFirst(), e.isDir { openOrganize(e.path) } }
    @objc private func menuOrganizeHere() { openOrganize(path) }
    /// Organize works on the user's own Google Drive (not Shared with me / links / other clouds)
    private var canOrganize: Bool {
        guard let r = root, r.kind == .remote || r.kind == .sharedDrive else { return false }
        return OrganizerStore.shared.eligibleRemotes(engine).contains { $0.name == r.remote }
    }
    private func openOrganize(_ p: String) {
        guard let r = root, canOrganize else { return }
        OrganizerStore.shared.setScope(remote: r.kind == .sharedDrive ? r.spec : r.remote, path: p)
        OrganizerStore.shared.autoScan = true
        rootSplit?.selectSection(.organize)
    }
    @objc private func menuCalcSize() {
        guard let r = root else { return }
        let dirs = selected().filter(\.isDir)
        if dirs.count == 1, let e = dirs.first {
            if dupPaths.contains(e.path) { setWarning(uncountableReason(e) ?? ""); return }
            requestWalk(r, e.path, id: e.fileID, manual: true)
            setInfo(L("正在计算「\(e.name)」的大小…", "Calculating “\(e.name)”…"))
        } else { menuCalcHere() }
    }
    @objc private func menuCalcHere() {
        guard let r = root else { return }
        requestWalk(r, path, manual: true)
        setInfo(L("正在计算这里每个文件夹的大小…", "Calculating every folder here…"))
    }
    @objc private func menuUseAsDest() { if let e = selectedFirst(), e.isDir { setBackupDest(e.path) } }
    @objc private func menuUseHereAsDest() { setBackupDest(path) }
    @objc private func menuInfo() { getInfo() }
    @objc private func menuCopyPath() {
        let text = selected().map { "\(root?.spec ?? ""):\($0.path)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        setInfo(L("已拷贝路径", "Path copied"))
    }
    @objc private func menuDelete() { deleteSelected() }
    @objc private func menuNewFolder() { newFolder() }
    @objc private func menuUpload() { uploadHere() }
    @objc private func menuRefresh() {
        guard root != nil else { return }
        // Refresh = re-read this folder, then walk its subfolders' sizes again (other folders' caches stay)
        cache[cacheKey] = nil; metaCache[cacheKey] = nil
        forceSizesOnListing = true
        reload()
    }
    @objc private func searchChanged() { applyFilterSort() }

    // MARK: 动作

    private func setBackupDest(_ p: String) {
        guard let r = root, r.kind == .remote || r.kind == .sharedDrive else { return }
        guard engine.defaultDestRemote != r.spec || engine.defaultDestPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) != p else { return }
        // Friendly names: with several accounts / Shared drives "gdrive2,team_drive=0A…" would mean nothing
        let old = engine.defaultDestRemote.map { "\(engine.locationName(spec: $0)):\(engine.defaultDestPath.isEmpty ? "/" : engine.defaultDestPath)" }
        let new = "\(engine.locationName(spec: r.spec)):\(p.isEmpty ? "/" : p)"
        // Every future backup (including unattended overnight ones) goes here: make a mis-click impossible
        let a = NSAlert()
        a.messageText = L("以后的备份都传到这里？", "Send future backups here?")
        a.informativeText = L("新的备份（包括夜里自动进行的）会传到：\n\(new)", "New backups (including unattended ones) will go to:\n\(new)")
            + (old.map { L("\n\n现在是：\($0)", "\n\nCurrently: \($0)") } ?? "")
            + L("\n\n已经在排队的任务不受影响。", "\n\nBackups already in the queue aren't affected.")
        a.addButton(withTitle: L("设为备份目的地", "Use as destination")); a.addButton(withTitle: L("取消", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        engine.defaultDestRemote = r.spec
        engine.defaultDestPath = p
        engine.scheduleSave()
        refreshVisibleCells()
        setInfo(L("以后的备份会传到：", "New backups will go to: ") + new)
    }

    private func downloadSelected() {
        guard let r = root else { return }
        let sel = selected(); guard !sel.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = L("下载到这里", "Download here")
        guard panel.runModal() == .OK, let dest = panel.urls.first else { return }
        if r.kind == .nas {
            NASTransfers.shared.pull(sel.compactMap { e in NASPaths.absolute(e.path).map { ($0, e.isDir, e.size) } }, into: dest)
            setInfo(L("正在从 NAS 下载 \(sel.count) 项 → ", "Downloading \(sel.count) item(s) from the NAS → ") + dest.lastPathComponent)
            return
        }
        for e in sel {
            let localDest = e.isDir ? dest.appendingPathComponent(e.name).path : dest.path
            engine.addJob(sourceFs: "\(r.spec):\(e.path)", sourceLabel: e.name, destFs: localDest, destLabel: dest.lastPathComponent,
                          direction: .download, isSingleFile: !e.isDir)
        }
        setInfo(L("已加入 \(sel.count) 个下载任务", "Queued \(sel.count) download(s)"))
    }

    /// Gigaferry NAS paired and this is a Google Drive location (My Drive, a Shared drive, Shared with me)
    private var canDownloadToNAS: Bool {
        guard NASLink.shared.isPaired, let r = root, r.kind != .link, let rem = engine.remote(named: r.remote) else { return false }
        return rem.isDrive || (isTestDataDir && rem.type == "alias")   // tests: a local alias stands in for Drive
    }

    /// This Mac's Google accounts (tests: a local alias stands in for Drive)
    private var driveTargets: [String] { engine.remotes.filter { $0.isDrive || (isTestDataDir && $0.type == "alias") }.map(\.name) }

    /// Selected files on the NAS → a folder in one Google account, chosen in the usual folder picker. The NAS sends them itself.
    private func backUpSelectionToDrive(_ remote: String) {
        let sel = selected(); guard root?.kind == .nas, !sel.isEmpty else { return }
        let who = engine.displayName(forRemote: remote), key = "cf.nas.backupFolder." + remote
        let what = sel.count == 1 ? "“" + sel[0].name + "”" : L("\(sel.count) 项", "\(sel.count) items")
        var o = DriveFolderPicker.Options()
        o.title = L("备份到 Google Drive", "Back Up to Google Drive"); o.chooseTitle = L("备份到这里", "Back up here")
        o.subtitle = L("\(what) → \(who)，由 NAS 直接传，这台 Mac 可以睡眠", "\(what) → \(who). The NAS sends it itself; this Mac can sleep")
        let start = Prefs.string(forKey: key) ?? (engine.defaultDestRemote == remote ? engine.defaultDestPath : "")
        DriveFolderPicker.present(from: self, engine: engine, remote: remote, initialPath: start, options: o) { [weak self] folder in
            guard let self, let folder else { return }
            Prefs.set(folder, forKey: key)
            self.nasToDrive(sel.map(\.path), remote: remote, folder: folder)
        }
    }
    private func nasToDrive(_ paths: [String], remote: String, folder: String) {
        let where_ = engine.displayName(forRemote: remote) + (folder.isEmpty ? "" : " › " + folder)
        Task { @MainActor [weak self] in
            do {
                let n = try await NASLink.shared.upload(paths: paths.compactMap { NASPaths.absolute($0) }, toSpec: remote, folder: folder).count
                self?.setInfo(L("NAS 已接手 \(n) 个复制任务 → \(where_)（由 NAS 直接传，进度在传输页）", "The NAS took \(n) copy task(s) → \(where_) (done by the NAS itself; progress on the Transfers page)"))
            } catch { self?.setWarning(error.localizedDescription) }
        }
    }
    func testBackUpToDrive(_ remote: String, folder: String) { nasToDrive(selected().map(\.path), remote: remote, folder: folder) }

    /// Right-click → Download to NAS…: the NAS downloads straight from Google Drive (NASDownloadSheet.swift)
    private func downloadSelectedToNAS(_ items: [RemoteEntry]? = nil) {
        guard let r = root, canDownloadToNAS else { return }
        let sel = items ?? selected(); guard !sel.isEmpty else { return }
        NASDownloadSheet.present(from: self, engine: engine, spec: r.spec, items: sel) { [weak self] result in
            guard let self, let result else { return }
            switch result {
            case .success(let jobs):
                self.setInfo(L("已发送 \(jobs.count) 个下载任务到 NAS「\(NASLink.shared.hostname)」，进度在传输页查看",
                               "Sent \(jobs.count) download(s) to “\(NASLink.shared.hostname)” — follow them on the Transfers page"))
            case .failure(let e):
                self.setWarning(e.localizedDescription)
            }
        }
    }

    private func deleteSelected() {
        guard let r = root else { return }
        let sel = selected(); guard !sel.isEmpty else { return }
        let drive = isDrive(r)
        // Google only lets the owner trash a file. Shared-with-me items owned by someone else would fail with
        // "insufficientFilePermissions": explain that up front instead of a failed delete.
        let notMine = sel.filter { e in e.fileID.flatMap { meta[$0] }.map { !$0.ownedByMe } ?? false }
        if drive, !notMine.isEmpty {
            let a = NSAlert()
            a.alertStyle = .informational
            let names = notMine.prefix(5).map { "· " + $0.name + ($0.isDir ? "/" : "") }.joined(separator: "\n")
            let owner = notMine.first.flatMap { $0.fileID }.flatMap { meta[$0]?.ownerName }
            a.messageText = notMine.count == 1
                ? L("「\(notMine[0].name)」属于别人，不能删除", "“\(notMine[0].name)” belongs to someone else")
                : L("其中 \(notMine.count) 项属于别人，不能删除", "\(notMine.count) of these items belong to someone else")
            a.informativeText = names + "\n\n"
                + (owner.map { L("所有者：\($0)。", "Owner: \($0). ") } ?? "")
                + L("Google 只允许所有者把文件移到回收站。你可以请所有者删除，或者在 Google Drive 网页里把它从「与我共享」中移除。",
                    "Google only lets the owner move a file to the Trash. Ask the owner to delete it, or remove it from Shared with me on the Google Drive website.")
            let web = notMine.first.flatMap { $0.fileID }.flatMap { meta[$0]?.webViewLink }.flatMap(URL.init(string:))
            a.addButton(withTitle: L("好", "OK"))
            if web != nil { a.addButton(withTitle: L("在 Google Drive 中打开", "Open in Google Drive")) }
            if a.runModal() == .alertSecondButtonReturn, let web { NSWorkspace.shared.open(web) }
            return
        }
        let text = deleteSummary(sel, drive: drive)
        let a = NSAlert()
        a.messageText = text.title
        a.informativeText = text.body
        a.addButton(withTitle: drive ? L("移到回收站", "Move to Trash") : L("删除", "Delete")); a.addButton(withTitle: L("取消", "Cancel"))
        a.alertStyle = .warning
        guard a.runModal() == .alertFirstButtonReturn else { return }
        spinner.startAnimation(nil)
        let here = path
        Task { [weak self] in
            guard let self else { return }
            var failed = 0
            for e in sel { if await self.engine.deleteEntry(remote: r.spec, entry: e) == false { failed += 1 } }
            self.spinner.stopAnimation(nil)
            self.didMutate(spec: r.spec, dirs: [here], subtrees: sel.map(\.path))
            if failed == 0 { self.setInfo(L("已删除 \(sel.count) 项", "Deleted \(sel.count) item(s)")) }
            else { self.setWarning(L("\(failed) 项删除失败（可能没有权限，详见运行日志）", "\(failed) deletion(s) failed (perhaps no permission; see Logs)")) }
        }
    }

    /// What exactly goes: up to 5 names + the total size (folders: from the size cache, "at least" if unknown)
    func deleteSummary(_ sel: [RemoteEntry], drive: Bool) -> (title: String, body: String) {
        var names = sel.prefix(5).map { "· " + $0.name + ($0.isDir ? "/" : "") }
        if sel.count > 5 { names.append(L("……还有 \(sel.count - 5) 项", "…and \(sel.count - 5) more")) }
        var bytes: Int64 = 0, unknown = false, oldest: Date?, approx = false
        for e in sel {
            if e.isDir {
                guard let rec = sizeRecord(e) else { unknown = true; continue }
                bytes += rec.bytes
                // A cached number that's old or known to be out of date is only "about"
                if !FolderSizeStore.isFresh(rec) || Date().timeIntervalSince(rec.computedAt) > 600 {
                    approx = true; oldest = min(oldest ?? rec.computedAt, rec.computedAt)
                }
            } else if e.size > 0 { bytes += e.size }
        }
        let asOf = oldest.map { L("（文件夹大小是\(FolderWalkMath.age($0))算的）", " (folder sizes as of \(FolderWalkMath.age($0)))") } ?? ""
        let total: String
        if unknown {
            total = L("合计至少 \(Format.bytes(bytes))（有文件夹还没算大小）", "At least \(Format.bytes(bytes)) in total (some folder sizes unknown)")
        } else if approx {
            total = L("合计约 \(Format.bytes(bytes))", "About \(Format.bytes(bytes)) in total") + asOf
        } else {
            total = L("合计 \(Format.bytes(bytes))", "\(Format.bytes(bytes)) in total")
        }
        let title = sel.count == 1 ? L("删除「\(sel[0].name)」？", "Delete “\(sel[0].name)”?") : L("删除选中的 \(sel.count) 项？", "Delete \(sel.count) items?")
        let body = names.joined(separator: "\n") + "\n\n" + total + "\n\n" + (drive
            ? L("会移到 Google Drive 的回收站，30 天内可以在网页版 Drive 的「回收站」里恢复。", "Moves to Google Drive's Trash; recoverable on drive.google.com for 30 days.")
            : L("会从云端删除（文件夹含全部内容），可能无法撤销。", "Deletes from the cloud (folders include all contents). May not be undoable."))
        return (title, body)
    }

    private func renameSelected() {
        guard let r = root, let e = selectedFirst() else { return }
        let a = NSAlert()
        a.messageText = L("重命名", "Rename")
        let field = NSTextField(string: e.name); field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: L("重命名", "Rename")); a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != e.name, !name.contains("/") else { return }
        let here = path
        let newPath = here.isEmpty ? name : here + "/" + name
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.engine.renameEntry(spec: r.spec, e, to: name)
            // Keep the renamed item selected (its path changed; on Drive its ID didn't)
            if ok, self.cacheKey == r.spec + ":" + here { self.pendingRestore = (self.cacheKey, [newPath] + (e.fileID.map { [$0] } ?? []), nil) }
            self.didMutate(spec: r.spec, dirs: [here], subtrees: [e.path])
            if ok { self.setInfo(L("已重命名为「\(name)」", "Renamed to “\(name)”")) } else { self.setWarning(L("重命名失败", "Rename failed")) }
        }
    }

    private func newFolder() {
        guard let r = root else { return }
        if r.kind == .sharedWithMe && path.isEmpty { setWarning(L("「与我共享」里不能直接新建文件夹", "You can't create folders directly in Shared with me")); return }
        let a = NSAlert()
        a.messageText = L("新建文件夹", "New folder")
        let field = NSTextField(string: L("未命名文件夹", "untitled folder")); field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: L("创建", "Create")); a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces); guard !name.isEmpty, !name.contains("/") else { return }
        Task { [weak self] in _ = await self?.createFolder(name) }
    }

    /// mkdir + targeted invalidation; the new folder ends up selected
    @discardableResult
    func createFolder(_ name: String) async -> Bool {
        guard let r = root else { return false }
        let here = path
        let newPath = here.isEmpty ? name : "\(here)/\(name)"
        let ok = await engine.makeFolder(remote: r.spec, path: newPath)
        if ok, cacheKey == r.spec + ":" + here { pendingRestore = (cacheKey, [newPath], nil) }
        didMutate(spec: r.spec, dirs: [here])
        if !ok { setWarning(L("新建文件夹失败", "Couldn't create the folder")) }
        return ok
    }

    private func uploadHere() {
        guard let r = root else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        panel.prompt = L("上传到这里", "Upload here")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if r.kind == .nas, let dir = NASPaths.absolute(path) {
            NASTransfers.shared.push(panel.urls, toDir: dir)
            setInfo(L("正在复制 \(panel.urls.count) 项到 NAS", "Copying \(panel.urls.count) item(s) to the NAS"))
            return
        }
        let rest = r.kind == .remote ? engine.sendCardsToSheet(panel.urls, remote: r.remote, root: path) : panel.urls
        guard !rest.isEmpty else { return }
        engine.addUploadJobs(sources: rest, destRemote: r.spec, destPath: path, intoChosenFolder: true)
        setInfo(L("已加入 \(rest.count) 个上传任务", "Queued \(rest.count) upload(s)"))
    }

    private func getInfo() {
        guard let r = root, let e = selectedFirst() else { return }
        let vc = InfoSheetVC(entry: e, spec: r.spec, engine: engine, cached: e.isDir ? sizeRecord(e) : nil) { [weak self] in
            guard let self else { return }
            self.requestWalk(r, e.path, id: e.fileID, manual: true)
        }
        infoSheet = vc
        presentAsSheet(vc)
    }

    private func fileID(for e: RemoteEntry?) async -> String? {
        guard let r = root else { return nil }
        if let e {
            if let id = e.fileID { return id }
            return await engine.driveFolderID(r, path: e.path)
        }
        return await engine.driveFolderID(r, path: path)
    }

    private func shareSelected() {
        guard let r = root else { return }
        let e = selectedFirst()
        Task { [weak self] in
            guard let self else { return }
            guard let fid = await self.fileID(for: e) else { self.setWarning(L("这个位置不能共享", "This location can't be shared")); return }
            let name = e?.name ?? (self.path.isEmpty ? r.title : (self.path as NSString).lastPathComponent)
            self.presentAsSheet(ShareSheetVC(engine: self.engine, remote: r.remote, fileID: fid, name: name, isDir: e?.isDir ?? true))
        }
    }
    private func shareCurrentFolder() {
        guard let r = root else { return }
        Task { [weak self] in
            guard let self, let fid = await self.fileID(for: nil) else { return }
            let name = self.path.isEmpty ? r.title : (self.path as NSString).lastPathComponent
            self.presentAsSheet(ShareSheetVC(engine: self.engine, remote: r.remote, fileID: fid, name: name, isDir: true))
        }
    }

    private func copyLink() {
        guard let r = root, let e = selectedFirst() else { return }
        Task { [weak self] in
            guard let self, let fid = await self.fileID(for: e) else { return }
            let link = (await self.engine.driveFileInfo(remote: r.remote, fileID: fid))?["webViewLink"] as? String
                ?? (e.isDir ? "https://drive.google.com/drive/folders/\(fid)" : "https://drive.google.com/file/d/\(fid)/view")
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link, forType: .string)
            self.setInfo(L("已拷贝链接（别人能否打开取决于共享设置）", "Link copied (whether others can open it depends on sharing)"))
        }
    }

    private func openWeb() {
        guard let e = selectedFirst() else { return }
        Task { [weak self] in
            guard let self, let fid = await self.fileID(for: e) else { return }
            NSWorkspace.shared.open(URL(string: e.isDir ? "https://drive.google.com/drive/folders/\(fid)" : "https://drive.google.com/file/d/\(fid)/view")!)
        }
    }

    // MARK: 打开分享链接

    private func promptOpenLink() {
        guard let drive = engine.remotes.first(where: \.isDrive) else {
            setWarning(L("先在「我的网盘」连接 Google Drive", "Connect Google Drive first (Remotes)")); return
        }
        let a = NSAlert()
        a.messageText = L("打开 Google Drive 分享链接", "Open a Google Drive link")
        a.informativeText = L("粘贴朋友发来的文件夹或文件链接。文件夹会出现在左边「链接」里，可以浏览、预览、下载；有编辑权限还能上传。",
                              "Paste a folder or file link. Folders appear under “Links” on the left to browse, preview and download — and upload, if you can edit.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.placeholderString = "https://drive.google.com/drive/folders/…"
        if let s = NSPasteboard.general.string(forType: .string), DriveLink.parse(s) != nil { field.stringValue = s }
        a.accessoryView = field
        a.addButton(withTitle: L("打开", "Open")); a.addButton(withTitle: L("取消", "Cancel"))
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard let parsed = DriveLink.parse(field.stringValue) else { setWarning(L("看不懂这个链接", "That doesn't look like a Drive link")); return }
        spinner.startAnimation(nil)
        setInfo(L("正在打开链接…", "Opening link…"))
        Task { [weak self] in
            guard let self else { return }
            let info = await self.engine.driveFileInfo(remote: drive.name, fileID: parsed.id)
            self.spinner.stopAnimation(nil)
            guard let info else {
                self.setWarning(L("打不开：链接无效，或者你的账号没有访问权限", "Can't open: invalid link, or your account has no access")); return
            }
            let name = info["name"] as? String ?? parsed.id
            if (info["mimeType"] as? String) == "application/vnd.google-apps.folder" {
                let r = BrowseRoot(kind: .link, remote: drive.name, folderID: parsed.id, title: name)
                var links = BrowseRoot.savedLinks; links.removeAll { $0.folderID == parsed.id }; links.insert(r, at: 0)
                BrowseRoot.savedLinks = links
                self.rebuildSources()
                self.go(r, path: "")
                let canAdd = ((info["capabilities"] as? [String: Any])?["canAddChildren"] as? Bool) ?? false
                self.setInfo(canAdd ? L("已打开「\(name)」· 你可以往里上传", "Opened “\(name)” · you can upload here")
                                    : L("已打开「\(name)」· 只读（没有上传权限）", "Opened “\(name)” · read-only"))
            } else {
                let size = (info["size"] as? String).flatMap(Int64.init) ?? 0
                let b = NSAlert()
                b.messageText = L("下载「\(name)」？", "Download “\(name)”?")
                b.informativeText = (size > 0 ? Format.bytes(size) + " · " : "") + L("会保存到「下载」文件夹。", "Saves to your Downloads folder.")
                b.addButton(withTitle: L("下载", "Download")); b.addButton(withTitle: L("取消", "Cancel"))
                guard b.runModal() == .alertFirstButtonReturn else { return }
                let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
                self.setInfo(L("正在下载「\(name)」…", "Downloading “\(name)”…"))
                let ok = await self.engine.driveDownloadByID(remote: drive.name, fileID: parsed.id, into: dl)
                if ok { self.setInfo(L("已下载到「下载」：\(name)", "Downloaded to Downloads: \(name)")) }
                else { self.setWarning(L("下载失败（详见运行日志）", "Download failed (see Logs)")) }
                if ok { NSWorkspace.shared.activateFileViewerSelecting([dl.appendingPathComponent(name)]) }
            }
        }
    }

    // MARK: 自检 / 截图钩子（只在 GIGAFERRY_DATA_DIR 测试目录下生效）

    var onTestListed: ((String) -> Void)?
    var onTestSizerFinished: ((FolderSizer.Target, FolderSizeRecord?, String?) -> Void)?
    var testEntries: [RemoteEntry] { entries }
    var testSelectedIDs: [String] { selected().map(stableID) }
    var testLocation: (spec: String, path: String)? { root.map { ($0.spec, path) } }
    var testLoaded: Bool { pageState == .loaded && entriesKey == cacheKey && shownKey == cacheKey }
    var testGrid: Bool { shownGrid }
    func testSetGrid(_ grid: Bool) { viewSeg.selectedSegment = grid ? 0 : 1; applyViewMode() }
    func testSelect(paths: [String]) { applySelection(entries.indices.filter { paths.contains(entries[$0].path) }); updateStatus() }
    func testSort(_ key: String, ascending: Bool) { sortKey = key; sortAsc = ascending; applyFilterSort() }
    func testSetMediaOnly(_ on: Bool) { Prefs.set(on, forKey: Self.mediaOnlyKey); applyFilterSort() }
    func testReload() { reload() }
    func testSizeText(_ path: String) -> String? { entries.first { $0.path == path }.map { sizeShown($0).text } }
    func testSizeStatus() -> String { sizeBox.isHidden ? "" : sizeLabel.stringValue }
    func testBackPlace() -> (path: String, selection: [String])? { back.last.map { ($0.path, $0.selection) } }
    func testGoBack() { goBack() }
    func testGoUp() { goUp() }
    func testDidMutate(spec: String, dirs: [String], subtrees: [String] = []) { didMutate(spec: spec, dirs: dirs, subtrees: subtrees) }
    var testBanner: String { infoBanner.stringValue }
    var testStatus: String { statusLabel.stringValue }
    var testEmptyTitle: String { emptyView.isHidden ? "" : emptyTitle.stringValue }
    var testDropView: NSView { shownGrid ? collection : table }
    var testMovesFinished: Int { movesFinished }
    func testMoveSelectedTo() { moveSelectedTo() }
    var testMovePicker: DriveFolderPicker? { presentedViewControllers?.compactMap { $0 as? DriveFolderPicker }.first }
    var testMenuTitles: [String] { let m = NSMenu(); menuNeedsUpdate(m); return m.items.map(\.title) }
    var testBackgroundMenuTitles: [String] { backgroundMenu().items.map(\.title) }
    func testDownloadToNAS() { downloadSelectedToNAS() }
    var testNASSheet: NASDownloadSheet? { presentedViewControllers?.compactMap { $0 as? NASDownloadSheet }.first }
    func testTapSizeAction() { sizeActionTapped() }
    /// What the planner would walk for `list` at path `p` of the open cloud (nothing is requested)
    func testPlanTargets(_ list: [RemoteEntry], at p: String) -> [String] { root.map { planTargets($0, p, list).map(\.path) } ?? [] }

    private func startTestHooks() {
        guard isTestDataDir else { return }
        let env = ProcessInfo.processInfo.environment
        if let remote = env["GIGAFERRY_SELFTEST_SIZES"], let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            let phase = Int(env["GIGAFERRY_SELFTEST_SIZES_PHASE"] ?? "1") ?? 1
            Task { [weak self] in await self?.runSizesSelfTest(remote: remote, phase: phase, slow: env["GIGAFERRY_SELFTEST_SIZES_SLOW"]) }
            return
        }
        if let remote = env["GIGAFERRY_SELFTEST_MOVETO"], let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            Task { [weak self] in await self?.runMoveToSelfTest(remote: remote, local: env["GIGAFERRY_SELFTEST_MOVETO_DIR"] ?? "", shots: env["GIGAFERRY_SNAPSHOT_MOVETO"]) }
            return
        }
        if let remote = env["GIGAFERRY_SELFTEST_DROP"], let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            Task { [weak self] in await self?.runDropSelfTest(remote: remote) }
            return
        }
        if let remote = env["GIGAFERRY_SELFTEST_VIEWER"], let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            Task { [weak self] in await self?.runViewerSelfTest(remote: remote, shots: env["GIGAFERRY_SNAPSHOT_VIEWER"]) }
            return
        }
        if let remote = env["GIGAFERRY_SELFTEST_PREVIEW"], let cfg = env["RCLONE_CONFIG"], !cfg.hasPrefix(NSHomeDirectory() + "/.config") {
            Task { [weak self] in await self?.runPreviewSelfTest(remote: remote, shots: env["GIGAFERRY_SNAPSHOT_PREVIEW"]) }
            return
        }
        // Snapshot: GIGAFERRY_BROWSE_REVEAL=<spec> opens that location (e.g. a Shared drive) once the clouds are listed
        if let spec = env["GIGAFERRY_BROWSE_REVEAL"], !spec.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.reveal(remote: spec, path: "") }
        }
        // Snapshot: GIGAFERRY_BROWSE_SELECT=<name> selects that item once the first listing is on screen
        if let name = env["GIGAFERRY_BROWSE_SELECT"] {
            onTestListed = { [weak self] _ in
                guard let self else { return }
                self.onTestListed = nil
                let rows = self.entries.indices.filter { self.entries[$0].name == name }
                self.applySelection(rows); self.updateStatus()
                if let f = rows.first { self.scrollTo(f) }
            }
        }
    }
}

private extension Double {
    func clamped(_ lo: Double, _ hi: Double, default d: Double) -> Double { self == 0 ? d : Swift.min(hi, Swift.max(lo, self)) }
}

// (The photo & video viewer — PreviewController — lives in MediaViewer.swift)

/// 能接收方向键/空格的预览窗
final class KeyPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
}

// MARK: - 共享面板

@MainActor
final class ShareSheetVC: NSViewController {
    private let engine: QueueEngine
    private let remote: String
    private let fileID: String
    private let name: String
    private let isDir: Bool
    private var perms: [DrivePermission] = []
    private let peopleStack = NSStackView()
    private let generalPopup = NSPopUpButton()
    private let emailField = NSTextField()
    private let rolePopup = NSPopUpButton()
    private let notifyCheck = NSButton(checkboxWithTitle: L("发邮件通知对方", "Notify by email"), target: nil, action: nil)
    private let status = makeLabel("", size: 11.5, color: .secondaryLabelColor)
    private var link = ""

    init(engine: QueueEngine, remote: String, fileID: String, name: String, isDir: Bool) {
        self.engine = engine; self.remote = remote; self.fileID = fileID; self.name = name; self.isDir = isDir
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 520)) }

    override func viewDidLoad() {
        super.viewDidLoad()
        let title = makeLabel(L("共享「\(name)」", "Share “\(name)”"), size: 16, weight: .bold)
        title.lineBreakMode = .byTruncatingMiddle
        let addTitle = makeLabel(L("添加人员", "Add people"), size: 12.5, weight: .semibold)
        emailField.placeholderString = L("对方的 Gmail 邮箱", "Their Google email")
        emailField.translatesAutoresizingMaskIntoConstraints = false
        rolePopup.addItems(withTitles: [L("可查看", "Viewer"), L("可评论", "Commenter"), L("可编辑", "Editor")])
        rolePopup.selectItem(at: isDir ? 2 : 0)
        notifyCheck.state = .on
        let send = CFButton(L("发送邀请", "Invite"), style: .primary, size: .small) { [weak self] in self?.invite() }
        let addRow = hstack([emailField, rolePopup, send], spacing: 8)
        emailField.widthAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true

        let peopleTitle = makeLabel(L("有访问权限的人", "People with access"), size: 12.5, weight: .semibold)
        peopleStack.orientation = .vertical; peopleStack.alignment = .leading; peopleStack.spacing = 4

        let generalTitle = makeLabel(L("常规访问（链接）", "General access (link)"), size: 12.5, weight: .semibold)
        generalPopup.addItems(withTitles: [L("仅限受邀的人", "Restricted"), L("任何获得链接的人 · 可查看", "Anyone with the link · Viewer"),
                                           L("任何获得链接的人 · 可编辑", "Anyone with the link · Editor")])
        generalPopup.target = self; generalPopup.action = #selector(generalChanged)
        let copy = CFButton(L("复制链接", "Copy link"), style: .secondary, size: .small, symbol: "link") { [weak self] in self?.copyLink() }

        let note = captionLabel(L("空间算谁的：在 Google Drive 里，文件占用「上传者（文件所有者）」的空间。朋友往你共享的文件夹里上传，占的是朋友自己的空间；你往朋友的文件夹里上传，占的是你的空间。",
                                  "Storage: in Google Drive, files count against the uploader's (owner's) storage. Friends uploading into your shared folder use their own quota; you uploading into theirs uses yours."),
                                maxWidth: 470)
        let done = CFButton(L("完成", "Done"), style: .secondary) { [weak self] in self?.dismiss(nil) }
        let col = vstack([title, generalTitle, hstack([generalPopup, copy], spacing: 8), HairlineView(),
                          addTitle, addRow, notifyCheck, HairlineView(), peopleTitle, peopleStack, note,
                          hstack([status, flexibleSpacer(), done], spacing: 8)], spacing: 10)
        col.setCustomSpacing(16, after: title)
        col.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: view.topAnchor, constant: 22), col.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            col.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24), col.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -20),
        ])
        for v in col.arrangedSubviews where v is HairlineView || v is NSStackView { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        refresh()
    }

    private func refresh() {
        status.stringValue = L("正在读取共享设置…", "Loading sharing settings…")
        Task { [weak self] in
            guard let self else { return }
            async let p = self.engine.drivePermissions(remote: self.remote, fileID: self.fileID)
            async let info = self.engine.driveFileInfo(remote: self.remote, fileID: self.fileID)
            let (perms, meta) = await (p, info)
            self.link = meta?["webViewLink"] as? String ?? ""
            guard let perms else {
                self.status.stringValue = L("读取不到共享设置（可能只有所有者能看）", "Can't read sharing (only the owner may see it)"); return
            }
            self.perms = perms
            self.status.stringValue = ""
            let anyone = perms.first { $0.type == "anyone" }
            self.generalPopup.selectItem(at: anyone == nil ? 0 : (anyone!.role == "writer" ? 2 : 1))
            self.peopleStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for p in perms where p.type != "anyone" {
                let who = makeLabel(p.who, size: 12.5); who.lineBreakMode = .byTruncatingMiddle
                who.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let role = makeLabel(p.roleLabel, size: 12, color: .secondaryLabelColor)
                var row: [NSView] = [who, flexibleSpacer(), role]
                if p.role != "owner" {
                    let pid = p.id
                    row.append(CFButton(L("移除", "Remove"), style: .danger, size: .small) { [weak self] in self?.remove(pid) })
                }
                let h = hstack(row, spacing: 8)
                self.peopleStack.addArrangedSubview(h)
                h.widthAnchor.constraint(equalTo: self.peopleStack.widthAnchor).isActive = true
            }
        }
    }

    @objc private func generalChanged() {
        let want = generalPopup.indexOfSelectedItem
        status.stringValue = L("正在保存…", "Saving…")
        Task { [weak self] in
            guard let self else { return }
            var err: String? = nil
            if let cur = self.perms.first(where: { $0.type == "anyone" }) { err = await self.engine.driveUnshare(remote: self.remote, fileID: self.fileID, permissionID: cur.id) }
            if err == nil, want > 0 { err = await self.engine.driveShare(remote: self.remote, fileID: self.fileID, type: "anyone", role: want == 2 ? "writer" : "reader") }
            if let err { self.status.stringValue = err } else { self.refresh() }
            if err == nil && want > 0 { self.copyLink() }
        }
    }

    private func invite() {
        let email = emailField.stringValue.trimmingCharacters(in: .whitespaces)
        guard email.contains("@") else { status.stringValue = L("请填写对方的邮箱", "Enter an email address"); return }
        let role = ["reader", "commenter", "writer"][rolePopup.indexOfSelectedItem]
        status.stringValue = L("正在发送…", "Sending…")
        Task { [weak self] in
            guard let self else { return }
            if let err = await self.engine.driveShare(remote: self.remote, fileID: self.fileID, type: "user", role: role, email: email, notify: self.notifyCheck.state == .on) {
                self.status.stringValue = err
            } else {
                self.emailField.stringValue = ""
                self.refresh()
                self.status.stringValue = L("已共享给 \(email)", "Shared with \(email)")
            }
        }
    }

    private func remove(_ pid: String) {
        Task { [weak self] in
            guard let self else { return }
            if let err = await self.engine.driveUnshare(remote: self.remote, fileID: self.fileID, permissionID: pid) { self.status.stringValue = err }
            else { self.refresh() }
        }
    }

    private func copyLink() {
        let l = link.isEmpty ? (isDir ? "https://drive.google.com/drive/folders/\(fileID)" : "https://drive.google.com/file/d/\(fileID)/view") : link
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(l, forType: .string)
        status.stringValue = L("链接已复制，可以直接发给朋友", "Link copied — paste it to your friend")
    }
}

// MARK: - Get Info sheet

@MainActor
final class InfoSheetVC: NSViewController {
    let entry: RemoteEntry
    let spec: String
    private let engine: QueueEngine
    private let cached: FolderSizeRecord?
    private let onCalculate: () -> Void
    private let sizeValue = makeLabel("", size: 13, weight: .medium)
    private let spinner = NSProgressIndicator()

    /// cached: the folder's size from the size cache (shown at once); onCalculate starts a manual walk, whose
    /// result arrives through showResult(_:error:)
    init(entry: RemoteEntry, spec: String, engine: QueueEngine, cached: FolderSizeRecord?, onCalculate: @escaping () -> Void) {
        self.entry = entry; self.spec = spec; self.engine = engine; self.cached = cached; self.onCalculate = onCalculate
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 260)) }

    static func describe(_ r: FolderSizeRecord) -> String {
        var s = (r.isOutdated ? "≈ " : "") + Format.bytes(r.bytes)
            + L("（\(FolderWalkMath.grouped(r.files)) 个文件）", " (\(FolderWalkMath.grouped(r.files)) files)")
            + " · " + FolderWalkMath.age(r.computedAt) + (r.isOutdated ? L("，之后有变化", ", changed since") : "")
        if r.sizeless > 0 { s += L("，另有 \(r.sizeless) 个 Google 文档", ", plus \(r.sizeless) Google Docs") }
        return s
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: entry.isDir ? "folder.fill" : "doc", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 34, weight: .regular)
        icon.contentTintColor = Theme.accent
        let name = makeLabel(entry.name, size: 16, weight: .bold, multiline: true)

        if entry.isDir { sizeValue.stringValue = cached.map(Self.describe) ?? L("（未计算）", "(not calculated)") }
        else { sizeValue.stringValue = entry.size < 0 ? L("—（Google 文档不占空间）", "— (Google Docs use no storage)") : Format.bytes(entry.size) }
        sizeValue.font = Typo.number(13, .medium)
        sizeValue.lineBreakMode = .byTruncatingTail
        sizeValue.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isHidden = true

        var rows: [NSView] = [
            infoRow(L("类型", "Kind"), entry.isDir ? L("文件夹", "Folder") : ((entry.name as NSString).pathExtension.uppercased() + " " + L("文件", "file"))),
            infoRow(L("位置", "Where"), "\(spec):\(entry.path)"),
            infoRow(L("修改时间", "Modified"), Format.dateShort(entry.modTime)),
        ]
        let sizeKey = makeLabel(L("大小", "Size") + "：", size: 12, color: .secondaryLabelColor)
        sizeKey.widthAnchor.constraint(equalToConstant: 70).isActive = true    // same key column as infoRow
        let sizeRow = hstack([sizeKey, sizeValue, spinner, flexibleSpacer()])
        rows.append(sizeRow)
        if entry.isDir {
            let calc = NSButton(title: cached == nil ? L("计算大小", "Calculate size") : L("重新计算", "Recalculate"), target: nil, action: nil)
            calc.bezelStyle = .rounded; calc.controlSize = .small
            calc.onAction { [weak self] in self?.calculate() }
            rows.append(hstack([calc, flexibleSpacer()]))
        }

        let close = NSButton(title: L("完成", "Done"), target: nil, action: nil)
        close.bezelStyle = .rounded; close.keyEquivalent = "\r"
        close.onAction { [weak self] in self.map { $0.dismiss($0) } }

        let stack = vstack([hstack([icon, name]), divider()] + rows + [hstack([flexibleSpacer(), close])], spacing: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
        ])
        for r in rows { r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }

    private func infoRow(_ k: String, _ v: String) -> NSView {
        let kl = makeLabel(k + "：", size: 12, color: .secondaryLabelColor)
        kl.widthAnchor.constraint(equalToConstant: 70).isActive = true
        let vl = makeLabel(v, size: 12, multiline: true); vl.isSelectable = true
        return hstack([kl, vl])
    }

    private func calculate() {
        spinner.isHidden = false; spinner.startAnimation(nil)
        sizeValue.stringValue = L("计算中…（只读取文件列表）", "Calculating… (reads the file list only)")
        onCalculate()
    }

    func showResult(_ rec: FolderSizeRecord?, error: String?) {
        spinner.stopAnimation(nil); spinner.isHidden = true
        if let rec { sizeValue.stringValue = Self.describe(rec) }
        else { sizeValue.stringValue = L("计算失败", "Failed") + (error.map { L("：", ": ") + $0 } ?? "") }
    }
}
