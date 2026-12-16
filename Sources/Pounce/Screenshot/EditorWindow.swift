import AppKit
import Carbon
import PounceCore

/// 截图编辑窗口（照 Shottr）：框完直接打开，里面是框出来的那一块。
/// 顶栏左边 复制 / 保存 / 钉住，中间是工具，右边 识字 / 翻译 / 撤销 / 重做。
/// 选中标注或用画图工具时，右上角浮出颜色和粗细。复制、保存、钉住以后窗口自动收起。
@MainActor
final class EditorController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let canvas: EditorCanvas
    private let scroll: NSScrollView
    private let bar: EditorToolbar
    private let props: EditorProps
    /// 截图前在前台的 app：窗口收起后把前台还给它
    private var previous: NSRunningApplication?
    unowned let feature: ScreenshotFeature

    static let barHeight: CGFloat = 44
    static let minWidth: CGFloat = 600

    /// frame：这块图在屏幕上原来的位置（全局点坐标），钉住时放回去
    init(image: CGImage, scale: CGFloat, frame: CGRect, feature: ScreenshotFeature) {
        self.feature = feature
        canvas = EditorCanvas(image: image, scale: scale, frame: frame)
        bar = EditorToolbar()
        props = EditorProps()
        scroll = NSScrollView()
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        canvas.controller = self
        bar.owner = canvas
        props.owner = canvas

        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: Self.minWidth, height: Self.barHeight + 60)

        let root = NSView()
        root.wantsLayer = true
        window.contentView = root

        let clip = CenteringClipView()
        scroll.contentView = clip
        scroll.documentView = canvas
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.1
        scroll.maxMagnification = 16
        scroll.backgroundColor = NSColor(white: 0.16, alpha: 1)
        scroll.drawsBackground = true
        scroll.borderType = .noBorder

        for v in [scroll, bar, props] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            props.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            props.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
        ])
        refresh()
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previous = front }
        sizeToFit()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }

    /// 照 Shottr：图按原大小放回截图的位置，看上去就是钉在原地；顶栏在图的上面（占标题栏）。
    /// 放不下才缩小、挪进屏幕里。
    private func sizeToFit() {
        let m = EditorCanvas.margin
        let size = NSSize(width: canvas.imageSize.width + m * 2, height: canvas.imageSize.height + m * 2)
        let mid = NSPoint(x: canvas.screenFrame.midX, y: canvas.screenFrame.midY)
        let screen = NSScreen.screens.first { NSMouseInRect(mid, $0.frame, false) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let fit = min(1, vf.width / size.width, (vf.height - Self.barHeight) / size.height)
        let shown = NSSize(width: size.width * fit, height: size.height * fit)
        let content = NSSize(width: max(Self.minWidth, shown.width), height: max(60, shown.height) + Self.barHeight)
        let inset = (content.width - shown.width) / 2                 // 图比顶栏窄时左右留的空
        var o = NSPoint(x: canvas.screenFrame.minX - inset - m * fit, y: canvas.screenFrame.minY - m * fit)
        o.x = min(max(o.x, vf.minX), vf.maxX - content.width)
        o.y = min(max(o.y, vf.minY), vf.maxY - content.height)
        window.setFrame(window.frameRect(forContentRect: NSRect(origin: o, size: content)), display: false)
        scroll.magnification = fit
        window.title = canvas.title
    }

    func refresh() {
        bar.refresh()
        props.refresh()
        props.isHidden = !(canvas.tool != nil || canvas.picked != nil)
        window.title = canvas.title
    }

    // MARK: 缩放

    func zoom(by f: CGFloat) {
        let c = scroll.contentView.bounds
        scroll.setMagnification(min(max(scroll.magnification * f, scroll.minMagnification), scroll.maxMagnification),
                                centeredAt: NSPoint(x: c.midX, y: c.midY))
    }

    func zoomActual() {
        let c = scroll.contentView.bounds
        scroll.setMagnification(1, centeredAt: NSPoint(x: c.midX, y: c.midY))
    }

    // MARK: 关

    /// 收起窗口
    func hide() {
        window.orderOut(nil)
        if NSApp.isActive, let p = previous, !p.isTerminated { p.activate() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        canvas.commitText()
        hide()
        return false
    }
}

/// 图比窗口小的时候放在中间
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let d = documentView else { return r }
        if r.width > d.frame.width { r.origin.x = (d.frame.width - r.width) / 2 }
        if r.height > d.frame.height { r.origin.y = (d.frame.height - r.height) / 2 }
        return r
    }
}

