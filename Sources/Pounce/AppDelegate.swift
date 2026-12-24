import AppKit
import PounceCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var engine: Engine!
    var panel: PanelController!
    var statusItem: NSStatusItem!
    var configWatcher: DispatchSourceFileSystemObject?
    var configMTime: Date?
    private var panelItem, clipboardItem, screenshotItem, updateItem: NSMenuItem?

    func applicationDidFinishLaunching(_ n: Notification) {
        EditKeys.installMainMenu()
        Paths.ensure(Paths.dataDir)
        Paths.ensure(Paths.configDir)
        let (config, err) = Config.load()
        engine = Engine(config: config)
        for p in CoreProviders.make() { engine.register(p) }
        panel = PanelController(engine: engine)
        let f = Features.shared
        f.engine = engine
        f.panel = panel
        f.files.start(engine: engine)
        f.clipboard.start(engine: engine)
        f.translate.start(engine: engine)
        buildStatusItem()
        registerHotkeys()
        startConfigPolling()
        f.update.onPendingChange = { [weak self] in
            self?.updateItem?.title = f.update.pending.map { "有新版本 \($0.version)…" } ?? "检查更新…"
        }
        f.update.start()
        f.dockLock.apply(enabled: engine.config.isEnabled("docklock"), autoSnap: engine.config.dockLockAutoSnap)
        f.menubar.apply(engine.config)
        if let err { f.notify(err) }
    }

    func applicationWillTerminate(_ n: Notification) {
        engine?.learner.save()
        Features.shared.menubar.shutdown()
    }

    func registerHotkeys() {
        let hk = HotKeyCenter.shared
        hk.unregisterAll()
        let c = engine.config
        var failed: [String] = []
        if !hk.register(c.hotkey, { [weak self] in self?.panel.toggle(mode: nil) }) { failed.append(c.hotkey) }
        if c.isEnabled("clipboard") {
            if !hk.register(c.clipboardHotkey, { Features.shared.clipboard.toggleWindow() }) { failed.append(c.clipboardHotkey) }
        }
        if c.isEnabled("translate") {
            if !hk.register(c.translateSelectionHotkey, { Features.shared.translate.translateSelection() }) { failed.append(c.translateSelectionHotkey) }
            if !hk.register(c.translateWindowHotkey, { Features.shared.translate.showWindow() }) { failed.append(c.translateWindowHotkey) }
        }
        if c.isEnabled("screenshot") {
            if !hk.register(c.screenshotHotkey, { Features.shared.screenshot.start() }) { failed.append(c.screenshotHotkey) }
        }
        showHotkeysInMenu()
        if !failed.isEmpty {
            Features.shared.notify("这些热键被别的程序占了：\(failed.joined(separator: "、"))。在设置里换一个，或者先关掉占用它的程序（比如 Alfred、CVAssistant）。")
        }
    }

    /// 菜单里显示热键（只是显示，真正起作用的是全局热键）；没开的功能不显示
    private func showHotkeysInMenu() {
        let c = engine.config
        func set(_ it: NSMenuItem?, _ combo: String?) {
            guard let it else { return }
            it.keyEquivalent = ""
            it.keyEquivalentModifierMask = []
            guard let combo, let parts = Optional(combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }),
                  let key = parts.last else { return }
            var mask: NSEvent.ModifierFlags = []
            for m in parts.dropLast() {
                switch m {
                case "cmd", "command", "⌘": mask.insert(.command)
                case "shift", "⇧": mask.insert(.shift)
                case "alt", "opt", "option", "⌥": mask.insert(.option)
                case "ctrl", "control", "⌃": mask.insert(.control)
                default: return
                }
            }
            let special: [String: String] = ["space": " ", "return": "\r", "enter": "\r", "tab": "\t", "escape": "\u{1b}", "esc": "\u{1b}"]
            it.keyEquivalent = special[key] ?? (key.count == 1 ? key : "")
            it.keyEquivalentModifierMask = mask
        }
        set(panelItem, c.hotkey)
        set(clipboardItem, c.isEnabled("clipboard") ? c.clipboardHotkey : nil)
        set(screenshotItem, c.isEnabled("screenshot") ? c.screenshotHotkey : nil)
    }

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            // 猫爪剪影，模板图：系统按深浅色自动染成黑或白
            let icon = Bundle.main.image(forResource: "MenuBarIcon") ?? NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "Pounce")
            icon?.isTemplate = true
            icon?.size = NSSize(width: 18, height: 18)
            b.image = icon
            b.image?.isTemplate = true
        }
        let m = NSMenu()
        panelItem = m.addItem(withTitle: "打开 Pounce", action: #selector(openPanel), keyEquivalent: "")
        clipboardItem = m.addItem(withTitle: "打开剪贴板", action: #selector(openClipboard), keyEquivalent: "")
        screenshotItem = m.addItem(withTitle: "截图", action: #selector(takeScreenshot), keyEquivalent: "")
        for it in [panelItem, clipboardItem, screenshotItem] { it?.target = self }
        if Features.shared.menubar.isAvailable {
            m.addItem(withTitle: "藏起来的菜单栏图标", action: #selector(hiddenIcons), keyEquivalent: "").target = self
        }
        m.addItem(.separator())
        m.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        m.addItem(withTitle: "重建文件索引", action: #selector(reindex), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "关于 Pounce", action: #selector(about), keyEquivalent: "").target = self
        updateItem = m.addItem(withTitle: "检查更新…", action: #selector(checkUpdate), keyEquivalent: "")
        updateItem?.target = self
        m.addItem(.separator())
        m.addItem(withTitle: "退出 Pounce", action: #selector(quit), keyEquivalent: "q").target = self
        statusItem.menu = m
    }

    @objc func openPanel() { panel.show(mode: nil) }
    @objc func openClipboard() { Features.shared.clipboard.showWindow() }
    @objc func takeScreenshot() {
        // 等菜单收起再冻屏，免得把菜单截进去
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { Features.shared.screenshot.start() }
    }
    @objc func hiddenIcons() {
        let f = Features.shared.menubar
        engine.config.isEnabled("menubar") ? DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { f.toggleDrawer() } : f.openSettings()
    }
    @objc func openSettings() { Features.shared.settings.show() }
    @objc func reindex() { Features.shared.files.reindex() }
    @objc func about() { Features.shared.update.showAbout() }
    @objc func checkUpdate() { Features.shared.update.check(manual: true) }
    @objc func quit() { NSApp.terminate(nil) }

    /// 配置文件改了就重新读（每 2 秒看一次修改时间，简单可靠）
    func startConfigPolling() {
        configMTime = mtime(Paths.configFile)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkConfig() }
        }
    }

    func checkConfig() {
        let m = mtime(Paths.configFile)
        guard m != configMTime else { return }
        configMTime = m
        reloadConfig()
    }

    func reloadConfig() {
        let (c, err) = Config.load()
        if let err { Features.shared.notify(err); return }
        engine.reload(config: c)
        registerHotkeys()
        Features.shared.dockLock.apply(enabled: c.isEnabled("docklock"), autoSnap: c.dockLockAutoSnap)
        Features.shared.menubar.apply(c)
        NotificationCenter.default.post(name: .pounceConfigChanged, object: nil)
    }

    func mtime(_ p: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
}

extension Notification.Name {
    static let pounceConfigChanged = Notification.Name("pounce.configChanged")
}
