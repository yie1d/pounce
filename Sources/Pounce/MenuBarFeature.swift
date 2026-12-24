import AppKit
import ApplicationServices
import ScreenCaptureKit
import PounceCore

/// 藏菜单栏图标（只在 macOS 27 上有），照 Thaw 的下沉框：
/// 设置里选哪些放进下沉框；这些 app 的图标一直不在菜单栏上。点菜单栏上的「○○○」，下面弹出下沉框，
/// 排着藏起来的图标（每行最多几个，多了换行）。点一个：把它临时放回菜单栏、打开它自己的菜单，用完再藏回去。
///
/// 藏的办法：交给系统一份「哪些能显示」的名单（借用 macOS 考试模式那套，和 Thaw、Stash、MenuBarHider 一样）。
/// 只能按 app 藏；只认装在「应用程序」里的 app。Pounce 退出或崩溃，名单跟着失效，图标全部自己回来。
/// 有名单时系统会挡住通知中心，所以鼠标停在时钟上时先撤掉名单，离开半秒后再交回去。
/// 平时不扫描、不截屏：只在开下沉框、点图标、开设置页时读一次菜单栏。
@MainActor
final class MenuBarFeature: NSObject, ObservableObject {
    /// 能不能用：macOS 27 以上，而且系统里那两个类还在
    let isAvailable: Bool
    /// 放进下沉框的，按下沉框里的顺序
    @Published private(set) var hidden: [MenuBarHiding.Item] = []
    /// 出问题时的原因，设置页显示
    @Published private(set) var problem: String?

    private let bridge = AssessmentBridge()
    private var toggle: NSStatusItem?
    private var config = Config()
    private var launchObserver: NSObjectProtocol?
    private var hoverMonitor: Any?
    private var clockRect: CGRect?
    private var clockLifted = false
    private var reapplyWork: DispatchWorkItem?
    /// 正临时放回菜单栏的那一个
    private var revealing: MenuBarHiding.Item?
    private lazy var drawer = DrawerPanel(owner: self)

    private static let hiddenKey = "menubar.hidden"

    override init() {
        isAvailable = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 && bridge.isAvailable
        super.init()
        hidden = (UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? []).map(MenuBarHiding.Item.init(key:))
    }

    var perRow: Int { config.menubarPerRow }