/// 编辑区：坐标就是图上的点（左下角原点），和标注用的一样。
/// 图四周留一圈空（margin），bounds 原点挪到 (-margin, -margin)，这样视图坐标仍然等于图坐标（照 Capso）。
/// 裁剪：直接拖图的外圈（四条边、四个角），松手就裁，⌘Z 能撤回（照「预览」、钉钉）。
@MainActor
final class EditorCanvas: NSView, NSTextFieldDelegate {
    weak var controller: EditorController?

    struct State {
        var image: CGImage
        var annotations: [Annotation]
        var frame: CGRect
    }

    static let margin: CGFloat = 18
    /// 单字母切工具（和 Shottr、Capso 一样）
    static let toolKeys: [String: Annotation.Kind?] = ["v": nil, "r": .rect, "a": .arrow, "d": .pen, "b": .mosaic, "t": .text]

    var image: CGImage
    let scale: CGFloat
    var annotations: [Annotation] = []
    /// 这块图在屏幕上原来的位置（全局点坐标）；裁剪后跟着变
    var screenFrame: CGRect
    var imageSize: CGSize { CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale) }
    var imageRect: CGRect { CGRect(origin: .zero, size: imageSize) }

    private var undoStack: [State] = []
    private var redoStack: [State] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// nil = 选择（默认）
    var tool: Annotation.Kind?
    var color: RGBA = .red
    var sizeLevel = 1
    var picked: Int?
    /// 正在拖外圈裁剪时，要留下的那块
    private var cropRect: CGRect?
    private var draft: Annotation?
    private var textField: NSTextField?
    private var textOrigin: CGPoint = .zero

    /// 外圈的哪几条边：左 右 下 上
    struct Edges: OptionSet { let rawValue: Int; static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), bottom = Edges(rawValue: 4), top = Edges(rawValue: 8) }

    private enum Drag {
        case none
        case crop(Edges)
        case draw
        case moveAnn(Int, CGPoint, Annotation, Bool)
    }
    private var drag: Drag = .none

    var lineWidth: CGFloat { [2, 4, 7][sizeLevel] }
    var fontSize: CGFloat { [14, 20, 28][sizeLevel] }
    var mosaicWidth: CGFloat { [16, 28, 44][sizeLevel] }

    var title: String {
        if let c = cropRect { return "裁剪到 \(Int(c.width * scale)) × \(Int(c.height * scale))" }
        return "截图 \(image.width) × \(image.height)"
    }

    init(image: CGImage, scale: CGFloat, frame: CGRect) {
        self.image = image
        self.scale = scale
        screenFrame = frame
        super.init(frame: .zero)
        fitToImage()
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    /// 视图大小 = 图 + 四周的空；原点挪过去让视图坐标等于图坐标
    private func fitToImage() {
        let m = Self.margin
        setFrameSize(NSSize(width: imageSize.width + m * 2, height: imageSize.height + m * 2))
        setBoundsOrigin(NSPoint(x: -m, y: -m))
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func changed() {
        controller?.refresh()
        needsDisplay = true
    }

    private var px: CGFloat { 1 / max(enclosingScrollView?.magnification ?? 1, 0.01) }   // 一个屏幕点有多长

    // MARK: 画

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = imageRect
        ctx.interpolationQuality = .high
        ctx.draw(image, in: r)
        ctx.saveGState()
        ctx.clip(to: r)
        ScreenshotRenderer.draw(annotations + (draft.map { [$0] } ?? []), in: ctx, base: image, screenSize: imageSize)
        ctx.restoreGState()
        if let i = picked, annotations.indices.contains(i) {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5 * px)
            ctx.setLineDash(phase: 0, lengths: [4 * px, 3 * px])
            ctx.stroke(annotations[i].bounds)
            ctx.setLineDash(phase: 0, lengths: [])
        }
        let keep = cropRect ?? r
        if let c = cropRect {
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.addRect(r); ctx.addRect(c)
            ctx.fillPath(using: .evenOdd)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(px)
            ctx.stroke(c)
            ctx.restoreGState()
        }
        drawCropMarks(ctx, keep)
    }

    /// 外圈四个角的 L 形小把手，提示能拖着裁剪
    private func drawCropMarks(_ ctx: CGContext, _ r: CGRect) {
        let len = 14 * px, w = 3 * px, o = w / 2 + px
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(w)
        ctx.setLineCap(.square)
        for (x, y, dx, dy) in [(r.minX - o, r.minY - o, 1.0, 1.0), (r.maxX + o, r.minY - o, -1.0, 1.0),
                               (r.minX - o, r.maxY + o, 1.0, -1.0), (r.maxX + o, r.maxY + o, -1.0, -1.0)] {
            ctx.move(to: CGPoint(x: x + dx * len, y: y)); ctx.addLine(to: CGPoint(x: x, y: y)); ctx.addLine(to: CGPoint(x: x, y: y + dy * len))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: 鼠标

    private func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }
    private func clamp(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), imageSize.width), y: min(max(p.y, 0), imageSize.height)) }

    /// 鼠标在不在外圈上：图外面那圈空随便点，图里面只认贴着边的一小条（画图工具时不认图里面，免得和画画抢）
    private func edges(at p: CGPoint) -> Edges {
        let r = imageRect
        let outer = Self.margin, inner = tool == nil ? 6 * px : 0
        guard p.x >= r.minX - outer, p.x <= r.maxX + outer, p.y >= r.minY - outer, p.y <= r.maxY + outer else { return [] }
        let corner = 16 * px
        var e: Edges = []
        if p.x <= r.minX + inner { e.insert(.left) } else if p.x >= r.maxX - inner { e.insert(.right) }
        if p.y <= r.minY + inner { e.insert(.bottom) } else if p.y >= r.maxY - inner { e.insert(.top) }
        // 靠近角的时候顺带算上另一条边，角好抓
        if e.contains(.left) || e.contains(.right) {
            if p.y <= r.minY + corner { e.insert(.bottom) } else if p.y >= r.maxY - corner { e.insert(.top) }
        }
        if e.contains(.bottom) || e.contains(.top) {
            if p.x <= r.minX + corner { e.insert(.left) } else if p.x >= r.maxX - corner { e.insert(.right) }
        }
        return e
    }

    private func cursor(for e: Edges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let pos: NSCursor.FrameResizePosition
            switch (e.contains(.left), e.contains(.right), e.contains(.bottom), e.contains(.top)) {
            case (true, _, true, _): pos = .bottomLeft
            case (true, _, _, true): pos = .topLeft
            case (_, true, true, _): pos = .bottomRight
            case (_, true, _, true): pos = .topRight
            case (true, _, _, _): pos = .left
            case (_, true, _, _): pos = .right
            case (_, _, true, _): pos = .bottom
            default: pos = .top
            }
            return .frameResize(position: pos, directions: .all)
        }
        return (e.contains(.left) || e.contains(.right)) && !(e.contains(.top) || e.contains(.bottom)) ? .resizeLeftRight
            : (e.contains(.top) || e.contains(.bottom)) && !(e.contains(.left) || e.contains(.right)) ? .resizeUpDown : .crosshair
    }

    override func mouseMoved(with e: NSEvent) {
        let p = point(e)
        let ed = edges(at: p)
        if !ed.isEmpty { cursor(for: ed).set() }
        else if let t = tool, !t.isStroke, shapeAt(p) != nil { NSCursor.openHand.set() }
        else if tool == .text { NSCursor.iBeam.set() }
        else if tool != nil { NSCursor.crosshair.set() }
        else if annotations.contains(where: { !$0.kind.isStroke && $0.bounds.contains(p) }) { NSCursor.openHand.set() }
        else { NSCursor.arrow.set() }
    }

    override func mouseExited(with e: NSEvent) { NSCursor.arrow.set() }

    /// 画图工具下点中的方框、箭头、文字（只认线上，框里面还能画新的）
    private func shapeAt(_ p: CGPoint) -> Int? { annotations.lastIndex { $0.hit(p, tolerance: 4 * px) } }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        if textField != nil { commitText(); return }
        let p = point(e)
        let ed = edges(at: p)
        if !ed.isEmpty {
            picked = nil
            cropRect = imageRect
            drag = .crop(ed)
            changed()
            return
        }
        guard imageRect.contains(p) else { picked = nil; changed(); return }
        // 方框、箭头、文字工具点到已有的方框、箭头、文字：选中拖动（文字双击改字），不新建（照微信、钉钉）
        if let t = tool, !t.isStroke, let i = shapeAt(p) {
            picked = i
            if e.clickCount >= 2, annotations[i].kind == .text { editText(i); return }
            drag = .moveAnn(i, p, annotations[i], false)
            NSCursor.closedHand.set()
            changed()
            return
        }
        if let t = tool {
            picked = nil
            switch t {
            case .text: beginText(at: p)
            default:
                draft = Annotation(kind: t, points: [p], color: color, size: t == .mosaic ? mosaicWidth : lineWidth)
                drag = .draw
            }
            changed()
            return
        }
        // 选择：画笔、马赛克是涂上去的，点不中；只有方框、箭头、文字能选中拖动
        if let i = annotations.lastIndex(where: { !$0.kind.isStroke && $0.bounds.contains(p) }) {
            picked = i
            if e.clickCount >= 2, annotations[i].kind == .text { editText(i); return }
            drag = .moveAnn(i, p, annotations[i], false)
            NSCursor.closedHand.set()
        } else {
            picked = nil
        }
        changed()
    }

    override func mouseDragged(with e: NSEvent) {
        let raw = point(e)
        let p = clamp(raw)
        switch drag {
        case .crop(let ed):
            let r = imageRect, minSide: CGFloat = 8
            var c = cropRect ?? r
            if ed.contains(.left) { c = CGRect(x: min(p.x, c.maxX - minSide), y: c.minY, width: c.maxX - min(p.x, c.maxX - minSide), height: c.height) }
            if ed.contains(.right) { c.size.width = max(minSide, p.x - c.minX) }
            if ed.contains(.bottom) { c = CGRect(x: c.minX, y: min(p.y, c.maxY - minSide), width: c.width, height: c.maxY - min(p.y, c.maxY - minSide)) }
            if ed.contains(.top) { c.size.height = max(minSide, p.y - c.minY) }
            cropRect = c.intersection(r)
        case .draw:
            guard var d = draft else { break }
            switch d.kind {
            case .pen, .mosaic: d.points.append(p)
            default: d.points = [d.points[0], p]
            }
            draft = d
        case .moveAnn(let i, let a, let orig, let recorded):
            if !recorded { push(); drag = .moveAnn(i, a, orig, true) }
            if annotations.indices.contains(i) { annotations[i] = orig.moved(by: CGVector(dx: raw.x - a.x, dy: raw.y - a.y)) }
        case .none: break
        }
        changed()
    }

    override func mouseUp(with e: NSEvent) {
        switch drag {
        case .crop:
            if let c = cropRect?.integral.intersection(imageRect), c != imageRect, c.width >= 1, c.height >= 1 { crop(to: c) }
            cropRect = nil
        case .draw:
            // 工具不变，接着画下一个；方框、箭头画完选中（能直接改颜色、拖动），画笔、马赛克不选中
            if let d = draft, !d.isEmpty {
                push()
                annotations.append(d)
                picked = d.kind.isStroke ? nil : annotations.count - 1
            }
            draft = nil
        default: break
        }
        drag = .none
        changed()
    }

    override func magnify(with e: NSEvent) { enclosingScrollView?.magnify(with: e); needsDisplay = true }

    // MARK: 工具、颜色、粗细

    func choose(tool t: Annotation.Kind?) {
        commitText()
        tool = t
        picked = nil
        changed()
    }

    func choose(color c: RGBA) {
        color = c
        if let i = picked, annotations.indices.contains(i) { push(); annotations[i].color = c }
        textField?.textColor = NSColor(cgColor: c.cg)
        changed()
    }

    func choose(size l: Int) {
        sizeLevel = l
        if let i = picked, annotations.indices.contains(i) {
            push()
            switch annotations[i].kind {
            case .text: annotations[i].size = fontSize
            default: annotations[i].size = lineWidth
            }
        }
        textField?.font = Self.font(fontSize)
        changed()
    }

    static func font(_ size: CGFloat) -> NSFont { NSFont(name: "PingFangSC-Semibold", size: size) ?? .boldSystemFont(ofSize: size) }

    // MARK: 文字

    private func beginText(at p: CGPoint, text: String = "") {
        let f = NSTextField(string: text)
        f.font = Self.font(fontSize)
        f.textColor = NSColor(cgColor: color.cg)
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.delegate = self
        f.placeholderString = "输入文字"
        let h = fontSize * 1.3 + 4
        f.frame = CGRect(x: p.x - 2, y: p.y - 2, width: max(160, imageSize.width - p.x), height: h)
        addSubview(f)
        window?.makeFirstResponder(f)
        textField = f
        textOrigin = p
    }

    /// 双击文字标注：拿出来重新编辑
    private func editText(_ i: Int) {
        let a = annotations[i]
        push()
        annotations.remove(at: i)
        picked = nil
        color = a.color
        sizeLevel = [14, 20, 28].firstIndex(of: a.size) ?? sizeLevel
        beginText(at: a.points.first ?? .zero, text: a.text)
        changed()
    }

    func commitText() {
        guard let f = textField else { return }
        textField = nil
        let t = f.stringValue
        f.removeFromSuperview()
        window?.makeFirstResponder(self)
        let a = Annotation(kind: .text, points: [textOrigin], color: color, size: fontSize, text: t)
        if !a.isEmpty { push(); annotations.append(a); picked = annotations.count - 1 }
        changed()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { commitText(); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            textField?.removeFromSuperview(); textField = nil
            window?.makeFirstResponder(self)
            changed()
            return true
        }
        return false
    }

    // MARK: 撤销

    private var state: State { State(image: image, annotations: annotations, frame: screenFrame) }

    private func apply(_ s: State) {
        let resizedImage = s.image !== image
        image = s.image; annotations = s.annotations; screenFrame = s.frame
        picked = nil; cropRect = nil
        if resizedImage { fitToImage() }
        changed()
    }

    private func push() { undoStack.append(state); redoStack = [] }

    @objc func undo(_ sender: Any?) {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(state)
        apply(last)
    }

    @objc func redo(_ sender: Any?) {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state)
        apply(next)
    }

    // MARK: 裁剪

    private func crop(to m: CGRect) {
        guard let piece = ScreenshotRenderer.render(base: image, screenSize: imageSize, rect: m, annotations: []) else { return }
        push()
        let d = CGVector(dx: -m.minX, dy: -m.minY)
        annotations = annotations.map { $0.moved(by: d) }
        image = piece
        screenFrame = CGRect(x: screenFrame.minX + m.minX, y: screenFrame.minY + m.minY, width: m.width, height: m.height)
        picked = nil
        fitToImage()
        changed()
    }

    // MARK: 出图

    /// 带标注的整张图
    func rendered() -> CGImage? {
        ScreenshotRenderer.render(base: image, screenSize: imageSize, rect: imageRect, annotations: annotations)
    }

    /// 识字用：不带标注
    private func plainForOCR() -> CGImage? {
        ScreenshotRenderer.render(base: image, screenSize: imageSize, rect: imageRect, annotations: [])
    }

    enum Export { case copy, save, pin, ocr, translate }

    func export(_ how: Export) {
        commitText()
        guard let c = controller else { return }
        let f = c.feature
        switch how {
        case .copy: if let i = rendered() { f.copy(i); c.hide() }
        case .save: if let i = rendered() { f.save(i, in: c.window) { [weak c] in c?.hide() } }
        case .pin: if let i = rendered() { f.pin(i, frame: screenFrame); c.hide() }
        case .ocr: if let i = plainForOCR() { f.recognize(i, translate: false) }
        case .translate: if let i = plainForOCR() { f.recognize(i, translate: true) }
        }
    }

    @objc func copy(_ sender: Any?) { export(.copy) }

    // MARK: 按键

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, textField == nil else { return super.performKeyEquivalent(with: e) }
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(e.keyCode)
        switch (code, mods) {
        case (kVK_ANSI_C, [.command]), (kVK_ANSI_C, [.command, .shift]): export(.copy)
        case (kVK_ANSI_S, [.command]), (kVK_ANSI_S, [.command, .shift]): export(.save)
        case (kVK_ANSI_O, [.command]): export(.ocr)
        case (kVK_ANSI_O, [.command, .shift]): export(.translate)
        case (kVK_ANSI_P, [.command]): export(.pin)
        case (kVK_ANSI_Z, [.command]): undo(nil)
        case (kVK_ANSI_Z, [.command, .shift]): redo(nil)
        case (kVK_ANSI_Equal, [.command]), (kVK_ANSI_Equal, [.command, .shift]), (kVK_ANSI_KeypadPlus, [.command]): controller?.zoom(by: 1.25)
        case (kVK_ANSI_Minus, [.command]), (kVK_ANSI_KeypadMinus, [.command]): controller?.zoom(by: 0.8)
        case (kVK_ANSI_0, [.command]): controller?.zoomActual()
        default: return super.performKeyEquivalent(with: e)
        }
        return true
    }

    override func keyDown(with e: NSEvent) {
        let code = Int(e.keyCode)
        let shift = e.modifierFlags.contains(.shift)
        switch code {
        case kVK_Escape:
            if picked != nil { picked = nil; changed() }
            else if tool != nil { choose(tool: nil) }
            else { controller?.hide() }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            export(.copy)
        case _ where e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                    && Self.toolKeys[e.charactersIgnoringModifiers?.lowercased() ?? ""] != nil:
            choose(tool: Self.toolKeys[e.charactersIgnoringModifiers?.lowercased() ?? ""]!)
        case kVK_Delete, kVK_ForwardDelete:
            if let i = picked, annotations.indices.contains(i) { push(); annotations.remove(at: i); picked = nil; changed() }
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            guard let i = picked, annotations.indices.contains(i) else { return }
            let step: CGFloat = shift ? 10 : 1
            var d = CGVector.zero
            switch code {
            case kVK_LeftArrow: d.dx = -step
            case kVK_RightArrow: d.dx = step
            case kVK_UpArrow: d.dy = step
            default: d.dy = -step
            }
            push(); annotations[i] = annotations[i].moved(by: d)
            changed()
        default: super.keyDown(with: e)
        }
    }
}

