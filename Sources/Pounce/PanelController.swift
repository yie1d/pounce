import AppKit
import PounceCore

/// 主面板：输入框 + 结果表 + 底栏。按键在 PanelKeys.swift，搜索调度在 PanelSearch.swift。
@MainActor
final class PanelController: NSObject {
    let engine: Engine
    let panel = SearchPanel()
    let field = SearchField()
    let table = ResultTable()
    let scroll = NSScrollView()
    let footer = DragLabel(labelWithString: "")   // 底栏也能拖着面板走
    let resetButton = NSButton()                  // 右下角：回到默认位置（拖过才出现）
    let modeTag = ModeChip()
    let separator = NSBox()
    lazy var runner = ActionRunner(panel: self)

    // 状态
    var items: [Item] = []
    var forcedMode: Mode?                 // 剪贴板模式
    var actionTarget: Item?               // ⌘O 操作列表打开时的目标
    var subActions: [ActionSpec]?         // 「打开方式…」的 app 列表；nil 是第一层
    var actionList: [ActionSpec] = []
    var savedText = ""                    // 打开操作列表前的输入
    var history: [String] = []            // 执行过的查询，↑ 取上一次
    var historyIndex: Int?
    var lastQuery: Query?
    var lastHide = Date.distantPast
    var generation = 0
    var cancel = CancelToken()
    var pendingEnter: ActionKind?          // 结果还没回来时按的键
    var messageTimer: Timer?
    var keyMonitor: Any?
    var effectConstraints: [NSLayoutConstraint] = []
    var scopeNote: String?                // 「在 3 个 myapp 里搜」
    var heldForClipboard = false          // ⌘⇧V 开着剪贴板窗口时，主面板失焦也不收起
    var savedFieldRange: NSRange?         // 打开剪贴板前输入框的光标，填回来用
    var scopePins: [String] = []
    /// 跳转前的样子（→ 进文件夹、⌘↑、Tab 出标签……），⌘Z 一步步退回去；面板关掉就清空
    struct NavState { let text: String; let pins: [String]; let selectedID: String? }
    var navStack: [NavState] = []
    var pendingSelectID: String?          // 退回后，结果回来时选回这一项          // fd 里 Tab 进的文件夹（完整路径，一层一层往下）；只搜最后一个

    let rowHeight: CGFloat = 50
    let actionRowHeight: CGFloat = 36
    let inputHeight: CGFloat = 56
    let footerHeight: CGFloat = 28
    let searchQueue = DispatchQueue(label: "pounce.search", qos: .userInitiated)