    /// 启动和配置变了时调：按开关决定装上还是拆掉
    func apply(_ c: Config) {
        config = c
        guard isAvailable, c.isEnabled("menubar") else { stop(); return }
        let fresh = toggle == nil
        start()
        // 刚装上时还没藏：没拍过样子的先拍一张，再藏
        let missing = fresh ? hidden.filter { drawerIcon($0) == nil } : []
        guard !missing.isEmpty else { applyRestriction(); return }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // 等菜单栏排好
            for i in missing { await captureIcon(i) }
            applyRestriction()
        }
    }

    // MARK: 装上 / 拆掉

    private func start() {
        guard toggle == nil else { return }
        let t = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        t.autosaveName = "com.yie1d.pounce.menubar"
        if let b = t.button {
            b.setAccessibilityIdentifier("com.yie1d.pounce.menubar")
            b.setAccessibilityLabel("藏起来的图标")
            b.image = Self.dotsImage(open: false)
            b.toolTip = "藏起来的图标"
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        t.isVisible = true
        toggle = t
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            // 新开的 app 不在名单里会被系统藏掉；补进去
            MainActor.assumeIsolated { self?.applyRestriction() }
        }
    }

    private func stop() {
        bridge.release()
        stopHover()
        drawer.close()
        if let o = launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); launchObserver = nil }
        if let t = toggle { NSStatusBar.system.removeStatusItem(t); toggle = nil }
    }

    /// 退出前撤掉名单（不撤系统也会收回，这里只是早一点）
    func shutdown() { bridge.release() }

    // MARK: 开关和下沉框

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        toggleDrawer()
    }

    /// 开 / 关下沉框（菜单栏开关、Pounce 菜单里都能调）
    func toggleDrawer() {
        // 开关是系统画的，点它时全局监听先收到「点了外面」把框关了，然后才到这里：刚被这样关掉的，就当这次是「关」
        if drawer.isOpen || Date().timeIntervalSince(drawer.closedByClickAt) < 0.5 { drawer.close(); return }
        let anchor = toggle?.button?.window?.frame
        drawer.open(items: hidden, perRow: perRow, below: (anchor?.width ?? 0) > 0 ? anchor : nil)
    }

    private func showMenu() {
        let m = NSMenu()
        let it = m.addItem(withTitle: "菜单栏设置…", action: #selector(openSettings), keyEquivalent: "")
        it.target = self
        toggle?.menu = m
        toggle?.button?.performClick(nil)
        toggle?.menu = nil
    }

    @objc func openSettings() { Features.shared.settings.show(page: .menubar) }

    /// 和 Thaw 一样：下沉框收着是实心三点，打开时是空心三点
    func updateToggle(open: Bool) { toggle?.button?.image = Self.dotsImage(open: open) }

    private static func dotsImage(open: Bool) -> NSImage {
        // 和 Thaw 的三点一样大：20×20 点里三个 5 点的圆，圆心在 2.5 / 10 / 17.5；空心的线宽 1 点
        let img = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { r in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            for cx in [2.5, 10, 17.5] as [CGFloat] {
                if open {
                    let p = NSBezierPath(ovalIn: NSRect(x: cx - 2, y: r.midY - 2, width: 4, height: 4))
                    p.lineWidth = 1
                    p.stroke()
                } else {
                    NSBezierPath(ovalIn: NSRect(x: cx - 2.5, y: r.midY - 2.5, width: 5, height: 5)).fill()
                }
            }
            return true
        }
        img.isTemplate = true
        return img
    }

    // MARK: 名单

    func setHidden(_ list: [MenuBarHiding.Item]) {
        // 新放进下沉框的，藏起来之前先把它在菜单栏上的样子拍下来（下沉框里照这个显示）
        let added = list.filter { !hidden.contains($0) }
        if !added.isEmpty {
            Task {
                for i in added { await captureIcon(i) }
                commitHidden(list)
            }
            return
        }
        commitHidden(list)
    }

    private func commitHidden(_ list: [MenuBarHiding.Item]) {
        var seen = Set<MenuBarHiding.Item>()
        hidden = list.filter { seen.insert($0).inserted && !($0 == .app(Bundle.main.bundleIdentifier ?? "")) }
        UserDefaults.standard.set(hidden.map(\.key), forKey: Self.hiddenKey)
        applyRestriction()
    }

    func isHidden(_ i: MenuBarHiding.Item) -> Bool { hidden.contains(i) }

    /// 按现在的名单交给系统；没东西要藏就撤掉。revealing 那一个临时放行
    private func applyRestriction() {
        guard toggle != nil else { return }
        var set = Set(hidden)
        if let r = revealing { set.remove(r) }
        guard !set.isEmpty else { bridge.release(); stopHover(); problem = nil; return }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let me = Bundle.main.bundleIdentifier ?? "com.yie1d.pounce"
        bridge.restrict(apps: MenuBarHiding.allowedApps(running: running, hidden: set, always: [me]),
                        systemItems: MenuBarHiding.allowedSystemItems(hidden: set)) { [weak self] err in
            self?.problem = err
        }
        startHover()
    }

    // MARK: 点下沉框里的图标

    /// 临时把它放回菜单栏，等系统画出来，按它一下打开菜单；菜单关了（或 1 秒后不是菜单的）再藏回去
    func open(_ item: MenuBarHiding.Item) {
        drawer.close()
        revealing = item
        applyRestriction()
        Task {
            var element: AXUIElement?
            for _ in 0..<20 {   // 最多等 1 秒
                try? await Task.sleep(nanoseconds: 50_000_000)
                if let e = Self.element(for: item) { element = e; break }
            }
            guard let element else { endReveal(item); return }
            await captureIcon(item)   // 放回来了，顺手更新它的样子
            let pid = Self.pid(element)
            let menu = await Task.detached { Self.press(element) }.value
            if let menu {
                // 等菜单关掉（最多 2 分钟）
                for _ in 0..<1200 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if !Self.isOpen(menu) { break }
                }
            } else {
                _ = pid
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            endReveal(item)
        }
    }

    private func endReveal(_ item: MenuBarHiding.Item) {
        guard revealing == item else { return }
        revealing = nil
        applyRestriction()
    }

    /// 在菜单栏上找它的图标（放回来以后才找得到位置）
    private static func element(for item: MenuBarHiding.Item) -> AXUIElement? {
        switch item {
        case .app(let b):
            for a in NSWorkspace.shared.runningApplications where a.bundleIdentifier == b {
                if let e = MenuBarAX.items(pid: a.processIdentifier).first(where: { $0.frame.width > 0 })?.element { return e }
            }
        case .system(let n):
            guard let name = MenuBarHiding.systemControls.first(where: { $0.id == n })?.axName else { return nil }
            for a in NSWorkspace.shared.runningApplications where MenuBarHiding.sharedHosts.contains(a.bundleIdentifier ?? "") {
                if let e = MenuBarAX.items(pid: a.processIdentifier).first(where: { $0.ident == "com.apple.menuextra.\(name)" })?.element { return e }
            }
        }
        return nil
    }

    /// 按一下，等它的菜单出来；不是菜单（比如直接开窗口）就是 nil
    nonisolated private static func press(_ e: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(e, 0.05)   // 按下会一直等到菜单关，超时短一点
        AXUIElementPerformAction(e, kAXPressAction as CFString)
        AXUIElementSetMessagingTimeout(e, 0)
        for _ in 0..<60 {
            if let m = MenuBarAX.children(e).first(where: { MenuBarAX.string($0, kAXRoleAttribute) == kAXMenuRole }), isOpen(m) { return m }
            usleep(10_000)
        }
        return nil
    }

    nonisolated private static func isOpen(_ menu: AXUIElement) -> Bool { MenuBarAX.frame(menu).width > 0 }

    private static func pid(_ e: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(e, &p); return p }

    // MARK: 时钟（有名单时系统挡住了通知中心）

    private func startHover() {
        guard hoverMonitor == nil else { return }
        if clockRect == nil { clockRect = Self.clockFrame() }
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hover() }
        }
    }

    private func stopHover() {
        if let m = hoverMonitor { NSEvent.removeMonitor(m); hoverMonitor = nil }
        reapplyWork?.cancel()
        clockLifted = false
    }

    private func hover() {
        guard let c = clockRect else { return }
        let m = NSEvent.mouseLocation
        let p = CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
        if c.insetBy(dx: -2, dy: -2).contains(p) {
            reapplyWork?.cancel()
            if !clockLifted { clockLifted = true; bridge.release() }
        } else if clockLifted, reapplyWork == nil || reapplyWork!.isCancelled {
            let w = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.clockLifted = false
                    self.reapplyWork = nil
                    self.clockRect = Self.clockFrame() ?? self.clockRect
                    self.applyRestriction()
                }
            }
            reapplyWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
        }
    }

    private static func clockFrame() -> CGRect? {
        for a in NSWorkspace.shared.runningApplications where MenuBarHiding.sharedHosts.contains(a.bundleIdentifier ?? "") {
            if let c = MenuBarAX.items(pid: a.processIdentifier).first(where: { $0.ident == "com.apple.menuextra.clock" }) { return c.frame }
        }
        return nil
    }

    // MARK: 设置页用

    struct Row: Identifiable, Equatable {
        let item: MenuBarHiding.Item
        let title: String
        var id: String { item.key }
    }

    func title(_ i: MenuBarHiding.Item) -> String {
        switch i {
        case .system(let n): return MenuBarHiding.systemControls.first { $0.id == n }?.title ?? "系统图标 \(n)"
        case .app(let b):
            if let a = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == b }), let n = a.localizedName { return n }
            guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) else { return b }
            return FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
        }
    }

    /// 下沉框里显示的：拍到的菜单栏真实样子；没拍到就用 app 图标 / 系统图标
    func drawerIcon(_ i: MenuBarHiding.Item) -> NSImage? {
        if let c = captured[i.key] { return c }
        if let img = NSImage(contentsOfFile: Self.iconFile(i)) { captured[i.key] = img; return img }
        return nil
    }

    private var captured: [String: NSImage] = [:]

    private static func iconFile(_ i: MenuBarHiding.Item) -> String {
        Paths.dataDir + "/menubar-icons/" + i.key.replacingOccurrences(of: "/", with: "_") + ".png"
    }

    /// 拍菜单栏上这个图标的样子（要「屏幕录制」权限，截图功能本来就要）。
    /// 只拍系统画菜单栏的那个窗口（「Menubar」），背景是透明的，抠出这个图标那一块；
    /// 被挤进系统「«」里的（好几个叠在一起）不拍，拍到的是「«」
    private func captureIcon(_ i: MenuBarHiding.Item) async {
        guard CGPreflightScreenCaptureAccess(), let e = Self.element(for: i) else { return }
        let f = MenuBarAX.frame(e)
        guard f.width > 2, f.height > 2, !Self.isStacked(f) else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let win = content.windows.first(where: { $0.title == "Menubar" && $0.frame.contains(CGPoint(x: f.midX, y: f.midY)) }) else { return }
        let scale = NSScreen.screens.first { $0.frame.minX <= f.midX && $0.frame.maxX >= f.midX }?.backingScaleFactor ?? 2
        let cfg = SCStreamConfiguration()
        cfg.width = Int(win.frame.width * scale)
        cfg.height = Int(win.frame.height * scale)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let full = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg) else { return }
        let r = CGRect(x: (f.minX - win.frame.minX) * scale, y: (f.minY - win.frame.minY) * scale, width: f.width * scale, height: f.height * scale).integral
        guard let cg = full.cropping(to: r) else { return }
        captured[i.key] = NSImage(cgImage: cg, size: f.size)
        let path = Self.iconFile(i)
        Paths.ensure((path as NSString).deletingLastPathComponent)
        if let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
    }

    /// 被挤进「«」的图标会叠在同一个位置
    private static func isStacked(_ f: CGRect) -> Bool {
        var n = 0
        for a in NSWorkspace.shared.runningApplications {
            for e in MenuBarAX.items(pid: a.processIdentifier) where abs(e.frame.minX - f.minX) < 4 && e.frame.width > 0 { n += 1 }
        }
        return n > 1
    }

    func icon(_ i: MenuBarHiding.Item) -> NSImage? {
        switch i {
        case .system(let n): return NSImage(systemSymbolName: MenuBarHiding.symbol(systemID: n), accessibilityDescription: title(i))
        case .app(let b):
            if let a = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == b }), let img = a.icon { return img }
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: b).map { NSWorkspace.shared.icon(forFile: $0.path) }
        }
    }

    /// 菜单栏上现在有图标的 app（加上已经藏起来的）和系统图标，在后台读
    func menuBarItems() async -> [MenuBarHiding.Item] {
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != me && $0.bundleIdentifier != nil }
            .map { ($0.processIdentifier, $0.bundleIdentifier!) }
        let found: [MenuBarHiding.Item] = await Task.detached(priority: .utility) {
            var out: [MenuBarHiding.Item] = []
            for (pid, bundle) in apps {
                let items = MenuBarAX.items(pid: pid)
                guard !items.isEmpty else { continue }
                if MenuBarHiding.sharedHosts.contains(bundle) {
                    for i in items { if let id = i.ident.flatMap(MenuBarHiding.systemID(axIdentifier:)) { out.append(.system(id)) } }
                } else {
                    out.append(.app(bundle))
                }
            }
            return out
        }.value
        var seen = Set<MenuBarHiding.Item>()
        return (found + hidden).filter { seen.insert($0).inserted }
    }
}