// MARK: - 顶栏

@MainActor
final class EditorToolbar: NSView {
    weak var owner: EditorCanvas?
    private var toolButtons: [(Annotation.Kind?, PreviewButton)] = []
    private var undoButton: PreviewButton!
    private var redoButton: PreviewButton!

    static let tools: [(Annotation.Kind?, String, String)] = [
        (nil, "cursorarrow", "选择  V"),
        (.rect, "rectangle", "方框  R"), (.arrow, "arrow.up.right", "箭头  A"), (.pen, "scribble", "画笔  D"),
        (.mosaic, "checkerboard.rectangle", "马赛克  B"), (.text, "textformat", "文字  T"),
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let left = row([
            button("doc.on.doc", "复制  ⌘C") { [weak self] in self?.owner?.export(.copy) },
            button("square.and.arrow.down", "保存  ⌘S") { [weak self] in self?.owner?.export(.save) },
            button("pin", "钉在屏幕上  ⌘P") { [weak self] in self?.owner?.export(.pin) },
        ])
        let mid = row(Self.tools.map { k, sym, tip in
            let b = button(sym, tip) { [weak self] in self?.owner?.choose(tool: k) }
            toolButtons.append((k, b))
            return b
        })
        undoButton = button("arrow.uturn.backward", "撤销  ⌘Z") { [weak self] in self?.owner?.undo(nil) }
        redoButton = button("arrow.uturn.forward", "重做  ⌘⇧Z") { [weak self] in self?.owner?.redo(nil) }
        let right = row([
            button("text.viewfinder", "识字  ⌘O") { [weak self] in self?.owner?.export(.ocr) },
            button("character.bubble", "识字并翻译  ⌘⇧O") { [weak self] in self?.owner?.export(.translate) },
            undoButton, redoButton,
        ])
        for v in [left, mid, right] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 78),   // 让开左上角红绿灯
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            mid.centerXAnchor.constraint(equalTo: centerXAnchor),
            mid.centerYAnchor.constraint(equalTo: centerYAnchor),
            mid.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 12),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.leadingAnchor.constraint(greaterThanOrEqualTo: mid.trailingAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() {
        guard let o = owner else { return }
        for (k, b) in toolButtons {
            let on = o.tool == k
            b.contentTintColor = on ? .controlAccentColor : .labelColor
            b.baseBackground = on ? NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor : nil
        }
        undoButton.isEnabled = o.canUndo
        redoButton.isEnabled = o.canRedo
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = 2
        return s
    }

    private func button(_ symbol: String, _ tip: String, _ f: @escaping () -> Void) -> PreviewButton {
        let b = PreviewButton(symbol: symbol, tip: tip, size: 15, weight: .regular, f)
        b.contentTintColor = .labelColor
        b.layer?.cornerRadius = 6
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 32).isActive = true
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return b
    }


}

