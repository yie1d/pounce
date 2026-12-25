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
/// 平时不扫描、不截屏：只在开下沉框、点图标、开设置页、在菜单栏上按住 ⌘ 时读一次菜单栏，都在后台一起问。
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
    private var separator: NSStatusItem?
    private var cmdDragMonitor: Any?
    /// 正在替用户挪菜单栏图标（自己发的 ⌘ 拖动不算用户拖的）
    private(set) var moving = false
    /// 在菜单栏上按住 ⌘ 时按着的那个图标（查找在后台跑）
    typealias Pressed = (item: MenuBarHiding.Item, entry: MenuBarAX.Entry, shot: Shot?)
    private var pressed: Task<Pressed?, Never>?
    private var barPids = Set<pid_t>()
    private var cmdShot: (task: Task<Shot?, Never>, at: Date)?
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
        start()
        // 马上藏，不等拍照（等了图标会先露出来一下）。没拍过样子的先用 app 图标，第一次点开它时再拍
        applyRestriction()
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
        // 竖线：后建的排在左边。平时宽 0 看不见，在菜单栏上按住 ⌘ 拖图标时才出来；
        // 拖到竖线和三个点之间，就藏进下沉框
        let s = NSStatusBar.system.statusItem(withLength: 0)
        s.autosaveName = "com.yie1d.pounce.menubar.sep"
        if let b = s.button {
            b.setAccessibilityIdentifier("com.yie1d.pounce.menubar.sep")
            b.setAccessibilityLabel("下沉框分界线")
        }
        s.isVisible = true
        separator = s
        // 只看在菜单栏上按住 ⌘ 的拖动：按下时记下线和点之间原来有谁，松手后新落进去的才藏
        cmdDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .flagsChanged]) { [weak self] e in
            let down = e.type == .leftMouseDown, cmd = e.modifierFlags.contains(.command)
            let flags = e.type == .flagsChanged
            MainActor.assumeIsolated {
                guard let self, !self.moving else { return }
                if flags {
                    // 一按下鼠标，系统就把图标拎起来了，那时拍不到它。所以鼠标在菜单栏上、刚按下 ⌘ 时先拍一张
                    guard cmd, Self.overMenuBar(NSEvent.mouseLocation) else { return }
                    let m = NSEvent.mouseLocation
                    self.cmdShot = (Task { await Self.menubarShot(at: CGPoint(x: m.x, y: 5)) }, Date())
                    return
                }
                if down {
                    self.pressed = nil
                    guard cmd, Self.overMenuBar(NSEvent.mouseLocation) else { return }
                    self.showSeparator(true)
                    let m = NSEvent.mouseLocation
                    let at = CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
                    let pids = self.barPids
                    // 按下时就记下按住的是哪个图标、拍一张菜单栏：松手后只看这一个，直接从这张里抠样子
                    let early = self.cmdShot.flatMap { Date().timeIntervalSince($0.at) < 10 ? $0.task : nil }
                    self.pressed = Task {
                        var hit = await Self.onBar(pids: pids).first { $0.entry.frame.contains(at) }
                        if hit == nil {
                            // 记下的里面没有（比如刚开的 app）：全部问一遍，顺手更新
                            let all = await Self.onBar(pids: nil)
                            self.barPids = Set(all.map(\.pid))
                            hit = all.first { $0.entry.frame.contains(at) }
                        }
                        guard let hit else { return nil }
                        return (hit.item, hit.entry, await early?.value)
                    }
                } else if let task = self.pressed {
                    self.pressed = nil
                    Task {
                        try? await Task.sleep(nanoseconds: 50_000_000)   // 等系统把图标放下
                        if let hit = await task.value { await self.hideIfInZone(hit) }
                        if self.pressed == nil { self.showSeparator(false) }
                    }
                }
            }
        }
        placeOnFirstRun()
        refreshBarPids(only: nil)
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            // 新开的 app 不在名单里会被系统藏掉；补进去
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.applyRestriction()
                // 新开的 app 过一会儿才把图标放上菜单栏，隔几次再问
                guard let pid else { return }
                for d in [1.0, 3.0, 10.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + d) { self?.refreshBarPids(only: pid) }
                }
            }
        }
    }

    private func stop() {
        bridge.release()
        stopHover()
        drawer.close()
        if let o = launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); launchObserver = nil }
        if let t = toggle { NSStatusBar.system.removeStatusItem(t); toggle = nil }
        if let s = separator { NSStatusBar.system.removeStatusItem(s); separator = nil }
        if let m = cmdDragMonitor { NSEvent.removeMonitor(m); cmdDragMonitor = nil }
        pressed = nil
        cmdShot = nil
        revealing = nil
    }

    /// 退出前撤掉名单（不撤系统也会收回，这里只是早一点）
    func shutdown() { bridge.release() }

    // MARK: 开关和下沉框

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { drawer.close(); showMenu(); return }
        toggleDrawer()
    }

    /// 开 / 关下沉框（菜单栏开关、Pounce 菜单里都能调）
    func toggleDrawer() {
        if drawer.isOpen { drawer.close(); return }
        let anchor = toggle?.button?.window?.frame
        drawer.open(items: shownInDrawer, perRow: perRow, below: (anchor?.width ?? 0) > 0 ? anchor : nil)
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

    private func showSeparator(_ on: Bool) {
        guard let s = separator else { return }
        s.length = on ? 9 : 0
        s.button?.image = on ? Self.lineImage : nil
    }

    /// 下沉框里显示的：没在运行的 app 菜单栏上本来就没有图标，不显示
    var shownInDrawer: [MenuBarHiding.Item] { shownIn(hidden) }

    func shownIn(_ list: [MenuBarHiding.Item]) -> [MenuBarHiding.Item] {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return list.filter { if case .app(let b) = $0 { return running.contains(b) } else { return true } }
    }

    /// 开关在屏幕上的位置（Cocoa 坐标）
    var toggleFrame: NSRect? { toggle?.button?.window?.frame }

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

    /// 换名单。拿出来的图标放回菜单栏时，放到 dropX（屏幕 x）那里；没给就放在「•••」右边
    func setHidden(_ list: [MenuBarHiding.Item], dropX: CGFloat? = nil, placed: (() -> Void)? = nil) {
        // 新放进下沉框的，藏起来之前先把它在菜单栏上的样子拍下来（下沉框里照这个显示）
        let added = list.filter { !hidden.contains($0) }
        let removed = hidden.filter { !list.contains($0) }
        // 藏着的图标系统也给一个位置（叠在一起），记下来，好认出它什么时候真放回来了
        Task {
            let before = await Task.detached { Dictionary(uniqueKeysWithValues: removed.map { ($0, Self.element(for: $0).map(MenuBarAX.frame)) }) }.value
            for i in added { await captureIcon(i) }
            commitHidden(list)
            for r in removed { await place(r, atX: dropX, hiddenFrame: before[r] ?? nil) }
            placed?()
        }
    }

    /// 按住 ⌘ 拖的那个图标放下了：落在竖线和「•••」之间就藏进下沉框
    private func hideIfInZone(_ hit: Pressed) async {
        guard let sep = separator?.button?.window?.frame, let d = toggleFrame, sep.maxX <= d.minX,
              !hidden.contains(hit.item), hit.item != revealing else { return }
        let f = MenuBarAX.frame(hit.entry.element)
        guard f.width > 0, f.minX >= sep.maxX - 2, f.maxX <= d.minX + 2 else { return }
        // 样子用按 ⌘ 时拍的那张（拖之前的位置）；没拍到就先用 app 图标，下次点开它时再拍
        if let shot = hit.shot { store(hit.item, from: shot, frame: hit.entry.frame) }
        commitHidden(hidden + [hit.item])
        // 竖线等图标真的不见了再收，不然线先没了图标还在
        let el = hit.entry.element
        await Task.detached {
            let end = Date().addingTimeInterval(1.5)
            while Date() < end, MenuBarAX.frame(el) == f { usleep(15_000) }
        }.value
    }

    /// 菜单栏上有图标的 app。全部 app 挨个问一遍要 1 秒多，所以先记下来，新开的 app 再单独问
    private func refreshBarPids(only pid: pid_t?) {
        Task {
            let found = Set(await Self.onBar(pids: pid.map { [$0] }).map(\.pid))
            let alive = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
            barPids = (pid == nil ? found : barPids.union(found)).intersection(alive)
        }
    }

    /// 第一次有竖线时：竖线新建在最左边，把「•••」挪到它右边紧挨着，两个都在最左
    private func placeOnFirstRun() {
        let key = "menubar.separatorPlaced"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)   // 等菜单栏排好
            showSeparator(true)
            defer { showSeparator(false) }
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let s = separator?.button?.window?.frame, let d = toggleFrame, s.width > 0, d.width > 0 else { return }
            UserDefaults.standard.set(true, forKey: key)
            guard d.minX > s.maxX + 2 else { return }
            let y = (NSScreen.screens.first?.frame.height ?? 0) - d.midY
            moving = true
            await Task.detached { Self.commandDrag(from: CGPoint(x: d.midX, y: y), to: CGPoint(x: s.maxX + 3, y: y)) }.value
            try? await Task.sleep(nanoseconds: 400_000_000)
            moving = false
        }
    }

    /// 鼠标在菜单栏那一条上吗（Cocoa 坐标）
    static func overMenuBar(_ p: NSPoint) -> Bool {
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }) else { return false }
        let h = max(s.frame.maxY - s.visibleFrame.maxY, NSStatusBar.system.thickness)
        return p.y >= s.frame.maxY - h
    }

    typealias BarEntry = (item: MenuBarHiding.Item, pid: pid_t, entry: MenuBarAX.Entry)

    /// 这些 app（nil 就是全部，Pounce 自己除外）在菜单栏上的图标和位置。
    /// 在后台一起问：挨个问 120 多个 app 要 1 秒多，一起问只要几毫秒到几十毫秒
    nonisolated private static func onBar(pids: Set<pid_t>?) async -> [BarEntry] {
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != me && $0.bundleIdentifier != nil && pids?.contains($0.processIdentifier) != false }
            .map { ($0.processIdentifier, $0.bundleIdentifier!) }
        return await Task.detached(priority: .userInitiated) {
            let lock = NSLock()
            var out: [BarEntry] = []
            DispatchQueue.concurrentPerform(iterations: apps.count) { k in
                let (pid, bundle) = apps[k]
                var mine: [BarEntry] = []
                for e in MenuBarAX.items(pid: pid) {
                    if MenuBarHiding.sharedHosts.contains(bundle) {
                        if let id = e.ident.flatMap(MenuBarHiding.systemID(axIdentifier:)) { mine.append((.system(id), pid, e)) }
                    } else {
                        mine.append((.app(bundle), pid, e))
                    }
                }
                lock.lock(); out += mine; lock.unlock()
            }
            return out
        }.value
    }

    /// 刚放回菜单栏的图标，挪到 x 那里（落在竖线和「•••」之间、或没给 x，就放在「•••」右边）。
    /// 系统只让用户按住 ⌘ 拖着挪，所以这里替用户拖一下，拖完鼠标回原处
    private func place(_ item: MenuBarHiding.Item, atX x: CGFloat?, hiddenFrame: CGRect?) async {
        guard let d = toggleFrame else { return }
        // 等系统把它画出来，最多 1 秒
        guard let (_, f) = await Self.waitShown(item, notEqual: hiddenFrame) else { return }
        let lo = separator?.button?.window?.frame.minX ?? d.minX
        var target = x ?? d.maxX + 3
        if target >= lo && target <= d.maxX { target = d.maxX + 3 }
        // 已经在那儿了就不挪
        if f.minX - 2 <= target && target <= f.maxX + 2 { return }
        if target > f.maxX { target += 1 } else { target -= 1 }
        moving = true
        let from = CGPoint(x: f.midX, y: f.midY), to = CGPoint(x: target, y: f.midY)
        await Task.detached { Self.commandDrag(from: from, to: to) }.value
        try? await Task.sleep(nanoseconds: 150_000_000)
        moving = false
    }

    nonisolated private static func commandDrag(from a: CGPoint, to b: CGPoint) {
        let back = CGEvent(source: nil)?.location ?? a
        // 拖的这 0.2 秒里手上的鼠标先不跟着动，免得把这一下拖歪
        CGAssociateMouseAndMouseCursorPosition(0)
        let src = CGEventSource(stateID: .combinedSessionState)
        func post(_ t: CGEventType, _ p: CGPoint) {
            let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
        post(.mouseMoved, a); usleep(15_000)
        post(.leftMouseDown, a); usleep(60_000)
        for k in 1...6 {
            let t = CGFloat(k) / 6
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y)); usleep(10_000)
        }
        usleep(60_000)
        post(.leftMouseUp, b); usleep(20_000)
        CGWarpMouseCursorPosition(back)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private static let lineImage: NSImage = {
        let img = NSImage(size: NSSize(width: 9, height: 16), flipped: false) { r in
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: NSRect(x: 4, y: 1, width: 1.2, height: 14), xRadius: 0.6, yRadius: 0.6).fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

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
            guard let (element, _) = await Self.waitShown(item) else { endReveal(item); return }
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
    nonisolated private static func element(for item: MenuBarHiding.Item) -> AXUIElement? {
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
        if clockRect == nil { Task { clockRect = await Self.clockFrame() } }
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
        // 鼠标离菜单栏远、时钟也没撤名单，什么都不用做（这个每动一下鼠标都会跑）
        if !clockLifted, !Self.overMenuBar(m) { return }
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
                    self.applyRestriction()
                    Task { self.clockRect = await Self.clockFrame() ?? self.clockRect }
                }
            }
            reapplyWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
        }
    }

    nonisolated private static func clockFrame() async -> CGRect? {
        await Task.detached(priority: .utility) {
            for a in NSWorkspace.shared.runningApplications where MenuBarHiding.sharedHosts.contains(a.bundleIdentifier ?? "") {
                if let c = MenuBarAX.items(pid: a.processIdentifier).first(where: { $0.ident == "com.apple.menuextra.clock" }) { return c.frame }
            }
            return nil
        }.value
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
        if let img = NSImage(contentsOfFile: Self.iconFile(i)),
           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil), Self.hasInk(cg) {
            let t = Self.trimmed(img); captured[i.key] = t; return t
        }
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
        guard CGPreflightScreenCaptureAccess() else { return }
        let f = await Task.detached(priority: .userInitiated) { Self.element(for: i).map(MenuBarAX.frame) }.value ?? .zero
        guard f.width > 2, f.height > 2 else { return }
        // 被挤进系统「«」里的会好几个叠在同一个位置，拍到的是「«」，不拍
        let near = await Self.onBar(pids: barPids).filter { abs($0.entry.frame.minX - f.minX) < 4 && $0.entry.frame.width > 0 }
        guard near.count <= 1, let shot = await Self.menubarShot(at: CGPoint(x: f.midX, y: f.midY)) else { return }
        store(i, from: shot, frame: f)
    }

    /// 系统画菜单栏的那个窗口拍一张（背景透明）
    struct Shot { let image: CGImage; let win: CGRect; let scale: CGFloat }

    static func menubarShot(at p: CGPoint) async -> Shot? {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let win = content.windows.first(where: { $0.title == "Menubar" && $0.frame.contains(p) }) else { return nil }
        let scale = NSScreen.screens.first { $0.frame.minX <= p.x && $0.frame.maxX >= p.x }?.backingScaleFactor ?? 2
        let cfg = SCStreamConfiguration()
        cfg.width = Int(win.frame.width * scale)
        cfg.height = Int(win.frame.height * scale)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let full = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg) else { return nil }
        return Shot(image: full, win: win.frame, scale: scale)
    }

    /// 从拍好的菜单栏里抠出 f 这一块，存成这个图标的样子
    private func store(_ i: MenuBarHiding.Item, from shot: Shot, frame f: CGRect) {
        let r = CGRect(x: (f.minX - shot.win.minX) * shot.scale, y: (f.minY - shot.win.minY) * shot.scale,
                       width: f.width * shot.scale, height: f.height * shot.scale).integral
        guard let cg = shot.image.cropping(to: r), Self.hasInk(cg) else { return }
        captured[i.key] = Self.trimmed(NSImage(cgImage: cg, size: f.size))
        let path = Self.iconFile(i)
        Paths.ensure((path as NSString).deletingLastPathComponent)
        if let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
    }

    /// 抠出来的这块有没有画东西（拍的时候图标被拎走了就是空的）
    static func hasInk(_ cg: CGImage) -> Bool {
        let px = rgba(cg)
        return stride(from: 3, to: px.count, by: 4).contains { px[$0] > 24 }
    }

    /// 图片的像素（RGBA，每个 1 字节，第 0 行在上面）
    static func rgba(_ cg: CGImage) -> [UInt8] {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    /// 去掉四周透明的边，只留图形本身（各家图标留的空白不一样，不去掉大小就对不齐）
    static func trimmed(_ img: NSImage) -> NSImage {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return img }
        let w = cg.width, h = cg.height
        let px = rgba(cg)
        guard !px.isEmpty else { return img }
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h { for x in 0..<w where px[(y * w + x) * 4 + 3] > 24 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, maxY >= minY else { return img }
        // 内存里第 0 行在上面
        guard let cut = cg.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)) else { return img }
        let k = CGFloat(w) / max(img.size.width, 1)
        return NSImage(cgImage: cut, size: NSSize(width: CGFloat(cut.width) / k, height: CGFloat(cut.height) / k))
    }

    /// 等它出现在菜单栏上（位置和 notEqual 不一样才算），在后台问，不卡界面
    nonisolated private static func waitShown(_ item: MenuBarHiding.Item, notEqual: CGRect? = nil, timeout: Double = 1) async -> (AXUIElement, CGRect)? {
        await Task.detached(priority: .userInitiated) { () -> (AXUIElement, CGRect)? in
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let e = element(for: item) {
                    let f = MenuBarAX.frame(e)
                    if f.width > 0, f != notEqual { return (e, f) }
                }
                usleep(15_000)
            }
            return nil
        }.value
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
        let bar = await Self.onBar(pids: nil)
        barPids = Set(bar.map(\.pid))
        var seen = Set<MenuBarHiding.Item>()
        return (bar.map(\.item) + hidden).filter { seen.insert($0).inserted }
    }
}

