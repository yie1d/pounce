import AppKit
import SwiftUI
import PounceCore

/// 设置窗口（Alfred 式左侧列表）。改动即时写回 config.jsonc，AppDelegate 轮询修改时间自己重载。
@MainActor
final class SettingsFeature: NSObject, NSWindowDelegate {
    let model = SettingsModel()
    private(set) var window: NSWindow?
    private var clickMonitor: Any?

    func show(page: SettingsModel.Page? = nil) {
        model.reload()
        if let page { model.page = page }
        let w = window ?? makeWindow()
        window = w
        // 有窗口时临时显示 Dock 图标，才能正常切到前台、出现在 ⌘Tab 里
        NSApp.setActivationPolicy(.regular)
        installClickMonitor()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 点输入框以外的地方：输入框失去焦点，正在打的字存上（macOS 默认点空白处不会让输入框失焦）
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let w = self?.window, e.window === w, let content = w.contentView else { return e }
                var v = content.hitTest(content.convert(e.locationInWindow, from: nil))
                while let x = v {
                    if x is NSTextView || (x as? NSTextField)?.isEditable == true { return e }   // 点的是输入框，照常
                    v = x.superview
                }
                if w.firstResponder is NSTextView {
                    PendingEdits.flush()
                    w.makeFirstResponder(nil)
                }
                return e
            }
        }
    }

    /// 把别名写进配置（id 如 app:/Applications/xxx.app）
    func setAlias(_ alias: String, for itemID: String) {
        let name = alias.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(" ") else { return }
        if let err = model.update({ $0.aliases[name] = itemID }) {
            Features.shared.notify("别名没存上：\(err)")
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Pounce 设置"
        // 顶上那条和下面的内容同一个底色、不要分隔线：不然它比内容亮一截，左边的竖线也接不上
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.isReleasedWhenClosed = false
        w.contentMinSize = NSSize(width: 680, height: 420)
        let host = NSHostingController(rootView: SettingsRoot(model: model))
        host.sizingOptions = []   // 窗口大小由窗口自己定，内容再长也只在页面里滚动，不撑大窗口
        w.contentViewController = host
        w.setContentSize(NSSize(width: 760, height: 520))
        w.center()
        w.setFrameAutosaveName("PounceSettings")
        w.delegate = self
        return w
    }

    func windowWillClose(_ notification: Notification) {
        PendingEdits.flush()
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        NSApp.setActivationPolicy(.accessory)
    }
}

/// 设置页的数据。每次改动：重新读文件 → 改 → 写回，避免覆盖别处（手改文件、别名）刚写的内容。
@MainActor
final class SettingsModel: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case general, apps, files, entries, web, shell, clipboard, translate, screenshot, menubar, tools, about
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "通用"
            case .apps: return "应用"
            case .files: return "文件"
            case .entries: return "条目"
            case .web: return "网页搜索"
            case .shell: return "终端"
            case .clipboard: return "剪贴板"
            case .translate: return "翻译"
            case .screenshot: return "截图"
            case .menubar: return "菜单栏"
            case .tools: return "小工具"
            case .about: return "关于"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .apps: return "square.grid.2x2"
            case .files: return "doc.text.magnifyingglass"
            case .entries: return "list.bullet.indent"
            case .web: return "globe"
            case .shell: return "terminal"
            case .clipboard: return "doc.on.clipboard"
            case .translate: return "character.bubble"
            case .screenshot: return "camera.viewfinder"
            case .menubar: return "menubar.rectangle"
            case .tools: return "wrench.and.screwdriver"
            case .about: return "info.circle"
            }
        }
        /// 「菜单栏」（藏图标）只在 macOS 27 上有，低于 27 不显示
        @MainActor static var features: [Page] {
            [.apps, .files, .entries, .web, .shell, .clipboard, .translate, .screenshot] + (Features.shared.menubar.isAvailable ? [.menubar] : []) + [.tools]
        }
    }

    @Published var page: Page? = .general
    @Published private(set) var config = Config()
    /// 配置文件格式错 / 保存失败时显示在顶上
    @Published var error: String?
    private var observer: NSObjectProtocol?

    init() {
        reload()
        observer = NotificationCenter.default.addObserver(forName: .pounceConfigChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func reload() {
        let (c, e) = Config.load()
        config = c
        error = e.map { "\($0)。修好之前设置页的改动不会保存。" }
    }

    /// 改配置并写回；失败返回错误说明（同时显示在页面顶上）
    @discardableResult
    func update(_ change: (inout Config) -> Void) -> String? {
        let (fresh, loadErr) = Config.load()
        if let loadErr {
            error = "\(loadErr)。修好之前设置页的改动不会保存。"
            return loadErr
        }
        var c = fresh
        change(&c)
        do {
            try ConfigWriter.save(c)
            config = c
            error = nil
            return nil
        } catch {
            let msg = "保存失败：\(error)"
            self.error = msg
            return msg
        }
    }

    func binding<T>(_ kp: WritableKeyPath<Config, T>) -> Binding<T> {
        Binding(get: { self.config[keyPath: kp] }, set: { v in self.update { $0[keyPath: kp] = v } })
    }

    func enabled(_ feature: String) -> Binding<Bool> {
        Binding(get: { self.config.isEnabled(feature) }, set: { v in self.update { $0.enabled[feature] = v } })
    }
}