// MARK: - 右上角的颜色和粗细

@MainActor
final class EditorProps: NSVisualEffectView {
    weak var owner: EditorCanvas?
    private var colorButtons: [(RGBA, NSButton)] = []
    private var sizeButtons: [NSButton] = []
    private var actions: [ObjectIdentifier: () -> Void] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 9
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for c in RGBA.palette {
            let b = NSButton(title: "", target: self, action: #selector(tapped(_:)))
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.backgroundColor = c.cg
            b.layer?.cornerRadius = 8
            b.layer?.borderColor = NSColor.controlAccentColor.cgColor
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 16).isActive = true
            b.heightAnchor.constraint(equalToConstant: 16).isActive = true
            actions[ObjectIdentifier(b)] = { [weak self] in self?.owner?.choose(color: c) }
            colorButtons.append((c, b))
            stack.addArrangedSubview(b)
        }
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.heightAnchor.constraint(equalToConstant: 16).isActive = true
        stack.addArrangedSubview(sep)
        for (i, pt) in [CGFloat(5), 8, 12].enumerated() {
            let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: ["细", "中", "粗"][i])?
                .withSymbolConfiguration(.init(pointSize: pt, weight: .regular))
            let b = NSButton(image: img ?? NSImage(), target: self, action: #selector(tapped(_:)))
            b.isBordered = false
            b.toolTip = ["细", "中", "粗"][i]
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            b.heightAnchor.constraint(equalToConstant: 22).isActive = true
            actions[ObjectIdentifier(b)] = { [weak self] in self?.owner?.choose(size: i) }
            sizeButtons.append(b)
            stack.addArrangedSubview(b)
        }
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() {
        guard let o = owner else { return }
        var color = o.color, level = o.sizeLevel
        if let i = o.picked, o.annotations.indices.contains(i) {
            let a = o.annotations[i]
            color = a.color
            switch a.kind {
            case .text: level = [14, 20, 28].firstIndex(of: a.size) ?? level
            default: level = [2, 4, 7].firstIndex(of: a.size) ?? level
            }
        }
        for (c, b) in colorButtons { b.layer?.borderWidth = c == color ? 2.5 : 0 }
        for (i, b) in sizeButtons.enumerated() { b.contentTintColor = i == level ? .controlAccentColor : .secondaryLabelColor }
    }

    @objc private func tapped(_ b: NSButton) { actions[ObjectIdentifier(b)]?() }
}