    init(engine: Engine) {
        self.engine = engine
        super.init()
        buildUI()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panelMoved() }
        }
        panel.onResignKey = { [weak self] in
            // Quick Look、确认框期间不隐藏
            guard let self, !self.runner.suppressHide, !self.heldForClipboard else { return }
            self.hide()
        }
    }

    var config: Config { engine.config }
    var isVisible: Bool { panel.isVisible }

    func buildUI() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 22, weight: .light)
        field.placeholderString = "搜 app · fd 文件 · j 条目 · s/bd 网页 · > 命令"
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingHead

        modeTag.isHidden = true

        separator.boxType = .separator

        let col = NSTableColumn(identifier: .init("main"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.delegate = self
        table.dataSource = self
        table.refusesFirstResponder = true
        table.style = .plain
        table.onContextClick = { [weak self] row in self?.openActions(row: row) }
        table.onDoubleClick = { [weak self] row in self?.select(row); self?.perform(.primary) }
        table.target = self
        table.action = #selector(tableClicked)
        installDrag()

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        footer.font = .systemFont(ofSize: 11.5)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail

        resetButton.image = NSImage(systemSymbolName: "dot.viewfinder", accessibilityDescription: "回到默认位置")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        resetButton.isBordered = false
        resetButton.bezelStyle = .regularSquare
        resetButton.imagePosition = .imageOnly
        resetButton.contentTintColor = .tertiaryLabelColor
        resetButton.toolTip = "回到默认位置"
        resetButton.refusesFirstResponder = true
        resetButton.target = self
        resetButton.action = #selector(resetPosition)
        resetButton.isHidden = true

        for v in [field, modeTag, separator, scroll, footer, resetButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(v)
        }
        let tagWidth = modeTag.widthAnchor.constraint(equalToConstant: 0)
        tagWidth.identifier = "tagWidth"
        let fieldGap = field.leadingAnchor.constraint(equalTo: modeTag.trailingAnchor, constant: 6)
        fieldGap.identifier = "fieldGap"
        effectConstraints = [tagWidth, fieldGap]
        NSLayoutConstraint.activate([
            modeTag.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            modeTag.centerYAnchor.constraint(equalTo: effect.topAnchor, constant: inputHeight / 2),
            modeTag.heightAnchor.constraint(equalToConstant: 26),
            tagWidth,
            fieldGap,
            field.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            field.centerYAnchor.constraint(equalTo: effect.topAnchor, constant: inputHeight / 2),
            separator.topAnchor.constraint(equalTo: effect.topAnchor, constant: inputHeight),
            separator.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -2),
            footer.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(equalTo: resetButton.leadingAnchor, constant: -8),
            resetButton.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            resetButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            resetButton.widthAnchor.constraint(equalToConstant: 18),
            resetButton.heightAnchor.constraint(equalToConstant: 18),
            footer.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -7),
        ])
    }

    // MARK: 显示 / 隐藏

    func toggle(mode: Mode? = nil) {
        if isVisible && forcedMode == mode { hide(); return }
        show(mode: mode)
    }

    func show(mode: Mode? = nil, text: String? = nil) {
        let modeChanged = forcedMode != mode
        forcedMode = mode
        exitActions(restore: false)
        // 90 秒内再呼出停在原查询
        if let text { field.stringValue = text; scopePins = [] }
        else if modeChanged || Date().timeIntervalSince(lastHide) > 90 { field.stringValue = ""; scopePins = [] }
        updateModeTag()
        position()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: 0, length: (field.stringValue as NSString).length) }
        installKeyMonitor()
        if mode == .clipboard { Features.shared.clipboard.captureNow() }   // 刚复制的可能还没记上，先读一次
        runSearch()
    }

    func hide() {
        guard isVisible else { return }
        heldForClipboard = false
        lastHide = Date()
        navStack = []
        panel.orderOut(nil)
        removeKeyMonitor()
        exitActions(restore: true)
        runner.panelDidHide()
    }

    func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let w = CGFloat(config.panelWidth)
        let maxH = inputHeight + 4 + CGFloat(config.visibleRows) * rowHeight + footerHeight + 4
        var x = vf.midX - w / 2
        var top = vf.maxY - vf.height * 0.22
        // 拖过的话用记住的位置（相对这块屏幕的左上角），并保证整个面板还在屏幕里
        if let saved = Self.savedOffset(for: screen) {
            x = min(max(vf.minX + saved.x, vf.minX), vf.maxX - w)
            top = min(max(vf.maxY - saved.y, vf.minY + inputHeight), vf.maxY)
        }
        programmaticMove = true
        panel.setFrame(NSRect(x: x, y: top - maxH, width: w, height: maxH), display: false)
        resize()
        programmaticMove = false
    }

    // MARK: 记住拖到的位置（每块屏幕一个）

    var programmaticMove = false

    static func screenKey(_ s: NSScreen) -> String {
        let n = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? "0"
        return "panelOffset." + n
    }

    /// x：面板左边离屏幕左边多远；y：面板顶边离屏幕顶边多远
    static func savedOffset(for s: NSScreen) -> CGPoint? {
        guard let a = UserDefaults.standard.array(forKey: screenKey(s)) as? [Double], a.count == 2 else { return nil }
        return CGPoint(x: a[0], y: a[1])
    }

    /// 用户拖完：记下相对所在屏幕的位置
    func panelMoved() {
        guard !programmaticMove, isVisible, let screen = panel.screen else { return }
        let vf = screen.visibleFrame
        let f = panel.frame
        UserDefaults.standard.set([Double(f.minX - vf.minX), Double(vf.maxY - f.maxY)], forKey: Self.screenKey(screen))
        updateResetButton()
    }

    /// 只有拖过（这块屏幕记了位置）、并且底栏露着时才显示
    func updateResetButton() {
        let moved = panel.screen.map { Self.savedOffset(for: $0) != nil } ?? false
        resetButton.isHidden = !moved || panel.frame.height <= inputHeight + 1
    }

    /// 点右下角的小图标：这块屏幕忘掉拖过的位置，马上回到默认位置
    @objc func resetPosition() {
        guard let screen = panel.screen else { return }
        UserDefaults.standard.removeObject(forKey: Self.screenKey(screen))
        let vf = screen.visibleFrame
        var f = panel.frame
        f.origin.x = vf.midX - f.width / 2
        f.origin.y = (vf.maxY - vf.height * 0.22) - f.height
        programmaticMove = true
        panel.setFrame(f, display: true)   // 不用动画：动画里的移动会被当成用户拖动记下来
        programmaticMove = false
        updateResetButton()
        panel.makeFirstResponder(field)
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0) }
    }

    /// 设置里「回到默认位置」
    static func resetSavedPositions() {
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("panelOffset.") {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    /// 高度跟着结果数变，顶边不动
    func resize() {
        let count = actionTarget != nil ? actionList.count : items.count
        let rows = min(count, config.visibleRows)
        let rh = actionTarget != nil ? actionRowHeight : rowHeight
        let h = count == 0 && footer.stringValue.isEmpty ? inputHeight
            : inputHeight + 4 + CGFloat(rows) * rh + footerHeight + 4
        var f = panel.frame
        let top = f.maxY
        f.size.height = h
        f.origin.y = top - h
        let was = programmaticMove
        programmaticMove = true
        panel.setFrame(f, display: true)
        programmaticMove = was
        separator.isHidden = h <= inputHeight
        scroll.isHidden = rows == 0
        updateResetButton()
    }

    func updateModeTag() {
        var parts: [String] = []
        var icon: NSImage?
        var hint: String?
        if let t = actionTarget {
            parts.append(t.title)
            icon = IconCache.shared.image(t.icon)
            if subActions != nil { parts.append("打开方式") }
        } else if let last = scopePins.last {
            parts = scopePins.map { ($0 as NSString).lastPathComponent }
            icon = IconCache.shared.image(.file(last))
            hint = ((scopePins[0] as NSString).deletingLastPathComponent as NSString).lastPathComponent
        } else if forcedMode == .clipboard { parts.append("剪贴板") }
        modeTag.isHidden = parts.isEmpty
        modeTag.set(icon: icon, parts: parts, hint: hint)
        if let c = effectConstraints.first(where: { $0.identifier == "tagWidth" }) {
            c.constant = parts.isEmpty ? 0 : modeTag.fittingWidth
        }
        if let c = effectConstraints.first(where: { $0.identifier == "fieldGap" }) {
            c.constant = parts.isEmpty ? 6 : 10
        }
        if subActions != nil { field.placeholderString = "选用哪个 app 打开" }
        else if actionTarget != nil { field.placeholderString = "搜操作" }
        else if !scopePins.isEmpty { field.placeholderString = "在这里搜 · 名字  子文件夹/  .py  :dir  > 命令" }
        else if forcedMode == .clipboard { field.placeholderString = "搜剪贴板 · .image .url .file .text 只看一类" }
        else { field.placeholderString = "搜 app · \(config.filesPrefix) 文件 · \(config.entriesPrefix) 条目 · s/bd 网页 · > 命令" }
    }

    // MARK: 选中

    var selectedRow: Int { table.selectedRow }
    var selectedItem: Item? {
        guard actionTarget == nil, selectedRow >= 0, selectedRow < items.count else { return nil }
        return items[selectedRow]
    }

    func select(_ row: Int) {
        let count = actionTarget != nil ? actionList.count : items.count
        guard count > 0 else { return }
        let r = max(0, min(row, count - 1))
        table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        table.scrollRowToVisible(r)
        updateFooter()
    }

    @objc func tableClicked() { updateFooter() }

    func updateFooter() {
        if messageTimer != nil { return }
        if actionTarget != nil {
            footer.stringValue = subActions != nil ? "↩ 打开     ⌫ 上一层     esc 返回" : "↩ 执行     esc 返回"
            return
        }
        guard let it = selectedItem else { footer.stringValue = ""; return }
        let keys = Actions.footer(for: it).map { "\($0.title) \($0.shortcut)" }.joined(separator: "     ")
        footer.stringValue = scopeNote.map { $0 + "     ·     " + keys } ?? keys
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<min(items.count, 9)), columnIndexes: IndexSet(integer: 0))
    }

    /// 底栏显示一句话，3 秒后恢复
    func flash(_ text: String) {
        messageTimer?.invalidate()
        footer.stringValue = text
        resize()
        messageTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.messageTimer = nil
                self?.updateFooter()
            }
        }
    }

    // MARK: 操作列表（⌘O、右键、两指点）

    func openActions(row: Int? = nil) {
        if let row, actionTarget == nil { select(row) }
        guard actionTarget == nil, let it = selectedItem else { return }
        actionTarget = it
        subActions = nil
        savedText = field.stringValue
        actionList = runner.actions(for: it)
        field.stringValue = ""
        updateModeTag()
        table.reloadData()
        select(0)
        resize()
    }

    /// 操作列表里点了「打开方式…」：换成 app 列表，打字照样能筛
    func showSubActions(_ specs: [ActionSpec]) {
        guard actionTarget != nil else { return }
        subActions = specs
        actionList = specs
        field.stringValue = ""
        updateModeTag()
        table.reloadData()
        select(0)
        resize()
    }

    func filterActions() {
        guard let it = actionTarget else { return }
        let all = subActions ?? runner.actions(for: it)
        let t = field.stringValue.trimmingCharacters(in: .whitespaces)
        actionList = t.isEmpty ? all : all.filter { Matcher.match(t, $0.title) != nil }
        table.reloadData()
        select(0)
        resize()
    }

    func exitActions(restore: Bool) {
        guard let target = actionTarget else { return }
        actionTarget = nil
        subActions = nil
        actionList = []
        if restore { field.stringValue = savedText }
        updateModeTag()
        table.reloadData()
        select(items.firstIndex { $0.id == target.id } ?? 0)   // 选回打开操作列表前的那一项
        resize()
    }

    func perform(_ kind: ActionKind) {
        if actionTarget != nil {
            guard selectedRow >= 0, selectedRow < actionList.count, let target = actionTarget else { return }
            let spec = actionList[selectedRow]
            runner.run(spec, on: target, query: lastQuery)
            return
        }
        // 结果还没回来：最多等 300 ms
        if let q = lastQuery, q.raw != currentRaw {
            pendingEnter = kind
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, let k = self.pendingEnter else { return }
                self.pendingEnter = nil
                self.performNow(k)
            }
            return
        }
        performNow(kind)
    }

    func performNow(_ kind: ActionKind) {
        guard let it = selectedItem else { return }
        guard let title = Actions.title(kind, for: it) else { return }
        let q = lastQuery ?? parseCurrent()
        if kind == .primary || kind == .reveal || kind == .iterm || kind == .copy {
            let raw = field.stringValue
            if !raw.isEmpty { history.removeAll { $0 == raw }; history.append(raw); if history.count > 50 { history.removeFirst() } }
        }
        runner.run(ActionSpec(kind, title, Actions.shortcuts[kind] ?? ""), on: it, query: q)
    }

    var currentRaw: String { (scopePins.last.map { config.filesPrefix + " " + $0 + "/ " } ?? "") + field.stringValue }

    /// 输入框 + 文件夹标签 -> 查询。有标签时就是 fd，范围最前面是标签那个文件夹
    func parseCurrent() -> Query {
        guard let pin = scopePins.last else { return engine.parse(field.stringValue, forced: forcedMode) }
        // 标签里打 >：在这个文件夹里跑
        let t = field.stringValue.drop(while: { $0 == " " })
        if config.isEnabled("shell"), !config.shellPrefix.isEmpty, t.hasPrefix(config.shellPrefix) {
            var q = QueryParser.shellQuery(raw: currentRaw, text: String(t.dropFirst(config.shellPrefix.count)), dir: pin)
            q.raw = currentRaw
            return q
        }
        var q = engine.parse(config.filesPrefix + " " + field.stringValue)
        q.scopes.insert(pin + "/", at: 0)
        q.directScopes.insert(false, at: 0)   // 标签：往里所有层都找
        q.raw = currentRaw
        return q
    }

    // MARK: 剪贴板窗口填进输入框

    var canReceiveClipboard: Bool { isVisible }

    /// ⌘⇧V 打开剪贴板窗口前：记住光标，主面板留着
    func holdForClipboard() {
        savedFieldRange = (field.currentEditor() as? NSTextView)?.selectedRange()
        heldForClipboard = true
    }

    /// 剪贴板窗口关了。refocus：Esc、↩ 关的，焦点回来；点到别处关的，主面板也一起收起
    func releaseFromClipboard(refocus: Bool) {
        guard heldForClipboard else { return }
        heldForClipboard = false
        guard isVisible else { return }
        if NSApp.keyWindow === panel && !refocus { return }   // 用户自己点回了主面板，光标按他点的
        if refocus {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(field)
            if let r = savedFieldRange, let ed = field.currentEditor() {
                let len = (field.stringValue as NSString).length
                ed.selectedRange = NSRange(location: min(r.location, len), length: min(r.length, max(0, len - min(r.location, len))))
            }
        } else {
            hide()
        }
    }

    /// 把剪贴板里的字填在光标那里（选中了字就替换）
    func insertFromClipboard(_ text: String) {
        let t = text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        let cur = field.stringValue as NSString
        var r = savedFieldRange ?? NSRange(location: cur.length, length: 0)
        if r.location > cur.length { r = NSRange(location: cur.length, length: 0) }
        if NSMaxRange(r) > cur.length { r.length = cur.length - r.location }
        field.stringValue = cur.replacingCharacters(in: r, with: t)
        savedFieldRange = NSRange(location: r.location + (t as NSString).length, length: 0)
        if let ed = field.currentEditor(), let r2 = savedFieldRange { ed.selectedRange = r2 }
        if actionTarget != nil { filterActions() } else { runSearch() }
    }

    /// 文件夹标签：Tab 进一层
    /// 把正在打的最后一个词（:im、.pd）换成选中的提示，后面加空格接着打
    func applyTypeHint(_ word: String) {
        let s = field.stringValue
        var base = s
        if let r = s.range(of: " ", options: .backwards) { base = String(s[..<r.upperBound]) } else { base = "" }
        field.stringValue = base + word + " "
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0) }
        runSearch()
    }

    /// 跳转前调用：记下现在的样子；之后打的字从这里开始算撤销
    func recordNav() {
        let raw = actionTarget != nil ? savedText : field.stringValue
        let st = NavState(text: raw, pins: scopePins, selectedID: actionTarget?.id ?? selectedItem?.id)
        if let last = navStack.last, last.text == st.text, last.pins == st.pins { return }
        navStack.append(st)
        if navStack.count > 50 { navStack.removeFirst() }
    }

    /// 跳转后：输入框自己的撤销记录清掉，免得 ⌘Z 撤到跳转前打的字
    func clearTypingUndo() { (field.currentEditor() as? NSTextView)?.undoManager?.removeAllActions() }

    /// ⌘Z：退回上一次跳转前；没有可退的返回 false
    func undoNav() -> Bool {
        guard let st = navStack.popLast() else { return false }
        exitActions(restore: false)
        scopePins = st.pins
        field.stringValue = st.text
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (st.text as NSString).length, length: 0) }
        clearTypingUndo()
        pendingSelectID = st.selectedID
        updateModeTag()
        runSearch()
        return true
    }

    func pushPin(_ path: String, record: Bool = true) {
        if record { recordNav() }
        exitActions(restore: false)
        scopePins.append(path)
        field.stringValue = ""
        clearTypingUndo()
        updateModeTag()
        runSearch()
    }

    /// ⌫：退一层；退完回到普通 fd
    func popPin() {
        guard !scopePins.isEmpty else { return }
        scopePins.removeLast()
        field.stringValue = scopePins.isEmpty ? config.filesPrefix + " " : ""
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0) }
        updateModeTag()
        runSearch()
    }
}

