import AppKit
import Carbon
import PounceCore

/// 剪贴板历史：监听、过滤、存储、粘贴、删除撤销。⌘⇧V 打开独立的剪贴板窗口（ClipboardWindow.swift）。
/// 存储和搜索在 PounceCore/Clipboard，监听在 ClipboardMonitor.swift。
/// 粘贴 / 复制 / 删除这些动作放在这里，窗口和主面板（ActionRunner 里的剪贴板条目）共用。
@MainActor
final class ClipboardFeature {
    private(set) var provider: ClipboardProvider?
    private var monitor: ClipboardMonitor?
    private var lastDeleted: ClipItem?
    private let preview = ClipPreview()
    private var window: ClipboardWindow?
    private var configObserver: NSObjectProtocol?
    /// 暂停状态存在数据目录（跟着 POUNCE_DATA_DIR 走）
    private var pausedFile: String { Paths.dataDir + "/clipboard.paused" }

    var store: ClipboardStore? { provider?.store }

    func start(engine: Engine) {
        guard provider == nil else { return }
        let p = ClipboardProvider()
        engine.register(p)
        provider = p
        if p.store == nil { NSLog("Pounce: 剪贴板库打不开：%@", p.openError ?? "") }
        let m = ClipboardMonitor(provider: p)
        m.isPaused = { [weak self] in self?.isPaused ?? false }
        m.onChange = { [weak self] _ in self?.historyChanged() }
        monitor = m
        applyEnabled(engine.config)
        // 设置里关掉剪贴板就停止监听，窗口也收起
        configObserver = NotificationCenter.default.addObserver(forName: .pounceConfigChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyEnabled(engine.config)
                if !engine.config.isEnabled("clipboard") { self?.window?.hide() }
            }
        }
    }

    private func applyEnabled(_ c: Config) {
        guard let monitor, store != nil else { return }
        if c.isEnabled("clipboard") { monitor.start() } else { monitor.stop() }
    }

    func stop() { monitor?.stop() }

    /// 打开剪贴板前调用：刚复制的可能还没轮到（0.8 s），先主动读一次
    func captureNow() { monitor?.poll() }

    // MARK: 窗口

    /// ⌘⇧V：开着就关，关着就开
    func toggleWindow() {
        if window?.isVisible == true { window?.hide() } else { showWindow() }
    }

    /// 打开剪贴板窗口时开着的 Pounce 输入窗口：↩ 填进它，不粘贴到前台 app
    private weak var target: ClipboardTarget?

    /// 挑填到哪：正在用的（键盘焦点在它上面）优先，其次开着的主面板，再次开着的翻译小窗
    private func pickTarget() -> ClipboardTarget? {
        let candidates: [ClipboardTarget] = [Features.shared.panel, Features.shared.translate.windowIfOpen].compactMap { $0 }
        let open = candidates.filter(\.canReceiveClipboard)
        if let key = NSApp.keyWindow, let t = open.first(where: { ($0 as? PanelController)?.panel === key || ($0 as? TranslatorWindow)?.panel === key }) { return t }
        return open.first
    }

    func releaseTarget(refocus: Bool) {
        let t = target
        target = nil
        t?.releaseFromClipboard(refocus: refocus)
    }

    func showWindow() {
        let w = window ?? ClipboardWindow(feature: self)
        window = w
        target = pickTarget()
        target?.holdForClipboard()
        captureNow()
        w.show()
    }

    /// 记了新的一条、删了、清空：开着的窗口和主面板剪贴板模式都刷新
    private func historyChanged() {
        if let w = window, w.isVisible { w.reload(keepSelection: true) }
        if let panel = Features.shared.panel, panel.isVisible, panel.forcedMode == .clipboard, panel.actionTarget == nil { panel.runSearch() }
    }

    func showPreview(_ c: ClipItem, host: ClipPreviewHost) { preview.show(c, host: host) }
    func closePreview() { preview.close() }
    var isPreviewVisible: Bool { preview.isVisible }

    // MARK: 共用动作（返回 nil 表示成功，否则是给用户看的原因）

    /// 写回原类型再 ⌘V 到前台 app。粘贴的这条不记成新的一条，只挪到最上面。
    /// hide：在发 ⌘V 前收起 Pounce 的窗口（不抢焦点的面板，收起后前台还是原来的 app）。
    func paste(_ c: ClipItem, hide: () -> Void) -> String? {
        guard let store else { return "剪贴板库没打开" }
        if let t = target {
            let text: String
            switch c.type {
            case .text, .url: text = c.fullText
            case .file: text = c.paths.map { Paths.shorten($0) }.joined(separator: " ")
            case .image: return "图片填不进输入框"
            }
            store.promote(id: c.id)
            hide()                       // 关窗口时焦点回到那个窗口
            t.insertFromClipboard(text)
            return nil
        }
        switch c.type {
        case .text, .url:
            hide()
            let ok = Paster.paste(c.fullText, secret: false, restore: false)
            monitor?.skipCurrent()
            store.promote(id: c.id)
            if !ok { askAccessibility() }
        case .image, .file:
            guard write(c) else { return missingText(c) }
            monitor?.skipCurrent()
            store.promote(id: c.id)
            hide()
            guard Paster.isTrusted(prompt: false) else { askAccessibility(); return nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { Paster.postCommand(CGKeyCode(kVK_ANSI_V)) }
        }
        return nil
    }

    /// 只复制，不粘贴
    func copy(_ c: ClipItem) -> String? {
        guard write(c) else { return missingText(c) }
        monitor?.skipCurrent()
        store?.promote(id: c.id)
        return nil
    }

    func links(_ c: ClipItem) -> [String] {
        c.type == .text || c.type == .url ? ClipText.links(in: c.fullText) : []
    }

    /// 打开这条里的链接。返回 nil 表示打开了
    func openLinks(_ c: ClipItem) -> String? {
        let ls = links(c)
        guard !ls.isEmpty else { return "这条里没有链接" }
        for l in ls { if let u = URL(string: l) { NSWorkspace.shared.open(u) } }
        return nil
    }

    /// 复制这条里的链接，返回提示
    func copyLinks(_ c: ClipItem) -> String {
        let ls = links(c)
        guard !ls.isEmpty else { return "这条里没有链接" }
        Paster.copy(ls.joined(separator: "\n"), secret: false)
        monitor?.skipCurrent()
        return ls.count == 1 ? "已复制链接" : "已复制 \(ls.count) 个链接"
    }

    /// 删一条，留着等 ⌘Z。只能撤销最近一次删除：再删时把上一次留着的图片真正删掉。
    func delete(_ c: ClipItem) -> String? {
        guard let store else { return "剪贴板库没打开" }
        do {
            if let last = lastDeleted { store.purgeResources(last) }
            lastDeleted = try store.delete(id: c.id, keepResources: true)
            return nil
        } catch {
            return "删除失败"
        }
    }

    var canUndoDelete: Bool { lastDeleted != nil }

    /// 撤销删除。成功返回放回去的那条
    func undoDelete() -> Result<ClipItem, UndoError> {
        guard let store, let it = lastDeleted else { return .failure(.nothing) }
        do {
            try store.restore(it)
            lastDeleted = nil
            return .success(it)
        } catch {
            return .failure(.failed)
        }
    }

    enum UndoError: Error {
        case nothing, failed
        var text: String { self == .nothing ? "没有可撤销的删除" : "恢复失败" }
    }

    /// 把这条按原类型写进剪贴板。原文件 / 图片不在了返回 false。
    @discardableResult
    func write(_ c: ClipItem) -> Bool {
        let pb = NSPasteboard.general
        switch c.type {
        case .text, .url:
            Paster.copy(c.fullText, secret: false)
            return true
        case .file:
            let urls = c.paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return false }
            pb.clearContents()
            return pb.writeObjects(urls)
        case .image:
            guard let p = c.imagePath, let png = FileManager.default.contents(atPath: p) else { return false }
            pb.clearContents()
            pb.declareTypes([.png, .tiff], owner: nil)
            let ok = pb.setData(png, forType: .png)
            if let tiff = NSImage(data: png)?.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
            return ok
        }
    }

    private func askAccessibility() {
        _ = Paster.isTrusted(prompt: true)
        Features.shared.notify("已复制。直接粘贴需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能 → 打开 Pounce")
    }

    private func missingText(_ c: ClipItem) -> String { c.type == .image ? "图片文件已经不在了" : "文件已经不在了" }

    private func plainText(_ c: ClipItem) -> String? {
        switch c.type {
        case .text, .url: return c.fullText
        case .file: return c.paths.joined(separator: "\n")
        case .image: return nil
        }
    }

    // MARK: 主面板里的剪贴板条目（⌘O 操作列表等）

    /// 处理剪贴板条目的动作；处理了返回 true
    func run(_ spec: ActionSpec, on item: Item, panel: PanelController) -> Bool {
        guard case .clipboard(let id) = item.payload else { return false }
        guard let store, let c = store.item(id: id) else { panel.flash("这条已经没有了"); panel.runSearch(); return true }
        switch spec.kind {
        case .primary:
            if let err = paste(c, hide: { panel.hide() }) { panel.flash(err) }
        case .copy:
            if let err = copy(c) { panel.flash(err) } else { panel.hide() }
        case .reveal:
            let urls = c.paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
            guard !urls.isEmpty else { panel.flash("文件已经不在了"); return true }
            panel.hide()
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        case .preview:
            if c.type == .file, let f = c.paths.first, FileManager.default.fileExists(atPath: f) {
                Features.shared.preview.show(path: f, runner: panel.runner)
            } else {
                preview.show(c, host: panel)
            }
        case .delete:
            let row = panel.selectedRow
            if let err = delete(c) { panel.flash(err); return true }
            // 选中挪到相邻一条，刷新后按 id 保持
            if row + 1 < panel.items.count { panel.select(row + 1) } else if row > 0 { panel.select(row - 1) }
            panel.flash("已删除 · ⌘Z 撤销")
            panel.runSearch()
        case .pastePlain:
            guard let t = plainText(c) else { panel.flash("图片没有文字"); return true }
            panel.hide()
            let ok = Paster.paste(t, secret: false, restore: false)
            monitor?.skipCurrent()
            if t == c.fullText { store.promote(id: c.id) }
            if !ok { askAccessibility() }
        case .openLinks:
            guard !links(c).isEmpty else { panel.flash("这条里没有链接"); return true }
            panel.hide()
            _ = openLinks(c)
        case .copyLinks:
            panel.flash(copyLinks(c))
        case .translate:
            guard c.type == .text || c.type == .url else { panel.flash("只能翻译文字"); return true }
            panel.hide()
            Features.shared.translate.translate(text: c.fullText)
        case .saveAsEntry: saveAsEntry(c, panel: panel)
        default: return false
        }
        return true
    }

    func undoDelete(panel: PanelController) {
        switch undoDelete() {
        case .success: panel.flash("已恢复"); panel.runSearch()
        case .failure(let e): panel.flash(e.text)
        }
    }

    // MARK: 存为条目

    private func saveAsEntry(_ c: ClipItem, panel: PanelController) {
        guard let value = plainText(c) else { panel.flash("图片不能存为条目"); return }
        let runner = panel.runner
        runner.suppressHide = true
        let a = NSAlert()
        a.messageText = "存为条目"
        a.informativeText = "输入条目路径，用 / 分层，如 account/sy/pwd"
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        tf.placeholderString = "account/sy/pwd"
        a.accessoryView = tf
        a.addButton(withTitle: "存"); a.addButton(withTitle: "取消")
        a.window.initialFirstResponder = tf
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        runner.suppressHide = false
        panel.panel.makeKeyAndOrderFront(nil)
        guard r == .alertFirstButtonReturn else { return }
        let path = tf.stringValue.trimmingCharacters(in: .whitespaces).split(separator: "/").map(String.init)
        guard !path.isEmpty, path.allSatisfy({ !$0.contains(" ") && !$0.hasPrefix("_") }) else {
            panel.flash("路径里不能有空格，也不能用 _ 开头")
            return
        }
        // 存好后跳到条目里看结果
        panel.forcedMode = nil
        panel.updateModeTag()
        runner.addEntry(path: path, value: value)
    }

    // MARK: 暂停 / 清空 / 计数

    /// 返回暂停后的状态（true = 已暂停）
    func togglePause() -> Bool {
        let fm = FileManager.default
        if isPaused {
            try? fm.removeItem(atPath: pausedFile)
        } else {
            Paths.ensure(Paths.dataDir)
            fm.createFile(atPath: pausedFile, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        // 暂停期间的变化不补记
        monitor?.skipCurrent()
        return isPaused
    }

    var isPaused: Bool { FileManager.default.fileExists(atPath: pausedFile) }

    func clearAll() {
        do { try store?.clearAll() } catch { NSLog("Pounce: 清空剪贴板历史失败") }
        lastDeleted = nil
        historyChanged()
    }

    /// 现在存了多少条
    var count: Int { store?.count() ?? 0 }

    /// Pounce 自己往剪贴板写东西前调用，这次变化不记（比如翻译读选中文字时模拟的 ⌘C）。可嵌套。
    func suspend() { monitor?.suspend() }
    func resume() { monitor?.resume() }
}

/// ⌘Y 预览挂在谁上面：剪贴板窗口或主面板。
@MainActor
protocol ClipPreviewHost: AnyObject {
    /// 预览放在这个窗口中间、比它高一层
    var previewAnchor: NSWindow { get }
    /// 预览打开前：宿主失焦时别收起
    func previewWillShow()
    /// 预览关了：焦点回到宿主
    func previewDidClose()
    /// 点到了别的 app：宿主也收起
    func previewLostFocus()
}

extension PanelController: ClipPreviewHost {
    var previewAnchor: NSWindow { panel }
    func previewWillShow() { runner.suppressHide = true }
    func previewDidClose() {
        runner.suppressHide = false
        if isVisible { panel.makeKeyAndOrderFront(nil) }
    }
    func previewLostFocus() { hide() }
}

/// ⌘Y 看全文 / 大图的小浮窗。开着时宿主失焦不隐藏；Esc 或 ⌘Y 关掉回到宿主。
@MainActor
final class ClipPreview: NSObject, NSWindowDelegate {
    private var window: PreviewPanel?
    private weak var host: ClipPreviewHost?

    final class PreviewPanel: NSPanel {
        var onKey: ((NSEvent) -> Bool)?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }
        override func keyDown(with e: NSEvent) { if !(onKey?(e) ?? false) { super.keyDown(with: e) } }
        override func sendEvent(_ e: NSEvent) {
            if e.type == .keyDown, EditKeys.handle(e, in: self) { return }   // 全文里 ⌘A ⌘C
            super.sendEvent(e)
        }
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func show(_ c: ClipItem, host: ClipPreviewHost) {
        close()
        self.host = host
        let anchor = host.previewAnchor
        let screen = anchor.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let maxW = min(900, screen.width * 0.8), maxH = min(700, screen.height * 0.8)
        let content: NSView
        var size: NSSize
        if c.type == .image, let p = c.imagePath, let img = NSImage(contentsOfFile: p) {
            let s = img.size
            let k = min(1, maxW / max(s.width, 1), maxH / max(s.height, 1))
            size = NSSize(width: max(200, s.width * k), height: max(120, s.height * k))
            let iv = NSImageView()
            iv.image = img
            iv.imageScaling = .scaleProportionallyUpOrDown
            content = iv
        } else {
            size = NSSize(width: min(640, maxW), height: min(420, maxH))
            let sv = NSTextView.scrollableTextView()
            if let tv = sv.documentView as? NSTextView {
                tv.isEditable = false
                tv.isSelectable = true
                tv.font = .systemFont(ofSize: 13)
                tv.textContainerInset = NSSize(width: 8, height: 8)
                tv.string = c.type == .image ? "图片文件已经不在了" : c.fullText
            }
            content = sv
        }
        let w = PreviewPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)
        w.title = c.type == .image ? c.preview : "剪贴板 · " + (c.appName ?? c.type.rawValue)
        w.isReleasedWhenClosed = false
        w.level = NSWindow.Level(rawValue: anchor.level.rawValue + 1)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.contentView = content
        w.delegate = self
        w.onKey = { [weak w] e in
            // ⌘Y 再按一次也关
            if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, e.charactersIgnoringModifiers == "y" { w?.close(); return true }
            return false
        }
        // 放在宿主中间
        let f = anchor.frame
        w.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: max(screen.minY, f.midY - size.height / 2)))
        host.previewWillShow()
        window = w
        w.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    func windowWillClose(_ n: Notification) {
        guard (n.object as? NSWindow) === window else { return }
        window = nil
        host?.previewDidClose()
    }

    /// 点到别的 app：预览和宿主一起收起
    func windowDidResignKey(_ n: Notification) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let w = self.window, let host = self.host else { return }
                if NSApp.keyWindow !== host.previewAnchor && NSApp.keyWindow !== w {
                    self.close()
                    host.previewLostFocus()
                }
            }
        }
    }
}
