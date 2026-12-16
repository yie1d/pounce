import AppKit
import Carbon
import PounceCore

/// 一次截图：每块屏幕一个全屏遮罩。框选只在一块屏幕里（和微信、Snipaste 一样）。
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
    }

    /// 在某块屏幕上开始框选：别的屏幕清掉选框
    func activate(_ v: OverlayView) {
        for o in overlays where o.view !== v { o.view.reset() }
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

/// 盖住一块屏幕的透明窗口：在菜单栏之上，不抢前台 app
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

/// 冻住的画面 + 变暗 + 选框 + 标注 + 工具栏
@MainActor
final class OverlayView: NSView, NSTextFieldDelegate {
    let shot: ScreenShot
    let windows: [CGRect]
    unowned let session: CaptureSession
    var screenSize: CGSize { bounds.size }

    // 选框
    var sel: CGRect?
    var selected = false              // 松手后定下来，出工具栏
    var hover: CGRect?
    var mouse: CGPoint = .zero

    // 标注
    var annotations: [Annotation] = []
    var undoStack: [[Annotation]] = []
    var redoStack: [[Annotation]] = []
    var tool: Annotation.Kind?
    var color: RGBA = .red
    var sizeLevel = 1                 // 0 细 1 中 2 粗
    var draft: Annotation?
    var picked: Int?                  // 选中的标注
    var nextNumber = 1
    var textField: NSTextField?
    var textOrigin: CGPoint = .zero
    var escArmed = false

    enum Drag {
        case none
        case newSel(CGPoint)
        case moveSel(CGPoint, CGRect)
        case resize(Int, CGRect)       // 第几个把手，原来的框
        case draw
        case moveAnn(Int, CGPoint, Annotation, Bool)   // 第几个、起点、原来的样子、记过撤销没有
    }
    var drag: Drag = .none

    let toolbar = CaptureToolbar()

    init(shot: ScreenShot, windows: [CGRect], session: CaptureSession) {
        self.shot = shot; self.windows = windows; self.session = session
        super.init(frame: .zero)
        toolbar.owner = self
        toolbar.isHidden = true
        addSubview(toolbar)
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    func reset() {
        commitText()
        sel = nil; selected = false; annotations = []; undoStack = []; redoStack = []
        draft = nil; picked = nil; tool = nil; nextNumber = 1
        toolbar.isHidden = true
        needsDisplay = true
    }

    var lineWidth: CGFloat { [2, 4, 7][sizeLevel] }
    var fontSize: CGFloat { [14, 20, 28][sizeLevel] }
    var numberRadius: CGFloat { [10, 13, 17][sizeLevel] }

    // MARK: 画

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.draw(shot.image, in: bounds)
        // 选框外面变暗
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addRect(bounds)
        if let s = sel { ctx.addRect(s) }
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if sel == nil, let h = hover {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(h.insetBy(dx: 1.5, dy: 1.5))
        }
        if let s = sel {
            ctx.saveGState()
            ctx.clip(to: s)
            ScreenshotRenderer.draw(annotations + (draft.map { [$0] } ?? []), in: ctx, base: shot.image, screenSize: screenSize)
            ctx.restoreGState()
            if let i = picked, annotations.indices.contains(i) {
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(1)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.stroke(annotations[i].bounds)
                ctx.setLineDash(phase: 0, lengths: [])
            }
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(s)
            if annotations.isEmpty, selected {
                ctx.setFillColor(NSColor.white.cgColor)
                for h in handles(s) { ctx.fill(h); ctx.stroke(h) }
            }
            drawSizeLabel(s)
        }
        if !selected { drawMagnifier(ctx) }
        if escArmed { drawHint("有标注，再按一次 Esc 放弃") }
    }

    func drawSizeLabel(_ s: CGRect) {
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

    func drawHint(_ t: String) {
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.white]
        let size = (t as NSString).size(withAttributes: attr)
        let bg = CGRect(x: bounds.midX - size.width / 2 - 14, y: bounds.minY + 80, width: size.width + 28, height: size.height + 14)
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).fill()
        (t as NSString).draw(at: CGPoint(x: bg.minX + 14, y: bg.minY + 7), withAttributes: attr)
    }

    /// 放大镜：鼠标附近 15×15 个像素，放大 8 倍，下面写坐标
    func drawMagnifier(_ ctx: CGContext) {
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
        let c = CGRect(x: box.minX + (n - 1) / 2 * zoom, y: box.minY + (n - 1) / 2 * zoom, width: zoom, height: zoom)
        ctx.stroke(c)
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

    /// 8 个把手：四角 + 四边中点
    func handles(_ s: CGRect) -> [CGRect] {
        let pts = [CGPoint(x: s.minX, y: s.minY), CGPoint(x: s.midX, y: s.minY), CGPoint(x: s.maxX, y: s.minY), CGPoint(x: s.maxX, y: s.midY),
                   CGPoint(x: s.maxX, y: s.maxY), CGPoint(x: s.midX, y: s.maxY), CGPoint(x: s.minX, y: s.maxY), CGPoint(x: s.minX, y: s.midY)]
        return pts.map { CGRect(x: $0.x - 4, y: $0.y - 4, width: 8, height: 8) }
    }

    // MARK: 鼠标

    func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    func clampToBounds(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), bounds.maxX), y: min(max(p.y, 0), bounds.maxY)) }

    override func mouseMoved(with e: NSEvent) {
        mouse = point(e)
        if sel == nil { hover = windows.first { $0.contains(mouse) } }
        needsDisplay = true
    }

    override func mouseDown(with e: NSEvent) {
        let p = point(e)
        mouse = p
        escArmed = false
        session.activate(self)
        if textField != nil { commitText(); return }
        guard selected, let s = sel else { drag = .newSel(p); return }
        if let t = tool, s.contains(p) {
            switch t {
            case .text: beginText(at: p)
            case .number:
                push()
                annotations.append(Annotation(kind: .number, points: [p], color: color, size: numberRadius, text: "\(nextNumber)"))
                nextNumber += 1
                needsDisplay = true
            default:
                draft = Annotation(kind: t, points: [p], color: color, size: lineWidth)
                drag = .draw
            }
            return
        }
        if annotations.isEmpty, let h = handles(s).firstIndex(where: { $0.insetBy(dx: -4, dy: -4).contains(p) }) {
            drag = .resize(h, s); return
        }
        if tool == nil, let i = annotations.lastIndex(where: { $0.bounds.contains(p) }) {
            picked = i
            drag = .moveAnn(i, p, annotations[i], false)
            needsDisplay = true
            return
        }
        picked = nil
        if annotations.isEmpty {
            if s.contains(p) { drag = .moveSel(p, s) } else { drag = .newSel(p); selected = false; sel = nil; toolbar.isHidden = true }
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = clampToBounds(point(e))
        mouse = p
        switch drag {
        case .newSel(let a):
            sel = CGRect(x: min(a.x, p.x), y: min(a.y, p.y), width: abs(a.x - p.x), height: abs(a.y - p.y))
            hover = nil
        case .moveSel(let a, let r):
            var n = r.offsetBy(dx: p.x - a.x, dy: p.y - a.y)
            n.origin.x = min(max(n.minX, 0), bounds.maxX - n.width)
            n.origin.y = min(max(n.minY, 0), bounds.maxY - n.height)
            sel = n
        case .resize(let h, let r):
            sel = resized(r, handle: h, to: p)
        case .draw:
            guard var d = draft, let s = sel else { break }
            let q = CGPoint(x: min(max(p.x, s.minX), s.maxX), y: min(max(p.y, s.minY), s.maxY))
            switch d.kind {
            case .pen, .highlight: d.points.append(q)
            default: d.points = [d.points[0], q]
            }
            draft = d
        case .moveAnn(let i, let a, let orig, let recorded):
            if !recorded { push(); drag = .moveAnn(i, a, orig, true) }
            if annotations.indices.contains(i) { annotations[i] = orig.moved(by: CGVector(dx: p.x - a.x, dy: p.y - a.y)) }
        case .none: break
        }
        if case .draw = drag {} else { placeToolbar() }
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        switch drag {
        case .newSel:
            if let s = sel, s.width >= 4, s.height >= 4 {} else { sel = hover ?? bounds }   // 点一下：框住窗口，没有窗口就整屏
            selected = true
            hover = nil
            placeToolbar()
        case .draw:
            if let d = draft, !d.isEmpty { push(); annotations.append(d) }
            draft = nil
        default: break
        }
        drag = .none
        toolbar.refresh()
        needsDisplay = true
    }

    override func rightMouseDown(with e: NSEvent) {
        // 右键：有选框就重新框；没有就退出（照 Snipaste）
        if sel != nil && annotations.isEmpty { reset() } else if sel == nil { session.end() }
    }

    func resized(_ r: CGRect, handle h: Int, to p: CGPoint) -> CGRect {
        var x0 = r.minX, y0 = r.minY, x1 = r.maxX, y1 = r.maxY
        switch h {
        case 0: x0 = p.x; y0 = p.y
        case 1: y0 = p.y
        case 2: x1 = p.x; y0 = p.y
        case 3: x1 = p.x
        case 4: x1 = p.x; y1 = p.y
        case 5: y1 = p.y
        case 6: x0 = p.x; y1 = p.y
        default: x0 = p.x
        }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: max(4, abs(x1 - x0)), height: max(4, abs(y1 - y0)))
    }

    // MARK: 工具栏

    func placeToolbar() {
        guard selected, let s = sel else { toolbar.isHidden = true; return }
        toolbar.isHidden = false
        toolbar.refresh()
        let size = toolbar.fittingSize
        var o = CGPoint(x: s.maxX - size.width, y: s.minY - size.height - 8)
        if o.y < bounds.minY + 4 { o.y = s.maxY + 8 }                         // 下面放不下放上面
        if o.y + size.height > bounds.maxY - 4 { o.y = s.minY + 8 }           // 上面也放不下放框里
        o.x = min(max(o.x, bounds.minX + 4), bounds.maxX - size.width - 4)
        toolbar.frame = CGRect(origin: o, size: size)
    }

    func choose(tool t: Annotation.Kind?) {
        commitText()
        tool = (tool == t) ? nil : t
        picked = nil
        toolbar.refresh()
        needsDisplay = true
    }

    func choose(color c: RGBA) {
        color = c
        if let i = picked, annotations.indices.contains(i) { push(); annotations[i].color = c }
        textField?.textColor = NSColor(cgColor: c.cg)
        toolbar.refresh()
        needsDisplay = true
    }

    func choose(size l: Int) {
        sizeLevel = l
        if let i = picked, annotations.indices.contains(i) {
            push()
            switch annotations[i].kind {
            case .text: annotations[i].size = fontSize
            case .number: annotations[i].size = numberRadius
            default: annotations[i].size = lineWidth
            }
        }
        textField?.font = NSFont(name: "PingFangSC-Semibold", size: fontSize) ?? .boldSystemFont(ofSize: fontSize)
        toolbar.refresh()
        needsDisplay = true
    }

    // MARK: 文字

    func beginText(at p: CGPoint) {
        let f = NSTextField(string: "")
        f.font = NSFont(name: "PingFangSC-Semibold", size: fontSize) ?? .boldSystemFont(ofSize: fontSize)
        f.textColor = NSColor(cgColor: color.cg)
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.delegate = self
        f.placeholderString = "输入文字"
        let h = fontSize * 1.3 + 4
        f.frame = CGRect(x: p.x, y: p.y - h / 2, width: max(160, (sel?.maxX ?? p.x + 160) - p.x), height: h)
        addSubview(f)
        window?.makeFirstResponder(f)
        textField = f
        textOrigin = CGPoint(x: p.x + 2, y: p.y - h / 2 + 2)
    }

    func commitText() {
        guard let f = textField else { return }
        textField = nil
        let t = f.stringValue
        f.removeFromSuperview()
        window?.makeFirstResponder(self)
        let a = Annotation(kind: .text, points: [textOrigin], color: color, size: fontSize, text: t)
        if !a.isEmpty { push(); annotations.append(a) }
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { commitText(); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            textField?.removeFromSuperview(); textField = nil
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    // MARK: 撤销

    func push() { undoStack.append(annotations); redoStack = []; toolbar.refresh() }

    @objc func undo(_ sender: Any?) {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(annotations)
        annotations = last
        picked = nil
        toolbar.refresh()
        needsDisplay = true
    }

    @objc func redo(_ sender: Any?) {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        annotations = next
        picked = nil
        toolbar.refresh()
        needsDisplay = true
    }

    // MARK: 按键

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if textField != nil { return super.performKeyEquivalent(with: e) }
        return handleKey(e) || super.performKeyEquivalent(with: e)
    }

    override func keyDown(with e: NSEvent) {
        if !handleKey(e) { super.keyDown(with: e) }
    }

    @objc func copy(_ sender: Any?) { finish(.copy) }

    func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(e.keyCode)
        if code != kVK_Escape { escArmed = false }
        switch (code, mods) {
        case (kVK_Escape, _):
            if picked != nil { picked = nil; needsDisplay = true; return true }
            if tool != nil { choose(tool: nil); return true }
            if !annotations.isEmpty && !escArmed { escArmed = true; needsDisplay = true; return true }
            session.end(); return true
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []), (kVK_ANSI_C, [.command]):
            finish(.copy); return true
        case (kVK_ANSI_S, [.command]): finish(.save); return true
        case (kVK_ANSI_Z, [.command]): undo(nil); return true
        case (kVK_ANSI_Z, [.command, .shift]): redo(nil); return true
        case (kVK_Delete, []), (kVK_ForwardDelete, []):
            if let i = picked, annotations.indices.contains(i) { push(); annotations.remove(at: i); picked = nil; needsDisplay = true }
            return true
        case (kVK_LeftArrow, _), (kVK_RightArrow, _), (kVK_UpArrow, _), (kVK_DownArrow, _):
            nudge(code, step: mods.contains(.shift) ? 10 : 1); return true
        default: return false
        }
    }

    /// 方向键挪框（还没标注时）或挪选中的标注
    func nudge(_ code: Int, step: CGFloat) {
        var d = CGVector.zero
        switch code {
        case kVK_LeftArrow: d.dx = -step
        case kVK_RightArrow: d.dx = step
        case kVK_UpArrow: d.dy = step
        default: d.dy = -step
        }
        if let i = picked, annotations.indices.contains(i) {
            push(); annotations[i] = annotations[i].moved(by: d)
        } else if let s = sel, annotations.isEmpty {
            var n = s.offsetBy(dx: d.dx, dy: d.dy)
            n.origin.x = min(max(n.minX, 0), bounds.maxX - n.width)
            n.origin.y = min(max(n.minY, 0), bounds.maxY - n.height)
            sel = n
            placeToolbar()
        }
        needsDisplay = true
    }

    // MARK: 出图

    enum Finish { case copy, save, pin, ocr, translate }

    func finish(_ how: Finish) {
        commitText()
        guard let s = sel?.integral, s.width >= 1, s.height >= 1 else { session.end(); return }
        let withMarks = ScreenshotRenderer.render(base: shot.image, screenSize: screenSize, rect: s, annotations: annotations)
        let plain = (how == .ocr || how == .translate) ? ScreenshotRenderer.render(base: shot.image, screenSize: screenSize, rect: s, annotations: []) : nil
        let global = s.offsetBy(dx: shot.screen.frame.minX, dy: shot.screen.frame.minY)
        let feature = session.feature
        session.end()
        switch how {
        case .copy: if let i = withMarks { feature.copy(i) }
        case .save: if let i = withMarks { feature.save(i) }
        case .pin: if let i = withMarks { feature.pin(i, frame: global) }
        case .ocr: if let i = plain { feature.recognize(i, translate: false) }
        case .translate: if let i = plain { feature.recognize(i, translate: true) }
        }
    }
}