// MARK: - 下沉框

@MainActor
private final class DrawerPanel: NSObject {
    unowned let owner: MenuBarFeature
    private var panel: NSPanel?
    private var monitor: Any?
    private var items: [MenuBarHiding.Item] = []

    private let tip = NameTip()
    private var ghost: NSPanel?
    private var buttons: [NSButton] = []
    /// 拖着排序时，要放到的那一格
    private weak var dropTarget: NSButton?
    private var lastOpen: (perRow: Int, anchor: NSRect?) = (8, nil)

    init(owner: MenuBarFeature) { self.owner = owner }

    var isOpen: Bool { panel?.isVisible == true }

    /// below：开关在屏幕上的位置（Cocoa 坐标）；nil 就放在主屏右上
    func open(items: [MenuBarHiding.Item], perRow: Int, below anchor: NSRect?) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        tip.hide()
        self.items = items
        buttons = []
        lastOpen = (perRow, anchor)
        // 照 Thaw 的下沉框：格子 30 点、几乎不留空，四周 6 点。
        // 图形按 15 点高放；app 图标自带透明边和圆角底，放 18 点看着才一样大
        let cell: CGFloat = 30, gap: CGFloat = 2, pad: CGFloat = 6, glyph: CGFloat = 15, appIcon: CGFloat = 18
        let rows = MenuBarHiding.rows(Array(items.indices), perRow: perRow)
        var realIcons: [NSImage] = []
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
                    if let real { realIcons.append(real) }
                    let img = ((real ?? owner.icon(it))?.copy() as? NSImage) ?? NSImage()
                    if real != nil {
                        // 拍到的菜单栏样子（已去掉透明边）：都缩放到一样高，太宽的按宽算
                        let k = min(glyph / max(img.size.height, 1), (cell - 4) / max(img.size.width, 1), 1.25)
                        img.size = NSSize(width: img.size.width * k, height: img.size.height * k)
                    } else if case .system = it {
                        img.size = NSSize(width: glyph, height: glyph)
                    } else {
                        img.size = NSSize(width: appIcon, height: appIcon)
                    }
                    let b = HoverButton(image: img, target: self, action: #selector(tapped(_:)))
                    b.tag = idx
                    b.isBordered = false
                    b.imageScaling = .scaleNone
                    b.setAccessibilityLabel(owner.title(it))
                    // 系统的小提示条只给前台 app 显示，Pounce 在后台，所以自己画名字
                    b.onHover = { [weak self, weak b] on in
                        guard let self, let b else { return }
                        on ? self.tip.show(self.owner.title(it), under: b) : self.tip.hide()
                    }
                    b.onDrag = { [weak self, weak b] phase in
                        guard let self, let b else { return }
                        self.drag(phase, item: it, image: img, button: b)
                    }
                    if case .system = it { b.contentTintColor = .labelColor; b.image?.isTemplate = true }
                    b.frame = NSRect(x: pad + CGFloat(c) * (cell + gap), y: size.height - pad - CGFloat(r + 1) * cell - CGFloat(r) * gap,
                                     width: cell, height: cell)
                    v.addSubview(b)
                    buttons.append(b)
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
        bg.appearance = NSAppearance(named: Self.darkGlyphs(realIcons) ? .aqua : .darkAqua)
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
                // 替用户挪图标时发的点击不算
                guard let self, !self.owner.moving, e.type != .keyDown || e.keyCode == 53 else { return }
                // 点的是开关自己：交给开关抬起时去关（按多久、手指挪一点都没关系）
                if e.type != .keyDown, let f = self.owner.toggleFrame, f.contains(NSEvent.mouseLocation) { return }
                self.close()
            }
        }
    }

    func close() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        tip.hide()
        ghost?.orderOut(nil)
        panel?.orderOut(nil)
        owner.updateToggle(open: false)
    }

    // MARK: 拖出来放回菜单栏

    /// 拖着时跟着鼠标走一个半透明的图标；松手在菜单栏上就放回去，不在就弹回原位
    private func drag(_ phase: HoverButton.DragPhase, item: MenuBarHiding.Item, image: NSImage, button: NSButton) {
        let m = NSEvent.mouseLocation
        switch phase {
        case .began:
            tip.hide()
            button.alphaValue = 0.25
            let g = ghost ?? {
                let g = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                g.level = .popUpMenu + 1
                g.isOpaque = false
                g.backgroundColor = .clear
                g.ignoresMouseEvents = true
                g.alphaValue = 0.85
                return g
            }()
            ghost = g
            let v = NSImageView(image: image)
            v.imageScaling = .scaleNone
            g.contentView = v
            g.setContentSize(NSSize(width: max(image.size.width, 16), height: max(image.size.height, 16)))
            fallthrough
        case .moved:
            guard let g = ghost else { return }
            g.setFrameOrigin(NSPoint(x: m.x - g.frame.width / 2, y: m.y - g.frame.height / 2))
            g.orderFrontRegardless()
            // 在框里：标出要放到的那一格
            let t = slot(at: m, except: button)
            if t !== dropTarget {
                dropTarget?.layer?.backgroundColor = nil
                dropTarget = t
                t?.wantsLayer = true
                t?.layer?.cornerRadius = 6
                t?.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor
            }
        case .ended:
            dropTarget?.layer?.backgroundColor = nil
            let target = dropTarget
            dropTarget = nil
            button.alphaValue = 1
            if let t = target, let to = buttons.firstIndex(where: { $0 === t }), let from = items.firstIndex(of: item) {
                // 框里换位置
                ghost?.orderOut(nil)
                // 在完整名单里挪：放到目标那个的前面（往后挪就放后面）
                var list = owner.hidden.filter { $0 != item }
                let anchor = items[to]
                let at = list.firstIndex(of: anchor).map { to > from ? $0 + 1 : $0 } ?? list.count
                list.insert(item, at: at)
                owner.setHidden(list)
                open(items: owner.shownIn(list), perRow: lastOpen.perRow, below: lastOpen.anchor)
                return
            }
            guard MenuBarFeature.overMenuBar(m) else { ghost?.orderOut(nil); return }
            let rest = owner.hidden.filter { $0 != item }
            // 半透明图标先停在松手的地方，等真图标挪过来再收掉，看着就是直接放下了
            owner.setHidden(rest, dropX: m.x) { [weak self] in self?.ghost?.orderOut(nil) }
            // 框还开着，剩下的图标重新排一次
            open(items: items.filter { $0 != item }, perRow: lastOpen.perRow, below: lastOpen.anchor)
        }
    }

    /// 鼠标在框里时，离它最近的那一格（自己那格不算）
    private func slot(at m: NSPoint, except me: NSButton) -> NSButton? {
        guard let p = panel, p.frame.contains(m) else { return nil }
        let local = NSPoint(x: m.x - p.frame.minX, y: m.y - p.frame.minY)
        let near = buttons.min { a, b in
            hypot(a.frame.midX - local.x, a.frame.midY - local.y) < hypot(b.frame.midX - local.x, b.frame.midY - local.y)
        }
        return near === me ? nil : near
    }

    /// 拍到的图标里，不透明的像素平均是深色吗
    private static func darkGlyphs(_ imgs: [NSImage]) -> Bool {
        var sum = 0, n = 0
        for img in imgs.prefix(6) {
            guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let px = MenuBarFeature.rgba(cg)
            for k in stride(from: 0, to: px.count, by: 4) where px[k + 3] > 128 {
                sum += (Int(px[k]) + Int(px[k + 1]) + Int(px[k + 2])) * 255 / (3 * Int(px[k + 3])); n += 1
            }
        }
        return n > 0 ? sum / n < 128 : false
    }

    @objc private func tapped(_ b: NSButton) {
        guard items.indices.contains(b.tag) else { return }
        owner.open(items[b.tag])
    }
}

