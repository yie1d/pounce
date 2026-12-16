import AppKit
import PounceCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var engine: Engine!
    var panel: PanelController!
    var statusItem: NSStatusItem!
    var configWatcher: DispatchSourceFileSystemObject?
    var configMTime: Date?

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
        if let err { f.notify(err) }
    }

    func applicationWillTerminate(_ n: Notification) {
        engine?.learner.save()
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
        if !failed.isEmpty {
            Features.shared.notify("这些热键被别的程序占了：\(failed.joined(separator: "、"))。在设置里换一个，或者先关掉占用它的程序（比如 Alfred、CVAssistant）。")
        }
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
        m.addItem(withTitle: "打开 Pounce", action: #selector(openPanel), keyEquivalent: "").target = self
        m.addItem(withTitle: "打开剪贴板", action: #selector(openClipboard), keyEquivalent: "").target = self
        m.addItem(withTitle: "截图", action: #selector(takeScreenshot), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        m.addItem(withTitle: "重建文件索引", action: #selector(reindex), keyEquivalent: "").target = self
        let pause = m.addItem(withTitle: Features.shared.clipboard.isPaused ? "恢复剪贴板记录" : "暂停剪贴板记录", action: #selector(togglePause(_:)), keyEquivalent: "")
        pause.target = self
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
    @objc func openSettings() { Features.shared.settings.show() }
    @objc func reindex() { Features.shared.files.reindex() }
    @objc func togglePause(_ sender: NSMenuItem) {
        let paused = Features.shared.clipboard.togglePause()
        sender.title = paused ? "恢复剪贴板记录" : "暂停剪贴板记录"
    }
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
        NotificationCenter.default.post(name: .pounceConfigChanged, object: nil)
    }

    func mtime(_ p: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
}

extension Notification.Name {
    static let pounceConfigChanged = Notification.Name("pounce.configChanged")
}