/// 框旁边的工具栏：标注工具 | 颜色 | 粗细 | 撤销 识字 翻译 钉住 保存 关闭 复制
@MainActor
final class CaptureToolbar: NSVisualEffectView {
    weak var owner: OverlayView?
    private var toolButtons: [(Annotation.Kind, NSButton)] = []
    private var colorButtons: [(RGBA, NSButton)] = []
    private var sizeButtons: [NSButton] = []
    private var undoButton: NSButton!
    private let stack = NSStackView()

    static let tools: [(Annotation.Kind, String, String)] = [
        (.rect, "rectangle", "方框"), (.arrow, "arrow.up.right", "箭头"), (.pen, "scribble", "画笔"),
        (.highlight, "highlighter", "高亮"), (.mosaic, "checkerboard.rectangle", "马赛克"),
        (.text, "textformat", "文字"), (.number, "1.circle", "序号"),
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 9
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for (k, sym, tip) in Self.tools {
            let b = button(sym, tip) { [weak self] in self?.owner?.choose(tool: k) }
            toolButtons.append((k, b))
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(separator())
        for c in RGBA.palette {
            let b = NSButton(title: "", target: nil, action: nil)
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.backgroundColor = c.cg
            b.layer?.cornerRadius = 7
            b.layer?.borderColor = NSColor.white.cgColor
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 14).isActive = true
            b.heightAnchor.constraint(equalToConstant: 14).isActive = true
            bind(b) { [weak self] in self?.owner?.choose(color: c) }
            colorButtons.append((c, b))
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(separator())
        for (i, pt) in [CGFloat(5), 8, 12].enumerated() {
            let b = button("circle.fill", ["细", "中", "粗"][i], pointSize: pt) { [weak self] in self?.owner?.choose(size: i) }
            sizeButtons.append(b)
            stack.addArrangedSubview(b)
        }
        stack.addArrangedSubview(separator())
        undoButton = button("arrow.uturn.backward", "撤销 ⌘Z") { [weak self] in self?.owner?.undo(nil) }
        stack.addArrangedSubview(undoButton)
        stack.addArrangedSubview(button("text.viewfinder", "识字（复制里面的字）") { [weak self] in self?.owner?.finish(.ocr) })
        stack.addArrangedSubview(button("character.bubble", "识字并翻译") { [weak self] in self?.owner?.finish(.translate) })
        stack.addArrangedSubview(button("pin", "钉在屏幕上") { [weak self] in self?.owner?.finish(.pin) })
        stack.addArrangedSubview(button("square.and.arrow.down", "保存 ⌘S") { [weak self] in self?.owner?.finish(.save) })
        stack.addArrangedSubview(button("xmark", "放弃 Esc") { [weak self] in self?.owner?.session.end() })
        let ok = button("checkmark", "复制 ↩") { [weak self] in self?.owner?.finish(.copy) }
        ok.contentTintColor = .systemGreen
        stack.addArrangedSubview(ok)
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() {
        guard let o = owner else { return }
        for (k, b) in toolButtons {
            b.contentTintColor = o.tool == k ? .controlAccentColor : .white
            b.layer?.backgroundColor = o.tool == k ? NSColor.white.withAlphaComponent(0.15).cgColor : nil
        }
        for (c, b) in colorButtons { b.layer?.borderWidth = o.color == c ? 2 : 0.5 }
        for (i, b) in sizeButtons.enumerated() { b.contentTintColor = o.sizeLevel == i ? .controlAccentColor : .white }
        undoButton.isEnabled = !o.undoStack.isEmpty
    }

    private var actions: [ObjectIdentifier: () -> Void] = [:]

    private func bind(_ b: NSButton, _ f: @escaping () -> Void) {
        actions[ObjectIdentifier(b)] = f
        b.target = self
        b.action = #selector(tapped(_:))
    }

    @objc private func tapped(_ b: NSButton) { actions[ObjectIdentifier(b)]?() }

    private func button(_ symbol: String, _ tip: String, pointSize: CGFloat = 15, _ f: @escaping () -> Void) -> NSButton {
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
        let b = NSButton(image: img ?? NSImage(), target: nil, action: nil)
        b.isBordered = false
        b.toolTip = tip
        b.contentTintColor = .white
        b.wantsLayer = true
        b.layer?.cornerRadius = 5
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 28).isActive = true
        bind(b, f)
        return b
    }

    private func separator() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return v
    }
}
