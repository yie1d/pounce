import AppKit
import Carbon
import PounceCore

/// ⌘⇧V 的剪贴板历史窗口，照 CVAssistant HistoryWindowController 做，去掉收藏 / 置顶 / 分组。
/// 不抢焦点的浮动面板：弹出时前台还是原来的 app，↩ 收起窗口后 ⌘V 直接粘到原来的输入位置。
/// 500×440 起，能拖大小，位置和大小用 frame autosave 记住（和设置窗口一样）。失焦就收起。
/// 按键：↑↓ 选，↩ 粘贴，⌘C 复制，⌘⌫ 删除，⌘Z 撤销删除，⌘Y 看全文 / 大图，Esc 先清空搜索再关闭。
/// 焦点一直在底部搜索框里；类型下拉只用鼠标点，不进 Tab 顺序。
@MainActor
final class ClipboardWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static let autosaveName = "PounceClipboard"
    static let rowHeight: CGFloat = 64

    unowned let feature: ClipboardFeature
    let panel = ClipPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 440))
    let table = ClipTable()
    let scroll = NSScrollView()
    let searchField = NSSearchField()
    let kindPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let statusLabel = NSTextField(labelWithString: "")
    let emptyLabel = NSTextField(labelWithString: "")

    private(set) var items: [ClipItem] = []
    private var kind: ClipKindFilter = .all
    private var keyMonitor: Any?
    private var statusTimer: Timer?
    /// 预览、确认框期间失焦不收起
    private var suppressHide = false

    init(feature: ClipboardFeature) {
        self.feature = feature
        super.init()
        buildUI()
        panel.delegate = self
        // 有存过的位置就用，没有就放在鼠标所在屏幕中间
        if !panel.setFrameUsingName(Self.autosaveName) { centerOnMouseScreen() }
        panel.setFrameAutosaveName(Self.autosaveName)
    }

    var isVisible: Bool { panel.isVisible }

    // MARK: 显示 / 隐藏

    func show() {
        ensureOnScreen()
        // 每次打开都回到初始状态：清掉上次的搜索字和类型筛选
        searchField.stringValue = ""
        kind = .all
        kindPopup.selectItem(withTag: kind.rawValue)
        reload(keepSelection: false)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        installKeyMonitor()
    }

    /// refocus：Esc、↩、⌘⇧V 关的为 true；点到别处关的为 false（主面板跟着收起）
    func hide(refocus: Bool = true) {
        feature.closePreview()
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        removeKeyMonitor()
        Features.shared.panel?.releaseFromClipboard(refocus: refocus)
    }

    func windowDidResignKey(_ n: Notification) {
        // 点到别的 app 就收起（预览、确认框打开时除外）
        guard !suppressHide else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.suppressHide, NSApp.keyWindow !== self.panel else { return }
                self.hide(refocus: false)
            }
        }
    }

    func windowWillClose(_ n: Notification) { removeKeyMonitor() }

    private func centerOnMouseScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { panel.center(); return }
        let s = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: vf.midX - s.width / 2, y: vf.midY - s.height / 2))
    }

    /// 记住的位置在拔掉的显示器上：挪回来
    private func ensureOnScreen() {
        let f = panel.frame
        let visible = NSScreen.screens.contains { s in
            let i = s.visibleFrame.intersection(f)
            return i.width >= 80 && i.height >= 80
        }
        if !visible { centerOnMouseScreen() }
    }

    // MARK: 界面

    private func buildUI() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        panel.contentView = effect

        let title = NSTextField(labelWithString: "剪贴板")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .tertiaryLabelColor
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let col = NSTableColumn(identifier: .init("clip"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.style = .inset
        table.refusesFirstResponder = true      // 焦点留在搜索框
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.onDelete = { [weak self] row in self?.select(row); self?.deleteSelected() }
        table.onOpenLinks = { [weak self] row in self?.select(row); self?.openLinksSelected() }
        table.onCopyLinks = { [weak self] row in self?.select(row); self?.copyLinksSelected() }
        table.hasLinks = { [weak self] row in
            guard let self, self.items.indices.contains(row) else { return false }
            return !self.feature.links(self.items[row]).isEmpty
        }

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        searchField.placeholderString = "搜索正文、链接或来源 app"
        searchField.font = .systemFont(ofSize: 13)
        searchField.delegate = self
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = true
        searchField.focusRingType = .none

        for k in ClipKindFilter.allCases {
            let it = NSMenuItem(title: k.title, action: nil, keyEquivalent: "")
            it.image = NSImage(systemSymbolName: k.symbol, accessibilityDescription: k.title)
            it.tag = k.rawValue
            kindPopup.menu?.addItem(it)
        }
        kindPopup.selectItem(withTag: kind.rawValue)
        kindPopup.target = self
        kindPopup.action = #selector(kindChanged)
        kindPopup.refusesFirstResponder = true   // 只用鼠标，不占 Tab
        kindPopup.setContentHuggingPriority(.required, for: .horizontal)

        let sep = NSBox()
        sep.boxType = .separator

        for v in [title, statusLabel, scroll, emptyLabel, sep, searchField, kindPopup] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(v)
        }
        let top: CGFloat = 28   // 标题栏（红绿灯）高度
        NSLayoutConstraint.activate([
            title.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            title.centerYAnchor.constraint(equalTo: effect.topAnchor, constant: top / 2),
            statusLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: top),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: sep.topAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            sep.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: searchField.topAnchor, constant: -8),
            searchField.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            searchField.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -10),
            kindPopup.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 8),
            kindPopup.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -10),
            kindPopup.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            kindPopup.widthAnchor.constraint(equalToConstant: 92),
        ])
    }

    // MARK: 数据

    /// keepSelection：按 id 保持选中（新记了一条时别跳走）；否则选第一条
    func reload(keepSelection: Bool) {
        let keepID = keepSelection ? selectedItem?.id : nil
        guard let store = feature.store else {
            items = []
            table.reloadData()
            showEmpty("剪贴板历史打不开")
            return
        }
        do {
            items = try store.browse(search: searchField.stringValue, kind: kind, limit: 500)
        } catch {
            items = []
            flash("读取剪贴板历史失败")
        }
        table.reloadData()
        if items.isEmpty {
            let filtering = !searchField.stringValue.isEmpty || kind != .all
            showEmpty(filtering ? "没有符合的记录" : (feature.isPaused ? "剪贴板记录已暂停" : "还没有剪贴板记录"))
        } else {
            emptyLabel.isHidden = true
        }
        if let keepID, let r = items.firstIndex(where: { $0.id == keepID }) { select(r) } else { select(0) }
        updateStatus()
    }

    private func showEmpty(_ text: String) {
        emptyLabel.stringValue = text
        emptyLabel.isHidden = false
    }

    private func updateStatus() {
        guard statusTimer == nil else { return }
        statusLabel.stringValue = "\(items.count) 条" + (feature.isPaused ? " · 已暂停记录" : "")
    }

    /// 右上角显示一句话，3 秒后恢复成条数
    func flash(_ text: String) {
        statusTimer?.invalidate()
        statusLabel.stringValue = text
        statusTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.statusTimer = nil
                self?.updateStatus()
            }
        }
    }

    var selectedItem: ClipItem? {
        let r = table.selectedRow
        return items.indices.contains(r) ? items[r] : nil
    }

    func select(_ row: Int) {
        guard !items.isEmpty else { return }
        let r = max(0, min(row, items.count - 1))
        table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    private func move(_ d: Int) {
        guard !items.isEmpty else { return }
        let cur = table.selectedRow < 0 ? (d > 0 ? -1 : items.count) : table.selectedRow
        select(cur + d)
    }

    private var pageRows: Int { max(1, Int(scroll.contentView.bounds.height / (Self.rowHeight + 2)) - 1) }

    // MARK: 动作

    @objc private func kindChanged() {
        kind = ClipKindFilter(rawValue: kindPopup.selectedTag()) ?? .all
        reload(keepSelection: false)
        panel.makeFirstResponder(searchField)
    }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        select(table.clickedRow)
        pasteSelected()
    }

    func pasteSelected() {
        guard let c = selectedItem else { return }
        if let err = feature.paste(c, hide: { hide() }) { flash(err) }
    }

    func copySelected() {
        guard let c = selectedItem else { return }
        if let err = feature.copy(c) { flash(err); return }
        flash("已复制")
        reload(keepSelection: true)
    }

    func deleteSelected() {
        guard let c = selectedItem else { return }
        let row = table.selectedRow
        if let err = feature.delete(c) { flash(err); return }
        reload(keepSelection: false)
        select(row)   // 选中原位置（也就是下一条）
        flash("已删除 · ⌘Z 撤销")
    }

    func undoDelete() {
        switch feature.undoDelete() {
        case .success(let it):
            reload(keepSelection: false)
            if let r = items.firstIndex(where: { $0.id == it.id }) { select(r) }
            flash("已恢复")
        case .failure(let e):
            flash(e.text)
        }
    }

    func previewSelected() {
        if feature.isPreviewVisible { feature.closePreview(); return }
        guard let c = selectedItem else { return }
        feature.showPreview(c, host: self)
    }

    func openLinksSelected() {
        guard let c = selectedItem else { return }
        if let err = feature.openLinks(c) { flash(err) } else { hide() }
    }

    func copyLinksSelected() {
        guard let c = selectedItem else { return }
        flash(feature.copyLinks(c))
    }

    // MARK: 按键（和主面板一样用本地监听，只管这个窗口）

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self, e.window === self.panel else { return e }
                return self.handle(e) ? nil : e
            }
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    /// 返回 true 表示吃掉这个键
    func handle(_ e: NSEvent) -> Bool {
        let editor = searchField.currentEditor() as? NSTextView
        // 输入法组字时，所有键交给输入法
        if editor?.hasMarkedText() == true { return false }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let hasSelection = (editor?.selectedRange().length ?? 0) > 0
        switch (Int(e.keyCode), mods) {
        case (kVK_DownArrow, []), (kVK_ANSI_N, [.control]): move(1); return true
        case (kVK_UpArrow, []), (kVK_ANSI_P, [.control]): move(-1); return true
        case (kVK_PageDown, []): move(pageRows); return true
        case (kVK_PageUp, []): move(-pageRows); return true
        case (kVK_DownArrow, [.command]): select(items.count - 1); return true
        case (kVK_UpArrow, [.command]): select(0); return true
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []): pasteSelected(); return true
        case (kVK_ANSI_C, [.command]):
            if hasSelection { editor?.copy(nil); return true }   // 搜索框里选了字：复制那几个字
            copySelected(); return true
        case (kVK_Delete, [.command]):
            if selectedItem != nil { deleteSelected(); return true }
            return false                                         // 没有选中的：交给搜索框（删到行首）
        case (kVK_ANSI_Z, [.command]):
            if feature.canUndoDelete { undoDelete(); return true }
            editor?.undoManager?.undo(); return true
        case (kVK_ANSI_Y, [.command]): previewSelected(); return true
        case (kVK_Escape, _):
            if !searchField.stringValue.isEmpty { searchField.stringValue = ""; reload(keepSelection: false); return true }
            hide(); return true
        case (kVK_Tab, _): return true                           // 不切焦点
        // 没有主菜单的 accessory app 里，输入框的编辑快捷键要自己接（照 CVAssistant handleSearchEditingShortcut）
        case (kVK_ANSI_A, [.command]): editor?.selectAll(nil); return true
        case (kVK_ANSI_V, [.command]): editor?.paste(nil); return true
        case (kVK_ANSI_X, [.command]): editor?.cut(nil); return true
        default: return false
        }
    }

    // MARK: 搜索框

    func controlTextDidChange(_ obj: Notification) { reload(keepSelection: false) }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    /// 焦点一直在搜索框，表格不是第一响应者；选中行照样用强调色，不然看不清选的是哪条
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ClipRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: ClipCell.id, owner: nil) as? ClipCell) ?? ClipCell()
        let c = items[row]
        cell.configure(c, hasLinks: !feature.links(c).isEmpty)
        cell.onOpenLinks = { [weak self, weak cell] in
            guard let self, let cell else { return }
            let r = self.table.row(for: cell)
            if r >= 0 { self.select(r); self.openLinksSelected() }
        }
        cell.onCopyLinks = { [weak self, weak cell] in
            guard let self, let cell else { return }
            let r = self.table.row(for: cell)
            if r >= 0 { self.select(r); self.copyLinksSelected() }
        }
        return cell
    }
}

