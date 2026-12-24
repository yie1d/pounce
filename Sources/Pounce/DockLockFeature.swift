import AppKit
import ApplicationServices

/// Dock 锁定：把底部 Dock 锁在 MacBook 内置屏（没有内置屏时锁在主屏），同时保留「显示器具有单独空间」。
/// 原理：鼠标在别的屏、贴近底边，而且底边下面没有别的屏时，把鼠标事件的 y 改回离底边 6 点的地方，
/// Dock 收不到「推到底边」的事件，就不会跳到那块屏。底边下面紧贴着别的屏的那一段照常放行。
/// 只在开着、Dock 在底部、至少两块屏时才拦；要「辅助功能」权限（Pounce 本来就要）。
/// 从原来的 DockLock app 合进来（思路参考 laoguzhe/DockLock，MIT）。
@MainActor
final class DockLockFeature {
    private struct Screen {
        let id: CGDirectDisplayID
        let bounds: CGRect   // 全局坐标，原点为主屏左上角，y 向下
        let builtin: Bool
    }

    private static let edgeMargin: CGFloat = 6

    // 事件回调读这些值；回调也跑在主线程 runloop 上
    private var screens: [Screen] = []
    private var target: Screen?
    private var bottom = true
    private var enabled = false
    private var autoSnap = false
    private var snapping = false
    private var snapFailures = 0
    private var nextSnapAt: CFAbsoluteTime = 0
    private var patrolTimer: Timer?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    private var active: Bool { enabled && bottom && screens.count >= 2 && target != nil }

    /// 启动和配置变了时调
    func apply(enabled on: Bool, autoSnap snap: Bool) {
        autoSnap = snap
        guard on != enabled else { return }
        enabled = on
        on ? start() : stop()
    }

    private func start() {
        refreshScreens()
        refreshDock()
        let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter, dn = DistributedNotificationCenter.default()
        observers = [
            (nc, nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshScreens() }
            }),
            (ws, ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshScreens(); self?.ensureTap() }
            }),
            (dn, dn.addObserver(forName: NSNotification.Name("com.apple.dock.prefchanged"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDock() }
            }),
        ]
        // 每 2 秒看一眼：权限有没有、监听有没有被系统关掉
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureTap(); self?.refreshDock() }
        }
        // 每 0.7 秒看 Dock 在不在目标屏（只在开了「自动拉回」时读）
        patrolTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.patrol() }
        }
        ensureTap()
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        patrolTimer?.invalidate(); patrolTimer = nil
        for (c, o) in observers { c.removeObserver(o) }
        observers = []
        removeTap()
    }

    private func refreshDock() {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        let raw = CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String
        bottom = (raw ?? "bottom") == "bottom"
    }

    private func refreshScreens() {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { screens = []; target = nil; return }
        screens = ids.prefix(Int(count)).map { Screen(id: $0, bounds: CGDisplayBounds($0), builtin: CGDisplayIsBuiltin($0) != 0) }
        target = screens.first { $0.builtin } ?? screens.first { $0.id == CGMainDisplayID() } ?? screens.first
    }

    // MARK: 事件监听

    private func ensureTap() {
        guard AXIsProcessTrusted() else { removeTap(); return }
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let mask: CGEventMask = [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            .reduce(0) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<DockLockFeature>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated { me.handle(type, event) }
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0) else { return }   // 2 秒后再试
        tap = t
        tapSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
    }

    /// 热路径：只做坐标比较和赋值，不读文件、不调辅助功能
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard active, !snapping, let target else { return Unmanaged.passUnretained(event) }
        let p = event.location
        guard let scr = screens.first(where: { $0.bounds.contains(p) }), scr.id != target.id else {
            return Unmanaged.passUnretained(event)
        }
        let limit = scr.bounds.maxY - Self.edgeMargin
        guard p.y > limit else { return Unmanaged.passUnretained(event) }
        let below = CGPoint(x: p.x, y: scr.bounds.maxY + 2)
        if screens.contains(where: { $0.bounds.contains(below) }) { return Unmanaged.passUnretained(event) }
        event.location = CGPoint(x: p.x, y: limit)
        event.setIntegerValueField(.mouseEventDeltaY, value: 0)
        return Unmanaged.passUnretained(event)
    }

    // MARK: 自动拉回

    /// Dock 跑到别的屏了：鼠标静止 0.5 秒后，把光标挪到目标屏底边、合成一串鼠标移动把 Dock 叫回来，再放回原处。
    /// 失败会退避：立即、立即、2 秒、5 秒，之后每 15 秒
    private func patrol() {
        guard autoSnap, active, tap != nil, !snapping else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now >= nextSnapAt, let target, let f = Self.dockFrame(), !f.isEmpty else { return }
        guard let on = screens.first(where: { $0.bounds.contains(CGPoint(x: f.midX, y: f.midY)) }) else { return }
        if on.id == target.id { snapFailures = 0; return }
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) >= 0.5 else { return }
        snapFailures += 1
        let backoff: [Double] = [0, 0, 2, 5]
        nextSnapAt = now + (snapFailures <= backoff.count ? backoff[snapFailures - 1] : 15)
        snapBack(to: target.bounds)
    }

    private func snapBack(to b: CGRect) {
        snapping = true
        let saved = CGEvent(source: nil)?.location
        let lure = CGPoint(x: b.midX, y: b.maxY - 1)
        CGWarpMouseCursorPosition(lure)
        CGAssociateMouseAndMouseCursorPosition(1)
        // 瞬移不产生鼠标事件，Dock 看的是事件流，所以要在底边合成一串 mouseMoved
        let src = CGEventSource(stateID: .hidSystemState)
        var ticks = 0
        Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] t in
            ticks += 1
            let jitter = CGPoint(x: lure.x + (ticks % 2 == 0 ? 3 : -3), y: lure.y)
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: jitter, mouseButton: .left)?.post(tap: .cghidEventTap)
            guard ticks >= 13 else { return }
            t.invalidate()
            if let saved { CGWarpMouseCursorPosition(saved) }
            CGAssociateMouseAndMouseCursorPosition(1)
            MainActor.assumeIsolated { self?.snapping = false }
        }
    }

    /// 用辅助功能读 Dock 的位置（Dock 进程里那个列表）
    private static func dockFrame() -> CGRect? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &ref) == .success,
              let children = ref as? [AXUIElement] else { return nil }
        for child in children {
            var role: CFTypeRef?, pos: CFTypeRef?, size: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success,
                  (role as? String) == (kAXListRole as String),
                  AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &pos) == .success,
                  AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &size) == .success,
                  let pos, let size else { continue }
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(pos as! AXValue, .cgPoint, &p)
            AXValueGetValue(size as! AXValue, .cgSize, &s)
            return CGRect(origin: p, size: s)
        }
        return nil
    }
}