extension PanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { actionTarget != nil ? actionList.count : items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ResultRowView() }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { actionTarget != nil ? actionRowHeight : rowHeight }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: .init("cell"), owner: nil) as? ResultCellView) ?? {
            let c = ResultCellView(frame: .zero); c.identifier = .init("cell"); return c
        }()
        if actionTarget != nil {
            let a = actionList[row]
            let icon: Icon = a.kind == .openWith && subActions != nil ? .file(a.argument ?? "") : .symbol(Self.symbol(for: a.kind))
            let it = Item(id: "action:\(row)", kind: .command, title: a.title, icon: icon)
            cell.configure(it, shortcut: a.shortcut, accent: false, compact: true)
            if a.kind == .openWithMenu { cell.accessoryLabel.stringValue = "›"; cell.accessoryLabel.font = .systemFont(ofSize: 15) }
            cell.titleLabel.textColor = a.destructive ? .systemRed : .labelColor
            return cell
        }
        let it = items[row]
        let sc = row < 9 ? "⌘\(row + 1)" : ""
        cell.configure(it, shortcut: row == selectedRow ? "↩" : sc, accent: row == selectedRow)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateFooter() }

    static func symbol(for k: ActionKind) -> String {
        switch k {
        case .primary: return "return"
        case .reveal: return "folder"
        case .iterm: return "terminal"
        case .copy, .copyName, .copyLinks: return "doc.on.doc"
        case .parent: return "arrow.up"
        case .enter: return "arrow.right"
        case .preview: return "eye"
        case .delete: return "trash"
        case .openWith, .openWithMenu: return "arrow.up.forward.app"
        case .quit: return "xmark.circle"
        case .forceQuit: return "exclamationmark.octagon"
        case .translate: return "character.book.closed"
        case .setAlias: return "tag"
        case .resetRank: return "arrow.counterclockwise"
        case .showValue: return "eye"
        case .saveAsEntry: return "plus.square"
        case .openLinks: return "link"
        case .searchHere: return "magnifyingglass"
        case .excludeFromIndex: return "eye.slash"
        case .pastePlain: return "doc.plaintext"
        case .newWindowShell: return "macwindow.badge.plus"
        }
    }
}

extension PanelController: ClipboardTarget {}