extension ClipboardWindow: ClipPreviewHost {
    var previewAnchor: NSWindow { panel }
    func previewWillShow() { suppressHide = true }
    func previewDidClose() {
        suppressHide = false
        if panel.isVisible { panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(searchField) }
    }
    func previewLostFocus() { suppressHide = false; hide(refocus: false) }
}

/// 不抢焦点、能拖大小的浮动面板（照 CVAssistant FloatingPanel）。.nonactivatingPanel 必须在初始化时给。
final class ClipPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "剪贴板"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        minSize = NSSize(width: 320, height: 300)
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ClipRowView: NSTableRowView {
    override var isEmphasized: Bool { get { true } set {} }
}

/// 右键：打开链接、复制链接、删除
final class ClipTable: NSTableView {
    var onDelete: ((Int) -> Void)?
    var onOpenLinks: ((Int) -> Void)?
    var onCopyLinks: ((Int) -> Void)?
    var hasLinks: ((Int) -> Bool)?
    private var menuRow = -1

    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        guard r >= 0 else { return nil }
        menuRow = r
        selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        let m = NSMenu()
        if hasLinks?(r) == true {
            m.addItem(withTitle: "打开链接", action: #selector(openLinks), keyEquivalent: "").target = self
            m.addItem(withTitle: "复制链接", action: #selector(copyLinks), keyEquivalent: "").target = self
            m.addItem(.separator())
        }
        m.addItem(withTitle: "删除", action: #selector(deleteRow), keyEquivalent: "").target = self
        return m
    }

    @objc private func openLinks() { onOpenLinks?(menuRow) }
    @objc private func copyLinks() { onCopyLinks?(menuRow) }
    @objc private func deleteRow() { onDelete?(menuRow) }
}

/// 一行：左边类型图标或缩略图，中间最多 3 行内容 + 来源，右边时间；悬停且带链接时时间下面出现「打开链接」「复制链接」。
final class ClipCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("ClipCell")
    static let titleFont = NSFont.systemFont(ofSize: 12.5)
    static let iconSize: CGFloat = 36
    static let rightWidth: CGFloat = 84

    let icon = NSImageView()
    let title = NSTextField(wrappingLabelWithString: "")
    let meta = NSTextField(labelWithString: "")
    let time = NSTextField(labelWithString: "")
    let openButton = NSButton()
    let copyButton = NSButton()
    var onOpenLinks: (() -> Void)?
    var onCopyLinks: (() -> Void)?
    private var hasLinks = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 5
        icon.layer?.masksToBounds = true
        title.font = Self.titleFont
        title.maximumNumberOfLines = 3
        title.lineBreakMode = .byTruncatingTail
        title.cell?.truncatesLastVisibleLine = true
        title.isSelectable = false
        meta.font = .systemFont(ofSize: 10.5)
        meta.textColor = .secondaryLabelColor
        meta.lineBreakMode = .byTruncatingMiddle
        time.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        time.textColor = .secondaryLabelColor
        time.alignment = .right
        setup(openButton, "arrow.up.right.square", "打开链接", #selector(openClicked))
        setup(copyButton, "link", "复制链接", #selector(copyClicked))
        for v in [icon, title, meta, time, openButton, copyButton] as [NSView] { addSubview(v) }
        textField = title
        imageView = icon
    }

    required init?(coder: NSCoder) { nil }

    private func setup(_ b: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
        b.bezelStyle = .inline
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = tip
        b.target = self
        b.action = action
        b.refusesFirstResponder = true
        b.isHidden = true
        b.setAccessibilityLabel(tip)
    }

    func configure(_ c: ClipItem, hasLinks: Bool) {
        self.hasLinks = hasLinks
        title.stringValue = Self.titleText(c)
        meta.stringValue = Self.metaText(c)
        meta.isHidden = meta.stringValue.isEmpty
        time.stringValue = ClipText.ago(c.createdAt)
        let (img, isThumb) = Self.iconImage(c)
        icon.image = img
        icon.contentTintColor = isThumb ? nil : .secondaryLabelColor
        icon.layer?.backgroundColor = c.type == .image ? NSColor.quaternaryLabelColor.withAlphaComponent(0.15).cgColor : nil
        setAccessibilityLabel("\(Self.typeName(c.type))，\(title.stringValue)，\(time.stringValue)")
        updateButtons()
        needsLayout = true
    }

    static func titleText(_ c: ClipItem) -> String {
        let t = c.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? typeName(c.type) : t
    }

    static func metaText(_ c: ClipItem) -> String {
        var parts: [String] = []
        if c.type == .file, let f = c.paths.first { parts.append(Paths.shorten((f as NSString).deletingLastPathComponent)) }
        if let a = c.appName, !a.isEmpty { parts.append(a) }
        return parts.joined(separator: " · ")
    }

    static func typeName(_ t: ClipType) -> String {
        switch t {
        case .text: return "文字"
        case .url: return "链接"
        case .image: return "图片"
        case .file: return "文件"
        }
    }

    /// (图, 是不是缩略图 / 文件图标)
    static func iconImage(_ c: ClipItem) -> (NSImage?, Bool) {
        switch c.type {
        case .image:
            if let p = c.thumbPath, let img = NSImage(contentsOfFile: p) { return (img, true) }
            return (NSImage(systemSymbolName: "photo", accessibilityDescription: "图片"), false)
        case .file:
            if let f = c.paths.first, FileManager.default.fileExists(atPath: f) { return (NSWorkspace.shared.icon(forFile: f), true) }
            return (NSImage(systemSymbolName: "doc", accessibilityDescription: "文件"), false)
        case .url:
            return (NSImage(systemSymbolName: "link", accessibilityDescription: "链接"), false)
        case .text:
            return (NSImage(systemSymbolName: "doc.plaintext", accessibilityDescription: "文字"), false)
        }
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            // 选中行（强调色底）上图标和小按钮改成白色，不然看不清
            let tint: NSColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            openButton.contentTintColor = tint
            copyButton.contentTintColor = tint
            if icon.contentTintColor != nil { icon.contentTintColor = tint }
        }
    }

    // 自己排版：自动布局下多行标签的宽度不好定
    override func layout() {
        super.layout()
        let b = bounds
        let pad: CGFloat = 8
        let s = Self.iconSize
        icon.frame = NSRect(x: pad, y: (b.height - s) / 2, width: s, height: s)
        let rx = b.width - pad - Self.rightWidth
        time.frame = NSRect(x: rx, y: b.height - 8 - 14, width: Self.rightWidth, height: 14)
        let bs: CGFloat = 18
        copyButton.frame = NSRect(x: b.width - pad - bs, y: time.frame.minY - 4 - bs, width: bs, height: bs)
        openButton.frame = NSRect(x: copyButton.frame.minX - 4 - bs, y: copyButton.frame.minY, width: bs, height: bs)

        let tx = pad + s + 10
        let tw = max(40, rx - 8 - tx)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: Self.titleFont))
        let fit = title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: tw, height: .greatestFiniteMagnitude)).height ?? line
        let th = min(ceil(fit), line * 3)
        let mh: CGFloat = meta.isHidden ? 0 : 14
        let total = th + (mh > 0 ? 2 + mh : 0)
        let top = (b.height + total) / 2
        title.frame = NSRect(x: tx, y: top - th, width: tw, height: th)
        meta.frame = NSRect(x: tx, y: top - th - 2 - mh, width: tw, height: mh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateButtons() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateButtons() }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovering = false
        updateButtons()
    }

    private func updateButtons() {
        let show = hovering && hasLinks
        openButton.isHidden = !show
        copyButton.isHidden = !show
    }

    @objc private func openClicked() { onOpenLinks?() }
    @objc private func copyClicked() { onCopyLinks?() }
}