// MARK: - 下沉框

@MainActor
private final class DrawerPanel: NSObject {
    unowned let owner: MenuBarFeature
    private var panel: NSPanel?
    private var monitor: Any?
    private var items: [MenuBarHiding.Item] = []
    /// 上次因为点了框外面而关掉的时间
    private(set) var closedByClickAt = Date.distantPast

    init(owner: MenuBarFeature) { self.owner = owner }

    var isOpen: Bool { panel?.isVisible == true }

    /// below：开关在屏幕上的位置（Cocoa 坐标）；nil 就放在主屏右上
    func open(items: [MenuBarHiding.Item], perRow: Int, below anchor: NSRect?) {
        self.items = items
        // 照 Thaw 的下沉框：app 图标 22 点，格子 30 点、几乎不留空，四周 6 点
        let cell: CGFloat = 30, gap: CGFloat = 2, pad: CGFloat = 6, iconSize: CGFloat = 22
        let rows = MenuBarHiding.rows(Array(items.indices), perRow: perRow)
        let content: NSView
        let size: NSSize
        if items.isEmpty {
            let l = NSTextField(labelWithString: "还没有藏起来的图标。右键菜单栏上的「○○○」→ 菜单栏设置，选要藏的。")
            l.font = .systemFont(ofSize: 12)
            l.textColor = .secondaryLabelColor
            l.sizeToFit()
            size = NSSize(width: l.frame.width + pad * 2, height: l.frame.height + pad * 2)
            l.frame.origin = NSPoint(x: pad, y: pad)
            content = l
        } else {
            let cols = min(perRow, items.count)
            size = NSSize(width: pad * 2 + CGFloat(cols) * cell + CGFloat(cols - 1) * gap,
                          height: pad * 2 + CGFloat(rows.count) * cell + CGFloat(rows.count - 1) * gap)
            let v = NSView(frame: NSRect(origin: .zero, size: size))
            for (r, row) in rows.enumerated() {
                for (c, idx) in row.enumerated() {
                    let it = items[idx]
                    let real = owner.drawerIcon(it)
                    let img = ((real ?? owner.icon(it))?.copy() as? NSImage) ?? NSImage()
                    if real != nil {
                        // 拍到的菜单栏样子：按原大小（和菜单栏上一样高），太宽就压到格子里
                        let k = min(1, cell / max(img.size.width, 1), cell / max(img.size.height, 1))
                        img.size = NSSize(width: img.size.width * k, height: img.size.height * k)
                    } else if case .system = it {
                        img.size = NSSize(width: 16, height: 16)
                    } else {
                        img.size = NSSize(width: iconSize, height: iconSize)
                    }
                    let b = HoverButton(image: img, target: self, action: #selector(tapped(_:)))
                    b.tag = idx
                    b.isBordered = false
                    b.imageScaling = .scaleNone
                    b.toolTip = owner.title(it)
                    b.setAccessibilityLabel(owner.title(it))
                    if case .system = it { b.contentTintColor = .labelColor; b.image?.isTemplate = true }
                    b.frame = NSRect(x: pad + CGFloat(c) * (cell + gap), y: size.height - pad - CGFloat(r + 1) * cell - CGFloat(r) * gap,
                                     width: cell, height: cell)
                    v.addSubview(b)
                }
            }
            content = v
        }
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .popUpMenu
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            return p
        }()
        panel = p
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        // 拍到的是菜单栏上的样子：菜单栏是浅色（深色字）就用浅色框，不然看不清
        bg.appearance = NSAppearance(named: Self.darkGlyphs(items.compactMap { owner.drawerIcon($0) }) ? .aqua : .darkAqua)
        bg.material = .menu
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.addSubview(content)
        p.contentView = bg
        let screen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.contains(NSPoint(x: a.midX, y: a.midY)) } } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? .zero
        let midX = anchor?.midX ?? vf.maxX - size.width / 2 - 8
        let x = min(max(midX - size.width / 2, vf.minX + 6), vf.maxX - size.width - 6)
        p.setFrame(NSRect(x: x, y: vf.maxY - size.height - 4, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        owner.updateToggle(open: true)
        // 点外面或按 Esc 收起（框里的点击是 Pounce 自己的，全局监听收不到）
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated {
                guard e.type != .keyDown || e.keyCode == 53 else { return }
                if e.type != .keyDown { self?.closedByClickAt = Date() }
                self?.close()
            }
        }
    }

    func close() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        panel?.orderOut(nil)
        owner.updateToggle(open: false)
    }

    /// 拍到的图标里，不透明的像素平均是深色吗
    private static func darkGlyphs(_ imgs: [NSImage]) -> Bool {
        var sum = 0.0, n = 0.0
        for img in imgs.prefix(6) {
            guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let rep = Optional(NSBitmapImageRep(cgImage: cg)) else { continue }
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                    guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5 else { continue }
                    sum += Double(c.usingColorSpace(.sRGB)?.brightnessComponent ?? 0.5); n += 1
                }
            }
        }
        return n > 0 ? sum / n < 0.5 : false
    }

    @objc private func tapped(_ b: NSButton) {
        guard items.indices.contains(b.tag) else { return }
        owner.open(items[b.tag])
    }
}