/// 下沉框里的图标按钮：鼠标停上去有浅色底、报名字；按住拖动报拖动，没拖就是点
private final class HoverButton: NSButton {
    enum DragPhase { case began, moved, ended }
    var onHover: ((Bool) -> Void)?
    var onDrag: ((DragPhase) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) {
        wantsLayer = true; layer?.cornerRadius = 6; layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        onHover?(true)
    }
    override func mouseExited(with e: NSEvent) { layer?.backgroundColor = nil; onHover?(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        let start = NSEvent.mouseLocation
        var dragging = false
        while let ev = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = NSEvent.mouseLocation
            if ev.type == .leftMouseUp {
                if dragging { onDrag?(.ended) } else { sendAction(action, to: target) }
                return
            }
            if !dragging, hypot(p.x - start.x, p.y - start.y) > 4 { dragging = true; onDrag?(.began) }
            else if dragging { onDrag?(.moved) }
        }
    }
}

/// 鼠标停在下沉框图标上时，下面显示的名字
@MainActor
private final class NameTip {
    private var panel: NSPanel?

    func show(_ text: String, under v: NSView) {
        guard let win = v.window else { return }
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .popUpMenu + 1
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            return p
        }()
        panel = p
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .labelColor
        l.sizeToFit()
        let size = NSSize(width: l.frame.width + 12, height: l.frame.height + 6)
        l.frame.origin = NSPoint(x: 6, y: 3)
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .toolTip
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 5
        bg.addSubview(l)
        p.contentView = bg
        let r = win.convertToScreen(v.convert(v.bounds, to: nil))
        p.setFrame(NSRect(x: r.midX - size.width / 2, y: r.minY - size.height - 4, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }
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
        return children(bar as! AXUIElement).map {
            AXUIElementSetMessagingTimeout($0, 0.2)   // 默认要等 6 秒，app 忙的时候会卡住
            return Entry(element: $0, frame: frame($0), ident: string($0, kAXIdentifierAttribute))
        }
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
