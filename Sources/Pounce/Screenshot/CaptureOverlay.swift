import AppKit
import Carbon
import PounceCore

/// 一次框选：每块屏幕一个全屏遮罩，画面是按下热键那一刻冻住的。框完松手：复制，再原地出预览卡片（照 Shottr）。
@MainActor
final class CaptureSession {
    unowned let feature: ScreenshotFeature
    private var overlays: [OverlayWindow] = []
    private var ended = false

    init(shots: [ScreenShot], windows: [CGRect], feature: ScreenshotFeature) {
        self.feature = feature
        overlays = shots.map { OverlayWindow(shot: $0, windows: windows, session: self) }
    }

    func show() {
        for o in overlays { o.orderFrontRegardless() }
        let mouse = NSEvent.mouseLocation
        let first = overlays.first { NSMouseInRect(mouse, $0.frame, false) } ?? overlays.first
        first?.makeKey()
        first.map { $0.makeFirstResponder($0.view) }
        for o in overlays { o.view.mouse = o.view.convert(o.convertPoint(fromScreen: mouse), from: nil); o.view.needsDisplay = true }
    }

    /// 鼠标进了某块屏幕：别的屏幕清掉选框
    func activate(_ v: OverlayView) {
        for o in overlays where o.view !== v { o.view.clear() }
        if let w = v.window, !w.isKeyWindow { w.makeKey(); w.makeFirstResponder(v) }
    }

    func end() {
        guard !ended else { return }
        ended = true
        for o in overlays { o.orderOut(nil) }
        overlays = []
        feature.sessionEnded()
    }
}

/// 盖住一块屏幕的窗口：在菜单栏之上，不抢前台 app
final class OverlayWindow: NSPanel {
    let view: OverlayView