/// 下沉框里的图标按钮：鼠标停上去有浅色底
private final class HoverButton: NSButton {
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { wantsLayer = true; layer?.cornerRadius = 6; layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor }
    override func mouseExited(with e: NSEvent) { layer?.backgroundColor = nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 辅助功能读菜单栏

/// 用辅助功能读一个 app 在菜单栏上的图标：位置（左上角原点）和 identifier
enum MenuBarAX {
    struct Entry: @unchecked Sendable {
        let element: AXUIElement
        let frame: CGRect
        let ident: String?
    }

    nonisolated static func items(pid: pid_t) -> [Entry] {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.2)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &bar) == .success, let bar else { return [] }
        return children(bar as! AXUIElement).map { Entry(element: $0, frame: frame($0), ident: string($0, kAXIdentifierAttribute)) }
    }

    nonisolated static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return v as? [AXUIElement] ?? []
    }

    nonisolated static func string(_ e: AXUIElement, _ key: String) -> String? {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, key as CFString, &v)
        return v as? String
    }

    nonisolated static func frame(_ e: AXUIElement) -> CGRect {
        var pos: CFTypeRef?, size: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos)
        AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size)
        var p = CGPoint.zero, s = CGSize.zero
        if let pos, CFGetTypeID(pos) == AXValueGetTypeID() { AXValueGetValue(pos as! AXValue, .cgPoint, &p) }
        if let size, CFGetTypeID(size) == AXValueGetTypeID() { AXValueGetValue(size as! AXValue, .cgSize, &s) }
        return CGRect(origin: p, size: s)
    }
}

