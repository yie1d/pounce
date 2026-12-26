import AppKit
import ApplicationServices
import PounceCore

/// 藏菜单栏图标（只在 macOS 27 上有），照 Thaw 的下沉框：
/// 设置里选哪些放进下沉框；这些 app 的图标一直不在菜单栏上。点菜单栏上的「○○○」，下面弹出下沉框，
/// 排着藏起来的图标（每行最多几个，多了换行）。点一个：把它临时放回菜单栏、打开它自己的菜单，用完再藏回去。
///
/// 藏的办法：交给系统一份「哪些能显示」的名单（借用 macOS 考试模式那套，和 Thaw、Stash、MenuBarHider 一样）。
/// 只能按 app 藏；只认装在「应用程序」里的 app。Pounce 退出或崩溃，名单跟着失效，图标全部自己回来。
/// 考试模式名单会让系统忽略时钟点击，所以 Pounce 认出用户点了时钟后，短暂撤掉名单，
/// 在原位置重放同一次点击，再把名单交回去；光标不移动，也不会凭空点击。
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
    /// 拖图标时才出现，和「•••」一起拼成「•›  ‹•」；平时宽 0
    private var marker: NSStatusItem?
    private var cmdDragMonitor: Any?
    /// 按住 ⌘ 按下鼠标时按着的那个图标（查找在后台跑）
    private var dragStart: Task<BarEntry?, Never>?
    private var barPids = Set<pid_t>()
    private var config = Config()
    private var launchObserver: NSObjectProtocol?
    private var clockClickMonitor: Any?
    /// 鼠标按下时正在后台确认的时钟位置；抬起后才重放，原点击不会和重放撞在一起
    private var clockDown: Task<CGRect?, Never>?
    private var clockBridgeBusy = false
    private var clockBridgeGeneration = 0
    /// 标记 Pounce 自己重放的点击，监听器看到后直接放过
    private static let replayTag: Int64 = 0x504F_554E_4345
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
        // 后建的排在左边
        let m = NSStatusBar.system.statusItem(withLength: 0)
        m.autosaveName = "com.yie1d.pounce.menubar.sep"
        m.button?.setAccessibilityIdentifier("com.yie1d.pounce.menubar.sep")
        m.button?.setAccessibilityLabel("收起位置")
        m.isVisible = false   // 宽 0 也会占一格间距，平时整个拿掉
        marker = m
        // 只看在菜单栏上按住 ⌘ 的拖动：按下时记下按着谁，松手后它停在两个箭头中间就藏进下沉框
        cmdDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            let type = e.type, cmd = e.modifierFlags.contains(.command)
            MainActor.assumeIsolated {
                guard let self else { return }
                switch type {
                case .leftMouseDown:
                    self.dragStart = nil
                    guard cmd, Self.overMenuBar(NSEvent.mouseLocation) else { return }
                    let m = NSEvent.mouseLocation
                    let at = CGPoint(x: m.x, y: (NSScreen.screens.first?.frame.height ?? 0) - m.y)
                    // 藏着的图标系统也给它留着位置，会和看得见的叠在一起，不能算按住的
                    let hiddenNow = Set(self.hidden)
                    let pids = self.barPids
                    self.dragStart = Task {
                        // 先只问记下的那十几个 app（几毫秒）；全部问一遍要几百毫秒，箭头会出来得太晚
                        let under = { (e: BarEntry) in e.entry.frame.contains(at) && !hiddenNow.contains(e.item) }
                        var hit = await Self.onBar(pids: pids).first(where: under)
                        if hit == nil {
                            let all = await Self.onBar(pids: nil)
                            self.barPids = Set(all.map(\.pid))
                            hit = all.first(where: under)
                        }
                        // 认出按着谁以后再让三个点分开：先分开的话，左边的图标会挪位置，认错人
                        if self.dragStart != nil { self.showMarkers(true) }
                        return hit
                    }
                default:
                    guard let start = self.dragStart else { return }
                    self.dragStart = nil
                    Task {
                        await self.hideDropped(start)
                        if self.dragStart == nil { self.showMarkers(false) }
                    }
                }
            }
        }
        refreshBarPids(only: nil)
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            // 新开的 app 不在名单里会被系统藏掉；补进去
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.applyRestriction()
                guard let pid else { return }
                for delay in [1.0, 3.0, 10.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.refreshBarPids(only: pid) }
                }
            }
        }
    }

    private func stop() {
        bridge.release()
        stopClockBridge()
        drawer.close()
        if let o = launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); launchObserver = nil }
        if let t = toggle { NSStatusBar.system.removeStatusItem(t); toggle = nil }
        if let m = marker { NSStatusBar.system.removeStatusItem(m); marker = nil }
        if let m = cmdDragMonitor { NSEvent.removeMonitor(m); cmdDragMonitor = nil }
        dragStart = nil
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

    /// 拖图标时三个点分开成「•›」和「‹•」，图标放到两个箭头中间就收起
    private func showMarkers(_ on: Bool) {
        marker?.isVisible = on
        marker?.length = on ? NSStatusItem.variableLength : 0
        marker?.button?.image = on ? Self.splitImage(left: true) : nil
        toggle?.button?.image = on ? Self.splitImage(left: false) : Self.dotsImage(open: drawer.isOpen)
        guard on else { return }
        // 箭头要朝里：哪个排在左边哪个画「•›」（用户可能把三个点拖到了另一半的左边）
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let now = await Self.onSelf()
            guard let m = now.marker, let d = now.dots, m.midX > d.midX, (marker?.length ?? 0) != 0 else { return }
            marker?.button?.image = Self.splitImage(left: false)
            toggle?.button?.image = Self.splitImage(left: true)
        }
    }

    /// 「•••」和另一半现在在菜单栏上的位置（辅助功能坐标）
    nonisolated private static func onSelf() async -> (marker: CGRect?, dots: CGRect?) {
        await Task.detached(priority: .userInitiated) {
            let mine = MenuBarAX.items(pid: ProcessInfo.processInfo.processIdentifier)
            let f = { (id: String) in mine.first { $0.ident == id }?.frame }
            return (f("com.yie1d.pounce.menubar.sep"), f("com.yie1d.pounce.menubar"))
        }.value
    }

    private static func splitImage(left: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 14, height: 20), flipped: false) { r in
            NSColor.black.set()
            NSBezierPath(ovalIn: NSRect(x: left ? 0.5 : 8.5, y: r.midY - 2.5, width: 5, height: 5)).fill()
            let tip: CGFloat = left ? 12.5 : 1.5, back: CGFloat = left ? -3 : 3
            let p = NSBezierPath()
            p.move(to: NSPoint(x: tip + back, y: r.midY + 3.5))
            p.line(to: NSPoint(x: tip, y: r.midY))
            p.line(to: NSPoint(x: tip + back, y: r.midY - 3.5))
            p.lineWidth = 1.3
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.stroke()
            return true
        }
        img.isTemplate = true
        return img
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

    /// 换名单。拿出来的图标只是放行，出现在哪由系统决定
    func setHidden(_ list: [MenuBarHiding.Item]) { commitHidden(list) }

    /// ⌘ 拖完了：拖的那个图标停在两个箭头中间才藏进下沉框。只看这一个，别的不动
    private func hideDropped(_ start: Task<BarEntry?, Never>) async {
        guard let hit = await start.value, !hidden.contains(hit.item), hit.item != revealing else { return }
        // 系统放下图标后还会重排一下：连着两次读到一样才算排好
        var frame: CGRect?, marks: (marker: CGRect?, dots: CGRect?) = (nil, nil), last = ""
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 40_000_000)
            frame = await Self.onBar(pids: [hit.pid]).first { $0.item == hit.item }?.entry.frame
            marks = await Self.onSelf()
            let sig = "\(String(describing: frame)) \(String(describing: marks))"
            if sig == last { break }
            last = sig
        }
        guard let frame, let marker = marks.marker, let dots = marks.dots,
              MenuBarHiding.isDropFrame(frame, between: marker, and: dots) else { return }
        commitHidden(hidden + [hit.item])
    }

    /// 菜单栏上有图标的 app。全部 app 挨个问一遍要 1 秒多，所以先记下来，新开的 app 再单独问
    private func refreshBarPids(only pid: pid_t?) {
        Task {
            let found = Set(await Self.onBar(pids: pid.map { [$0] }).map(\.pid))
            let alive = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
            barPids = (pid == nil ? found : barPids.union(found)).intersection(alive)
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
        guard !set.isEmpty else { bridge.release(); stopClockBridge(); problem = nil; return }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let me = Bundle.main.bundleIdentifier ?? "com.yie1d.pounce"
        bridge.restrict(apps: MenuBarHiding.allowedApps(running: running, hidden: set, always: [me]),
                        systemItems: MenuBarHiding.allowedSystemItems(hidden: set)) { [weak self] err in
            self?.problem = err
        }
        startClockBridge()
    }

    // MARK: 点下沉框里的图标

    /// 临时把它放回菜单栏，等系统画出来，按它一下打开菜单；菜单关了（或 1 秒后不是菜单的）再藏回去
    func open(_ item: MenuBarHiding.Item) {
        drawer.close()
        revealing = item
        applyRestriction()
        Task {
            guard let element = await Self.settled(item) else { endReveal(item); return }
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

    // MARK: 时钟（考试模式会让系统忽略通知中心）

    private func startClockBridge() {
        guard clockClickMonitor == nil else { return }
        clockClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let cg = event.cgEvent else { return }
            let type = event.type
            let flags = event.modifierFlags
            let location = cg.location
            let tag = cg.getIntegerValueField(.eventSourceUserData)
            DispatchQueue.main.async {
                self?.handleClockEvent(type: type, flags: flags, location: location, tag: tag)
            }
        }
    }

    private func stopClockBridge() {
        if let monitor = clockClickMonitor { NSEvent.removeMonitor(monitor); clockClickMonitor = nil }
        clockDown?.cancel()
        clockDown = nil
        clockBridgeGeneration += 1
        clockBridgeBusy = false
    }

    private func handleClockEvent(type: NSEvent.EventType, flags: NSEvent.ModifierFlags, location: CGPoint, tag: Int64) {
        guard tag != Self.replayTag else { return }
        switch type {
        case .leftMouseDown:
            clockDown?.cancel()
            clockDown = nil
            guard !clockBridgeBusy,
                  flags.isDisjoint(with: [.command, .control]),
                  Self.isInMenuBar(location) else { return }
            let isLTR = NSApp.userInterfaceLayoutDirection == .leftToRight
            clockDown = Task { await Self.clockFrame(at: location, isLeftToRight: isLTR) }
        case .leftMouseUp:
            guard let down = clockDown else { return }
            clockDown = nil
            let isLTR = NSApp.userInterfaceLayoutDirection == .leftToRight
            Task {
                let panelOpen = await Self.notificationCenterOpen()
                guard let frame = await down.value,
                      MenuBarHiding.isClockClick(location, frame: frame, isLeftToRight: isLTR),
                      !panelOpen else { return }
                replayClockClick(at: location, isLeftToRight: isLTR)
            }
        default:
            break
        }
    }

    /// 原点击已经被考试模式挡住。撤掉名单后，在同一点重放一次，再尽快把名单交回去。
    private func replayClockClick(at original: CGPoint, isLeftToRight: Bool) {
        guard !clockBridgeBusy else { return }
        clockBridgeBusy = true
        clockBridgeGeneration += 1
        let generation = clockBridgeGeneration
        Task {
            var opened = await replayClockClickAttempt(at: original, isLeftToRight: isLeftToRight, restoreQuickly: true)
            // 极少数时候 40ms 内系统还没接住。第二次保持撤名单，等面板出来再恢复。
            if !opened, generation == clockBridgeGeneration {
                opened = await replayClockClickAttempt(at: original, isLeftToRight: isLeftToRight, restoreQuickly: false)
            }
            guard generation == clockBridgeGeneration else { return }
            clockBridgeBusy = false
            applyRestriction()
            _ = opened
        }
    }

    private func replayClockClickAttempt(at original: CGPoint, isLeftToRight: Bool, restoreQuickly: Bool) async -> Bool {
        bridge.release()
        try? await Task.sleep(nanoseconds: 30_000_000)
        guard !Task.isCancelled,
              let frame = await Self.clockFrame(at: original, isLeftToRight: isLeftToRight) else { return false }
        if await Self.notificationCenterOpen() { return true }
        let point = MenuBarHiding.clockReplayPoint(original: original, frame: frame, isLeftToRight: isLeftToRight)
        guard Self.postClockClick(at: point) else { return false }
        if restoreQuickly {
            try? await Task.sleep(nanoseconds: 40_000_000)
            applyRestriction()
        }
        let opened = await Self.waitForNotificationCenter()
        if !restoreQuickly { applyRestriction() }
        return opened
    }

    private static func postClockClick(at point: CGPoint) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else { return false }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: replayTag)
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private static func waitForNotificationCenter() async -> Bool {
        for _ in 0..<30 {
            if await notificationCenterOpen() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await notificationCenterOpen()
    }

    private static func notificationCenterOpen() async -> Bool {
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").map(\.processIdentifier))
        let minimumHeight = (NSScreen.screens.map(\.frame.height).min() ?? 0) / 2
        guard !owners.isEmpty else { return false }
        return await Task.detached(priority: .userInitiated) {
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
            let windowUp = windows.contains { window in
                guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, owners.contains(pid),
                      let layer = window[kCGWindowLayer as String] as? Int, layer >= 0,
                      let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                      let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
                return frame.height >= minimumHeight
            }
            guard windowUp else { return false }
            // 通知横幅也可能有一个高窗口；只有通知中心面板里有「编辑小组件」。
            let identifiers = owners.compactMap { MenuBarAX.identifiers(pid: $0) }.flatMap { $0 }
            return identifiers.isEmpty || identifiers.contains("widget-editor-button")
        }.value
    }

    /// CoreGraphics 和辅助功能都用主屏左上角原点。
    private static func isInMenuBar(_ point: CGPoint) -> Bool {
        guard let primaryHeight = NSScreen.screens.first?.frame.maxY else { return false }
        return NSScreen.screens.contains { screen in
            let top = primaryHeight - screen.frame.maxY
            let height = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
            return point.x >= screen.frame.minX && point.x <= screen.frame.maxX
                && point.y >= top && point.y <= top + height
        }
    }

    private static func clockFrame(at point: CGPoint, isLeftToRight: Bool) async -> CGRect? {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").map(\.processIdentifier)
        return await Task.detached(priority: .userInitiated) {
            pids.flatMap { MenuBarAX.clockFrames(pid: $0) }
                .first { MenuBarHiding.isClockClick(point, frame: $0, isLeftToRight: isLeftToRight) }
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

    /// 放回来后等重排完：藏着时系统报的位置是旧的，要连着两次读到一样才算数（不然会拍到别人）
    nonisolated private static func settled(_ item: MenuBarHiding.Item) async -> AXUIElement? {
        var last: CGRect?, element: AXUIElement?
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let (e, f) = await waitShown(item) else { continue }
            element = e
            if f == last { break }
            last = f
        }
        return element
    }

    /// 等它出现在菜单栏上，在后台问，不卡界面
    nonisolated private static func waitShown(_ item: MenuBarHiding.Item, timeout: Double = 1) async -> (AXUIElement, CGRect)? {
        await Task.detached(priority: .userInitiated) { () -> (AXUIElement, CGRect)? in
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let e = element(for: item) {
                    let f = MenuBarAX.frame(e)
                    if f.width > 0 { return (e, f) }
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
    /// 只在框开着时检查 app 启停；名单没变就不重画
    private var runtimeTimer: Timer?
    private var shownKeys: [String] = []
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
        shownKeys = items.map(\.key)
        buttons = []
        lastOpen = (perRow, anchor)
        // 照 Thaw 的下沉框：格子 30 点、几乎不留空，四周 6 点。
        // app 图标自带透明边和圆角底，放 20 点；系统图标是线条图形，放 15 点看着才一样大
        let cell: CGFloat = 30, gap: CGFloat = 2, pad: CGFloat = 6, glyph: CGFloat = 15, appIcon: CGFloat = 20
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
                    let img = (owner.icon(it)?.copy() as? NSImage) ?? NSImage()
                    if case .system = it { img.size = NSSize(width: glyph, height: glyph) }
                    else { img.size = NSSize(width: appIcon, height: appIcon) }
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
        startRuntimeRefresh()
        // 点外面或按 Esc 收起（框里的点击是 Pounce 自己的，全局监听收不到）
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self, e.type != .keyDown || e.keyCode == 53 else { return }
                // 点的是开关自己：交给开关抬起时去关（按多久、手指挪一点都没关系）
                if e.type != .keyDown, let f = self.owner.toggleFrame, f.contains(NSEvent.mouseLocation) { return }
                self.close()
            }
        }
    }

    private func startRuntimeRefresh() {
        guard runtimeTimer == nil else { return }
        runtimeTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isOpen else { return }
                let visible = self.owner.shownInDrawer
                guard visible.map(\.key) != self.shownKeys else { return }
                self.open(items: visible, perRow: self.lastOpen.perRow, below: self.lastOpen.anchor)
            }
        }
    }

    func close() {
        runtimeTimer?.invalidate()
        runtimeTimer = nil
        shownKeys = []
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
            ghost?.orderOut(nil)
            owner.setHidden(rest)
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

/// 鼠标停在图标上时，下面显示的说明
@MainActor
final class NameTip {
    private var panel: NSPanel?

    func show(_ text: String, under v: NSView, maxWidth: CGFloat? = nil) {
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
        let l: NSTextField
        if let maxWidth {
            l = NSTextField(wrappingLabelWithString: text)
            l.font = .systemFont(ofSize: 12)
            l.textColor = .labelColor
            let attrs: [NSAttributedString.Key: Any] = [.font: l.font!]
            let r = (text as NSString).boundingRect(with: NSSize(width: maxWidth, height: 1000),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
            l.frame.size = NSSize(width: ceil(r.width), height: ceil(r.height))
        } else {
            l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: 12)
            l.textColor = .labelColor
            l.sizeToFit()
        }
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
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(r) }?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let x = min(max(r.midX - size.width / 2, screen.minX + 4), screen.maxX - size.width - 4)
        let below = r.minY - size.height - 4
        let y = below >= screen.minY ? below : r.maxY + 4
        p.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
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

    /// macOS 27 的时钟藏在「菜单栏 > 宿主组 > 时钟」里；每个屏幕各有一个。
    nonisolated static func clockFrames(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var rawBar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &rawBar) == .success,
              let rawBar else { return [] }
        var out: [CGRect] = []
        for group in children(rawBar as! AXUIElement) {
            let host = frame(group)
            for item in [group] + children(group)
            where string(item, kAXIdentifierAttribute) == "com.apple.menuextra.clock" {
                let own = frame(item)
                guard own.width > 0 else { continue }
                let top = host.height > 0 ? min(own.minY, host.minY) : own.minY
                let bottom = host.height > 0 ? max(own.maxY, host.maxY) : own.maxY
                out.append(CGRect(x: own.minX, y: top, width: own.width, height: bottom - top))
            }
        }
        return out
    }

    /// 通知中心窗口里有限深度的 AXIdentifier；读不到时返回 nil。
    nonisolated static func identifiers(pid: pid_t) -> [String]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement] else { return nil }
        var out: [String] = []
        for window in windows { collectIdentifiers(window, depth: 0, into: &out) }
        return out
    }

    nonisolated private static func collectIdentifiers(_ element: AXUIElement, depth: Int, into out: inout [String]) {
        if let id = string(element, kAXIdentifierAttribute) { out.append(id) }
        guard depth < 5 else { return }
        for child in children(element) { collectIdentifiers(child, depth: depth + 1, into: &out) }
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