    @MainActor
    init(shot: ScreenShot, windows: [CGRect], session: CaptureSession) {
        let frame = shot.screen.frame
        // 换成这块屏幕里的坐标
        let local = windows.compactMap { r -> CGRect? in
            let l = r.offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(CGRect(origin: .zero, size: frame.size))
            return l.isNull || l.width < 40 || l.height < 40 ? nil : l
        }
        view = OverlayView(shot: shot, windows: local, session: session)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        setFrame(frame, display: false)
        level = .screenSaver
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        view.frame = NSRect(origin: .zero, size: frame.size)
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 冻住的画面 + 十字线 + 放大镜 + 选框。
/// 拖动框一块；单击取鼠标下的窗口（没有窗口就整屏）；空格切到「选窗口」模式；
/// 方向键挪鼠标（⇧ 一次 10 点）；拖的时候按住 ⇧ 是正方形；L 开关放大镜；Esc / 右键退出。
@MainActor
final class OverlayView: NSView {
    let shot: ScreenShot
    let windows: [CGRect]
    unowned let session: CaptureSession
    var screenSize: CGSize { bounds.size }

    var mouse: CGPoint = .zero
    private var anchor: CGPoint?          // 按下的点
    private var pressed = false           // 真在这里按下过（菜单里点「截图」松手的那一下不算）
    private var sel: CGRect?
    private var windowMode = false
    private var lens = true
    private var square = false

    init(shot: ScreenShot, windows: [CGRect], session: CaptureSession) {
        self.shot = shot; self.windows = windows; self.session = session
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    func clear() {
        anchor = nil; sel = nil
        needsDisplay = true
    }

    private var hoverWindow: CGRect? { windows.first { $0.contains(mouse) } }

    // MARK: 画

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.draw(shot.image, in: bounds)

        let hole: CGRect? = sel ?? (windowMode ? hoverWindow : nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(hole == nil ? 0.18 : 0.42).cgColor)
        ctx.addRect(bounds)
        if let h = hole { ctx.addRect(h) }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if let s = sel {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(s)
            drawSizeLabel(s)
        } else if windowMode, let h = hoverWindow {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(h.insetBy(dx: 1.5, dy: 1.5))
        } else if !windowMode {
            drawHairlines(ctx)
        }
        if lens { drawMagnifier(ctx) }
        if windowMode, sel == nil { drawHint("选窗口：单击选中，空格切回框选") }
    }

    /// 十字线：横竖贯穿整块屏幕
    private func drawHairlines(_ ctx: CGContext) {
        let x = mouse.x.rounded() + 0.5, y = mouse.y.rounded() + 0.5
        ctx.saveGState()
        ctx.setLineWidth(1)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: bounds.maxX, y: y))
        ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: bounds.maxY))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSizeLabel(_ s: CGRect) {
        let scale = shot.screen.backingScaleFactor
        let t = "\(Int(s.width * scale)) × \(Int(s.height * scale))"
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white]
        let size = (t as NSString).size(withAttributes: attr)
        var p = CGPoint(x: s.minX, y: s.maxY + 4)
        if p.y + size.height + 4 > bounds.maxY { p.y = s.maxY - size.height - 6; p.x += 4 }
        let bg = CGRect(x: p.x, y: p.y, width: size.width + 10, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        (t as NSString).draw(at: CGPoint(x: p.x + 5, y: p.y + 2), withAttributes: attr)
    }

    private func drawHint(_ t: String) {
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.white]
        let size = (t as NSString).size(withAttributes: attr)
        let bg = CGRect(x: bounds.midX - size.width / 2 - 14, y: bounds.minY + 80, width: size.width + 28, height: size.height + 14)
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).fill()
        (t as NSString).draw(at: CGPoint(x: bg.minX + 14, y: bg.minY + 7), withAttributes: attr)
    }

    /// 放大镜：鼠标附近 15×15 个像素，放大 8 倍，下面写坐标
    private func drawMagnifier(_ ctx: CGContext) {
        let scale = shot.screen.backingScaleFactor
        let n: CGFloat = 15, zoom: CGFloat = 8
        let side = n * zoom
        let px = CGRect(x: (mouse.x * scale).rounded() - (n - 1) / 2, y: ((screenSize.height - mouse.y) * scale).rounded() - (n - 1) / 2, width: n, height: n)
        guard let piece = shot.image.cropping(to: px) else { return }
        var o = CGPoint(x: mouse.x + 24, y: mouse.y - side - 44)
        if o.x + side > bounds.maxX { o.x = mouse.x - side - 24 }
        if o.y < bounds.minY { o.y = mouse.y + 24 }
        let box = CGRect(x: o.x, y: o.y + 22, width: side, height: side)
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.draw(piece, in: box)
        ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: box.minX + (n - 1) / 2 * zoom, y: box.minY + (n - 1) / 2 * zoom, width: zoom, height: zoom))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(2)
        ctx.stroke(box)
        ctx.restoreGState()
        let t = "\(Int(mouse.x * scale)), \(Int((screenSize.height - mouse.y) * scale))"
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white]
        let bg = CGRect(x: box.minX, y: o.y, width: side, height: 20)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        let size = (t as NSString).size(withAttributes: attr)
        (t as NSString).draw(at: CGPoint(x: bg.midX - size.width / 2, y: bg.minY + 3), withAttributes: attr)
    }

    // MARK: 鼠标

    private func point(_ e: NSEvent) -> CGPoint { clamp(convert(e.locationInWindow, from: nil)) }
    private func clamp(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), bounds.maxX), y: min(max(p.y, 0), bounds.maxY)) }

    override func mouseEntered(with e: NSEvent) { session.activate(self); mouse = point(e); needsDisplay = true }

    override func mouseMoved(with e: NSEvent) {
        mouse = point(e)
        needsDisplay = true
    }

    override func mouseDown(with e: NSEvent) {
        session.activate(self)
        pressed = true
        mouse = point(e)
        anchor = windowMode ? nil : mouse
        sel = nil
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        mouse = point(e)
        square = e.modifierFlags.contains(.shift)
        updateSel()
    }

    override func mouseUp(with e: NSEvent) {
        guard pressed else { return }
        pressed = false
        mouse = point(e)
        if let s = sel, s.width >= 4, s.height >= 4 {
            done(s)
        } else {
            done(hoverWindow ?? bounds)          // 单击：鼠标下的窗口，没有就整屏
        }
    }

    override func rightMouseDown(with e: NSEvent) { session.end() }

    private func updateSel() {
        guard let a = anchor else { return }
        var w = abs(mouse.x - a.x), h = abs(mouse.y - a.y)
        if square { w = min(w, h); h = w }
        let x = mouse.x < a.x ? a.x - w : a.x
        let y = mouse.y < a.y ? a.y - h : a.y
        sel = CGRect(x: x, y: y, width: w, height: h)
        needsDisplay = true
    }

    private func done(_ r: CGRect) {
        let s = r.integral.intersection(bounds)
        guard s.width >= 1, s.height >= 1,
              let img = ScreenshotRenderer.render(base: shot.image, screenSize: screenSize, rect: s, annotations: []) else { session.end(); return }
        let global = s.offsetBy(dx: shot.screen.frame.minX, dy: shot.screen.frame.minY)
        let feature = session.feature
        let scale = shot.screen.backingScaleFactor
        session.end()
        feature.captured(image: img, scale: scale, frame: global)
    }

    // MARK: 按键

    override func keyDown(with e: NSEvent) {
        let code = Int(e.keyCode)
        let shift = e.modifierFlags.contains(.shift)
        switch code {
        case kVK_Escape: session.end()
        case kVK_Space:
            windowMode.toggle()
            anchor = nil; sel = nil
            needsDisplay = true
        case kVK_ANSI_L: lens.toggle(); needsDisplay = true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let s = sel, s.width >= 4, s.height >= 4 { done(s) }
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            let step: CGFloat = shift ? 10 : 1
            var d = CGVector.zero
            switch code {
            case kVK_LeftArrow: d.dx = -step
            case kVK_RightArrow: d.dx = step
            case kVK_UpArrow: d.dy = step
            default: d.dy = -step
            }
            nudgeMouse(d)
        default: super.keyDown(with: e)
        }
    }

    override func flagsChanged(with e: NSEvent) {
        square = e.modifierFlags.contains(.shift)
        if anchor != nil { updateSel() }
    }

    /// 方向键挪鼠标：真的把光标挪过去（全局坐标左上角原点）
    private func nudgeMouse(_ d: CGVector) {
        mouse = clamp(CGPoint(x: mouse.x + d.dx, y: mouse.y + d.dy))
        guard let w = window else { return }
        let g = w.convertPoint(toScreen: convert(mouse, to: nil))
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: g.x, y: primaryH - g.y))
        CGAssociateMouseAndMouseCursorPosition(1)
        if anchor != nil, NSEvent.pressedMouseButtons & 1 == 1 { updateSel() }
        needsDisplay = true
    }
}