// MARK: - 考试模式名单

/// 系统内部框架 MenuBarClientCore 里的考试模式名单（MBAssessmentModeConfiguration / Assertion）。
/// 运行时按名字找类和方法，找不到就当不能用，不会崩。
@objc private protocol AssessmentAssertion {
    @objc(activateWithConfiguration:completionHandler:)
    func activate(with configuration: AnyObject, completionHandler: @escaping (NSError?) -> Void)
    func invalidate()
}

@MainActor
private final class AssessmentBridge {
    private static let initSel = NSSelectorFromString("initWithAllowedSystemItems:allowedBundleIdentifiers:")
    private let classes: (assertion: NSObject.Type, config: NSObject.Type)?
    private var active: AssessmentAssertion?
    private var pending: AssessmentAssertion?
    private var applied: ([String], [Int])?

    init() {
        guard dlopen("/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore", RTLD_NOW) != nil,
              let a = NSClassFromString("MBAssessmentModeAssertion") as? NSObject.Type,
              let c = NSClassFromString("MBAssessmentModeConfiguration") as? NSObject.Type,
              a.instancesRespond(to: #selector(AssessmentAssertion.activate(with:completionHandler:))),
              a.instancesRespond(to: #selector(AssessmentAssertion.invalidate)),
              c.instancesRespond(to: Self.initSel) else { classes = nil; return }
        classes = (a, c)
    }

    var isAvailable: Bool { classes != nil }

    /// 换一份名单。新的生效了才撤旧的，中间不闪
    func restrict(apps: [String], systemItems: [Int], done: @escaping (String?) -> Void) {
        guard let classes else { done("系统不支持"); return }
        if pending == nil, let a = applied, a.0 == apps, a.1 == systemItems, active != nil { done(nil); return }
        pending?.invalidate()
        let allocated = (classes.config as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        guard let cfg = allocated?.perform(Self.initSel, with: systemItems.map { NSNumber(value: $0) } as NSArray, with: apps as NSArray)?
            .takeRetainedValue() else { done("名单建不起来"); return }
        let assertion = unsafeBitCast(classes.assertion.init(), to: AssessmentAssertion.self)
        pending = assertion
        assertion.activate(with: cfg) { [weak self] err in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.pending === assertion else { return }
                    self.pending = nil
                    if let err {
                        assertion.invalidate()
                        done("系统没接受名单：\(err.localizedDescription)")
                    } else {
                        self.active?.invalidate()
                        self.active = assertion
                        self.applied = (apps, systemItems)
                        done(nil)
                    }
                }
            }
        }
    }

    func release() {
        pending?.invalidate(); pending = nil
        active?.invalidate(); active = nil
        applied = nil
    }
}
